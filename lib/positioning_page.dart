import 'dart:collection';
import 'dart:ffi' hide Size;
import 'dart:io';
import 'dart:async';
import 'dart:math';
import 'dart:typed_data';
import 'dart:ui' as ui;
import 'package:flutter/foundation.dart';
import 'package:flutter/scheduler.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:latlong2/latlong.dart';
import 'package:file_picker/file_picker.dart';
import 'package:desktop_drop/desktop_drop.dart';
import 'native/rtk_core_bindings.dart';
import 'native/rtk_ffi_memory.dart';
import 'serial_service.dart';
import 'imu_data_parser.dart';
import 'imu_file_data.dart';
import 'imu_visualization_page.dart';
import 'gga_sentence_extractor.dart';
import 'gnss_ble_service.dart';
import 'app_ui.dart';
import 'position_data.dart';
import 'map_layer_controller.dart';
import 'map_layer_panel.dart';
import 'trajectory_layer.dart';
import 'mqtt_position_service.dart';
import 'mqtt_connection_panel.dart';
import 'mqtt_archive_panel.dart';
import 'accuracy_controller.dart';
import 'accuracy_page.dart';
import 'accuracy_evaluation.dart';
import 'truth_data.dart';

export 'position_data.dart';

class MobilePositioningPage extends StatefulWidget {
  final VoidCallback? onOpenDrawer;
  final bool mobileLayout;
  final bool active;
  final GnssBleService? bluetooth;
  final MqttPositionService? mqtt;
  final ValueChanged<bool>? onImportingChanged;
  final AccuracyController? accuracy;
  final VoidCallback? onShowAccuracy;
  final ImuFileController? visualization;
  final VoidCallback? onShowVisualization;

  const MobilePositioningPage({
    super.key,
    this.onOpenDrawer,
    this.mobileLayout = false,
    this.active = true,
    this.bluetooth,
    this.mqtt,
    this.onImportingChanged,
    this.accuracy,
    this.onShowAccuracy,
    this.visualization,
    this.onShowVisualization,
  });

  @override
  State<MobilePositioningPage> createState() => _MobilePositioningPageState();
}

class _MobilePositioningPageState extends State<MobilePositioningPage>
    with WidgetsBindingObserver {
  static const int _maxMapZoom = 18;
  static const Color _truthColor = Color(0xFF5D4037);
  static const ColorFilter _mutedMapColorFilter = ColorFilter.matrix([
    0.15945,
    0.5364,
    0.05415,
    0,
    55,
    0.15945,
    0.5364,
    0.05415,
    0,
    55,
    0.15945,
    0.5364,
    0.05415,
    0,
    55,
    0,
    0,
    0,
    1,
    0,
  ]);

  final MapController _mapController = MapController();
  final CameraActivityGate _cameraGate = CameraActivityGate();
  CameraIdleTileProvider? _tileProvider;
  CameraIdleTileProvider get _resolvedTileProvider =>
      _tileProvider ??= CameraIdleTileProvider(_cameraGate);
  late final TileUpdateTransformer _tileUpdateTransformer =
      TileUpdateTransformers.debounce(const Duration(milliseconds: 120));
  final List<PositionHistoryPoint> _points = [];
  late final ImuFileController _visualization =
      widget.visualization ?? ImuFileController();
  final Set<String> _visualizationPaths = {};
  StreamSubscription<String>? _subscription;
  StreamSubscription<Uint8List>? _ggaSubscription;
  StreamSubscription<ImuData>? _imuSubscription;
  StreamSubscription<String>? _bluetoothSubscription;
  GnssBleConnection _bluetoothConnection = GnssBleConnection.disconnected;
  int _bluetoothSessionId = -1;
  bool _autoCenter = true;
  bool _showTimeline = true;
  final MapLayerController _localLayers = MapLayerController();
  final ValueNotifier<int> _localRevision = ValueNotifier(0);
  late final MqttPositionService _mqtt = widget.mqtt ?? MqttPositionService();
  bool _mqttMode = false;
  bool _appInBackground = false;
  bool _mqttUiDirty = false;
  String? _mqttDeviceId;
  MqttPositionFix? _mqttShownFix;
  bool _isImportMode = false;
  bool _isImporting = false;
  bool _draggingFile = false;
  double _importProgress = 0.0;
  int _trajectoryDetailLevel = 2;
  PositionInfo? _currentInfo;
  ImuData? _currentImuInfo;
  int? _selectedIndex;
  String? _timelineLayerId;
  late final AccuracyController _accuracy =
      widget.accuracy ?? AccuracyController();
  PositionHistoryPoint? _accuracyShownPoint;
  TruthDataset? _shownTruth;
  String? _truthLayerId;
  bool _syncingAccuracy = false;
  int _shownLocateRevision = 0;
  late bool _mapTilesActivated = widget.active;
  LatLng? _pendingMapCenter;
  List<LatLng> _truthPoints = const [];
  List<Polyline> _cachedTruthPolylines = const [];
  List<Polyline>? _cachedMqttPolylines;
  final Map<
    String,
    ({int length, MqttPositionFix? latest, Color color, Polyline polyline})
  >
  _mqttPolylineCache = {};
  late final _MqttTrajectoryView _mqttTrajectoryView = _MqttTrajectoryView(
    this,
  );
  Object _mqttGeometryToken = Object();
  int _mqttGeometryRevision = 0;
  int _mqttStyleRevision = 0;
  Int32List _cachedVisibleIndices = Int32List(0);
  Int32List _liveVisibleStorage = Int32List(0);
  int _liveVisibleCount = 0;
  PositionHistoryPoint? _lastLiveAppended;
  bool _lastLiveRemoved = false;
  Set<String> _cachedTimelineLayerIds = const {};
  int _visibleIndicesRevision = -1;
  int _localLayersRevision = 0;
  bool _visibleIndicesImportMode = false;
  String? _visibleIndicesTimelineLayerId;
  Map<String, int> _cachedLayerPointCounts = const {};
  int _cachedLayerCountsRevision = -1;
  Timer? _accuracySyncTimer;
  bool _accuracySyncPending = false;
  Object _localGeometryToken = Object();
  int _localGeometryRevision = 0;
  int _localDroppedPrefix = 0;
  int _localStyleRevision = 0;
  Int32List? _visibleTrajectoryIndices;
  int _visibleTrajectoryCount = 0;
  bool _visibleTrajectoryDirty = false;
  late final _LocalTrajectoryView _localTrajectoryView = _LocalTrajectoryView(
    this,
  );
  late final List<TrajectoryStyleSpec> _styleTable = _buildStyleTable(
    _trajectoryDetailLevel,
  );
  int _styleTableLevel = 2;

  // Gaode Map Tile URL (Standard/Vector implementation)
  final String _amapUrl =
      'https://webrd{s}.is.autonavi.com/appmaptile?lang=zh_cn&size=1&scale=1&style=8&x={x}&y={y}&z={z}';

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _ensureLiveLayers();
    _visualization.addListener(_handleVisualizationChanged);
    _accuracy.addListener(_handleAccuracyChanged);
    _localRevision.addListener(_publishLocalPoints);
    _syncTruthLayer();
    _localLayers.addListener(_handleLocalLayers);
    _mqtt.addListener(_handleMqttUpdate);
    _mqtt.layers.addListener(_handleMqttUpdate);
    final bluetooth = widget.bluetooth;
    if (bluetooth != null) {
      _bluetoothSubscription = bluetooth.ggaStream.listen(_handleLine);
      bluetooth.addListener(_handleBluetoothConnection);
    }
    // 安卓实时数据由蓝牙提供，不启动桌面串口的数据订阅。
    if (widget.mobileLayout || Platform.isAndroid) return;

    final serialService = SerialService();
    _subscription = serialService.lineStream.listen((line) {
      // GGA is extracted from raw bytes below so clean text lines are not
      // displayed twice. Keep the line stream for PPPSOL and GBGGA.
      if (line.startsWith('\$GNGGA') || line.startsWith('\$GPGGA')) return;
      _handleLine(line);
    });
    final ggaExtractor = GgaSentenceExtractor();
    _ggaSubscription = serialService.dataStream.listen((data) {
      for (final gga in ggaExtractor.add(data)) {
        _handleLine(gga);
      }
    });
    _imuSubscription = ImuDataParser.imuDataStream.listen(_handleImuData);
  }

  void _ensureLiveLayers() {
    _localLayers.ensureLayer('gga', label: 'GGA', color: Colors.green.shade800);
    _localLayers.ensureLayer(
      'pppsol',
      label: 'PPPSOL',
      color: Colors.blue.shade900,
    );
    _localLayers.ensureLayer('imu', label: 'IMU', color: Colors.cyan.shade800);
  }

  void _resetLocalLayers() {
    _timelineLayerId = null;
    for (final layer in _localLayers.layers.toList()) {
      _localLayers.removeLayer(layer.id);
    }
    _ensureLiveLayers();
    _truthLayerId = null;
    _syncTruthLayer();
  }

  @override
  void didUpdateWidget(covariant MobilePositioningPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.active && !oldWidget.active) {
      if (!_mapTilesActivated) {
        _mapTilesActivated = true;
      }
      final pending = _pendingMapCenter;
      if (pending != null) {
        _pendingMapCenter = null;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted && widget.active) {
            _mapController.move(pending, _mapController.camera.zoom);
          }
        });
      }
    } else if (!widget.active && oldWidget.active) {
      PaintingBinding.instance.imageCache.clear();
    }
  }

  void _moveMap(LatLng location) {
    if (widget.active) {
      _mapController.move(location, _mapController.camera.zoom);
    } else {
      _pendingMapCenter = location;
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _appInBackground = false;
      _mqtt.handleAppResumed();
      if (_mqttUiDirty && mounted) {
        _mqttUiDirty = false;
        _cachedMqttPolylines = null;
        _mqttGeometryRevision++;
        if (_mqttMode) {
          setState(() => _syncMqttSelection(move: _autoCenter));
        }
      }
    } else if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.hidden ||
        state == AppLifecycleState.detached) {
      _appInBackground = true;
      unawaited(_mqtt.handleAppPaused());
    }
  }

  @override
  void didChangeMetrics() {
    super.didChangeMetrics();
    _cameraGate.notifyCameraMoved();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _accuracySyncTimer?.cancel();
    _cameraGate.dispose();
    final tileProvider = _tileProvider;
    if (tileProvider != null) {
      unawaited(tileProvider.dispose());
    }
    _subscription?.cancel();
    _ggaSubscription?.cancel();
    _imuSubscription?.cancel();
    _visualization.removeListener(_handleVisualizationChanged);
    if (widget.visualization == null) _visualization.dispose();
    _bluetoothSubscription?.cancel();
    widget.bluetooth?.removeListener(_handleBluetoothConnection);
    _accuracy.removeListener(_handleAccuracyChanged);
    _localRevision.removeListener(_publishLocalPoints);
    if (widget.accuracy == null) _accuracy.dispose();
    _localLayers.dispose();
    _localRevision.dispose();
    _freeNativeHitBuffers();
    _mqtt.removeListener(_handleMqttUpdate);
    _mqtt.layers.removeListener(_handleMqttUpdate);
    if (widget.mqtt == null) _mqtt.dispose();
    _mapController.dispose();
    super.dispose();
  }

  void _handleBluetoothConnection() {
    final bluetooth = widget.bluetooth!;
    final previous = _bluetoothConnection;
    final connection = bluetooth.connection;
    if (!mounted || connection == previous) return;
    final isAutoReconnect =
        previous == GnssBleConnection.reconnecting &&
        _bluetoothSessionId == bluetooth.sessionId;
    setState(() {
      _bluetoothConnection = connection;
      if (connection == GnssBleConnection.connected && !isAutoReconnect) {
        _bluetoothSessionId = bluetooth.sessionId;
        _clearImportedVisualization();
        _points.clear();
        _invalidateLocalTrajectory();
        _cachedVisibleIndices = Int32List(0);
        _resetLocalLayers();
        _localRevision.value++;
        if (!_mqttMode) {
          _currentInfo = null;
          _currentImuInfo = null;
          _autoCenter = true;
        }
        _selectedIndex = null;
        _isImportMode = false;
      }
    });
  }

  int _getEffectiveImuStatus(ImuData data) => _effectiveImuStatus(data);

  void _syncTruthLayer() {
    final truth = _accuracy.truth;
    final id = truth == null ? null : 'truth:${truth.sourcePath}';
    if (_truthLayerId != null && _truthLayerId != id) {
      _localLayers.removeLayer(_truthLayerId!);
    }
    _truthLayerId = id;
    if (truth != null) {
      _localLayers.ensureLayer(
        id!,
        label: '真值',
        color: _truthColor,
        sourcePath: truth.sourcePath,
      );
    }
    if (!identical(_shownTruth, truth)) {
      _shownTruth = truth;
      final rawSamples = truth?.samples ?? const <TruthSample>[];
      final simplified = rawSamples.length > 4000
          ? _simplifyTruthSamples(rawSamples, toleranceMeters: 0.05)
          : rawSamples;
      _truthPoints = [
        for (final sample in simplified)
          CoordinateConverter.wgs84ToGcj02(sample.latitude, sample.longitude),
      ];
      _cachedTruthPolylines = _truthPoints.length >= 2
          ? [
              Polyline(
                points: _truthPoints,
                color: _truthColor,
                strokeWidth: 2,
                borderStrokeWidth: 0,
                pattern: StrokePattern.dashed(segments: [8, 6]),
              ),
            ]
          : const [];
    }
  }

  void _selectAccuracyPoint(PositionHistoryPoint? point) {
    if (_syncingAccuracy) return;
    _accuracyShownPoint = point;
    _syncingAccuracy = true;
    try {
      _accuracy.selectPoint(point);
    } finally {
      _syncingAccuracy = false;
    }
  }

  PositionHistoryPoint? _lastLocalSelectionPoint() {
    for (var i = _points.length - 1; i >= 0; i--) {
      final point = _points[i];
      if (_isLocalSelectionPoint(point)) return point;
    }
    return null;
  }

  void _flushAccuracyPoints() {
    _accuracySyncTimer?.cancel();
    _accuracySyncTimer = null;
    _accuracySyncPending = false;
    if (_isImporting || _syncingAccuracy) return;
    _syncingAccuracy = true;
    try {
      _accuracy.setPoints(_points);
    } finally {
      _syncingAccuracy = false;
    }
    if (!_mqttMode) {
      final index = _selectedIndex;
      _selectAccuracyPoint(
        index != null && index < _points.length
            ? _points[index]
            : _lastLocalSelectionPoint(),
      );
    }
  }

  void _scheduleAccuracySync() {
    _accuracySyncPending = true;
    if (_accuracySyncTimer?.isActive == true) return;
    _accuracySyncTimer = Timer(const Duration(milliseconds: 500), () {
      _accuracySyncTimer = null;
      if (!mounted || !_accuracySyncPending) return;
      _flushAccuracyPoints();
    });
  }

  void _publishLocalPoints() {
    if (_isImporting || _syncingAccuracy) return;
    // During high-rate live streaming without active truth/evaluation, coalesce
    // accuracy-controller copies so offstage AccuracyPage does not rebuild on
    // every incoming packet.
    if (!_isImportMode &&
        _points.length > 64 &&
        _accuracy.truth == null &&
        _accuracy.evaluation == null) {
      _scheduleAccuracySync();
      return;
    }
    _flushAccuracyPoints();
  }

  void _handleAccuracyChanged() {
    if (!mounted || _syncingAccuracy) return;
    _syncingAccuracy = true;
    try {
      setState(() {
        _syncTruthLayer();
        final point = _accuracy.selectedPoint;
        final locateRequested =
            _shownLocateRevision != _accuracy.locateRevision;
        if (point != null &&
            (!identical(point, _accuracyShownPoint) || locateRequested) &&
            !_isImporting) {
          final index = _indexOfPoint(point);
          if (index >= 0) {
            _mqttMode = false;
            _localLayers.setVisible(point.layerId, true);
            _selectedIndex = index;
            _timelineLayerId = point.layerId;
            _autoCenter = false;
            _currentInfo = point.posInfo;
            _currentImuInfo = point.imuData;
            _mapController.move(point.location, _mapController.camera.zoom);
          }
        }
        _accuracyShownPoint = point;
        _shownLocateRevision = _accuracy.locateRevision;
      });
    } finally {
      _syncingAccuracy = false;
    }
  }

  void _showAccuracy() {
    _flushAccuracyPoints();
    if (widget.onShowAccuracy != null) {
      widget.onShowAccuracy!();
    } else {
      Navigator.of(context).push(
        MaterialPageRoute<void>(
          builder: (context) => AccuracyPage(
            controller: _accuracy,
            mobileLayout: widget.mobileLayout,
            onShowPositioning: () => Navigator.of(context).pop(),
          ),
        ),
      );
    }
  }

  void _handleVisualizationChanged() {
    if (mounted) setState(() {});
  }

  void _clearImportedVisualization() {
    for (final path in _visualizationPaths) {
      _visualization.remove(path);
    }
    _visualizationPaths.clear();
  }

  List<ImuFileDataset> get _importedNavigationFiles => _visualization.datasets
      .where(
        (dataset) =>
            _visualizationPaths.contains(dataset.sourcePath) &&
            (dataset.series[ImuFileVector.attitude]!.isNotEmpty ||
                dataset.series[ImuFileVector.velocity]!.isNotEmpty),
      )
      .toList(growable: false);

  void _showVisualization() {
    final datasets = _importedNavigationFiles;
    if (datasets.isEmpty) return;
    final selectedPoint = _selectedIndex == null
        ? _points.where(_isLocalSelectionPoint).lastOrNull
        : _points[_selectedIndex!];
    final path = datasets
        .where((dataset) => dataset.sourcePath == selectedPoint?.sourcePath)
        .firstOrNull
        ?.sourcePath;
    _visualization.select(path ?? datasets.last.sourcePath);
    if (widget.onShowVisualization != null) {
      widget.onShowVisualization!();
    } else {
      Navigator.of(context).push(
        MaterialPageRoute<void>(
          builder: (context) => ImuVisualizationPage(
            dataStream: const Stream<ImuData>.empty(),
            sourceLabel: '离线文件',
            emptyMessage: '导入离线 IMU 文件以查看姿态与速度时序。',
            onOpenDrawer: () => Navigator.of(context).pop(),
            files: _visualization,
          ),
        ),
      );
    }
  }

  void _selectNearestMapPoint(LatLng location) {
    if (_mqttMode || _isImporting || _points.isEmpty) return;
    final camera = _mapController.camera;
    final tap = camera.projectAtZoom(location);
    final topLeft = camera.unprojectAtZoom(tap + const Offset(-26, -26));
    final bottomRight = camera.unprojectAtZoom(tap + const Offset(26, 26));
    final minLat = min(topLeft.latitude, bottomRight.latitude);
    final maxLat = max(topLeft.latitude, bottomRight.latitude);
    final filterLon = topLeft.longitude <= bottomRight.longitude;
    final minLon = topLeft.longitude;
    final maxLon = bottomRight.longitude;
    if (camera.crs is Epsg3857) {
      _ensureNativeHitBuffers();
      final nearest = RtkCoreBindings.instance.findNearestMapPoint(
        _nativeHitLat,
        _nativeHitLon,
        _nativeHitVis,
        _points.length,
        camera.zoom,
        tap.dx,
        tap.dy,
        minLat,
        maxLat,
        filterLon ? 1 : 0,
        minLon,
        maxLon,
        24.0,
      );
      if (nearest >= 0) _updateToSelectedEpoch(nearest);
      return;
    }
    var nearestDistance = 24.0 * 24.0;
    int? nearest;
    for (var index = 0; index < _points.length; index++) {
      final point = _points[index];
      final loc = point.location;
      if (loc.latitude < minLat || loc.latitude > maxLat) continue;
      if (filterLon && (loc.longitude < minLon || loc.longitude > maxLon)) {
        continue;
      }
      if (!_isLocalPointVisible(point)) continue;
      final delta = camera.projectAtZoom(loc) - tap;
      if (delta.distanceSquared < nearestDistance) {
        nearestDistance = delta.distanceSquared;
        nearest = index;
      }
    }
    if (nearest != null) _updateToSelectedEpoch(nearest);
  }

  Widget _accuracySummary() {
    final error = _accuracy.selectedError;
    final calibration = _accuracy.evaluation?.layers
        .where((layer) => layer.layerId == _accuracy.selectedPoint?.layerId)
        .firstOrNull
        ?.calibration;
    final corrected =
        _accuracy.options.calibrate && (calibration?.positionCount ?? 0) > 0;
    final value =
        (corrected ? error?.correctedPosition : error?.rawPosition)?.horizontal;
    final colors = Theme.of(context).colorScheme;
    final largeText = MediaQuery.textScalerOf(context).scale(14) > 22;
    final summary = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Wrap(
          spacing: 8,
          runSpacing: 4,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            Text(
              error == null ? '未匹配真值' : '水平误差',
              style: Theme.of(
                context,
              ).textTheme.labelMedium?.copyWith(color: colors.onSurfaceVariant),
            ),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
              decoration: BoxDecoration(
                color: corrected
                    ? colors.primaryContainer
                    : colors.surfaceContainerHighest,
                borderRadius: BorderRadius.circular(6),
              ),
              child: Text(
                corrected ? '已修正' : '原始',
                style: Theme.of(context).textTheme.labelSmall?.copyWith(
                  color: corrected
                      ? colors.onPrimaryContainer
                      : colors.onSurfaceVariant,
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: 2),
        FittedBox(
          fit: BoxFit.scaleDown,
          alignment: Alignment.centerLeft,
          child: Text.rich(
            TextSpan(
              children: [
                TextSpan(
                  text: value?.toStringAsFixed(3) ?? '—',
                  style: const TextStyle(
                    fontSize: 25,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                TextSpan(
                  text: value == null ? '' : ' m',
                  style: TextStyle(
                    fontSize: 14,
                    color: colors.onSurfaceVariant,
                  ),
                ),
              ],
            ),
            key: const ValueKey('map-error-primary-value'),
          ),
        ),
      ],
    );
    final actions = Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        IconButton(
          key: const ValueKey('map-error-details-action'),
          tooltip: '查看逐点误差',
          onPressed: _showAccuracyDetails,
          icon: const Icon(Icons.more_horiz),
          constraints: const BoxConstraints(minWidth: 48, minHeight: 48),
        ),
        IconButton(
          tooltip: '查看误差时序',
          onPressed: _showAccuracy,
          icon: const Icon(Icons.show_chart),
          constraints: const BoxConstraints(minWidth: 48, minHeight: 48),
        ),
      ],
    );
    return Material(
      key: const ValueKey('map-epoch-error'),
      color: colors.surface.withValues(alpha: .97),
      elevation: 5,
      shadowColor: colors.shadow.withValues(alpha: .14),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(16),
        side: BorderSide(color: colors.outlineVariant.withValues(alpha: .7)),
      ),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 10, 6, 10),
        child: largeText
            ? Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  summary,
                  Align(alignment: Alignment.centerRight, child: actions),
                ],
              )
            : Row(
                children: [
                  Expanded(child: summary),
                  const SizedBox(width: 12),
                  actions,
                ],
              ),
      ),
    );
  }

  void _showAccuracyDetails() {
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      showDragHandle: true,
      constraints: BoxConstraints(
        maxWidth: 520,
        maxHeight: MediaQuery.sizeOf(context).height * .85,
      ),
      builder: (sheetContext) => AnimatedBuilder(
        animation: _accuracy,
        builder: (context, _) {
          final error = _accuracy.selectedError;
          final point = _accuracy.selectedPoint;
          final imu = point?.imuData;
          final unmatchedReason = point == null
              ? null
              : _accuracy.evaluation?.unmatchedPointReasons[_indexOfAccuracyPoint(
                    point,
                  )];
          final calibration = _accuracy.evaluation?.layers
              .where(
                (layer) => layer.layerId == _accuracy.selectedPoint?.layerId,
              )
              .firstOrNull
              ?.calibration;
          final corrected =
              _accuracy.options.calibrate && calibration?.applied == true;
          return SingleChildScrollView(
            key: const ValueKey('map-error-details'),
            padding: const EdgeInsets.fromLTRB(20, 0, 20, 24),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        '逐点误差',
                        style: Theme.of(context).textTheme.titleLarge,
                      ),
                    ),
                    IconButton(
                      tooltip: '关闭误差详情',
                      onPressed: () => Navigator.pop(sheetContext),
                      icon: const Icon(Icons.close),
                    ),
                  ],
                ),
                if (error == null)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 20),
                    child: Text(unmatchedReason ?? '该历元未匹配到有效真值'),
                  )
                else ...[
                  Text(
                    'UTC ${error.utcTime.toIso8601String()}',
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                      color: Theme.of(context).colorScheme.onSurfaceVariant,
                    ),
                  ),
                  const SizedBox(height: 16),
                  _accuracyDetailMetric(
                    '位置',
                    corrected ? error.correctedPosition : error.rawPosition,
                    'm',
                    const ['E', 'N', 'U'],
                  ),
                  _accuracyDetailMetric(
                    '速度',
                    corrected ? error.correctedVelocity : error.rawVelocity,
                    'm/s',
                    const ['E', 'N', 'U'],
                  ),
                  _accuracyDetailMetric(
                    '姿态',
                    corrected ? error.correctedAttitude : error.rawAttitude,
                    '°',
                    const ['Roll', 'Pitch', 'Heading'],
                  ),
                ],
                if (imu != null && !imu.headingReady)
                  Padding(
                    padding: const EdgeInsets.only(top: 8),
                    child: Text(
                      imu.horizontalAttitudeReady ? '水平姿态已就绪，航向对准中。' : '姿态对准中。',
                    ),
                  ),
                if (_accuracy.options.calibrate &&
                    calibration?.unavailableReason != null)
                  Padding(
                    padding: const EdgeInsets.only(top: 12),
                    child: Text(
                      calibration!.unavailableReason!,
                      style: Theme.of(context).textTheme.bodySmall,
                    ),
                  ),
                const SizedBox(height: 20),
                FilledButton.icon(
                  onPressed: () {
                    Navigator.pop(sheetContext);
                    _showAccuracy();
                  },
                  icon: const Icon(Icons.show_chart),
                  label: const Text('查看误差时序'),
                ),
              ],
            ),
          );
        },
      ),
    );
  }

  Widget _accuracyDetailMetric(
    String label,
    ErrorVector values,
    String unit,
    List<String> axes,
  ) {
    final colors = Theme.of(context).colorScheme;
    final components = [values.x, values.y, values.z];
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: colors.surfaceContainerLow,
          borderRadius: BorderRadius.circular(12),
        ),
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                '$label · $unit',
                style: Theme.of(context).textTheme.labelLarge,
              ),
              const SizedBox(height: 8),
              Wrap(
                spacing: 24,
                runSpacing: 10,
                children: [
                  for (var axis = 0; axis < axes.length; axis++)
                    Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          axes[axis],
                          style: Theme.of(context).textTheme.bodySmall
                              ?.copyWith(color: colors.onSurfaceVariant),
                        ),
                        Text(
                          components[axis]?.toStringAsFixed(3) ?? '—',
                          style: Theme.of(context).textTheme.titleMedium,
                        ),
                      ],
                    ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  void _handleImuData(ImuData data) {
    if (_isImportMode || _isImporting) return;
    if (data.utcYear != null && data.utcYear! > 2000 && data.isUtcWholeSecond) {
      if (data.lat != null &&
          data.lon != null &&
          data.lat! != 0 &&
          data.lon! != 0) {
        final gcj02Pos = CoordinateConverter.wgs84ToGcj02(data.lat!, data.lon!);

        final int status = _getEffectiveImuStatus(data);
        final point = PositionHistoryPoint.fromImu(
          imuData: data,
          status: status,
          gcjLat: gcj02Pos.latitude,
          gcjLon: gcj02Pos.longitude,
          utcDateTime: imuUtcDateTime(data),
        );

        setState(() {
          if (!_mqttMode &&
              _selectedIndex == null &&
              _localLayers.isVisible('imu')) {
            _currentImuInfo = data;
            _currentInfo = null;
          }
          _appendLocalPoint(point);
        });

        if (!_mqttMode &&
            _localLayers.isVisible('imu') &&
            _autoCenter &&
            _selectedIndex == null) {
          _moveMap(gcj02Pos);
        }
      }
    }
  }

  void _handleLine(String line) {
    if (_isImportMode || _isImporting) return;
    var point = _parseNmeaLine(line);
    if (point == null) return;

    setState(() {
      if (!_mqttMode && _isLocalPointVisible(point) && _selectedIndex == null) {
        if (!point.isImu) {
          _currentInfo = point.posInfo;
          _currentImuInfo = null;
        }
      }
      _appendLocalPoint(point);
    });

    if (!_mqttMode &&
        _isLocalPointVisible(point) &&
        _autoCenter &&
        _selectedIndex == null) {
      _moveMap(point.location);
    }
  }

  int _indexOfPoint(PositionHistoryPoint point) {
    final err = _accuracy.errorForPoint(point);
    if (err != null) {
      final idx = err.pointIndex;
      if (idx >= 0 && idx < _points.length && identical(_points[idx], point)) {
        return idx;
      }
    }
    final sel = _selectedIndex;
    if (sel != null &&
        sel >= 0 &&
        sel < _points.length &&
        identical(_points[sel], point)) {
      return sel;
    }
    return _points.indexOf(point);
  }

  int _indexOfAccuracyPoint(PositionHistoryPoint point) {
    final err = _accuracy.errorForPoint(point);
    final accPoints = _accuracy.points;
    if (err != null) {
      final idx = err.pointIndex;
      if (idx >= 0 &&
          idx < accPoints.length &&
          identical(accPoints[idx], point)) {
        return idx;
      }
    }
    return accPoints.indexOf(point);
  }

  void _invalidateLocalTrajectory() {
    _visibleTrajectoryDirty = true;
    _localGeometryToken = Object();
    _localGeometryRevision++;
    _lastLiveAppended = null;
    _lastLiveRemoved = false;
  }

  void _appendLocalPoint(PositionHistoryPoint point) {
    _points.add(point);
    final newIndex = _points.length - 1;
    final visible = _isLocalPointVisible(point);
    PositionHistoryPoint? removed;
    if (_points.length > 5000) {
      removed = _points.removeAt(0);
      if (_selectedIndex != null) {
        _selectedIndex = _selectedIndex! > 0 ? _selectedIndex! - 1 : null;
        if (_selectedIndex == null && !_mqttMode) _syncLocalSelection();
      }
    }
    _lastLiveAppended = point;
    _lastLiveRemoved = removed != null;
    if (removed != null) {
      if (!_visibleTrajectoryDirty &&
          _visibleTrajectoryIndices == null &&
          visible) {
        _localDroppedPrefix++;
        _localGeometryRevision++;
      } else {
        _invalidateLocalTrajectory();
      }
    } else if (!_visibleTrajectoryDirty) {
      if (_visibleTrajectoryIndices == null) {
        if (visible) {
          _visibleTrajectoryCount = _points.length;
          _localGeometryRevision++;
        } else {
          _invalidateLocalTrajectory();
        }
      } else if (visible) {
        _appendVisibleTrajectoryIndex(newIndex);
        _localGeometryRevision++;
      }
    }
    _localRevision.value++;
  }

  void _appendVisibleTrajectoryIndex(int pointIndex) {
    final current = _visibleTrajectoryIndices!;
    if (_visibleTrajectoryCount >= current.length) {
      final grown = current.length < 65536
          ? max(256, current.length * 2)
          : current.length + (current.length >> 1);
      final next = Int32List(grown)..setRange(0, _visibleTrajectoryCount, current);
      _visibleTrajectoryIndices = next;
    }
    _visibleTrajectoryIndices![_visibleTrajectoryCount++] = pointIndex;
  }

  void _syncVisibleTrajectory() {
    if (!_visibleTrajectoryDirty) return;
    _visibleTrajectoryDirty = false;
    final total = _points.length;
    if (total == 0) {
      _visibleTrajectoryIndices = null;
      _visibleTrajectoryCount = 0;
      return;
    }
    Int32List? indices;
    var count = 0;
    for (var i = 0; i < total; i++) {
      if (_isLocalPointVisible(_points[i])) {
        if (indices != null) {
          if (count >= indices.length) {
            final grown = indices.length < 65536
                ? max(256, indices.length * 2)
                : indices.length + (indices.length >> 1);
            indices = Int32List(grown)..setRange(0, count, indices);
          }
          indices[count++] = i;
        } else {
          count++;
        }
      } else if (indices == null) {
        indices = Int32List(max(256, total - (i - count)));
        for (var j = 0; j < count; j++) {
          indices[j] = j;
        }
      }
    }
    _visibleTrajectoryIndices = indices;
    _visibleTrajectoryCount = count;
  }

  PositionHistoryPoint? _parseNmeaLine(String line) => parsePositionLine(line);

  bool _isLocalPointVisible(PositionHistoryPoint point) =>
      _localLayers.isVisible(point.layerId);

  bool _isLocalSelectionPoint(PositionHistoryPoint point) =>
      _isLocalPointVisible(point) &&
      (!_isImportMode || point.layerId == _timelineLayerId);

  void _syncTimelineLayer() {
    if (!_isImportMode) {
      _timelineLayerId = null;
      return;
    }
    if (_points.any(
      (point) =>
          point.layerId == _timelineLayerId && _isLocalPointVisible(point),
    )) {
      return;
    }
    _timelineLayerId = _points.where(_isLocalPointVisible).firstOrNull?.layerId;
  }

  void _syncLocalSelection({bool move = false}) {
    _syncTimelineLayer();
    PositionHistoryPoint? selected;
    for (final point in _points.reversed) {
      if (_isLocalSelectionPoint(point)) {
        selected = point;
        break;
      }
    }
    _currentInfo = selected?.posInfo;
    _currentImuInfo = selected?.imuData;
    _selectAccuracyPoint(selected);
    if (move && selected != null) {
      _moveMap(selected.location);
    }
  }

  void _handleLocalLayers() {
    _localLayersRevision++;
    _invalidateLocalTrajectory();
    if (!mounted || _mqttMode || _syncingAccuracy) return;
    setState(() {
      _syncTimelineLayer();
      final index = _selectedIndex;
      if (index != null &&
          index < _points.length &&
          _isLocalSelectionPoint(_points[index])) {
        return;
      }
      _selectedIndex = null;
      _syncLocalSelection();
    });
  }

  void _syncMqttSelection({bool move = false}) {
    if (_mqttDeviceId == null ||
        !_mqtt.layers.isVisible(_mqttDeviceId!) ||
        _mqtt.tracks[_mqttDeviceId]?.latest == null) {
      _mqttDeviceId = null;
      for (final layer in _mqtt.layers.layers) {
        if (layer.visible && _mqtt.tracks[layer.id]?.latest != null) {
          _mqttDeviceId = layer.id;
          break;
        }
      }
    }
    final fix = _mqtt.tracks[_mqttDeviceId]?.latest;
    final changed = !identical(fix, _mqttShownFix);
    _mqttShownFix = fix;
    _currentInfo = fix?.position.posInfo;
    _currentImuInfo = null;
    if (fix != null && (move || (_autoCenter && changed))) {
      _moveMap(fix.position.location);
    }
  }

  void _handleMqttUpdate() {
    _cachedMqttPolylines = null;
    _mqttGeometryRevision++;
    if (!mounted) return;
    if (_appInBackground) {
      _mqttUiDirty = true;
      return;
    }
    if (!_mqttMode) return;
    setState(() => _syncMqttSelection());
  }

  void _setMqttMode(bool value) {
    setState(() {
      _mqttMode = value;
      _selectedIndex = null;
      if (value) {
        _syncMqttSelection(move: true);
      } else {
        _mqttShownFix = null;
        _syncLocalSelection(move: true);
      }
    });
  }

  void _locateMqttDevice(String id) {
    _mqtt.layers.setVisible(id, true);
    setState(() {
      _mqttDeviceId = id;
      _syncMqttSelection(move: true);
    });
  }

  void _showMqttSettings() {
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      showDragHandle: true,
      constraints: BoxConstraints(
        maxWidth: 560,
        maxHeight: MediaQuery.sizeOf(context).height * .9,
      ),
      builder: (_) => MqttConnectionPanel(
        service: _mqtt,
        onReceive: () => _setMqttMode(true),
        onOpenLogs: _showMqttLogs,
      ),
    );
  }

  void _showMqttLogs() {
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      showDragHandle: true,
      constraints: const BoxConstraints(maxWidth: 600),
      builder: (context) => SizedBox(
        height: MediaQuery.sizeOf(context).height * .75,
        child: MqttArchivePanel(archive: _mqtt.archive),
      ),
    );
  }

  void _removeFile(String sourcePath) {
    if (_isImporting) return;
    final reviewing = _selectedIndex != null;
    final selectedBefore = reviewing
        ? _points[_selectedIndex!]
        : _points.where(_isLocalSelectionPoint).lastOrNull;
    PositionHistoryPoint? selected;
    _syncingAccuracy = true;
    try {
      setState(() {
        if (_visualizationPaths.remove(sourcePath)) {
          _visualization.remove(sourcePath);
        }
        _points.removeWhere((point) => point.sourcePath == sourcePath);
        _invalidateLocalTrajectory();
        for (final layer in _localLayers.layers.toList()) {
          if (layer.sourcePath == sourcePath) {
            _localLayers.removeLayer(layer.id);
          }
        }
        _accuracy.removeSource(sourcePath);
        _syncTruthLayer();
        if (!_points.any((point) => point.sourcePath != null) &&
            _visualizationPaths.isEmpty) {
          _isImportMode = false;
          _ensureLiveLayers();
        }
        _syncTimelineLayer();
        selected =
            selectedBefore != null &&
                _points.contains(selectedBefore) &&
                _isLocalSelectionPoint(selectedBefore)
            ? selectedBefore
            : _points.where(_isLocalSelectionPoint).lastOrNull;
        _selectedIndex = reviewing && selected != null
            ? _points.indexOf(selected!)
            : null;
        _currentInfo = selected?.posInfo;
        _currentImuInfo = selected?.imuData;
        _localRevision.value++;
      });
    } finally {
      _syncingAccuracy = false;
    }
    _selectAccuracyPoint(selected);
    if (selected != null && !identical(selected, selectedBefore)) {
      _mapController.move(selected!.location, _mapController.camera.zoom);
    }
  }

  void _showLayers() {
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      showDragHandle: true,
      constraints: BoxConstraints(
        maxWidth: 560,
        maxHeight: MediaQuery.sizeOf(context).height * .8,
      ),
      builder: (context) => AnimatedBuilder(
        animation: Listenable.merge([
          _mqtt,
          _mqtt.layers,
          _localLayers,
          _localRevision,
        ]),
        builder: (context, _) => SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  const Icon(Icons.layers_outlined),
                  const SizedBox(width: 8),
                  const Expanded(
                    child: Text(
                      '图层管理',
                      style: TextStyle(
                        fontSize: 18,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                  IconButton(
                    tooltip: '关闭图层管理',
                    onPressed: () => Navigator.pop(context),
                    icon: const Icon(Icons.close),
                  ),
                ],
              ),
              Text(
                _mqttMode
                    ? 'MQTT · 按设备配色'
                    : _isImportMode
                    ? '文件轨迹 · 按来源路径分组，按定位状态配色'
                    : '本地轨迹 · 按定位状态配色',
              ),
              const Text('取消勾选仅隐藏轨迹，数据仍会保留。'),
              MapLayerPanel(
                controller: _mqttMode ? _mqtt.layers : _localLayers,
                onRemoveFile: _mqttMode ? null : _removeFile,
                pointCounts: _mqttMode
                    ? {
                        for (final entry in _mqtt.tracks.entries)
                          entry.key: entry.value.length,
                      }
                    : _layerPointCounts(),
                selectedId: _mqttMode ? _mqttDeviceId : null,
                onLocate: _mqttMode
                    ? (id) {
                        _locateMqttDevice(id);
                        Navigator.pop(context);
                      }
                    : null,
                emptyMessage: _mqttMode
                    ? '等待 MQTT 数据'
                    : '所选文件中没有可显示的轨迹。',
              ),
            ],
          ),
        ),
      ),
    );
  }

  void _appendImportedTrajectoryRange(int startIndex, int endIndex) {
    if (startIndex >= endIndex) return;
    if (_visibleTrajectoryDirty) return;
    if (_visibleTrajectoryIndices == null) {
      for (var i = startIndex; i < endIndex; i++) {
        if (!_isLocalPointVisible(_points[i])) {
          _invalidateLocalTrajectory();
          return;
        }
      }
      _visibleTrajectoryCount = endIndex;
      _localGeometryRevision++;
      return;
    }
    var added = false;
    for (var i = startIndex; i < endIndex; i++) {
      if (_isLocalPointVisible(_points[i])) {
        _appendVisibleTrajectoryIndex(i);
        added = true;
      }
    }
    if (added) {
      _localGeometryRevision++;
    }
  }

  static Color _statusColor(int status, bool isImu, {PointType? pointType}) {
    if (pointType == PointType.gga) {
      switch (status) {
        case 1:
          return Colors.red.shade700;
        case 2:
          return Colors.purple.shade600;
        case 4:
          return Colors.green.shade800;
        case 5:
          return Colors.deepOrange.shade700;
        case 6:
          return Colors.blue.shade700;
        default:
          return Colors.grey.shade600;
      }
    }
    if (isImu) {
      switch (status) {
        case 1:
          return Colors.pink.shade700;
        case 2:
          return Colors.deepPurpleAccent.shade200;
        case 4:
          return Colors.cyan.shade800;
        case 5:
          return Colors.amber.shade900;
        case 6:
          return Colors.lightBlueAccent.shade400;
        default:
          return Colors.blueGrey.shade500;
      }
    }
    switch (status) {
      case 2:
        return Colors.grey.shade900;
      case 3:
        return Colors.yellowAccent.shade700;
      case 4:
        return Colors.blue.shade900;
      case 5:
        return Colors.greenAccent.shade400;
      default:
        return Colors.grey.shade600;
    }
  }

  static List<TrajectoryStyleSpec> _buildStyleTable(int detailLevel) {
    final sizeScale = switch (detailLevel) {
      0 => 0.4,
      1 => 0.65,
      _ => 1.0,
    };
    final fillOpacity = switch (detailLevel) {
      0 => 0.55,
      1 => 0.72,
      _ => 0.88,
    };
    final showOutline = detailLevel == 2;
    final borderColor = showOutline ? Colors.white : Colors.transparent;
    final strokeWidth = showOutline ? 0.5 : 0.0;

    TrajectoryStyleSpec spec(
      PointType type,
      int status, {
      required bool isImu,
    }) {
      final shape = switch (type) {
        PointType.gga => TrajectoryShape.circle,
        PointType.imu => TrajectoryShape.square,
        PointType.pppsol => TrajectoryShape.cross,
      };
      final baseSize = switch (type) {
        PointType.gga => 6.0,
        PointType.imu => 5.0,
        PointType.pppsol => 7.0,
      };
      return (
        shape: shape,
        size: baseSize * sizeScale,
        color: _statusColor(status, isImu, pointType: type),
        borderColor: borderColor,
        strokeWidth: strokeWidth,
        fillOpacity: fillOpacity,
      );
    }

    // 0..5: GGA (default, 1, 2, 4, 5, 6)
    // 6..11: IMU (default, 1, 2, 4, 5, 6)
    // 12..16: PPPSOL (default, 2, 3, 4, 5)
    // 17..21: IMU with isImu=false fallback (rare manual construction)
    return [
      spec(PointType.gga, 0, isImu: false),
      spec(PointType.gga, 1, isImu: false),
      spec(PointType.gga, 2, isImu: false),
      spec(PointType.gga, 4, isImu: false),
      spec(PointType.gga, 5, isImu: false),
      spec(PointType.gga, 6, isImu: false),
      spec(PointType.imu, 0, isImu: true),
      spec(PointType.imu, 1, isImu: true),
      spec(PointType.imu, 2, isImu: true),
      spec(PointType.imu, 4, isImu: true),
      spec(PointType.imu, 5, isImu: true),
      spec(PointType.imu, 6, isImu: true),
      spec(PointType.pppsol, 0, isImu: false),
      spec(PointType.pppsol, 2, isImu: false),
      spec(PointType.pppsol, 3, isImu: false),
      spec(PointType.pppsol, 4, isImu: false),
      spec(PointType.pppsol, 5, isImu: false),
      spec(PointType.pppsol, 0, isImu: true),
      spec(PointType.pppsol, 1, isImu: true),
      spec(PointType.pppsol, 2, isImu: true),
      spec(PointType.pppsol, 4, isImu: true),
      spec(PointType.pppsol, 5, isImu: true),
    ];
  }

  static int _styleIndexForPoint(PositionHistoryPoint point) {
    final status = point.status;
    switch (point.type) {
      case PointType.gga:
        return switch (status) {
          1 => 1,
          2 => 2,
          4 => 3,
          5 => 4,
          6 => 5,
          _ => 0,
        };
      case PointType.imu:
        return switch (status) {
          1 => 7,
          2 => 8,
          4 => 9,
          5 => 10,
          6 => 11,
          _ => 6,
        };
      case PointType.pppsol:
        if (point.isImu) {
          return switch (status) {
            1 => 18,
            2 => 19,
            4 => 20,
            5 => 21,
            _ => 17,
          };
        }
        return switch (status) {
          2 => 13,
          3 => 14,
          4 => 15,
          5 => 16,
          _ => 12,
        };
    }
  }

  Color _getColorForStatus(int status, bool isImu, {PointType? pointType}) =>
      _statusColor(status, isImu, pointType: pointType);

  void _handleMapPositionChanged(MapCamera camera, bool hasGesture) {
    _cameraGate.notifyCameraMoved(
      idleDelay: hasGesture
          ? const Duration(milliseconds: 140)
          : const Duration(milliseconds: 60),
    );
    final nextLevel = camera.zoom < 14
        ? 0
        : camera.zoom < 17
        ? 1
        : 2;
    if (nextLevel == _trajectoryDetailLevel) return;
    setState(() {
      _trajectoryDetailLevel = nextLevel;
      _localStyleRevision++;
      _mqttStyleRevision++;
    });
  }

  Map<String, int> _layerPointCounts() {
    if (_cachedLayerCountsRevision != _localRevision.value) {
      final counts = <String, int>{};
      for (var i = 0; i < _points.length; i++) {
        final id = _points[i].layerId;
        counts[id] = (counts[id] ?? 0) + 1;
      }
      _cachedLayerPointCounts = counts;
      _cachedLayerCountsRevision = _localRevision.value;
    }
    final truthId = _truthLayerId;
    if (truthId == null) return _cachedLayerPointCounts;
    return {
      ..._cachedLayerPointCounts,
      truthId: _accuracy.truth?.samples.length ?? 0,
    };
  }

  List<TrajectoryStyleSpec> get _activeStyleTable {
    if (_styleTableLevel != _trajectoryDetailLevel) {
      _styleTableLevel = _trajectoryDetailLevel;
      final next = _buildStyleTable(_trajectoryDetailLevel);
      _styleTable.setRange(0, next.length, next);
    }
    return _styleTable;
  }

  List<TrajectoryPoint> get _localTrajectory {
    _syncVisibleTrajectory();
    return _localTrajectoryView;
  }

  List<Polyline> get _mqttPolylines {
    final cached = _cachedMqttPolylines;
    if (cached != null) return cached;
    final activeIds = <String>{};
    final result = <Polyline>[];
    for (final entry in _mqtt.tracks.entries) {
      final id = entry.key;
      final track = entry.value;
      if (!_mqtt.layers.isVisible(id) || track.length <= 1) continue;
      activeIds.add(id);
      final color = _mqtt.layers[id]!.color;
      final prev = _mqttPolylineCache[id];
      if (prev != null &&
          prev.length == track.length &&
          identical(prev.latest, track.latest) &&
          prev.color == color) {
        result.add(prev.polyline);
      } else {
        final polyline = Polyline(
          points: track.points
              .map((fix) => fix.position.location)
              .toList(growable: false),
          color: color,
          strokeWidth: 2,
        );
        _mqttPolylineCache[id] = (
          length: track.length,
          latest: track.latest,
          color: color,
          polyline: polyline,
        );
        result.add(polyline);
      }
    }
    _mqttPolylineCache.removeWhere((key, _) => !activeIds.contains(key));
    return _cachedMqttPolylines = result;
  }

  List<TrajectoryPoint> get _mqttTrajectory {
    _mqttTrajectoryView.sync();
    return _mqttTrajectoryView;
  }

  void _ensureVisibleIndices() {
    if (_visibleIndicesRevision == _localRevision.value &&
        _visibleIndicesImportMode == _isImportMode &&
        _visibleIndicesTimelineLayerId == _timelineLayerId &&
        _localLayersRevision == _cachedLocalLayersVersion) {
      return;
    }
    final appended = _lastLiveAppended;
    final removed = _lastLiveRemoved;
    _lastLiveAppended = null;
    _lastLiveRemoved = false;

    // Fast path for live mode single-point append or ring-buffer shift.
    if (!_isImportMode &&
        _localLayersRevision == _cachedLocalLayersVersion &&
        _visibleIndicesImportMode == _isImportMode &&
        _localRevision.value == _visibleIndicesRevision + 1 &&
        appended != null) {
      final appVisible = _isLocalPointVisible(appended);
      if (removed && _liveVisibleCount == _points.length && appVisible) {
        _visibleIndicesRevision = _localRevision.value;
        return;
      }
      if (!removed && appVisible && _liveVisibleCount == _points.length - 1) {
        final newIdx = _points.length - 1;
        if (_liveVisibleCount >= _liveVisibleStorage.length) {
          final next = Int32List(max(256, _liveVisibleStorage.length * 2))
            ..setRange(0, _liveVisibleCount, _liveVisibleStorage);
          _liveVisibleStorage = next;
        }
        _liveVisibleStorage[_liveVisibleCount++] = newIdx;
        _cachedVisibleIndices = Int32List.sublistView(
          _liveVisibleStorage,
          0,
          _liveVisibleCount,
        );
        if (!_cachedTimelineLayerIds.contains(appended.layerId)) {
          _cachedTimelineLayerIds = {..._cachedTimelineLayerIds, appended.layerId};
        }
        _visibleIndicesRevision = _localRevision.value;
        return;
      }
    }

    final layerIds = <String>{};
    var count = 0;
    for (var i = 0; i < _points.length; i++) {
      final id = _points[i].layerId;
      if (!_localLayers.isVisible(id)) continue;
      layerIds.add(id);
      if (!_isImportMode || id == _timelineLayerId) count++;
    }
    final indices = count == 0 ? Int32List(0) : Int32List(count);
    if (count > 0) {
      var cursor = 0;
      for (var i = 0; i < _points.length; i++) {
        final id = _points[i].layerId;
        if (!_localLayers.isVisible(id)) continue;
        if (!_isImportMode || id == _timelineLayerId) indices[cursor++] = i;
      }
    }
    _cachedTimelineLayerIds = layerIds;
    _liveVisibleStorage = indices;
    _liveVisibleCount = count;
    _cachedVisibleIndices = indices;
    _visibleIndicesRevision = _localRevision.value;
    _visibleIndicesImportMode = _isImportMode;
    _visibleIndicesTimelineLayerId = _timelineLayerId;
    _cachedLocalLayersVersion = _localLayersRevision;
  }

  int _cachedLocalLayersVersion = -1;
  Pointer<Double> _nativeHitLat = nullptr;
  Pointer<Double> _nativeHitLon = nullptr;
  Pointer<Uint8> _nativeHitVis = nullptr;
  int _nativeHitCap = 0;
  int _nativeHitRev = -1;
  int _nativeHitLayersRev = -1;

  void _freeNativeHitBuffers() {
    if (_nativeHitLat != nullptr) {
      RtkNativeMemory.free(_nativeHitLat);
      _nativeHitLat = nullptr;
    }
    if (_nativeHitLon != nullptr) {
      RtkNativeMemory.free(_nativeHitLon);
      _nativeHitLon = nullptr;
    }
    if (_nativeHitVis != nullptr) {
      RtkNativeMemory.free(_nativeHitVis);
      _nativeHitVis = nullptr;
    }
    _nativeHitCap = 0;
    _nativeHitRev = -1;
    _nativeHitLayersRev = -1;
  }

  void _ensureNativeHitBuffers() {
    final n = _points.length;
    if (_nativeHitRev == _localRevision.value &&
        _nativeHitLayersRev == _localLayersRevision &&
        n <= _nativeHitCap) {
      return;
    }
    if (n > _nativeHitCap) {
      _freeNativeHitBuffers();
      final cap = max(256, n);
      _nativeHitLat = RtkNativeMemory.alloc<Double>(cap * 8);
      _nativeHitLon = RtkNativeMemory.alloc<Double>(cap * 8);
      _nativeHitVis = RtkNativeMemory.alloc<Uint8>(cap);
      _nativeHitCap = cap;
    }
    final lats = _nativeHitLat.asTypedList(n);
    final lons = _nativeHitLon.asTypedList(n);
    final vis = _nativeHitVis.asTypedList(n);
    for (var i = 0; i < n; i++) {
      final p = _points[i];
      lats[i] = p.location.latitude;
      lons[i] = p.location.longitude;
      vis[i] = _isLocalPointVisible(p) ? 1 : 0;
    }
    _nativeHitRev = _localRevision.value;
    _nativeHitLayersRev = _localLayersRevision;
  }

  static int _binarySearchIndex(Int32List sorted, int target) {
    var low = 0;
    var high = sorted.length - 1;
    while (low <= high) {
      final mid = (low + high) >> 1;
      final value = sorted[mid];
      if (value == target) return mid;
      if (value < target) {
        low = mid + 1;
      } else {
        high = mid - 1;
      }
    }
    return -1;
  }

  void _toggleGgaAutoFollow() {
    setState(() {
      _autoCenter = !_autoCenter;
      if (!_autoCenter) return;
      _selectedIndex = null;
      if (_mqttMode) {
        _syncMqttSelection(move: true);
      } else {
        _syncLocalSelection(move: true);
      }
    });
  }

  String _getStatusText(int status, bool isImu, {PointType? pointType}) {
    if (pointType == PointType.gga) {
      switch (status) {
        case 1:
          return "SPP (1)";
        case 2:
          return "DGPS (2)";
        case 4:
          return "RTK FIX (4)";
        case 5:
          return "RTK FLOAT (5)";
        case 6:
          return "DR (6)";
        default:
          return "UNKNOWN ($status)";
      }
    }
    if (isImu) {
      switch (status) {
        case 1:
          return "SPP (1)";
        case 2:
          return "DGPS (2)";
        case 4:
          return "RTK FIX (4)";
        case 5:
          return "RTK FLOAT (5)";
        case 6:
          return "DR (6)";
        default:
          return "UNKNOWN ($status)";
      }
    } else {
      switch (status) {
        case 2:
          return "DOPPLER (2)";
        case 3:
          return "SPP (3)";
        case 4:
          return "PPP (4)";
        case 5:
          return "TDCP (5)";
        default:
          return "UNKNOWN ($status)";
      }
    }
  }

  Widget _buildLegendBar() {
    final colorScheme = Theme.of(context).colorScheme;
    final textColor = colorScheme.onSurface;

    Widget legendItem(String label, Color color, TrajectoryShape shape) {
      return Padding(
        padding: const EdgeInsets.only(right: 10),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            SizedBox.square(
              dimension: 12,
              child: CustomPaint(
                painter: TrajectorySymbolPainter(
                  shape: shape,
                  color: color,
                  borderColor: textColor.withValues(alpha: 0.55),
                  strokeWidth: 0.8,
                ),
              ),
            ),
            const SizedBox(width: 4),
            Text(label, style: TextStyle(color: textColor, fontSize: 11)),
          ],
        ),
      );
    }

    Widget legendGroup(
      String title,
      TrajectoryShape shape,
      List<(String, Color)> items,
    ) {
      return Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            title,
            style: TextStyle(
              color: textColor,
              fontSize: 11,
              fontWeight: FontWeight.bold,
            ),
          ),
          const SizedBox(width: 10),
          for (final item in items) legendItem(item.$1, item.$2, shape),
        ],
      );
    }

    Widget divider() {
      return VerticalDivider(
        width: 16,
        indent: 8,
        endIndent: 8,
        color: textColor.withValues(alpha: 0.25),
      );
    }

    Widget selectedItem() {
      return Padding(
        padding: const EdgeInsets.only(right: 10),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 12,
              height: 12,
              decoration: BoxDecoration(
                color: Colors.transparent,
                shape: BoxShape.circle,
                border: Border.all(color: Colors.yellow.shade700, width: 2),
              ),
            ),
            const SizedBox(width: 4),
            Text('当前选中', style: TextStyle(color: textColor, fontSize: 11)),
          ],
        ),
      );
    }

    return Material(
      color: colorScheme.surface,
      elevation: 4,
      child: SafeArea(
        top: false,
        child: SizedBox(
          height: 40,
          child: SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.symmetric(horizontal: 10),
            child: Row(
              children: [
                legendGroup('GGA', TrajectoryShape.circle, [
                  (
                    'SPP',
                    _getColorForStatus(1, false, pointType: PointType.gga),
                  ),
                  (
                    'DGPS',
                    _getColorForStatus(2, false, pointType: PointType.gga),
                  ),
                  (
                    'RTK FIX',
                    _getColorForStatus(4, false, pointType: PointType.gga),
                  ),
                  (
                    'RTK FLOAT',
                    _getColorForStatus(5, false, pointType: PointType.gga),
                  ),
                ]),
                divider(),
                legendGroup('Fusion', TrajectoryShape.square, [
                  (
                    'SPP',
                    _getColorForStatus(1, true, pointType: PointType.imu),
                  ),
                  (
                    'DGPS',
                    _getColorForStatus(2, true, pointType: PointType.imu),
                  ),
                  (
                    'RTK FIX',
                    _getColorForStatus(4, true, pointType: PointType.imu),
                  ),
                  (
                    'RTK FLOAT',
                    _getColorForStatus(5, true, pointType: PointType.imu),
                  ),
                  ('DR', _getColorForStatus(6, true, pointType: PointType.imu)),
                ]),
                divider(),
                legendGroup('PPPSOL', TrajectoryShape.cross, [
                  (
                    'DOPPLER',
                    _getColorForStatus(2, false, pointType: PointType.pppsol),
                  ),
                  (
                    'SPP',
                    _getColorForStatus(3, false, pointType: PointType.pppsol),
                  ),
                  (
                    'PPP',
                    _getColorForStatus(4, false, pointType: PointType.pppsol),
                  ),
                  (
                    'TDCP',
                    _getColorForStatus(5, false, pointType: PointType.pppsol),
                  ),
                ]),
                divider(),
                legendItem('未知', Colors.grey, TrajectoryShape.circle),
                selectedItem(),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Future<void> _importFile() async {
    if (widget.bluetooth?.isActive == true || _isImporting) return;
    try {
      final result = await FilePicker.platform.pickFiles(allowMultiple: true);
      if (result == null) return;
      await _importPaths(result.files.map((file) => file.path).whereType<String>());
    } catch (e) {
      debugPrint('Error importing file: $e');
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('文件导入失败：$e')));
      }
    }
  }

  void _handleDropDone(DropDoneDetails detail) {
    if (_draggingFile && mounted) {
      setState(() => _draggingFile = false);
    }
    final paths = detail.files.map((item) => item.path).toList();
    unawaited(_importPaths(paths, fromDrop: true));
  }

  Future<void> _importPaths(
    Iterable<String> rawPaths, {
    bool fromDrop = false,
  }) async {
    if (widget.bluetooth?.isActive == true) {
      if (fromDrop && mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('请先断开蓝牙后再导入文件')));
      }
      return;
    }
    if (_isImporting) {
      if (fromDrop && mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('正在导入，请稍候')));
      }
      return;
    }
    var importStarted = false;
    String? readingPath;
    try {
      final candidates = rawPaths
          .map((path) => path.trim())
          .where((path) => path.isNotEmpty)
          .toSet();
      var skippedNonFile = false;
      final existingFiles = <String>{};
      for (final path in candidates) {
        if (FileSystemEntity.isFileSync(path)) {
          existingFiles.add(path);
        } else {
          skippedNonFile = true;
        }
      }
      final importedPaths = {
        for (final layer in _localLayers.layers)
          if (layer.id.startsWith('file:') && layer.sourcePath != null)
            layer.sourcePath!,
        ..._visualizationPaths,
      };
      final paths = existingFiles.difference(importedPaths);
      if (paths.isEmpty) {
        if (fromDrop && mounted) {
          final message = existingFiles.isEmpty && skippedNonFile
              ? '请拖入轨迹文件（不支持文件夹）'
              : '所选文件已导入';
          ScaffoldMessenger.of(
            context,
          ).showSnackBar(SnackBar(content: Text(message)));
        }
        return;
      }
      final files = paths.map(File.new).toList();
      var totalBytes = 0;
      for (final file in files) {
        totalBytes += await file.length();
      }
      if (!mounted || widget.bluetooth?.isActive == true) return;
      int processedBytes = 0;
      importStarted = true;
      widget.onImportingChanged?.call(true);

      setState(() {
        _mqttMode = false;
        _mqttShownFix = null;
        if (!_isImportMode) {
          _clearImportedVisualization();
          _timelineLayerId = null;
          _points.clear();
          _invalidateLocalTrajectory();
          _cachedVisibleIndices = Int32List(0);
          for (final layer in _localLayers.layers.toList()) {
            if (layer.id != _truthLayerId) _localLayers.removeLayer(layer.id);
          }
        }
        _autoCenter = false; // Disable auto center during bulk import
        _currentInfo = null;
        _currentImuInfo = null;
        _selectedIndex = null;
        _isImportMode = true;
        _isImporting = true;
        _importProgress = 0.0;
      });

      var importedCount = 0;
      bool firstPointFound = _points.isNotEmpty;

      void ensureFileLayer(String sourcePath, PointType type) {
        _localLayers.ensureLayer(
          'file:$sourcePath:${type.name}',
          label: type.name.toUpperCase(),
          color: switch (type) {
            PointType.gga => Colors.green.shade800,
            PointType.pppsol => Colors.blue.shade900,
            PointType.imu => Colors.cyan.shade800,
          },
          sourcePath: sourcePath,
        );
      }

      // Each file parses inside a C++20 worker thread so Dart never allocates
      // per-line strings, regex matches, or worker isolate heaps.
      for (final file in files) {
        readingPath = file.path;
        final baseBytes = processedBytes;
        final parsed = await _parsePositionFileInWorker(
          file.path,
          onProgress: (bytesRead) {
            if (!mounted) return;
            setState(() {
              _importProgress = totalBytes > 0
                  ? (baseBytes + bytesRead) / totalBytes
                  : 0.0;
            });
          },
        );
        if (!mounted) return;
        processedBytes += await file.length();
        final unpacked = parsed.points;
        final dataset = parsed.dataset;
        importedCount += unpacked.length;

        setState(() {
          if (parsed.hasGga) ensureFileLayer(file.path, PointType.gga);
          if (parsed.hasPpp) ensureFileLayer(file.path, PointType.pppsol);
          if (parsed.hasImu || !dataset.isEmpty) {
            ensureFileLayer(file.path, PointType.imu);
          }
          if (!dataset.isEmpty) {
            _visualizationPaths.add(file.path);
            _visualization.add(dataset);
          }
          if (unpacked.isNotEmpty) {
            final startIndex = _points.length;
            _points.addAll(unpacked);
            _appendImportedTrajectoryRange(startIndex, _points.length);
            if (!firstPointFound) {
              firstPointFound = true;
              final first = _points.first;
              _selectedIndex = 0;
              _timelineLayerId = first.layerId;
              _mapController.move(first.location, _mapController.camera.zoom);
              _currentInfo = first.posInfo;
              _currentImuInfo = first.imuData;
            }
          }
          _importProgress = totalBytes > 0 ? processedBytes / totalBytes : 0.0;
          _localRevision.value++;
        });
        readingPath = null;
      }

      if (!mounted) return;

      setState(() {
        _isImporting = false;
        _importProgress = 1.0;
        _syncTimelineLayer();
        final firstVisible = _points.indexWhere(_isLocalSelectionPoint);
        _selectedIndex = firstVisible < 0 ? null : firstVisible;
        final selected = firstVisible < 0 ? null : _points[firstVisible];
        _currentInfo = selected?.posInfo;
        _currentImuInfo = selected?.imuData;
        if (selected != null) {
          _mapController.move(selected.location, _mapController.camera.zoom);
        }
        _localRevision.value++;
      });

      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('文件解析完成，共载入 $importedCount 个轨迹点')),
        );
      }
    } catch (e) {
      debugPrint('Error importing file: $e');
      if (mounted) {
        setState(() {
          if (readingPath != null) {
            _points.removeWhere((point) => point.sourcePath == readingPath);
            _invalidateLocalTrajectory();
            for (final layer in _localLayers.layers.toList()) {
              if (layer.id.startsWith('file:') &&
                  layer.sourcePath == readingPath) {
                _localLayers.removeLayer(layer.id);
              }
            }
            _selectedIndex = null;
            _syncLocalSelection();
          }
          _isImporting = false;
          _importProgress = 0.0;
          _localRevision.value++;
        });
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('文件导入失败：$e')));
      }
    } finally {
      if (importStarted && mounted) widget.onImportingChanged?.call(false);
    }
  }

  void _updateToSelectedEpoch(int index) {
    setState(() {
      _selectedIndex = index;
      _autoCenter = false; // Disable auto center when manually reviewing
      final point = _points[index];
      _timelineLayerId = point.layerId;
      _mapController.move(point.location, _mapController.camera.zoom);
      if (point.isImu) {
        _currentImuInfo = point.imuData;
        _currentInfo = null;
      } else {
        _currentInfo = point.posInfo;
        _currentImuInfo = null;
      }
    });
    _selectAccuracyPoint(_points[index]);
  }

  void _clearPoints() {
    if (_mqttMode) {
      _mqtt.clearTracks();
      return;
    }
    setState(() {
      _clearImportedVisualization();
      _points.clear();
      _invalidateLocalTrajectory();
      _cachedVisibleIndices = Int32List(0);
      _resetLocalLayers();
      _localRevision.value++;
      _currentInfo = null;
      _currentImuInfo = null;
      _selectedIndex = null;
      _isImportMode = false;
      _isImporting = false;
      _importProgress = 0.0;
    });
  }

  List<Widget> _mobileMapActions() => [
    IconButton(
      icon: const Icon(Icons.file_open),
      tooltip: widget.mobileLayout ? '导入定位文件' : '从文件导入IMU定位数据',
      onPressed: _isImporting || widget.bluetooth?.isActive == true
          ? null
          : _importFile,
    ),
    IconButton(
      icon: Icon(
        _autoCenter ? Icons.center_focus_strong : Icons.center_focus_weak,
      ),
      isSelected: _autoCenter,
      tooltip: '自动跟随',
      onPressed: _isImporting ? null : _toggleGgaAutoFollow,
    ),
    IconButton(
      icon: const Icon(Icons.explore_outlined),
      tooltip: '恢复北向（上北下南）',
      onPressed: () => _mapController.rotate(0),
    ),
    if (!_mqttMode && _isImportMode)
      IconButton(
        icon: Icon(_showTimeline ? Icons.timeline : Icons.linear_scale),
        tooltip: _showTimeline ? '隐藏时间轴' : '显示时间轴',
        onPressed: () => setState(() => _showTimeline = !_showTimeline),
      ),
    IconButton(
      icon: const Icon(Icons.layers_outlined),
      tooltip: '图层管理',
      onPressed: _isImporting ? null : _showLayers,
    ),
    PopupMenuButton<String>(
      tooltip: '数据来源',
      enabled: !_isImporting,
      icon: Icon(_mqttMode ? Icons.cloud_download_outlined : Icons.input),
      onSelected: (value) {
        if (value == 'settings') {
          _showMqttSettings();
        } else if (value == 'logs') {
          _showMqttLogs();
        } else if (value == 'visualization') {
          _showVisualization();
        } else {
          _setMqttMode(value == 'mqtt');
        }
      },
      itemBuilder: (_) => [
        CheckedPopupMenuItem(
          value: 'local',
          checked: !_mqttMode,
          child: Text(widget.mobileLayout ? '蓝牙 / 离线文件' : '串口 / 离线文件'),
        ),
        CheckedPopupMenuItem(
          value: 'mqtt',
          checked: _mqttMode,
          child: const Text('MQTT 轨迹'),
        ),
        const PopupMenuDivider(),
        const PopupMenuItem(value: 'settings', child: Text('MQTT 连接设置')),
        const PopupMenuItem(value: 'logs', child: Text('MQTT 接收日志')),
        if (!_mqttMode && _importedNavigationFiles.isNotEmpty) ...[
          const PopupMenuDivider(),
          const PopupMenuItem(value: 'visualization', child: Text('姿态与速度时序')),
        ],
      ],
    ),
    IconButton(
      icon: const Icon(Icons.delete_outline),
      tooltip: '清除轨迹',
      onPressed: _isImporting ? null : _clearPoints,
    ),
  ];

  Widget _positionSummary() {
    final info = _currentInfo;
    final imu = _currentImuInfo;
    final hasPosition = info != null || imu != null;
    final colors = Theme.of(context).colorScheme;
    final compact =
        MediaQuery.sizeOf(context).height < 500 ||
        MediaQuery.textScalerOf(context).scale(14) > 20;
    return Align(
      alignment: Alignment.topLeft,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 260),
        child: Container(
          key: const ValueKey('map-position-summary'),
          width: double.infinity,
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
          decoration: BoxDecoration(
            color: colors.surfaceContainerLow.withValues(alpha: .78),
            borderRadius: BorderRadius.circular(12),
            border: Border.all(
              color: colors.outlineVariant.withValues(alpha: .4),
            ),
          ),
          child: Row(
            children: [
              Expanded(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    if (_mqttMode)
                      Tooltip(
                        message: _mqttDeviceId ?? 'MQTT',
                        child: Text(
                          _mqttDeviceId ?? 'MQTT · ${_mqtt.statusLabel}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 11,
                            color: colors.onSurfaceVariant,
                          ),
                        ),
                      ),
                    if (_mqttMode && _mqtt.archive.error != null)
                      Text(
                        '日志保存异常，请查看 MQTT 设置',
                        style: TextStyle(fontSize: 11, color: colors.error),
                      ),
                    Row(
                      children: [
                        ExcludeSemantics(
                          child: Icon(
                            !hasPosition
                                ? Icons.location_searching
                                : Icons.gps_fixed,
                            size: 18,
                            color: colors.primary,
                          ),
                        ),
                        const SizedBox(width: 4),
                        Expanded(
                          child: Text(
                            imu != null
                                ? _getStatusText(
                                    _getEffectiveImuStatus(imu),
                                    true,
                                    pointType: PointType.imu,
                                  )
                                : info == null
                                ? (_mqttMode ? '暂无可见设备位置' : '等待定位数据')
                                : _getStatusText(
                                    info.status,
                                    false,
                                    pointType: info.type,
                                  ),
                            style: TextStyle(
                              fontSize: 13,
                              height: 1.25,
                              fontWeight: FontWeight.w700,
                              color: colors.primary,
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 2),
                    Text(
                      imu != null
                          ? 'IMU UTC: ${_imuTime(imu)}'
                          : info == null
                          ? (_mqttMode
                                ? '通过数据来源连接，通过图层选择设备'
                                : widget.mobileLayout
                                ? '连接设备或导入定位文件'
                                : '连接主串口或导入定位文件')
                          : '${info.type == PointType.pppsol ? 'PPP' : 'GGA'} UTC: ${info.utcTime}',
                      style: TextStyle(
                        fontSize: 12,
                        height: 1.25,
                        color: colors.onSurfaceVariant,
                      ),
                    ),
                    if (hasPosition && !compact) ...[
                      Divider(
                        height: 6,
                        thickness: 1,
                        color: colors.outline.withValues(alpha: .4),
                      ),
                      Wrap(
                        spacing: 8,
                        runSpacing: 4,
                        children: [
                          if (info != null) ...[
                            _mapReading(
                              Icons.satellite_alt,
                              '${info.satellites}',
                              '卫星',
                            ),
                            _mapReading(
                              Icons.track_changes,
                              info.dop1.toStringAsFixed(2),
                              info.type == PointType.pppsol ? 'DOP 1' : 'HDOP',
                              showLabel: true,
                            ),
                            _mapReading(
                              Icons.height,
                              '${info.altitude.toStringAsFixed(1)} m',
                              '海拔',
                            ),
                          ],
                          if (imu != null) ...[
                            _mapReading(
                              Icons.height,
                              '${imu.alt?.toStringAsFixed(1) ?? '--'} m',
                              '海拔',
                            ),
                            _mapReading(
                              Icons.speed_outlined,
                              '${_imuSpeed(imu).toStringAsFixed(3)} m/s',
                              '速度',
                            ),
                          ],
                        ],
                      ),
                    ],
                  ],
                ),
              ),
              if (hasPosition)
                IconButton(
                  onPressed: _showPositionDetails,
                  tooltip: '查看定位详情',
                  iconSize: 20,
                  constraints: const BoxConstraints(
                    minWidth: 48,
                    minHeight: 48,
                  ),
                  icon: const Icon(Icons.expand_more),
                ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _mapReading(
    IconData icon,
    String value,
    String label, {
    bool showLabel = false,
  }) => Tooltip(
    message: label,
    excludeFromSemantics: showLabel,
    child: Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        ExcludeSemantics(
          child: Icon(
            icon,
            size: 14,
            color: Theme.of(context).colorScheme.primary,
          ),
        ),
        const SizedBox(width: 3),
        if (showLabel) ...[
          Text(
            '$label:',
            style: TextStyle(
              fontSize: 12,
              height: 1.25,
              color: Theme.of(context).colorScheme.onSurfaceVariant,
            ),
          ),
          const SizedBox(width: 3),
        ],
        Flexible(
          child: Text(
            value,
            style: const TextStyle(
              fontWeight: FontWeight.w700,
              fontSize: 12,
              height: 1.25,
            ),
          ),
        ),
      ],
    ),
  );

  String _imuTime(ImuData imu) =>
      '${imu.utcHour?.toString().padLeft(2, '0')}:${imu.utcMin?.toString().padLeft(2, '0')}:${imu.utcSec?.toString().padLeft(2, '0')}.${imu.utcFractionText}';

  double _imuSpeed(ImuData imu) => sqrt(
    (imu.ve ?? 0) * (imu.ve ?? 0) +
        (imu.vn ?? 0) * (imu.vn ?? 0) +
        (imu.vu ?? 0) * (imu.vu ?? 0),
  );

  void _showPositionDetails() {
    final info = _currentInfo;
    final imu = _currentImuInfo;
    final mqttFix = _mqttMode ? _mqttShownFix : null;
    if (info == null && imu == null) return;
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      showDragHandle: true,
      builder: (context) => SafeArea(
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(20, 0, 20, 24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  const Expanded(
                    child: Text(
                      '定位详情',
                      style: TextStyle(
                        fontSize: 20,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                  IconButton(
                    tooltip: '关闭定位详情',
                    onPressed: () => Navigator.pop(context),
                    icon: const Icon(Icons.close),
                  ),
                ],
              ),
              if (mqttFix != null) ...[
                SelectableText('设备：${mqttFix.deviceId}'),
                Text(
                  '发送时间（UTC）：${mqttFix.sendTime?.toIso8601String() ?? '未授时'}',
                ),
                Text(
                  '接收时间（UTC）：${mqttFix.receivedAt.toUtc().toIso8601String()}',
                ),
                const SizedBox(height: 8),
                const Text('GGA 原文'),
                SelectableText(mqttFix.gga),
                const SizedBox(height: 12),
              ],
              if (info != null) ...[
                Text(
                  '${info.type == PointType.pppsol ? 'PPP' : 'GGA'} UTC: ${info.utcTime}',
                ),
                const SizedBox(height: 16),
                MobileStatusChip(
                  _getStatusText(info.status, false, pointType: info.type),
                  icon: Icons.gps_fixed,
                  emphasized: true,
                ),
                const SizedBox(height: 16),
                MobileMetrics(
                  children: [
                    MobileMetric(
                      label: '参与定位的卫星',
                      value: '${info.satellites}',
                      icon: Icons.satellite_alt,
                    ),
                    MobileMetric(
                      label: info.type == PointType.pppsol
                          ? '精度因子 DOP 1'
                          : '水平精度因子 HDOP',
                      value: info.dop1.toStringAsFixed(2),
                      icon: Icons.track_changes,
                    ),
                    MobileMetric(
                      label: '海拔',
                      value: '${info.altitude.toStringAsFixed(2)} m',
                      icon: Icons.height,
                    ),
                    if (info.type == PointType.pppsol) ...[
                      MobileMetric(
                        label: '速度',
                        value: '${info.speed.toStringAsFixed(3)} m/s',
                        icon: Icons.speed_outlined,
                      ),
                      MobileMetric(
                        label: '位置精度',
                        value: '${info.posAcc.toStringAsFixed(3)} m',
                        icon: Icons.my_location,
                      ),
                      MobileMetric(
                        label: '速度精度',
                        value: '${info.speedAcc.toStringAsFixed(3)} m/s',
                        icon: Icons.speed,
                      ),
                      MobileMetric(
                        label: 'DOP 2 / DOP 3',
                        value:
                            '${info.dop2.toStringAsFixed(2)} / ${info.dop3.toStringAsFixed(2)}',
                        icon: Icons.track_changes,
                      ),
                    ],
                    if (info.type == PointType.gga &&
                        [2, 4, 5].contains(info.status))
                      MobileMetric(
                        label: '差分龄期',
                        value:
                            '${info.differentialAge?.toStringAsFixed(1) ?? '--'} s',
                        icon: Icons.schedule,
                      ),
                  ],
                ),
              ],
              if (imu != null) ...[
                Text('IMU UTC: ${_imuTime(imu)}'),
                const SizedBox(height: 16),
                MobileStatusChip(
                  _getStatusText(
                    _getEffectiveImuStatus(imu),
                    true,
                    pointType: PointType.imu,
                  ),
                  icon: Icons.navigation_outlined,
                  emphasized: true,
                ),
                const SizedBox(height: 16),
                MobileMetrics(
                  children: [
                    MobileMetric(
                      label: 'GNSS / Fusion',
                      value:
                          '${imu.gnssState ?? '--'} / ${imu.fusionState ?? '--'}',
                      icon: Icons.gps_fixed,
                    ),
                    MobileMetric(
                      label: '纬度',
                      value: imu.lat?.toStringAsFixed(8) ?? '--',
                      icon: Icons.my_location,
                    ),
                    MobileMetric(
                      label: '经度',
                      value: imu.lon?.toStringAsFixed(8) ?? '--',
                      icon: Icons.my_location,
                    ),
                    MobileMetric(
                      label: '海拔',
                      value: '${imu.alt?.toStringAsFixed(2) ?? '--'} m',
                      icon: Icons.height,
                    ),
                    MobileMetric(
                      label: '速度',
                      value: '${_imuSpeed(imu).toStringAsFixed(3)} m/s',
                      icon: Icons.speed_outlined,
                    ),
                    MobileMetric(
                      label: '姿态角（俯仰 / 横滚 / 航向）',
                      value:
                          '${imu.pitch?.toStringAsFixed(2) ?? '--'} / ${imu.roll?.toStringAsFixed(2) ?? '--'} / ${imu.yaw?.toStringAsFixed(2) ?? '--'} °',
                      icon: Icons.explore_outlined,
                    ),
                    MobileMetric(
                      label: '加速度（X / Y / Z）',
                      value:
                          '${imu.ax?.toStringAsFixed(3) ?? '--'} / ${imu.ay?.toStringAsFixed(3) ?? '--'} / ${imu.az?.toStringAsFixed(3) ?? '--'} g',
                      icon: Icons.speed,
                    ),
                    MobileMetric(
                      label: '角速度（X / Y / Z）',
                      value:
                          '${imu.wx?.toStringAsFixed(3) ?? '--'} / ${imu.wy?.toStringAsFixed(3) ?? '--'} / ${imu.wz?.toStringAsFixed(3) ?? '--'} °/s',
                      icon: Icons.rotate_right,
                    ),
                  ],
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    Set<String> timelineLayerIds = const {};
    Int32List visibleIndices = Int32List(0);
    if (!_mqttMode) {
      _ensureVisibleIndices();
      timelineLayerIds = _cachedTimelineLayerIds;
      visibleIndices = _cachedVisibleIndices;
    }
    final timelineLayers = _localLayers.layers
        .where((layer) => timelineLayerIds.contains(layer.id))
        .toList();
    final timelineLayer = timelineLayers
        .where((layer) => layer.id == _timelineLayerId)
        .firstOrNull;
    int currentSliderPos = 0;
    if (visibleIndices.isNotEmpty) {
      if (_selectedIndex == null) {
        currentSliderPos = visibleIndices.length - 1;
      } else {
        currentSliderPos = _binarySearchIndex(visibleIndices, _selectedIndex!);
        if (currentSliderPos == -1) {
          currentSliderPos = visibleIndices.length - 1;
        }
      }
    }

    final compactToolbar =
        widget.mobileLayout || MediaQuery.sizeOf(context).width < 720;
    final actions = _mobileMapActions();
    final accuracyAction = IconButton(
      icon: const Icon(Icons.analytics_outlined),
      tooltip: '精度评定',
      onPressed: _isImporting ? null : _showAccuracy,
    );
    final mqttTracks = _mqtt.tracks.entries.where(
      (entry) => _mqtt.layers.isVisible(entry.key),
    );
    final compactTimeline = MediaQuery.sizeOf(context).height < 480;
    final timelineSelector = PopupMenuButton<String>(
      key: const ValueKey('timeline-layer-selector'),
      tooltip: '选择时间轴图层：${timelineLayer?.label} · ${timelineLayer?.sourcePath}',
      initialValue: _timelineLayerId,
      onSelected: (id) {
        final index = _points.indexWhere((point) => point.layerId == id);
        if (index >= 0) _updateToSelectedEpoch(index);
      },
      itemBuilder: (context) => [
        for (final layer in timelineLayers)
          PopupMenuItem(
            key: ValueKey('timeline-layer-${layer.id}'),
            value: layer.id,
            child: Text('${layer.label} · ${layer.sourcePath}'),
          ),
      ],
      icon: compactTimeline
          ? const Icon(Icons.layers_outlined, color: Colors.white)
          : null,
      child: compactTimeline
          ? null
          : ConstrainedBox(
              constraints: const BoxConstraints(minHeight: 48),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 8),
                child: Row(
                  children: [
                    const Icon(
                      Icons.layers_outlined,
                      color: Colors.white,
                      size: 18,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        '时间轴 · ${timelineLayer?.label} · ${timelineLayer?.sourcePath}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 12,
                        ),
                      ),
                    ),
                    const Icon(
                      Icons.expand_more,
                      color: Colors.white,
                      size: 20,
                    ),
                  ],
                ),
              ),
            ),
    );
    return Scaffold(
      appBar: AppPageBar(
        title: '定位结果',
        onOpenDrawer: widget.onOpenDrawer,
        bottom: compactToolbar
            ? PreferredSize(
                preferredSize: const Size.fromHeight(52),
                child: Padding(
                  padding: const EdgeInsets.only(bottom: 4),
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                    children: actions.skip(1).toList(),
                  ),
                ),
              )
            : null,
        actions: compactToolbar
            ? [accuracyAction, actions.first]
            : [...actions, accuracyAction],
      ),
      bottomNavigationBar: widget.mobileLayout || _mqttMode
          ? null
          : _buildLegendBar(),
      body: DropTarget(
        onDragEntered: (_) {
          if (!_draggingFile && mounted) {
            setState(() => _draggingFile = true);
          }
        },
        onDragExited: (_) {
          if (_draggingFile && mounted) {
            setState(() => _draggingFile = false);
          }
        },
        onDragDone: _handleDropDone,
        child: Stack(
          children: [
          DrawerSwipeBlocker(
            child: FlutterMap(
              mapController: _mapController,
              options: MapOptions(
                // Default center (Wuhan as per example coords)
                initialCenter: const LatLng(30.52845181, 114.35696878),
                initialZoom: 17,
                maxZoom: _maxMapZoom.toDouble(),
                onPositionChanged: _handleMapPositionChanged,
                onTap: (_, location) => _selectNearestMapPoint(location),
              ),
              children: [
                if (_mapTilesActivated)
                  TileLayer(
                    urlTemplate: _amapUrl,
                    userAgentPackageName: 'com.supremelyre.rtkmanager',
                    subdomains: const ['01', '02', '03', '04'],
                    maxNativeZoom: _maxMapZoom,
                    keepBuffer: 1,
                    panBuffer: 0,
                    evictErrorTileStrategy: EvictErrorTileStrategy.dispose,
                    tileProvider: _resolvedTileProvider,
                    tileUpdateTransformer: _tileUpdateTransformer,
                    tileDisplay: const TileDisplay.instantaneous(),
                    tileBuilder: (_, tileWidget, tileImage) => _MutedTileWidget(
                      tileImage: tileImage,
                      fallback: tileWidget,
                      colorFilter: _mutedMapColorFilter,
                    ),
                  ),
                if (_mqttMode)
                  IgnorePointer(
                    child: PolylineLayer(polylines: _mqttPolylines),
                  ),
                if (!_mqttMode &&
                    _truthLayerId != null &&
                    _localLayers.isVisible(_truthLayerId!) &&
                    _cachedTruthPolylines.isNotEmpty)
                  IgnorePointer(
                    child: PolylineLayer(
                      key: const ValueKey('truth-trajectory'),
                      polylines: _cachedTruthPolylines,
                    ),
                  ),
                TrajectoryLayer(
                  points: _mqttMode ? _mqttTrajectory : _localTrajectory,
                ),
                MarkerLayer(
                  markers: [
                    if (_mqttMode)
                      for (final entry in mqttTracks)
                        if (entry.value.latest != null)
                          Marker(
                            point: entry.value.latest!.position.location,
                            width: 48,
                            height: 48,
                            child: IconButton(
                              tooltip: entry.key,
                              onPressed: () => _locateMqttDevice(entry.key),
                              icon: Icon(
                                Icons.location_on,
                                color: _mqtt.layers[entry.key]!.color,
                                size: 28,
                              ),
                            ),
                          ),
                  ],
                ),
                if (visibleIndices.isNotEmpty)
                  CircleLayer(
                    circles: [
                      if (!_isImporting &&
                          _accuracy.selectedError != null &&
                          _truthLayerId != null &&
                          _localLayers.isVisible(_truthLayerId!))
                        CircleMarker(
                          point: CoordinateConverter.wgs84ToGcj02(
                            _accuracy.selectedError!.truth.latitude,
                            _accuracy.selectedError!.truth.longitude,
                          ),
                          color: _truthColor,
                          radius: 5,
                        ),
                      CircleMarker(
                        point:
                            _points[visibleIndices[currentSliderPos]].location,
                        color: Colors.transparent,
                        borderStrokeWidth: 2,
                        borderColor: Colors.yellow.shade700,
                        radius: 7,
                      ),
                    ],
                  ),
              ],
            ),
          ),
          Positioned(top: 12, left: 12, right: 12, child: _positionSummary()),
          if (!_mqttMode &&
              !_isImporting &&
              _accuracy.evaluation != null &&
              _accuracy.selectedPoint != null)
            Positioned(
              left: 12,
              right: 12,
              bottom: _isImportMode && _showTimeline
                  ? (compactTimeline ? 84 : 140)
                  : 12,
              child: Align(
                alignment: Alignment.centerLeft,
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 400),
                  child: _accuracySummary(),
                ),
              ),
            ),
          if (!_mqttMode &&
              visibleIndices.isNotEmpty &&
              _showTimeline &&
              _isImportMode)
            Positioned(
              bottom: widget.mobileLayout ? 12 : 20,
              left: widget.mobileLayout ? 12 : 20,
              right: widget.mobileLayout ? 12 : 20,
              child: DrawerSwipeBlocker(
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 4,
                  ),
                  decoration: BoxDecoration(
                    color: Colors.black.withValues(alpha: 0.6),
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      if (!compactTimeline) timelineSelector,
                      Row(
                        children: [
                          if (compactTimeline) timelineSelector,
                          Expanded(
                            child: SliderTheme(
                              data: SliderThemeData(
                                trackHeight: 2.0,
                                thumbShape: const RoundSliderThumbShape(
                                  enabledThumbRadius: 6.0,
                                ),
                                overlayShape: const RoundSliderOverlayShape(
                                  overlayRadius: 14.0,
                                ),
                              ),
                              child: Slider(
                                value: currentSliderPos.toDouble(),
                                min: 0,
                                max: visibleIndices.isEmpty
                                    ? 1.0
                                    : (visibleIndices.length - 1).toDouble(),
                                onChanged: visibleIndices.length <= 1
                                    ? null
                                    : (value) {
                                        _updateToSelectedEpoch(
                                          visibleIndices[value.toInt()],
                                        );
                                      },
                              ),
                            ),
                          ),
                          IconButton(
                            icon: const Icon(
                              Icons.chevron_left,
                              color: Colors.white,
                              size: 20,
                            ),
                            padding: EdgeInsets.zero,
                            constraints: BoxConstraints(
                              minWidth: widget.mobileLayout ? 48 : 28,
                              minHeight: widget.mobileLayout ? 48 : 28,
                            ),
                            onPressed: () {
                              if (visibleIndices.isEmpty) return;
                              if (currentSliderPos > 0) {
                                _updateToSelectedEpoch(
                                  visibleIndices[currentSliderPos - 1],
                                );
                              }
                            },
                            tooltip: '上一历元',
                          ),
                          Text(
                            '${currentSliderPos + 1} / ${visibleIndices.length}',
                            style: const TextStyle(
                              color: Colors.white,
                              fontSize: 12,
                            ),
                          ),
                          IconButton(
                            icon: const Icon(
                              Icons.chevron_right,
                              color: Colors.white,
                              size: 20,
                            ),
                            padding: EdgeInsets.zero,
                            constraints: BoxConstraints(
                              minWidth: widget.mobileLayout ? 48 : 28,
                              minHeight: widget.mobileLayout ? 48 : 28,
                            ),
                            onPressed: () {
                              if (visibleIndices.isEmpty) return;
                              if (currentSliderPos <
                                  visibleIndices.length - 1) {
                                _updateToSelectedEpoch(
                                  visibleIndices[currentSliderPos + 1],
                                );
                              }
                            },
                            tooltip: '下一历元',
                          ),
                          IconButton(
                            icon: const Icon(
                              Icons.skip_next,
                              color: Colors.white,
                              size: 20,
                            ),
                            onPressed: () {
                              setState(() {
                                _selectedIndex = null;
                                if (visibleIndices.isNotEmpty) {
                                  final point = _points[visibleIndices.last];
                                  if (point.isImu) {
                                    _currentImuInfo = point.imuData;
                                    _currentInfo = null;
                                  } else {
                                    _currentInfo = point.posInfo;
                                    _currentImuInfo = null;
                                  }
                                  if (_autoCenter) {
                                    _mapController.move(
                                      point.location,
                                      _mapController.camera.zoom,
                                    );
                                  }
                                }
                              });
                              _selectAccuracyPoint(
                                visibleIndices.isEmpty
                                    ? null
                                    : _points[visibleIndices.last],
                              );
                            },
                            tooltip: '回到最新',
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              ),
            ),
          // Import progress bar overlay at the bottom
          if (_isImporting)
            Positioned(
              bottom: 0,
              left: 0,
              right: 0,
              child: Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 16,
                  vertical: 8,
                ),
                decoration: BoxDecoration(
                  color: Colors.black.withValues(alpha: 0.75),
                  borderRadius: const BorderRadius.only(
                    topLeft: Radius.circular(8),
                    topRight: Radius.circular(8),
                  ),
                ),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '正在导入定位数据...',
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 13,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                    const SizedBox(height: 4),
                    ClipRRect(
                      borderRadius: BorderRadius.circular(4),
                      child: LinearProgressIndicator(
                        value: _importProgress,
                        minHeight: 6,
                        backgroundColor: Colors.grey[700],
                        valueColor: const AlwaysStoppedAnimation<Color>(
                          Colors.greenAccent,
                        ),
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      '${(_importProgress * 100).toStringAsFixed(1)}%',
                      style: const TextStyle(
                        color: Colors.white70,
                        fontSize: 11,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          if (_draggingFile) _buildDropOverlay(context),
        ],
      ),
      ),
    );
  }

  Widget _buildDropOverlay(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final blockedByBle = widget.bluetooth?.isActive == true;
    final title = blockedByBle
        ? '请先断开蓝牙后再导入'
        : _isImporting
        ? '正在导入，请稍候'
        : '释放以导入轨迹文件';
    final subtitle = blockedByBle || _isImporting
        ? null
        : 'GGA · PPPSOL · IMU BIN';
    return Positioned.fill(
      child: IgnorePointer(
        child: ColoredBox(
          color: colors.primary.withValues(alpha: 0.14),
          child: Center(
            child: Container(
              key: const ValueKey('positioning-drop-overlay'),
              constraints: const BoxConstraints(maxWidth: 320),
              margin: const EdgeInsets.all(24),
              padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 20),
              decoration: BoxDecoration(
                color: colors.surface.withValues(alpha: 0.96),
                borderRadius: BorderRadius.circular(20),
                border: Border.all(color: colors.primary, width: 2),
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    blockedByBle
                        ? Icons.bluetooth_connected
                        : _isImporting
                        ? Icons.hourglass_top
                        : Icons.file_upload_outlined,
                    size: 36,
                    color: colors.primary,
                  ),
                  const SizedBox(height: 12),
                  Text(
                    title,
                    textAlign: TextAlign.center,
                    style: Theme.of(context).textTheme.titleMedium?.copyWith(
                      fontWeight: FontWeight.w700,
                      color: colors.onSurface,
                    ),
                  ),
                  if (subtitle != null) ...[
                    const SizedBox(height: 6),
                    Text(
                      subtitle,
                      textAlign: TextAlign.center,
                      style: Theme.of(context).textTheme.bodySmall?.copyWith(
                        color: colors.onSurfaceVariant,
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _LocalTrajectoryView extends ListBase<TrajectoryPoint>
    implements CompactTrajectoryPoints {
  _LocalTrajectoryView(this._state);

  final _MobilePositioningPageState _state;

  PositionHistoryPoint _pointAt(int index) {
    final indices = _state._visibleTrajectoryIndices;
    return indices == null
        ? _state._points[index]
        : _state._points[indices[index]];
  }

  @override
  int get length => _state._visibleTrajectoryCount;

  @override
  set length(int newLength) =>
      throw UnsupportedError('Cannot resize _LocalTrajectoryView');

  @override
  TrajectoryPoint operator [](int index) {
    final p = _pointAt(index);
    final spec = _state._activeStyleTable[
      _MobilePositioningPageState._styleIndexForPoint(p)
    ];
    return TrajectoryPoint(
      point: p.location,
      shape: spec.shape,
      size: spec.size,
      color: spec.color,
      borderColor: spec.borderColor,
      strokeWidth: spec.strokeWidth,
      fillOpacity: spec.fillOpacity,
    );
  }

  @override
  void operator []=(int index, TrajectoryPoint value) =>
      throw UnsupportedError('Cannot mutate _LocalTrajectoryView');

  @override
  Object get geometryToken => _state._localGeometryToken;

  @override
  int get geometryRevision => _state._localGeometryRevision;

  @override
  int get droppedPrefixCount => _state._localDroppedPrefix;

  @override
  int get styleRevision => _state._localStyleRevision;

  @override
  double latitudeAt(int index) => _pointAt(index).locationLatitude;

  @override
  double longitudeAt(int index) => _pointAt(index).locationLongitude;

  @override
  int styleIndexAt(int index) =>
      _MobilePositioningPageState._styleIndexForPoint(_pointAt(index));

  @override
  int get styleCount => _state._activeStyleTable.length;

  @override
  TrajectoryStyleSpec styleAt(int styleIndex) =>
      _state._activeStyleTable[styleIndex];
}

/// Iterative Douglas-Peucker simplification in local ENU metres via C++20 `rtk_core`.
/// [TruthDataset.samples] remains untouched for accuracy evaluation.
List<TruthSample> _simplifyTruthSamples(
  List<TruthSample> samples, {
  required double toleranceMeters,
}) {
  final n = samples.length;
  if (n <= 2) return samples;
  return withRtkArena((arena) {
    final latPtr = arena.allocBytes<Double>(n * 8);
    final lonPtr = arena.allocBytes<Double>(n * 8);
    final outIdxPtr = arena.allocBytes<Int32>(n * 4);
    final outCountPtr = arena.allocBytes<Int32>(4);
    final lats = latPtr.asTypedList(n);
    final lons = lonPtr.asTypedList(n);
    for (var i = 0; i < n; i++) {
      final s = samples[i];
      lats[i] = s.latitude;
      lons[i] = s.longitude;
    }
    final rc = RtkCoreBindings.instance.simplifyPolylineEnu(
      latPtr,
      lonPtr,
      n,
      toleranceMeters,
      outIdxPtr,
      outCountPtr,
    );
    if (rc != RtkStatus.ok) return samples;
    final k = outCountPtr.value;
    final idxs = outIdxPtr.asTypedList(k);
    return List<TruthSample>.generate(k, (i) => samples[idxs[i]], growable: false);
  });
}

class _MutedTileWidget extends StatelessWidget {
  const _MutedTileWidget({
    required this.tileImage,
    required this.fallback,
    required this.colorFilter,
  });

  final TileImage tileImage;
  final Widget fallback;
  final ColorFilter colorFilter;

  @override
  Widget build(BuildContext context) {
    if (tileImage.loadError && tileImage.errorImage != null) {
      return ColorFiltered(colorFilter: colorFilter, child: fallback);
    }
    final image = tileImage.imageInfo?.image;
    if (image == null || tileImage.opacity <= 0) {
      return const SizedBox.shrink();
    }
    return CustomPaint(
      painter: _MutedTilePainter(
        image: image,
        colorFilter: colorFilter,
        opacity: tileImage.opacity,
      ),
    );
  }
}

class _MutedTilePainter extends CustomPainter {
  const _MutedTilePainter({
    required this.image,
    required this.colorFilter,
    required this.opacity,
  });

  final ui.Image image;
  final ColorFilter colorFilter;
  final double opacity;

  @override
  void paint(Canvas canvas, Size size) {
    if (opacity <= 0 || size.isEmpty) return;
    final paint = Paint()
      ..colorFilter = colorFilter
      ..filterQuality = FilterQuality.low;
    if (opacity < 1) {
      paint.color = Color.fromRGBO(255, 255, 255, opacity);
    }
    canvas.drawImageRect(
      image,
      Rect.fromLTWH(0, 0, image.width.toDouble(), image.height.toDouble()),
      Offset.zero & size,
      paint,
    );
  }

  @override
  bool shouldRepaint(covariant _MutedTilePainter oldDelegate) =>
      !identical(image, oldDelegate.image) ||
      colorFilter != oldDelegate.colorFilter ||
      opacity != oldDelegate.opacity;
}

class NmeaParser implements Finalizable {
  static final NativeFinalizer _parserFinalizer = NativeFinalizer(
    RtkCoreBindings.instance.nmeaParserDestroyPtr,
  );
  static final NativeFinalizer _memFinalizer = NativeFinalizer(
    RtkNativeMemory.freePtr,
  );

  NmeaParser() : _handle = RtkCoreBindings.instance.nmeaParserCreate() {
    if (_handle == nullptr) {
      throw StateError('Failed to allocate native RtkNmeaParser');
    }
    _parserFinalizer.attach(this, _handle.cast<Void>(), detach: this);
    _outBufPtr = RtkNativeMemory.alloc<Pointer<Char>>(8);
    _outOffsetsPtr = RtkNativeMemory.alloc<Pointer<Int32>>(8);
    _outLengthsPtr = RtkNativeMemory.alloc<Pointer<Int32>>(8);
    _outCountPtr = RtkNativeMemory.alloc<Int32>(4);
    for (final p in <Pointer<Void>>[
      _outBufPtr.cast(),
      _outOffsetsPtr.cast(),
      _outLengthsPtr.cast(),
      _outCountPtr.cast(),
    ]) {
      _memFinalizer.attach(this, p);
    }
  }

  final Pointer<RtkNmeaParserHandle> _handle;
  late final Pointer<Pointer<Char>> _outBufPtr;
  late final Pointer<Pointer<Int32>> _outOffsetsPtr;
  late final Pointer<Pointer<Int32>> _outLengthsPtr;
  late final Pointer<Int32> _outCountPtr;
  Pointer<Uint8> _scratchPtr = nullptr;
  int _scratchCap = 0;
  Object _scratchToken = Object();

  void _ensureScratch(int len) {
    if (len <= _scratchCap) return;
    final newCap = max(4096, max(_scratchCap * 2, len));
    if (_scratchPtr != nullptr) {
      _memFinalizer.detach(_scratchToken);
      RtkNativeMemory.free(_scratchPtr);
    }
    _scratchPtr = RtkNativeMemory.alloc<Uint8>(newCap);
    _scratchCap = newCap;
    _scratchToken = Object();
    _memFinalizer.attach(this, _scratchPtr.cast<Void>(), detach: _scratchToken);
  }

  void parseChunk(List<int> chunk, void Function(String) onLine) {
    final len = chunk.length;
    if (len == 0) return;
    _ensureScratch(len);
    final view = _scratchPtr.asTypedList(len);
    if (chunk is Uint8List) {
      view.setRange(0, len, chunk);
    } else {
      for (var i = 0; i < len; i++) {
        view[i] = chunk[i];
      }
    }
    final rc = RtkCoreBindings.instance.nmeaParserFeed(
      _handle,
      _scratchPtr,
      len,
      _outBufPtr,
      _outOffsetsPtr,
      _outLengthsPtr,
      _outCountPtr,
    );
    if (rc != RtkStatus.ok) return;
    final count = _outCountPtr.value;
    if (count <= 0) return;
    final buf = _outBufPtr.value.cast<Uint8>();
    final offsets = _outOffsetsPtr.value;
    final lengths = _outLengthsPtr.value;
    for (var i = 0; i < count; i++) {
      final off = offsets[i];
      final slen = lengths[i];
      if (slen > 0 && slen < 1024) {
        final line = RtkNativeMemory.fromNativeUtf8(buf + off, slen);
        if (line.isNotEmpty && line.startsWith('\$')) {
          onLine(line);
        }
      }
    }
  }
}

/// Tracks active map camera motion and window metric changes so background
/// tile GPU texture uploads wait until pan/zoom/resize bursts pause.
///
/// Flutter 3.50.2+ enables D3D11 multithread protection on ANGLE's device; this
/// gate remains as defense-in-depth to reduce D3D11 immediate-context lock
/// contention and ANGLE concurrency pressure on Intel Xe/Arc drivers
/// (`igd10umt64xe.DLL`).
@visibleForTesting
class CameraActivityGate {
  DateTime _idleAfter = DateTime.fromMillisecondsSinceEpoch(0);
  Timer? _idleTimer;
  final List<Completer<void>> _waiters = [];
  bool _disposed = false;

  void notifyCameraMoved({
    Duration idleDelay = const Duration(milliseconds: 140),
  }) {
    if (_disposed) return;
    final target = DateTime.now().add(idleDelay);
    if (target.isAfter(_idleAfter)) {
      _idleAfter = target;
    }
    _idleTimer?.cancel();
    _idleTimer = Timer(_remainingDelay(), _flushWaiters);
  }

  Duration _remainingDelay() {
    final remaining = _idleAfter.difference(DateTime.now());
    return remaining.isNegative ? Duration.zero : remaining;
  }

  Future<void> waitUntilIdle() {
    if (_disposed) return Future<void>.value();
    final remaining = _remainingDelay();
    if (remaining == Duration.zero) return Future<void>.value();
    final completer = Completer<void>();
    _waiters.add(completer);
    _idleTimer ??= Timer(remaining, _flushWaiters);
    return completer.future;
  }

  void _flushWaiters() {
    _idleTimer = null;
    if (_disposed) return;
    final remaining = _remainingDelay();
    if (remaining > Duration.zero) {
      _idleTimer = Timer(remaining, _flushWaiters);
      return;
    }
    final pending = List<Completer<void>>.of(_waiters);
    _waiters.clear();
    for (final completer in pending) {
      if (!completer.isCompleted) completer.complete();
    }
  }

  void dispose() {
    _disposed = true;
    _idleTimer?.cancel();
    _idleTimer = null;
    for (final completer in _waiters) {
      if (!completer.isCompleted) completer.complete();
    }
    _waiters.clear();
  }
}

class _ClonedFrameInfo implements ui.FrameInfo {
  const _ClonedFrameInfo(this.image);

  @override
  final ui.Image image;

  @override
  Duration get duration => Duration.zero;
}

class _TransparentTileCodec implements ui.Codec {
  const _TransparentTileCodec(this._provider);

  final CameraIdleTileProvider _provider;

  @override
  int get frameCount => 1;

  @override
  int get repetitionCount => 0;

  @override
  Future<ui.FrameInfo> getNextFrame() =>
      Future<ui.FrameInfo>.value(_provider.cloneTransparentFrame());

  @override
  void dispose() {}
}

@visibleForTesting
class CameraIdleTileProvider extends NetworkTileProvider {
  CameraIdleTileProvider(this.gate);

  final CameraActivityGate gate;
  Future<void> _uploadChain = Future<void>.value();
  bool _disposed = false;
  ui.Image? _transparentImage;
  final Completer<void> _disposeCompleter = Completer<void>();

  bool get isDisposed => _disposed;

  static ui.Image _createTransparentImage() {
    final recorder = ui.PictureRecorder();
    ui.Canvas(recorder);
    final picture = recorder.endRecording();
    try {
      return picture.toImageSync(1, 1);
    } finally {
      picture.dispose();
    }
  }

  @visibleForTesting
  ui.FrameInfo cloneTransparentFrame() {
    if (_disposed) {
      return _ClonedFrameInfo(_createTransparentImage());
    }
    final image = _transparentImage ??= _createTransparentImage();
    return _ClonedFrameInfo(image.clone());
  }

  Future<ui.FrameInfo> _runWhenIdle(
    Future<ui.FrameInfo> Function() action, {
    required bool Function() isCancelled,
    required VoidCallback onCancelled,
    VoidCallback? onCompleted,
  }) {
    if (isCancelled() || _disposed) {
      onCancelled();
      return Future<ui.FrameInfo>.value(cloneTransparentFrame());
    }
    final previous = _uploadChain;
    final completer = Completer<ui.FrameInfo>();
    _uploadChain = previous.then((_) async {
      try {
        if (isCancelled() || _disposed) {
          onCancelled();
          completer.complete(cloneTransparentFrame());
          return;
        }
        await gate.waitUntilIdle();
        if (isCancelled() || _disposed) {
          onCancelled();
          completer.complete(cloneTransparentFrame());
          return;
        }
        final scheduler = SchedulerBinding.instance;
        if (scheduler.framesEnabled &&
            (scheduler.schedulerPhase != SchedulerPhase.idle ||
                scheduler.hasScheduledFrame)) {
          await Future.any<void>([
            scheduler.endOfFrame,
            _disposeCompleter.future,
          ]);
          if (isCancelled() || _disposed) {
            onCancelled();
            completer.complete(cloneTransparentFrame());
            return;
          }
          await gate.waitUntilIdle();
        }
        if (isCancelled() || _disposed) {
          onCancelled();
          completer.complete(cloneTransparentFrame());
          return;
        }
        final frame = await action();
        if (isCancelled() || _disposed) {
          frame.image.dispose();
          onCancelled();
          completer.complete(cloneTransparentFrame());
          return;
        }
        onCompleted?.call();
        completer.complete(frame);
        await Future<void>.microtask(() {});
      } catch (error, stackTrace) {
        if (!completer.isCompleted) {
          completer.completeError(error, stackTrace);
        }
      }
    });
    return completer.future;
  }

  @override
  ImageProvider getImageWithCancelLoadingSupport(
    TileCoordinates coordinates,
    TileLayer options,
    Future<void> cancelLoading,
  ) {
    final inner = super.getImageWithCancelLoadingSupport(
      coordinates,
      options,
      cancelLoading,
    );
    return CameraIdleImageProvider(inner, this, cancelLoading);
  }

  @override
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    if (!_disposeCompleter.isCompleted) {
      _disposeCompleter.complete();
    }
    _transparentImage?.dispose();
    _transparentImage = null;
    await super.dispose();
  }
}

@visibleForTesting
class CameraIdleImageProvider
    extends ImageProvider<CameraIdleImageProvider> {
  const CameraIdleImageProvider(this.inner, this.provider, this.cancelLoading);

  final ImageProvider inner;
  final CameraIdleTileProvider provider;
  final Future<void> cancelLoading;

  @override
  Future<CameraIdleImageProvider> obtainKey(
    ImageConfiguration configuration,
  ) => SynchronousFuture(this);

  @override
  ImageStreamCompleter loadImage(
    CameraIdleImageProvider key,
    ImageDecoderCallback decode,
  ) {
    var cancelled = false;
    var completedRealTile = false;
    void evictIfIncomplete() {
      if (!completedRealTile) {
        PaintingBinding.instance.imageCache.evict(key);
      }
    }

    cancelLoading.whenComplete(() {
      cancelled = true;
      evictIfIncomplete();
    });

    Future<ui.Codec> gatedDecode(
      ui.ImmutableBuffer buffer, {
      ui.TargetImageSizeCallback? getTargetSize,
    }) async {
      if (cancelled || provider.isDisposed) {
        buffer.dispose();
        evictIfIncomplete();
        return _TransparentTileCodec(provider);
      }
      final codec = await decode(buffer, getTargetSize: getTargetSize);
      if (cancelled || provider.isDisposed) {
        codec.dispose();
        evictIfIncomplete();
        return _TransparentTileCodec(provider);
      }
      return _GatedTileCodec(
        codec,
        provider,
        () => cancelled || provider.isDisposed,
        onCompleted: () => completedRealTile = true,
        onCancelled: evictIfIncomplete,
      );
    }

    return inner.loadImage(inner, gatedDecode);
  }

  @override
  bool operator ==(Object other) =>
      other is CameraIdleImageProvider && inner == other.inner;

  @override
  int get hashCode => inner.hashCode;
}

class _GatedTileCodec implements ui.Codec {
  _GatedTileCodec(
    this._inner,
    this._provider,
    this._isCancelled, {
    required this.onCompleted,
    required this.onCancelled,
  });

  final ui.Codec _inner;
  final CameraIdleTileProvider _provider;
  final bool Function() _isCancelled;
  final VoidCallback onCompleted;
  final VoidCallback onCancelled;
  bool _disposed = false;
  bool _decoding = false;

  @override
  int get frameCount => _inner.frameCount;

  @override
  int get repetitionCount => _inner.repetitionCount;

  @override
  Future<ui.FrameInfo> getNextFrame() => _provider._runWhenIdle(
    () async {
      _decoding = true;
      try {
        return await _inner.getNextFrame();
      } finally {
        _decoding = false;
        if (_disposed) _inner.dispose();
      }
    },
    isCancelled: () => _disposed || _isCancelled(),
    onCompleted: onCompleted,
    onCancelled: () {
      onCancelled();
      dispose();
    },
  );

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    if (!_decoding) _inner.dispose();
  }
}

int _effectiveImuStatus(ImuData data) {
  final status = data.gnssState ?? 0;
  if ((status < 1 || status > 5) && data.fusionState == 5) {
    return 6;
  }
  return status;
}

typedef ParsedPositionFileResult = ({
  List<PositionHistoryPoint> points,
  bool hasGga,
  bool hasPpp,
  bool hasImu,
  ImuFileDataset dataset,
});

/// Loads a mixed GGA / PPPSOL / IMU positioning file on a C++20 worker thread.
Future<ParsedPositionFileResult> loadPositionFileNative(
  String path, {
  void Function(int bytesRead)? onProgress,
  bool Function()? isCancelled,
  int maxVisPoints = 12000,
}) async {
  final bindings = RtkCoreBindings.instance;
  final pathPtr = RtkNativeMemory.toNativeUtf8(path).cast<Char>();
  final Pointer<RtkPositionFileJobHandle> job;
  try {
    job = bindings.positionFileJobStart(pathPtr, maxVisPoints);
  } finally {
    RtkNativeMemory.free(pathPtr);
  }
  if (job == nullptr) {
    throw StateError('无法启动 C++ 定位文件解析任务');
  }
  final processedPtr = RtkNativeMemory.alloc<Int64>(8);
  final totalPtr = RtkNativeMemory.alloc<Int64>(8);
  final errPtr = RtkNativeMemory.alloc<Char>(512);
  try {
    while (true) {
      if (isCancelled?.call() == true) {
        bindings.positionFileJobCancel(job);
      }
      final state = bindings.positionFileJobPoll(
        job,
        processedPtr,
        totalPtr,
        errPtr,
        512,
      );
      if (onProgress != null && state == RtkJobState.running) {
        onProgress(processedPtr.value);
      }
      if (state == RtkJobState.done) {
        final resPtr = bindings.positionFileJobTakeResult(job);
        if (resPtr == nullptr) {
          throw StateError('定位文件解析返回空结果');
        }
        try {
          final r = resPtr.ref;
          final points = unpackNativePositionFileResult(resPtr, path);
          final dataset = ImuFileDataset.fromNativeResult(path, r.dataset);
          return (
            points: points,
            hasGga: r.ggaCount > 0,
            hasPpp: r.pppCount > 0,
            hasImu: r.imuCount > 0,
            dataset: dataset,
          );
        } finally {
          bindings.positionFileResultFree(resPtr);
        }
      }
      if (state == RtkJobState.error) {
        throw StateError(RtkNativeMemory.fromNativeCStr(errPtr));
      }
      if (state == RtkJobState.cancelled) {
        throw StateError('定位文件导入已取消');
      }
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
  } finally {
    bindings.positionFileJobDestroy(job);
    RtkNativeMemory.free(processedPtr);
    RtkNativeMemory.free(totalPtr);
    RtkNativeMemory.free(errPtr);
  }
}

Future<ParsedPositionFileResult> _parsePositionFileInWorker(
  String path, {
  required void Function(int bytesRead) onProgress,
}) => loadPositionFileNative(path, onProgress: onProgress);

class _MqttTrajectoryView extends ListBase<TrajectoryPoint>
    implements CompactTrajectoryPoints {
  _MqttTrajectoryView(this._state);

  final _MobilePositioningPageState _state;
  final List<PositionHistoryPoint> _flatPoints = [];
  Uint16List _styleIndices = Uint16List(0);
  final List<TrajectoryStyleSpec> _styles = [];
  int _syncedGeometryRev = -1;
  int _syncedStyleRev = -1;
  int _syncedDetailLevel = -1;

  void sync() {
    final gRev = _state._mqttGeometryRevision;
    final sRev = _state._mqttStyleRevision;
    final detail = _state._trajectoryDetailLevel;
    if (_syncedGeometryRev == gRev &&
        _syncedStyleRev == sRev &&
        _syncedDetailLevel == detail) {
      return;
    }
    _syncedGeometryRev = gRev;
    _syncedStyleRev = sRev;
    _syncedDetailLevel = detail;

    final sizeScale = switch (detail) {
      0 => 0.4,
      1 => 0.65,
      _ => 1.0,
    };
    final fillOpacity = switch (detail) {
      0 => 0.55,
      1 => 0.72,
      _ => 0.88,
    };
    final showOutline = detail == 2;
    final borderColor = showOutline ? Colors.white : Colors.transparent;
    final strokeWidth = showOutline ? 0.5 : 0.0;

    _flatPoints.clear();
    _styles.clear();
    var total = 0;
    for (final entry in _state._mqtt.tracks.entries) {
      if (_state._mqtt.layers.isVisible(entry.key)) {
        total += entry.value.length;
      }
    }
    if (_styleIndices.length < total) {
      _styleIndices = Uint16List(max(256, total));
    }
    var cursor = 0;
    for (final entry in _state._mqtt.tracks.entries) {
      final id = entry.key;
      if (!_state._mqtt.layers.isVisible(id)) continue;
      final styleId = _styles.length;
      _styles.add((
        shape: TrajectoryShape.circle,
        size: 6.0 * sizeScale,
        color: _state._mqtt.layers[id]!.color,
        borderColor: borderColor,
        strokeWidth: strokeWidth,
        fillOpacity: fillOpacity,
      ));
      for (final fix in entry.value.points) {
        _flatPoints.add(fix.position);
        _styleIndices[cursor++] = styleId;
      }
    }
    _state._mqttGeometryToken = Object();
  }

  @override
  int get length => _flatPoints.length;

  @override
  set length(int newLength) =>
      throw UnsupportedError('Cannot resize _MqttTrajectoryView');

  @override
  TrajectoryPoint operator [](int index) {
    final p = _flatPoints[index];
    final spec = _styles[_styleIndices[index]];
    return TrajectoryPoint(
      point: p.location,
      shape: spec.shape,
      size: spec.size,
      color: spec.color,
      borderColor: spec.borderColor,
      strokeWidth: spec.strokeWidth,
      fillOpacity: spec.fillOpacity,
    );
  }

  @override
  void operator []=(int index, TrajectoryPoint value) =>
      throw UnsupportedError('Cannot mutate _MqttTrajectoryView');

  @override
  Object get geometryToken => _state._mqttGeometryToken;

  @override
  int get geometryRevision => _state._mqttGeometryRevision;

  @override
  int get droppedPrefixCount => 0;

  @override
  int get styleRevision => _state._mqttStyleRevision;

  @override
  double latitudeAt(int index) => _flatPoints[index].locationLatitude;

  @override
  double longitudeAt(int index) => _flatPoints[index].locationLongitude;

  @override
  int styleIndexAt(int index) => _styleIndices[index];

  @override
  int get styleCount => _styles.length;

  @override
  TrajectoryStyleSpec styleAt(int styleIndex) => _styles[styleIndex];
}
