import 'dart:async';
import 'dart:ffi';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'native/rtk_core_bindings.dart';
import 'native/rtk_ffi_memory.dart';

class GgaLogFile {
  const GgaLogFile({required this.name, required this.modified});
  final String name;
  final DateTime modified;
}

/// One append-only file per UTC reception day, backed by C++20 `RtkGgaLogWriter`.
class GgaLogService extends ChangeNotifier implements Finalizable {
  static final NativeFinalizer _writerFinalizer = NativeFinalizer(
    RtkCoreBindings.instance.ggaLogDestroyPtr,
  );

  GgaLogService({
    required Stream<String> messages,
    Future<Directory> Function()? directory,
    DateTime Function()? clock,
    MethodChannel? methods,
  }) : _directoryProvider = directory,
       _clock = clock ?? DateTime.now,
       _methods = methods ?? const MethodChannel('rtkmanager/gga_logs'),
       _writer = RtkCoreBindings.instance.ggaLogCreate() {
    if (_writer == nullptr) {
      throw StateError('Failed to allocate native RtkGgaLogWriter');
    }
    _writerFinalizer.attach(this, _writer.cast<Void>(), detach: this);
    ready = _enqueue(_ensureDirectory).catchError(_reportError);
    _subscription = messages.listen(_record);
  }

  final Pointer<RtkGgaLogWriterHandle> _writer;
  final Future<Directory> Function()? _directoryProvider;
  final DateTime Function() _clock;
  final MethodChannel _methods;
  late final StreamSubscription<String> _subscription;
  late final Future<void> ready;
  Future<void> _pending = Future.value();
  Directory? _directory;
  bool _disposed = false;
  String? error;
  int revision = 0;

  String? get directoryPath => _directory?.path;

  static String filenameFor(DateTime receivedAt) {
    final utc = receivedAt.toUtc();
    return 'GGA${utc.year.toString().padLeft(4, '0')}'
        '${utc.month.toString().padLeft(2, '0')}'
        '${utc.day.toString().padLeft(2, '0')}.txt';
  }

  static bool _isValidFilename(String name) => withRtkArena((arena) {
    return RtkCoreBindings.instance.ggaLogValidateFilename(
          arena.toUtf8(name),
        ) !=
        0;
  });

  Future<T> _enqueue<T>(Future<T> Function() operation) {
    final result = _pending.then((_) => operation());
    _pending = result.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return result;
  }

  Future<void> _ensureDirectory() async {
    if (_directory != null) return;
    final provider = _directoryProvider;
    final directory = provider != null
        ? await provider()
        : Directory((await _methods.invokeMethod<String>('getLogDirectory'))!);
    await directory.create(recursive: true);
    _directory = directory;
    error = null;
    if (!_disposed) notifyListeners();
  }

  File _file(String name) {
    if (!_isValidFilename(name)) throw ArgumentError('无效的 GGA 日志文件名');
    return File('${_directory!.path}${Platform.pathSeparator}$name');
  }

  void _record(String sentence) {
    if (_disposed) return;
    final name = filenameFor(_clock());
    unawaited(
      _enqueue<void>(() async {
        try {
          await _ensureDirectory();
          withRtkArena((arena) {
            final dirPtr = arena.toUtf8(_directory!.path);
            final namePtr = arena.toUtf8(name);
            final (sentPtr, sentLen) = arena.toUtf8WithLen(sentence);
            final err = arena.allocBytes<Char>(256);
            final rc = RtkCoreBindings.instance.ggaLogWrite(
              _writer,
              dirPtr,
              namePtr,
              sentPtr,
              sentLen,
              err,
              256,
            );
            if (rc != RtkStatus.ok) {
              throw FileSystemException(
                RtkNativeMemory.fromNativeCStr(err),
              );
            }
          });
          revision++;
        } catch (exception) {
          _reportError(exception);
          RtkCoreBindings.instance.ggaLogCloseActive(_writer);
        }
      }),
    );
  }

  void _reportError(Object exception) {
    if (_disposed) return;
    final message =
        '日志存储失败：${exception is PlatformException ? exception.message ?? exception.code : exception}';
    if (error == message) return;
    error = message;
    notifyListeners();
  }

  Future<void> flush() => _enqueue<void>(() async {
    withRtkArena((arena) {
      final err = arena.allocBytes<Char>(256);
      final rc = RtkCoreBindings.instance.ggaLogFlush(_writer, err, 256);
      if (rc != RtkStatus.ok) {
        throw FileSystemException(
          RtkNativeMemory.fromNativeCStr(err),
        );
      }
    });
  }).catchError(_reportError);

  Future<List<GgaLogFile>> listFiles() => _enqueue(() async {
    await _ensureDirectory();
    withRtkArena((arena) {
      final err = arena.allocBytes<Char>(256);
      RtkCoreBindings.instance.ggaLogFlush(_writer, err, 256);
    });
    final result = <GgaLogFile>[];
    await for (final entity in _directory!.list(followLinks: false)) {
      final name = entity.uri.pathSegments.last;
      if (entity is! File || !_isValidFilename(name)) continue;
      final stat = await entity.stat();
      if (stat.type == FileSystemEntityType.file) {
        result.add(GgaLogFile(name: name, modified: stat.modified));
      }
    }
    return result..sort((a, b) => b.name.compareTo(a.name));
  });

  Future<bool> hasStoragePermission() async {
    if (_directoryProvider != null || !Platform.isAndroid) return true;
    try {
      return await _methods.invokeMethod<bool>('hasStoragePermission') ?? true;
    } on MissingPluginException {
      return true;
    }
  }

  Future<void> requestStoragePermission() async {
    if (!Platform.isAndroid) return;
    await _methods.invokeMethod<void>('requestStoragePermission');
  }

  Future<void> open(String name) => _launch('openLog', name);
  Future<void> share(String name) => _launch('shareLog', name);

  Future<void> _launch(String method, String name) => _enqueue(() async {
    await _ensureDirectory();
    withRtkArena((arena) {
      final err = arena.allocBytes<Char>(256);
      RtkCoreBindings.instance.ggaLogFlush(_writer, err, 256);
    });
    if (!await _file(name).exists()) {
      throw const FileSystemException('日志文件已不存在');
    }
    await _methods.invokeMethod<void>(method, {'name': name});
  });

  Future<void> delete(String name) => _enqueue(() async {
    await _ensureDirectory();
    if (!_isValidFilename(name)) throw ArgumentError('无效的 GGA 日志文件名');
    withRtkArena((arena) {
      final err = arena.allocBytes<Char>(256);
      final rc = RtkCoreBindings.instance.ggaLogDelete(
        _writer,
        arena.toUtf8(_directory!.path),
        arena.toUtf8(name),
        err,
        256,
      );
      if (rc != RtkStatus.ok) {
        throw FileSystemException(
          RtkNativeMemory.fromNativeCStr(err),
        );
      }
    });
    revision++;
  });

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    unawaited(_subscription.cancel());
    unawaited(
      _enqueue(() async {
        RtkCoreBindings.instance.ggaLogCloseActive(_writer);
      }).catchError((Object _) {}),
    );
    super.dispose();
  }
}
