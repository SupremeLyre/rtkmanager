import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/foundation.dart';

import 'imu_data_parser.dart';
import 'position_data.dart';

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

/// Consumes every parsed frame before any position or whole-second filtering.
///
/// Decimation retains the endpoints and axis extrema across the entire file.
/// A common GPS or UTC clock supplies elapsed seconds; incomplete clocks use
/// original frame numbers so no sampling rate or missing timestamp is invented.
class ImuFileBuilder {
  ImuFileBuilder(this.sourcePath, {this.maxPoints = 12000}) {
    if (maxPoints < 2) {
      throw ArgumentError.value(maxPoints, 'maxPoints', 'Must be at least 2');
    }
  }

  final String sourcePath;
  final int maxPoints;
  final _acceleration = _FileSeries();
  final _gyroscope = _FileSeries();
  final _magnetic = _FileSeries();
  final _attitude = _FileSeries();
  final _velocity = _FileSeries();

  _FileSeries _seriesFor(ImuFileVector kind) => switch (kind) {
    ImuFileVector.acceleration => _acceleration,
    ImuFileVector.gyroscope => _gyroscope,
    ImuFileVector.magnetic => _magnetic,
    ImuFileVector.attitude => _attitude,
    ImuFileVector.velocity => _velocity,
  };

  int _frameCount = 0;
  int? _firstFrame;
  int? _lastFrame;
  bool _hasGpsOrigin = false;
  int _gpsOriginWeek = 0;
  int _gpsOriginNanos = 0;
  int? _utcOrigin;
  bool _allGps = true;
  bool _allUtc = true;
  double _gpsStart = 0;
  double _gpsEnd = 0;
  double _utcStart = 0;
  double _utcEnd = 0;

  void add(ImuData data) {
    final frame = _frameCount++;
    final rawWeek = data.gpsWeek;
    final rawNanos = data.gpsTowNanos;
    final hasGps =
        rawWeek != null &&
        rawWeek >= 0 &&
        rawWeek <= 65535 &&
        rawNanos != null &&
        rawNanos >= 0 &&
        rawNanos < 604800000000000;
    final gpsWeek = hasGps ? rawWeek : 0;
    final gpsNanos = hasGps ? rawNanos : 0;
    // Firmware emits UTC in year 2000 until its clock is synchronized.
    final unsynchronizedUtc = data.utcYear != null && data.utcYear! <= 2000;
    if (!hasGps && unsynchronizedUtc) return;

    final ax = data.ax, ay = data.ay, az = data.az;
    final wx = data.wx, wy = data.wy, wz = data.wz;
    final mx = data.mx, my = data.my, mz = data.mz;
    final roll = data.roll, pitch = data.pitch, yaw = data.yaw;
    final ve = data.ve, vn = data.vn, vu = data.vu;

    final hasAcc = ax != null || ay != null || az != null;
    final hasGyro = wx != null || wy != null || wz != null;
    final hasMag = mx != null || my != null || mz != null;
    final hasAtt = roll != null || pitch != null || yaw != null;
    final hasVel = ve != null || vn != null || vu != null;
    if (!hasAcc && !hasGyro && !hasMag && !hasAtt && !hasVel) return;

    final utc = unsynchronizedUtc
        ? null
        : imuUtcDateTime(data)?.microsecondsSinceEpoch;
    final hasUtc = utc != null;
    final utcVal = utc ?? 0;

    _firstFrame ??= frame;
    _lastFrame = frame;
    _allGps = _allGps && hasGps;
    _allUtc = _allUtc && hasUtc;
    if (hasGps) {
      if (!_hasGpsOrigin) {
        _hasGpsOrigin = true;
        _gpsOriginWeek = gpsWeek;
        _gpsOriginNanos = gpsNanos;
      }
      final elapsed = _gpsSecondsSince(
        gpsWeek,
        gpsNanos,
        _gpsOriginWeek,
        _gpsOriginNanos,
      );
      _gpsStart = math.min(_gpsStart, elapsed);
      _gpsEnd = math.max(_gpsEnd, elapsed);
    }
    if (hasUtc) {
      _utcOrigin ??= utcVal;
      final elapsed = (utcVal - _utcOrigin!) / Duration.microsecondsPerSecond;
      _utcStart = math.min(_utcStart, elapsed);
      _utcEnd = math.max(_utcEnd, elapsed);
    }

    final hasStatus = data.startupStage != null || data.fusionState != null;
    final horizontal = !hasStatus || data.horizontalAttitudeReady;
    final heading = !hasStatus || data.headingReady;

    if (hasAcc) {
      _acceleration.add(
        frame: frame,
        x: _finite(ax),
        y: _finite(ay),
        z: _finite(az),
        hasGps: hasGps,
        gpsWeek: gpsWeek,
        gpsTowNanos: gpsNanos,
        hasUtc: hasUtc,
        utcMicros: utcVal,
        maxPoints: maxPoints,
        yaw: false,
      );
    }
    if (hasGyro) {
      _gyroscope.add(
        frame: frame,
        x: _finite(wx),
        y: _finite(wy),
        z: _finite(wz),
        hasGps: hasGps,
        gpsWeek: gpsWeek,
        gpsTowNanos: gpsNanos,
        hasUtc: hasUtc,
        utcMicros: utcVal,
        maxPoints: maxPoints,
        yaw: false,
      );
    }
    if (hasMag) {
      _magnetic.add(
        frame: frame,
        x: _finite(mx),
        y: _finite(my),
        z: _finite(mz),
        hasGps: hasGps,
        gpsWeek: gpsWeek,
        gpsTowNanos: gpsNanos,
        hasUtc: hasUtc,
        utcMicros: utcVal,
        maxPoints: maxPoints,
        yaw: false,
      );
    }
    if (hasAtt) {
      final fRoll = horizontal ? _finite(roll) : null;
      final fPitch = horizontal ? _finite(pitch) : null;
      final rawYaw = heading ? _finite(yaw) : null;
      final fYaw = rawYaw == null ? null : _wrapHeadingDegrees(rawYaw);
      _attitude.add(
        frame: frame,
        x: fRoll,
        y: fPitch,
        z: fYaw,
        hasGps: hasGps,
        gpsWeek: gpsWeek,
        gpsTowNanos: gpsNanos,
        hasUtc: hasUtc,
        utcMicros: utcVal,
        maxPoints: maxPoints,
        yaw: true,
      );
    }
    if (hasVel) {
      _velocity.add(
        frame: frame,
        x: heading ? _finite(ve) : null,
        y: heading ? _finite(vn) : null,
        z: heading ? _finite(vu) : null,
        hasGps: hasGps,
        gpsWeek: gpsWeek,
        gpsTowNanos: gpsNanos,
        hasUtc: hasUtc,
        utcMicros: utcVal,
        maxPoints: maxPoints,
        yaw: false,
      );
    }
  }

  ImuFileDataset build() {
    final useGps = _firstFrame != null && _allGps && _hasGpsOrigin;
    final useUtc =
        !useGps && _firstFrame != null && _allUtc && _utcOrigin != null;
    return ImuFileDataset(
      sourcePath: sourcePath,
      frameCount: _frameCount,
      timeBasis: useGps
          ? 'GPS 时间'
          : useUtc
          ? 'UTC 时间'
          : '帧序号（时间缺失或时钟不一致）',
      xAxisLabel: useGps || useUtc ? '经过时间 (s)' : '帧序号',
      start: useGps
          ? _gpsStart
          : useUtc
          ? _utcStart
          : (_firstFrame ?? 0).toDouble(),
      end: useGps
          ? _gpsEnd
          : useUtc
          ? _utcEnd
          : (_lastFrame ?? 0).toDouble(),
      series: {
        for (final kind in ImuFileVector.values)
          kind: _seriesFor(kind).buildPoints(
            limit: maxPoints,
            useGps: useGps,
            useUtc: useUtc,
            gpsOriginWeek: _gpsOriginWeek,
            gpsOriginNanos: _gpsOriginNanos,
            utcOrigin: _utcOrigin ?? 0,
          ),
      },
    );
  }
}

double? _finite(double? value) =>
    value != null && value.isFinite ? value : null;

/// Signed display heading, preserving the sign of exact ±180° boundaries.
double _wrapHeadingDegrees(double value) {
  if (value >= -180 && value <= 180) return value;
  final wrapped = value % 360;
  if (wrapped > 180) return wrapped - 360;
  return wrapped == 180 && value < 0 ? -180 : wrapped;
}

double _gpsSecondsSince(int weekA, int nanosA, int weekB, int nanosB) {
  final weeks = weekA - weekB;
  // Subtract before converting to floating point, preserving submicrosecond
  // precision at week rollover. Very distant dates need no nanos precision.
  if (weeks.abs() < 10000) {
    return (weeks * 604800000000000 + nanosA - nanosB) / 1000000000;
  }
  return weeks * 604800.0 + (nanosA - nanosB) / 1000000000;
}

class _FileSeries {
  static const int _fVal0 = 1 << 0;
  static const int _fVal1 = 1 << 1;
  static const int _fVal2 = 1 << 2;
  static const int _fAxisBreak0 = 1 << 3;
  static const int _fAxisBreak1 = 1 << 4;
  static const int _fAxisBreak2 = 1 << 5;
  static const int _fGpsBreak = 1 << 6;
  static const int _fUtcBreak = 1 << 7;
  static const int _fYawBreak = 1 << 8;
  static const int _fHasGps = 1 << 9;
  static const int _fHasUtc = 1 << 10;

  Int32List _frames = Int32List(0);
  Float64List _v0 = Float64List(0);
  Float64List _v1 = Float64List(0);
  Float64List _v2 = Float64List(0);
  Uint16List _flags = Uint16List(0);
  Int32List _gpsWeek = Int32List(0);
  Int64List _gpsTowNanos = Int64List(0);
  Int64List _utcMicros = Int64List(0);
  int _length = 0;

  bool _hasPrevious = false;
  bool _prevHasGps = false;
  int _prevGpsWeek = 0;
  int _prevGpsTowNanos = 0;
  bool _prevHasUtc = false;
  int _prevUtcMicros = 0;
  int _prevFlags = 0;
  double _prevYaw = 0;
  double? _gpsStep;
  double? _utcStep;

  void _ensureCapacity(int needed) {
    if (_frames.length >= needed) return;
    final capacity = math.max(needed, math.max(256, _frames.length * 2));
    _frames = Int32List(capacity)..setRange(0, _length, _frames);
    _v0 = Float64List(capacity)..setRange(0, _length, _v0);
    _v1 = Float64List(capacity)..setRange(0, _length, _v1);
    _v2 = Float64List(capacity)..setRange(0, _length, _v2);
    _flags = Uint16List(capacity)..setRange(0, _length, _flags);
    _gpsWeek = Int32List(capacity)..setRange(0, _length, _gpsWeek);
    _gpsTowNanos = Int64List(capacity)..setRange(0, _length, _gpsTowNanos);
    _utcMicros = Int64List(capacity)..setRange(0, _length, _utcMicros);
  }

  void add({
    required int frame,
    required double? x,
    required double? y,
    required double? z,
    required bool hasGps,
    required int gpsWeek,
    required int gpsTowNanos,
    required bool hasUtc,
    required int utcMicros,
    required int maxPoints,
    required bool yaw,
  }) {
    final gpsDelta = _hasPrevious && _prevHasGps && hasGps
        ? _gpsSecondsSince(gpsWeek, gpsTowNanos, _prevGpsWeek, _prevGpsTowNanos)
        : null;
    final utcDelta = _hasPrevious && _prevHasUtc && hasUtc
        ? (utcMicros - _prevUtcMicros) / Duration.microsecondsPerSecond
        : null;
    final gpsBreak = _isDiscontinuity(gpsDelta, _gpsStep);
    final utcBreak = _isDiscontinuity(utcDelta, _utcStep);
    if (gpsDelta != null && gpsDelta > 0 && !gpsBreak) _gpsStep = gpsDelta;
    if (utcDelta != null && utcDelta > 0 && !utcBreak) _utcStep = utcDelta;

    final yawBreak =
        yaw &&
        _hasPrevious &&
        (_prevFlags & _fVal2) != 0 &&
        z != null &&
        (z - _prevYaw).abs() > 180;

    var flags = 0;
    if (x != null) flags |= _fVal0;
    if (y != null) flags |= _fVal1;
    if (z != null) flags |= _fVal2;
    if (gpsBreak) flags |= _fGpsBreak;
    if (utcBreak) flags |= _fUtcBreak;
    if (yawBreak) flags |= _fYawBreak;
    if (hasGps) flags |= _fHasGps;
    if (hasUtc) flags |= _fHasUtc;
    if (_hasPrevious) {
      if ((_prevFlags & _fVal0) == 0 && x != null) flags |= _fAxisBreak0;
      if ((_prevFlags & _fVal1) == 0 && y != null) flags |= _fAxisBreak1;
      if ((_prevFlags & _fVal2) == 0 && z != null) flags |= _fAxisBreak2;
    }

    _ensureCapacity(_length + 1);
    final idx = _length++;
    _frames[idx] = frame;
    _v0[idx] = x ?? 0.0;
    _v1[idx] = y ?? 0.0;
    _v2[idx] = z ?? 0.0;
    _flags[idx] = flags;
    _gpsWeek[idx] = gpsWeek;
    _gpsTowNanos[idx] = gpsTowNanos;
    _utcMicros[idx] = utcMicros;

    _hasPrevious = true;
    _prevHasGps = hasGps;
    _prevGpsWeek = gpsWeek;
    _prevGpsTowNanos = gpsTowNanos;
    _prevHasUtc = hasUtc;
    _prevUtcMicros = utcMicros;
    _prevFlags = flags;
    _prevYaw = z ?? 0.0;

    if (_length > maxPoints * 2) {
      _decimateInPlace(maxPoints);
    }
  }

  List<int> _selectIndices(int limit) {
    final len = _length;
    final selected = <int>{0, len - 1};
    if (limit < 13) {
      for (var index = 1; index < limit - 1; index++) {
        selected.add((index * (len - 1) / (limit - 1)).round());
      }
    } else {
      final bucketCount = (limit - 2) ~/ 11;
      final firstFrame = _frames[0];
      final frameSpan = _frames[len - 1] - firstFrame + 1;
      var first = 1;
      for (var bucket = 0; bucket < bucketCount; bucket++) {
        var end = first;
        final frameEnd = firstFrame + (bucket + 1) * frameSpan / bucketCount;
        while (end < len - 1 && _frames[end] < frameEnd) {
          end++;
        }
        if (end == first) continue;
        selected.add(first);
        selected.add(end - 1);
        for (var axis = 0; axis < 3; axis++) {
          final validBit = 1 << axis;
          final values = axis == 0
              ? _v0
              : axis == 1
              ? _v1
              : _v2;
          int? minIndex;
          int? maxIndex;
          int? nullIndex;
          for (var index = first; index < end; index++) {
            if ((_flags[index] & validBit) == 0) {
              nullIndex ??= index;
            } else {
              final value = values[index];
              if (minIndex == null || value < values[minIndex]) {
                minIndex = index;
              }
              if (maxIndex == null || value > values[maxIndex]) {
                maxIndex = index;
              }
            }
          }
          if (minIndex != null) selected.add(minIndex);
          if (maxIndex != null) selected.add(maxIndex);
          if (nullIndex != null) selected.add(nullIndex);
        }
        first = end;
      }
    }
    return selected.toList()..sort();
  }

  void _decimateInPlace(int limit) {
    if (_length <= limit) return;
    final ordered = _selectIndices(limit);
    var cursor = 0;
    const breakMask =
        _fAxisBreak0 |
        _fAxisBreak1 |
        _fAxisBreak2 |
        _fGpsBreak |
        _fUtcBreak |
        _fYawBreak;
    for (var out = 0; out < ordered.length; out++) {
      final index = ordered[out];
      var mergedBreaks = 0;
      for (; cursor <= index; cursor++) {
        mergedBreaks |= _flags[cursor] & breakMask;
      }
      _frames[out] = _frames[index];
      _v0[out] = _v0[index];
      _v1[out] = _v1[index];
      _v2[out] = _v2[index];
      _flags[out] = _flags[index] | mergedBreaks;
      _gpsWeek[out] = _gpsWeek[index];
      _gpsTowNanos[out] = _gpsTowNanos[index];
      _utcMicros[out] = _utcMicros[index];
    }
    _length = ordered.length;
  }

  List<ImuFilePoint> buildPoints({
    required int limit,
    required bool useGps,
    required bool useUtc,
    required int gpsOriginWeek,
    required int gpsOriginNanos,
    required int utcOrigin,
  }) {
    if (_length == 0) return const [];
    const breakMask =
        _fAxisBreak0 |
        _fAxisBreak1 |
        _fAxisBreak2 |
        _fGpsBreak |
        _fUtcBreak |
        _fYawBreak;
    final needsDecimation = _length > limit;
    final ordered = needsDecimation ? _selectIndices(limit) : null;
    final count = ordered?.length ?? _length;
    final result = List<ImuFilePoint>.filled(
      count,
      ImuFilePoint(time: 0, values: const [null, null, null]),
    );
    var cursor = 0;
    for (var out = 0; out < count; out++) {
      final index = ordered == null ? out : ordered[out];
      var flags = _flags[index];
      if (needsDecimation) {
        var mergedBreaks = 0;
        for (; cursor <= index; cursor++) {
          mergedBreaks |= _flags[cursor] & breakMask;
        }
        flags |= mergedBreaks;
      }
      final time = useGps
          ? _gpsSecondsSince(
              _gpsWeek[index],
              _gpsTowNanos[index],
              gpsOriginWeek,
              gpsOriginNanos,
            )
          : useUtc
          ? (_utcMicros[index] - utcOrigin) / Duration.microsecondsPerSecond
          : _frames[index].toDouble();
      final breakBefore = useGps
          ? (flags & _fGpsBreak) != 0
          : useUtc
          ? (flags & _fUtcBreak) != 0
          : (flags & (_fGpsBreak | _fUtcBreak)) != 0;
      final ab0 = (flags & _fAxisBreak0) != 0;
      final ab1 = (flags & _fAxisBreak1) != 0;
      final ab2 = (flags & (_fAxisBreak2 | _fYawBreak)) != 0;
      result[out] = ImuFilePoint(
        time: time,
        values: [
          (flags & _fVal0) != 0 ? _v0[index] : null,
          (flags & _fVal1) != 0 ? _v1[index] : null,
          (flags & _fVal2) != 0 ? _v2[index] : null,
        ],
        breakBefore: breakBefore,
        axisBreaks: (ab0 || ab1 || ab2)
            ? [ab0, ab1, ab2]
            : ImuFilePoint._noAxisBreaks,
      );
    }
    return result;
  }
}

bool _isDiscontinuity(double? delta, double? step) =>
    delta != null && (delta < 0 || delta > math.max(1, (step ?? 0) * 10));

/// Streams and decodes off the UI isolate without publishing live sensor data.
Future<ImuFileDataset> loadImuFile(String path) =>
    Isolate.run(() => _loadImuFileInIsolate(path));

Future<ImuFileDataset> _loadImuFileInIsolate(String path) async {
  final builder = ImuFileBuilder(path);
  final parser = ImuDataParser();
  await for (final chunk in File(path).openRead()) {
    // Small parser batches avoid repeatedly shifting a whole file-stream chunk.
    for (var offset = 0; offset < chunk.length; offset += 4096) {
      parser.parseData(
        chunk.sublist(offset, math.min(offset + 4096, chunk.length)),
        builder.add,
        broadcast: false,
      );
    }
  }
  return builder.build();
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
