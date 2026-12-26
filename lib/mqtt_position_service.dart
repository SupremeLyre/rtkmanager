import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:math';
import 'package:flutter/foundation.dart';
import 'package:mqtt_client/mqtt_client.dart';
import 'package:mqtt_client/mqtt_server_client.dart';
import 'map_layer_controller.dart';
import 'mqtt_background_guard.dart';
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

  static MqttPositionFix? parse(String payload, {DateTime? receivedAt}) {
    try {
      if (payload.length > 16384) return null;
      final json = jsonDecode(payload);
      if (json is! Map<String, dynamic>) return null;
      final id = json['device_id'];
      final raw = json['gga'] ?? json['GGA'];
      if (id is! String || id.trim().isEmpty || raw is! String) return null;
      final gga = raw.trim();
      if (id.length > 128 || gga.length > 1024) return null;
      final match = RegExp(
        r'^\$[A-Z]{2}GGA,[^\r\n]*\*([0-9A-Fa-f]{2})$',
      ).firstMatch(gga);
      if (match == null) return null;
      final checksum = gga
          .substring(1, gga.length - 3)
          .codeUnits
          .fold(0, (a, b) => a ^ b);
      if (checksum != int.parse(match.group(1)!, radix: 16)) return null;
      final parts = gga.split(',');
      if (parts.length < 15) return null;
      if (!RegExp(r'^\d{6}(\.\d+)?$').hasMatch(parts[1]) ||
          int.parse(parts[1].substring(0, 2)) > 23 ||
          int.parse(parts[1].substring(2, 4)) > 59 ||
          double.parse(parts[1].substring(4)) >= 61) {
        return null;
      }
      final lat = double.tryParse(parts[2]);
      final lon = double.tryParse(parts[4]);
      final dop = double.tryParse(parts[8]);
      final alt = double.tryParse(parts[9]);
      if (lat == null ||
          lon == null ||
          dop == null ||
          alt == null ||
          !lat.isFinite ||
          !lon.isFinite ||
          !dop.isFinite ||
          !alt.isFinite ||
          lat < 0 ||
          lon < 0 ||
          lat > 9000 ||
          lon > 18000 ||
          lat % 100 >= 60 ||
          lon % 100 >= 60 ||
          dop < 0 ||
          !['N', 'S'].contains(parts[3]) ||
          !['E', 'W'].contains(parts[5])) {
        return null;
      }
      // The common parser handles the same GGA coordinates as serial/offline input.
      final position = parsePositionLine(gga, ggaOnly: true);
      if (position == null) return null;
      return MqttPositionFix(
        deviceId: id.trim(),
        position: position,
        gga: gga,
        receivedAt: receivedAt ?? DateTime.now(),
        sendTime: json['send_time'] is String
            ? DateTime.tryParse(json['send_time'])?.toUtc()
            : null,
      );
    } on FormatException {
      return null;
    }
  }
}

class MqttDeviceTrack {
  final ListQueue<MqttPositionFix> _points = ListQueue();
  Iterable<MqttPositionFix> get points => _points;
  int get length => _points.length;
  MqttPositionFix? get latest => _points.isEmpty ? null : _points.last;
}

/// Receives JSON positions without publishing commands or owning map widgets.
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
       archive = archive ?? MqttPositionArchive() {
    backgroundStatus = MqttBackgroundStatus(
      supported: _backgroundGuard.isSupported,
    );
    this.archive.addListener(_archiveUpdated);
    _backgroundEvents = _backgroundGuard.events.listen(_handleBackgroundEvent);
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
  MqttBackgroundStatus backgroundStatus = const MqttBackgroundStatus();
  int _totalPoints = 0;
  int get cachedPoints => _totalPoints;
  int evictedPoints = 0;
  int evictedDevices = 0;
  final MapLayerController layers = MapLayerController();
  final Map<String, MqttDeviceTrack> _tracks = {};
  Map<String, MqttDeviceTrack> get tracks => UnmodifiableMapView(_tracks);
  MqttPositionSettings settings = const MqttPositionSettings();
  MqttPositionConnection connection = MqttPositionConnection.disconnected;
  String? error;
  int receivedMessages = 0;
  int ignoredMessages = 0;
  MqttServerClient? _client;
  StreamSubscription<List<MqttReceivedMessage<MqttMessage>>>? _subscription;
  Timer? _subscribeTimeout;
  Timer? _reconnectTimer;
  Timer? _notificationThrottle;
  bool _shouldStayConnected = false;
  bool _hasConnectedOnce = false;
  int _connectionGeneration = 0;
  int _reconnectAttempt = 0;
  DateTime? _lastActivityAt;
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

  Future<void> handleAppPaused() async {
    if (_disposed) return;
    await archive.flush();
  }

  void handleAppResumed() {
    if (_disposed) return;
    unawaited(refreshBackgroundStatus());
    if (!_shouldStayConnected) return;
    if (connection == MqttPositionConnection.reconnecting) {
      _scheduleReconnect(immediate: true);
      return;
    }
    if (connection == MqttPositionConnection.connected) {
      final stale =
          _client?.connectionStatus?.state != MqttConnectionState.connected ||
          (_lastActivityAt != null &&
              _clock().difference(_lastActivityAt!) >=
                  Duration(seconds: keepAliveSeconds + pingTimeoutSeconds));
      if (stale) {
        _scheduleReconnect(immediate: true);
      }
    }
  }

  void handleNetworkAvailable() {
    if (_disposed || !_shouldStayConnected) return;
    if (connection == MqttPositionConnection.reconnecting ||
        connection == MqttPositionConnection.connected) {
      _scheduleReconnect(immediate: true);
    }
  }

  void handleNetworkLost() {
    if (_disposed || !_shouldStayConnected) return;
    if (connection == MqttPositionConnection.connected) {
      _scheduleReconnect();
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

  bool _isFatalConnectReturnCode(MqttConnectReturnCode? code) => const {
    MqttConnectReturnCode.badUsernameOrPassword,
    MqttConnectReturnCode.notAuthorized,
    MqttConnectReturnCode.identifierRejected,
    MqttConnectReturnCode.unacceptedProtocolVersion,
  }.contains(code);

  void _safeDisconnect(MqttServerClient? client) {
    if (client == null) return;
    try {
      client.disconnect();
    } catch (_) {
      // Ignore socket teardown errors during cancel/timeout.
    }
  }

  Future<void> connect(MqttPositionSettings value) async {
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    _closeClient();
    settings = value;
    error = null;
    _shouldStayConnected = true;
    _hasConnectedOnce = false;
    _reconnectAttempt = 0;
    _lastActivityAt = null;
    connection = MqttPositionConnection.connecting;
    notifyListeners();
    unawaited(_startBackgroundGuard());
    await _openConnection(isReconnect: false);
  }

  Future<void> _openConnection({required bool isReconnect}) async {
    if (_disposed || !_shouldStayConnected) return;
    _closeClient();
    final generation = ++_connectionGeneration;
    final id =
        'rtkm_${DateTime.now().microsecondsSinceEpoch.toRadixString(36)}_${Random.secure().nextInt(65536).toRadixString(36)}';
    final client =
        MqttServerClient.withPort(
            settings.host,
            id,
            settings.port,
            maxConnectionAttempts: 1,
          )
          ..setProtocolV311()
          ..logging(on: false)
          ..secure = settings.tls
          ..keepAlivePeriod = keepAliveSeconds
          ..disconnectOnNoResponsePeriod = pingTimeoutSeconds
          // Do not set socketTimeout: mqtt_client 10.11.11 overwrites
          // connectTimeoutPeriod to 10 ms whenever socketTimeout is non-null.
          ..connectTimeoutPeriod = connectTimeout.inMilliseconds
          ..autoReconnect = false
          ..connectionMessage = MqttConnectMessage()
              .withClientIdentifier(id)
              .startClean();
    _client = client;
    bool current() =>
        !_disposed &&
        generation == _connectionGeneration &&
        identical(_client, client);

    void waitForSubscription() {
      _subscribeTimeout?.cancel();
      _subscribeTimeout = Timer(subscribeTimeout, () {
        if (!current()) return;
        if (!isReconnect && !_hasConnectedOnce) {
          _fail('主题订阅超时，请检查主题和访问权限。');
        } else {
          _scheduleReconnect();
        }
      });
    }

    client.pongCallback = () {
      if (current()) _lastActivityAt = _clock();
    };
    client.onSubscribed = (_) {
      if (!current()) return;
      _subscribeTimeout?.cancel();
      _subscribeTimeout = null;
      _hasConnectedOnce = true;
      _reconnectAttempt = 0;
      _lastActivityAt = _clock();
      connection = MqttPositionConnection.connected;
      error = null;
      _scheduleNotificationUpdate(force: true);
      notifyListeners();
    };
    client.onSubscribeFail = (_) {
      if (current()) _fail('服务器拒绝订阅，请检查主题和账号权限。');
    };
    client.onDisconnected = () {
      if (!current()) return;
      if (_shouldStayConnected && _hasConnectedOnce) {
        _scheduleReconnect();
      } else if (_shouldStayConnected) {
        _fail('连接已断开，请重新连接。');
      }
    };

    try {
      final connectFuture = client.connect(
        settings.username.isEmpty ? null : settings.username,
        settings.password.isEmpty ? null : settings.password,
      );
      connectFuture.ignore();
      final status = await connectFuture.timeout(
        connectTimeout,
        onTimeout: () {
          _safeDisconnect(client);
          throw TimeoutException('MQTT connect timeout', connectTimeout);
        },
      );
      if (!current()) {
        _safeDisconnect(client);
        return;
      }
      if (status?.state != MqttConnectionState.connected) {
        final returnCode = status?.returnCode;
        if (_isFatalConnectReturnCode(returnCode) ||
            (!isReconnect && !_hasConnectedOnce)) {
          _fail('连接被拒绝：${returnCode?.name ?? '未知原因'}');
        } else {
          _scheduleReconnect();
        }
        return;
      }
      _lastActivityAt = _clock();
      _subscription = client.updates!.listen((messages) {
        if (!current()) return;
        _lastActivityAt = _clock();
        for (final message in messages) {
          if (message.payload is! MqttPublishMessage) continue;
          final publish = message.payload as MqttPublishMessage;
          try {
            ingestPayload(utf8.decode(publish.payload.message));
          } on FormatException {
            receivedMessages++;
            ignoredMessages++;
            notifyListeners();
          }
        }
      });
      waitForSubscription();
      if (client.subscribe(settings.topic, MqttQos.atMostOnce) == null) {
        _fail('无法订阅，请检查主题格式。');
      }
    } catch (_) {
      if (!current()) return;
      if (!isReconnect && !_hasConnectedOnce) {
        _fail('无法连接 MQTT，请检查地址、端口、TLS 和账号。');
      } else {
        _scheduleReconnect();
      }
    }
  }

  void _scheduleReconnect({bool immediate = false}) {
    if (_disposed || !_shouldStayConnected) return;
    _closeClient();
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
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

  /// Accepts the exact UTF-8 JSON payload from a subscribed MQTT publication.
  bool ingestPayload(String payload) {
    if (_disposed) return false;
    receivedMessages++;
    final fix = MqttPositionFix.parse(payload);
    if (fix == null) {
      ignoredMessages++;
      notifyListeners();
      return false;
    }
    final track = _tracks[fix.deviceId] ?? MqttDeviceTrack();
    final previous = track.latest;
    if (previous != null &&
        ((previous.gga == fix.gga && previous.sendTime == fix.sendTime) ||
            (previous.sendTime != null &&
                fix.sendTime != null &&
                fix.sendTime!.isBefore(previous.sendTime!)))) {
      ignoredMessages++;
      notifyListeners();
      return false;
    }
    archive.record({
      'device_id': fix.deviceId,
      'send_time': fix.sendTime?.toIso8601String(),
      'received_at': fix.receivedAt.toUtc().toIso8601String(),
      'gga': fix.gga,
    }, fix.receivedAt);
    track._points.add(fix);
    _totalPoints++;
    if (track.length > maxPointsPerDevice) {
      track._points.removeFirst();
      _totalPoints--;
      evictedPoints++;
    }
    // Map order is least-recently-active first; identity metadata is bounded too.
    _tracks.remove(fix.deviceId);
    _tracks[fix.deviceId] = track;
    if (_tracks.length > maxDevices) {
      final oldestId = _tracks.keys.first;
      final removed = _tracks.remove(oldestId)!;
      _totalPoints -= removed.length;
      evictedPoints += removed.length;
      evictedDevices++;
      layers.removeLayer(oldestId);
    }
    while (_totalPoints > maxTotalPoints) {
      MqttDeviceTrack? oldest;
      for (final candidate in _tracks.values) {
        if (candidate._points.isNotEmpty &&
            (oldest == null ||
                candidate._points.first.receivedAt.isBefore(
                  oldest._points.first.receivedAt,
                ))) {
          oldest = candidate;
        }
      }
      oldest!._points.removeFirst();
      _totalPoints--;
      evictedPoints++;
    }
    layers.ensureLayer(fix.deviceId);
    _scheduleNotificationUpdate();
    notifyListeners();
    return true;
  }

  void clearTracks() {
    for (final track in _tracks.values) {
      track._points.clear();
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
    unawaited(_stopBackgroundGuard());
    unawaited(archive.flush());
    connection = MqttPositionConnection.disconnected;
    error = null;
    notifyListeners();
  }

  void _closeClient() {
    _connectionGeneration++;
    final client = _client;
    _client = null;
    _subscribeTimeout?.cancel();
    _subscribeTimeout = null;
    _subscription?.cancel();
    _subscription = null;
    if (client != null) {
      client.onDisconnected = null;
      client.onSubscribed = null;
      client.onSubscribeFail = null;
      client.pongCallback = null;
      _safeDisconnect(client);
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
    unawaited(_backgroundEvents.cancel());
    unawaited(_stopBackgroundGuard());
    _backgroundGuard.dispose();
    layers.dispose();
    archive.removeListener(_archiveUpdated);
    archive.dispose();
    super.dispose();
  }
}
