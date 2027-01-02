import 'dart:async';
import 'dart:ffi';
import 'dart:io';

import 'package:flutter/foundation.dart';

import 'native/rtk_core_bindings.dart';
import 'native/rtk_ffi_memory.dart';
import 'serial_service.dart';
import 'xmodem_transfer.dart';

/// Standard GNSS chip presets matching PISA's bootloader UI configuration.
enum FirmwareChipPreset {
  autoFromBoot('自动 (BOOT 头)', null, null, null),
  delos('Delos', 'DLS', 'Delos >', 460800),
  panda('Panda', 'P^D', 'TA6000 >', 115200),
  iolcus('Iolcus', 'I0L', 'IOLCUS >', 115200),
  custom('自定义', '', '', 115200);

  const FirmwareChipPreset(
    this.label,
    this.defaultHeader,
    this.defaultAck,
    this.defaultBaudRate,
  );

  final String label;
  final String? defaultHeader;
  final String? defaultAck;
  final int? defaultBaudRate;
}

/// Update command mode corresponding to PISA's radio buttons (plus custom CLI).
enum FirmwareUpdateMode {
  receiverFirmware('接收机固件 (xmodem pkg)', 'xmodem pkg'),
  authorizationFile('授权文件 (xmodem auth)', 'xmodem auth'),
  customCommand('自定义命令', 'xmodem pkg');

  const FirmwareUpdateMode(this.label, this.defaultCommand);

  final String label;
  final String defaultCommand;
}

/// The 7-step firmware update state machine modeled after PISA.
enum FirmwareUpdateStep {
  idle(0, '空闲'),
  waitReset(1, '等待复位与 ROM 握手'),
  transferLoader(2, '传输二阶段 Loader'),
  waitLoaderStart(3, '切高速波特率并等待提示符'),
  waitPkgPrompt(4, '等待进入 XMODEM 接收'),
  transferPackage(5, '传输固件包'),
  waitFlash(6, '等待芯片擦写 Flash'),
  finish(7, '升级完成');

  const FirmwareUpdateStep(this.value, this.label);

  final int value;
  final String label;
}

/// Configurable timings for [FirmwareUpdateEngine].
///
/// Default values strictly match PISA's `CDownloadFirmware` and `CXmodem`.
class FirmwareUpdateTimings {
  const FirmwareUpdateTimings({
    this.tickInterval = const Duration(milliseconds: 10),
    this.autoResetPeriodTicks = 100,
    this.autoResetBurstTicks = 3,
    this.loaderStartDelayTicks = 100,
    this.promptWindowTicks = 20,
    this.maxPromptRetries = 10,
    this.waitXmodemTimeoutTicks = 200,
    this.flashTimeoutTicks = 30000,
    this.flashProgressReportTicks = 100,
    this.xmodemByteTimeout = const Duration(milliseconds: 2000),
    this.xmodemMaxRetries = 10,
    this.romBaudRate = kDefaultRomBaudRate,
  });

  final Duration tickInterval;
  final int autoResetPeriodTicks;
  final int autoResetBurstTicks;
  final int loaderStartDelayTicks;
  final int promptWindowTicks;
  final int maxPromptRetries;
  final int waitXmodemTimeoutTicks;
  final int flashTimeoutTicks;
  final int flashProgressReportTicks;
  final Duration xmodemByteTimeout;
  final int xmodemMaxRetries;
  final int romBaudRate;
}

/// Parameters for a single firmware update execution.
class FirmwareUpdateConfig {
  const FirmwareUpdateConfig({
    required this.loaderBytes,
    required this.firmwareBytes,
    this.chipPreset = FirmwareChipPreset.autoFromBoot,
    this.headerString = '',
    this.ackString = '',
    this.fallbackTargetBaudRate = kDefaultRomBaudRate,
    this.autoResetEnabled = false,
    this.autoResetCommand = r'$KMDSOFTRST',
    this.blCommand = 'xmodem pkg',
    this.mode = FirmwareUpdateMode.receiverFirmware,
    this.authCode = '',
    this.padExactMultiple = false,
  });

  final Uint8List loaderBytes;
  final Uint8List firmwareBytes;
  final FirmwareChipPreset chipPreset;
  final String headerString;
  final String ackString;
  final int fallbackTargetBaudRate;
  final bool autoResetEnabled;
  final String autoResetCommand;
  final String blCommand;
  final FirmwareUpdateMode mode;
  final String authCode;
  final bool padExactMultiple;
}

/// Snapshot emitted whenever the update state machine advances.
class FirmwareUpdateProgress {
  const FirmwareUpdateProgress({
    required this.step,
    required this.percent,
    required this.dwellMs,
    this.statusMessage,
  });

  final FirmwareUpdateStep step;
  final int percent;
  final int dwellMs;
  final String? statusMessage;
}

/// Final outcome returned by [FirmwareUpdateEngine.run].
class FirmwareUpdateResult {
  const FirmwareUpdateResult({
    required this.succeeded,
    required this.cancelled,
    required this.finalStep,
    required this.finalPercent,
    this.errorMessage,
    this.parsedBootLoader,
  });

  final bool succeeded;
  final bool cancelled;
  final FirmwareUpdateStep finalStep;
  final int finalPercent;
  final String? errorMessage;
  final BootLoaderImage? parsedBootLoader;
}

/// Formats a raw serial RX/TX byte buffer for PISA-style monitor output via C++20.
String formatSerialMonitorBytes(Uint8List data, {required bool isSend}) {
  return withRtkArena((arena) {
    final inPtr = data.isEmpty ? nullptr : arena.copyUint8List(data);
    final outPtr = arena.allocBytes<Char>(128);
    final outLen = arena.allocBytes<Size>(sizeOf<Size>());
    final rc = RtkCoreBindings.instance.formatSerialMonitorBytes(
      inPtr,
      data.length,
      isSend ? 1 : 0,
      outPtr,
      128,
      outLen,
    );
    if (rc != RtkStatus.ok) return '';
    return RtkNativeMemory.fromNativeCStr(outPtr, outLen.value);
  });
}

/// Adapts an open [SerialService] to [FirmwareSerialTransport].
class SerialServiceFirmwareTransport implements FirmwareSerialTransport {
  SerialServiceFirmwareTransport(
    this._service, {
    required bool ownsService,
    this.onMonitor,
  }) : _ownsService = ownsService,
       initialBaudRate = _service.baudRate,
       _currentBaudRate = _service.baudRate {
    final locked = _service.acquireFirmwareUpdateLock(
      _handleRx,
      onError: _handleError,
    );
    if (!locked) {
      throw StateError('无法锁定串口进行固件升级（串口未打开或正在升级中）');
    }
  }

  SerialService get service => _service;
  final SerialService _service;
  final bool _ownsService;
  final void Function(String line)? onMonitor;
  final StreamController<Uint8List> _rxController =
      StreamController<Uint8List>.broadcast();

  @override
  final int initialBaudRate;

  int _currentBaudRate;
  bool _disposed = false;

  @override
  int get currentBaudRate => _currentBaudRate;

  @override
  Stream<Uint8List> get rxStream => _rxController.stream;

  void _handleRx(Uint8List data) {
    if (_disposed || _rxController.isClosed) return;
    onMonitor?.call(formatSerialMonitorBytes(data, isSend: false));
    _rxController.add(data);
  }

  void _handleError(Object error) {
    if (_disposed || _rxController.isClosed) return;
    _rxController.addError(error);
  }

  @override
  Future<void> write(Uint8List data) async {
    if (_disposed) return;
    _service.writeBlocking(data);
    onMonitor?.call(formatSerialMonitorBytes(data, isSend: true));
  }

  @override
  Future<void> drainTx() async {
    if (_disposed) return;
    _service.drainTx();
  }

  @override
  Future<void> flushInput() async {
    if (_disposed) return;
    _service.flushInput();
  }

  @override
  Future<void> setBaudRate(int baudRate) async {
    if (_disposed) return;
    if (_currentBaudRate == baudRate) return;
    _service.setBaudRate(baudRate);
    _currentBaudRate = baudRate;
    onMonitor?.call('[Baud]$baudRate');
  }

  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    _service.releaseFirmwareUpdateLock();
    if (_ownsService) {
      try {
        _service.close(force: true);
      } catch (_) {}
      _service.dispose();
    }
    await _rxController.close();
  }
}

/// Core 7-step firmware update state machine backed by C++20 `rtk_core`.
///
/// Uses a single C++20 state machine (`RtkFwStateMachine`) with two drivers:
/// 1. Native `std::thread` (`RtkFwJob`) for real OS serial ports.
/// 2. Tick-driven FFI (`rtk_fw_sm_step`) for mock/test [FirmwareSerialTransport].
class FirmwareUpdateEngine {
  FirmwareUpdateEngine(
    this._transport, {
    this.timings = const FirmwareUpdateTimings(),
    this.onProgress,
    this.onLog,
  });

  final FirmwareSerialTransport _transport;
  final FirmwareUpdateTimings timings;
  final void Function(FirmwareUpdateProgress progress)? onProgress;
  final void Function(String message)? onLog;

  bool _cancelled = false;
  Pointer<RtkFwStateMachineHandle>? _sm;
  Pointer<RtkFwJobHandle>? _job;

  /// Requests cancellation as soon as possible, including interrupting XMODEM waits.
  void cancel() {
    _cancelled = true;
    final sm = _sm;
    if (sm != null && sm != nullptr) {
      RtkCoreBindings.instance.fwSmCancel(sm);
    }
    final job = _job;
    if (job != null && job != nullptr) {
      RtkCoreBindings.instance.fwJobCancel(job);
    }
  }

  static FirmwareUpdateStep _stepFromInt(int v) => switch (v) {
    1 => FirmwareUpdateStep.waitReset,
    2 => FirmwareUpdateStep.transferLoader,
    3 => FirmwareUpdateStep.waitLoaderStart,
    4 => FirmwareUpdateStep.waitPkgPrompt,
    5 => FirmwareUpdateStep.transferPackage,
    6 => FirmwareUpdateStep.waitFlash,
    7 => FirmwareUpdateStep.finish,
    _ => FirmwareUpdateStep.idle,
  };

  static BootLoaderImage _bootFromNative(
    RtkBootHeaderInfoStruct info,
    Uint8List rawLoader,
  ) {
    if (info.hasBootHeader == 0) {
      return BootLoaderImage(
        hasBootHeader: false,
        headerString: null,
        baudCode: null,
        targetBaudRate: null,
        ackString: null,
        versionString: '',
        payload: rawLoader,
      );
    }
    return BootLoaderImage(
      hasBootHeader: true,
      headerString: RtkNativeMemory.fromNativeUtf8Fixed(info.headerString, 32),
      baudCode: info.baudCode,
      targetBaudRate: info.targetBaudRate,
      ackString: RtkNativeMemory.fromNativeUtf8Fixed(info.ackString, 32),
      versionString: RtkNativeMemory.fromNativeUtf8Fixed(info.versionString, 64),
      payload: Uint8List.sublistView(rawLoader, info.payloadOffset),
    );
  }

  void _fillConfigAndTimings(
    RtkArena arena,
    FirmwareUpdateConfig config,
    Pointer<RtkFwConfigStruct> cfgPtr,
    Pointer<RtkFwTimingsStruct> tPtr,
  ) {
    final c = cfgPtr.ref;
    c.loaderBytes = config.loaderBytes.isEmpty
        ? nullptr
        : arena.copyUint8List(config.loaderBytes);
    c.loaderLen = config.loaderBytes.length;
    c.firmwareBytes = config.firmwareBytes.isEmpty
        ? nullptr
        : arena.copyUint8List(config.firmwareBytes);
    c.firmwareLen = config.firmwareBytes.length;
    c.headerString = arena.toUtf8(config.headerString);
    c.ackString = arena.toUtf8(config.ackString);
    c.fallbackTargetBaud = config.fallbackTargetBaudRate;
    c.initialBaudRate = _transport.initialBaudRate;
    c.autoResetEnabled = config.autoResetEnabled ? 1 : 0;
    c.mode = config.mode.index;
    c.autoResetCommand = arena.toUtf8(config.autoResetCommand);
    c.blCommand = arena.toUtf8(config.blCommand);
    c.authCode = arena.toUtf8(config.authCode);
    c.padExactMultiple = config.padExactMultiple ? 1 : 0;

    final t = tPtr.ref;
    t.tickIntervalMs = timings.tickInterval.inMilliseconds;
    t.autoResetPeriodTicks = timings.autoResetPeriodTicks;
    t.autoResetBurstTicks = timings.autoResetBurstTicks;
    t.loaderStartDelayTicks = timings.loaderStartDelayTicks;
    t.promptWindowTicks = timings.promptWindowTicks;
    t.maxPromptRetries = timings.maxPromptRetries;
    t.waitXmodemTimeoutTicks = timings.waitXmodemTimeoutTicks;
    t.flashTimeoutTicks = timings.flashTimeoutTicks;
    t.flashProgressReportTicks = timings.flashProgressReportTicks;
    t.xmodemByteTimeoutMs = timings.xmodemByteTimeout.inMilliseconds;
    t.xmodemMaxRetries = timings.xmodemMaxRetries;
    t.romBaudRate = timings.romBaudRate;
  }

  void _dispatchEvents(RtkFwPollResultStruct p) {
    if (p.progressCount > 0 && p.progress != nullptr) {
      for (var i = 0; i < p.progressCount; i++) {
        final pm = p.progress[i];
        onProgress?.call(
          FirmwareUpdateProgress(
            step: _stepFromInt(pm.step),
            percent: pm.percent,
            dwellMs: pm.dwellMs,
            statusMessage: null,
          ),
        );
      }
    }
    if (p.logCount > 0 && p.logBuf != nullptr) {
      for (var i = 0; i < p.logCount; i++) {
        onLog?.call(
          RtkNativeMemory.fromNativeCStr(
            p.logBuf + p.logOffsets[i],
            p.logLengths[i],
          ),
        );
      }
    }
  }

  FirmwareUpdateResult _resultFromNative(
    RtkFwResultMetaStruct r,
    Uint8List rawLoader,
  ) {
    final errStr = (r.errorMsg != nullptr && r.errorLen > 0)
        ? RtkNativeMemory.fromNativeCStr(r.errorMsg, r.errorLen)
        : null;
    return FirmwareUpdateResult(
      succeeded: r.succeeded != 0,
      cancelled: r.cancelled != 0,
      finalStep: _stepFromInt(r.finalStep),
      finalPercent: r.finalPercent,
      errorMessage: errStr,
      parsedBootLoader: _bootFromNative(r.bootInfo, rawLoader),
    );
  }

  /// Runs the complete two-stage firmware update sequence.
  Future<FirmwareUpdateResult> run(FirmwareUpdateConfig config) async {
    _cancelled = false;

    final transport = _transport;
    if (transport is SerialServiceFirmwareTransport &&
        transport.service.isRealNativePort &&
        transport.service.nativeHandle != null) {
      return _runNativeSerial(transport, config);
    }
    return _runTickDriven(config);
  }

  Future<FirmwareUpdateResult> _runNativeSerial(
    SerialServiceFirmwareTransport transport,
    FirmwareUpdateConfig config,
  ) async {
    // Release Dart-side exclusive lock so C++20 job can lock directly.
    final svc = transport.service;
    final onMonitor = transport.onMonitor;
    svc.releaseFirmwareUpdateLock();

    final job = withRtkArena((arena) {
      final cfgPtr = arena.allocBytes<RtkFwConfigStruct>(
        sizeOf<RtkFwConfigStruct>(),
      );
      final tPtr = arena.allocBytes<RtkFwTimingsStruct>(
        sizeOf<RtkFwTimingsStruct>(),
      );
      final errPtr = arena.allocBytes<Char>(256);
      _fillConfigAndTimings(arena, config, cfgPtr, tPtr);
      final h = RtkCoreBindings.instance.fwJobStartSerial(
        svc.nativeHandle!,
        cfgPtr,
        tPtr,
        errPtr,
        256,
      );
      if (h == nullptr) {
        final msg = RtkNativeMemory.fromNativeCStr(errPtr);
        throw StateError(msg.isEmpty ? '无法启动原生固件升级线程' : msg);
      }
      return h;
    });
    _job = job;
    final pollPtr = RtkNativeMemory.alloc<RtkFwPollResultStruct>(
      sizeOf<RtkFwPollResultStruct>(),
    );
    try {
      while (true) {
        RtkCoreBindings.instance.fwJobPoll(job, pollPtr);
        final p = pollPtr.ref;
        _dispatchEvents(p);
        if (onMonitor != null && p.monitorCount > 0 && p.monitorBuf != nullptr) {
          for (var i = 0; i < p.monitorCount; i++) {
            onMonitor(
              RtkNativeMemory.fromNativeCStr(
                p.monitorBuf + p.monitorOffsets[i],
                p.monitorLengths[i],
              ),
            );
          }
        }
        if (p.result.finished != 0) {
          return _resultFromNative(p.result, config.loaderBytes);
        }
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
    } finally {
      _job = null;
      RtkCoreBindings.instance.fwJobDestroy(job);
      RtkNativeMemory.free(pollPtr);
    }
  }

  Future<FirmwareUpdateResult> _runTickDriven(
    FirmwareUpdateConfig config,
  ) async {
    final sm = withRtkArena((arena) {
      final cfgPtr = arena.allocBytes<RtkFwConfigStruct>(
        sizeOf<RtkFwConfigStruct>(),
      );
      final tPtr = arena.allocBytes<RtkFwTimingsStruct>(
        sizeOf<RtkFwTimingsStruct>(),
      );
      _fillConfigAndTimings(arena, config, cfgPtr, tPtr);
      return RtkCoreBindings.instance.fwSmCreate(cfgPtr, tPtr);
    });
    if (sm == nullptr) {
      return const FirmwareUpdateResult(
        succeeded: false,
        cancelled: false,
        finalStep: FirmwareUpdateStep.idle,
        finalPercent: 0,
        errorMessage: '无法创建固件升级状态机',
      );
    }
    _sm = sm;

    final pollPtr = RtkNativeMemory.alloc<RtkFwPollResultStruct>(
      sizeOf<RtkFwPollResultStruct>(),
    );
    final tickMs = timings.tickInterval.inMilliseconds <= 0
        ? 1
        : timings.tickInterval.inMilliseconds;
    var elapsedMs = 0;

    final rxSub = _transport.rxStream.listen(
      (chunk) {
        if (chunk.isEmpty || _sm == null) return;
        withRtkArena((arena) {
          RtkCoreBindings.instance.fwSmFeedRx(
            sm,
            arena.copyUint8List(chunk),
            chunk.length,
            elapsedMs,
          );
        });
      },
      onError: (Object error) {
        if (_sm == null) return;
        withRtkArena((arena) {
          final (ptr, len) = arena.toUtf8WithLen(error.toString());
          RtkCoreBindings.instance.fwSmSetError(sm, ptr, len);
        });
      },
    );

    try {
      while (true) {
        if (_cancelled) {
          RtkCoreBindings.instance.fwSmCancel(sm);
        }
        final done = RtkCoreBindings.instance.fwSmStep(sm, elapsedMs);
        RtkCoreBindings.instance.fwSmPoll(sm, pollPtr);
        final p = pollPtr.ref;

        // Execute emitted transport actions in exact order.
        if (p.actionCount > 0 && p.actions != nullptr) {
          for (var i = 0; i < p.actionCount; i++) {
            final a = p.actions[i];
            try {
              switch (a.kind) {
                case RtkFwActionType.write:
                  if (a.length > 0 && p.txBuf != nullptr) {
                    final bytes = Uint8List.fromList(
                      (p.txBuf + a.offset).asTypedList(a.length),
                    );
                    await _transport.write(bytes);
                  }
                case RtkFwActionType.drainTx:
                  await _transport.drainTx();
                case RtkFwActionType.flushInput:
                  await _transport.flushInput();
                case RtkFwActionType.setBaud:
                  await _transport.setBaudRate(a.value);
              }
            } catch (e) {
              withRtkArena((arena) {
                final (ptr, len) = arena.toUtf8WithLen(e.toString());
                RtkCoreBindings.instance.fwSmSetError(sm, ptr, len);
              });
            }
          }
        }

        _dispatchEvents(p);

        if (done != 0 || p.result.finished != 0) {
          return _resultFromNative(p.result, config.loaderBytes);
        }

        await Future<void>.delayed(timings.tickInterval);
        elapsedMs += tickMs;
      }
    } finally {
      _sm = null;
      unawaited(rxSub.cancel());
      RtkCoreBindings.instance.fwSmDestroy(sm);
      RtkNativeMemory.free(pollPtr);
    }
  }
}

/// Factory returning a transport wrapper and an async disposer for cleanup.
typedef FirmwareTransportFactory =
    Future<({FirmwareSerialTransport transport, Future<void> Function() close})>
    Function({
      required String portName,
      required int baudRate,
      required void Function(String line) onMonitor,
    });

/// ViewModel/controller backing `FirmwareUpdatePage`.
class FirmwareUpdateController extends ChangeNotifier {
  FirmwareUpdateController({FirmwareTransportFactory? transportFactory})
    : _transportFactory = transportFactory ?? _defaultTransportFactory;

  static const int maxStepLogs = 300;
  static const int maxMonitorLogs = 500;

  final FirmwareTransportFactory _transportFactory;

  bool _disposed = false;
  bool _isUpdating = false;
  FirmwareUpdateEngine? _engine;

  // Target serial configuration.
  String? _selectedPort;
  int _initialBaudRate = kDefaultRomBaudRate;

  // Selected files and parsed loader metadata.
  String? _loaderPath;
  Uint8List? _loaderBytes;
  BootLoaderImage? _parsedBootLoader;
  String? _loaderError;

  String? _firmwarePath;
  Uint8List? _firmwareBytes;
  String? _firmwareError;

  // Protocol and reset options.
  FirmwareUpdateMode _mode = FirmwareUpdateMode.receiverFirmware;
  String _blCommand = FirmwareUpdateMode.receiverFirmware.defaultCommand;
  String _authCode = '';
  FirmwareChipPreset _chipPreset = FirmwareChipPreset.autoFromBoot;
  String _headerString = '';
  String _ackString = '';
  int _fallbackTargetBaudRate = kDefaultRomBaudRate;
  bool _autoResetEnabled = false;
  String _autoResetCommand = r'$KMDSOFTRST';

  // Progress & logs.
  FirmwareUpdateStep _currentStep = FirmwareUpdateStep.idle;
  int _progressPercent = 0;
  String? _lastError;
  FirmwareUpdateResult? _lastResult;
  final Map<FirmwareUpdateStep, int> _stepDwellMs = {};
  final List<String> _stepLogs = [];
  final List<String> _monitorLogs = [];

  bool get isUpdating => _isUpdating;
  String? get selectedPort => _selectedPort;
  int get initialBaudRate => _initialBaudRate;

  String? get loaderPath => _loaderPath;
  Uint8List? get loaderBytes => _loaderBytes;
  BootLoaderImage? get parsedBootLoader => _parsedBootLoader;
  String? get loaderError => _loaderError;

  String? get firmwarePath => _firmwarePath;
  Uint8List? get firmwareBytes => _firmwareBytes;
  String? get firmwareError => _firmwareError;

  FirmwareUpdateMode get mode => _mode;
  String get blCommand => _blCommand;
  String get authCode => _authCode;
  FirmwareChipPreset get chipPreset => _chipPreset;
  String get headerString => _headerString;
  String get ackString => _ackString;
  int get fallbackTargetBaudRate => _fallbackTargetBaudRate;
  bool get autoResetEnabled => _autoResetEnabled;
  String get autoResetCommand => _autoResetCommand;

  FirmwareUpdateStep get currentStep => _currentStep;
  int get progressPercent => _progressPercent;
  String? get lastError => _lastError;
  FirmwareUpdateResult? get lastResult => _lastResult;
  Map<FirmwareUpdateStep, int> get stepDwellMs => Map.unmodifiable(_stepDwellMs);
  List<String> get stepLogs => List.unmodifiable(_stepLogs);
  List<String> get monitorLogs => List.unmodifiable(_monitorLogs);

  bool get bootHeaderOverridesChipFields =>
      _parsedBootLoader?.hasBootHeader ?? false;

  String get effectiveHeader => bootHeaderOverridesChipFields
      ? (_parsedBootLoader!.headerString ?? '')
      : _headerString;

  String get effectiveAck => bootHeaderOverridesChipFields
      ? (_parsedBootLoader!.ackString ?? '')
      : _ackString;

  int get effectiveTargetBaudRate => bootHeaderOverridesChipFields
      ? (_parsedBootLoader!.targetBaudRate ?? kDefaultRomBaudRate)
      : _fallbackTargetBaudRate;

  bool get canStart =>
      !_isUpdating &&
      _selectedPort != null &&
      _selectedPort!.isNotEmpty &&
      _loaderBytes != null &&
      _loaderError == null &&
      _firmwareBytes != null &&
      _firmwareError == null;

  static Future<
    ({FirmwareSerialTransport transport, Future<void> Function() close})
  >
  _defaultTransportFactory({
    required String portName,
    required int baudRate,
    required void Function(String line) onMonitor,
  }) async {
    final existing = SerialService.getActiveService(portName);
    if (existing != null && existing.isOpen) {
      final transport = SerialServiceFirmwareTransport(
        existing,
        ownsService: false,
        onMonitor: onMonitor,
      );
      return (transport: transport, close: transport.dispose);
    }

    final temporary = SerialService.create();
    temporary.open(portName, baudRate, false, false);
    final transport = SerialServiceFirmwareTransport(
      temporary,
      ownsService: true,
      onMonitor: onMonitor,
    );
    return (transport: transport, close: transport.dispose);
  }

  void _safeNotify() {
    if (!_disposed) {
      notifyListeners();
    }
  }

  void selectPort(String? portName) {
    if (_isUpdating || _selectedPort == portName) return;
    _selectedPort = portName;
    final active = portName == null
        ? null
        : SerialService.getActiveService(portName);
    if (active != null && active.isOpen) {
      _initialBaudRate = active.baudRate;
    }
    _safeNotify();
  }

  void setInitialBaudRate(int baudRate) {
    if (_isUpdating || _initialBaudRate == baudRate) return;
    _initialBaudRate = baudRate;
    _safeNotify();
  }

  /// Syncs the displayed initial baud rate to an already-open serial service.
  void syncConnectedBaudRate(int baudRate) {
    if (_isUpdating || _initialBaudRate == baudRate) return;
    _initialBaudRate = baudRate;
    _safeNotify();
  }

  void setMode(FirmwareUpdateMode mode) {
    if (_isUpdating || _mode == mode) return;
    _mode = mode;
    if (mode != FirmwareUpdateMode.customCommand) {
      _blCommand = mode.defaultCommand;
    }
    _safeNotify();
  }

  void setBlCommand(String command) {
    if (_isUpdating || _blCommand == command) return;
    _blCommand = command;
    _safeNotify();
  }

  void setAuthCode(String code) {
    if (_isUpdating || _authCode == code) return;
    _authCode = code;
    _safeNotify();
  }

  void setChipPreset(FirmwareChipPreset preset) {
    if (_isUpdating || _chipPreset == preset) return;
    _chipPreset = preset;
    if (preset.defaultHeader != null) {
      _headerString = preset.defaultHeader!;
    }
    if (preset.defaultAck != null) {
      _ackString = preset.defaultAck!;
    }
    if (preset.defaultBaudRate != null) {
      _fallbackTargetBaudRate = preset.defaultBaudRate!;
    }
    _safeNotify();
  }

  void setHeaderString(String value) {
    if (_isUpdating || _headerString == value) return;
    _headerString = value;
    _safeNotify();
  }

  void setAckString(String value) {
    if (_isUpdating || _ackString == value) return;
    _ackString = value;
    _safeNotify();
  }

  void setFallbackTargetBaudRate(int baudRate) {
    if (_isUpdating || _fallbackTargetBaudRate == baudRate) return;
    _fallbackTargetBaudRate = baudRate;
    _safeNotify();
  }

  void setAutoResetEnabled(bool enabled) {
    if (_isUpdating || _autoResetEnabled == enabled) return;
    _autoResetEnabled = enabled;
    _safeNotify();
  }

  void setAutoResetCommand(String command) {
    if (_isUpdating || _autoResetCommand == command) return;
    _autoResetCommand = command;
    _safeNotify();
  }

  Future<void> loadLoaderFile(String path) async {
    try {
      final file = File(path);
      final size = await file.length();
      if (size == 0) {
        _loaderPath = path;
        _loaderBytes = null;
        _parsedBootLoader = null;
        _loaderError = 'Loader 文件为空';
        _safeNotify();
        return;
      }
      if (size > kMaxFirmwareFileBytes) {
        _loaderPath = path;
        _loaderBytes = null;
        _parsedBootLoader = null;
        _loaderError = 'Loader 文件超过 16 MiB 上限 (${(size / (1024 * 1024)).toStringAsFixed(2)} MiB)';
        _safeNotify();
        return;
      }

      final bytes = await file.readAsBytes();
      final parsed = parseBootLoaderImage(bytes);
      _loaderPath = path;
      _loaderBytes = bytes;
      _parsedBootLoader = parsed;
      _loaderError = null;
      _safeNotify();
    } catch (e) {
      _loaderPath = path;
      _loaderBytes = null;
      _parsedBootLoader = null;
      _loaderError = '读取 Loader 文件失败: $e';
      _safeNotify();
    }
  }

  Future<void> loadFirmwareFile(String path) async {
    try {
      final file = File(path);
      final size = await file.length();
      if (size == 0) {
        _firmwarePath = path;
        _firmwareBytes = null;
        _firmwareError = '固件包文件为空';
        _safeNotify();
        return;
      }
      if (size > kMaxFirmwareFileBytes) {
        _firmwarePath = path;
        _firmwareBytes = null;
        _firmwareError = '固件包文件超过 16 MiB 上限 (${(size / (1024 * 1024)).toStringAsFixed(2)} MiB)';
        _safeNotify();
        return;
      }

      final bytes = await file.readAsBytes();
      _firmwarePath = path;
      _firmwareBytes = bytes;
      _firmwareError = null;
      _safeNotify();
    } catch (e) {
      _firmwarePath = path;
      _firmwareBytes = null;
      _firmwareError = '读取固件包文件失败: $e';
      _safeNotify();
    }
  }

  void _appendStepLog(String message) {
    final now = DateTime.now();
    final hh = now.hour.toString().padLeft(2, '0');
    final mm = now.minute.toString().padLeft(2, '0');
    final ss = now.second.toString().padLeft(2, '0');
    _stepLogs.add('[$hh:$mm:$ss] $message');
    if (_stepLogs.length > maxStepLogs) {
      _stepLogs.removeRange(0, _stepLogs.length - maxStepLogs);
    }
    _safeNotify();
  }

  void _appendMonitorLog(String line) {
    _monitorLogs.add(line);
    if (_monitorLogs.length > maxMonitorLogs) {
      _monitorLogs.removeRange(0, _monitorLogs.length - maxMonitorLogs);
    }
    _safeNotify();
  }

  void clearStepLogs() {
    _stepLogs.clear();
    _safeNotify();
  }

  void clearMonitorLogs() {
    _monitorLogs.clear();
    _safeNotify();
  }

  /// Starts the firmware update workflow on the configured port and files.
  Future<FirmwareUpdateResult?> startUpdate({
    FirmwareUpdateTimings timings = const FirmwareUpdateTimings(),
  }) async {
    if (_isUpdating) return null;

    final portName = _selectedPort;
    if (portName == null || portName.isEmpty) {
      _lastError = '请先选择目标串口';
      _appendStepLog(_lastError!);
      return null;
    }
    if (_loaderBytes == null) {
      _lastError = _loaderError ?? '请先选择 Bootloader / Utility 文件';
      _appendStepLog(_lastError!);
      return null;
    }
    if (_firmwareBytes == null) {
      _lastError = _firmwareError ?? '请先选择固件 .pkg 文件';
      _appendStepLog(_lastError!);
      return null;
    }
    if (_mode == FirmwareUpdateMode.authorizationFile && _authCode != 'auth') {
      _lastError = '授权码校验失败，请输入正确的授权码';
      _appendStepLog(_lastError!);
      return null;
    }

    final active = SerialService.getActiveService(portName);
    final isReusingConnected = active != null && active.isOpen;
    final effectiveBaudRate = isReusingConnected
        ? active.baudRate
        : _initialBaudRate;
    _initialBaudRate = effectiveBaudRate;

    _isUpdating = true;
    _lastError = null;
    _lastResult = null;
    _progressPercent = 0;
    _currentStep = FirmwareUpdateStep.idle;
    _stepDwellMs.clear();
    _stepLogs.clear();
    _monitorLogs.clear();
    _safeNotify();

    if (isReusingConnected) {
      _appendStepLog(
        '直接复用串口调试助手已打开的串口 $portName ($effectiveBaudRate bps)，升级期间临时独占该串口，完成后自动恢复',
      );
    } else {
      _appendStepLog('打开目标串口 $portName ($effectiveBaudRate bps)');
    }

    ({FirmwareSerialTransport transport, Future<void> Function() close})?
    handle;
    try {
      handle = await _transportFactory(
        portName: portName,
        baudRate: effectiveBaudRate,
        onMonitor: _appendMonitorLog,
      );

      final engine = FirmwareUpdateEngine(
        handle.transport,
        timings: timings,
        onLog: _appendStepLog,
        onProgress: (progress) {
          if (progress.step != _currentStep) {
            final previousStep = switch (progress.step) {
              FirmwareUpdateStep.transferLoader => FirmwareUpdateStep.waitReset,
              FirmwareUpdateStep.waitLoaderStart =>
                FirmwareUpdateStep.transferLoader,
              FirmwareUpdateStep.waitPkgPrompt =>
                FirmwareUpdateStep.waitLoaderStart,
              FirmwareUpdateStep.transferPackage =>
                FirmwareUpdateStep.waitPkgPrompt,
              FirmwareUpdateStep.waitFlash =>
                FirmwareUpdateStep.transferPackage,
              FirmwareUpdateStep.finish => FirmwareUpdateStep.waitFlash,
              _ => null,
            };
            if (previousStep != null) {
              _stepDwellMs[previousStep] = progress.dwellMs;
            }
          }
          _currentStep = progress.step;
          _progressPercent = progress.percent;
          _safeNotify();
        },
      );
      _engine = engine;

      final result = await engine.run(
        FirmwareUpdateConfig(
          loaderBytes: _loaderBytes!,
          firmwareBytes: _firmwareBytes!,
          chipPreset: _chipPreset,
          headerString: _headerString,
          ackString: _ackString,
          fallbackTargetBaudRate: _fallbackTargetBaudRate,
          autoResetEnabled: _autoResetEnabled,
          autoResetCommand: _autoResetCommand,
          blCommand: _blCommand,
          mode: _mode,
          authCode: _authCode,
        ),
      );

      _lastResult = result;
      _currentStep = result.finalStep;
      _progressPercent = result.finalPercent;
      if (!result.succeeded && !result.cancelled) {
        _lastError = result.errorMessage;
      }
      return result;
    } catch (e) {
      _lastError = '启动固件升级失败: $e';
      _appendStepLog(_lastError!);
      return FirmwareUpdateResult(
        succeeded: false,
        cancelled: false,
        finalStep: _currentStep,
        finalPercent: _progressPercent,
        errorMessage: _lastError,
        parsedBootLoader: _parsedBootLoader,
      );
    } finally {
      _engine = null;
      if (handle != null) {
        await handle.close();
      }
      _isUpdating = false;
      _safeNotify();
    }
  }

  /// Requests cancellation of the active update.
  void cancelUpdate() {
    if (!_isUpdating) return;
    _appendStepLog('正在请求停止升级…');
    _engine?.cancel();
  }

  @override
  void dispose() {
    _disposed = true;
    _engine?.cancel();
    super.dispose();
  }
}
