import 'dart:ffi';

import 'imu_data_parser.dart';
import 'native/rtk_core_bindings.dart';
import 'native/rtk_ffi_memory.dart';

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

/// Bounded display history backed by C++20 `RtkImuHistory`.
/// Raw files and sensor acquisition never depend on it.
class ImuHistory implements Finalizable {
  static final NativeFinalizer _histFinalizer = NativeFinalizer(
    RtkCoreBindings.instance.imuHistoryDestroyPtr,
  );
  static final NativeFinalizer _memFinalizer = NativeFinalizer(
    RtkNativeMemory.freePtr,
  );

  ImuHistory({this.maxPoints = 12000, this.retentionSeconds = 30})
    : _handle = RtkCoreBindings.instance.imuHistoryCreate(
        maxPoints,
        retentionSeconds,
      ) {
    if (_handle == nullptr) {
      throw StateError('Failed to allocate native RtkImuHistory');
    }
    _histFinalizer.attach(this, _handle.cast<Void>(), detach: this);
    _framePtr = RtkNativeMemory.alloc<RtkImuFrameStruct>(
      sizeOf<RtkImuFrameStruct>(),
    );
    _metaPtr = RtkNativeMemory.alloc<RtkImuHistoryMetaStruct>(
      sizeOf<RtkImuHistoryMetaStruct>(),
    );
    _outTimePtr = RtkNativeMemory.alloc<Pointer<Int64>>(8);
    _outXPtr = RtkNativeMemory.alloc<Pointer<Double>>(8);
    _outYPtr = RtkNativeMemory.alloc<Pointer<Double>>(8);
    _outZPtr = RtkNativeMemory.alloc<Pointer<Double>>(8);
    _outCountPtr = RtkNativeMemory.alloc<Int32>(4);
    for (final p in <Pointer<Void>>[
      _framePtr.cast(),
      _metaPtr.cast(),
      _outTimePtr.cast(),
      _outXPtr.cast(),
      _outYPtr.cast(),
      _outZPtr.cast(),
      _outCountPtr.cast(),
    ]) {
      _memFinalizer.attach(this, p);
    }
  }

  final int maxPoints;
  final int retentionSeconds;
  final Pointer<RtkImuHistoryHandle> _handle;
  late final Pointer<RtkImuFrameStruct> _framePtr;
  late final Pointer<RtkImuHistoryMetaStruct> _metaPtr;
  late final Pointer<Pointer<Int64>> _outTimePtr;
  late final Pointer<Pointer<Double>> _outXPtr;
  late final Pointer<Pointer<Double>> _outYPtr;
  late final Pointer<Pointer<Double>> _outZPtr;
  late final Pointer<Int32> _outCountPtr;

  RtkImuHistoryMetaStruct _readMeta() {
    RtkCoreBindings.instance.imuHistoryMeta(_handle, _metaPtr);
    return _metaPtr.ref;
  }

  int get count => _readMeta().count;
  int? get latestTimeUs {
    final m = _readMeta();
    return m.hasLatestTime != 0 ? m.latestTimeUs : null;
  }

  String get timeBasis => switch (_readMeta().timeBasisCode) {
    1 => 'GPS 采样时间',
    2 => 'UTC 采样时间',
    _ => '接收时间',
  };

  DateTime? get lastArrival {
    final m = _readMeta();
    return m.hasLastArrival != 0
        ? DateTime.fromMicrosecondsSinceEpoch(m.lastArrivalEpochUs, isUtc: true)
        : null;
  }

  List<ImuPoint> points(ImuVector kind, int seconds) {
    final rc = RtkCoreBindings.instance.imuHistoryQueryWindow(
      _handle,
      kind.index,
      seconds,
      _outTimePtr,
      _outXPtr,
      _outYPtr,
      _outZPtr,
      _outCountPtr,
    );
    if (rc != RtkStatus.ok) return const [];
    final n = _outCountPtr.value;
    if (n <= 0) return const [];
    final ts = _outTimePtr.value.asTypedList(n);
    final xs = _outXPtr.value.asTypedList(n);
    final ys = _outYPtr.value.asTypedList(n);
    final zs = _outZPtr.value.asTypedList(n);
    return List<ImuPoint>.generate(
      n,
      (i) => ImuPoint.xyz(ts[i], xs[i], ys[i], zs[i]),
      growable: false,
    );
  }

  double rate(ImuVector kind, DateTime now) => RtkCoreBindings.instance
      .imuHistoryRate(_handle, kind.index, now.microsecondsSinceEpoch);

  static final Pointer<RtkLiveImuChartResultStruct> _chartScratch =
      RtkNativeMemory.alloc<RtkLiveImuChartResultStruct>(
        sizeOf<RtkLiveImuChartResultStruct>(),
      );

  /// Decimates the window directly inside C++20 `RtkImuHistory` without
  /// allocating any Dart `ImuPoint` objects.
  int decimateChart(
    ImuVector kind,
    int seconds,
    double plotLeft,
    double plotTop,
    double plotWidth,
    double plotHeight,
    Pointer<RtkLiveImuChartResultStruct> outResult,
  ) {
    return RtkCoreBindings.instance.imuHistoryDecimateChart(
      _handle,
      kind.index,
      seconds,
      plotLeft,
      plotTop,
      plotWidth,
      plotHeight,
      outResult,
    );
  }

  Pointer<RtkLiveImuChartResultStruct> get chartScratch => _chartScratch;

  void add(ImuData data, {required int arrivalUs, required DateTime now}) {
    data.addToNativeHistory(
      _handle,
      _framePtr,
      arrivalUs,
      now.microsecondsSinceEpoch,
    );
  }

  void clear() {
    RtkCoreBindings.instance.imuHistoryClear(_handle);
  }
}
