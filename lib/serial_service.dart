import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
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
  void Function(Object error)? _exclusiveErrorHandler;
  void Function(Uint8List data)? _testWriteHandler;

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

  Uint8List _buffer = Uint8List(0);
  int _bufHead = 0;
  int _bufTail = 0;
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
  bool acquireFirmwareUpdateLock(
    void Function(Uint8List data) onData, {
    void Function(Object error)? onError,
  }) {
    if (!_isOpen || _port == null || isLockedForFirmwareUpdate) {
      return false;
    }
    _exclusiveRxHandler = onData;
    _exclusiveErrorHandler = onError;
    lockedForFirmwareUpdate.value = true;
    return true;
  }

  /// Releases the exclusive firmware update lock and resumes normal stream fan-out.
  void releaseFirmwareUpdateLock() {
    _exclusiveRxHandler = null;
    _exclusiveErrorHandler = null;
    _bufHead = 0;
    _bufTail = 0;
    _imuParser = ImuDataParser();
    if (lockedForFirmwareUpdate.value) {
      lockedForFirmwareUpdate.value = false;
    }
  }

  /// Registers a simulated open port without touching OS serial handles.
  @visibleForTesting
  void attachOpenPortForTest({
    required String portName,
    int baudRate = 115200,
    void Function(Uint8List data)? onWrite,
  }) {
    if (_currentPortName != null) {
      _activeServices.remove(_currentPortName);
    }
    _currentPortName = portName;
    _baudRate = baudRate;
    _testWriteHandler = onWrite;
    _isOpen = true;
    _activeServices[portName] = this;
    connectedServices.value = _activeServices.values.toList();
  }

  /// Removes a simulated open port registered via [attachOpenPortForTest].
  @visibleForTesting
  void detachOpenPortForTest() {
    releaseFirmwareUpdateLock();
    _testWriteHandler = null;
    if (_currentPortName != null) {
      _activeServices.remove(_currentPortName);
      _currentPortName = null;
    }
    _isOpen = false;
    connectedServices.value = _activeServices.values.toList();
  }

  /// Injects synthetic received bytes through the same fan-out as hardware RX.
  @visibleForTesting
  void injectRxBytesForTest(Uint8List data) {
    _handleRxBytes(data);
  }

  /// Sets the firmware-update lock state in tests without an OS serial handle.
  @visibleForTesting
  void setLockedForFirmwareUpdateForTest(bool locked) {
    lockedForFirmwareUpdate.value = locked;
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
          _handleRxBytes,
          onError: (error) {
            if (_isOpen) {
              final exclusiveError = _exclusiveErrorHandler;
              close(force: true);
              exclusiveError?.call(error);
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
    _bufHead = 0;
    _bufTail = 0;
    if (_buffer.length > 65536) {
      _buffer = Uint8List(0);
    }
    _imuParser = ImuDataParser();
  }

  void _handleRxBytes(Uint8List data) {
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
    if (_dataStreamController.hasListener) {
      _dataStreamController.add(data);
    }
    if (_imuStreamController.hasListener) {
      _imuParser.parseData(
        data,
        _imuStreamController.add,
        broadcast: false,
      );
    }
    if (_lineStreamController.hasListener) {
      _processLines(data);
    }
    if (_textStreamController.hasListener) {
      _textConversionSink?.add(data);
    }
  }

  int write(Uint8List data) {
    if (isLockedForFirmwareUpdate) {
      return 0;
    }
    if (_isOpen && _port == null && _testWriteHandler != null) {
      _testWriteHandler!(data);
      _txBytes += data.length;
      return data.length;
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
    final addLen = data.length;
    if (addLen == 0) return;
    final remaining = _bufTail - _bufHead;
    if (_bufHead > 0 && _buffer.length - _bufTail < addLen) {
      if (remaining > 0) {
        _buffer.setRange(0, remaining, _buffer, _bufHead);
      }
      _bufHead = 0;
      _bufTail = remaining;
    }
    if (_buffer.length - _bufTail < addLen) {
      final needed = remaining + addLen;
      final cap = math.max(256, math.max(_buffer.length * 2, needed));
      final next = Uint8List(cap);
      if (remaining > 0) {
        next.setRange(0, remaining, _buffer, _bufHead);
      }
      _buffer = next;
      _bufHead = 0;
      _bufTail = remaining;
    }
    _buffer.setRange(_bufTail, _bufTail + addLen, data);
    _bufTail += addLen;

    var lastIndex = _bufHead;
    for (var i = _bufHead; i < _bufTail; i++) {
      if (_buffer[i] == 10) {
        final lineBytes = Uint8List.sublistView(_buffer, lastIndex, i + 1);
        try {
          final line = utf8.decode(lineBytes, allowMalformed: true).trim();
          if (line.isNotEmpty) {
            _lineStreamController.add(line);
          }
        } catch (_) {
          // Ignore decode errors
        }
        lastIndex = i + 1;
      }
    }

    _bufHead = lastIndex;
    if (_bufHead >= _bufTail) {
      _bufHead = 0;
      _bufTail = 0;
    } else if (_bufTail - _bufHead > 4096) {
      // Safety: prevent unbounded growth when no newline arrives.
      final keepStart = _bufTail - 1024;
      _buffer.setRange(0, 1024, _buffer, keepStart);
      _bufHead = 0;
      _bufTail = 1024;
    } else if (_bufHead > 4096) {
      final left = _bufTail - _bufHead;
      _buffer.setRange(0, left, _buffer, _bufHead);
      _bufHead = 0;
      _bufTail = left;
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
