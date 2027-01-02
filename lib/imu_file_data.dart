import 'dart:async';
import 'dart:ffi';

import 'package:flutter/foundation.dart';

import 'imu_data_parser.dart';
import 'native/rtk_core_bindings.dart';
import 'native/rtk_ffi_memory.dart';

enum ImuFileVector { acceleration, gyroscope, magnetic, attitude, velocity }

/// One display sample, preserving unavailable axes as gaps rather than zeroes.
class ImuFilePoint {
  static const List<bool> _noAxisBreaks = [false, false, false];

  ImuFilePoint({
    required this.time,
    required List<double?> values,
    this.breakBefore = false,
    List<bool> axisBreaks = _noAxisBreaks,
  }) : values = List<double?>.unmodifiable(values),
       axisBreaks =
           (axisBreaks.length == 3 &&
               !axisBreaks[0] &&
               !axisBreaks[1] &&
               !axisBreaks[2])
           ? _noAxisBreaks
           : List<bool>.unmodifiable(axisBreaks);

  final double time;
  final List<double?> values;
  final bool breakBefore;

  /// Missing/invalid intervals skipped by decimation, independently per axis.
  final List<bool> axisBreaks;
}

/// An immutable, bounded view of an entire source file, independent of live IMU.
class ImuFileDataset {
  ImuFileDataset({
    required this.sourcePath,
    String? name,
    required this.frameCount,
    required this.timeBasis,
    required this.xAxisLabel,
    required this.start,
    required this.end,
    required Map<ImuFileVector, List<ImuFilePoint>> series,
  }) : _name = name,
       series = Map<ImuFileVector, List<ImuFilePoint>>.unmodifiable({
         for (final kind in ImuFileVector.values)
           kind: List<ImuFilePoint>.unmodifiable(series[kind] ?? const []),
       });

  /// Materializes an [ImuFileDataset] from a native C++20 [RtkImuFileResultStruct].
  /// Does not free [resPtr]; the caller owns its lifetime.
  static ImuFileDataset fromNativeResult(
    String sourcePath,
    Pointer<RtkImuFileResultStruct> resPtr,
  ) {
    final r = resPtr.ref;
    final basisCode = r.timeBasisCode;
    final timeBasis = switch (basisCode) {
      1 => 'GPS 时间',
      2 => 'UTC 时间',
      _ => '帧序号（时间缺失或时钟不一致）',
    };
    final xAxisLabel = (basisCode == 1 || basisCode == 2) ? '经过时间 (s)' : '帧序号';
    final seriesMap = <ImuFileVector, List<ImuFilePoint>>{};
    for (var sIdx = 0; sIdx < ImuFileVector.values.length; sIdx++) {
      final kind = ImuFileVector.values[sIdx];
      final view = r.series[sIdx];
      final count = view.count;
      if (count <= 0) {
        seriesMap[kind] = const [];
        continue;
      }
      final times = view.time.asTypedList(count);
      final v0s = view.v0.asTypedList(count);
      final v1s = view.v1.asTypedList(count);
      final v2s = view.v2.asTypedList(count);
      final flags = view.flags.asTypedList(count);
      seriesMap[kind] = List<ImuFilePoint>.generate(count, (i) {
        final fl = flags[i];
        final ab0 = (fl & 8) != 0;
        final ab1 = (fl & 16) != 0;
        final ab2 = (fl & 32) != 0;
        return ImuFilePoint(
          time: times[i],
          values: [
            (fl & 1) != 0 ? v0s[i] : null,
            (fl & 2) != 0 ? v1s[i] : null,
            (fl & 4) != 0 ? v2s[i] : null,
          ],
          breakBefore: (fl & 64) != 0,
          axisBreaks: (ab0 || ab1 || ab2)
              ? [ab0, ab1, ab2]
              : ImuFilePoint._noAxisBreaks,
        );
      }, growable: false);
    }
    return ImuFileDataset(
      sourcePath: sourcePath,
      frameCount: r.frameCount,
      timeBasis: timeBasis,
      xAxisLabel: xAxisLabel,
      start: r.start,
      end: r.end,
      series: seriesMap,
    );
  }

  final String sourcePath;
  final String? _name;
  String get name => _name ?? sourcePath.split(RegExp(r'[/\\]')).last;
  final int frameCount;
  final String timeBasis;
  final String xAxisLabel;
  final double start;
  final double end;
  final Map<ImuFileVector, List<ImuFilePoint>> series;

  bool get isEmpty => !series.values.any(
    (points) => points.any(
      (point) => point.values.any((value) => value != null && value.isFinite),
    ),
  );
}

/// Streaming decimation builder backed by C++20 `RtkImuFileBuilder`.
class ImuFileBuilder implements Finalizable {
  static final NativeFinalizer _builderFinalizer = NativeFinalizer(
    RtkCoreBindings.instance.imuFileBuilderDestroyPtr,
  );
  static final NativeFinalizer _memFinalizer = NativeFinalizer(
    RtkNativeMemory.freePtr,
  );

  ImuFileBuilder(this.sourcePath, {this.maxPoints = 12000}) {
    if (maxPoints < 2) {
      throw ArgumentError.value(maxPoints, 'maxPoints', 'Must be at least 2');
    }
    _handle = RtkCoreBindings.instance.imuFileBuilderCreate(maxPoints);
    if (_handle == nullptr) {
      throw StateError('Failed to allocate native RtkImuFileBuilder');
    }
    _builderFinalizer.attach(this, _handle.cast<Void>(), detach: this);
    _framePtr = RtkNativeMemory.alloc<RtkImuFrameStruct>(
      sizeOf<RtkImuFrameStruct>(),
    );
    _memFinalizer.attach(this, _framePtr.cast<Void>());
  }

  final String sourcePath;
  final int maxPoints;
  late final Pointer<RtkImuFileBuilderHandle> _handle;
  late final Pointer<RtkImuFrameStruct> _framePtr;

  void add(ImuData data) {
    data.copyToNativeStruct(_framePtr.ref);
    RtkCoreBindings.instance.imuFileBuilderAddFrame(_handle, _framePtr);
  }

  ImuFileDataset build() {
    final res = RtkCoreBindings.instance.imuFileBuilderBuild(_handle);
    if (res == nullptr) {
      throw StateError('rtk_imu_file_builder_build returned null');
    }
    try {
      return ImuFileDataset.fromNativeResult(sourcePath, res);
    } finally {
      RtkCoreBindings.instance.imuFileResultFree(res);
    }
  }
}

/// Streams and decodes off the UI isolate using a C++20 worker thread.
Future<ImuFileDataset> loadImuFile(String path, {int maxPoints = 12000}) async {
  final bindings = RtkCoreBindings.instance;
  final pathPtr = RtkNativeMemory.toNativeUtf8(path).cast<Char>();
  final Pointer<RtkImuFileJobHandle> job;
  try {
    job = bindings.imuFileJobStart(pathPtr, maxPoints);
  } finally {
    RtkNativeMemory.free(pathPtr);
  }
  if (job == nullptr) {
    throw StateError('Failed to start native IMU file job');
  }
  final processedPtr = RtkNativeMemory.alloc<Int64>(8);
  final totalPtr = RtkNativeMemory.alloc<Int64>(8);
  final errPtr = RtkNativeMemory.alloc<Char>(512);
  try {
    while (true) {
      final state = bindings.imuFileJobPoll(
        job,
        processedPtr,
        totalPtr,
        errPtr,
        512,
      );
      if (state == RtkJobState.done) {
        final res = bindings.imuFileJobTakeResult(job);
        if (res == nullptr) {
          throw StateError('Native IMU file job produced null result');
        }
        try {
          return ImuFileDataset.fromNativeResult(path, res);
        } finally {
          bindings.imuFileResultFree(res);
        }
      }
      if (state == RtkJobState.error) {
        throw StateError(RtkNativeMemory.fromNativeCStr(errPtr));
      }
      if (state == RtkJobState.cancelled) {
        throw StateError('IMU file load cancelled');
      }
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
  } finally {
    bindings.imuFileJobDestroy(job);
    RtkNativeMemory.free(processedPtr);
    RtkNativeMemory.free(totalPtr);
    RtkNativeMemory.free(errPtr);
  }
}

/// Shared file selection for position imports and the offline visualization.
class ImuFileController extends ChangeNotifier {
  ImuFileController({Future<ImuFileDataset> Function(String)? loader})
    : _loader = loader ?? loadImuFile;

  final Future<ImuFileDataset> Function(String) _loader;
  final List<ImuFileDataset> _datasets = [];
  final Map<String, Object> _pending = {};
  String? _selectedPath;
  bool _disposed = false;

  List<ImuFileDataset> get datasets => List.unmodifiable(_datasets);
  String? get selectedPath => _selectedPath;
  ImuFileDataset? get selected {
    for (final dataset in _datasets) {
      if (dataset.sourcePath == _selectedPath) return dataset;
    }
    return null;
  }

  void add(ImuFileDataset dataset) {
    if (_disposed) return;
    _pending.remove(dataset.sourcePath);
    final index = _datasets.indexWhere(
      (item) => item.sourcePath == dataset.sourcePath,
    );
    if (index < 0) {
      _datasets.add(dataset);
    } else {
      _datasets[index] = dataset;
    }
    _selectedPath = dataset.sourcePath;
    notifyListeners();
  }

  void select(String? path) {
    if (_disposed || path == _selectedPath) return;
    if (path != null && !_datasets.any((item) => item.sourcePath == path)) {
      return;
    }
    _selectedPath = path;
    notifyListeners();
  }

  void remove(String path) {
    if (_disposed) return;
    _pending.remove(path);
    final count = _datasets.length;
    _datasets.removeWhere((item) => item.sourcePath == path);
    if (_selectedPath == path) {
      _selectedPath = _datasets.isEmpty ? null : _datasets.last.sourcePath;
    }
    if (count != _datasets.length) notifyListeners();
  }

  void clear() {
    if (_disposed) return;
    _pending.clear();
    if (_datasets.isEmpty && _selectedPath == null) return;
    _datasets.clear();
    _selectedPath = null;
    notifyListeners();
  }

  /// Clearing, removing, or disposing during import cancels its state update.
  Future<ImuFileDataset> importFile(String path) async {
    final token = Object();
    if (!_disposed) _pending[path] = token;
    try {
      final dataset = await _loader(path);
      if (!_disposed && identical(_pending[path], token)) {
        _pending.remove(path);
        if (!dataset.isEmpty) add(dataset);
      }
      return dataset;
    } finally {
      if (identical(_pending[path], token)) _pending.remove(path);
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _pending.clear();
    super.dispose();
  }
}
