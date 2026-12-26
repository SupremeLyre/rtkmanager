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
  });

  final bool supported;
  final bool running;
  final bool ignoringBatteryOptimizations;
  final bool notificationsGranted;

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
    );
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is MqttBackgroundStatus &&
          supported == other.supported &&
          running == other.running &&
          ignoringBatteryOptimizations == other.ignoringBatteryOptimizations &&
          notificationsGranted == other.notificationsGranted;

  @override
  int get hashCode => Object.hash(
    supported,
    running,
    ignoringBatteryOptimizations,
    notificationsGranted,
  );
}

abstract class MqttBackgroundGuard {
  const MqttBackgroundGuard();

  bool get isSupported;
  Stream<MqttBackgroundEvent> get events;
  Future<MqttBackgroundStatus> start({
    required String title,
    required String text,
  });
  Future<void> update({required String title, required String text});
  Future<void> stop();
  Future<MqttBackgroundStatus> refreshStatus();
  Future<void> requestIgnoreBatteryOptimizations();
  Future<void> openNotificationSettings();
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
  StreamController<MqttBackgroundEvent>? _controller;
  StreamSubscription<dynamic>? _subscription;
  bool _disposed = false;

  @override
  bool get isSupported => true;

  @override
  Stream<MqttBackgroundEvent> get events {
    if (_disposed) return const Stream.empty();
    _controller ??= StreamController<MqttBackgroundEvent>.broadcast(
      onListen: _ensureSubscribed,
      onCancel: _cancelSubscription,
    );
    return _controller!.stream;
  }

  void _ensureSubscribed() {
    if (_disposed || _subscription != null) return;
    try {
      _subscription = _eventChannel.receiveBroadcastStream().listen(
        (raw) {
          if (_disposed || raw is! Map) return;
          final event = switch (raw['type']) {
            'stop_requested' => MqttBackgroundEvent.stopRequested,
            'network_available' => MqttBackgroundEvent.networkAvailable,
            'network_lost' => MqttBackgroundEvent.networkLost,
            _ => null,
          };
          if (event != null) {
            _controller?.add(event);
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
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _cancelSubscription();
    final controller = _controller;
    _controller = null;
    if (controller != null) {
      unawaited(controller.close());
    }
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
