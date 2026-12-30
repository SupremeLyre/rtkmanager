import 'dart:collection';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:latlong2/latlong.dart';

import 'accuracy_evaluation.dart';
import 'imu_data_parser.dart';
import 'position_data.dart';
import 'truth_data.dart';

typedef _CompactPointTable = ({
  int count,
  List<String?> sourcePaths,
  TransferableTypedData typeStatus,
  TransferableTypedData sourceIndices,
  TransferableTypedData flags,
  TransferableTypedData lat,
  TransferableTypedData lon,
  TransferableTypedData? alt,
  TransferableTypedData? ve,
  TransferableTypedData? vn,
  TransferableTypedData? vu,
  TransferableTypedData? absMicros,
  TransferableTypedData? tod,
  TransferableTypedData? roll,
  TransferableTypedData? pitch,
  TransferableTypedData? yaw,
  TransferableTypedData? gnssState,
  TransferableTypedData? fusionState,
});

typedef _CompactTruthTable = ({
  String sourcePath,
  List<String> headers,
  TruthColumnMapping mapping,
  int skippedRows,
  int count,
  TransferableTypedData utcMicros,
  TransferableTypedData flags,
  TransferableTypedData lat,
  TransferableTypedData lon,
  TransferableTypedData? height,
  TransferableTypedData? ve,
  TransferableTypedData? vn,
  TransferableTypedData? vu,
  TransferableTypedData? roll,
  TransferableTypedData? pitch,
  TransferableTypedData? heading,
});

typedef _TruthImportRequest = ({
  String path,
  TruthColumnMapping? mapping,
  int gpsUtcOffsetSeconds,
});

typedef _CompactLayerMeta = ({
  String layerId,
  String label,
  String? sourcePath,
  AccuracyCalibration calibration,
  Map<String, AccuracyStatistics> statistics,
  Map<String, AccuracyStatistics> rawStatistics,
  TransferableTypedData recordIndices,
});

typedef _CompactEvaluationResult = ({
  int recordCount,
  TransferableTypedData pointIndices,
  TransferableTypedData utcMicros,
  TransferableTypedData truthMicros,
  TransferableTypedData truthFlags,
  TransferableTypedData truthValues, // 9 doubles per record
  TransferableTypedData vectorFlags, // 6 bytes per record
  TransferableTypedData vectorValues, // 18 doubles per record
  List<_CompactLayerMeta> layers,
  int unmatchedCount,
  Map<String, int> unmatchedReasons,
  List<String> reasonTable,
  TransferableTypedData unmatchedPointIndices,
  TransferableTypedData unmatchedReasonIndices,
});

typedef _CompactEvaluationJob = ({
  _CompactPointTable points,
  _CompactTruthTable truth,
  EvaluationOptions options,
});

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

const int _tfHeight = 1 << 0;
const int _tfVe = 1 << 1;
const int _tfVn = 1 << 2;
const int _tfVu = 1 << 3;
const int _tfRoll = 1 << 4;
const int _tfPitch = 1 << 5;
const int _tfHeading = 1 << 6;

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
  return imu == null ? null : imuUtcDateTime(imu);
}

_CompactPointTable _packPoints(List<PositionHistoryPoint> points) {
  final count = points.length;
  final sourcePaths = <String?>[];
  final sourceMap = <String?, int>{};
  final typeStatus = Uint16List(count);
  final sourceIndices = Int32List(count);
  final flags = Uint16List(count);
  final lat = Float64List(count);
  final lon = Float64List(count);
  Float64List? alt, ve, vn, vu, tod, roll, pitch, yaw;
  Int64List? absMicros;
  Int8List? gnssState, fusionState;

  for (var i = 0; i < count; i++) {
    final p = points[i];
    final imu = p.imuData;
    typeStatus[i] = p.type.index | (p.status << 2);
    final src = p.sourcePath;
    var sIdx = sourceMap[src];
    if (sIdx == null) {
      sIdx = sourcePaths.length;
      sourceMap[src] = sIdx;
      sourcePaths.add(src);
    }
    sourceIndices[i] = sIdx;

    var f = 0;
    final pLat = p.wgs84Latitude ?? imu?.lat;
    final pLon = p.wgs84Longitude ?? imu?.lon;
    final pAlt = p.ellipsoidHeight ?? imu?.alt;
    final pVe = p.velocityEast ?? imu?.ve;
    final pVn = p.velocityNorth ?? imu?.vn;
    final pVu = p.velocityUp ?? imu?.vu;
    if (pLat != null) {
      f |= _pfHasLat;
      lat[i] = pLat;
    }
    if (pLon != null) {
      f |= _pfHasLon;
      lon[i] = pLon;
    }
    if (pAlt != null) {
      f |= _pfHasAlt;
      (alt ??= Float64List(count))[i] = pAlt;
    }
    if (pVe != null) {
      f |= _pfHasVe;
      (ve ??= Float64List(count))[i] = pVe;
    }
    if (pVn != null) {
      f |= _pfHasVn;
      (vn ??= Float64List(count))[i] = pVn;
    }
    if (pVu != null) {
      f |= _pfHasVu;
      (vu ??= Float64List(count))[i] = pVu;
    }
    final absTime = _pointAbsoluteTime(p);
    if (absTime != null) {
      f |= _pfHasAbs;
      (absMicros ??= Int64List(count))[i] = absTime.microsecondsSinceEpoch;
    }
    if (p.type == PointType.gga) {
      final pTod = p.utcSecondsOfDay ??
          (p.posInfo?.utcTime == null
              ? null
              : parseUtcSecondsOfDay(p.posInfo!.utcTime));
      if (pTod != null) {
        f |= _pfHasTod;
        (tod ??= Float64List(count))[i] = pTod;
      }
    }
    if (imu != null) {
      f |= _pfHasImu;
      if (imu.horizontalAttitudeReady) f |= _pfHorizReady;
      if (imu.headingReady) f |= _pfHeadReady;
      final r = imu.roll, pi = imu.pitch, y = imu.yaw;
      if (r != null) {
        f |= _pfHasRoll;
        (roll ??= Float64List(count))[i] = r;
      }
      if (pi != null) {
        f |= _pfHasPitch;
        (pitch ??= Float64List(count))[i] = pi;
      }
      if (y != null) {
        f |= _pfHasYaw;
        (yaw ??= Float64List(count))[i] = y;
      }
      final g = imu.gnssState;
      if (g != null) {
        f |= _pfHasGnss;
        (gnssState ??= Int8List(count))[i] = g;
      }
      final fs = imu.fusionState;
      if (fs != null) {
        f |= _pfHasFusion;
        (fusionState ??= Int8List(count))[i] = fs;
      }
    }
    flags[i] = f;
  }

  return (
    count: count,
    sourcePaths: sourcePaths,
    typeStatus: TransferableTypedData.fromList([typeStatus]),
    sourceIndices: TransferableTypedData.fromList([sourceIndices]),
    flags: TransferableTypedData.fromList([flags]),
    lat: TransferableTypedData.fromList([lat]),
    lon: TransferableTypedData.fromList([lon]),
    alt: alt == null ? null : TransferableTypedData.fromList([alt]),
    ve: ve == null ? null : TransferableTypedData.fromList([ve]),
    vn: vn == null ? null : TransferableTypedData.fromList([vn]),
    vu: vu == null ? null : TransferableTypedData.fromList([vu]),
    absMicros:
        absMicros == null ? null : TransferableTypedData.fromList([absMicros]),
    tod: tod == null ? null : TransferableTypedData.fromList([tod]),
    roll: roll == null ? null : TransferableTypedData.fromList([roll]),
    pitch: pitch == null ? null : TransferableTypedData.fromList([pitch]),
    yaw: yaw == null ? null : TransferableTypedData.fromList([yaw]),
    gnssState:
        gnssState == null ? null : TransferableTypedData.fromList([gnssState]),
    fusionState: fusionState == null
        ? null
        : TransferableTypedData.fromList([fusionState]),
  );
}

_CompactTruthTable _packTruth(TruthDataset truth) {
  final samples = truth.samples;
  final count = samples.length;
  final utcMicros = Int64List(count);
  final flags = Uint8List(count);
  final lat = Float64List(count);
  final lon = Float64List(count);
  Float64List? height, ve, vn, vu, roll, pitch, heading;

  for (var i = 0; i < count; i++) {
    final s = samples[i];
    utcMicros[i] = s.utcMicrosecondsSinceEpoch;
    lat[i] = s.latitude;
    lon[i] = s.longitude;
    var f = 0;
    final h = s.height,
        sve = s.velocityEast,
        svn = s.velocityNorth,
        svu = s.velocityUp,
        sr = s.roll,
        sp = s.pitch,
        sh = s.heading;
    if (h != null) {
      f |= _tfHeight;
      (height ??= Float64List(count))[i] = h;
    }
    if (sve != null) {
      f |= _tfVe;
      (ve ??= Float64List(count))[i] = sve;
    }
    if (svn != null) {
      f |= _tfVn;
      (vn ??= Float64List(count))[i] = svn;
    }
    if (svu != null) {
      f |= _tfVu;
      (vu ??= Float64List(count))[i] = svu;
    }
    if (sr != null) {
      f |= _tfRoll;
      (roll ??= Float64List(count))[i] = sr;
    }
    if (sp != null) {
      f |= _tfPitch;
      (pitch ??= Float64List(count))[i] = sp;
    }
    if (sh != null) {
      f |= _tfHeading;
      (heading ??= Float64List(count))[i] = sh;
    }
    flags[i] = f;
  }

  return (
    sourcePath: truth.sourcePath,
    headers: truth.headers,
    mapping: truth.mapping,
    skippedRows: truth.skippedRows,
    count: count,
    utcMicros: TransferableTypedData.fromList([utcMicros]),
    flags: TransferableTypedData.fromList([flags]),
    lat: TransferableTypedData.fromList([lat]),
    lon: TransferableTypedData.fromList([lon]),
    height: height == null ? null : TransferableTypedData.fromList([height]),
    ve: ve == null ? null : TransferableTypedData.fromList([ve]),
    vn: vn == null ? null : TransferableTypedData.fromList([vn]),
    vu: vu == null ? null : TransferableTypedData.fromList([vu]),
    roll: roll == null ? null : TransferableTypedData.fromList([roll]),
    pitch: pitch == null ? null : TransferableTypedData.fromList([pitch]),
    heading:
        heading == null ? null : TransferableTypedData.fromList([heading]),
  );
}

TruthDataset _unpackTruthTable(_CompactTruthTable tt) {
  final tMicros = tt.utcMicros.materialize().asInt64List();
  final tFlags = tt.flags.materialize().asUint8List();
  final tLat = tt.lat.materialize().asFloat64List();
  final tLon = tt.lon.materialize().asFloat64List();
  final tHeight = tt.height?.materialize().asFloat64List();
  final tVe = tt.ve?.materialize().asFloat64List();
  final tVn = tt.vn?.materialize().asFloat64List();
  final tVu = tt.vu?.materialize().asFloat64List();
  final tRoll = tt.roll?.materialize().asFloat64List();
  final tPitch = tt.pitch?.materialize().asFloat64List();
  final tHeading = tt.heading?.materialize().asFloat64List();

  return TruthDataset(
    sourcePath: tt.sourcePath,
    headers: tt.headers,
    mapping: tt.mapping,
    skippedRows: tt.skippedRows,
    samples: List<TruthSample>.generate(tt.count, (i) {
      final f = tFlags[i];
      return TruthSample.fromMicros(
        utcMicros: tMicros[i],
        latitude: tLat[i],
        longitude: tLon[i],
        height: (f & _tfHeight) != 0 ? tHeight![i] : null,
        velocityEast: (f & _tfVe) != 0 ? tVe![i] : null,
        velocityNorth: (f & _tfVn) != 0 ? tVn![i] : null,
        velocityUp: (f & _tfVu) != 0 ? tVu![i] : null,
        roll: (f & _tfRoll) != 0 ? tRoll![i] : null,
        pitch: (f & _tfPitch) != 0 ? tPitch![i] : null,
        heading: (f & _tfHeading) != 0 ? tHeading![i] : null,
      );
    }, growable: false),
  );
}

Future<_CompactTruthTable> _readTruthFilePacked(
  _TruthImportRequest req,
) async {
  final truth = await readTruthFile(
    req.path,
    mapping: req.mapping,
    gpsUtcOffsetSeconds: req.gpsUtcOffsetSeconds,
  );
  return _packTruth(truth);
}

int _packErrorVector(ErrorVector v, Float64List values, int offset) {
  var f = 0;
  final x = v.x, y = v.y, z = v.z;
  if (x != null) {
    f |= 1;
    values[offset] = x;
  }
  if (y != null) {
    f |= 2;
    values[offset + 1] = y;
  }
  if (z != null) {
    f |= 4;
    values[offset + 2] = z;
  }
  return f;
}

ErrorVector _unpackErrorVector(int flags, Float64List values, int offset) =>
    ErrorVector(
      x: (flags & 1) != 0 ? values[offset] : null,
      y: (flags & 2) != 0 ? values[offset + 1] : null,
      z: (flags & 4) != 0 ? values[offset + 2] : null,
    );

_CompactEvaluationResult _runCompactEvaluation(_CompactEvaluationJob job) {
  final pt = job.points;
  final typeStatus = pt.typeStatus.materialize().asUint16List();
  final sourceIndices = pt.sourceIndices.materialize().asInt32List();
  final flags = pt.flags.materialize().asUint16List();
  final lat = pt.lat.materialize().asFloat64List();
  final lon = pt.lon.materialize().asFloat64List();
  final alt = pt.alt?.materialize().asFloat64List();
  final ve = pt.ve?.materialize().asFloat64List();
  final vn = pt.vn?.materialize().asFloat64List();
  final vu = pt.vu?.materialize().asFloat64List();
  final absMicros = pt.absMicros?.materialize().asInt64List();
  final tod = pt.tod?.materialize().asFloat64List();
  final roll = pt.roll?.materialize().asFloat64List();
  final pitch = pt.pitch?.materialize().asFloat64List();
  final yaw = pt.yaw?.materialize().asFloat64List();
  final gnssState = pt.gnssState?.materialize().asInt8List();
  final fusionState = pt.fusionState?.materialize().asInt8List();

  final points = List<PositionHistoryPoint>.generate(pt.count, (i) {
    final ts = typeStatus[i];
    final type = PointType.values[ts & 3];
    final status = ts >> 2;
    final f = flags[i];
    ImuData? imu;
    if ((f & _pfHasImu) != 0) {
      imu = ImuData();
      final horiz = (f & _pfHorizReady) != 0;
      final head = (f & _pfHeadReady) != 0;
      imu.startupStage = head
          ? 3
          : horiz
          ? 1
          : 0;
      if ((f & _pfHasRoll) != 0) imu.roll = roll![i];
      if ((f & _pfHasPitch) != 0) imu.pitch = pitch![i];
      if ((f & _pfHasYaw) != 0) imu.yaw = yaw![i];
      if ((f & _pfHasGnss) != 0) imu.gnssState = gnssState![i];
      if ((f & _pfHasFusion) != 0) imu.fusionState = fusionState![i];
    }
    return PositionHistoryPoint(
      location: const LatLng(0, 0),
      status: status,
      isImu: type == PointType.imu,
      type: type,
      imuData: imu,
      sourcePath: pt.sourcePaths[sourceIndices[i]],
      wgs84Latitude: (f & _pfHasLat) != 0 ? lat[i] : null,
      wgs84Longitude: (f & _pfHasLon) != 0 ? lon[i] : null,
      ellipsoidHeight: (f & _pfHasAlt) != 0 ? alt![i] : null,
      velocityEast: (f & _pfHasVe) != 0 ? ve![i] : null,
      velocityNorth: (f & _pfHasVn) != 0 ? vn![i] : null,
      velocityUp: (f & _pfHasVu) != 0 ? vu![i] : null,
      utcDateTime: (f & _pfHasAbs) != 0
          ? DateTime.fromMicrosecondsSinceEpoch(absMicros![i], isUtc: true)
          : null,
      utcSecondsOfDay: (f & _pfHasTod) != 0 ? tod![i] : null,
    );
  }, growable: false);

  final truth = _unpackTruthTable(job.truth);

  final evaluation = evaluateAccuracy(
    points: points,
    truth: truth,
    options: job.options,
  );

  final records = evaluation.records;
  final rCount = records.length;
  final pointIndices = Int32List(rCount);
  final utcMicros = Int64List(rCount);
  final truthMicros = Int64List(rCount);
  final truthFlags = Uint8List(rCount);
  final truthValues = Float64List(rCount * 9);
  final vectorFlags = Uint8List(rCount * 6);
  final vectorValues = Float64List(rCount * 18);
  final posByPointIndex = HashMap<int, int>();

  for (var i = 0; i < rCount; i++) {
    final r = records[i];
    pointIndices[i] = r.pointIndex;
    posByPointIndex[r.pointIndex] = i;
    utcMicros[i] = r.utcMicrosecondsSinceEpoch;
    final s = r.truth;
    truthMicros[i] = s.utcMicrosecondsSinceEpoch;
    final tBase = i * 9;
    truthValues[tBase] = s.latitude;
    truthValues[tBase + 1] = s.longitude;
    var tf = 0;
    final h = s.height,
        sve = s.velocityEast,
        svn = s.velocityNorth,
        svu = s.velocityUp,
        sr = s.roll,
        sp = s.pitch,
        sh = s.heading;
    if (h != null) {
      tf |= _tfHeight;
      truthValues[tBase + 2] = h;
    }
    if (sve != null) {
      tf |= _tfVe;
      truthValues[tBase + 3] = sve;
    }
    if (svn != null) {
      tf |= _tfVn;
      truthValues[tBase + 4] = svn;
    }
    if (svu != null) {
      tf |= _tfVu;
      truthValues[tBase + 5] = svu;
    }
    if (sr != null) {
      tf |= _tfRoll;
      truthValues[tBase + 6] = sr;
    }
    if (sp != null) {
      tf |= _tfPitch;
      truthValues[tBase + 7] = sp;
    }
    if (sh != null) {
      tf |= _tfHeading;
      truthValues[tBase + 8] = sh;
    }
    truthFlags[i] = tf;

    final fBase = i * 6;
    final vBase = i * 18;
    vectorFlags[fBase] = _packErrorVector(r.rawPosition, vectorValues, vBase);
    vectorFlags[fBase + 1] = _packErrorVector(
      r.correctedPosition,
      vectorValues,
      vBase + 3,
    );
    vectorFlags[fBase + 2] = _packErrorVector(
      r.rawVelocity,
      vectorValues,
      vBase + 6,
    );
    vectorFlags[fBase + 3] = _packErrorVector(
      r.correctedVelocity,
      vectorValues,
      vBase + 9,
    );
    vectorFlags[fBase + 4] = _packErrorVector(
      r.rawAttitude,
      vectorValues,
      vBase + 12,
    );
    vectorFlags[fBase + 5] = _packErrorVector(
      r.correctedAttitude,
      vectorValues,
      vBase + 15,
    );
  }

  final layers = <_CompactLayerMeta>[
    for (final layer in evaluation.layers)
      (
        layerId: layer.layerId,
        label: layer.label,
        sourcePath: layer.sourcePath,
        calibration: layer.calibration,
        statistics: layer.statistics,
        rawStatistics: layer.rawStatistics,
        recordIndices: TransferableTypedData.fromList([
          Int32List.fromList([
            for (final rec in layer.records) posByPointIndex[rec.pointIndex]!,
          ]),
        ]),
      ),
  ];

  final reasonTable = <String>[];
  final reasonMap = <String, int>{};
  final uCount = evaluation.unmatchedPointReasons.length;
  final unmatchedPointIndices = Int32List(uCount);
  final unmatchedReasonIndices = Int32List(uCount);
  var uIdx = 0;
  evaluation.unmatchedPointReasons.forEach((ptIdx, reason) {
    var rIdx = reasonMap[reason];
    if (rIdx == null) {
      rIdx = reasonTable.length;
      reasonMap[reason] = rIdx;
      reasonTable.add(reason);
    }
    unmatchedPointIndices[uIdx] = ptIdx;
    unmatchedReasonIndices[uIdx] = rIdx;
    uIdx++;
  });

  return (
    recordCount: rCount,
    pointIndices: TransferableTypedData.fromList([pointIndices]),
    utcMicros: TransferableTypedData.fromList([utcMicros]),
    truthMicros: TransferableTypedData.fromList([truthMicros]),
    truthFlags: TransferableTypedData.fromList([truthFlags]),
    truthValues: TransferableTypedData.fromList([truthValues]),
    vectorFlags: TransferableTypedData.fromList([vectorFlags]),
    vectorValues: TransferableTypedData.fromList([vectorValues]),
    layers: layers,
    unmatchedCount: evaluation.unmatchedCount,
    unmatchedReasons: evaluation.unmatchedReasons,
    reasonTable: reasonTable,
    unmatchedPointIndices: TransferableTypedData.fromList([
      unmatchedPointIndices,
    ]),
    unmatchedReasonIndices: TransferableTypedData.fromList([
      unmatchedReasonIndices,
    ]),
  );
}

AccuracyEvaluation _unpackEvaluation(
  _CompactEvaluationResult result,
  List<PositionHistoryPoint> points,
) {
  final rCount = result.recordCount;
  final pointIndices = result.pointIndices.materialize().asInt32List();
  final utcMicros = result.utcMicros.materialize().asInt64List();
  final truthMicros = result.truthMicros.materialize().asInt64List();
  final truthFlags = result.truthFlags.materialize().asUint8List();
  final truthValues = result.truthValues.materialize().asFloat64List();
  final vectorFlags = result.vectorFlags.materialize().asUint8List();
  final vectorValues = result.vectorValues.materialize().asFloat64List();

  final records = List<EpochError>.generate(rCount, (i) {
    final ptIdx = pointIndices[i];
    final tBase = i * 9;
    final tf = truthFlags[i];
    final fBase = i * 6;
    final vBase = i * 18;
    return EpochError.fromMicros(
      point: points[ptIdx],
      pointIndex: ptIdx,
      utcMicrosecondsSinceEpoch: utcMicros[i],
      truth: TruthSample.fromMicros(
        utcMicros: truthMicros[i],
        latitude: truthValues[tBase],
        longitude: truthValues[tBase + 1],
        height: (tf & _tfHeight) != 0 ? truthValues[tBase + 2] : null,
        velocityEast: (tf & _tfVe) != 0 ? truthValues[tBase + 3] : null,
        velocityNorth: (tf & _tfVn) != 0 ? truthValues[tBase + 4] : null,
        velocityUp: (tf & _tfVu) != 0 ? truthValues[tBase + 5] : null,
        roll: (tf & _tfRoll) != 0 ? truthValues[tBase + 6] : null,
        pitch: (tf & _tfPitch) != 0 ? truthValues[tBase + 7] : null,
        heading: (tf & _tfHeading) != 0 ? truthValues[tBase + 8] : null,
      ),
      rawPosition: _unpackErrorVector(vectorFlags[fBase], vectorValues, vBase),
      correctedPosition: _unpackErrorVector(
        vectorFlags[fBase + 1],
        vectorValues,
        vBase + 3,
      ),
      rawVelocity: _unpackErrorVector(
        vectorFlags[fBase + 2],
        vectorValues,
        vBase + 6,
      ),
      correctedVelocity: _unpackErrorVector(
        vectorFlags[fBase + 3],
        vectorValues,
        vBase + 9,
      ),
      rawAttitude: _unpackErrorVector(
        vectorFlags[fBase + 4],
        vectorValues,
        vBase + 12,
      ),
      correctedAttitude: _unpackErrorVector(
        vectorFlags[fBase + 5],
        vectorValues,
        vBase + 15,
      ),
    );
  }, growable: false);

  final layers = <LayerAccuracyEvaluation>[];
  for (final meta in result.layers) {
    final indices = meta.recordIndices.materialize().asInt32List();
    layers.add(
      LayerAccuracyEvaluation(
        layerId: meta.layerId,
        label: meta.label,
        sourcePath: meta.sourcePath,
        records: List<EpochError>.generate(
          indices.length,
          (i) => records[indices[i]],
          growable: false,
        ),
        calibration: meta.calibration,
        statistics: meta.statistics,
        rawStatistics: meta.rawStatistics,
      ),
    );
  }

  final uPt = result.unmatchedPointIndices.materialize().asInt32List();
  final uReason = result.unmatchedReasonIndices.materialize().asInt32List();
  final pointReasons = <int, String>{
    for (var i = 0; i < uPt.length; i++)
      uPt[i]: result.reasonTable[uReason[i]],
  };

  return AccuracyEvaluation(
    layers: layers,
    records: records,
    unmatchedCount: result.unmatchedCount,
    unmatchedReasons: result.unmatchedReasons,
    unmatchedPointReasons: pointReasons,
  );
}

class AccuracyController extends ChangeNotifier {
  List<PositionHistoryPoint> _points = const [];
  TruthDataset? _truth;
  AccuracyEvaluation? _evaluation;
  PositionHistoryPoint? _selectedPoint;
  final Map<PositionHistoryPoint, EpochError> _errors = HashMap.identity();
  bool _busy = false;
  String? _error;
  int _revision = 0;
  bool _disposed = false;
  EvaluationOptions _options = const EvaluationOptions();
  int _locateRevision = 0;

  List<PositionHistoryPoint> get points => _points;
  TruthDataset? get truth => _truth;
  AccuracyEvaluation? get evaluation => _evaluation;
  PositionHistoryPoint? get selectedPoint => _selectedPoint;
  EpochError? get selectedError => _errors[_selectedPoint];
  EpochError? errorForPoint(PositionHistoryPoint? point) => _errors[point];
  bool get busy => _busy;
  String? get error => _error;
  EvaluationOptions get options => _options;
  int get locateRevision => _locateRevision;

  void locateSelectedPoint() {
    if (_selectedPoint == null) return;
    _locateRevision++;
    notifyListeners();
  }

  void setPoints(List<PositionHistoryPoint> points) {
    if (listEquals(_points, points)) return;
    _points = List.unmodifiable(points);
    _invalidate();
    if (!_points.contains(_selectedPoint)) _selectedPoint = null;
    notifyListeners();
  }

  void removeSource(String sourcePath) {
    final removesTruth = _truth?.sourcePath == sourcePath;
    if (!removesTruth &&
        !_points.any((point) => point.sourcePath == sourcePath)) {
      return;
    }
    final remaining = <PositionHistoryPoint>[];
    final newIndices = <int, int>{};
    for (var index = 0; index < _points.length; index++) {
      final point = _points[index];
      if (point.sourcePath == sourcePath) continue;
      newIndices[index] = remaining.length;
      remaining.add(point);
    }
    _points = List.unmodifiable(remaining);
    if (_selectedPoint?.sourcePath == sourcePath) _selectedPoint = null;
    if (removesTruth) {
      _truth = null;
      _invalidate();
    } else {
      _revision++;
      _error = null;
      final evaluation = _evaluation;
      if (evaluation != null) {
        final records = <int, EpochError>{
          for (final record in evaluation.records)
            if (newIndices.containsKey(record.pointIndex))
              record.pointIndex: record.withPoint(
                _points[newIndices[record.pointIndex]!],
                pointIndex: newIndices[record.pointIndex]!,
              ),
        };
        final pointReasons = <int, String>{
          for (final entry in evaluation.unmatchedPointReasons.entries)
            if (newIndices.containsKey(entry.key))
              newIndices[entry.key]!: entry.value,
        };
        final reasons = <String, int>{};
        for (final reason in pointReasons.values) {
          reasons.update(reason, (count) => count + 1, ifAbsent: () => 1);
        }
        _evaluation = AccuracyEvaluation(
          layers: [
            for (final layer in evaluation.layers)
              if (layer.sourcePath != sourcePath)
                LayerAccuracyEvaluation(
                  layerId: layer.layerId,
                  label: layer.label,
                  sourcePath: layer.sourcePath,
                  records: [
                    for (final record in layer.records)
                      records[record.pointIndex]!,
                  ],
                  calibration: layer.calibration,
                  statistics: layer.statistics,
                  rawStatistics: layer.rawStatistics,
                ),
          ],
          records: [
            for (final record in evaluation.records)
              if (records.containsKey(record.pointIndex))
                records[record.pointIndex]!,
          ],
          unmatchedCount: _points.length - records.length,
          unmatchedReasons: reasons,
          unmatchedPointReasons: pointReasons,
        );
      }
      _errors
        ..clear()
        ..addEntries(
          (_evaluation?.records ?? const <EpochError>[]).map(
            (record) => MapEntry(record.point, record),
          ),
        );
    }
    notifyListeners();
  }

  void _invalidate() {
    _revision++;
    _evaluation = null;
    _errors.clear();
    _error = null;
    _options = const EvaluationOptions();
  }

  void selectPoint(PositionHistoryPoint? point) {
    if (identical(point, _selectedPoint)) return;
    _selectedPoint = point;
    notifyListeners();
  }

  void setTruthDataset(TruthDataset truth) {
    _truth = truth;
    _invalidate();
    notifyListeners();
  }

  void clearTruth() {
    _truth = null;
    _invalidate();
    notifyListeners();
  }

  void reportError(String message) {
    _error = message;
    notifyListeners();
  }

  Future<void> importTruth(
    String path, {
    TruthColumnMapping? mapping,
    int gpsUtcOffsetSeconds = 18,
  }) async {
    if (_busy) return;
    _busy = true;
    _error = null;
    final revision = ++_revision;
    notifyListeners();
    try {
      final packed = await compute(_readTruthFilePacked, (
        path: path,
        mapping: mapping,
        gpsUtcOffsetSeconds: gpsUtcOffsetSeconds,
      ));
      if (_disposed || revision != _revision) return;
      _truth = _unpackTruthTable(packed);
      _evaluation = null;
      _errors.clear();
    } catch (error) {
      if (!_disposed && revision == _revision) _error = '真值导入失败：$error';
    } finally {
      if (!_disposed) {
        _busy = false;
        notifyListeners();
      }
    }
  }

  Future<void> evaluate({
    EvaluationOptions options = const EvaluationOptions(),
  }) async {
    if (_busy) return;
    if (_truth == null || _points.isEmpty) {
      reportError('请先导入定位结果和真值文件。');
      return;
    }
    _busy = true;
    _error = null;
    final revision = _revision;
    notifyListeners();
    try {
      final job = (
        points: _packPoints(_points),
        truth: _packTruth(_truth!),
        options: options,
      );
      final compactResult = await compute(_runCompactEvaluation, job);
      if (_disposed || revision != _revision) return;
      final rebound = _unpackEvaluation(compactResult, _points);
      _evaluation = rebound;
      _options = options;
      _errors
        ..clear()
        ..addEntries(rebound.records.map((item) => MapEntry(item.point, item)));
      if (_errors[_selectedPoint] == null && rebound.records.isNotEmpty) {
        _selectedPoint = rebound.records.first.point;
      }
    } catch (error) {
      if (!_disposed && revision == _revision) _error = '精度评定失败：$error';
    } finally {
      if (!_disposed) {
        _busy = false;
        notifyListeners();
      }
    }
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}
