import 'dart:async';
import 'dart:ffi';

import 'package:flutter/foundation.dart';

import 'native/rtk_core_bindings.dart';
import 'native/rtk_ffi_memory.dart';
import 'serial_service.dart';

class NtripService extends ChangeNotifier implements Finalizable {
  static final NtripService _instance = NtripService._internal();
  factory NtripService() => _instance;

  static final NativeFinalizer _clientFinalizer = NativeFinalizer(
    RtkCoreBindings.instance.ntripDestroyPtr,
  );
  static final NativeFinalizer _memFinalizer = NativeFinalizer(
    RtkNativeMemory.freePtr,
  );

  NtripService._internal() {
    _handle = RtkCoreBindings.instance.ntripCreate();
    if (_handle == nullptr) {
      throw StateError('Failed to allocate native RtkNtripClient');
    }
    _clientFinalizer.attach(this, _handle.cast<Void>(), detach: this);
    _pollPtr = RtkNativeMemory.alloc<RtkNtripPollResultStruct>(
      sizeOf<RtkNtripPollResultStruct>(),
    );
    _memFinalizer.attach(this, _pollPtr.cast<Void>());
    _dataStreamController = StreamController<Uint8List>.broadcast(
      onListen: _syncEmitFlag,
      onCancel: _syncEmitFlag,
    );
  }

  late final Pointer<RtkNtripClientHandle> _handle;
  late final Pointer<RtkNtripPollResultStruct> _pollPtr;
  late final StreamController<Uint8List> _dataStreamController;
  final StreamController<String> _logStreamController =
      StreamController<String>.broadcast();

  Timer? _pollTimer;
  Completer<void>? _connectCompleter;
  bool _isConnected = false;
  bool _hasConfig = false;

  Stream<Uint8List> get dataStream => _dataStreamController.stream;
  Stream<String> get logStream => _logStreamController.stream;

  bool get isConnected => _isConnected;
  bool get hasConfig => _hasConfig;

  void _syncEmitFlag() {
    RtkCoreBindings.instance.ntripSetEmitRtcmToDart(
      _handle,
      _dataStreamController.hasListener ? 1 : 0,
    );
  }

  void setHasConfig(bool value) {
    if (_hasConfig != value) {
      _hasConfig = value;
      notifyListeners();
    }
  }

  void addLog(String message) {
    if (!_logStreamController.isClosed) {
      _logStreamController.add(
        '[${DateTime.now().toString().split('.')[0]}] $message',
      );
    }
  }

  // Zero-hop C++20 routing APIs (RTCM & GGA stay entirely inside native threads).
  void clearRoutes() {
    RtkCoreBindings.instance.ntripClearRoutes(_handle);
  }

  void addOutputSerial(SerialService service) {
    final h = service.nativeHandle;
    if (h != null) {
      RtkCoreBindings.instance.ntripAddOutputSerial(_handle, h);
    }
  }

  void setOutputFile(String? filePath) {
    withRtkArena((arena) {
      final pathPtr = (filePath == null || filePath.isEmpty)
          ? nullptr
          : arena.toUtf8(filePath);
      final err = arena.allocBytes<Char>(256);
      final rc = RtkCoreBindings.instance.ntripSetOutputFile(
        _handle,
        pathPtr,
        err,
        256,
      );
      if (rc != RtkStatus.ok) {
        final msg = RtkNativeMemory.fromNativeCStr(err);
        throw StateError(msg.isEmpty ? '无法打开输出文件' : msg);
      }
    });
  }

  void attachGgaSerial(SerialService? service) {
    RtkCoreBindings.instance.ntripAttachGgaSerial(
      _handle,
      service?.nativeHandle ?? nullptr,
    );
  }

  void attachGgaImuSerial(SerialService? service) {
    RtkCoreBindings.instance.ntripAttachGgaImuSerial(
      _handle,
      service?.nativeHandle ?? nullptr,
    );
  }

  Future<void> connect(
    String ip,
    int port,
    String mountPoint,
    String user,
    String password,
  ) async {
    if (_isConnected) return;
    final completer = Completer<void>();
    _connectCompleter = completer;

    final rc = withRtkArena((arena) {
      return RtkCoreBindings.instance.ntripConnect(
        _handle,
        arena.toUtf8(ip),
        port,
        arena.toUtf8(mountPoint),
        arena.toUtf8(user),
        arena.toUtf8(password),
        5000,
      );
    });
    if (rc != RtkStatus.ok) {
      _connectCompleter = null;
      throw StateError('NTRIP connect rejected ($rc)');
    }
    _syncEmitFlag();
    _pollTimer?.cancel();
    _pollTimer = Timer.periodic(
      const Duration(milliseconds: 20),
      (_) => _drainPoll(),
    );
    return completer.future;
  }

  void _drainPoll() {
    final rc = RtkCoreBindings.instance.ntripPoll(_handle, _pollPtr);
    if (rc != RtkStatus.ok) return;
    final p = _pollPtr.ref;

    if (p.logCount > 0 && p.logBuf != nullptr) {
      for (var i = 0; i < p.logCount; i++) {
        addLog(
          RtkNativeMemory.fromNativeCStr(
            p.logBuf + p.logOffsets[i],
            p.logLengths[i],
          ),
        );
      }
    }

    if (p.rtcmLen > 0 &&
        p.rtcmData != nullptr &&
        _dataStreamController.hasListener &&
        !_dataStreamController.isClosed) {
      _dataStreamController.add(
        Uint8List.fromList(p.rtcmData.asTypedList(p.rtcmLen)),
      );
    }

    final nowConn = p.connected != 0;
    if (nowConn != _isConnected) {
      _isConnected = nowConn;
      notifyListeners();
    }

    if (p.connectFinished != 0) {
      final c = _connectCompleter;
      _connectCompleter = null;
      if (c != null && !c.isCompleted) {
        if (p.connectOk != 0) {
          c.complete();
        } else {
          final err = (p.connectErr != nullptr && p.connectErrLen > 0)
              ? RtkNativeMemory.fromNativeCStr(p.connectErr, p.connectErrLen)
              : '登录失败';
          c.completeError(StateError(err));
        }
      }
      if (!nowConn) {
        _pollTimer?.cancel();
        _pollTimer = null;
      }
    }
  }

  Future<void> disconnect() async {
    _pollTimer?.cancel();
    _pollTimer = null;
    RtkCoreBindings.instance.ntripDisconnect(_handle);
    _drainPoll();
    final c = _connectCompleter;
    _connectCompleter = null;
    if (c != null && !c.isCompleted) {
      c.complete();
    }
    if (_isConnected) {
      _isConnected = false;
      notifyListeners();
    }
  }

  Future<void> sendGNGGA(String gngga) async {
    if (!_isConnected || gngga.isEmpty) return;
    withRtkArena((arena) {
      final (ptr, len) = arena.toUtf8WithLen(gngga);
      RtkCoreBindings.instance.ntripSendGga(_handle, ptr, len);
    });
    _drainPoll();
  }

  Future<List<String>> getMountPoints(String ip, int port) async {
    final job = withRtkArena((arena) {
      return RtkCoreBindings.instance.ntripMpJobStart(
        arena.toUtf8(ip),
        port,
        5000,
      );
    });
    if (job == nullptr) return const [];
    final mps = <String>[];
    try {
      await withRtkArena((arena) async {
        final mpBuf = arena.allocBytes<Pointer<Char>>(8);
        final mpOff = arena.allocBytes<Pointer<Int32>>(8);
        final mpLen = arena.allocBytes<Pointer<Int32>>(8);
        final mpCnt = arena.allocBytes<Int32>(4);
        final logBuf = arena.allocBytes<Pointer<Char>>(8);
        final logOff = arena.allocBytes<Pointer<Int32>>(8);
        final logLen = arena.allocBytes<Pointer<Int32>>(8);
        final logCnt = arena.allocBytes<Int32>(4);
        while (true) {
          final st = RtkCoreBindings.instance.ntripMpJobPoll(
            job,
            mpBuf,
            mpOff,
            mpLen,
            mpCnt,
            logBuf,
            logOff,
            logLen,
            logCnt,
          );
          for (var i = 0; i < logCnt.value; i++) {
            addLog(
              RtkNativeMemory.fromNativeCStr(
                logBuf.value + logOff.value[i],
                logLen.value[i],
              ),
            );
          }
          for (var i = 0; i < mpCnt.value; i++) {
            mps.add(
              RtkNativeMemory.fromNativeCStr(
                mpBuf.value + mpOff.value[i],
                mpLen.value[i],
              ),
            );
          }
          if (st != RtkJobState.running) break;
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
      });
    } finally {
      RtkCoreBindings.instance.ntripMpJobDestroy(job);
    }
    return mps;
  }
}
