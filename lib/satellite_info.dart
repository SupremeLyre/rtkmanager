import 'dart:async';
import 'dart:convert';
import 'dart:ffi';

import 'package:flutter/foundation.dart';

import 'native/rtk_core_bindings.dart';
import 'native/rtk_ffi_memory.dart';

/// 卫星系统枚举
enum SatelliteSystem {
  gps, // GPS (G)
  glonass, // GLONASS (R)
  galileo, // Galileo (E)
  beidou, // BeiDou (C)
  qzss, // QZSS (J)
  navic, // NavIC (I)
  unknown,
}

/// 单个卫星信息
class SatelliteInfo {
  final int satelliteId; // 卫星号
  final int elevation; // 高度角 (0-90)
  final int azimuth; // 方位角 (0-360)
  final int snr; // 信噪比 (0-99 dB-Hz)
  final SatelliteSystem system; // 卫星系统
  final bool isUsedInFix; // 是否用于定位

  SatelliteInfo({
    required this.satelliteId,
    required this.elevation,
    required this.azimuth,
    required this.snr,
    required this.system,
    this.isUsedInFix = false,
  });

  factory SatelliteInfo.fromGsv(List<String> fields, SatelliteSystem system) {
    return SatelliteInfo(
      satelliteId: int.tryParse(fields[0]) ?? 0,
      elevation: int.tryParse(fields[1]) ?? 0,
      azimuth: int.tryParse(fields[2]) ?? 0,
      snr: int.tryParse(fields[3]) ?? 0,
      system: system,
    );
  }

  @override
  String toString() =>
      'SatelliteInfo(id=$satelliteId, el=$elevation, az=$azimuth, snr=$snr, sys=$system)';
}

/// GSV 句子（一帧卫星信息，由 C++20 `rtk_core` 解析）
class GsvSentence {
  final int totalSentences;
  final int sentenceIndex;
  final int totalSatellites;
  final List<SatelliteInfo> satellites;
  final SatelliteSystem system;
  final String signalId;

  GsvSentence({
    required this.totalSentences,
    required this.sentenceIndex,
    required this.totalSatellites,
    required this.satellites,
    required this.system,
    required this.signalId,
  });

  factory GsvSentence.parse(String sentence) {
    return withRtkArena((arena) {
      final bytes = utf8.encode(sentence);
      final ptr = arena.copyBytes(bytes).cast<Char>();
      final outPtr = arena.allocBytes<RtkGsvParseResultStruct>(
        sizeOf<RtkGsvParseResultStruct>(),
      );
      final ok = RtkCoreBindings.instance.parseGsvSentence(
        ptr,
        bytes.length,
        outPtr,
      );
      final r = outPtr.ref;
      if (ok == 0 || r.valid == 0) {
        throw FormatException('Invalid GSV format: $sentence');
      }
      final sys = SatelliteSystem.values[r.system.clamp(0, 6)];
      final sats = <SatelliteInfo>[
        for (var i = 0; i < r.satCount; i++)
          SatelliteInfo(
            satelliteId: r.sats[i].satelliteId,
            elevation: r.sats[i].elevation,
            azimuth: r.sats[i].azimuth,
            snr: r.sats[i].snr,
            system: SatelliteSystem.values[r.sats[i].system.clamp(0, 6)],
            isUsedInFix: r.sats[i].isUsedInFix != 0,
          ),
      ];
      return GsvSentence(
        totalSentences: r.totalSentences,
        sentenceIndex: r.sentenceIndex,
        totalSatellites: r.totalSatellites,
        satellites: sats,
        system: sys,
        signalId: RtkNativeMemory.fromNativeUtf8Fixed(r.signalId, 16),
      );
    });
  }

  @override
  String toString() =>
      'GsvSentence($sentenceIndex/$totalSentences, $totalSatellites sats, sys=$system, sig=$signalId)';
}

/// 卫星信息管理服务（由 C++20 `RtkSatelliteTracker` 维护缓冲、合并与过期清理）
class SatelliteService extends ChangeNotifier implements Finalizable {
  static final SatelliteService _instance = SatelliteService._internal();
  static final NativeFinalizer _trackerFinalizer = NativeFinalizer(
    RtkCoreBindings.instance.satelliteTrackerDestroyPtr,
  );
  static final NativeFinalizer _memFinalizer = NativeFinalizer(
    RtkNativeMemory.freePtr,
  );

  factory SatelliteService() {
    return _instance;
  }

  SatelliteService._internal()
    : _tracker = RtkCoreBindings.instance.satelliteTrackerCreate() {
    if (_tracker == nullptr) {
      throw StateError('Failed to allocate native RtkSatelliteTracker');
    }
    _trackerFinalizer.attach(this, _tracker.cast<Void>(), detach: this);
    _outSatsPtr = RtkNativeMemory.alloc<Pointer<RtkSatelliteRecordStruct>>(8);
    _outCountsPtr = RtkNativeMemory.alloc<Int32>(24);
    _outTotalPtr = RtkNativeMemory.alloc<Int32>(4);
    _memFinalizer.attach(this, _outSatsPtr.cast<Void>());
    _memFinalizer.attach(this, _outCountsPtr.cast<Void>());
    _memFinalizer.attach(this, _outTotalPtr.cast<Void>());
  }

  final Pointer<RtkSatelliteTrackerHandle> _tracker;
  late final Pointer<Pointer<RtkSatelliteRecordStruct>> _outSatsPtr;
  late final Pointer<Int32> _outCountsPtr;
  late final Pointer<Int32> _outTotalPtr;
  Pointer<Uint8> _scratchPtr = nullptr;
  int _scratchCap = 0;
  Object _scratchToken = Object();

  final Map<SatelliteSystem, List<SatelliteInfo>> _satellites = {
    SatelliteSystem.gps: [],
    SatelliteSystem.glonass: [],
    SatelliteSystem.galileo: [],
    SatelliteSystem.beidou: [],
    SatelliteSystem.qzss: [],
    SatelliteSystem.navic: [],
  };

  Timer? _debounceTimer;
  DateTime? _lastUpdate;
  int _totalVisibleSatellites = 0;

  Map<SatelliteSystem, List<SatelliteInfo>> get satellites =>
      Map.unmodifiable(_satellites);
  List<SatelliteInfo> getSatellitesForSystem(SatelliteSystem system) =>
      List.unmodifiable(_satellites[system] ?? []);
  DateTime? get lastUpdate => _lastUpdate;
  int get totalVisibleSatellites => _totalVisibleSatellites;

  void _ensureScratch(int len) {
    if (len <= _scratchCap) return;
    final newCap = len < 256 ? 256 : len * 2;
    if (_scratchPtr != nullptr) {
      _memFinalizer.detach(_scratchToken);
      RtkNativeMemory.free(_scratchPtr);
    }
    _scratchPtr = RtkNativeMemory.alloc<Uint8>(newCap);
    _scratchCap = newCap;
    _scratchToken = Object();
    _memFinalizer.attach(this, _scratchPtr.cast<Void>(), detach: _scratchToken);
  }

  void processGsvSentence(String sentence) {
    final len = sentence.length;
    if (len == 0) return;
    _ensureScratch(len);
    final view = _scratchPtr.asTypedList(len);
    var okAscii = true;
    for (var i = 0; i < len; i++) {
      final cu = sentence.codeUnitAt(i);
      if (cu > 0x7F) {
        okAscii = false;
        break;
      }
      view[i] = cu;
    }
    int committed;
    if (okAscii) {
      committed = RtkCoreBindings.instance.satelliteTrackerProcessGsv(
        _tracker,
        _scratchPtr.cast<Char>(),
        len,
        DateTime.now().millisecondsSinceEpoch,
      );
    } else {
      committed = withRtkArena((arena) {
        final bytes = utf8.encode(sentence);
        final p = arena.copyBytes(bytes).cast<Char>();
        return RtkCoreBindings.instance.satelliteTrackerProcessGsv(
          _tracker,
          p,
          bytes.length,
          DateTime.now().millisecondsSinceEpoch,
        );
      });
    }
    if (committed != 0) {
      _scheduleUpdate();
    }
  }

  void _scheduleUpdate() {
    if (_debounceTimer?.isActive ?? false) return;
    _debounceTimer = Timer(const Duration(milliseconds: 50), () {
      _syncSnapshotAndNotify();
      _debounceTimer = null;
    });
  }

  void _syncSnapshotAndNotify() {
    RtkCoreBindings.instance.satelliteTrackerSnapshot(
      _tracker,
      _outSatsPtr,
      _outCountsPtr,
      _outTotalPtr,
    );
    final total = _outTotalPtr.value;
    final counts = _outCountsPtr.asTypedList(6);
    final satsPtr = _outSatsPtr.value;
    var offset = 0;
    for (var s = 0; s < 6; s++) {
      final sys = SatelliteSystem.values[s];
      final cnt = counts[s];
      if (cnt <= 0) {
        _satellites[sys] = const [];
      } else {
        _satellites[sys] = List<SatelliteInfo>.generate(cnt, (i) {
          final rec = satsPtr[offset + i];
          return SatelliteInfo(
            satelliteId: rec.satelliteId,
            elevation: rec.elevation,
            azimuth: rec.azimuth,
            snr: rec.snr,
            system: sys,
            isUsedInFix: rec.isUsedInFix != 0,
          );
        }, growable: false);
        offset += cnt;
      }
    }
    _totalVisibleSatellites = total;
    _lastUpdate = DateTime.now();
    notifyListeners();
  }

  void pruneStaleData({Duration timeout = const Duration(seconds: 3)}) {
    final changed = RtkCoreBindings.instance.satelliteTrackerPruneStale(
      _tracker,
      DateTime.now().millisecondsSinceEpoch,
      timeout.inMilliseconds,
    );
    if (changed != 0) {
      _syncSnapshotAndNotify();
    }
  }

  void clear() {
    RtkCoreBindings.instance.satelliteTrackerClear(_tracker);
    _satellites.forEach((key, value) => _satellites[key] = const []);
    _totalVisibleSatellites = 0;
    _lastUpdate = null;
    _debounceTimer?.cancel();
    _debounceTimer = null;
    notifyListeners();
  }
}
