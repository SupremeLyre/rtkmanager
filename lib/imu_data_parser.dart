import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';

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

/// 解析私有二进制协议
class ImuDataParser {
  static final _imuDataStreamController = StreamController<ImuData>.broadcast();
  static Stream<ImuData> get imuDataStream => _imuDataStreamController.stream;

  Uint8List _buffer = Uint8List(0);
  int _head = 0;
  int _tail = 0;

  void _append(List<int> data) {
    final addLen = data.length;
    if (addLen == 0) return;
    final remaining = _tail - _head;
    if (_head > 0 && _buffer.length - _tail < addLen) {
      if (remaining > 0) {
        _buffer.setRange(0, remaining, _buffer, _head);
      }
      _head = 0;
      _tail = remaining;
    }
    if (_buffer.length - _tail < addLen) {
      final needed = remaining + addLen;
      final newCap = math.max(256, math.max(_buffer.length * 2, needed));
      final next = Uint8List(newCap);
      if (remaining > 0) {
        next.setRange(0, remaining, _buffer, _head);
      }
      _buffer = next;
      _head = 0;
      _tail = remaining;
    }
    _buffer.setRange(_tail, _tail + addLen, data);
    _tail += addLen;
  }

  /// 推入字节数据并尝试解析出完整帧。成功时调用 [onParsed] 回调。
  void parseData(
    List<int> data,
    void Function(ImuData) onParsed, {
    bool broadcast = true,
  }) {
    _append(data);

    // 最小帧长度: 帧头(2) + TID(2) + LEN(1) + CK1,CK2(2) = 7 bytes
    while (_tail - _head >= 7) {
      int i = _head;
      bool found = false;
      final lastSearch = _tail - 1;
      // 遍历寻找帧头 0x59 0x53
      for (; i < lastSearch; i++) {
        if (_buffer[i] == 0x59 && _buffer[i + 1] == 0x53) {
          found = true;
          break;
        }
      }

      if (!found) {
        // 如果没找到，但最后一个字节是 0x59，保留最后一个字节，下次拼装测试
        if (_tail > _head && _buffer[_tail - 1] == 0x59) {
          _head = _tail - 1;
        } else {
          _head = 0;
          _tail = 0;
        }
        break;
      }

      // 发现帧头在索引 i 处。接下来确保有足够的字节读取 LEN。
      if (_tail - i < 5) {
        _head = i;
        break;
      }

      final int payloadLen = _buffer[i + 4];
      final int frameTotalLen = 5 + payloadLen + 2;

      // 检查当前缓冲区是否囊括了该计算总长的整帧
      if (_tail - i < frameTotalLen) {
        _head = i;
        break;
      }

      // 校验 CK1, CK2
      int ck1 = 0;
      int ck2 = 0;
      final int ckEnd = i + 5 + payloadLen;
      // 校验范围：从 TID(i+2) 开始，到 Message 的最后一个字节(i+4+payloadLen)
      for (int k = i + 2; k < ckEnd; k++) {
        ck1 = (ck1 + _buffer[k]) & 0xFF;
        ck2 = (ck2 + ck1) & 0xFF;
      }

      if (ck1 == _buffer[ckEnd] && ck2 == _buffer[ckEnd + 1]) {
        // 校验通过，直接基于缓冲区视图解析，避免每帧分配副本
        final ImuData imuData = ImuData();
        final ByteData bd = ByteData.sublistView(_buffer, i, i + frameTotalLen);

        imuData.tid = bd.getUint16(2, Endian.little);

        int offset = 5; // payload 开始相对于帧头的位置
        final int endOffset = 5 + payloadLen; // payload 结束的位置

        while (offset + 2 <= endOffset) {
          final int id = bd.getUint8(offset);
          final int len = bd.getUint8(offset + 1);
          offset += 2;

          if (offset + len > endOffset) break; // 内部数据长度越界异常

          switch (id) {
            case 0x01: // IMU温度
              if (len == 2) {
                imuData.tempImu = bd.getInt16(offset, Endian.little) * 0.01;
              }
              break;
            case 0x10: // 加速度
              if (len == 12) {
                imuData.ax = bd.getInt32(offset, Endian.little) * 0.000001;
                imuData.ay = bd.getInt32(offset + 4, Endian.little) * 0.000001;
                imuData.az = bd.getInt32(offset + 8, Endian.little) * 0.000001;
              }
              break;
            case 0x20: // 角速度
              if (len == 12) {
                imuData.wx = bd.getInt32(offset, Endian.little) * 0.000001;
                imuData.wy = bd.getInt32(offset + 4, Endian.little) * 0.000001;
                imuData.wz = bd.getInt32(offset + 8, Endian.little) * 0.000001;
              }
              break;
            case 0x30: // 磁场 µT
              if (len == 12) {
                imuData.mx = bd.getInt32(offset, Endian.little) * 0.001;
                imuData.my = bd.getInt32(offset + 4, Endian.little) * 0.001;
                imuData.mz = bd.getInt32(offset + 8, Endian.little) * 0.001;
              }
              break;
            case 0x52: // GPS 时间扩展
              if (len == 10) {
                final tow = bd.getUint64(offset + 2, Endian.little);
                if (tow < 604800000000000) {
                  imuData.gpsWeek = bd.getUint16(offset, Endian.little);
                  imuData.gpsTowNanos = tow;
                }
              }
              break;
            case 0x40: // 欧拉角
              if (len == 12) {
                imuData.pitch = bd.getInt32(offset, Endian.little) * 0.000001;
                imuData.roll =
                    bd.getInt32(offset + 4, Endian.little) * 0.000001;
                imuData.yaw = bd.getInt32(offset + 8, Endian.little) * 0.000001;
              }
              break;
            case 0x41: // 四元数
              if (len == 16) {
                imuData.q0 = bd.getInt32(offset, Endian.little) * 0.000001;
                imuData.q1 = bd.getInt32(offset + 4, Endian.little) * 0.000001;
                imuData.q2 = bd.getInt32(offset + 8, Endian.little) * 0.000001;
                imuData.q3 = bd.getInt32(offset + 12, Endian.little) * 0.000001;
              }
              break;
            case 0x50: // UTC
              if (len == 11) {
                imuData.utcMsec = bd.getUint32(offset, Endian.little);
                imuData.utcYear =
                    bd.getUint16(offset + 4, Endian.little) + 2000;
                imuData.utcMonth = bd.getUint8(offset + 6);
                imuData.utcDay = bd.getUint8(offset + 7);
                imuData.utcHour = bd.getUint8(offset + 8);
                imuData.utcMin = bd.getUint8(offset + 9);
                imuData.utcSec = bd.getUint8(offset + 10);
              }
              break;
            case 0x51: // UTC微秒扩展
              if (len == 4) {
                final usec = bd.getUint32(offset, Endian.little);
                imuData.utcUsec = usec > 999999 ? 999999 : usec;
              }
              break;
            case 0x68: // 位置
              if (len == 20) {
                imuData.lat = bd.getInt64(offset, Endian.little) * 0.0000000001;
                imuData.lon =
                    bd.getInt64(offset + 8, Endian.little) * 0.0000000001;
                imuData.alt = bd.getInt32(offset + 16, Endian.little) * 0.001;
              }
              break;
            case 0x70: // 速度
              if (len == 12) {
                imuData.ve = bd.getInt32(offset, Endian.little) * 0.001;
                imuData.vn = bd.getInt32(offset + 4, Endian.little) * 0.001;
                imuData.vu = bd.getInt32(offset + 8, Endian.little) * 0.001;
              }
              break;
            case 0x80: // 状态
              if (len == 1) {
                final int status = bd.getUint8(offset);
                imuData.fusionState = status & 0x0F;
                imuData.gnssState = (status >> 4) & 0x0F;
              }
              break;
            case 0x85: // 启动阶段：0 标定，1 水平姿态，2 航向对准，3 INS
              if (len == 1) {
                imuData.startupStage = bd.getUint8(offset);
              }
              break;
          }
          offset += len;
        }

        _head = i + frameTotalLen;
        onParsed(imuData); // 抛出有效帧结构
        if (broadcast) {
          _imuDataStreamController.add(imuData); // 发布到全局广播流
        }
      } else {
        // 校验失败！可能这一处 0x59 0x53 是伪造的数据段，剥离第一个 0x59 后继续匹配
        _head = i + 1;
      }
    }

    if (_head == _tail) {
      _head = 0;
      _tail = 0;
      if (_buffer.length > 65536) {
        _buffer = Uint8List(0);
      }
    } else if (_head > 32768) {
      final remaining = _tail - _head;
      _buffer.setRange(0, remaining, _buffer, _head);
      _head = 0;
      _tail = remaining;
    }
  }
}
