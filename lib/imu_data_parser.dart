import 'dart:async';
import 'dart:ffi';
import 'dart:math' as math;
import 'dart:typed_data';

import 'native/rtk_core_bindings.dart';
import 'native/rtk_ffi_memory.dart';

/// 一帧完整的 IMU/GNSS 数据组合（使用位掩码避免大量可空数值在堆上装箱）
class ImuData {
  // Presence bitmasks (<= 31 bits each for web safety).
  static const int _bitTempImu = 1 << 0;
  static const int _bitAx = 1 << 1;
  static const int _bitAy = 1 << 2;
  static const int _bitAz = 1 << 3;
  static const int _bitWx = 1 << 4;
  static const int _bitWy = 1 << 5;
  static const int _bitWz = 1 << 6;
  static const int _bitMx = 1 << 7;
  static const int _bitMy = 1 << 8;
  static const int _bitMz = 1 << 9;
  static const int _bitPitch = 1 << 10;
  static const int _bitRoll = 1 << 11;
  static const int _bitYaw = 1 << 12;
  static const int _bitQ0 = 1 << 13;
  static const int _bitQ1 = 1 << 14;
  static const int _bitQ2 = 1 << 15;
  static const int _bitQ3 = 1 << 16;
  static const int _bitLat = 1 << 17;
  static const int _bitLon = 1 << 18;
  static const int _bitAlt = 1 << 19;
  static const int _bitVe = 1 << 20;
  static const int _bitVn = 1 << 21;
  static const int _bitVu = 1 << 22;
  static const int _hasMagMask = _bitMx | _bitMy | _bitMz;
  static const int _hasRawImuMask =
      _bitAx | _bitAy | _bitAz | _bitWx | _bitWy | _bitWz;

  static const int _bitTid = 1 << 0;
  static const int _bitGpsWeek = 1 << 1;
  static const int _bitGpsTowNanos = 1 << 2;
  static const int _bitUtcMsec = 1 << 3;
  static const int _bitUtcUsec = 1 << 4;
  static const int _bitUtcYear = 1 << 5;
  static const int _bitUtcMonth = 1 << 6;
  static const int _bitUtcDay = 1 << 7;
  static const int _bitUtcHour = 1 << 8;
  static const int _bitUtcMin = 1 << 9;
  static const int _bitUtcSec = 1 << 10;
  static const int _bitFusionState = 1 << 11;
  static const int _bitGnssState = 1 << 12;
  static const int _bitStartupStage = 1 << 13;

  int _bits0 = 0;
  int _bits1 = 0;

  int _tid = 0;
  int? get tid => (_bits1 & _bitTid) != 0 ? _tid : null;
  set tid(int? v) {
    if (v == null) {
      _bits1 &= ~_bitTid;
      _tid = 0;
    } else {
      _bits1 |= _bitTid;
      _tid = v;
    }
  }

  // 0x01: IMU温度
  double _tempImu = 0;
  double? get tempImu => (_bits0 & _bitTempImu) != 0 ? _tempImu : null;
  set tempImu(double? v) {
    if (v == null) {
      _bits0 &= ~_bitTempImu;
      _tempImu = 0;
    } else {
      _bits0 |= _bitTempImu;
      _tempImu = v;
    }
  }

  // 0x10: 加速度 (g，匹配 sys_gnss2 固件)
  double _ax = 0;
  double? get ax => (_bits0 & _bitAx) != 0 ? _ax : null;
  set ax(double? v) {
    if (v == null) {
      _bits0 &= ~_bitAx;
      _ax = 0;
    } else {
      _bits0 |= _bitAx;
      _ax = v;
    }
  }

  double _ay = 0;
  double? get ay => (_bits0 & _bitAy) != 0 ? _ay : null;
  set ay(double? v) {
    if (v == null) {
      _bits0 &= ~_bitAy;
      _ay = 0;
    } else {
      _bits0 |= _bitAy;
      _ay = v;
    }
  }

  double _az = 0;
  double? get az => (_bits0 & _bitAz) != 0 ? _az : null;
  set az(double? v) {
    if (v == null) {
      _bits0 &= ~_bitAz;
      _az = 0;
    } else {
      _bits0 |= _bitAz;
      _az = v;
    }
  }

  // 0x20: 角速度 (deg/s，匹配 sys_gnss2 固件)
  double _wx = 0;
  double? get wx => (_bits0 & _bitWx) != 0 ? _wx : null;
  set wx(double? v) {
    if (v == null) {
      _bits0 &= ~_bitWx;
      _wx = 0;
    } else {
      _bits0 |= _bitWx;
      _wx = v;
    }
  }

  double _wy = 0;
  double? get wy => (_bits0 & _bitWy) != 0 ? _wy : null;
  set wy(double? v) {
    if (v == null) {
      _bits0 &= ~_bitWy;
      _wy = 0;
    } else {
      _bits0 |= _bitWy;
      _wy = v;
    }
  }

  double _wz = 0;
  double? get wz => (_bits0 & _bitWz) != 0 ? _wz : null;
  set wz(double? v) {
    if (v == null) {
      _bits0 &= ~_bitWz;
      _wz = 0;
    } else {
      _bits0 |= _bitWz;
      _wz = v;
    }
  }

  // 0x30: 原始磁场 (µT)，3 × int32 × 1e-3。
  double _mx = 0;
  double? get mx => (_bits0 & _bitMx) != 0 ? _mx : null;
  set mx(double? v) {
    if (v == null) {
      _bits0 &= ~_bitMx;
      _mx = 0;
    } else {
      _bits0 |= _bitMx;
      _mx = v;
    }
  }

  double _my = 0;
  double? get my => (_bits0 & _bitMy) != 0 ? _my : null;
  set my(double? v) {
    if (v == null) {
      _bits0 &= ~_bitMy;
      _my = 0;
    } else {
      _bits0 |= _bitMy;
      _my = v;
    }
  }

  double _mz = 0;
  double? get mz => (_bits0 & _bitMz) != 0 ? _mz : null;
  set mz(double? v) {
    if (v == null) {
      _bits0 &= ~_bitMz;
      _mz = 0;
    } else {
      _bits0 |= _bitMz;
      _mz = v;
    }
  }

  bool get hasMag => (_bits0 & _hasMagMask) == _hasMagMask;

  // 0x52: GPS 周 + 周内纳秒，优先于旧 UTC/TID 推算。
  int _gpsWeek = 0;
  int? get gpsWeek => (_bits1 & _bitGpsWeek) != 0 ? _gpsWeek : null;
  set gpsWeek(int? v) {
    if (v == null) {
      _bits1 &= ~_bitGpsWeek;
      _gpsWeek = 0;
    } else {
      _bits1 |= _bitGpsWeek;
      _gpsWeek = v;
    }
  }

  int _gpsTowNanos = 0;
  int? get gpsTowNanos => (_bits1 & _bitGpsTowNanos) != 0 ? _gpsTowNanos : null;
  set gpsTowNanos(int? v) {
    if (v == null) {
      _bits1 &= ~_bitGpsTowNanos;
      _gpsTowNanos = 0;
    } else {
      _bits1 |= _bitGpsTowNanos;
      _gpsTowNanos = v;
    }
  }

  // 0x40: 欧拉角 (deg)
  double _pitch = 0;
  double? get pitch => (_bits0 & _bitPitch) != 0 ? _pitch : null;
  set pitch(double? v) {
    if (v == null) {
      _bits0 &= ~_bitPitch;
      _pitch = 0;
    } else {
      _bits0 |= _bitPitch;
      _pitch = v;
    }
  }

  double _roll = 0;
  double? get roll => (_bits0 & _bitRoll) != 0 ? _roll : null;
  set roll(double? v) {
    if (v == null) {
      _bits0 &= ~_bitRoll;
      _roll = 0;
    } else {
      _bits0 |= _bitRoll;
      _roll = v;
    }
  }

  double _yaw = 0;
  double? get yaw => (_bits0 & _bitYaw) != 0 ? _yaw : null;
  set yaw(double? v) {
    if (v == null) {
      _bits0 &= ~_bitYaw;
      _yaw = 0;
    } else {
      _bits0 |= _bitYaw;
      _yaw = v;
    }
  }

  // 0x41: 四元数
  double _q0 = 0;
  double? get q0 => (_bits0 & _bitQ0) != 0 ? _q0 : null;
  set q0(double? v) {
    if (v == null) {
      _bits0 &= ~_bitQ0;
      _q0 = 0;
    } else {
      _bits0 |= _bitQ0;
      _q0 = v;
    }
  }

  double _q1 = 0;
  double? get q1 => (_bits0 & _bitQ1) != 0 ? _q1 : null;
  set q1(double? v) {
    if (v == null) {
      _bits0 &= ~_bitQ1;
      _q1 = 0;
    } else {
      _bits0 |= _bitQ1;
      _q1 = v;
    }
  }

  double _q2 = 0;
  double? get q2 => (_bits0 & _bitQ2) != 0 ? _q2 : null;
  set q2(double? v) {
    if (v == null) {
      _bits0 &= ~_bitQ2;
      _q2 = 0;
    } else {
      _bits0 |= _bitQ2;
      _q2 = v;
    }
  }

  double _q3 = 0;
  double? get q3 => (_bits0 & _bitQ3) != 0 ? _q3 : null;
  set q3(double? v) {
    if (v == null) {
      _bits0 &= ~_bitQ3;
      _q3 = 0;
    } else {
      _bits0 |= _bitQ3;
      _q3 = v;
    }
  }

  // 0x50: UTC时间
  int _utcMsec = 0;
  int? get utcMsec => (_bits1 & _bitUtcMsec) != 0 ? _utcMsec : null;
  set utcMsec(int? v) {
    if (v == null) {
      _bits1 &= ~_bitUtcMsec;
      _utcMsec = 0;
    } else {
      _bits1 |= _bitUtcMsec;
      _utcMsec = v;
    }
  }

  int _utcUsec = 0;
  int? get utcUsec => (_bits1 & _bitUtcUsec) != 0 ? _utcUsec : null;
  set utcUsec(int? v) {
    if (v == null) {
      _bits1 &= ~_bitUtcUsec;
      _utcUsec = 0;
    } else {
      _bits1 |= _bitUtcUsec;
      _utcUsec = v;
    }
  }

  int _utcYear = 0;
  int? get utcYear => (_bits1 & _bitUtcYear) != 0 ? _utcYear : null;
  set utcYear(int? v) {
    if (v == null) {
      _bits1 &= ~_bitUtcYear;
      _utcYear = 0;
    } else {
      _bits1 |= _bitUtcYear;
      _utcYear = v;
    }
  }

  int _utcMonth = 0;
  int? get utcMonth => (_bits1 & _bitUtcMonth) != 0 ? _utcMonth : null;
  set utcMonth(int? v) {
    if (v == null) {
      _bits1 &= ~_bitUtcMonth;
      _utcMonth = 0;
    } else {
      _bits1 |= _bitUtcMonth;
      _utcMonth = v;
    }
  }

  int _utcDay = 0;
  int? get utcDay => (_bits1 & _bitUtcDay) != 0 ? _utcDay : null;
  set utcDay(int? v) {
    if (v == null) {
      _bits1 &= ~_bitUtcDay;
      _utcDay = 0;
    } else {
      _bits1 |= _bitUtcDay;
      _utcDay = v;
    }
  }

  int _utcHour = 0;
  int? get utcHour => (_bits1 & _bitUtcHour) != 0 ? _utcHour : null;
  set utcHour(int? v) {
    if (v == null) {
      _bits1 &= ~_bitUtcHour;
      _utcHour = 0;
    } else {
      _bits1 |= _bitUtcHour;
      _utcHour = v;
    }
  }

  int _utcMin = 0;
  int? get utcMin => (_bits1 & _bitUtcMin) != 0 ? _utcMin : null;
  set utcMin(int? v) {
    if (v == null) {
      _bits1 &= ~_bitUtcMin;
      _utcMin = 0;
    } else {
      _bits1 |= _bitUtcMin;
      _utcMin = v;
    }
  }

  int _utcSec = 0;
  int? get utcSec => (_bits1 & _bitUtcSec) != 0 ? _utcSec : null;
  set utcSec(int? v) {
    if (v == null) {
      _bits1 &= ~_bitUtcSec;
      _utcSec = 0;
    } else {
      _bits1 |= _bitUtcSec;
      _utcSec = v;
    }
  }

  int? get utcSubsecondUsec {
    if ((_bits1 & _bitUtcUsec) != 0) return _utcUsec;
    if ((_bits1 & _bitUtcMsec) != 0) return _utcMsec * 1000;
    return null;
  }

  int get utcDateTimeMsec => (utcSubsecondUsec ?? 0) ~/ 1000;
  int get utcDateTimeUsec => (utcSubsecondUsec ?? 0) % 1000;

  bool get isUtcWholeSecond {
    final usec = utcSubsecondUsec;
    return usec != null && usec % 1000000 == 0;
  }

  // 0x68: 位置
  double _lat = 0; // 度
  double? get lat => (_bits0 & _bitLat) != 0 ? _lat : null;
  set lat(double? v) {
    if (v == null) {
      _bits0 &= ~_bitLat;
      _lat = 0;
    } else {
      _bits0 |= _bitLat;
      _lat = v;
    }
  }

  double _lon = 0; // 度
  double? get lon => (_bits0 & _bitLon) != 0 ? _lon : null;
  set lon(double? v) {
    if (v == null) {
      _bits0 &= ~_bitLon;
      _lon = 0;
    } else {
      _bits0 |= _bitLon;
      _lon = v;
    }
  }

  double _alt = 0; // 米
  double? get alt => (_bits0 & _bitAlt) != 0 ? _alt : null;
  set alt(double? v) {
    if (v == null) {
      _bits0 &= ~_bitAlt;
      _alt = 0;
    } else {
      _bits0 |= _bitAlt;
      _alt = v;
    }
  }

  // 0x70: 速度 (m/s)
  double _ve = 0;
  double? get ve => (_bits0 & _bitVe) != 0 ? _ve : null;
  set ve(double? v) {
    if (v == null) {
      _bits0 &= ~_bitVe;
      _ve = 0;
    } else {
      _bits0 |= _bitVe;
      _ve = v;
    }
  }

  double _vn = 0;
  double? get vn => (_bits0 & _bitVn) != 0 ? _vn : null;
  set vn(double? v) {
    if (v == null) {
      _bits0 &= ~_bitVn;
      _vn = 0;
    } else {
      _bits0 |= _bitVn;
      _vn = v;
    }
  }

  double _vu = 0;
  double? get vu => (_bits0 & _bitVu) != 0 ? _vu : null;
  set vu(double? v) {
    if (v == null) {
      _bits0 &= ~_bitVu;
      _vu = 0;
    } else {
      _bits0 |= _bitVu;
      _vu = v;
    }
  }

  // 0x80: 低 4 位为解算状态：1 定位/水平对准（航向无效），4 组合导航，5 纯惯导。
  int _fusionState = 0;
  int? get fusionState => (_bits1 & _bitFusionState) != 0 ? _fusionState : null;
  set fusionState(int? v) {
    if (v == null) {
      _bits1 &= ~_bitFusionState;
      _fusionState = 0;
    } else {
      _bits1 |= _bitFusionState;
      _fusionState = v;
    }
  }

  int _gnssState = 0;
  int? get gnssState => (_bits1 & _bitGnssState) != 0 ? _gnssState : null;
  set gnssState(int? v) {
    if (v == null) {
      _bits1 &= ~_bitGnssState;
      _gnssState = 0;
    } else {
      _bits1 |= _bitGnssState;
      _gnssState = v;
    }
  }

  // 0x85: 0 标定，1 水平姿态等待 GNSS，2 航向对准，3 INS。
  int _startupStage = 0;
  int? get startupStage =>
      (_bits1 & _bitStartupStage) != 0 ? _startupStage : null;
  set startupStage(int? v) {
    if (v == null) {
      _bits1 &= ~_bitStartupStage;
      _startupStage = 0;
    } else {
      _bits1 |= _bitStartupStage;
      _startupStage = v;
    }
  }

  // sys_gnss2 imu_proto.h: 0x85 stages 1/2 are horizontal AHRS, 3 is INS.
  // nav_solver.c emits fusion 1 with yaw=0 during alignment, then 4/5 in INS.
  bool get horizontalAttitudeReady {
    if ((_bits1 & _bitStartupStage) != 0) {
      return _startupStage == 1 || _startupStage == 2 || _startupStage == 3;
    }
    return (_bits1 & _bitFusionState) != 0 &&
        (_fusionState == 1 || _fusionState == 4 || _fusionState == 5);
  }

  bool get headingReady {
    if ((_bits1 & _bitStartupStage) != 0) return _startupStage == 3;
    return (_bits1 & _bitFusionState) != 0 &&
        (_fusionState == 4 || _fusionState == 5);
  }

  static const int _accMask = _bitAx | _bitAy | _bitAz;
  static const int _gyroMask = _bitWx | _bitWy | _bitWz;
  static const int _magMask = _bitMx | _bitMy | _bitMz;
  static const int _eulerMask = _bitPitch | _bitRoll | _bitYaw;
  static const int _quatMask = _bitQ0 | _bitQ1 | _bitQ2 | _bitQ3;
  static const int _posMask = _bitLat | _bitLon | _bitAlt;
  static const int _velMask = _bitVe | _bitVn | _bitVu;
  static const int _utcDateMask =
      _bitUtcMsec |
      _bitUtcYear |
      _bitUtcMonth |
      _bitUtcDay |
      _bitUtcHour |
      _bitUtcMin |
      _bitUtcSec;

  /// Populates an [ImuData] instance from a native C++ [RtkImuFrameStruct]
  /// using grouped TLV bitmask checks.
  static ImuData fromNativeStruct(RtkImuFrameStruct s) {
    final d = ImuData();
    final b0 = s.bits0;
    final b1 = s.bits1;
    d._bits0 = b0;
    d._bits1 = b1;
    if (b0 != 0) {
      if ((b0 & _accMask) == _accMask) {
        d._ax = s.ax;
        d._ay = s.ay;
        d._az = s.az;
      } else if ((b0 & _accMask) != 0) {
        if ((b0 & _bitAx) != 0) d._ax = s.ax;
        if ((b0 & _bitAy) != 0) d._ay = s.ay;
        if ((b0 & _bitAz) != 0) d._az = s.az;
      }
      if ((b0 & _gyroMask) == _gyroMask) {
        d._wx = s.wx;
        d._wy = s.wy;
        d._wz = s.wz;
      } else if ((b0 & _gyroMask) != 0) {
        if ((b0 & _bitWx) != 0) d._wx = s.wx;
        if ((b0 & _bitWy) != 0) d._wy = s.wy;
        if ((b0 & _bitWz) != 0) d._wz = s.wz;
      }
      if ((b0 & _eulerMask) == _eulerMask) {
        d._pitch = s.pitch;
        d._roll = s.roll;
        d._yaw = s.yaw;
      } else if ((b0 & _eulerMask) != 0) {
        if ((b0 & _bitPitch) != 0) d._pitch = s.pitch;
        if ((b0 & _bitRoll) != 0) d._roll = s.roll;
        if ((b0 & _bitYaw) != 0) d._yaw = s.yaw;
      }
      if ((b0 & _posMask) == _posMask) {
        d._lat = s.lat;
        d._lon = s.lon;
        d._alt = s.alt;
      } else if ((b0 & _posMask) != 0) {
        if ((b0 & _bitLat) != 0) d._lat = s.lat;
        if ((b0 & _bitLon) != 0) d._lon = s.lon;
        if ((b0 & _bitAlt) != 0) d._alt = s.alt;
      }
      if ((b0 & _velMask) == _velMask) {
        d._ve = s.ve;
        d._vn = s.vn;
        d._vu = s.vu;
      } else if ((b0 & _velMask) != 0) {
        if ((b0 & _bitVe) != 0) d._ve = s.ve;
        if ((b0 & _bitVn) != 0) d._vn = s.vn;
        if ((b0 & _bitVu) != 0) d._vu = s.vu;
      }
      if ((b0 & _magMask) == _magMask) {
        d._mx = s.mx;
        d._my = s.my;
        d._mz = s.mz;
      } else if ((b0 & _magMask) != 0) {
        if ((b0 & _bitMx) != 0) d._mx = s.mx;
        if ((b0 & _bitMy) != 0) d._my = s.my;
        if ((b0 & _bitMz) != 0) d._mz = s.mz;
      }
      if ((b0 & _quatMask) == _quatMask) {
        d._q0 = s.q0;
        d._q1 = s.q1;
        d._q2 = s.q2;
        d._q3 = s.q3;
      } else if ((b0 & _quatMask) != 0) {
        if ((b0 & _bitQ0) != 0) d._q0 = s.q0;
        if ((b0 & _bitQ1) != 0) d._q1 = s.q1;
        if ((b0 & _bitQ2) != 0) d._q2 = s.q2;
        if ((b0 & _bitQ3) != 0) d._q3 = s.q3;
      }
      if ((b0 & _bitTempImu) != 0) d._tempImu = s.tempImu;
    }
    if (b1 != 0) {
      if ((b1 & _bitTid) != 0) d._tid = s.tid;
      if ((b1 & (_bitGpsWeek | _bitGpsTowNanos)) ==
          (_bitGpsWeek | _bitGpsTowNanos)) {
        d._gpsWeek = s.gpsWeek;
        d._gpsTowNanos = s.gpsTowNanos;
      } else {
        if ((b1 & _bitGpsWeek) != 0) d._gpsWeek = s.gpsWeek;
        if ((b1 & _bitGpsTowNanos) != 0) d._gpsTowNanos = s.gpsTowNanos;
      }
      if ((b1 & _utcDateMask) == _utcDateMask) {
        d._utcMsec = s.utcMsec;
        d._utcYear = s.utcYear;
        d._utcMonth = s.utcMonth;
        d._utcDay = s.utcDay;
        d._utcHour = s.utcHour;
        d._utcMin = s.utcMin;
        d._utcSec = s.utcSec;
      } else if ((b1 & _utcDateMask) != 0) {
        if ((b1 & _bitUtcMsec) != 0) d._utcMsec = s.utcMsec;
        if ((b1 & _bitUtcYear) != 0) d._utcYear = s.utcYear;
        if ((b1 & _bitUtcMonth) != 0) d._utcMonth = s.utcMonth;
        if ((b1 & _bitUtcDay) != 0) d._utcDay = s.utcDay;
        if ((b1 & _bitUtcHour) != 0) d._utcHour = s.utcHour;
        if ((b1 & _bitUtcMin) != 0) d._utcMin = s.utcMin;
        if ((b1 & _bitUtcSec) != 0) d._utcSec = s.utcSec;
      }
      if ((b1 & _bitUtcUsec) != 0) d._utcUsec = s.utcUsec;
      if ((b1 & (_bitFusionState | _bitGnssState)) ==
          (_bitFusionState | _bitGnssState)) {
        d._fusionState = s.fusionState;
        d._gnssState = s.gnssState;
      } else {
        if ((b1 & _bitFusionState) != 0) d._fusionState = s.fusionState;
        if ((b1 & _bitGnssState) != 0) d._gnssState = s.gnssState;
      }
      if ((b1 & _bitStartupStage) != 0) d._startupStage = s.startupStage;
    }
    return d;
  }

  /// Copies populated fields into a native C++ [RtkImuFrameStruct].
  void copyToNativeStruct(RtkImuFrameStruct dst) {
    final b0 = _bits0;
    final b1 = _bits1;
    dst.bits0 = b0;
    dst.bits1 = b1;
    if ((b0 & _accMask) != 0) {
      dst.ax = _ax;
      dst.ay = _ay;
      dst.az = _az;
    }
    if ((b0 & _gyroMask) != 0) {
      dst.wx = _wx;
      dst.wy = _wy;
      dst.wz = _wz;
    }
    if ((b0 & _magMask) != 0) {
      dst.mx = _mx;
      dst.my = _my;
      dst.mz = _mz;
    }
    if ((b0 & _eulerMask) != 0) {
      dst.pitch = _pitch;
      dst.roll = _roll;
      dst.yaw = _yaw;
    }
    if ((b0 & _quatMask) != 0) {
      dst.q0 = _q0;
      dst.q1 = _q1;
      dst.q2 = _q2;
      dst.q3 = _q3;
    }
    if ((b0 & _posMask) != 0) {
      dst.lat = _lat;
      dst.lon = _lon;
      dst.alt = _alt;
    }
    if ((b0 & _velMask) != 0) {
      dst.ve = _ve;
      dst.vn = _vn;
      dst.vu = _vu;
    }
    if ((b0 & _bitTempImu) != 0) dst.tempImu = _tempImu;
    if (b1 != 0) {
      if ((b1 & _bitTid) != 0) dst.tid = _tid;
      if ((b1 & (_bitGpsWeek | _bitGpsTowNanos)) != 0) {
        dst.gpsWeek = _gpsWeek;
        dst.gpsTowNanos = _gpsTowNanos;
      }
      if ((b1 & _utcDateMask) != 0) {
        dst.utcMsec = _utcMsec;
        dst.utcYear = _utcYear;
        dst.utcMonth = _utcMonth;
        dst.utcDay = _utcDay;
        dst.utcHour = _utcHour;
        dst.utcMin = _utcMin;
        dst.utcSec = _utcSec;
      }
      if ((b1 & _bitUtcUsec) != 0) dst.utcUsec = _utcUsec;
      if ((b1 & _bitFusionState) != 0) dst.fusionState = _fusionState;
      if ((b1 & _bitGnssState) != 0) dst.gnssState = _gnssState;
      if ((b1 & _bitStartupStage) != 0) dst.startupStage = _startupStage;
    }
    dst.pad = 0;
  }

  /// Adds this sample to a native `RtkImuHistory`, bypassing struct marshaling
  /// when GPS time is present or no UTC fields need inspection.
  void addToNativeHistory(
    Pointer<RtkImuHistoryHandle> hist,
    Pointer<RtkImuFrameStruct> scratch,
    int arrivalUs,
    int nowEpochUs,
  ) {
    final b1 = _bits1;
    final hasValidGps =
        (b1 & (_bitGpsWeek | _bitGpsTowNanos)) ==
            (_bitGpsWeek | _bitGpsTowNanos) &&
        _gpsWeek >= 0 &&
        _gpsWeek <= 65535 &&
        _gpsTowNanos >= 0 &&
        _gpsTowNanos < 604800000000000;
    if (hasValidGps || (b1 & (_utcDateMask | _bitUtcUsec)) == 0) {
      RtkCoreBindings.instance.imuHistoryAddSample(
        hist,
        _bits0,
        b1,
        _ax,
        _ay,
        _az,
        _wx,
        _wy,
        _wz,
        _mx,
        _my,
        _mz,
        _gpsWeek,
        _gpsTowNanos,
        arrivalUs,
        nowEpochUs,
      );
      return;
    }
    copyToNativeStruct(scratch.ref);
    RtkCoreBindings.instance.imuHistoryAddFrame(
      hist,
      scratch,
      arrivalUs,
      nowEpochUs,
    );
  }

  bool get hasRawImu => (_bits0 & _hasRawImuMask) != 0;

  String _f(double? val, int fractionDigits, int width) {
    if (val == null) return 'N/A'.padLeft(width);
    return val.toStringAsFixed(fractionDigits).padLeft(width);
  }

  String _d2(int? val) {
    if (val == null) return '00';
    return val.toString().padLeft(2, '0');
  }

  String _d3(int? val) {
    if (val == null) return '000';
    return val.toString().padLeft(3, '0');
  }

  bool _hasAll(List<Object?> values) {
    return values.every((value) => value != null);
  }

  String get utcFractionText {
    if (utcUsec != null) return utcUsec!.toString().padLeft(6, '0');
    return _d3(utcMsec);
  }

  @override
  String toString() {
    final parts = <String>[];

    if (_hasAll([utcYear, utcMonth, utcDay, utcHour, utcMin, utcSec])) {
      parts.add(
        'UTC: $utcYear-${_d2(utcMonth)}-${_d2(utcDay)} ${_d2(utcHour)}:${_d2(utcMin)}:${_d2(utcSec)}.$utcFractionText',
      );
    }
    if (tempImu != null) {
      parts.add('Temp: ${_f(tempImu, 2, 7)} C');
    }
    if (_hasAll([wx, wy, wz])) {
      parts.add(
        'Gyro: [ ${_f(wx, 6, 10)}, ${_f(wy, 6, 10)}, ${_f(wz, 6, 10)} ]',
      );
    }
    if (_hasAll([ax, ay, az])) {
      parts.add('Acc: [ ${_f(ax, 6, 9)}, ${_f(ay, 6, 9)}, ${_f(az, 6, 9)} ]');
    }
    if (hasMag) {
      parts.add('Mag: [${_f(mx, 3, 9)}, ${_f(my, 3, 9)}, ${_f(mz, 3, 9)}] µT');
    }
    if (_hasAll([lat, lon, alt])) {
      parts.add(
        'Pos: [ Lat:${_f(lat, 10, 14)}, Lon:${_f(lon, 10, 14)}, Alt:${_f(alt, 3, 8)} ]',
      );
    }
    if (_hasAll([ve, vn, vu])) {
      parts.add(
        'Vel: [ E:${_f(ve, 3, 7)}, N:${_f(vn, 3, 7)}, U:${_f(vu, 3, 7)} ]',
      );
    }
    if (_hasAll([pitch, roll, yaw])) {
      parts.add(
        'Euler: [ P:${_f(pitch, 6, 11)}, R:${_f(roll, 6, 11)}, Y:${_f(yaw, 6, 11)} ]',
      );
    }
    if (_hasAll([fusionState, gnssState])) {
      parts.add('Status: [FS:$fusionState, GNSS:$gnssState]');
    }

    return '{${parts.join(', ')}}';
  }
}

/// 解析私有二进制协议（由 C++20 `rtk_core` 执行流式解帧与校验）
class ImuDataParser implements Finalizable {
  static final _imuDataStreamController = StreamController<ImuData>.broadcast();
  static Stream<ImuData> get imuDataStream => _imuDataStreamController.stream;

  static final NativeFinalizer _parserFinalizer = NativeFinalizer(
    RtkCoreBindings.instance.imuParserDestroyPtr,
  );
  static final NativeFinalizer _memFinalizer = NativeFinalizer(
    RtkNativeMemory.freePtr,
  );

  ImuDataParser() : _handle = RtkCoreBindings.instance.imuParserCreate() {
    if (_handle == nullptr) {
      throw StateError('Failed to allocate native RtkImuParser');
    }
    _parserFinalizer.attach(this, _handle.cast<Void>(), detach: this);
    _outFramesPtr = RtkNativeMemory.alloc<Pointer<RtkImuFrameStruct>>(8);
    _outCountPtr = RtkNativeMemory.alloc<Int32>(4);
    _memFinalizer.attach(this, _outFramesPtr.cast<Void>());
    _memFinalizer.attach(this, _outCountPtr.cast<Void>());
  }

  final Pointer<RtkImuParserHandle> _handle;
  late final Pointer<Pointer<RtkImuFrameStruct>> _outFramesPtr;
  late final Pointer<Int32> _outCountPtr;
  Pointer<Uint8> _scratchPtr = nullptr;
  int _scratchCap = 0;
  Object _scratchToken = Object();

  void _ensureScratch(int len) {
    if (len <= _scratchCap) return;
    final newCap = math.max(4096, math.max(_scratchCap * 2, len));
    if (_scratchPtr != nullptr) {
      _memFinalizer.detach(_scratchToken);
      RtkNativeMemory.free(_scratchPtr);
    }
    _scratchPtr = RtkNativeMemory.alloc<Uint8>(newCap);
    _scratchCap = newCap;
    _scratchToken = Object();
    _memFinalizer.attach(this, _scratchPtr.cast<Void>(), detach: _scratchToken);
  }

  void reset() {
    RtkCoreBindings.instance.imuParserReset(_handle);
  }

  /// 推入字节数据并尝试解析出完整帧。成功时调用 [onParsed] 回调。
  void parseData(
    List<int> data,
    void Function(ImuData) onParsed, {
    bool broadcast = true,
  }) {
    final len = data.length;
    if (len == 0) return;
    _ensureScratch(len);
    final view = _scratchPtr.asTypedList(len);
    if (data is Uint8List) {
      view.setRange(0, len, data);
    } else {
      for (var i = 0; i < len; i++) {
        view[i] = data[i];
      }
    }
    final rc = RtkCoreBindings.instance.imuParserFeed(
      _handle,
      _scratchPtr,
      len,
      _outFramesPtr,
      _outCountPtr,
    );
    if (rc != RtkStatus.ok) {
      throw StateError('rtk_imu_parser_feed failed: $rc');
    }
    final count = _outCountPtr.value;
    if (count <= 0) return;
    final frames = _outFramesPtr.value;
    for (var i = 0; i < count; i++) {
      final imuData = ImuData.fromNativeStruct(frames[i]);
      onParsed(imuData);
      if (broadcast) {
        _imuDataStreamController.add(imuData);
      }
    }
  }
}
