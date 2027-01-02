import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' hide Size;
import 'package:path_provider/path_provider.dart';
import 'native/rtk_core_bindings.dart';
import 'native/rtk_ffi_memory.dart';

/// Append-only daily JSONL files with a bounded, serialised disk-write queue.
class MqttPositionArchive extends ChangeNotifier {
  MqttPositionArchive({
    Future<Directory> Function()? directory,
    this.maxPendingRecords = 2000,
  }) : _directoryProvider = directory,
       assert(maxPendingRecords > 0);
  final Future<Directory> Function()? _directoryProvider;
  final int maxPendingRecords;
  static const _methods = MethodChannel('rtkmanager/gga_logs');
  final ListQueue<(String, String)> _pending = ListQueue();
  Future<void>? _writing;
  Future<void>? _closing;
  Timer? _retry;
  Directory? _directory;
  bool _disposed = false;
  int savedRecords = 0;
  int droppedRecords = 0;
  int get pendingRecords => _pending.length;
  String? error;
  String? get directoryPath => _directory?.path;

  static String filenameFor(DateTime time) {
    final utc = time.toUtc();
    return 'MQTT${utc.year.toString().padLeft(4, '0')}${utc.month.toString().padLeft(2, '0')}${utc.day.toString().padLeft(2, '0')}.jsonl';
  }

  void record(Map<String, Object?> record, DateTime receivedAt) {
    if (_closing != null || _disposed) return;
    if (_pending.length >= maxPendingRecords) {
      droppedRecords++;
      error = '磁盘写入积压，已有 $droppedRecords 条记录未能保存，请检查存储空间。';
      notifyListeners();
      return;
    }
    final formatted = withRtkArena((arena) {
      final devId = record['device_id']?.toString() ?? '';
      final sendTime = record['send_time']?.toString();
      final recvAt =
          record['received_at']?.toString() ??
          receivedAt.toUtc().toIso8601String();
      final gga = record['gga']?.toString() ?? '';
      if (!record.containsKey('device_id') ||
          !record.containsKey('received_at') ||
          !record.containsKey('gga')) {
        return '${jsonEncode(record)}\n';
      }
      final cap = 256 + devId.length * 4 + gga.length * 4 + recvAt.length * 2;
      final outPtr = arena.allocBytes<Char>(cap);
      final outLen = arena.allocBytes<Size>(sizeOf<Size>());
      final rc = RtkCoreBindings.instance.mqttFormatRecordJsonl(
        arena.toUtf8(devId),
        sendTime == null ? nullptr : arena.toUtf8(sendTime),
        arena.toUtf8(recvAt),
        arena.toUtf8(gga),
        outPtr,
        cap,
        outLen,
      );
      if (rc != RtkStatus.ok) return '${jsonEncode(record)}\n';
      return RtkNativeMemory.fromNativeCStr(outPtr, outLen.value);
    });
    _pending.add((filenameFor(receivedAt), formatted));
    if (_writing == null && _retry == null) unawaited(_startWriting());
  }

  /// Enqueues a pre-formatted JSONL line (e.g. produced directly by C++20 `RtkMqttStore`).
  void recordRawJsonl(String line, DateTime receivedAt) {
    if (_closing != null || _disposed) return;
    if (_pending.length >= maxPendingRecords) {
      droppedRecords++;
      error = '磁盘写入积压，已有 $droppedRecords 条记录未能保存，请检查存储空间。';
      notifyListeners();
      return;
    }
    _pending.add((filenameFor(receivedAt), line));
    if (_writing == null && _retry == null) unawaited(_startWriting());
  }

  Future<Directory> _ensureDirectory() async {
    if (_directory != null) return _directory!;
    final Directory directory;
    if (_directoryProvider != null) {
      directory = await _directoryProvider();
    } else if (Platform.isAndroid) {
      directory = Directory(
        (await _methods.invokeMethod<String>('getMqttLogDirectory'))!,
      );
    } else {
      directory = Directory(
        '${(await getApplicationDocumentsDirectory()).path}/RTKManager/MQTT',
      );
    }
    await directory.create(recursive: true);
    _directory = directory;
    return directory;
  }

  Future<void> _startWriting() =>
      _writing ??= _drain().whenComplete(() => _writing = null);

  Future<void> _drain() async {
    try {
      final directory = await _ensureDirectory();
      while (_pending.isNotEmpty) {
        final name = _pending.first.$1;
        final batch = _pending
            .take(128)
            .takeWhile((entry) => entry.$1 == name)
            .toList();
        final joined = batch.map((entry) => entry.$2).join();
        withRtkArena((arena) {
          final (dataPtr, dataLen) = arena.toUtf8WithLen(joined);
          final errPtr = arena.allocBytes<Char>(256);
          final rc = RtkCoreBindings.instance.mqttArchiveAppendBatch(
            arena.toUtf8(directory.path),
            arena.toUtf8(name),
            dataPtr,
            dataLen,
            errPtr,
            256,
          );
          if (rc != RtkStatus.ok) {
            throw FileSystemException(RtkNativeMemory.fromNativeCStr(errPtr));
          }
        });
        for (var i = 0; i < batch.length; i++) {
          _pending.removeFirst();
        }
        savedRecords += batch.length;
        error = droppedRecords == 0 ? null : '$droppedRecords 条记录因写入积压未能保存。';
        if (!_disposed) notifyListeners();
      }
    } catch (_) {
      error = 'MQTT 日志写入失败，请检查存储空间和目录权限；待写数据将有界保留并重试。';
      if (!_disposed) notifyListeners();
      if (_closing == null && !_disposed) {
        _retry = Timer(const Duration(seconds: 5), () {
          _retry = null;
          unawaited(_startWriting());
        });
      }
    }
  }

  Future<void> flush() async {
    _retry?.cancel();
    _retry = null;
    if (_writing != null) await _writing;
    if (_pending.isNotEmpty) await _startWriting();
  }

  Future<List<File>> recentFiles() async {
    await flush();
    final directory = await _ensureDirectory();
    final files = <File>[];
    await for (final entity in directory.list()) {
      if (entity is! File ||
          !RegExp(r'MQTT\d{8}\.jsonl$').hasMatch(entity.path)) {
        continue;
      }
      files.add(entity);
      files.sort((a, b) => b.path.compareTo(a.path));
      if (files.length > 60) files.removeLast();
    }
    return files;
  }

  Future<void> share(File file) async {
    await flush();
    await _methods.invokeMethod<void>('shareMqttLog', {
      'name': file.uri.pathSegments.last,
    });
  }

  Future<void> close() => _closing ??= _finish();
  Future<void> _finish() async {
    await flush();
    dispose();
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _retry?.cancel();
    _retry = null;
    unawaited(close());
    super.dispose();
  }
}
