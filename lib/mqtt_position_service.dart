import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:ffi';
import 'dart:math';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'map_layer_controller.dart';
import 'mqtt_background_guard.dart';
import 'native/rtk_core_bindings.dart';
import 'native/rtk_ffi_memory.dart';
import 'position_data.dart';
import 'mqtt_position_archive.dart';

enum MqttPositionConnection {
  disconnected,
  connecting,
  connected,
  reconnecting,
  failed,
}

class MqttPositionSettings {
  const MqttPositionSettings({
    this.host = '121.37.254.162',
    this.port = 1883,
    this.topic = 'app',
    this.username = '',
    this.password = '',
    this.tls = false,
  });
  final String host;
  final int port;
  final String topic;
  final String username;
  final String password;
  final bool tls;
}

class MqttPositionFix {
  const MqttPositionFix({
    required this.deviceId,
    required this.position,
    required this.gga,
    required this.receivedAt,
    this.sendTime,
  });
  final String deviceId;
  final PositionHistoryPoint position;
  final String gga;
  final DateTime receivedAt;
  final DateTime? sendTime;

  static final Pointer<RtkMqttParsedFixStruct> _fixScratch =
      RtkNativeMemory.alloc<RtkMqttParsedFixStruct>(
        sizeOf<RtkMqttParsedFixStruct>(),
      );
  static Pointer<Uint8> _payloadScratch = RtkNativeMemory.alloc<Uint8>(2048);
  static int _payloadScratchCap = 2048;

  static MqttPositionFix? parse(String payload, {DateTime? receivedAt}) {
    final len = payload.length;
    if (len == 0 || len > 16384) return null;
    var ascii = true;
    for (var i = 0; i < len; i++) {
      if (payload.codeUnitAt(i) > 0x7F) {
        ascii = false;
        break;
      }
    }
    final int byteLen;
    if (ascii) {
      if (len > _payloadScratchCap) {
        RtkNativeMemory.free(_payloadScratch);
        _payloadScratchCap = max(2048, len * 2);
        _payloadScratch = RtkNativeMemory.alloc<Uint8>(_payloadScratchCap);
      }
      final view = _payloadScratch.asTypedList(len);
      for (var i = 0; i < len; i++) {
        view[i] = payload.codeUnitAt(i);
      }
      byteLen = len;
    } else {
      final bytes = utf8.encode(payload);
      byteLen = bytes.length;
      if (byteLen > 16384) return null;
      if (byteLen > _payloadScratchCap) {
        RtkNativeMemory.free(_payloadScratch);
        _payloadScratchCap = max(2048, byteLen * 2);
        _payloadScratch = RtkNativeMemory.alloc<Uint8>(_payloadScratchCap);
      }
      _payloadScratch.asTypedList(byteLen).setRange(0, byteLen, bytes);
    }
    final rc = RtkCoreBindings.instance.mqttParseFix(
      _payloadScratch.cast<Char>(),
      byteLen,
      _fixScratch,
    );
    if (rc != RtkStatus.ok) return null;
    final r = _fixScratch.ref;
    if (r.valid == 0) return null;
    final pos = positionPointFromNativeStruct(r.pos);
    if (pos == null) return null;
    return MqttPositionFix(
      deviceId: RtkNativeMemory.fromNativeUtf8Fixed(r.deviceId, 132),
      position: pos,
      gga: RtkNativeMemory.fromNativeUtf8Fixed(r.gga, 1028),
      receivedAt: receivedAt ?? DateTime.now(),
      sendTime: r.hasSendTime != 0
          ? DateTime.fromMicrosecondsSinceEpoch(r.sendTimeMicros, isUtc: true)
          : null,
    );
  }
}

class MqttDeviceTrack {
  MqttDeviceTrack._(this._service, this._slot, this.deviceId);

  static final Pointer<Int32> _lenScratch = RtkNativeMemory.alloc<Int32>(4);
  static final Pointer<Uint64> _revScratch = RtkNativeMemory.alloc<Uint64>(8);
  static final Pointer<RtkMqttStoredFixStruct> _latestScratch =
      RtkNativeMemory.alloc<RtkMqttStoredFixStruct>(
        sizeOf<RtkMqttStoredFixStruct>(),
      );
  static final Pointer<Pointer<RtkMqttStoredFixStruct>> _ptsPtrScratch =
      RtkNativeMemory.alloc<Pointer<RtkMqttStoredFixStruct>>(8);
  static final Pointer<Int32> _ptsCntScratch = RtkNativeMemory.alloc<Int32>(4);

  final MqttPositionService _service;
  final int _slot;
  final String deviceId;
  int _cachedLatestRev = -1;
  MqttPositionFix? _cachedLatest;
  int _cachedPointsRev = -1;
  List<MqttPositionFix> _cachedPoints = const [];

  void _invalidateCache() {
    _cachedLatestRev = -1;
    _cachedLatest = null;
    _cachedPointsRev = -1;
    _cachedPoints = const [];
  }

  MqttPositionFix? _materializeFix(RtkMqttStoredFixStruct f) {
    final pos = positionPointFromNativeStruct(f.pos);
    if (pos == null) return null;
    final gga = (f.ggaLen > 0 && f.ggaPtr != nullptr)
        ? RtkNativeMemory.fromNativeCStr(f.ggaPtr, f.ggaLen)
        : '';
    return MqttPositionFix(
      deviceId: deviceId,
      position: pos,
      gga: gga,
      receivedAt: DateTime.fromMicrosecondsSinceEpoch(f.receivedAtUs),
      sendTime: f.hasSendTime != 0
          ? DateTime.fromMicrosecondsSinceEpoch(f.sendTimeUs, isUtc: true)
          : null,
    );
  }

  int _readMeta() {
    final store = _service._store;
    if (_service._disposed || store == nullptr) return -1;
    final rc = RtkCoreBindings.instance.mqttStoreDeviceMeta(
      store,
      _slot,
      _lenScratch,
      _revScratch,
    );
    return rc == RtkStatus.ok ? _revScratch.value : -1;
  }

  int get length {
    final rev = _readMeta();
    return rev < 0 ? 0 : _lenScratch.value;
  }

  MqttPositionFix? get latest {
    final rev = _readMeta();
    if (rev < 0 || _lenScratch.value == 0) {
      _cachedLatestRev = rev;
      _cachedLatest = null;
      return null;
    }
    if (_cachedLatestRev == rev) return _cachedLatest;
    final rc = RtkCoreBindings.instance.mqttStoreDeviceLatest(
      _service._store,
      _slot,
      _latestScratch,
    );
    _cachedLatestRev = rev;
    return _cachedLatest =
        rc == RtkStatus.ok ? _materializeFix(_latestScratch.ref) : null;
  }

  Iterable<MqttPositionFix> get points {
    final rev = _readMeta();
    if (rev < 0 || _lenScratch.value == 0) {
      _cachedPointsRev = rev;
      _cachedPoints = const [];
      return const [];
    }
    if (_cachedPointsRev == rev) return _cachedPoints;
    final rc = RtkCoreBindings.instance.mqttStoreDevicePoints(
      _service._store,
      _slot,
      _ptsPtrScratch,
      _ptsCntScratch,
    );
    if (rc != RtkStatus.ok || _ptsCntScratch.value <= 0) {
      _cachedPointsRev = rev;
      _cachedPoints = const [];
      return const [];
    }
    final count = _ptsCntScratch.value;
    final arr = _ptsPtrScratch.value;
    final list = <MqttPositionFix>[];
    for (var i = 0; i < count; i++) {
      final fix = _materializeFix(arr[i]);
      if (fix != null) list.add(fix);
    }
    _cachedPointsRev = rev;
    return _cachedPoints = List<MqttPositionFix>.unmodifiable(list);
  }
}

/// Receives JSON positions without publishing commands or owning map widgets.
/// Parsing, deduplication, out-of-order rejection, LRU device eviction, global
/// oldest-timestamp eviction, and JSONL formatting run inside C++20 `RtkMqttStore`.
class MqttPositionService extends ChangeNotifier {
  MqttPositionService({
    this.maxPointsPerDevice = 5000,
    this.maxTotalPoints = 20000,
    this.maxDevices = 64,
    this.keepAliveSeconds = 20,
    this.pingTimeoutSeconds = 10,
    this.connectTimeout = const Duration(seconds: 10),
    this.subscribeTimeout = const Duration(seconds: 10),
    Duration Function(int attempt)? reconnectDelay,
    DateTime Function()? clock,
    MqttBackgroundGuard? backgroundGuard,
    MqttPositionArchive? archive,
  }) : assert(maxPointsPerDevice > 0),
       assert(maxTotalPoints > 0),
       assert(maxDevices > 0),
       assert(keepAliveSeconds > 0),
       assert(pingTimeoutSeconds > 0),
       _reconnectDelay = reconnectDelay ?? _defaultReconnectDelay,
       _clock = clock ?? DateTime.now,
       _backgroundGuard = backgroundGuard ?? MqttBackgroundGuard.platform(),
       archive = archive ?? MqttPositionArchive(),
       _store = RtkCoreBindings.instance.mqttStoreCreate(
         maxPointsPerDevice,
         maxTotalPoints,
         maxDevices,
       ) {
    if (_store == nullptr) {
      throw StateError('Failed to allocate native RtkMqttStore');
    }
    _ingestPtr = RtkNativeMemory.alloc<RtkMqttIngestSummaryStruct>(
      sizeOf<RtkMqttIngestSummaryStruct>(),
    );
    backgroundStatus = MqttBackgroundStatus(
      supported: _backgroundGuard.isSupported,
      nativeTransport: _backgroundGuard.supportsNativeTransport,
    );
    this.archive.addListener(_archiveUpdated);
    _backgroundEvents = _backgroundGuard.events.listen(_handleBackgroundEvent);
    if (_backgroundGuard.supportsNativeTransport) {
      _nativeStateSub = _backgroundGuard.nativeStates.listen(
        _handleNativeStateUpdate,
      );
      _nativeMessageSub = _backgroundGuard.nativeMessages.listen(
        _handleNativeMessage,
      );
      unawaited(syncFromNativeService());
    }
  }

  static Duration _defaultReconnectDelay(int attempt) =>
      Duration(seconds: min(15, 1 << (attempt - 1).clamp(0, 4)));

  static const _notificationTitle = 'RTK Manager · MQTT 接收';

  final MqttPositionArchive archive;
  void _archiveUpdated() {
    if (!_disposed) notifyListeners();
  }

  final int maxPointsPerDevice;
  final int maxTotalPoints;
  final int maxDevices;
  final int keepAliveSeconds;
  final int pingTimeoutSeconds;
  final Duration connectTimeout;
  final Duration subscribeTimeout;
  final Duration Function(int attempt) _reconnectDelay;
  final DateTime Function() _clock;
  final MqttBackgroundGuard _backgroundGuard;
  late final StreamSubscription<MqttBackgroundEvent> _backgroundEvents;
  StreamSubscription<MqttNativeStateUpdate>? _nativeStateSub;
  StreamSubscription<MqttNativeMessage>? _nativeMessageSub;
  MqttBackgroundStatus backgroundStatus = const MqttBackgroundStatus();
  int _totalPoints = 0;
  int get cachedPoints => _totalPoints;
  int evictedPoints = 0;
  int evictedDevices = 0;
  int reconnectCount = 0;
  String? lastDisconnectReason;
  final MapLayerController layers = MapLayerController();
  final Map<String, MqttDeviceTrack> _tracks = {};
  final Map<int, MqttDeviceTrack> _slotTracks = {};
  String? _lastTrackKey;
  Map<String, MqttDeviceTrack> get tracks => UnmodifiableMapView(_tracks);
  MqttPositionSettings settings = const MqttPositionSettings();
  MqttPositionConnection connection = MqttPositionConnection.disconnected;
  String? error;
  int receivedMessages = 0;
  int ignoredMessages = 0;
  final Pointer<RtkMqttStoreHandle> _store;
  late final Pointer<RtkMqttIngestSummaryStruct> _ingestPtr;
  Pointer<RtkMqttClientHandle>? _nativeClient;
  Pointer<RtkMqttEventBatchStruct>? _mqttBatchPtr;
  Timer? _mqttPollTimer;
  Timer? _reconnectTimer;
  Timer? _notificationThrottle;
  bool _shouldStayConnected = false;
  bool _hasConnectedOnce = false;
  int _connectionGeneration = 0;
  int _reconnectAttempt = 0;
  DateTime? _lastActivityAt;
  DateTime? get lastActivityAt => _lastActivityAt;
  bool get usingNativeTransport => _backgroundGuard.supportsNativeTransport;
  int _nativeSessionId = 0;
  int _lastNativeSeq = 0;
  int _lastArchivedNativeSeq = 0;
  int _lastAckedSeq = 0;
  bool _drainingNative = false;
  bool _drainAgain = false;
  DateTime? _lastNotificationAt;
  bool _backgroundRunningRequested = false;
  bool _disposed = false;

  bool get isActive => [
    MqttPositionConnection.connecting,
    MqttPositionConnection.connected,
    MqttPositionConnection.reconnecting,
  ].contains(connection);

  String get statusLabel => switch (connection) {
    MqttPositionConnection.disconnected => '未连接',
    MqttPositionConnection.connecting => '连接 / 订阅中',
    MqttPositionConnection.connected => '已连接',
    MqttPositionConnection.reconnecting => '正在重连',
    MqttPositionConnection.failed => '连接失败',
  };

  void _handleBackgroundEvent(MqttBackgroundEvent event) {
    if (_disposed) return;
    switch (event) {
      case MqttBackgroundEvent.stopRequested:
        if (isActive || _shouldStayConnected) {
          disconnect();
        }
        break;
      case MqttBackgroundEvent.networkAvailable:
        handleNetworkAvailable();
        break;
      case MqttBackgroundEvent.networkLost:
        handleNetworkLost();
        break;
    }
  }

  Future<void> refreshBackgroundStatus() async {
    if (_disposed || !_backgroundGuard.isSupported) return;
    if (usingNativeTransport) {
      await syncFromNativeService();
      return;
    }
    final next = await _backgroundGuard.refreshStatus();
    if (_disposed || next == backgroundStatus) return;
    backgroundStatus = next;
    notifyListeners();
  }

  Future<void> requestIgnoreBatteryOptimizations() async {
    if (_disposed || !_backgroundGuard.isSupported) return;
    await _backgroundGuard.requestIgnoreBatteryOptimizations();
  }

  Future<void> openNotificationSettings() async {
    if (_disposed || !_backgroundGuard.isSupported) return;
    await _backgroundGuard.openNotificationSettings();
  }

  Future<void> openOemBackgroundSettings() async {
    if (_disposed || !_backgroundGuard.isSupported) return;
    await _backgroundGuard.openOemBackgroundSettings();
  }

  MqttPositionConnection _parseNativeConnection(String raw) => switch (raw) {
    'connecting' => MqttPositionConnection.connecting,
    'connected' => MqttPositionConnection.connected,
    'reconnecting' => MqttPositionConnection.reconnecting,
    'failed' => MqttPositionConnection.failed,
    _ => MqttPositionConnection.disconnected,
  };

  void _applyNativeSnapshot(MqttNativeSnapshot snapshot) {
    backgroundStatus = snapshot.status;
    final sessionChanged = snapshot.sessionId != _nativeSessionId;
    if (sessionChanged) {
      _nativeSessionId = snapshot.sessionId;
      _lastNativeSeq = 0;
      _lastArchivedNativeSeq = snapshot.lastArchivedSeq;
      _lastAckedSeq = snapshot.lastArchivedSeq;
    } else if (snapshot.lastArchivedSeq > _lastArchivedNativeSeq) {
      _lastArchivedNativeSeq = snapshot.lastArchivedSeq;
    }
    final cfg = snapshot.configMap;
    if (cfg != null &&
        (snapshot.connection == 'connecting' ||
            snapshot.connection == 'connected' ||
            snapshot.connection == 'reconnecting' ||
            snapshot.connection == 'failed')) {
      final host = cfg['host'];
      final port = cfg['port'];
      final topic = cfg['topic'];
      if (host is String && port is num && topic is String) {
        settings = MqttPositionSettings(
          host: host,
          port: port.toInt(),
          topic: topic,
          username: (cfg['username'] as String?) ?? '',
          password: (cfg['password'] as String?) ?? '',
          tls: cfg['tls'] == true,
        );
      }
    }
    connection = _parseNativeConnection(snapshot.connection);
    error = snapshot.error;
    reconnectCount = snapshot.reconnectCount;
    _reconnectAttempt = snapshot.reconnectAttempt;
    if (snapshot.lastDisconnectReason != null) {
      lastDisconnectReason = snapshot.lastDisconnectReason;
    }
    if (snapshot.lastMessageAtMs > 0) {
      _lastActivityAt = DateTime.fromMillisecondsSinceEpoch(
        snapshot.lastMessageAtMs,
      );
    }
    _shouldStayConnected =
        connection == MqttPositionConnection.connecting ||
        connection == MqttPositionConnection.connected ||
        connection == MqttPositionConnection.reconnecting;
    notifyListeners();
  }

  Future<void> syncFromNativeService() async {
    if (_disposed || !usingNativeTransport) return;
    final snapshot = await _backgroundGuard.getNativeSnapshot();
    if (_disposed || snapshot == null) return;
    _applyNativeSnapshot(snapshot);
    if (snapshot.lastSeq > _lastNativeSeq) {
      await _drainMissedNativeMessages();
    }
  }

  void _handleNativeStateUpdate(MqttNativeStateUpdate update) {
    if (_disposed) return;
    if (update.sessionId != _nativeSessionId) {
      _nativeSessionId = update.sessionId;
      _lastNativeSeq = 0;
      _lastArchivedNativeSeq = 0;
      _lastAckedSeq = 0;
    }
    connection = _parseNativeConnection(update.connection);
    error = update.error;
    _reconnectAttempt = update.reconnectAttempt;
    reconnectCount = update.reconnectCount;
    if (update.lastDisconnectReason != null) {
      lastDisconnectReason = update.lastDisconnectReason;
    }
    _shouldStayConnected =
        connection == MqttPositionConnection.connecting ||
        connection == MqttPositionConnection.connected ||
        connection == MqttPositionConnection.reconnecting;
    backgroundStatus = MqttBackgroundStatus(
      supported: backgroundStatus.supported,
      running: update.running,
      ignoringBatteryOptimizations:
          backgroundStatus.ignoringBatteryOptimizations,
      notificationsGranted: backgroundStatus.notificationsGranted,
      manufacturer: backgroundStatus.manufacturer,
      nativeTransport: backgroundStatus.nativeTransport,
    );
    notifyListeners();
  }

  void _handleNativeMessage(MqttNativeMessage msg) {
    if (_disposed) return;
    if (msg.sessionId != _nativeSessionId) {
      _nativeSessionId = msg.sessionId;
      _lastNativeSeq = 0;
      _lastArchivedNativeSeq = 0;
      _lastAckedSeq = 0;
    }
    if (msg.seq <= _lastNativeSeq) return;
    if (msg.seq > _lastNativeSeq + 1) {
      unawaited(_drainMissedNativeMessages());
      return;
    }
    _ingestNativeMessage(msg);
    _ackNativeIfNeeded(msg.sessionId, msg.seq);
  }

  void _ingestNativeMessage(MqttNativeMessage msg) {
    _lastNativeSeq = msg.seq;
    final receivedAt = DateTime.fromMillisecondsSinceEpoch(msg.receivedAtMs);
    _lastActivityAt = receivedAt;
    final shouldArchive = msg.seq > _lastArchivedNativeSeq;
    ingestPayload(
      msg.payload,
      receivedAt: receivedAt,
      archiveRecord: shouldArchive,
    );
  }

  void _ackNativeIfNeeded(int sessionId, int seq, {bool force = false}) {
    if (seq <= _lastAckedSeq) return;
    if (!force && seq - _lastAckedSeq < 20) return;
    _lastAckedSeq = seq;
    if (seq > _lastArchivedNativeSeq) _lastArchivedNativeSeq = seq;
    unawaited(
      _backgroundGuard.ackNativeArchivedSeq(sessionId: sessionId, seq: seq),
    );
  }

  Future<void> _drainMissedNativeMessages() async {
    if (_disposed || !usingNativeTransport) return;
    if (_drainingNative) {
      _drainAgain = true;
      return;
    }
    _drainingNative = true;
    try {
      do {
        _drainAgain = false;
        var hasMore = true;
        while (hasMore && !_disposed) {
          final result = await _backgroundGuard.drainNativeMessages(
            sinceSeq: _lastNativeSeq,
            limit: 500,
          );
          if (_disposed || result == null) break;
          if (result.sessionId != _nativeSessionId) {
            _nativeSessionId = result.sessionId;
            _lastNativeSeq = 0;
            _lastArchivedNativeSeq = 0;
            _lastAckedSeq = 0;
          }
          for (final msg in result.messages) {
            if (msg.seq > _lastNativeSeq) {
              _ingestNativeMessage(msg);
            }
          }
          if (result.lastSeq > _lastNativeSeq) {
            _lastNativeSeq = result.lastSeq;
          }
          hasMore = result.hasMore;
        }
        if (_nativeSessionId > 0 && _lastNativeSeq > _lastAckedSeq) {
          _ackNativeIfNeeded(_nativeSessionId, _lastNativeSeq, force: true);
        }
      } while (_drainAgain && !_disposed);
    } finally {
      _drainingNative = false;
    }
  }

  Future<void> _resumeNative() async {
    await _backgroundGuard.pokeNativeWatchdog();
    await syncFromNativeService();
    await _drainMissedNativeMessages();
  }

  Future<void> handleAppPaused() async {
    if (_disposed) return;
    await archive.flush();
    if (usingNativeTransport &&
        _nativeSessionId > 0 &&
        _lastNativeSeq > _lastAckedSeq) {
      _ackNativeIfNeeded(_nativeSessionId, _lastNativeSeq, force: true);
    }
  }

  void handleAppResumed() {
    if (_disposed) return;
    if (usingNativeTransport) {
      unawaited(_resumeNative());
      return;
    }
    unawaited(refreshBackgroundStatus());
    if (!_shouldStayConnected) return;
    if (connection == MqttPositionConnection.reconnecting) {
      _scheduleReconnect(immediate: true, reason: '返回前台触发重连');
      return;
    }
    if (connection == MqttPositionConnection.connected) {
      final stale =
          _nativeClient == null ||
          (_lastActivityAt != null &&
              _clock().difference(_lastActivityAt!) >=
                  Duration(seconds: keepAliveSeconds + pingTimeoutSeconds));
      if (stale) {
        _scheduleReconnect(immediate: true, reason: '返回前台检测到连接陈旧');
      }
    }
  }

  void handleNetworkAvailable() {
    if (_disposed || !_shouldStayConnected || usingNativeTransport) return;
    if (connection == MqttPositionConnection.reconnecting ||
        connection == MqttPositionConnection.connected) {
      _scheduleReconnect(immediate: true, reason: '网络已切换');
    }
  }

  void handleNetworkLost() {
    if (_disposed || !_shouldStayConnected || usingNativeTransport) return;
    if (connection == MqttPositionConnection.connected) {
      _scheduleReconnect(reason: '网络已断开');
    }
  }

  String _notificationBody() => switch (connection) {
    MqttPositionConnection.connected =>
      _tracks.isNotEmpty
          ? '已连接 · ${_tracks.length} 台设备 · 已收 $receivedMessages 条（最新：${_tracks.keys.last}）'
          : '已连接 · 监听主题 ${settings.topic}',
    MqttPositionConnection.connecting =>
      '正在连接 ${settings.host}:${settings.port}',
    MqttPositionConnection.reconnecting => '连接中断，正在重连（第 $_reconnectAttempt 次）',
    MqttPositionConnection.failed => error ?? '连接失败',
    MqttPositionConnection.disconnected => '已断开',
  };

  Future<void> _startBackgroundGuard() async {
    if (_disposed || !_backgroundGuard.isSupported) return;
    _backgroundRunningRequested = true;
    _lastNotificationAt = _clock();
    final status = await _backgroundGuard.start(
      title: _notificationTitle,
      text: _notificationBody(),
    );
    if (_disposed || !_shouldStayConnected) {
      _backgroundRunningRequested = false;
      await _backgroundGuard.stop();
      return;
    }
    backgroundStatus = status;
    notifyListeners();
  }

  void _scheduleNotificationUpdate({bool force = false}) {
    if (_disposed ||
        !_backgroundGuard.isSupported ||
        !_backgroundRunningRequested) {
      return;
    }
    const minInterval = Duration(seconds: 2);
    final now = _clock();
    if (force ||
        _lastNotificationAt == null ||
        now.difference(_lastNotificationAt!) >= minInterval) {
      _notificationThrottle?.cancel();
      _notificationThrottle = null;
      _lastNotificationAt = now;
      unawaited(
        _backgroundGuard.update(
          title: _notificationTitle,
          text: _notificationBody(),
        ),
      );
      return;
    }
    if (_notificationThrottle?.isActive == true) return;
    final remaining = minInterval - now.difference(_lastNotificationAt!);
    _notificationThrottle = Timer(remaining, () {
      _notificationThrottle = null;
      if (_disposed || !_backgroundRunningRequested) return;
      _lastNotificationAt = _clock();
      unawaited(
        _backgroundGuard.update(
          title: _notificationTitle,
          text: _notificationBody(),
        ),
      );
    });
  }

  Future<void> _stopBackgroundGuard() async {
    _notificationThrottle?.cancel();
    _notificationThrottle = null;
    _lastNotificationAt = null;
    if (!_backgroundRunningRequested) return;
    _backgroundRunningRequested = false;
    if (_backgroundGuard.isSupported) {
      await _backgroundGuard.stop();
      if (!_disposed) {
        backgroundStatus = MqttBackgroundStatus(
          supported: backgroundStatus.supported,
          running: false,
          ignoringBatteryOptimizations:
              backgroundStatus.ignoringBatteryOptimizations,
          notificationsGranted: backgroundStatus.notificationsGranted,
        );
        notifyListeners();
      }
    }
  }

  bool _isFatalConnackCode(int code) => code >= 1 && code <= 5;

  String _connackReason(int code) => switch (code) {
    1 => 'unacceptedProtocolVersion',
    2 => 'identifierRejected',
    3 => 'brokerUnavailable',
    4 => 'badUsernameOrPassword',
    5 => 'notAuthorized',
    _ => '未知原因 ($code)',
  };

  Future<void> connect(MqttPositionSettings value) async {
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    _closeClient();
    settings = value;
    error = null;
    lastDisconnectReason = null;
    reconnectCount = 0;
    _shouldStayConnected = true;
    _hasConnectedOnce = false;
    _reconnectAttempt = 0;
    _lastActivityAt = null;
    connection = MqttPositionConnection.connecting;
    notifyListeners();
    if (usingNativeTransport) {
      _lastNativeSeq = 0;
      _lastArchivedNativeSeq = 0;
      _lastAckedSeq = 0;
      try {
        final snapshot = await _backgroundGuard.connectNative(
          MqttNativeConnectRequest(
            host: value.host,
            port: value.port,
            topic: value.topic,
            username: value.username,
            password: value.password,
            tls: value.tls,
            keepAliveSeconds: keepAliveSeconds,
            pingTimeoutSeconds: pingTimeoutSeconds,
            connectTimeoutMs: connectTimeout.inMilliseconds,
            subscribeTimeoutMs: subscribeTimeout.inMilliseconds,
          ),
        );
        if (_disposed) return;
        if (snapshot == null) {
          _fail('无法启动后台 MQTT 服务，请检查应用权限。');
          return;
        }
        _applyNativeSnapshot(snapshot);
      } on PlatformException catch (e) {
        if (!_disposed) {
          _fail(e.message ?? '无法启动后台 MQTT 服务，请检查应用权限。');
        }
      }
      return;
    }
    unawaited(_startBackgroundGuard());
    await _openConnection(isReconnect: false);
  }

  Future<void> _openConnection({required bool isReconnect}) async {
    if (_disposed || !_shouldStayConnected) return;
    _closeClient();
    final generation = ++_connectionGeneration;
    final id =
        'rtkm_${DateTime.now().microsecondsSinceEpoch.toRadixString(36)}_${Random.secure().nextInt(65536).toRadixString(36)}';
    final client = RtkCoreBindings.instance.mqttClientCreate();
    if (client == nullptr) {
      if (!isReconnect && !_hasConnectedOnce) {
        _fail('无法初始化 MQTT 客户端。');
      } else {
        _scheduleReconnect(reason: 'MQTT 客户端创建失败');
      }
      return;
    }
    _nativeClient = client;
    _mqttBatchPtr ??= RtkNativeMemory.alloc<RtkMqttEventBatchStruct>(
      sizeOf<RtkMqttEventBatchStruct>(),
    );

    final rc = withRtkArena((arena) {
      return RtkCoreBindings.instance.mqttClientConnect(
        client,
        arena.toUtf8(settings.host),
        settings.port,
        arena.toUtf8(id),
        arena.toUtf8(settings.topic),
        arena.toUtf8(settings.username),
        arena.toUtf8(settings.password),
        settings.tls ? 1 : 0,
        keepAliveSeconds,
        pingTimeoutSeconds,
        connectTimeout.inMilliseconds,
        subscribeTimeout.inMilliseconds,
      );
    });
    if (rc != RtkStatus.ok) {
      _closeClient();
      if (!isReconnect && !_hasConnectedOnce) {
        _fail('无法连接 MQTT，请检查地址、端口、TLS 和账号。');
      } else {
        _scheduleReconnect(reason: 'MQTT 启动失败 ($rc)');
      }
      return;
    }

    _mqttPollTimer = Timer.periodic(const Duration(milliseconds: 10), (_) {
      if (_disposed ||
          generation != _connectionGeneration ||
          _nativeClient != client) {
        return;
      }
      final batchPtr = _mqttBatchPtr!;
      if (RtkCoreBindings.instance.mqttClientPoll(client, batchPtr) !=
          RtkStatus.ok) {
        return;
      }
      final batch = batchPtr.ref;
      if (batch.count <= 0 || batch.events == nullptr) return;
      for (var i = 0; i < batch.count; i++) {
        if (_disposed ||
            generation != _connectionGeneration ||
            _nativeClient != client) {
          return;
        }
        final ev = batch.events[i];
        final dataStr = (ev.dataLength > 0 && batch.dataBuf != nullptr)
            ? RtkNativeMemory.fromNativeCStr(
                batch.dataBuf + ev.dataOffset,
                ev.dataLength,
              )
            : '';
        switch (ev.type) {
          case RtkMqttEventType.subscribed:
            _hasConnectedOnce = true;
            _reconnectAttempt = 0;
            _lastActivityAt = _clock();
            connection = MqttPositionConnection.connected;
            error = null;
            _scheduleNotificationUpdate(force: true);
            notifyListeners();
          case RtkMqttEventType.subscribeFailed:
            _fail('服务器拒绝订阅，请检查主题和账号权限。');
            return;
          case RtkMqttEventType.subscribeTimeout:
            if (!isReconnect && !_hasConnectedOnce) {
              _fail('主题订阅超时，请检查主题和访问权限。');
            } else {
              _scheduleReconnect(reason: '订阅响应超时 (SUBACK)');
            }
            return;
          case RtkMqttEventType.connectRejected:
            if (_isFatalConnackCode(ev.code) ||
                (!isReconnect && !_hasConnectedOnce)) {
              _fail('连接被拒绝：${_connackReason(ev.code)}');
            } else {
              _scheduleReconnect(reason: '连接被拒绝：${_connackReason(ev.code)}');
            }
            return;
          case RtkMqttEventType.connectError:
            if (!isReconnect && !_hasConnectedOnce) {
              _fail('无法连接 MQTT，请检查地址、端口、TLS 和账号。');
            } else {
              _scheduleReconnect(
                reason: dataStr.isEmpty ? 'MQTT 连接错误' : dataStr,
              );
            }
            return;
          case RtkMqttEventType.disconnected:
            if (_shouldStayConnected && _hasConnectedOnce) {
              _scheduleReconnect(
                reason: dataStr.isEmpty ? '连接断开或心跳超时' : dataStr,
              );
            } else if (_shouldStayConnected) {
              _fail('连接已断开，请重新连接。');
            }
            return;
          case RtkMqttEventType.pong:
            _lastActivityAt = _clock();
          case RtkMqttEventType.message:
            _lastActivityAt = _clock();
            if (ev.dataLength > 0 && batch.dataBuf != nullptr) {
              _ingestNativeUtf8(
                batch.dataBuf + ev.dataOffset,
                ev.dataLength,
                receivedAt: _lastActivityAt,
                archiveRecord: true,
              );
            }
        }
      }
    });
  }

  void _scheduleReconnect({bool immediate = false, String? reason}) {
    if (_disposed || !_shouldStayConnected) return;
    _closeClient();
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    reconnectCount++;
    if (reason != null && reason.isNotEmpty) {
      lastDisconnectReason = reason;
    }
    if (!immediate) {
      _reconnectAttempt++;
    } else if (_reconnectAttempt == 0) {
      _reconnectAttempt = 1;
    }
    connection = MqttPositionConnection.reconnecting;
    error = null;
    _scheduleNotificationUpdate(force: true);
    notifyListeners();

    final delay = immediate ? Duration.zero : _reconnectDelay(_reconnectAttempt);
    if (delay == Duration.zero) {
      unawaited(_openConnection(isReconnect: true));
      return;
    }
    _reconnectTimer = Timer(delay, () {
      _reconnectTimer = null;
      if (_disposed || !_shouldStayConnected) return;
      unawaited(_openConnection(isReconnect: true));
    });
  }

  bool _ingestNativeUtf8(
    Pointer<Char> ptr,
    int byteLen, {
    DateTime? receivedAt,
    bool archiveRecord = true,
  }) {
    if (_disposed) return false;
    final recvTime = receivedAt ?? DateTime.now();
    final recvUs = recvTime.toUtc().microsecondsSinceEpoch;
    final rc = RtkCoreBindings.instance.mqttStoreIngest(
      _store,
      ptr,
      byteLen,
      recvUs,
      archiveRecord ? 1 : 0,
      _ingestPtr,
    );
    if (rc != RtkStatus.ok) return false;
    final res = _ingestPtr.ref;
    receivedMessages = res.receivedMessages;
    ignoredMessages = res.ignoredMessages;
    _totalPoints = res.totalPoints;
    evictedPoints = res.evictedPoints;
    evictedDevices = res.evictedDevices;
    if (res.accepted == 0) {
      notifyListeners();
      return false;
    }

    if (archiveRecord && res.jsonlLen > 0 && res.jsonlLine != nullptr) {
      archive.recordRawJsonl(
        RtkNativeMemory.fromNativeCStr(res.jsonlLine, res.jsonlLen),
        recvTime,
      );
    }

    final slot = res.deviceSlot;
    if (res.isNewDevice != 0 && res.deviceId != nullptr && res.deviceIdLen > 0) {
      final devId = RtkNativeMemory.fromNativeCStr(
        res.deviceId,
        res.deviceIdLen,
      );
      final track = MqttDeviceTrack._(this, slot, devId);
      _tracks[devId] = track;
      _slotTracks[slot] = track;
      _lastTrackKey = devId;
      layers.ensureLayer(devId);
    } else if (res.movedToTail != 0) {
      final existing = _slotTracks[slot];
      if (existing != null && existing.deviceId != _lastTrackKey) {
        _tracks.remove(existing.deviceId);
        _tracks[existing.deviceId] = existing;
        _lastTrackKey = existing.deviceId;
      }
    }

    if (res.hasEvictedDevice != 0) {
      final evicted = _slotTracks.remove(res.evictedSlot);
      if (evicted != null) {
        evicted._invalidateCache();
        _tracks.remove(evicted.deviceId);
        layers.removeLayer(evicted.deviceId);
        if (_lastTrackKey == evicted.deviceId) {
          _lastTrackKey = _tracks.isEmpty ? null : _tracks.keys.last;
        }
      }
    }

    _scheduleNotificationUpdate();
    notifyListeners();
    return true;
  }

  /// Accepts the exact UTF-8 JSON payload from a subscribed MQTT publication.
  bool ingestPayload(
    String payload, {
    DateTime? receivedAt,
    bool archiveRecord = true,
  }) {
    if (_disposed) return false;
    final len = payload.length;
    var ascii = true;
    for (var i = 0; i < len; i++) {
      if (payload.codeUnitAt(i) > 0x7F) {
        ascii = false;
        break;
      }
    }
    final int byteLen;
    if (ascii) {
      if (len > MqttPositionFix._payloadScratchCap) {
        RtkNativeMemory.free(MqttPositionFix._payloadScratch);
        MqttPositionFix._payloadScratchCap = max(2048, len * 2);
        MqttPositionFix._payloadScratch = RtkNativeMemory.alloc<Uint8>(
          MqttPositionFix._payloadScratchCap,
        );
      }
      final view = MqttPositionFix._payloadScratch.asTypedList(len);
      for (var i = 0; i < len; i++) {
        view[i] = payload.codeUnitAt(i);
      }
      byteLen = len;
    } else {
      final bytes = utf8.encode(payload);
      byteLen = bytes.length;
      if (byteLen > MqttPositionFix._payloadScratchCap) {
        RtkNativeMemory.free(MqttPositionFix._payloadScratch);
        MqttPositionFix._payloadScratchCap = max(2048, byteLen * 2);
        MqttPositionFix._payloadScratch = RtkNativeMemory.alloc<Uint8>(
          MqttPositionFix._payloadScratchCap,
        );
      }
      MqttPositionFix._payloadScratch
          .asTypedList(byteLen)
          .setRange(0, byteLen, bytes);
    }
    return _ingestNativeUtf8(
      MqttPositionFix._payloadScratch.cast<Char>(),
      byteLen,
      receivedAt: receivedAt,
      archiveRecord: archiveRecord,
    );
  }

  void clearTracks() {
    RtkCoreBindings.instance.mqttStoreClear(_store);
    for (final track in _tracks.values) {
      track._invalidateCache();
    }
    _totalPoints = 0;
    evictedPoints = evictedDevices = 0;
    receivedMessages = ignoredMessages = 0;
    // Keep layer identities, colors and visibility for the continuing stream.
    notifyListeners();
  }

  void _fail(String message) {
    _shouldStayConnected = false;
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    _closeClient();
    unawaited(_stopBackgroundGuard());
    error = message;
    connection = MqttPositionConnection.failed;
    notifyListeners();
  }

  void disconnect() {
    _shouldStayConnected = false;
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    _reconnectAttempt = 0;
    _hasConnectedOnce = false;
    _closeClient();
    if (usingNativeTransport) {
      unawaited(_backgroundGuard.disconnectNative());
    } else {
      unawaited(_stopBackgroundGuard());
    }
    unawaited(archive.flush());
    connection = MqttPositionConnection.disconnected;
    error = null;
    notifyListeners();
  }

  void _closeClient() {
    _connectionGeneration++;
    _mqttPollTimer?.cancel();
    _mqttPollTimer = null;
    final client = _nativeClient;
    _nativeClient = null;
    if (client != null && client != nullptr) {
      RtkCoreBindings.instance.mqttClientDisconnect(client);
      RtkCoreBindings.instance.mqttClientDestroy(client);
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _shouldStayConnected = false;
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    _notificationThrottle?.cancel();
    _notificationThrottle = null;
    _closeClient();
    final batchPtr = _mqttBatchPtr;
    _mqttBatchPtr = null;
    if (batchPtr != null && batchPtr != nullptr) {
      RtkNativeMemory.free(batchPtr);
    }
    RtkCoreBindings.instance.mqttStoreDestroy(_store);
    RtkNativeMemory.free(_ingestPtr);
    unawaited(_backgroundEvents.cancel());
    unawaited(_nativeStateSub?.cancel());
    unawaited(_nativeMessageSub?.cancel());
    if (!usingNativeTransport) {
      unawaited(_stopBackgroundGuard());
    }
    _backgroundGuard.dispose();
    layers.dispose();
    archive.removeListener(_archiveUpdated);
    archive.dispose();
    super.dispose();
  }
}
