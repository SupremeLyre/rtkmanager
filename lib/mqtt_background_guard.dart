import 'dart:async';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

enum MqttBackgroundEvent { stopRequested, networkAvailable, networkLost }

@immutable
class MqttBackgroundStatus {
  const MqttBackgroundStatus({
    this.supported = false,
    this.running = false,
    this.ignoringBatteryOptimizations = true,
    this.notificationsGranted = true,
    this.manufacturer = '',
    this.nativeTransport = false,
  });

  final bool supported;
  final bool running;
  final bool ignoringBatteryOptimizations;
  final bool notificationsGranted;
  final String manufacturer;
  final bool nativeTransport;

  factory MqttBackgroundStatus.fromMap(Map<Object?, Object?>? map) {
    if (map == null) {
      return const MqttBackgroundStatus(supported: true);
    }
    return MqttBackgroundStatus(
      supported: true,
      running: map['running'] == true,
      ignoringBatteryOptimizations:
          map['ignoringBatteryOptimizations'] != false,
      notificationsGranted: map['notificationsGranted'] != false,
      manufacturer: (map['manufacturer'] as String?) ?? '',
      nativeTransport: map['nativeTransport'] == true,
    );
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is MqttBackgroundStatus &&
          supported == other.supported &&
          running == other.running &&
          ignoringBatteryOptimizations == other.ignoringBatteryOptimizations &&
          notificationsGranted == other.notificationsGranted &&
          manufacturer == other.manufacturer &&
          nativeTransport == other.nativeTransport;

  @override
  int get hashCode => Object.hash(
    supported,
    running,
    ignoringBatteryOptimizations,
    notificationsGranted,
    manufacturer,
    nativeTransport,
  );
}

@immutable
class MqttNativeConnectRequest {
  const MqttNativeConnectRequest({
    required this.host,
    required this.port,
    required this.topic,
    this.username = '',
    this.password = '',
    this.tls = false,
    this.keepAliveSeconds = 20,
    this.pingTimeoutSeconds = 10,
    this.connectTimeoutMs = 10000,
    this.subscribeTimeoutMs = 10000,
  });

  final String host;
  final int port;
  final String topic;
  final String username;
  final String password;
  final bool tls;
  final int keepAliveSeconds;
  final int pingTimeoutSeconds;
  final int connectTimeoutMs;
  final int subscribeTimeoutMs;

  Map<String, Object> toMap() => {
    'host': host,
    'port': port,
    'topic': topic,
    'username': username,
    'password': password,
    'tls': tls,
    'keepAliveSeconds': keepAliveSeconds,
    'pingTimeoutSeconds': pingTimeoutSeconds,
    'connectTimeoutMs': connectTimeoutMs,
    'subscribeTimeoutMs': subscribeTimeoutMs,
  };
}

@immutable
class MqttNativeMessage {
  const MqttNativeMessage({
    required this.sessionId,
    required this.seq,
    required this.receivedAtMs,
    required this.payload,
  });

  final int sessionId;
  final int seq;
  final int receivedAtMs;
  final String payload;

  static MqttNativeMessage? fromMap(Map<Object?, Object?>? map) {
    if (map == null) return null;
    final payload = map['payload'];
    if (payload is! String) return null;
    return MqttNativeMessage(
      sessionId: (map['sessionId'] as num?)?.toInt() ?? 0,
      seq: (map['seq'] as num?)?.toInt() ?? 0,
      receivedAtMs:
          (map['receivedAtMs'] as num?)?.toInt() ??
          DateTime.now().millisecondsSinceEpoch,
      payload: payload,
    );
  }
}

@immutable
class MqttNativeStateUpdate {
  const MqttNativeStateUpdate({
    required this.sessionId,
    required this.connection,
    this.reconnectAttempt = 0,
    this.reconnectCount = 0,
    this.error,
    this.lastDisconnectReason,
    this.running = false,
  });

  final int sessionId;
  final String connection;
  final int reconnectAttempt;
  final int reconnectCount;
  final String? error;
  final String? lastDisconnectReason;
  final bool running;

  static MqttNativeStateUpdate? fromMap(Map<Object?, Object?>? map) {
    if (map == null) return null;
    final connection = map['connection'];
    if (connection is! String) return null;
    return MqttNativeStateUpdate(
      sessionId: (map['sessionId'] as num?)?.toInt() ?? 0,
      connection: connection,
      reconnectAttempt: (map['reconnectAttempt'] as num?)?.toInt() ?? 0,
      reconnectCount: (map['reconnectCount'] as num?)?.toInt() ?? 0,
      error: map['error'] as String?,
      lastDisconnectReason: map['lastDisconnectReason'] as String?,
      running: map['running'] == true,
    );
  }
}

@immutable
class MqttNativeSnapshot {
  const MqttNativeSnapshot({
    required this.status,
    required this.sessionId,
    required this.connection,
    this.reconnectAttempt = 0,
    this.reconnectCount = 0,
    this.error,
    this.lastDisconnectReason,
    this.lastMessageAtMs = 0,
    this.lastSeq = 0,
    this.lastArchivedSeq = 0,
    this.configMap,
  });

  final MqttBackgroundStatus status;
  final int sessionId;
  final String connection;
  final int reconnectAttempt;
  final int reconnectCount;
  final String? error;
  final String? lastDisconnectReason;
  final int lastMessageAtMs;
  final int lastSeq;
  final int lastArchivedSeq;
  final Map<Object?, Object?>? configMap;

  factory MqttNativeSnapshot.fromMap(Map<Object?, Object?> map) =>
      MqttNativeSnapshot(
        status: MqttBackgroundStatus.fromMap(map),
        sessionId: (map['sessionId'] as num?)?.toInt() ?? 0,
        connection: (map['connection'] as String?) ?? 'disconnected',
        reconnectAttempt: (map['reconnectAttempt'] as num?)?.toInt() ?? 0,
        reconnectCount: (map['reconnectCount'] as num?)?.toInt() ?? 0,
        error: map['error'] as String?,
        lastDisconnectReason: map['lastDisconnectReason'] as String?,
        lastMessageAtMs: (map['lastMessageAtMs'] as num?)?.toInt() ?? 0,
        lastSeq: (map['lastSeq'] as num?)?.toInt() ?? 0,
        lastArchivedSeq: (map['lastArchivedSeq'] as num?)?.toInt() ?? 0,
        configMap: map['config'] as Map<Object?, Object?>?,
      );
}

@immutable
class MqttNativeDrainResult {
  const MqttNativeDrainResult({
    required this.sessionId,
    required this.messages,
    required this.lastSeq,
    required this.hasMore,
  });

  final int sessionId;
  final List<MqttNativeMessage> messages;
  final int lastSeq;
  final bool hasMore;

  factory MqttNativeDrainResult.fromMap(Map<Object?, Object?> map) {
    final rawList = (map['messages'] as List?) ?? const [];
    final messages = <MqttNativeMessage>[];
    for (final item in rawList) {
      if (item is Map<Object?, Object?>) {
        final msg = MqttNativeMessage.fromMap(item);
        if (msg != null) messages.add(msg);
      }
    }
    return MqttNativeDrainResult(
      sessionId: (map['sessionId'] as num?)?.toInt() ?? 0,
      messages: messages,
      lastSeq: (map['lastSeq'] as num?)?.toInt() ?? 0,
      hasMore: map['hasMore'] == true,
    );
  }
}

abstract class MqttBackgroundGuard {
  const MqttBackgroundGuard();

  bool get isSupported;
  bool get supportsNativeTransport => false;
  Stream<MqttBackgroundEvent> get events;
  Stream<MqttNativeStateUpdate> get nativeStates => const Stream.empty();
  Stream<MqttNativeMessage> get nativeMessages => const Stream.empty();
  Future<MqttBackgroundStatus> start({
    required String title,
    required String text,
  });
  Future<void> update({required String title, required String text});
  Future<void> stop();
  Future<MqttBackgroundStatus> refreshStatus();
  Future<MqttNativeSnapshot?> connectNative(
    MqttNativeConnectRequest request,
  ) async => null;
  Future<void> disconnectNative() async {}
  Future<MqttNativeSnapshot?> getNativeSnapshot() async => null;
  Future<MqttNativeDrainResult?> drainNativeMessages({
    required int sinceSeq,
    int limit = 500,
  }) async => null;
  Future<void> ackNativeArchivedSeq({
    required int sessionId,
    required int seq,
  }) async {}
  Future<void> pokeNativeWatchdog() async {}
  Future<void> requestIgnoreBatteryOptimizations();
  Future<void> openNotificationSettings();
  Future<void> openOemBackgroundSettings() async {}
  void dispose();

  factory MqttBackgroundGuard.platform() {
    if (!kIsWeb && Platform.isAndroid) {
      return AndroidMqttBackgroundGuard();
    }
    return const NoopMqttBackgroundGuard();
  }
}

class AndroidMqttBackgroundGuard extends MqttBackgroundGuard {
  AndroidMqttBackgroundGuard({
    MethodChannel? methods,
    EventChannel? eventChannel,
  }) : _methods = methods ?? const MethodChannel('rtkmanager/mqtt_background'),
       _eventChannel =
           eventChannel ??
           const EventChannel('rtkmanager/mqtt_background/events');

  final MethodChannel _methods;
  final EventChannel _eventChannel;
  StreamController<MqttBackgroundEvent>? _eventController;
  StreamController<MqttNativeStateUpdate>? _stateController;
  StreamController<MqttNativeMessage>? _messageController;
  StreamSubscription<dynamic>? _subscription;
  int _activeStreams = 0;
  bool _disposed = false;

  @override
  bool get isSupported => true;

  @override
  bool get supportsNativeTransport => true;

  @override
  Stream<MqttBackgroundEvent> get events {
    if (_disposed) return const Stream.empty();
    _eventController ??= StreamController<MqttBackgroundEvent>.broadcast(
      onListen: _retainSubscription,
      onCancel: _releaseSubscription,
    );
    return _eventController!.stream;
  }

  @override
  Stream<MqttNativeStateUpdate> get nativeStates {
    if (_disposed) return const Stream.empty();
    _stateController ??= StreamController<MqttNativeStateUpdate>.broadcast(
      onListen: _retainSubscription,
      onCancel: _releaseSubscription,
    );
    return _stateController!.stream;
  }

  @override
  Stream<MqttNativeMessage> get nativeMessages {
    if (_disposed) return const Stream.empty();
    _messageController ??= StreamController<MqttNativeMessage>.broadcast(
      onListen: _retainSubscription,
      onCancel: _releaseSubscription,
    );
    return _messageController!.stream;
  }

  void _retainSubscription() {
    _activeStreams++;
    _ensureSubscribed();
  }

  void _releaseSubscription() {
    if (_activeStreams > 0) _activeStreams--;
    if (_activeStreams == 0) _cancelSubscription();
  }

  void _ensureSubscribed() {
    if (_disposed || _subscription != null) return;
    try {
      _subscription = _eventChannel.receiveBroadcastStream().listen(
        (raw) {
          if (_disposed || raw is! Map) return;
          switch (raw['type']) {
            case 'stop_requested':
              _eventController?.add(MqttBackgroundEvent.stopRequested);
            case 'network_available':
              _eventController?.add(MqttBackgroundEvent.networkAvailable);
            case 'network_lost':
              _eventController?.add(MqttBackgroundEvent.networkLost);
            case 'native_state':
              final update = MqttNativeStateUpdate.fromMap(raw);
              if (update != null) _stateController?.add(update);
            case 'native_message':
              final message = MqttNativeMessage.fromMap(raw);
              if (message != null) _messageController?.add(message);
          }
        },
        onError: (_) {
          // Platform channel unavailable (e.g. headless test environments).
        },
      );
    } on MissingPluginException {
      // Safe fallback when native bridge is not registered.
    } on PlatformException {
      // Safe fallback when event channel cannot be opened.
    }
  }

  void _cancelSubscription() {
    final subscription = _subscription;
    _subscription = null;
    if (subscription != null) {
      unawaited(subscription.cancel());
    }
  }

  @override
  Future<MqttBackgroundStatus> start({
    required String title,
    required String text,
  }) async {
    try {
      final result = await _methods.invokeMapMethod<Object?, Object?>(
        'start',
        {'title': title, 'text': text},
      );
      return MqttBackgroundStatus.fromMap(result);
    } on MissingPluginException {
      return const MqttBackgroundStatus(supported: false);
    } on PlatformException {
      return const MqttBackgroundStatus(supported: true);
    }
  }

  @override
  Future<void> update({required String title, required String text}) async {
    try {
      await _methods.invokeMethod<void>('update', {
        'title': title,
        'text': text,
      });
    } on MissingPluginException {
      // Ignore outside full Android embedding.
    } on PlatformException {
      // Ignore transient notification update failures.
    }
  }

  @override
  Future<void> stop() async {
    try {
      await _methods.invokeMethod<void>('stop');
    } on MissingPluginException {
      // Ignore outside full Android embedding.
    } on PlatformException {
      // Ignore transient stop failures.
    }
  }

  @override
  Future<MqttBackgroundStatus> refreshStatus() async {
    try {
      final result = await _methods.invokeMapMethod<Object?, Object?>(
        'getStatus',
      );
      return MqttBackgroundStatus.fromMap(result);
    } on MissingPluginException {
      return const MqttBackgroundStatus(supported: false);
    } on PlatformException {
      return const MqttBackgroundStatus(supported: true);
    }
  }

  @override
  Future<MqttNativeSnapshot?> connectNative(
    MqttNativeConnectRequest request,
  ) async {
    try {
      final result = await _methods.invokeMapMethod<Object?, Object?>(
        'connect',
        request.toMap(),
      );
      return result == null ? null : MqttNativeSnapshot.fromMap(result);
    } on MissingPluginException {
      return null;
    } on PlatformException {
      rethrow;
    }
  }

  @override
  Future<void> disconnectNative() async {
    try {
      await _methods.invokeMethod<void>('disconnect');
    } on MissingPluginException {
      // Ignore outside full Android embedding.
    } on PlatformException {
      // Ignore transient teardown errors.
    }
  }

  @override
  Future<MqttNativeSnapshot?> getNativeSnapshot() async {
    try {
      final result = await _methods.invokeMapMethod<Object?, Object?>(
        'getSnapshot',
      );
      return result == null ? null : MqttNativeSnapshot.fromMap(result);
    } on MissingPluginException {
      return null;
    } on PlatformException {
      return null;
    }
  }

  @override
  Future<MqttNativeDrainResult?> drainNativeMessages({
    required int sinceSeq,
    int limit = 500,
  }) async {
    try {
      final result = await _methods.invokeMapMethod<Object?, Object?>(
        'drainMessages',
        {'sinceSeq': sinceSeq, 'limit': limit},
      );
      return result == null ? null : MqttNativeDrainResult.fromMap(result);
    } on MissingPluginException {
      return null;
    } on PlatformException {
      return null;
    }
  }

  @override
  Future<void> ackNativeArchivedSeq({
    required int sessionId,
    required int seq,
  }) async {
    try {
      await _methods.invokeMethod<void>('ackArchivedSeq', {
        'sessionId': sessionId,
        'seq': seq,
      });
    } on MissingPluginException {
      // Ignore outside full Android embedding.
    } on PlatformException {
      // Ignore transient ack failures.
    }
  }

  @override
  Future<void> pokeNativeWatchdog() async {
    try {
      await _methods.invokeMethod<void>('pokeWatchdog');
    } on MissingPluginException {
      // Ignore outside full Android embedding.
    } on PlatformException {
      // Ignore transient watchdog failures.
    }
  }

  @override
  Future<void> requestIgnoreBatteryOptimizations() async {
    try {
      await _methods.invokeMethod<void>('requestIgnoreBatteryOptimizations');
    } on MissingPluginException {
      // Ignore outside full Android embedding.
    } on PlatformException {
      // Ignore if OEM settings screen cannot be launched.
    }
  }

  @override
  Future<void> openNotificationSettings() async {
    try {
      await _methods.invokeMethod<void>('openNotificationSettings');
    } on MissingPluginException {
      // Ignore outside full Android embedding.
    } on PlatformException {
      // Ignore if OEM settings screen cannot be launched.
    }
  }

  @override
  Future<void> openOemBackgroundSettings() async {
    try {
      await _methods.invokeMethod<void>('openOemBackgroundSettings');
    } on MissingPluginException {
      // Ignore outside full Android embedding.
    } on PlatformException {
      // Ignore if OEM settings screen cannot be launched.
    }
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _cancelSubscription();
    for (final controller in [
      _eventController,
      _stateController,
      _messageController,
    ]) {
      if (controller != null) {
        unawaited(controller.close());
      }
    }
    _eventController = null;
    _stateController = null;
    _messageController = null;
  }
}

class NoopMqttBackgroundGuard extends MqttBackgroundGuard {
  const NoopMqttBackgroundGuard();

  @override
  bool get isSupported => false;

  @override
  Stream<MqttBackgroundEvent> get events => const Stream.empty();

  @override
  Future<MqttBackgroundStatus> start({
    required String title,
    required String text,
  }) async => const MqttBackgroundStatus();

  @override
  Future<void> update({required String title, required String text}) async {}

  @override
  Future<void> stop() async {}

  @override
  Future<MqttBackgroundStatus> refreshStatus() async =>
      const MqttBackgroundStatus();

  @override
  Future<void> requestIgnoreBatteryOptimizations() async {}

  @override
  Future<void> openNotificationSettings() async {}

  @override
  void dispose() {}
}
