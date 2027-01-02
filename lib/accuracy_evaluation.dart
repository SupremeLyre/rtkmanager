import 'dart:ffi';
import 'dart:math' as math;
import 'dart:typed_data';

import 'native/rtk_core_bindings.dart';
import 'native/rtk_ffi_memory.dart';
import 'position_data.dart';
import 'truth_data.dart';

class EvaluationOptions {
  const EvaluationOptions({
    this.calibrate = true,
    this.maxInterpolationGapSeconds = 2,
    this.timeOffsetSeconds = 0,
    this.ggaDate,
    this.calibrationStart,
    this.calibrationEnd,
    this.stableRtkMinDurationSeconds = 10,
    this.stableRtkMaxGapSeconds = 2,
    this.stationarySpeedThresholdMps = 0.1,
    this.stablePositionThresholdMeters = 0.2,
  });

  final bool calibrate;
  final double maxInterpolationGapSeconds;
  final double timeOffsetSeconds;
  final DateTime? ggaDate;
  final DateTime? calibrationStart;
  final DateTime? calibrationEnd;
  final double stableRtkMinDurationSeconds;
  final double stableRtkMaxGapSeconds;
  final double stationarySpeedThresholdMps;
  final double stablePositionThresholdMeters;
}

class ErrorVector {
  const ErrorVector({double? x, double? y, double? z})
    : _present =
          (x != null ? 1 : 0) | (y != null ? 2 : 0) | (z != null ? 4 : 0),
      _x = x ?? 0.0,
      _y = y ?? 0.0,
      _z = z ?? 0.0;

  final int _present;
  final double _x;
  final double _y;
  final double _z;
  double? get x => (_present & 1) != 0 ? _x : null;
  double? get y => (_present & 2) != 0 ? _y : null;
  double? get z => (_present & 4) != 0 ? _z : null;
  double? get horizontal =>
      (_present & 3) != 3 ? null : math.sqrt(_x * _x + _y * _y);
  double? get norm =>
      (_present & 7) != 7 ? null : math.sqrt(_x * _x + _y * _y + _z * _z);
}

class AxisStatistics {
  const AxisStatistics({required this.count, this.bias, this.rmse, this.std});

  final int count;
  final double? bias;
  final double? rmse;
  final double? std;
}

class AccuracyStatistics {
  const AccuracyStatistics({
    required this.x,
    required this.y,
    required this.z,
    this.horizontalRmse,
    this.threeDimensionalRmse,
  });

  final AxisStatistics x;
  final AxisStatistics y;
  final AxisStatistics z;
  final double? horizontalRmse;
  final double? threeDimensionalRmse;
  int get count => math.max(x.count, math.max(y.count, z.count));
}

class AccuracyCalibration {
  const AccuracyCalibration({
    this.positionOffset = const ErrorVector(),
    this.velocityOffset = const ErrorVector(),
    this.attitudeOffset = const ErrorVector(),
    this.positionCount = 0,
    this.velocityCount = 0,
    this.attitudeCount = 0,
    this.tiltCount = 0,
    this.headingCount = 0,
    this.headingBias,
    this.headingBiasCount = 0,
    this.attitudeReferenceTime,
    this.stableRtkCount = 0,
    this.unavailableReason,
    this.intervalStart,
    this.intervalEnd,
  });

  final ErrorVector positionOffset;
  final ErrorVector velocityOffset;
  final ErrorVector attitudeOffset;
  final int positionCount;
  final int velocityCount;
  final int attitudeCount;
  final int tiltCount;
  final int headingCount;
  final double? headingBias;
  final int headingBiasCount;
  final DateTime? attitudeReferenceTime;
  final int stableRtkCount;
  final String? unavailableReason;
  final DateTime? intervalStart;
  final DateTime? intervalEnd;
  bool get applied =>
      positionCount > 0 ||
      velocityCount > 0 ||
      attitudeCount > 0 ||
      tiltCount > 0 ||
      headingBiasCount > 0;
}

class EpochError {
  EpochError({
    required this.point,
    required this.pointIndex,
    required DateTime utcTime,
    required this.truth,
    required this.rawPosition,
    required this.correctedPosition,
    required this.rawVelocity,
    required this.correctedVelocity,
    required this.rawAttitude,
    required this.correctedAttitude,
  }) : utcMicrosecondsSinceEpoch = utcTime.toUtc().microsecondsSinceEpoch;

  const EpochError.fromMicros({
    required this.point,
    required this.pointIndex,
    required this.utcMicrosecondsSinceEpoch,
    required this.truth,
    required this.rawPosition,
    required this.correctedPosition,
    required this.rawVelocity,
    required this.correctedVelocity,
    required this.rawAttitude,
    required this.correctedAttitude,
  });

  final PositionHistoryPoint point;
  final int pointIndex;
  final int utcMicrosecondsSinceEpoch;
  DateTime get utcTime =>
      DateTime.fromMicrosecondsSinceEpoch(utcMicrosecondsSinceEpoch, isUtc: true);
  final TruthSample truth;
  final ErrorVector rawPosition;
  final ErrorVector correctedPosition;
  final ErrorVector rawVelocity;
  final ErrorVector correctedVelocity;
  final ErrorVector rawAttitude;
  final ErrorVector correctedAttitude;

  EpochError withPoint(PositionHistoryPoint value, {int? pointIndex}) =>
      EpochError.fromMicros(
        point: value,
        pointIndex: pointIndex ?? this.pointIndex,
        utcMicrosecondsSinceEpoch: utcMicrosecondsSinceEpoch,
        truth: truth,
        rawPosition: rawPosition,
        correctedPosition: correctedPosition,
        rawVelocity: rawVelocity,
        correctedVelocity: correctedVelocity,
        rawAttitude: rawAttitude,
        correctedAttitude: correctedAttitude,
      );
}

class LayerAccuracyEvaluation {
  LayerAccuracyEvaluation({
    required this.layerId,
    required this.label,
    required this.sourcePath,
    required List<EpochError> records,
    required this.calibration,
    required Map<String, AccuracyStatistics> statistics,
    required Map<String, AccuracyStatistics> rawStatistics,
  }) : records = List.unmodifiable(records),
       statistics = Map.unmodifiable(statistics),
       rawStatistics = Map.unmodifiable(rawStatistics);

  final String layerId;
  final String label;
  final String? sourcePath;
  final List<EpochError> records;
  final AccuracyCalibration calibration;
  final Map<String, AccuracyStatistics> statistics;
  final Map<String, AccuracyStatistics> rawStatistics;
}

class AccuracyEvaluation {
  AccuracyEvaluation({
    required List<LayerAccuracyEvaluation> layers,
    required List<EpochError> records,
    required this.unmatchedCount,
    required Map<String, int> unmatchedReasons,
    Map<int, String> unmatchedPointReasons = const {},
  }) : layers = List.unmodifiable(layers),
       records = List.unmodifiable(records),
       unmatchedReasons = Map.unmodifiable(unmatchedReasons),
       unmatchedPointReasons = Map.unmodifiable(unmatchedPointReasons);

  final List<LayerAccuracyEvaluation> layers;
  final List<EpochError> records;
  final int unmatchedCount;
  final Map<String, int> unmatchedReasons;
  final Map<int, String> unmatchedPointReasons;

  AccuracyEvaluation withPoints(List<PositionHistoryPoint> points) {
    final remapped = <int, EpochError>{
      for (final record in records)
        record.pointIndex: record.withPoint(points[record.pointIndex]),
    };
    return AccuracyEvaluation(
      layers: [
        for (final layer in layers)
          LayerAccuracyEvaluation(
            layerId: layer.layerId,
            label: layer.label,
            sourcePath: layer.sourcePath,
            records: [
              for (final record in layer.records) remapped[record.pointIndex]!,
            ],
            calibration: layer.calibration,
            statistics: layer.statistics,
            rawStatistics: layer.rawStatistics,
          ),
      ],
      records: [for (final record in records) remapped[record.pointIndex]!],
      unmatchedCount: unmatchedCount,
      unmatchedReasons: unmatchedReasons,
      unmatchedPointReasons: unmatchedPointReasons,
    );
  }
}

const int _pfHasLat = 1 << 0;
const int _pfHasLon = 1 << 1;
const int _pfHasAlt = 1 << 2;
const int _pfHasVe = 1 << 3;
const int _pfHasVn = 1 << 4;
const int _pfHasVu = 1 << 5;
const int _pfHasAbs = 1 << 6;
const int _pfHasTod = 1 << 7;
const int _pfHasImu = 1 << 8;
const int _pfHorizReady = 1 << 9;
const int _pfHeadReady = 1 << 10;
const int _pfHasRoll = 1 << 11;
const int _pfHasPitch = 1 << 12;
const int _pfHasYaw = 1 << 13;
const int _pfHasGnss = 1 << 14;
const int _pfHasFusion = 1 << 15;

const List<String> _unmatchedReasonMessages = [
  '缺少有效的 UTC 时间',
  '真值为空',
  'GGA 日期不明确，请指定 GGA 日期',
  '缺少有效的原始 WGS-84 经纬度',
  '超出真值时间范围或真值间隔过大',
];

DateTime? _pointAbsoluteTime(PositionHistoryPoint point) {
  final imu = point.imuData;
  if (imu != null && imu.gpsWeek != null && imu.gpsTowNanos != null) {
    try {
      return gpsTimeToUtc(imu.gpsWeek!, imu.gpsTowNanos! / 1e9);
    } on FormatException {
      return null;
    }
  }
  if (point.utcDateTime != null) return point.utcDateTime!.toUtc();
  if (imu == null) return null;
  final subsecond = imu.utcSubsecondUsec ?? 0;
  if (subsecond < 0 || subsecond >= 1000000) return null;
  final y = imu.utcYear, mo = imu.utcMonth, d = imu.utcDay;
  final h = imu.utcHour, mi = imu.utcMin, s = imu.utcSec;
  if (y == null || mo == null || d == null || h == null || mi == null || s == null) {
    return null;
  }
  final value =
      '${y.toString().padLeft(4, '0')}'
      '${mo.toString().padLeft(2, '0')}'
      '${d.toString().padLeft(2, '0')}'
      '${h.toString().padLeft(2, '0')}'
      '${mi.toString().padLeft(2, '0')}'
      '${s.toString().padLeft(2, '0')}';
  return parseCompactUtc(value)?.add(Duration(microseconds: subsecond));
}

/// Shared native SoA packing helper for both sync [evaluateAccuracy] and
/// async [AccuracyController.evaluate].
({List<String?> sourcePaths}) packEvalInputIntoArena(
  RtkArena arena,
  RtkEvalInputStruct dst,
  List<PositionHistoryPoint> points,
  TruthDataset truth,
  EvaluationOptions options,
) {
  final pc = points.length;
  final sourcePaths = <String?>[];
  final sourceMap = <String?, int>{};

  final typeStatus = arena.allocBytes<Uint16>(math.max(1, pc) * 2);
  final sourceIdx = arena.allocBytes<Int32>(math.max(1, pc) * 4);
  final flags = arena.allocBytes<Uint16>(math.max(1, pc) * 2);
  final lat = arena.allocBytes<Double>(math.max(1, pc) * 8);
  final lon = arena.allocBytes<Double>(math.max(1, pc) * 8);
  final alt = arena.allocBytes<Double>(math.max(1, pc) * 8);
  final ve = arena.allocBytes<Double>(math.max(1, pc) * 8);
  final vn = arena.allocBytes<Double>(math.max(1, pc) * 8);
  final vu = arena.allocBytes<Double>(math.max(1, pc) * 8);
  final absMicros = arena.allocBytes<Int64>(math.max(1, pc) * 8);
  final tod = arena.allocBytes<Double>(math.max(1, pc) * 8);
  final roll = arena.allocBytes<Double>(math.max(1, pc) * 8);
  final pitch = arena.allocBytes<Double>(math.max(1, pc) * 8);
  final yaw = arena.allocBytes<Double>(math.max(1, pc) * 8);
  final gnssState = arena.allocBytes<Int8>(math.max(1, pc));
  final fusionState = arena.allocBytes<Int8>(math.max(1, pc));

  final tsView = typeStatus.asTypedList(pc);
  final siView = sourceIdx.asTypedList(pc);
  final flView = flags.asTypedList(pc);
  final latView = lat.asTypedList(pc);
  final lonView = lon.asTypedList(pc);
  final altView = alt.asTypedList(pc);
  final veView = ve.asTypedList(pc);
  final vnView = vn.asTypedList(pc);
  final vuView = vu.asTypedList(pc);
  final absView = absMicros.asTypedList(pc);
  final todView = tod.asTypedList(pc);
  final rView = roll.asTypedList(pc);
  final pView = pitch.asTypedList(pc);
  final yView = yaw.asTypedList(pc);
  final gView = gnssState.asTypedList(pc);
  final fView = fusionState.asTypedList(pc);

  for (var i = 0; i < pc; i++) {
    final p = points[i];
    final imu = p.imuData;
    tsView[i] = p.type.index | (p.status << 2);
    final src = p.sourcePath;
    var sIdx = sourceMap[src];
    if (sIdx == null) {
      sIdx = sourcePaths.length;
      sourceMap[src] = sIdx;
      sourcePaths.add(src);
    }
    siView[i] = sIdx;

    var f = 0;
    final pLat = p.wgs84Latitude ?? imu?.lat;
    final pLon = p.wgs84Longitude ?? imu?.lon;
    final pAlt = p.ellipsoidHeight ?? imu?.alt;
    final pVe = p.velocityEast ?? imu?.ve;
    final pVn = p.velocityNorth ?? imu?.vn;
    final pVu = p.velocityUp ?? imu?.vu;
    if (pLat != null) {
      f |= _pfHasLat;
      latView[i] = pLat;
    }
    if (pLon != null) {
      f |= _pfHasLon;
      lonView[i] = pLon;
    }
    if (pAlt != null) {
      f |= _pfHasAlt;
      altView[i] = pAlt;
    }
    if (pVe != null) {
      f |= _pfHasVe;
      veView[i] = pVe;
    }
    if (pVn != null) {
      f |= _pfHasVn;
      vnView[i] = pVn;
    }
    if (pVu != null) {
      f |= _pfHasVu;
      vuView[i] = pVu;
    }
    final abs = _pointAbsoluteTime(p);
    if (abs != null) {
      f |= _pfHasAbs;
      absView[i] = abs.toUtc().microsecondsSinceEpoch;
    }
    if (p.type == PointType.gga) {
      final t =
          p.utcSecondsOfDay ??
          (p.posInfo?.utcTime == null
              ? null
              : parseUtcSecondsOfDay(p.posInfo!.utcTime));
      if (t != null) {
        f |= _pfHasTod;
        todView[i] = t;
      }
    }
    if (imu != null) {
      f |= _pfHasImu;
      if (imu.horizontalAttitudeReady) f |= _pfHorizReady;
      if (imu.headingReady) f |= _pfHeadReady;
      final ir = imu.roll;
      final ip = imu.pitch;
      final iy = imu.yaw;
      if (ir != null) {
        f |= _pfHasRoll;
        rView[i] = ir;
      }
      if (ip != null) {
        f |= _pfHasPitch;
        pView[i] = ip;
      }
      if (iy != null) {
        f |= _pfHasYaw;
        yView[i] = iy;
      }
      final ig = imu.gnssState;
      final ifu = imu.fusionState;
      if (ig != null) {
        f |= _pfHasGnss;
        gView[i] = ig;
      }
      if (ifu != null) {
        f |= _pfHasFusion;
        fView[i] = ifu;
      }
    }
    flView[i] = f;
  }

  final samples = truth.samples;
  final tc = samples.length;
  final tUtc = arena.allocBytes<Int64>(math.max(1, tc) * 8);
  final tFlags = arena.allocBytes<Uint8>(math.max(1, tc));
  final tLat = arena.allocBytes<Double>(math.max(1, tc) * 8);
  final tLon = arena.allocBytes<Double>(math.max(1, tc) * 8);
  final tH = arena.allocBytes<Double>(math.max(1, tc) * 8);
  final tVe = arena.allocBytes<Double>(math.max(1, tc) * 8);
  final tVn = arena.allocBytes<Double>(math.max(1, tc) * 8);
  final tVu = arena.allocBytes<Double>(math.max(1, tc) * 8);
  final tR = arena.allocBytes<Double>(math.max(1, tc) * 8);
  final tP = arena.allocBytes<Double>(math.max(1, tc) * 8);
  final tHd = arena.allocBytes<Double>(math.max(1, tc) * 8);

  final tuView = tUtc.asTypedList(tc);
  final tfView = tFlags.asTypedList(tc);
  final tlView = tLat.asTypedList(tc);
  final tloView = tLon.asTypedList(tc);
  final thView = tH.asTypedList(tc);
  final tveView = tVe.asTypedList(tc);
  final tvnView = tVn.asTypedList(tc);
  final tvuView = tVu.asTypedList(tc);
  final trView = tR.asTypedList(tc);
  final tpView = tP.asTypedList(tc);
  final thdView = tHd.asTypedList(tc);

  for (var i = 0; i < tc; i++) {
    final s = samples[i];
    tuView[i] = s.utcMicrosecondsSinceEpoch;
    tfView[i] = s.presentFlags;
    tlView[i] = s.latitude;
    tloView[i] = s.longitude;
    thView[i] = s.height ?? 0.0;
    tveView[i] = s.velocityEast ?? 0.0;
    tvnView[i] = s.velocityNorth ?? 0.0;
    tvuView[i] = s.velocityUp ?? 0.0;
    trView[i] = s.roll ?? 0.0;
    tpView[i] = s.pitch ?? 0.0;
    thdView[i] = s.heading ?? 0.0;
  }

  dst
    ..pointCount = pc
    ..typeStatus = typeStatus
    ..sourceIndices = sourceIdx
    ..flags = flags
    ..lat = lat
    ..lon = lon
    ..alt = alt
    ..ve = ve
    ..vn = vn
    ..vu = vu
    ..absMicros = absMicros
    ..tod = tod
    ..roll = roll
    ..pitch = pitch
    ..yaw = yaw
    ..gnssState = gnssState
    ..fusionState = fusionState
    ..truthCount = tc
    ..truthUtcMicros = tUtc
    ..truthFlags = tFlags
    ..truthLat = tLat
    ..truthLon = tLon
    ..truthHeight = tH
    ..truthVe = tVe
    ..truthVn = tVn
    ..truthVu = tVu
    ..truthRoll = tR
    ..truthPitch = tP
    ..truthHeading = tHd;

  final ggaDate = options.ggaDate?.toUtc();
  final calStart = options.calibrationStart?.toUtc();
  final calEnd = options.calibrationEnd?.toUtc();
  dst.options
    ..calibrate = options.calibrate ? 1 : 0
    ..hasGgaDate = ggaDate != null ? 1 : 0
    ..ggaDateDayMicros = ggaDate == null
        ? 0
        : DateTime.utc(ggaDate.year, ggaDate.month, ggaDate.day)
              .microsecondsSinceEpoch
    ..hasCalStart = calStart != null ? 1 : 0
    ..hasCalEnd = calEnd != null ? 1 : 0
    ..calStartMicros = calStart?.microsecondsSinceEpoch ?? 0
    ..calEndMicros = calEnd?.microsecondsSinceEpoch ?? 0
    ..maxInterpolationGapSeconds = options.maxInterpolationGapSeconds
    ..timeOffsetSeconds = options.timeOffsetSeconds
    ..stableRtkMinDurationSeconds = options.stableRtkMinDurationSeconds
    ..stableRtkMaxGapSeconds = options.stableRtkMaxGapSeconds
    ..stationarySpeedThresholdMps = options.stationarySpeedThresholdMps
    ..stablePositionThresholdMeters = options.stablePositionThresholdMeters;

  return (sourcePaths: sourcePaths);
}

ErrorVector _vecFromPresent(int present, double x, double y, double z) =>
    ErrorVector(
      x: (present & 1) != 0 ? x : null,
      y: (present & 2) != 0 ? y : null,
      z: (present & 4) != 0 ? z : null,
    );

ErrorVector _vecFromFlat(int flags, Float64List values, int base) =>
    ErrorVector(
      x: (flags & 1) != 0 ? values[base] : null,
      y: (flags & 2) != 0 ? values[base + 1] : null,
      z: (flags & 4) != 0 ? values[base + 2] : null,
    );

AxisStatistics _axisFromNative(RtkAxisStatsStruct s) => AxisStatistics(
  count: s.count,
  bias: (s.flags & 1) != 0 ? s.bias : null,
  rmse: (s.flags & 2) != 0 ? s.rmse : null,
  std: (s.flags & 4) != 0 ? s.stdDev : null,
);

AccuracyStatistics _statsFromNative(RtkAccuracyStatsStruct s) =>
    AccuracyStatistics(
      x: _axisFromNative(s.x),
      y: _axisFromNative(s.y),
      z: _axisFromNative(s.z),
      horizontalRmse: (s.flags & 1) != 0 ? s.horizontalRmse : null,
      threeDimensionalRmse: (s.flags & 2) != 0 ? s.threeDRmse : null,
    );

AccuracyEvaluation unpackNativeEvalResult(
  Pointer<RtkEvalResultStruct> resPtr,
  List<PositionHistoryPoint> points,
  List<String?> sourcePaths,
) {
  final r = resPtr.ref;
  final rc = r.recordCount;
  final records = rc == 0
      ? const <EpochError>[]
      : (() {
          final pIdx = r.pointIndices.asTypedList(rc);
          final uMicros = r.utcMicros.asTypedList(rc);
          final tMicros = r.truthMicros.asTypedList(rc);
          final tFlags = r.truthFlags.asTypedList(rc);
          final tVals = r.truthValues.asTypedList(rc * 9);
          final vFlags = r.vectorFlags.asTypedList(rc * 6);
          final vVals = r.vectorValues.asTypedList(rc * 18);
          return List<EpochError>.generate(rc, (i) {
            final ptIdx = pIdx[i];
            final tf = tFlags[i];
            final tb = i * 9;
            final fb = i * 6;
            final vb = i * 18;
            return EpochError.fromMicros(
              point: points[ptIdx],
              pointIndex: ptIdx,
              utcMicrosecondsSinceEpoch: uMicros[i],
              truth: TruthSample.fromMicros(
                utcMicros: tMicros[i],
                latitude: tVals[tb],
                longitude: tVals[tb + 1],
                height: (tf & 1) != 0 ? tVals[tb + 2] : null,
                velocityEast: (tf & 2) != 0 ? tVals[tb + 3] : null,
                velocityNorth: (tf & 4) != 0 ? tVals[tb + 4] : null,
                velocityUp: (tf & 8) != 0 ? tVals[tb + 5] : null,
                roll: (tf & 16) != 0 ? tVals[tb + 6] : null,
                pitch: (tf & 32) != 0 ? tVals[tb + 7] : null,
                heading: (tf & 64) != 0 ? tVals[tb + 8] : null,
              ),
              rawPosition: _vecFromFlat(vFlags[fb], vVals, vb),
              correctedPosition: _vecFromFlat(vFlags[fb + 1], vVals, vb + 3),
              rawVelocity: _vecFromFlat(vFlags[fb + 2], vVals, vb + 6),
              correctedVelocity: _vecFromFlat(vFlags[fb + 3], vVals, vb + 9),
              rawAttitude: _vecFromFlat(vFlags[fb + 4], vVals, vb + 12),
              correctedAttitude: _vecFromFlat(vFlags[fb + 5], vVals, vb + 15),
            );
          }, growable: false);
        })();

  final layers = <LayerAccuracyEvaluation>[];
  for (var li = 0; li < r.layerCount; li++) {
    final lr = r.layers[li];
    final pType = PointType.values[lr.pointType.clamp(0, PointType.values.length - 1)];
    final srcPath = sourcePaths[lr.sourceIndex];
    final layerId = srcPath == null ? pType.name : 'file:$srcPath:${pType.name}';
    final c = lr.calibration;
    final reason = switch (c.unavailableReasonCode) {
      1 => '未启用自动标定。',
      2 => '没有满足静止、连续稳定及时间区间要求的 RTK 固定 解，位置和速度保留原始误差。',
      3 => '没有满足静止、连续稳定及时间区间要求的 PPP 解，位置和速度保留原始误差。',
      _ => null,
    };
    final calibration = AccuracyCalibration(
      positionOffset: _vecFromPresent(
        c.posOffset.present,
        c.posOffset.x,
        c.posOffset.y,
        c.posOffset.z,
      ),
      velocityOffset: _vecFromPresent(
        c.velOffset.present,
        c.velOffset.x,
        c.velOffset.y,
        c.velOffset.z,
      ),
      attitudeOffset: _vecFromPresent(
        c.attOffset.present,
        c.attOffset.x,
        c.attOffset.y,
        c.attOffset.z,
      ),
      positionCount: c.positionCount,
      velocityCount: c.velocityCount,
      attitudeCount: c.attitudeCount,
      tiltCount: c.tiltCount,
      headingCount: c.headingCount,
      headingBias: c.hasHeadingBias != 0 ? c.headingBias : null,
      headingBiasCount: c.headingBiasCount,
      attitudeReferenceTime: c.hasAttRefTime != 0
          ? DateTime.fromMicrosecondsSinceEpoch(c.attRefTimeMicros, isUtc: true)
          : null,
      stableRtkCount: c.stableRtkCount,
      unavailableReason: reason,
      intervalStart: c.hasIntervalStart != 0
          ? DateTime.fromMicrosecondsSinceEpoch(
              c.intervalStartMicros,
              isUtc: true,
            )
          : null,
      intervalEnd: c.hasIntervalEnd != 0
          ? DateTime.fromMicrosecondsSinceEpoch(c.intervalEndMicros, isUtc: true)
          : null,
    );
    final recIdx = lr.recordCount > 0
        ? lr.recordIndices.asTypedList(lr.recordCount)
        : null;
    layers.add(
      LayerAccuracyEvaluation(
        layerId: layerId,
        label: pType.name.toUpperCase(),
        sourcePath: srcPath,
        records: recIdx == null
            ? const []
            : List<EpochError>.generate(
                lr.recordCount,
                (i) => records[recIdx[i]],
                growable: false,
              ),
        calibration: calibration,
        statistics: {
          'position': _statsFromNative(lr.stats[0]),
          'velocity': _statsFromNative(lr.stats[1]),
          'attitude': _statsFromNative(lr.stats[2]),
        },
        rawStatistics: {
          'position': _statsFromNative(lr.rawStats[0]),
          'velocity': _statsFromNative(lr.rawStats[1]),
          'attitude': _statsFromNative(lr.rawStats[2]),
        },
      ),
    );
  }

  final uc = r.unmatchedCount;
  final unmatchedReasons = <String, int>{};
  final unmatchedPointReasons = <int, String>{};
  if (uc > 0) {
    final uPts = r.unmatchedPointIndices.asTypedList(uc);
    final uCodes = r.unmatchedReasonCodes.asTypedList(uc);
    for (var i = 0; i < uc; i++) {
      final code = uCodes[i];
      final msg = (code >= 0 && code < _unmatchedReasonMessages.length)
          ? _unmatchedReasonMessages[code]
          : _unmatchedReasonMessages.last;
      unmatchedPointReasons[uPts[i]] = msg;
      unmatchedReasons.update(msg, (n) => n + 1, ifAbsent: () => 1);
    }
  }

  return AccuracyEvaluation(
    layers: layers,
    records: records,
    unmatchedCount: r.unmatchedTotal,
    unmatchedReasons: unmatchedReasons,
    unmatchedPointReasons: unmatchedPointReasons,
  );
}

AccuracyEvaluation evaluateAccuracy({
  required List<PositionHistoryPoint> points,
  required TruthDataset truth,
  EvaluationOptions options = const EvaluationOptions(),
}) {
  return withRtkArena((arena) {
    final inPtr = arena.allocBytes<RtkEvalInputStruct>(
      sizeOf<RtkEvalInputStruct>(),
    );
    final packed = packEvalInputIntoArena(
      arena,
      inPtr.ref,
      points,
      truth,
      options,
    );
    final outPtr = arena.allocBytes<Pointer<RtkEvalResultStruct>>(8);
    final errBuf = arena.allocBytes<Char>(512);
    final rc = RtkCoreBindings.instance.accuracyEvaluate(
      inPtr,
      outPtr,
      errBuf,
      512,
    );
    if (rc != RtkStatus.ok) {
      throw FormatException(RtkNativeMemory.fromNativeCStr(errBuf));
    }
    final resPtr = outPtr.value;
    try {
      return unpackNativeEvalResult(resPtr, points, packed.sourcePaths);
    } finally {
      RtkCoreBindings.instance.accuracyResultFree(resPtr);
    }
  });
}
