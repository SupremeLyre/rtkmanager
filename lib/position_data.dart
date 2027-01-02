import 'dart:convert';
import 'dart:ffi';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';
import 'package:latlong2/latlong.dart';
import 'imu_data_parser.dart';
import 'native/rtk_core_bindings.dart';
import 'native/rtk_ffi_memory.dart';

final RegExp _utcSecondsRegExp = RegExp(
  r'^(\d{6}|\d{2}:\d{2}:\d{2})(\.\d+)?$',
);
final RegExp _compactUtcRegExp = RegExp(r'^\d{14}(\.\d+)?$');

// Reusable scratch buffers for zero-alloc high-frequency line parsing & coords.
final Pointer<Double> _coordOutLat = RtkNativeMemory.alloc<Double>(8);
final Pointer<Double> _coordOutLon = RtkNativeMemory.alloc<Double>(8);
final Pointer<RtkParsedPositionStruct> _parsedPosScratch =
    RtkNativeMemory.alloc<RtkParsedPositionStruct>(
      sizeOf<RtkParsedPositionStruct>(),
    );
Pointer<Uint8> _lineScratch = RtkNativeMemory.alloc<Uint8>(512);
int _lineScratchCap = 512;

Pointer<Char> _copyLineToScratch(String line, int Function(int) setLen) {
  final n = line.length;
  var ascii = true;
  for (var i = 0; i < n; i++) {
    if (line.codeUnitAt(i) > 0x7F) {
      ascii = false;
      break;
    }
  }
  if (ascii) {
    if (n > _lineScratchCap) {
      RtkNativeMemory.free(_lineScratch);
      _lineScratchCap = max(512, max(_lineScratchCap * 2, n));
      _lineScratch = RtkNativeMemory.alloc<Uint8>(_lineScratchCap);
    }
    final view = _lineScratch.asTypedList(n);
    for (var i = 0; i < n; i++) {
      view[i] = line.codeUnitAt(i);
    }
    setLen(n);
    return _lineScratch.cast<Char>();
  }
  final bytes = utf8.encode(line);
  final len = bytes.length;
  if (len > _lineScratchCap) {
    RtkNativeMemory.free(_lineScratch);
    _lineScratchCap = max(512, max(_lineScratchCap * 2, len));
    _lineScratch = RtkNativeMemory.alloc<Uint8>(_lineScratchCap);
  }
  _lineScratch.asTypedList(len).setRange(0, len, bytes);
  setLen(len);
  return _lineScratch.cast<Char>();
}

String _formatUtcFromSeconds(double secondsOfDay, int fracDigits) {
  final totalMicros = (secondsOfDay * 1000000).round();
  final totalSeconds = totalMicros ~/ 1000000;
  final micros = totalMicros % 1000000;
  final hh = (totalSeconds ~/ 3600).toString().padLeft(2, '0');
  final mm = ((totalSeconds % 3600) ~/ 60).toString().padLeft(2, '0');
  final ss = (totalSeconds % 60).toString().padLeft(2, '0');
  if (fracDigits <= 0) return '$hh:$mm:$ss';
  final frac = micros.toString().padLeft(6, '0').substring(0, fracDigits);
  return '$hh:$mm:$ss.$frac';
}

PositionHistoryPoint? parsePositionLine(
  String line, {
  bool ggaOnly = false,
  String? sourcePath,
}) {
  if (line.length < 7 || line.codeUnitAt(0) != 0x24) return null;
  var byteLen = 0;
  final ptr = _copyLineToScratch(line, (n) => byteLen = n);
  final ok = RtkCoreBindings.instance.parsePositionLine(
    ptr,
    byteLen,
    ggaOnly ? 1 : 0,
    _parsedPosScratch,
  );
  if (ok == 0) return null;
  final r = _parsedPosScratch.ref;
  return positionPointFromNativeStruct(r, sourcePath: sourcePath);
}

/// Constructs a [PositionHistoryPoint] directly from a native C++20
/// [RtkParsedPositionStruct] without re-parsing in Dart.
PositionHistoryPoint? positionPointFromNativeStruct(
  RtkParsedPositionStruct r, {
  String? sourcePath,
}) {
  if (r.valid == 0) return null;
  final flags = r.flags;
  final rawUtc = (flags & _pkFlagRawUtc) != 0
      ? RtkNativeMemory.fromNativeUtf8Fixed(r.rawUtc, 64)
      : null;
  if (r.kind == 0) {
    final hasDiff = (flags & _pkFlagDiffAge) != 0;
    return _GgaPositionPoint(
      locationLatitude: r.locLat,
      locationLongitude: r.locLon,
      status: r.status,
      sourcePath: sourcePath,
      wgs84Latitude: r.wgsLat,
      wgs84Longitude: r.wgsLon,
      ellipsoidHeight: (flags & _pkFlagEllip) != 0 ? r.ellipHeight : null,
      utcSecondsOfDay: (flags & _pkFlagUtcSec) != 0 ? r.utcSec : null,
      satellites: r.satellites,
      altitude: r.alt,
      dop1: r.dop1,
      hasDifferentialAge: hasDiff,
      differentialAge: hasDiff ? r.diffAge : 0.0,
      fracDigits: r.fracDigits,
      rawUtcTime: rawUtc,
    );
  }
  return _PppPositionPoint(
    locationLatitude: r.locLat,
    locationLongitude: r.locLon,
    status: r.status,
    sourcePath: sourcePath,
    wgs84Latitude: r.wgsLat,
    wgs84Longitude: r.wgsLon,
    ellipsoidHeight: (flags & _pkFlagEllip) != 0 ? r.ellipHeight : null,
    velocityEast: (flags & _pkFlagVelE) != 0 ? r.ve : null,
    velocityNorth: (flags & _pkFlagVelN) != 0 ? r.vn : null,
    velocityUp: (flags & _pkFlagVelU) != 0 ? r.vu : null,
    utcDateTime: (flags & _pkFlagUtcDt) != 0
        ? DateTime.fromMicrosecondsSinceEpoch(r.utcMicros, isUtc: true)
        : null,
    utcSecondsOfDay: (flags & _pkFlagUtcSec) != 0 ? r.utcSec : null,
    satellites: r.satellites,
    altitude: r.alt,
    speed: r.speed,
    posAcc: r.posAcc,
    speedAcc: r.speedAcc,
    dop1: r.dop1,
    dop2: r.dop2,
    dop3: r.dop3,
    fracDigits: r.fracDigits,
    rawUtcTime: rawUtc,
  );
}

/// Materializes a list of [PositionHistoryPoint] directly from a native C++20
/// [RtkPositionFileResultStruct] without Dart isolate packing overhead.
List<PositionHistoryPoint> unpackNativePositionFileResult(
  Pointer<RtkPositionFileResultStruct> resPtr,
  String sourcePath,
) {
  final r = resPtr.ref;
  final total = r.totalCount;
  if (total <= 0) return const [];
  final kinds = r.kinds.asTypedList(total);

  Float64List? gLocLat, gLocLon, gWgsLat, gWgsLon, gAlt, gEllip, gUtcSec, gHdop, gDiffAge;
  Int32List? gStatusSat, gRawUtc;
  Uint8List? gFlags;
  Int8List? gFrac;
  if (r.ggaCount > 0) {
    final g = r.ggaCount;
    gLocLat = r.ggaLocLat.asTypedList(g);
    gLocLon = r.ggaLocLon.asTypedList(g);
    gWgsLat = r.ggaWgsLat.asTypedList(g);
    gWgsLon = r.ggaWgsLon.asTypedList(g);
    gAlt = r.ggaAlt.asTypedList(g);
    gEllip = r.ggaEllip.asTypedList(g);
    gUtcSec = r.ggaUtcSec.asTypedList(g);
    gHdop = r.ggaHdop.asTypedList(g);
    gDiffAge = r.ggaDiffAge.asTypedList(g);
    gStatusSat = r.ggaStatusSat.asTypedList(g);
    gFlags = r.ggaFlags.asTypedList(g);
    gFrac = r.ggaFracDigits.asTypedList(g);
    gRawUtc = r.ggaRawUtcIdx.asTypedList(g);
  }

  Float64List? pLocLat, pLocLon, pWgsLat, pWgsLon, pAlt, pEllip, pVe, pVn, pVu;
  Float64List? pSpeed, pPosAcc, pSpeedAcc, pDop1, pDop2, pDop3, pUtcSec;
  Int64List? pUtcMicros;
  Int32List? pStatusSat, pRawUtc;
  Uint8List? pFlags;
  Int8List? pFrac;
  if (r.pppCount > 0) {
    final p = r.pppCount;
    pLocLat = r.pppLocLat.asTypedList(p);
    pLocLon = r.pppLocLon.asTypedList(p);
    pWgsLat = r.pppWgsLat.asTypedList(p);
    pWgsLon = r.pppWgsLon.asTypedList(p);
    pAlt = r.pppAlt.asTypedList(p);
    pEllip = r.pppEllip.asTypedList(p);
    pVe = r.pppVe.asTypedList(p);
    pVn = r.pppVn.asTypedList(p);
    pVu = r.pppVu.asTypedList(p);
    pSpeed = r.pppSpeed.asTypedList(p);
    pPosAcc = r.pppPosAcc.asTypedList(p);
    pSpeedAcc = r.pppSpeedAcc.asTypedList(p);
    pDop1 = r.pppDop1.asTypedList(p);
    pDop2 = r.pppDop2.asTypedList(p);
    pDop3 = r.pppDop3.asTypedList(p);
    pUtcSec = r.pppUtcSec.asTypedList(p);
    pUtcMicros = r.pppUtcMicros.asTypedList(p);
    pStatusSat = r.pppStatusSat.asTypedList(p);
    pFlags = r.pppFlags.asTypedList(p);
    pFrac = r.pppFracDigits.asTypedList(p);
    pRawUtc = r.pppRawUtcIdx.asTypedList(p);
  }

  String? rawUtcAt(int idx) {
    if (idx < 0 || idx >= r.rawUtcCount) return null;
    final off = r.rawUtcOffsets[idx];
    final len = r.rawUtcLengths[idx];
    return RtkNativeMemory.fromNativeUtf8(r.rawUtcBuf.cast<Uint8>() + off, len);
  }

  final imuFrames = r.imuFrames;
  final imuStatus = r.imuCount > 0 ? r.imuStatus.asTypedList(r.imuCount) : null;
  final imuGcjLat = r.imuCount > 0 ? r.imuGcjLat.asTypedList(r.imuCount) : null;
  final imuGcjLon = r.imuCount > 0 ? r.imuGcjLon.asTypedList(r.imuCount) : null;
  final imuUtc = r.imuCount > 0 ? r.imuUtcMicros.asTypedList(r.imuCount) : null;
  final imuHasUtc = r.imuCount > 0 ? r.imuHasUtc.asTypedList(r.imuCount) : null;

  var gi = 0;
  var pi = 0;
  var ii = 0;
  return List<PositionHistoryPoint>.generate(total, (idx) {
    switch (kinds[idx]) {
      case _pkKindGga:
        final i = gi++;
        final ss = gStatusSat![i];
        final flags = gFlags![i];
        final hasDiff = (flags & _pkFlagDiffAge) != 0;
        return _GgaPositionPoint(
          locationLatitude: gLocLat![i],
          locationLongitude: gLocLon![i],
          status: ss & 0xFFFF,
          sourcePath: sourcePath,
          wgs84Latitude: gWgsLat![i],
          wgs84Longitude: gWgsLon![i],
          ellipsoidHeight: (flags & _pkFlagEllip) != 0 ? gEllip![i] : null,
          utcSecondsOfDay: (flags & _pkFlagUtcSec) != 0 ? gUtcSec![i] : null,
          satellites: ss >> 16,
          altitude: gAlt![i],
          dop1: gHdop![i],
          hasDifferentialAge: hasDiff,
          differentialAge: hasDiff ? gDiffAge![i] : 0.0,
          fracDigits: gFrac![i],
          rawUtcTime: (flags & _pkFlagRawUtc) != 0 ? rawUtcAt(gRawUtc![i]) : null,
        );
      case _pkKindPpp:
        final i = pi++;
        final ss = pStatusSat![i];
        final flags = pFlags![i];
        return _PppPositionPoint(
          locationLatitude: pLocLat![i],
          locationLongitude: pLocLon![i],
          status: ss & 0xFFFF,
          sourcePath: sourcePath,
          wgs84Latitude: pWgsLat![i],
          wgs84Longitude: pWgsLon![i],
          ellipsoidHeight: (flags & _pkFlagEllip) != 0 ? pEllip![i] : null,
          velocityEast: (flags & _pkFlagVelE) != 0 ? pVe![i] : null,
          velocityNorth: (flags & _pkFlagVelN) != 0 ? pVn![i] : null,
          velocityUp: (flags & _pkFlagVelU) != 0 ? pVu![i] : null,
          utcDateTime: (flags & _pkFlagUtcDt) != 0
              ? DateTime.fromMicrosecondsSinceEpoch(pUtcMicros![i], isUtc: true)
              : null,
          utcSecondsOfDay: (flags & _pkFlagUtcSec) != 0 ? pUtcSec![i] : null,
          satellites: ss >> 16,
          altitude: pAlt![i],
          speed: pSpeed![i],
          posAcc: pPosAcc![i],
          speedAcc: pSpeedAcc![i],
          dop1: pDop1![i],
          dop2: pDop2![i],
          dop3: pDop3![i],
          fracDigits: pFrac![i],
          rawUtcTime: (flags & _pkFlagRawUtc) != 0 ? rawUtcAt(pRawUtc![i]) : null,
        );
      default:
        final i = ii++;
        return PositionHistoryPoint.fromImu(
          imuData: ImuData.fromNativeStruct(imuFrames[i]),
          status: imuStatus![i],
          sourcePath: sourcePath,
          gcjLat: imuGcjLat![i],
          gcjLon: imuGcjLon![i],
          utcDateTime: imuHasUtc![i] != 0
              ? DateTime.fromMicrosecondsSinceEpoch(imuUtc![i], isUtc: true)
              : null,
        );
    }
  }, growable: false);
}

double? parseUtcSecondsOfDay(String value) {
  if (!_utcSecondsRegExp.hasMatch(value)) {
    return null;
  }
  final compact = value.replaceAll(':', '');
  final hour = int.parse(compact.substring(0, 2));
  final minute = int.parse(compact.substring(2, 4));
  final second = double.parse(compact.substring(4));
  if (hour > 23 || minute > 59 || second >= 60) return null;
  return hour * 3600 + minute * 60 + second;
}

DateTime? parseCompactUtc(String value) {
  if (!_compactUtcRegExp.hasMatch(value)) return null;
  final seconds = parseUtcSecondsOfDay(value.substring(8));
  if (seconds == null) return null;
  final year = int.parse(value.substring(0, 4));
  final month = int.parse(value.substring(4, 6));
  final day = int.parse(value.substring(6, 8));
  final date = DateTime.utc(year, month, day);
  if (date.year != year || date.month != month || date.day != day) return null;
  return date.add(Duration(microseconds: (seconds * 1000000).round()));
}

DateTime? imuUtcDateTime(ImuData data) {
  final subsecond = data.utcSubsecondUsec ?? 0;
  if (subsecond < 0 || subsecond >= 1000000) return null;
  if (data.utcYear == null ||
      data.utcMonth == null ||
      data.utcDay == null ||
      data.utcHour == null ||
      data.utcMin == null ||
      data.utcSec == null) {
    return null;
  }
  final value =
      '${data.utcYear.toString().padLeft(4, '0')}'
      '${data.utcMonth.toString().padLeft(2, '0')}'
      '${data.utcDay.toString().padLeft(2, '0')}'
      '${data.utcHour.toString().padLeft(2, '0')}'
      '${data.utcMin.toString().padLeft(2, '0')}'
      '${data.utcSec.toString().padLeft(2, '0')}';
  return parseCompactUtc(value)?.add(Duration(microseconds: subsecond));
}

class PositionInfo {
  final String utcTime;
  final int status;
  final double speed;
  final double posAcc;
  final double speedAcc;
  final double dop1;
  final double dop2;
  final double dop3;
  final int satellites;
  final double altitude;
  final bool _hasDifferentialAge;
  final double _differentialAge;
  double? get differentialAge => _hasDifferentialAge ? _differentialAge : null;
  final PointType type;

  const PositionInfo({
    required this.utcTime,
    required this.status,
    required this.speed,
    required this.posAcc,
    required this.speedAcc,
    required this.dop1,
    required this.dop2,
    required this.dop3,
    this.satellites = 0,
    this.altitude = 0.0,
    double? differentialAge,
    this.type = PointType.pppsol,
  }) : _hasDifferentialAge = differentialAge != null,
       _differentialAge = differentialAge ?? 0.0;
}

class CoordinateConverter {
  static const double pi = 3.1415926535897932384626;
  static const double a = 6378245.0;
  static const double ee = 0.00669342162296594323;

  static (double, double) _wgs84ToGcj02Coords(double lat, double lon) {
    RtkCoreBindings.instance.wgs84ToGcj02(lat, lon, _coordOutLat, _coordOutLon);
    return (_coordOutLat.value, _coordOutLon.value);
  }

  static LatLng wgs84ToGcj02(double lat, double lon) {
    final (gcjLat, gcjLon) = _wgs84ToGcj02Coords(lat, lon);
    return LatLng(gcjLat, gcjLon);
  }

  static bool outOfChina(double lat, double lon) {
    if (lon < 72.004 || lon > 137.8347) return true;
    if (lat < 0.8293 || lat > 55.8271) return true;
    return false;
  }

  static double transformLat(double x, double y) {
    double ret =
        -100.0 +
        2.0 * x +
        3.0 * y +
        0.2 * y * y +
        0.1 * x * y +
        0.2 * sqrt(x.abs());
    ret += (20.0 * sin(6.0 * x * pi) + 20.0 * sin(2.0 * x * pi)) * 2.0 / 3.0;
    ret += (20.0 * sin(y * pi) + 40.0 * sin(y / 3.0 * pi)) * 2.0 / 3.0;
    ret += (160.0 * sin(y / 12.0 * pi) + 320 * sin(y * pi / 30.0)) * 2.0 / 3.0;
    return ret;
  }

  static double transformLon(double x, double y) {
    double ret =
        300.0 + x + 2.0 * y + 0.1 * x * x + 0.1 * x * y + 0.1 * sqrt(x.abs());
    ret += (20.0 * sin(6.0 * x * pi) + 20.0 * sin(2.0 * x * pi)) * 2.0 / 3.0;
    ret += (20.0 * sin(x * pi) + 40.0 * sin(x / 3.0 * pi)) * 2.0 / 3.0;
    ret +=
        (150.0 * sin(x / 12.0 * pi) + 300.0 * sin(x / 30.0 * pi)) * 2.0 / 3.0;
    return ret;
  }
}

enum PointType { imu, pppsol, gga }

class PositionHistoryPoint {
  static const int _bitWgsLat = 1 << 0;
  static const int _bitWgsLon = 1 << 1;
  static const int _bitEllHeight = 1 << 2;
  static const int _bitVelE = 1 << 3;
  static const int _bitVelN = 1 << 4;
  static const int _bitVelU = 1 << 5;
  static const int _bitUtcDt = 1 << 6;
  static const int _bitUtcSec = 1 << 7;

  final double locationLatitude;
  final double locationLongitude;
  final int status;
  final bool isImu;
  final PointType type;
  final ImuData? imuData;
  final PositionInfo? _posInfo;
  final String? sourcePath;
  final int _present;
  final double _wgs84Latitude;
  final double _wgs84Longitude;
  final double _ellipsoidHeight;
  final double _velocityEast;
  final double _velocityNorth;
  final double _velocityUp;
  final int _utcMicros;
  final double _utcSecondsOfDay;

  LatLng get location => LatLng(locationLatitude, locationLongitude);
  PositionInfo? get posInfo => _posInfo;
  double? get wgs84Latitude =>
      (_present & _bitWgsLat) != 0 ? _wgs84Latitude : null;
  double? get wgs84Longitude =>
      (_present & _bitWgsLon) != 0 ? _wgs84Longitude : null;
  double? get ellipsoidHeight =>
      (_present & _bitEllHeight) != 0 ? _ellipsoidHeight : null;
  double? get velocityEast =>
      (_present & _bitVelE) != 0 ? _velocityEast : null;
  double? get velocityNorth =>
      (_present & _bitVelN) != 0 ? _velocityNorth : null;
  double? get velocityUp => (_present & _bitVelU) != 0 ? _velocityUp : null;
  DateTime? get utcDateTime => (_present & _bitUtcDt) != 0
      ? DateTime.fromMicrosecondsSinceEpoch(_utcMicros, isUtc: true)
      : null;
  double? get utcSecondsOfDay =>
      (_present & _bitUtcSec) != 0 ? _utcSecondsOfDay : null;

  String get layerId =>
      sourcePath == null ? type.name : 'file:$sourcePath:${type.name}';

  factory PositionHistoryPoint({
    required LatLng location,
    required int status,
    bool isImu = false,
    PointType type = PointType.imu,
    ImuData? imuData,
    PositionInfo? posInfo,
    String? sourcePath,
    double? wgs84Latitude,
    double? wgs84Longitude,
    double? ellipsoidHeight,
    double? velocityEast,
    double? velocityNorth,
    double? velocityUp,
    DateTime? utcDateTime,
    double? utcSecondsOfDay,
  }) => PositionHistoryPoint._compact(
    locationLatitude: location.latitude,
    locationLongitude: location.longitude,
    status: status,
    isImu: isImu,
    type: type,
    imuData: imuData,
    posInfo: posInfo,
    sourcePath: sourcePath,
    present: (wgs84Latitude != null ? _bitWgsLat : 0) |
        (wgs84Longitude != null ? _bitWgsLon : 0) |
        (ellipsoidHeight != null ? _bitEllHeight : 0) |
        (velocityEast != null ? _bitVelE : 0) |
        (velocityNorth != null ? _bitVelN : 0) |
        (velocityUp != null ? _bitVelU : 0) |
        (utcDateTime != null ? _bitUtcDt : 0) |
        (utcSecondsOfDay != null ? _bitUtcSec : 0),
    wgs84Latitude: wgs84Latitude ?? 0.0,
    wgs84Longitude: wgs84Longitude ?? 0.0,
    ellipsoidHeight: ellipsoidHeight ?? 0.0,
    velocityEast: velocityEast ?? 0.0,
    velocityNorth: velocityNorth ?? 0.0,
    velocityUp: velocityUp ?? 0.0,
    utcMicros: utcDateTime?.toUtc().microsecondsSinceEpoch ?? 0,
    utcSecondsOfDay: utcSecondsOfDay ?? 0.0,
  );

  /// Creates an IMU trajectory point without allocating an intermediate [LatLng].
  factory PositionHistoryPoint.fromImu({
    required ImuData imuData,
    required int status,
    String? sourcePath,
    required double gcjLat,
    required double gcjLon,
    DateTime? utcDateTime,
  }) {
    final lat = imuData.lat;
    final lon = imuData.lon;
    final alt = imuData.alt;
    final ve = imuData.ve;
    final vn = imuData.vn;
    final vu = imuData.vu;
    return PositionHistoryPoint._compact(
      locationLatitude: gcjLat,
      locationLongitude: gcjLon,
      status: status,
      isImu: true,
      type: PointType.imu,
      imuData: imuData,
      posInfo: null,
      sourcePath: sourcePath,
      present: (lat != null ? _bitWgsLat : 0) |
          (lon != null ? _bitWgsLon : 0) |
          (alt != null ? _bitEllHeight : 0) |
          (ve != null ? _bitVelE : 0) |
          (vn != null ? _bitVelN : 0) |
          (vu != null ? _bitVelU : 0) |
          (utcDateTime != null ? _bitUtcDt : 0),
      wgs84Latitude: lat ?? 0.0,
      wgs84Longitude: lon ?? 0.0,
      ellipsoidHeight: alt ?? 0.0,
      velocityEast: ve ?? 0.0,
      velocityNorth: vn ?? 0.0,
      velocityUp: vu ?? 0.0,
      utcMicros: utcDateTime?.toUtc().microsecondsSinceEpoch ?? 0,
      utcSecondsOfDay: 0.0,
    );
  }

  const PositionHistoryPoint._compact({
    required this.locationLatitude,
    required this.locationLongitude,
    required this.status,
    required this.isImu,
    required this.type,
    required this.imuData,
    required PositionInfo? posInfo,
    required this.sourcePath,
    required int present,
    required double wgs84Latitude,
    required double wgs84Longitude,
    required double ellipsoidHeight,
    required double velocityEast,
    required double velocityNorth,
    required double velocityUp,
    required int utcMicros,
    required double utcSecondsOfDay,
  }) : _posInfo = posInfo,
       _present = present,
       _wgs84Latitude = wgs84Latitude,
       _wgs84Longitude = wgs84Longitude,
       _ellipsoidHeight = ellipsoidHeight,
       _velocityEast = velocityEast,
       _velocityNorth = velocityNorth,
       _velocityUp = velocityUp,
       _utcMicros = utcMicros,
       _utcSecondsOfDay = utcSecondsOfDay;
}

class _GgaPositionPoint extends PositionHistoryPoint {
  _GgaPositionPoint({
    required super.locationLatitude,
    required super.locationLongitude,
    required super.status,
    required super.sourcePath,
    required super.wgs84Latitude,
    required super.wgs84Longitude,
    required double? ellipsoidHeight,
    required double? utcSecondsOfDay,
    required int satellites,
    required double altitude,
    required double dop1,
    required bool hasDifferentialAge,
    required double differentialAge,
    required int fracDigits,
    required String? rawUtcTime,
  }) : _satellites = satellites,
       _altitude = altitude,
       _dop1 = dop1,
       _hasDifferentialAge = hasDifferentialAge,
       _differentialAge = differentialAge,
       _fracDigits = fracDigits,
       _rawUtcTime = rawUtcTime,
       super._compact(
         isImu: false,
         type: PointType.gga,
         imuData: null,
         posInfo: null,
         present: PositionHistoryPoint._bitWgsLat |
             PositionHistoryPoint._bitWgsLon |
             (ellipsoidHeight != null ? PositionHistoryPoint._bitEllHeight : 0) |
             (utcSecondsOfDay != null ? PositionHistoryPoint._bitUtcSec : 0),
         ellipsoidHeight: ellipsoidHeight ?? 0.0,
         velocityEast: 0.0,
         velocityNorth: 0.0,
         velocityUp: 0.0,
         utcMicros: 0,
         utcSecondsOfDay: utcSecondsOfDay ?? 0.0,
       );

  final int _satellites;
  final double _altitude;
  final double _dop1;
  final bool _hasDifferentialAge;
  final double _differentialAge;
  final int _fracDigits;
  final String? _rawUtcTime;

  @override
  PositionInfo? get posInfo => PositionInfo(
    utcTime: _rawUtcTime ?? _formatUtcFromSeconds(_utcSecondsOfDay, _fracDigits),
    status: status,
    speed: 0.0,
    posAcc: 0.0,
    speedAcc: 0.0,
    dop1: _dop1,
    dop2: 0,
    dop3: 0,
    satellites: _satellites,
    altitude: _altitude,
    differentialAge: _hasDifferentialAge ? _differentialAge : null,
    type: PointType.gga,
  );
}

class _PppPositionPoint extends PositionHistoryPoint {
  _PppPositionPoint({
    required super.locationLatitude,
    required super.locationLongitude,
    required super.status,
    required super.sourcePath,
    required super.wgs84Latitude,
    required super.wgs84Longitude,
    required double? ellipsoidHeight,
    required double? velocityEast,
    required double? velocityNorth,
    required double? velocityUp,
    required DateTime? utcDateTime,
    required double? utcSecondsOfDay,
    required int satellites,
    required double altitude,
    required double speed,
    required double posAcc,
    required double speedAcc,
    required double dop1,
    required double dop2,
    required double dop3,
    required int fracDigits,
    required String? rawUtcTime,
  }) : _satellites = satellites,
       _altitude = altitude,
       _speed = speed,
       _posAcc = posAcc,
       _speedAcc = speedAcc,
       _dop1 = dop1,
       _dop2 = dop2,
       _dop3 = dop3,
       _fracDigits = fracDigits,
       _rawUtcTime = rawUtcTime,
       super._compact(
         isImu: false,
         type: PointType.pppsol,
         imuData: null,
         posInfo: null,
         present: PositionHistoryPoint._bitWgsLat |
             PositionHistoryPoint._bitWgsLon |
             (ellipsoidHeight != null ? PositionHistoryPoint._bitEllHeight : 0) |
             (velocityEast != null ? PositionHistoryPoint._bitVelE : 0) |
             (velocityNorth != null ? PositionHistoryPoint._bitVelN : 0) |
             (velocityUp != null ? PositionHistoryPoint._bitVelU : 0) |
             (utcDateTime != null ? PositionHistoryPoint._bitUtcDt : 0) |
             (utcSecondsOfDay != null ? PositionHistoryPoint._bitUtcSec : 0),
         ellipsoidHeight: ellipsoidHeight ?? 0.0,
         velocityEast: velocityEast ?? 0.0,
         velocityNorth: velocityNorth ?? 0.0,
         velocityUp: velocityUp ?? 0.0,
         utcMicros: utcDateTime?.toUtc().microsecondsSinceEpoch ?? 0,
         utcSecondsOfDay: utcSecondsOfDay ?? 0.0,
       );

  final int _satellites;
  final double _altitude;
  final double _speed;
  final double _posAcc;
  final double _speedAcc;
  final double _dop1;
  final double _dop2;
  final double _dop3;
  final int _fracDigits;
  final String? _rawUtcTime;

  @override
  PositionInfo? get posInfo => PositionInfo(
    utcTime: _rawUtcTime ?? _formatUtcFromSeconds(_utcSecondsOfDay, _fracDigits),
    status: status,
    speed: _speed,
    posAcc: _posAcc,
    speedAcc: _speedAcc,
    dop1: _dop1,
    dop2: _dop2,
    dop3: _dop3,
    satellites: _satellites,
    altitude: _altitude,
    type: PointType.pppsol,
  );
}

typedef PackedImuPositionEntry = ({
  ImuData data,
  int status,
  double gcjLat,
  double gcjLon,
  int? utcMicros,
});

/// Columnar transfer container for offloading positioning file parsing to a
/// worker isolate. Temporary strings, split lists, and parser buffers remain
/// confined to the worker isolate and are freed as soon as it exits.
class PackedPositionBatch {
  const PackedPositionBatch({
    required this.totalCount,
    required this.hasGga,
    required this.hasPpp,
    required this.hasImu,
    required this.kinds,
    required this.ggaCount,
    required this.ggaLocLat,
    required this.ggaLocLon,
    required this.ggaWgsLat,
    required this.ggaWgsLon,
    required this.ggaAlt,
    required this.ggaEllipHeight,
    required this.ggaUtcSec,
    required this.ggaHdop,
    required this.ggaDiffAge,
    required this.ggaStatusSat,
    required this.ggaFlags,
    required this.ggaFracDigits,
    required this.ggaRawUtcIndices,
    required this.pppCount,
    required this.pppLocLat,
    required this.pppLocLon,
    required this.pppWgsLat,
    required this.pppWgsLon,
    required this.pppAlt,
    required this.pppEllipHeight,
    required this.pppVe,
    required this.pppVn,
    required this.pppVu,
    required this.pppSpeed,
    required this.pppPosAcc,
    required this.pppSpeedAcc,
    required this.pppDop1,
    required this.pppDop2,
    required this.pppDop3,
    required this.pppUtcSec,
    required this.pppUtcMicros,
    required this.pppStatusSat,
    required this.pppFlags,
    required this.pppFracDigits,
    required this.pppRawUtcIndices,
    required this.rawUtcStrings,
    required this.imuEntries,
  });

  final int totalCount;
  final bool hasGga;
  final bool hasPpp;
  final bool hasImu;
  final TransferableTypedData? kinds;

  final int ggaCount;
  final TransferableTypedData? ggaLocLat;
  final TransferableTypedData? ggaLocLon;
  final TransferableTypedData? ggaWgsLat;
  final TransferableTypedData? ggaWgsLon;
  final TransferableTypedData? ggaAlt;
  final TransferableTypedData? ggaEllipHeight;
  final TransferableTypedData? ggaUtcSec;
  final TransferableTypedData? ggaHdop;
  final TransferableTypedData? ggaDiffAge;
  final TransferableTypedData? ggaStatusSat;
  final TransferableTypedData? ggaFlags;
  final TransferableTypedData? ggaFracDigits;
  final TransferableTypedData? ggaRawUtcIndices;

  final int pppCount;
  final TransferableTypedData? pppLocLat;
  final TransferableTypedData? pppLocLon;
  final TransferableTypedData? pppWgsLat;
  final TransferableTypedData? pppWgsLon;
  final TransferableTypedData? pppAlt;
  final TransferableTypedData? pppEllipHeight;
  final TransferableTypedData? pppVe;
  final TransferableTypedData? pppVn;
  final TransferableTypedData? pppVu;
  final TransferableTypedData? pppSpeed;
  final TransferableTypedData? pppPosAcc;
  final TransferableTypedData? pppSpeedAcc;
  final TransferableTypedData? pppDop1;
  final TransferableTypedData? pppDop2;
  final TransferableTypedData? pppDop3;
  final TransferableTypedData? pppUtcSec;
  final TransferableTypedData? pppUtcMicros;
  final TransferableTypedData? pppStatusSat;
  final TransferableTypedData? pppFlags;
  final TransferableTypedData? pppFracDigits;
  final TransferableTypedData? pppRawUtcIndices;

  final List<String> rawUtcStrings;
  final List<PackedImuPositionEntry> imuEntries;
}

const int _pkKindGga = 0;
const int _pkKindPpp = 1;
const int _pkKindImu = 2;

const int _pkFlagEllip = 1 << 0;
const int _pkFlagUtcSec = 1 << 1;
const int _pkFlagDiffAge = 1 << 2;
const int _pkFlagVelE = 1 << 2;
const int _pkFlagVelN = 1 << 3;
const int _pkFlagVelU = 1 << 4;
const int _pkFlagUtcDt = 1 << 5;
const int _pkFlagRawUtc = 1 << 6;

class PositionBatchPacker {
  Uint8List _kinds = Uint8List(0);
  int _total = 0;

  int _ggaCount = 0;
  Float64List _ggaLocLat = Float64List(0);
  Float64List _ggaLocLon = Float64List(0);
  Float64List _ggaWgsLat = Float64List(0);
  Float64List _ggaWgsLon = Float64List(0);
  Float64List _ggaAlt = Float64List(0);
  Float64List _ggaEllip = Float64List(0);
  Float64List _ggaUtcSec = Float64List(0);
  Float64List _ggaHdop = Float64List(0);
  Float64List _ggaDiffAge = Float64List(0);
  Int32List _ggaStatusSat = Int32List(0);
  Uint8List _ggaFlags = Uint8List(0);
  Int8List _ggaFrac = Int8List(0);
  Int32List _ggaRawUtc = Int32List(0);
  bool _ggaHasRawUtc = false;
  bool _ggaHasEllip = false;
  bool _ggaHasDiffAge = false;

  int _pppCount = 0;
  Float64List _pppLocLat = Float64List(0);
  Float64List _pppLocLon = Float64List(0);
  Float64List _pppWgsLat = Float64List(0);
  Float64List _pppWgsLon = Float64List(0);
  Float64List _pppAlt = Float64List(0);
  Float64List _pppEllip = Float64List(0);
  Float64List _pppVe = Float64List(0);
  Float64List _pppVn = Float64List(0);
  Float64List _pppVu = Float64List(0);
  Float64List _pppSpeed = Float64List(0);
  Float64List _pppPosAcc = Float64List(0);
  Float64List _pppSpeedAcc = Float64List(0);
  Float64List _pppDop1 = Float64List(0);
  Float64List _pppDop2 = Float64List(0);
  Float64List _pppDop3 = Float64List(0);
  Float64List _pppUtcSec = Float64List(0);
  Int64List _pppUtcMicros = Int64List(0);
  Int32List _pppStatusSat = Int32List(0);
  Uint8List _pppFlags = Uint8List(0);
  Int8List _pppFrac = Int8List(0);
  Int32List _pppRawUtc = Int32List(0);
  bool _pppHasRawUtc = false;

  final List<String> _rawUtcStrings = [];
  final List<PackedImuPositionEntry> _imuEntries = [];

  int get totalCount => _total;

  static int _grow(int current) =>
      current < 65536 ? max(256, current * 2) : current + (current >> 1);

  void _ensureKind() {
    if (_total < _kinds.length) return;
    final next = Uint8List(_grow(_kinds.length))..setRange(0, _total, _kinds);
    _kinds = next;
  }

  void _ensureGga() {
    if (_ggaCount < _ggaLocLat.length) return;
    final cap = _grow(_ggaLocLat.length);
    Float64List growF64(Float64List src) =>
        Float64List(cap)..setRange(0, _ggaCount, src);
    _ggaLocLat = growF64(_ggaLocLat);
    _ggaLocLon = growF64(_ggaLocLon);
    _ggaWgsLat = growF64(_ggaWgsLat);
    _ggaWgsLon = growF64(_ggaWgsLon);
    _ggaAlt = growF64(_ggaAlt);
    _ggaEllip = growF64(_ggaEllip);
    _ggaUtcSec = growF64(_ggaUtcSec);
    _ggaHdop = growF64(_ggaHdop);
    _ggaDiffAge = growF64(_ggaDiffAge);
    _ggaStatusSat = Int32List(cap)..setRange(0, _ggaCount, _ggaStatusSat);
    _ggaFlags = Uint8List(cap)..setRange(0, _ggaCount, _ggaFlags);
    _ggaFrac = Int8List(cap)..setRange(0, _ggaCount, _ggaFrac);
    _ggaRawUtc = Int32List(cap)..setRange(0, _ggaCount, _ggaRawUtc);
  }

  void _ensurePpp() {
    if (_pppCount < _pppLocLat.length) return;
    final cap = _grow(_pppLocLat.length);
    Float64List growF64(Float64List src) =>
        Float64List(cap)..setRange(0, _pppCount, src);
    _pppLocLat = growF64(_pppLocLat);
    _pppLocLon = growF64(_pppLocLon);
    _pppWgsLat = growF64(_pppWgsLat);
    _pppWgsLon = growF64(_pppWgsLon);
    _pppAlt = growF64(_pppAlt);
    _pppEllip = growF64(_pppEllip);
    _pppVe = growF64(_pppVe);
    _pppVn = growF64(_pppVn);
    _pppVu = growF64(_pppVu);
    _pppSpeed = growF64(_pppSpeed);
    _pppPosAcc = growF64(_pppPosAcc);
    _pppSpeedAcc = growF64(_pppSpeedAcc);
    _pppDop1 = growF64(_pppDop1);
    _pppDop2 = growF64(_pppDop2);
    _pppDop3 = growF64(_pppDop3);
    _pppUtcSec = growF64(_pppUtcSec);
    _pppUtcMicros = Int64List(cap)..setRange(0, _pppCount, _pppUtcMicros);
    _pppStatusSat = Int32List(cap)..setRange(0, _pppCount, _pppStatusSat);
    _pppFlags = Uint8List(cap)..setRange(0, _pppCount, _pppFlags);
    _pppFrac = Int8List(cap)..setRange(0, _pppCount, _pppFrac);
    _pppRawUtc = Int32List(cap)..setRange(0, _pppCount, _pppRawUtc);
  }

  void addPoint(PositionHistoryPoint point) {
    if (point is _GgaPositionPoint) {
      _ensureKind();
      _ensureGga();
      final i = _ggaCount++;
      _kinds[_total++] = _pkKindGga;
      _ggaLocLat[i] = point.locationLatitude;
      _ggaLocLon[i] = point.locationLongitude;
      _ggaWgsLat[i] = point._wgs84Latitude;
      _ggaWgsLon[i] = point._wgs84Longitude;
      _ggaAlt[i] = point._altitude;
      _ggaHdop[i] = point._dop1;
      _ggaStatusSat[i] = (point.status & 0xFFFF) | (point._satellites << 16);
      _ggaFrac[i] = point._fracDigits;
      var flags = 0;
      if ((point._present & PositionHistoryPoint._bitEllHeight) != 0) {
        flags |= _pkFlagEllip;
        _ggaEllip[i] = point._ellipsoidHeight;
        _ggaHasEllip = true;
      }
      if ((point._present & PositionHistoryPoint._bitUtcSec) != 0) {
        flags |= _pkFlagUtcSec;
        _ggaUtcSec[i] = point._utcSecondsOfDay;
      }
      if (point._hasDifferentialAge) {
        flags |= _pkFlagDiffAge;
        _ggaDiffAge[i] = point._differentialAge;
        _ggaHasDiffAge = true;
      }
      final raw = point._rawUtcTime;
      if (raw != null) {
        flags |= _pkFlagRawUtc;
        _ggaRawUtc[i] = _rawUtcStrings.length;
        _rawUtcStrings.add(raw);
        _ggaHasRawUtc = true;
      }
      _ggaFlags[i] = flags;
    } else if (point is _PppPositionPoint) {
      _ensureKind();
      _ensurePpp();
      final i = _pppCount++;
      _kinds[_total++] = _pkKindPpp;
      _pppLocLat[i] = point.locationLatitude;
      _pppLocLon[i] = point.locationLongitude;
      _pppWgsLat[i] = point._wgs84Latitude;
      _pppWgsLon[i] = point._wgs84Longitude;
      _pppAlt[i] = point._altitude;
      _pppSpeed[i] = point._speed;
      _pppPosAcc[i] = point._posAcc;
      _pppSpeedAcc[i] = point._speedAcc;
      _pppDop1[i] = point._dop1;
      _pppDop2[i] = point._dop2;
      _pppDop3[i] = point._dop3;
      _pppStatusSat[i] = (point.status & 0xFFFF) | (point._satellites << 16);
      _pppFrac[i] = point._fracDigits;
      var flags = 0;
      if ((point._present & PositionHistoryPoint._bitEllHeight) != 0) {
        flags |= _pkFlagEllip;
        _pppEllip[i] = point._ellipsoidHeight;
      }
      if ((point._present & PositionHistoryPoint._bitVelE) != 0) {
        flags |= _pkFlagVelE;
        _pppVe[i] = point._velocityEast;
      }
      if ((point._present & PositionHistoryPoint._bitVelN) != 0) {
        flags |= _pkFlagVelN;
        _pppVn[i] = point._velocityNorth;
      }
      if ((point._present & PositionHistoryPoint._bitVelU) != 0) {
        flags |= _pkFlagVelU;
        _pppVu[i] = point._velocityUp;
      }
      if ((point._present & PositionHistoryPoint._bitUtcDt) != 0) {
        flags |= _pkFlagUtcDt;
        _pppUtcMicros[i] = point._utcMicros;
      }
      if ((point._present & PositionHistoryPoint._bitUtcSec) != 0) {
        flags |= _pkFlagUtcSec;
        _pppUtcSec[i] = point._utcSecondsOfDay;
      }
      final raw = point._rawUtcTime;
      if (raw != null) {
        flags |= _pkFlagRawUtc;
        _pppRawUtc[i] = _rawUtcStrings.length;
        _rawUtcStrings.add(raw);
        _pppHasRawUtc = true;
      }
      _pppFlags[i] = flags;
    } else if (point.isImu && point.imuData != null) {
      addImu(
        data: point.imuData!,
        status: point.status,
        gcjLat: point.locationLatitude,
        gcjLon: point.locationLongitude,
        utcMicros: (point._present & PositionHistoryPoint._bitUtcDt) != 0
            ? point._utcMicros
            : null,
      );
    } else {
      throw UnsupportedError('Cannot pack PositionHistoryPoint: ${point.type}');
    }
  }

  void addImu({
    required ImuData data,
    required int status,
    required double gcjLat,
    required double gcjLon,
    int? utcMicros,
  }) {
    _ensureKind();
    _kinds[_total++] = _pkKindImu;
    _imuEntries.add((
      data: data,
      status: status,
      gcjLat: gcjLat,
      gcjLon: gcjLon,
      utcMicros: utcMicros,
    ));
  }

  static TransferableTypedData _packF64(Float64List src, int count) =>
      TransferableTypedData.fromList([Float64List.sublistView(src, 0, count)]);

  static TransferableTypedData _packI64(Int64List src, int count) =>
      TransferableTypedData.fromList([Int64List.sublistView(src, 0, count)]);

  static TransferableTypedData _packI32(Int32List src, int count) =>
      TransferableTypedData.fromList([Int32List.sublistView(src, 0, count)]);

  static TransferableTypedData _packU8(Uint8List src, int count) =>
      TransferableTypedData.fromList([Uint8List.sublistView(src, 0, count)]);

  static TransferableTypedData _packI8(Int8List src, int count) =>
      TransferableTypedData.fromList([Int8List.sublistView(src, 0, count)]);

  PackedPositionBatch build() {
    final g = _ggaCount;
    final p = _pppCount;
    return PackedPositionBatch(
      totalCount: _total,
      hasGga: g > 0,
      hasPpp: p > 0,
      hasImu: _imuEntries.isNotEmpty,
      kinds: _total > 0 ? _packU8(_kinds, _total) : null,
      ggaCount: g,
      ggaLocLat: g > 0 ? _packF64(_ggaLocLat, g) : null,
      ggaLocLon: g > 0 ? _packF64(_ggaLocLon, g) : null,
      ggaWgsLat: g > 0 ? _packF64(_ggaWgsLat, g) : null,
      ggaWgsLon: g > 0 ? _packF64(_ggaWgsLon, g) : null,
      ggaAlt: g > 0 ? _packF64(_ggaAlt, g) : null,
      ggaEllipHeight: g > 0 && _ggaHasEllip ? _packF64(_ggaEllip, g) : null,
      ggaUtcSec: g > 0 ? _packF64(_ggaUtcSec, g) : null,
      ggaHdop: g > 0 ? _packF64(_ggaHdop, g) : null,
      ggaDiffAge: g > 0 && _ggaHasDiffAge ? _packF64(_ggaDiffAge, g) : null,
      ggaStatusSat: g > 0 ? _packI32(_ggaStatusSat, g) : null,
      ggaFlags: g > 0 ? _packU8(_ggaFlags, g) : null,
      ggaFracDigits: g > 0 ? _packI8(_ggaFrac, g) : null,
      ggaRawUtcIndices: g > 0 && _ggaHasRawUtc ? _packI32(_ggaRawUtc, g) : null,
      pppCount: p,
      pppLocLat: p > 0 ? _packF64(_pppLocLat, p) : null,
      pppLocLon: p > 0 ? _packF64(_pppLocLon, p) : null,
      pppWgsLat: p > 0 ? _packF64(_pppWgsLat, p) : null,
      pppWgsLon: p > 0 ? _packF64(_pppWgsLon, p) : null,
      pppAlt: p > 0 ? _packF64(_pppAlt, p) : null,
      pppEllipHeight: p > 0 ? _packF64(_pppEllip, p) : null,
      pppVe: p > 0 ? _packF64(_pppVe, p) : null,
      pppVn: p > 0 ? _packF64(_pppVn, p) : null,
      pppVu: p > 0 ? _packF64(_pppVu, p) : null,
      pppSpeed: p > 0 ? _packF64(_pppSpeed, p) : null,
      pppPosAcc: p > 0 ? _packF64(_pppPosAcc, p) : null,
      pppSpeedAcc: p > 0 ? _packF64(_pppSpeedAcc, p) : null,
      pppDop1: p > 0 ? _packF64(_pppDop1, p) : null,
      pppDop2: p > 0 ? _packF64(_pppDop2, p) : null,
      pppDop3: p > 0 ? _packF64(_pppDop3, p) : null,
      pppUtcSec: p > 0 ? _packF64(_pppUtcSec, p) : null,
      pppUtcMicros: p > 0 ? _packI64(_pppUtcMicros, p) : null,
      pppStatusSat: p > 0 ? _packI32(_pppStatusSat, p) : null,
      pppFlags: p > 0 ? _packU8(_pppFlags, p) : null,
      pppFracDigits: p > 0 ? _packI8(_pppFrac, p) : null,
      pppRawUtcIndices: p > 0 && _pppHasRawUtc ? _packI32(_pppRawUtc, p) : null,
      rawUtcStrings: _rawUtcStrings,
      imuEntries: _imuEntries,
    );
  }
}

List<PositionHistoryPoint> unpackPositionBatch(
  PackedPositionBatch batch,
  String sourcePath,
) {
  final total = batch.totalCount;
  if (total == 0) return const [];
  final kinds = batch.kinds!.materialize().asUint8List();

  Float64List? gLocLat, gLocLon, gWgsLat, gWgsLon, gAlt, gEllip, gUtcSec, gHdop, gDiffAge;
  Int32List? gStatusSat, gRawUtc;
  Uint8List? gFlags;
  Int8List? gFrac;
  if (batch.ggaCount > 0) {
    gLocLat = batch.ggaLocLat!.materialize().asFloat64List();
    gLocLon = batch.ggaLocLon!.materialize().asFloat64List();
    gWgsLat = batch.ggaWgsLat!.materialize().asFloat64List();
    gWgsLon = batch.ggaWgsLon!.materialize().asFloat64List();
    gAlt = batch.ggaAlt!.materialize().asFloat64List();
    gEllip = batch.ggaEllipHeight?.materialize().asFloat64List();
    gUtcSec = batch.ggaUtcSec!.materialize().asFloat64List();
    gHdop = batch.ggaHdop!.materialize().asFloat64List();
    gDiffAge = batch.ggaDiffAge?.materialize().asFloat64List();
    gStatusSat = batch.ggaStatusSat!.materialize().asInt32List();
    gFlags = batch.ggaFlags!.materialize().asUint8List();
    gFrac = batch.ggaFracDigits!.materialize().asInt8List();
    gRawUtc = batch.ggaRawUtcIndices?.materialize().asInt32List();
  }

  Float64List? pLocLat, pLocLon, pWgsLat, pWgsLon, pAlt, pEllip, pVe, pVn, pVu;
  Float64List? pSpeed, pPosAcc, pSpeedAcc, pDop1, pDop2, pDop3, pUtcSec;
  Int64List? pUtcMicros;
  Int32List? pStatusSat, pRawUtc;
  Uint8List? pFlags;
  Int8List? pFrac;
  if (batch.pppCount > 0) {
    pLocLat = batch.pppLocLat!.materialize().asFloat64List();
    pLocLon = batch.pppLocLon!.materialize().asFloat64List();
    pWgsLat = batch.pppWgsLat!.materialize().asFloat64List();
    pWgsLon = batch.pppWgsLon!.materialize().asFloat64List();
    pAlt = batch.pppAlt!.materialize().asFloat64List();
    pEllip = batch.pppEllipHeight!.materialize().asFloat64List();
    pVe = batch.pppVe!.materialize().asFloat64List();
    pVn = batch.pppVn!.materialize().asFloat64List();
    pVu = batch.pppVu!.materialize().asFloat64List();
    pSpeed = batch.pppSpeed!.materialize().asFloat64List();
    pPosAcc = batch.pppPosAcc!.materialize().asFloat64List();
    pSpeedAcc = batch.pppSpeedAcc!.materialize().asFloat64List();
    pDop1 = batch.pppDop1!.materialize().asFloat64List();
    pDop2 = batch.pppDop2!.materialize().asFloat64List();
    pDop3 = batch.pppDop3!.materialize().asFloat64List();
    pUtcSec = batch.pppUtcSec!.materialize().asFloat64List();
    pUtcMicros = batch.pppUtcMicros!.materialize().asInt64List();
    pStatusSat = batch.pppStatusSat!.materialize().asInt32List();
    pFlags = batch.pppFlags!.materialize().asUint8List();
    pFrac = batch.pppFracDigits!.materialize().asInt8List();
    pRawUtc = batch.pppRawUtcIndices?.materialize().asInt32List();
  }

  final rawStrings = batch.rawUtcStrings;
  final imuEntries = batch.imuEntries;
  var gi = 0;
  var pi = 0;
  var ii = 0;

  return List<PositionHistoryPoint>.generate(total, (idx) {
    switch (kinds[idx]) {
      case _pkKindGga:
        final i = gi++;
        final ss = gStatusSat![i];
        final flags = gFlags![i];
        final hasDiff = (flags & _pkFlagDiffAge) != 0;
        return _GgaPositionPoint(
          locationLatitude: gLocLat![i],
          locationLongitude: gLocLon![i],
          status: ss & 0xFFFF,
          sourcePath: sourcePath,
          wgs84Latitude: gWgsLat![i],
          wgs84Longitude: gWgsLon![i],
          ellipsoidHeight: (flags & _pkFlagEllip) != 0 ? gEllip![i] : null,
          utcSecondsOfDay: (flags & _pkFlagUtcSec) != 0 ? gUtcSec![i] : null,
          satellites: ss >> 16,
          altitude: gAlt![i],
          dop1: gHdop![i],
          hasDifferentialAge: hasDiff,
          differentialAge: hasDiff ? gDiffAge![i] : 0.0,
          fracDigits: gFrac![i],
          rawUtcTime: (flags & _pkFlagRawUtc) != 0
              ? rawStrings[gRawUtc![i]]
              : null,
        );
      case _pkKindPpp:
        final i = pi++;
        final ss = pStatusSat![i];
        final flags = pFlags![i];
        return _PppPositionPoint(
          locationLatitude: pLocLat![i],
          locationLongitude: pLocLon![i],
          status: ss & 0xFFFF,
          sourcePath: sourcePath,
          wgs84Latitude: pWgsLat![i],
          wgs84Longitude: pWgsLon![i],
          ellipsoidHeight: (flags & _pkFlagEllip) != 0 ? pEllip![i] : null,
          velocityEast: (flags & _pkFlagVelE) != 0 ? pVe![i] : null,
          velocityNorth: (flags & _pkFlagVelN) != 0 ? pVn![i] : null,
          velocityUp: (flags & _pkFlagVelU) != 0 ? pVu![i] : null,
          utcDateTime: (flags & _pkFlagUtcDt) != 0
              ? DateTime.fromMicrosecondsSinceEpoch(pUtcMicros![i], isUtc: true)
              : null,
          utcSecondsOfDay: (flags & _pkFlagUtcSec) != 0 ? pUtcSec![i] : null,
          satellites: ss >> 16,
          altitude: pAlt![i],
          speed: pSpeed![i],
          posAcc: pPosAcc![i],
          speedAcc: pSpeedAcc![i],
          dop1: pDop1![i],
          dop2: pDop2![i],
          dop3: pDop3![i],
          fracDigits: pFrac![i],
          rawUtcTime: (flags & _pkFlagRawUtc) != 0
              ? rawStrings[pRawUtc![i]]
              : null,
        );
      default:
        final entry = imuEntries[ii++];
        return PositionHistoryPoint.fromImu(
          imuData: entry.data,
          status: entry.status,
          sourcePath: sourcePath,
          gcjLat: entry.gcjLat,
          gcjLon: entry.gcjLon,
          utcDateTime: entry.utcMicros == null
              ? null
              : DateTime.fromMicrosecondsSinceEpoch(
                  entry.utcMicros!,
                  isUtc: true,
                ),
        );
    }
  }, growable: false);
}
