import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter_libserialport/flutter_libserialport.dart';
import 'package:flutter/foundation.dart';
import 'imu_data_parser.dart';

class SerialService {
  static final SerialService _instance = SerialService._internal();
  static final Map<String, SerialService> _activeServices = {};
  static final connectedServices = ValueNotifier<List<SerialService>>([]);

  static SerialService? getActiveService(String portName) {
    return _activeServices[portName];
  }

  factory SerialService() {
    return _instance;
  }

  /// Create a new independent instance of SerialService
  SerialService.create();

  SerialService._internal();

  SerialPort? _port;
  String? _currentPortName;
  SerialPortReader? _reader;
  StreamSubscription<Uint8List>? _readerSubscription;
  IOSink? _saveSink;
  String? _saveFilePath;
  int _baudRate = 115200;
  bool _isOpen = false;
  final ValueNotifier<bool> lockedForFirmwareUpdate = ValueNotifier<bool>(
    false,
  );
  void Function(Uint8List data)? _exclusiveRxHandler;

  // Stream for received data (raw bytes)
  final _dataStreamController = StreamController<Uint8List>.broadcast();
  Stream<Uint8List> get dataStream => _dataStreamController.stream;
  ImuDataParser _imuParser = ImuDataParser();
  final _imuStreamController = StreamController<ImuData>.broadcast();
  Stream<ImuData> get imuDataStream => _imuStreamController.stream;

  // Stream for received lines (decoded string)
  final _lineStreamController = StreamController<String>.broadcast();
  Stream<String> get lineStream => _lineStreamController.stream;

  // Stream for raw decoded text (no line splitting)
  final _textStreamController = StreamController<String>.broadcast();
  Stream<String> get textStream => _textStreamController.stream;

  List<int> _buffer = [];
  ByteConversionSink? _textConversionSink;

  int _rxBytes = 0;
  int _txBytes = 0;

  int get rxBytes => _rxBytes;
  int get txBytes => _txBytes;

  void resetByteCounters() {
    _rxBytes = 0;
    _txBytes = 0;
  }

  bool get isOpen => _isOpen;
  int get baudRate => _baudRate;
  bool get isLockedForFirmwareUpdate => lockedForFirmwareUpdate.value;
  SerialPort? get port => _port;
  String? get currentPortName => _currentPortName;
  bool get isSavingToFile => _saveSink != null;
  String? get saveFilePath => _saveFilePath;

  /// Locks the port for exclusive firmware update I/O and diverts all RX bytes
  /// to [onData]. Returns `false` if the port is closed or already locked.
  bool acquireFirmwareUpdateLock(void Function(Uint8List data) onData) {
    if (!_isOpen || _port == null || isLockedForFirmwareUpdate) {
      return false;
    }
    _exclusiveRxHandler = onData;
    lockedForFirmwareUpdate.value = true;
    return true;
  }

  /// Releases the exclusive firmware update lock and resumes normal stream fan-out.
  void releaseFirmwareUpdateLock() {
    _exclusiveRxHandler = null;
    if (lockedForFirmwareUpdate.value) {
      lockedForFirmwareUpdate.value = false;
    }
  }

  /// Dynamically changes the baud rate of an already-open serial port.
  void setBaudRate(int newBaudRate) {
    if (!_isOpen || _port == null) {
      throw StateError('串口未打开，无法切换波特率');
    }
    if (_baudRate == newBaudRate) return;
    _port!.drain();
    // libserialport owns and caches SerialPortConfig; do not dispose it here.
    final config = _port!.config;
    config.baudRate = newBaudRate;
    _port!.config = config;
    _baudRate = newBaudRate;
  }

  /// Writes all bytes of [data] synchronously using bounded per-chunk timeouts.
  int writeBlocking(Uint8List data, {int timeoutMs = 1000}) {
    if (!_isOpen || _port == null) {
      throw StateError('串口未打开，无法写入数据');
    }
    var offset = 0;
    while (offset < data.length) {
      final chunk = offset == 0 ? data : Uint8List.sublistView(data, offset);
      final written = _port!.write(chunk, timeout: timeoutMs);
      if (written <= 0) {
        throw SerialPort.lastError ??
            Exception('串口写入失败 ($offset/${data.length})');
      }
      offset += written;
      _txBytes += written;
    }
    return offset;
  }

  /// Waits until all queued TX bytes have been transmitted.
  void drainTx() {
    if (_isOpen && _port != null) {
      _port!.drain();
    }
  }

  /// Discards unread bytes in the OS input buffer without discarding pending TX bytes.
  void flushInput() {
    if (_isOpen && _port != null) {
      _port!.flush(SerialPortBuffer.input);
    }
  }

  void open(String portName, int baudRate, bool rts, bool dtr) {
    if (_isOpen) close();

    try {
      _port = SerialPort(portName);
      if (_port!.openReadWrite()) {
        _currentPortName = portName;
        _baudRate = baudRate;
        _activeServices[portName] = this;

        SerialPortConfig config = _port!.config;
        config.baudRate = baudRate;
        config.bits = 8;
        config.stopBits = 1;
        config.parity = 0; // None
        config.rts = rts ? 1 : 0;
        config.dtr = dtr ? 1 : 0;
        config.xonXoff = 0; // Disable software flow control
        _port!.config = config;

        // Setup raw text decoder
        _textConversionSink = const Utf8Decoder(
          allowMalformed: true,
        ).startChunkedConversion(_SafeSink(_textStreamController));

        _reader = SerialPortReader(_port!);
        _readerSubscription = _reader!.stream.listen(
          (data) {
            final exclusive = _exclusiveRxHandler;
            if (exclusive != null) {
              _rxBytes += data.length;
              exclusive(data);
              return;
            }
            _rxBytes += data.length;
            try {
              _saveSink?.add(data);
            } catch (_) {
              _saveSink = null;
              _saveFilePath = null;
            }
            _dataStreamController.add(data);
            _imuParser.parseData(
              data,
              _imuStreamController.add,
              broadcast: false,
            );
            _processLines(data);
            _textConversionSink?.add(data);
          },
          onError: (error) {
            if (_isOpen) {
              close();
              if (!_dataStreamController.isClosed) {
                _dataStreamController.addError(error);
              }
              if (!_lineStreamController.isClosed) {
                _lineStreamController.addError(error);
              }
              if (!_textStreamController.isClosed) {
                _textStreamController.addError(error);
              }
            }
          },
        );

        _isOpen = true;
        connectedServices.value = _activeServices.values.toList();
      } else {
        throw SerialPort.lastError ?? Exception("Failed to open port");
      }
    } catch (e) {
      _isOpen = false;
      rethrow;
    }
  }

  void close({bool force = false}) {
    if (isLockedForFirmwareUpdate && !force) {
      throw StateError('串口正在进行固件升级，请先停止升级后再关闭串口');
    }
    if (force) {
      releaseFirmwareUpdateLock();
    }
    _stopSavingFireAndForget();
    if (_currentPortName != null) {
      _activeServices.remove(_currentPortName);
      _currentPortName = null;
      connectedServices.value = _activeServices.values.toList();
    }
    _readerSubscription?.cancel();
    if (_port != null && _port!.isOpen) {
      _reader?.close();
      _port!.close();
    }
    _readerSubscription = null;
    _textConversionSink?.close();
    _textConversionSink = null;
    _isOpen = false;
    _port = null;
    _reader = null;
    _buffer.clear();
    _imuParser = ImuDataParser();
  }

  int write(Uint8List data) {
    if (isLockedForFirmwareUpdate) {
      return 0;
    }
    if (_isOpen && _port != null) {
      try {
        int written = _port!.write(data);
        _txBytes += written;
        return written;
      } catch (e) {
        close();
        rethrow;
      }
    }
    return 0;
  }

  Future<void> startSavingToFile(String filePath) async {
    if (_saveSink != null) {
      await stopSavingToFile();
    }
    _saveSink = File(filePath).openWrite(mode: FileMode.append);
    _saveFilePath = filePath;
  }

  Future<void> stopSavingToFile() async {
    final sink = _saveSink;
    _saveSink = null;
    _saveFilePath = null;

    if (sink != null) {
      await sink.flush();
      await sink.close();
    }
  }

  void _stopSavingFireAndForget() {
    final sink = _saveSink;
    _saveSink = null;
    _saveFilePath = null;

    if (sink != null) {
      sink.flush().then((_) => sink.close()).catchError((_) {});
    }
  }

  void _processLines(Uint8List data) {
    _buffer.addAll(data);

    int lastIndex = 0;
    bool foundLine = false;

    // Scan for newlines efficiently
    for (int i = 0; i < _buffer.length; i++) {
      if (_buffer[i] == 10) {
        // 10 is \n
        List<int> lineBytes = _buffer.sublist(lastIndex, i + 1);
        try {
          String line = utf8.decode(lineBytes, allowMalformed: true).trim();
          if (line.isNotEmpty) {
            _lineStreamController.add(line);
          }
        } catch (e) {
          // Ignore decode errors
        }
        lastIndex = i + 1;
        foundLine = true;
      }
    }

    // Remove processed data
    if (foundLine) {
      if (lastIndex >= _buffer.length) {
        _buffer.clear();
      } else {
        _buffer = _buffer.sublist(lastIndex);
      }
    }

    // Safety: prevent buffer from growing indefinitely if no newline found
    // This prevents memory issues on low-end devices like Raspberry Pi
    if (_buffer.length > 4096) {
      // Keep only the last 1024 bytes to recover from overflow
      _buffer = _buffer.sublist(_buffer.length - 1024);
    }
  }

  void dispose() {
    close(force: true);
    lockedForFirmwareUpdate.dispose();
    _dataStreamController.close();
    _imuStreamController.close();
    _lineStreamController.close();
    _textStreamController.close();
  }
}

class _SafeSink<T> implements Sink<T> {
  final StreamController<T> _controller;

  _SafeSink(this._controller);

  @override
  void add(T data) {
    if (!_controller.isClosed) {
      _controller.add(data);
    }
  }

  @override
  void close() {
    // Do not close the controller
  }
}
