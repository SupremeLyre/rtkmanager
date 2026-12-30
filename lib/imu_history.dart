import 'dart:collection';

import 'imu_data_parser.dart';

enum ImuVector { acceleration, gyroscope, magnetic }

class ImuPoint {
  const ImuPoint.xyz(this.timeUs, this.x, this.y, this.z);

  ImuPoint(this.timeUs, List<double> values)
    : x = values[0],
      y = values[1],
      z = values[2];

  final int timeUs;
  final double x;
  final double y;
  final double z;

  double axis(int index) => switch (index) {
    0 => x,
    1 => y,
    _ => z,
  };

  List<double> get values => [x, y, z];
}

/// Bounded display history. Raw files and sensor acquisition never depend on it.
class ImuHistory {
  ImuHistory({this.maxPoints = 12000, this.retentionSeconds = 30});
  final int maxPoints;
  final int retentionSeconds;
  final _series = {
    for (final kind in ImuVector.values) kind: ListQueue<ImuPoint>(),
  };
  int count = 0;
  int? latestTimeUs;
  String timeBasis = '接收时间';
  DateTime? lastArrival;
  final Map<ImuVector, DateTime> _arrivals = {};

  List<ImuPoint> points(ImuVector kind, int seconds) {
    final end = latestTimeUs;
    if (end == null) return const [];
    final cutoff = end - seconds * 1000000;
    final list = _series[kind]!;
    if (list.isEmpty || list.last.timeUs < cutoff) return const [];
    return list.where((p) => p.timeUs >= cutoff).toList(growable: false);
  }

  double rate(ImuVector kind, DateTime now) {
    final list = _series[kind]!;
    final arrival = _arrivals[kind];
    if (arrival == null ||
        now.difference(arrival).inMilliseconds > 2000 ||
        list.length < 2) {
      return 0;
    }
    final cutoff = list.last.timeUs - 2000000;
    var recentCount = 0;
    var firstTime = 0;
    var lastTime = 0;
    for (final p in list) {
      final t = p.timeUs;
      if (t >= cutoff) {
        if (recentCount == 0) firstTime = t;
        lastTime = t;
        recentCount++;
      }
    }
    if (recentCount < 2 || lastTime <= firstTime) {
      return 0;
    }
    return (recentCount - 1) * 1000000 / (lastTime - firstTime);
  }

  void add(ImuData data, {required int arrivalUs, required DateTime now}) {
    final rawWeek = data.gpsWeek;
    final rawNanos = data.gpsTowNanos;
    final hasGps =
        rawWeek != null &&
        rawWeek >= 0 &&
        rawWeek <= 65535 &&
        rawNanos != null &&
        rawNanos >= 0 &&
        rawNanos < 604800000000000;
    // Do not plot the firmware's placeholder UTC before synchronization.
    if (!hasGps && data.utcYear != null && data.utcYear! <= 2000) return;

    final ax = data.ax, ay = data.ay, az = data.az;
    final wx = data.wx, wy = data.wy, wz = data.wz;
    final mx = data.mx, my = data.my, mz = data.mz;
    final hasAcc =
        ax != null &&
        ay != null &&
        az != null &&
        ax.isFinite &&
        ay.isFinite &&
        az.isFinite;
    final hasGyro =
        wx != null &&
        wy != null &&
        wz != null &&
        wx.isFinite &&
        wy.isFinite &&
        wz.isFinite;
    final hasMag =
        mx != null &&
        my != null &&
        mz != null &&
        mx.isFinite &&
        my.isFinite &&
        mz.isFinite;
    if (!hasAcc && !hasGyro && !hasMag) return;

    var time = arrivalUs;
    var basis = '接收时间';
    if (hasGps) {
      time = rawWeek * 604800000000 + rawNanos ~/ 1000;
      basis = 'GPS 采样时间';
    } else {
      final y = data.utcYear,
          mo = data.utcMonth,
          d = data.utcDay,
          h = data.utcHour,
          mi = data.utcMin,
          s = data.utcSec;
      if (y != null &&
          mo != null &&
          d != null &&
          h != null &&
          mi != null &&
          s != null) {
        time = DateTime.utc(
          y,
          mo,
          d,
          h,
          mi,
          s,
          data.utcDateTimeMsec,
          data.utcDateTimeUsec,
        ).microsecondsSinceEpoch;
        basis = 'UTC 采样时间';
      }
    }
    // Do not join different clocks or a restarted device into one curve.
    if (latestTimeUs != null &&
        (basis != timeBasis || time < latestTimeUs! - 1000000)) {
      clear();
    }
    timeBasis = basis;
    latestTimeUs = latestTimeUs == null || time > latestTimeUs!
        ? time
        : latestTimeUs;
    count++;
    lastArrival = now;
    if (hasAcc) {
      final list = _series[ImuVector.acceleration]!;
      if (list.isEmpty || time >= list.last.timeUs) {
        list.addLast(ImuPoint.xyz(time, ax, ay, az));
        _arrivals[ImuVector.acceleration] = now;
      }
    }
    if (hasGyro) {
      final list = _series[ImuVector.gyroscope]!;
      if (list.isEmpty || time >= list.last.timeUs) {
        list.addLast(ImuPoint.xyz(time, wx, wy, wz));
        _arrivals[ImuVector.gyroscope] = now;
      }
    }
    if (hasMag) {
      final list = _series[ImuVector.magnetic]!;
      if (list.isEmpty || time >= list.last.timeUs) {
        list.addLast(ImuPoint.xyz(time, mx, my, mz));
        _arrivals[ImuVector.magnetic] = now;
      }
    }
    final cutoff = latestTimeUs! - retentionSeconds * 1000000;
    for (final list in _series.values) {
      while (list.isNotEmpty &&
          (list.length > maxPoints || list.first.timeUs < cutoff)) {
        list.removeFirst();
      }
    }
  }

  void clear() {
    for (final list in _series.values) {
      list.clear();
    }
    _arrivals.clear();
    count = 0;
    latestTimeUs = null;
    lastArrival = null;
  }
}
