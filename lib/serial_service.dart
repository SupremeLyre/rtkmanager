import 'dart:async';
import 'dart:convert';
import 'dart:ffi';

import 'package:flutter/foundation.dart';

import 'imu_data_parser.dart';
import 'imu_history.dart';
import 'native/rtk_core_bindings.dart';
import 'native/rtk_ffi_memory.dart';

/// Compatibility error class replacing `flutter_libserialport`'s `SerialPortError`.
class SerialPortError implements Exception {
  const SerialPortError([this.message = '', this.errorCode = 0]);

  final String message;
  final int errorCode;

  @override
  String toString() =>
      errorCode == 0 ? message : '$message (errno: $errorCode)';
}

class SerialService implements Finalizable {
  static final SerialService _instance = SerialService._internal();
  static final Map<String, SerialService> _activeServices = {};
  static final connectedServices = ValueNotifier<List<SerialService>>([]);

  static final NativeFinalizer _portFinalizer = NativeFinalizer(
    RtkCoreBindings.instance.serialDestroyPtr,
  );
  static final NativeFinalizer _memFinalizer = NativeFinalizer(
    RtkNativeMemory.freePtr,
  );

  static SerialService? getActiveService(String portName) {
    return _activeServices[portName];
  }

  /// Enumerates OS serial ports via C++20 `rtk_core` (Win32 Registry / POSIX sysfs / macOS `/dev/cu.*`).
  static List<String> get availablePorts {
    return withRtkArena((arena) {
      final cap = 16384;
      final buf = arena.allocBytes<Char>(cap);
      final outLen = arena.allocBytes<Size>(sizeOf<Size>());
      final rc = RtkCoreBindings.instance.serialListPorts(buf, cap, outLen);
      if (rc != RtkStatus.ok || outLen.value == 0) return const <String>[];
      final raw = RtkNativeMemory.fromNativeCStr(buf, outLen.value);
      if (raw.isEmpty) return const <String>[];
      return raw.split('\n').where((s) => s.isNotEmpty).toList(growable: false);
    });
  }

  factory SerialService() => _instance;

  /// Create a new independent instance of SerialService.
  SerialService.create() {
    _initControllers();
    _initScratch();
  }

  SerialService._internal() {
    _initControllers();
    _initScratch();
  }

  Pointer<RtkSerialPortHandle>? _handle;
  Object _handleToken = Object();
  late final Pointer<RtkSerialRxBatchStruct> _batchPtr;
  late final Pointer<Int64> _statsPtr;
  late final Pointer<Int32> _writtenPtr;
  late final Pointer<RtkImuHistoryMetaStruct> _histMetaPtr;
  late final Pointer<Pointer<Int64>> _outTimePtr;
  late final Pointer<Pointer<Double>> _outXPtr;
  late final Pointer<Pointer<Double>> _outYPtr;
  late final Pointer<Pointer<Double>> _outZPtr;
  late final Pointer<Int32> _outCountPtr;
  late final Pointer<Pointer<RtkSatelliteRecordStruct>> _outSatsPtr;
  late final Pointer<Int32> _outSatCountsPtr;
  late final Pointer<Int32> _outSatTotalPtr;
  late final Pointer<Int64> _outSatRevPtr;
  late final Pointer<Int64> _outSatLastMsPtr;
  Pointer<Uint8> _txScratch = nullptr;
  int _txScratchCap = 0;
  Object _txScratchToken = Object();

  String? _currentPortName;
  Timer? _pollTimer;
  String? _saveFilePath;
  int _baudRate = 115200;
  bool _isOpen = false;
  bool _isVirtual = false;
  bool _nativeImuHistoryEnabled = false;
  bool _nativeSatelliteEnabled = false;
  bool _disposed = false;

  /// Synchronous handle-lifecycle listeners fired with the new handle after
  /// attach and with `null` strictly BEFORE `rtk_serial_destroy`.
  final List<void Function(Pointer<RtkSerialPortHandle>?)> _handleListeners =
      [];

  void addHandleListener(
    void Function(Pointer<RtkSerialPortHandle>?) listener,
  ) {
    if (!_handleListeners.contains(listener)) {
      _handleListeners.add(listener);
    }
  }

  void removeHandleListener(
    void Function(Pointer<RtkSerialPortHandle>?) listener,
  ) {
    _handleListeners.remove(listener);
  }

  void _notifyHandleListeners(Pointer<RtkSerialPortHandle>? handle) {
    for (final cb in List.of(_handleListeners)) {
      cb(handle);
    }
  }

  final ValueNotifier<bool> lockedForFirmwareUpdate = ValueNotifier<bool>(
    false,
  );
  void Function(Uint8List data)? _exclusiveRxHandler;
  void Function(Object error)? _exclusiveErrorHandler;
  void Function(Uint8List data)? _testWriteHandler;

  late final StreamController<Uint8List> _dataStreamController;
  late final StreamController<ImuData> _imuStreamController;
  late final StreamController<String> _lineStreamController;
  late final StreamController<String> _textStreamController;

  // Incremental UTF-8 decoder for textStream (handles split multi-byte sequences).
  ByteConversionSink? _textConversionSink;

  void _initScratch() {
    _batchPtr = RtkNativeMemory.alloc<RtkSerialRxBatchStruct>(
      sizeOf<RtkSerialRxBatchStruct>(),
    );
    _statsPtr = RtkNativeMemory.alloc<Int64>(16);
    _writtenPtr = RtkNativeMemory.alloc<Int32>(4);
    _histMetaPtr = RtkNativeMemory.alloc<RtkImuHistoryMetaStruct>(
      sizeOf<RtkImuHistoryMetaStruct>(),
    );
    _outTimePtr = RtkNativeMemory.alloc<Pointer<Int64>>(8);
    _outXPtr = RtkNativeMemory.alloc<Pointer<Double>>(8);
    _outYPtr = RtkNativeMemory.alloc<Pointer<Double>>(8);
    _outZPtr = RtkNativeMemory.alloc<Pointer<Double>>(8);
    _outCountPtr = RtkNativeMemory.alloc<Int32>(4);
    _outSatsPtr = RtkNativeMemory.alloc<Pointer<RtkSatelliteRecordStruct>>(8);
    _outSatCountsPtr = RtkNativeMemory.alloc<Int32>(24);
    _outSatTotalPtr = RtkNativeMemory.alloc<Int32>(4);
    _outSatRevPtr = RtkNativeMemory.alloc<Int64>(8);
    _outSatLastMsPtr = RtkNativeMemory.alloc<Int64>(8);
    for (final p in <Pointer<Void>>[
      _batchPtr.cast(),
      _statsPtr.cast(),
      _writtenPtr.cast(),
      _histMetaPtr.cast(),
      _outTimePtr.cast(),
      _outXPtr.cast(),
      _outYPtr.cast(),
      _outZPtr.cast(),
      _outCountPtr.cast(),
      _outSatsPtr.cast(),
      _outSatCountsPtr.cast(),
      _outSatTotalPtr.cast(),
      _outSatRevPtr.cast(),
      _outSatLastMsPtr.cast(),
    ]) {
      _memFinalizer.attach(this, p);
    }
  }

  void _initControllers() {
    _dataStreamController = StreamController<Uint8List>.broadcast(
      onListen: _syncConsumers,
      onCancel: _syncConsumers,
    );
    _imuStreamController = StreamController<ImuData>.broadcast(
      sync: true,
      onListen: _syncConsumers,
      onCancel: _syncConsumers,
    );
    _lineStreamController = StreamController<String>.broadcast(
      onListen: _syncConsumers,
      onCancel: _syncConsumers,
    );
    _textStreamController = StreamController<String>.broadcast(
      onListen: _syncConsumers,
      onCancel: _syncConsumers,
    );
  }

  void _syncConsumers() {
    final h = _handle;
    if (h == null || h == nullptr) return;
    var mask = 0;
    if (_dataStreamController.hasListener ||
        _textStreamController.hasListener) {
      mask |= RtkSerialConsumer.raw;
    }
    if (_lineStreamController.hasListener) {
      mask |= RtkSerialConsumer.line;
    }
    if (_imuStreamController.hasListener) {
      mask |= RtkSerialConsumer.imuEvents;
    }
    if (_nativeImuHistoryEnabled) {
      mask |= RtkSerialConsumer.imuHistory;
    }
    if (_nativeSatelliteEnabled) {
      mask |= RtkSerialConsumer.satellite;
    }
    RtkCoreBindings.instance.serialSetConsumers(h, mask);
  }

  void _ensureTxScratch(int len) {
    if (len <= _txScratchCap) return;
    final nextCap = len < 4096 ? 4096 : (len > _txScratchCap * 2 ? len : _txScratchCap * 2);
    if (_txScratch != nullptr) {
      _memFinalizer.detach(_txScratchToken);
      RtkNativeMemory.free(_txScratch);
    }
    _txScratch = RtkNativeMemory.alloc<Uint8>(nextCap);
    _txScratchCap = nextCap;
    _txScratchToken = Object();
    _memFinalizer.attach(this, _txScratch.cast<Void>(), detach: _txScratchToken);
  }

  void _attachHandle(Pointer<RtkSerialPortHandle> handle, {required bool isVirtual}) {
    _destroyHandle();
    _handle = handle;
    _isVirtual = isVirtual;
    _handleToken = Object();
    _portFinalizer.attach(this, handle.cast<Void>(), detach: _handleToken);
    _syncConsumers();
    _notifyHandleListeners(handle);
  }

  void _destroyHandle() {
    final h = _handle;
    if (h != null && h != nullptr) {
      // Detach all native raw/imu hooks strictly BEFORE freeing RtkSerialPort.
      _notifyHandleListeners(null);
      _portFinalizer.detach(_handleToken);
      RtkCoreBindings.instance.serialDestroy(h);
      _handle = null;
    }
    _isVirtual = false;
  }

  Stream<Uint8List> get dataStream => _dataStreamController.stream;
  Stream<ImuData> get imuDataStream => _imuStreamController.stream;
  Stream<String> get lineStream => _lineStreamController.stream;
  Stream<String> get textStream => _textStreamController.stream;

  /// Exposes the native C++20 serial handle for zero-hop NTRIP / firmware engine attachment.
  Pointer<RtkSerialPortHandle>? get nativeHandle => _handle;

  /// True when backed by a real OS serial port (false for test virtual ports).
  bool get isRealNativePort => _isOpen && _handle != null && !_isVirtual;

  int get rxBytes {
    final h = _handle;
    if (h == null) return 0;
    RtkCoreBindings.instance.serialStats(h, _statsPtr, _statsPtr + 1);
    return _statsPtr[0];
  }

  int get txBytes {
    final h = _handle;
    if (h == null) return 0;
    RtkCoreBindings.instance.serialStats(h, _statsPtr, _statsPtr + 1);
    return _statsPtr[1];
  }

  void resetByteCounters() {
    final h = _handle;
    if (h != null) RtkCoreBindings.instance.serialResetStats(h);
  }

  bool get isOpen => _isOpen;
  int get baudRate => _baudRate;
  bool get isLockedForFirmwareUpdate => lockedForFirmwareUpdate.value;
  String? get currentPortName => _currentPortName;
  bool get isSavingToFile {
    final h = _handle;
    if (h == null) return _saveFilePath != null;
    return RtkCoreBindings.instance.serialIsSaving(h) != 0;
  }

  String? get saveFilePath => _saveFilePath;

  // ---------------------------------------------------------------------------
  // Native C++20 IMU History Accessors (Zero Dart ImuData allocation!)
  // ---------------------------------------------------------------------------

  void setNativeImuHistoryEnabled(bool enabled) {
    if (_nativeImuHistoryEnabled == enabled) return;
    _nativeImuHistoryEnabled = enabled;
    _syncConsumers();
  }

  void clearNativeImuHistory() {
    final h = _handle;
    if (h != null) RtkCoreBindings.instance.serialImuHistoryClear(h);
  }

  ({
    int count,
    int? latestTimeUs,
    String timeBasis,
    DateTime? lastArrival,
  })
  nativeImuMeta() {
    final h = _handle;
    if (h == null) {
      return (
        count: 0,
        latestTimeUs: null,
        timeBasis: '接收时间',
        lastArrival: null,
      );
    }
    RtkCoreBindings.instance.serialImuHistoryMeta(h, _histMetaPtr);
    final m = _histMetaPtr.ref;
    return (
      count: m.count,
      latestTimeUs: m.hasLatestTime != 0 ? m.latestTimeUs : null,
      timeBasis: switch (m.timeBasisCode) {
        1 => 'GPS 采样时间',
        2 => 'UTC 采样时间',
        _ => '接收时间',
      },
      lastArrival: m.hasLastArrival != 0
          ? DateTime.fromMicrosecondsSinceEpoch(
              m.lastArrivalEpochUs,
              isUtc: true,
            )
          : null,
    );
  }

  List<ImuPoint> queryNativeImuPoints(ImuVector kind, int seconds) {
    final h = _handle;
    if (h == null) return const [];
    final rc = RtkCoreBindings.instance.serialImuHistoryQuery(
      h,
      kind.index,
      seconds,
      _outTimePtr,
      _outXPtr,
      _outYPtr,
      _outZPtr,
      _outCountPtr,
    );
    if (rc != RtkStatus.ok) return const [];
    final n = _outCountPtr.value;
    if (n <= 0) return const [];
    final tList = _outTimePtr.value.asTypedList(n);
    final xList = _outXPtr.value.asTypedList(n);
    final yList = _outYPtr.value.asTypedList(n);
    final zList = _outZPtr.value.asTypedList(n);
    return List<ImuPoint>.generate(
      n,
      (i) => ImuPoint.xyz(tList[i], xList[i], yList[i], zList[i]),
      growable: false,
    );
  }

  double nativeImuRate(ImuVector kind, [DateTime? now]) {
    final h = _handle;
    if (h == null) return 0;
    final us = (now ?? DateTime.now()).toUtc().microsecondsSinceEpoch;
    return RtkCoreBindings.instance.serialImuHistoryRate(h, kind.index, us);
  }

  int decimateNativeImuChart(
    ImuVector kind,
    int seconds,
    double plotLeft,
    double plotTop,
    double plotWidth,
    double plotHeight,
    Pointer<RtkLiveImuChartResultStruct> outResult,
  ) {
    final h = _handle;
    if (h == null) return RtkStatus.errInvalidArg;
    return RtkCoreBindings.instance.serialImuHistoryDecimateChart(
      h,
      kind.index,
      seconds,
      plotLeft,
      plotTop,
      plotWidth,
      plotHeight,
      outResult,
    );
  }

  // ---------------------------------------------------------------------------
  // Native C++20 Satellite Pipeline (Zero per-line $GPGSV String allocation!)
  // ---------------------------------------------------------------------------

  void setNativeSatelliteEnabled(bool enabled) {
    if (_nativeSatelliteEnabled == enabled) return;
    _nativeSatelliteEnabled = enabled;
    _syncConsumers();
  }

  void clearNativeSatellites() {
    final h = _handle;
    if (h != null) RtkCoreBindings.instance.serialSatelliteClear(h);
  }

  bool pruneNativeSatellites({Duration timeout = const Duration(seconds: 3)}) {
    final h = _handle;
    if (h == null) return false;
    final changed = RtkCoreBindings.instance.serialSatellitePruneStale(
      h,
      DateTime.now().millisecondsSinceEpoch,
      timeout.inMilliseconds,
    );
    return changed != 0;
  }

  /// Polls the native `RtkSatelliteTracker` owned by `RtkSerialPort`.
  /// Returns `null` when `lastRevision` already matches the native revision.
  ({
    int revision,
    int total,
    DateTime? lastUpdate,
    List<int> countsPerSystem,
    Pointer<RtkSatelliteRecordStruct> records,
  })?
  pollNativeSatelliteSnapshot(int lastRevision) {
    final h = _handle;
    if (h == null) return null;
    final rc = RtkCoreBindings.instance.serialSatelliteSnapshot(
      h,
      _outSatsPtr,
      _outSatCountsPtr,
      _outSatTotalPtr,
      _outSatRevPtr,
      _outSatLastMsPtr,
    );
    if (rc != RtkStatus.ok) return null;
    final rev = _outSatRevPtr.value;
    if (rev == lastRevision) return null;
    final lastMs = _outSatLastMsPtr.value;
    return (
      revision: rev,
      total: _outSatTotalPtr.value,
      lastUpdate: lastMs > 0
          ? DateTime.fromMillisecondsSinceEpoch(lastMs)
          : null,
      countsPerSystem: List<int>.from(_outSatCountsPtr.asTypedList(6)),
      records: _outSatsPtr.value,
    );
  }

  /// Locks the port for exclusive firmware update I/O and diverts all RX bytes
  /// to [onData]. Returns `false` if the port is closed or already locked.
  bool acquireFirmwareUpdateLock(
    void Function(Uint8List data) onData, {
    void Function(Object error)? onError,
  }) {
    final h = _handle;
    if (!_isOpen || h == null || isLockedForFirmwareUpdate) return false;
    if (RtkCoreBindings.instance.serialAcquireFwLock(h) == 0) return false;
    _exclusiveRxHandler = onData;
    _exclusiveErrorHandler = onError;
    lockedForFirmwareUpdate.value = true;
    return true;
  }

  /// Releases the exclusive firmware update lock and resumes normal stream fan-out.
  void releaseFirmwareUpdateLock() {
    final h = _handle;
    if (h != null) {
      RtkCoreBindings.instance.serialReleaseFwLock(h);
    }
    _exclusiveRxHandler = null;
    _exclusiveErrorHandler = null;
    if (lockedForFirmwareUpdate.value) {
      lockedForFirmwareUpdate.value = false;
    }
  }

  @visibleForTesting
  void attachOpenPortForTest({
    required String portName,
    int baudRate = 115200,
    void Function(Uint8List data)? onWrite,
  }) {
    if (_currentPortName != null) {
      _activeServices.remove(_currentPortName);
    }
    final h = RtkCoreBindings.instance.serialCreateVirtual(baudRate);
    if (h == nullptr) {
      throw StateError('Failed to create virtual RtkSerialPort');
    }
    _attachHandle(h, isVirtual: true);
    _currentPortName = portName;
    _baudRate = baudRate;
    _testWriteHandler = onWrite;
    _isOpen = true;
    _activeServices[portName] = this;
    connectedServices.value = _activeServices.values.toList();
  }

  @visibleForTesting
  void detachOpenPortForTest() {
    releaseFirmwareUpdateLock();
    _testWriteHandler = null;
    if (_currentPortName != null) {
      _activeServices.remove(_currentPortName);
      _currentPortName = null;
    }
    _destroyHandle();
    _isOpen = false;
    connectedServices.value = _activeServices.values.toList();
  }

  @visibleForTesting
  void injectRxBytesForTest(Uint8List data) {
    final h = _handle;
    if (h == null || data.isEmpty) return;
    _ensureTxScratch(data.length);
    _txScratch.asTypedList(data.length).setRange(0, data.length, data);
    RtkCoreBindings.instance.serialInjectRx(h, _txScratch, data.length);
    _drainNativeRx();
  }

  @visibleForTesting
  void setLockedForFirmwareUpdateForTest(bool locked) {
    lockedForFirmwareUpdate.value = locked;
  }

  void setBaudRate(int newBaudRate) {
    final h = _handle;
    if (!_isOpen || h == null) {
      throw StateError('串口未打开，无法切换波特率');
    }
    if (_baudRate == newBaudRate) return;
    withRtkArena((arena) {
      final err = arena.allocBytes<Char>(256);
      final rc = RtkCoreBindings.instance.serialSetBaudRate(
        h,
        newBaudRate,
        err,
        256,
      );
      if (rc != RtkStatus.ok) {
        final msg = RtkNativeMemory.fromNativeCStr(err);
        throw SerialPortError(msg.isEmpty ? '切换波特率失败' : msg, rc);
      }
    });
    _baudRate = newBaudRate;
  }

  int writeBlocking(Uint8List data, {int timeoutMs = 1000}) {
    final h = _handle;
    if (!_isOpen || h == null) {
      throw StateError('串口未打开，无法写入数据');
    }
    if (data.isEmpty) return 0;
    _ensureTxScratch(data.length);
    _txScratch.asTypedList(data.length).setRange(0, data.length, data);
    return withRtkArena((arena) {
      final err = arena.allocBytes<Char>(256);
      final rc = RtkCoreBindings.instance.serialWriteBlocking(
        h,
        _txScratch,
        data.length,
        timeoutMs,
        _writtenPtr,
        err,
        256,
      );
      if (rc != RtkStatus.ok) {
        final msg = RtkNativeMemory.fromNativeCStr(err);
        throw SerialPortError(msg.isEmpty ? '串口写入失败' : msg, rc);
      }
      return _writtenPtr.value;
    });
  }

  void drainTx() {
    final h = _handle;
    if (_isOpen && h != null) {
      RtkCoreBindings.instance.serialDrainTx(h);
    }
  }

  void flushInput() {
    final h = _handle;
    if (_isOpen && h != null) {
      RtkCoreBindings.instance.serialFlushInput(h);
    }
  }

  void open(String portName, int baudRate, bool rts, bool dtr) {
    if (_isOpen) close();
    final handle = withRtkArena((arena) {
      final pName = arena.toUtf8(portName);
      final err = arena.allocBytes<Char>(256);
      final h = RtkCoreBindings.instance.serialOpen(
        pName,
        baudRate,
        rts ? 1 : 0,
        dtr ? 1 : 0,
        err,
        256,
      );
      if (h == nullptr) {
        final msg = RtkNativeMemory.fromNativeCStr(err);
        throw SerialPortError(msg.isEmpty ? 'Failed to open port' : msg);
      }
      return h;
    });

    _attachHandle(handle, isVirtual: false);
    _currentPortName = portName;
    _baudRate = baudRate;
    _activeServices[portName] = this;
    _textConversionSink = const Utf8Decoder(
      allowMalformed: true,
    ).startChunkedConversion(_SafeSink(_textStreamController));
    _isOpen = true;
    _startPolling();
    connectedServices.value = _activeServices.values.toList();
  }

  void _startPolling() {
    _pollTimer?.cancel();
    _pollTimer = Timer.periodic(
      const Duration(milliseconds: 12),
      (_) => _drainNativeRx(),
    );
  }

  void _drainNativeRx() {
    final h = _handle;
    if (_disposed || h == null) return;
    final rc = RtkCoreBindings.instance.serialPollRx(h, _batchPtr);
    if (rc != RtkStatus.ok) return;
    final b = _batchPtr.ref;

    if (b.rawLen > 0 && b.rawData != nullptr) {
      final exclusive = _exclusiveRxHandler;
      if (exclusive != null) {
        exclusive(Uint8List.fromList(b.rawData.asTypedList(b.rawLen)));
      } else {
        final needRaw = _dataStreamController.hasListener;
        final needText = _textStreamController.hasListener;
        if (needRaw || needText) {
          final bytes = Uint8List.fromList(b.rawData.asTypedList(b.rawLen));
          if (needRaw && !_dataStreamController.isClosed) {
            _dataStreamController.add(bytes);
          }
          if (needText) {
            _textConversionSink?.add(bytes);
          }
        }
      }
    }

    if (b.imuCount > 0 &&
        b.imuFrames != nullptr &&
        _imuStreamController.hasListener &&
        !_imuStreamController.isClosed) {
      final frames = b.imuFrames;
      for (var i = 0; i < b.imuCount; i++) {
        _imuStreamController.add(ImuData.fromNativeStruct(frames[i]));
      }
    }

    if (b.lineCount > 0 &&
        b.lineBuf != nullptr &&
        _lineStreamController.hasListener &&
        !_lineStreamController.isClosed) {
      final offsets = b.lineOffsets;
      final lengths = b.lineLengths;
      for (var i = 0; i < b.lineCount; i++) {
        final line = RtkNativeMemory.fromNativeCStr(
          b.lineBuf + offsets[i],
          lengths[i],
        );
        if (line.isNotEmpty) {
          _lineStreamController.add(line);
        }
      }
    }

    if (b.hasError != 0 && _isOpen) {
      final errMsg = b.errorMsg != nullptr && b.errorLen > 0
          ? RtkNativeMemory.fromNativeCStr(b.errorMsg, b.errorLen)
          : 'Serial port error';
      final error = SerialPortError(errMsg);
      final exclusiveError = _exclusiveErrorHandler;
      close(force: true);
      exclusiveError?.call(error);
      if (!_dataStreamController.isClosed) _dataStreamController.addError(error);
      if (!_lineStreamController.isClosed) _lineStreamController.addError(error);
      if (!_textStreamController.isClosed) _textStreamController.addError(error);
    }
  }

  void close({bool force = false}) {
    if (isLockedForFirmwareUpdate && !force) {
      throw StateError('串口正在进行固件升级，请先停止升级后再关闭串口');
    }
    if (force) {
      releaseFirmwareUpdateLock();
    }
    _pollTimer?.cancel();
    _pollTimer = null;
    _saveFilePath = null;
    if (_currentPortName != null) {
      _activeServices.remove(_currentPortName);
      _currentPortName = null;
      connectedServices.value = _activeServices.values.toList();
    }
    final h = _handle;
    if (h != null) {
      RtkCoreBindings.instance.serialClose(h);
    }
    _destroyHandle();
    _textConversionSink?.close();
    _textConversionSink = null;
    _isOpen = false;
  }

  int write(Uint8List data) {
    if (isLockedForFirmwareUpdate) return 0;
    if (!_isOpen || data.isEmpty) return 0;
    if (_isVirtual && _testWriteHandler != null) {
      _testWriteHandler!(data);
      final h = _handle;
      if (h != null) {
        _ensureTxScratch(data.length);
        _txScratch.asTypedList(data.length).setRange(0, data.length, data);
        RtkCoreBindings.instance.serialWrite(
          h,
          _txScratch,
          data.length,
          _writtenPtr,
          nullptr,
          0,
        );
      }
      return data.length;
    }
    final h = _handle;
    if (h == null) return 0;
    _ensureTxScratch(data.length);
    _txScratch.asTypedList(data.length).setRange(0, data.length, data);
    final rc = withRtkArena((arena) {
      final err = arena.allocBytes<Char>(256);
      final status = RtkCoreBindings.instance.serialWrite(
        h,
        _txScratch,
        data.length,
        _writtenPtr,
        err,
        256,
      );
      if (status != RtkStatus.ok) {
        final msg = RtkNativeMemory.fromNativeCStr(err);
        close();
        throw SerialPortError(msg.isEmpty ? '串口写入失败' : msg, status);
      }
      return _writtenPtr.value;
    });
    return rc;
  }

  Future<void> startSavingToFile(String filePath) async {
    final h = _handle;
    if (h == null) throw StateError('串口未打开，无法保存文件');
    withRtkArena((arena) {
      final pPath = arena.toUtf8(filePath);
      final err = arena.allocBytes<Char>(256);
      final rc = RtkCoreBindings.instance.serialStartSave(h, pPath, err, 256);
      if (rc != RtkStatus.ok) {
        final msg = RtkNativeMemory.fromNativeCStr(err);
        throw SerialPortError(msg.isEmpty ? '无法打开保存文件' : msg, rc);
      }
    });
    _saveFilePath = filePath;
  }

  Future<void> stopSavingToFile() async {
    final h = _handle;
    if (h != null) {
      RtkCoreBindings.instance.serialStopSave(h);
    }
    _saveFilePath = null;
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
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
    if (!_controller.isClosed) _controller.add(data);
  }

  @override
  void close() {}
}
