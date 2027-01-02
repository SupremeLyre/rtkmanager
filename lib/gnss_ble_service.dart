import 'dart:async';
import 'dart:ffi';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'native/rtk_core_bindings.dart';
import 'native/rtk_ffi_memory.dart';

enum GnssBleConnection { disconnected, connecting, connected, reconnecting }

@immutable
class GnssBleBackgroundStatus {
  const GnssBleBackgroundStatus({
    this.supported = false,
    this.running = false,
    this.ignoringBatteryOptimizations = true,
    this.notificationsGranted = true,
  });

  final bool supported;
  final bool running;
  final bool ignoringBatteryOptimizations;
  final bool notificationsGranted;

  factory GnssBleBackgroundStatus.fromMap(Map<Object?, Object?>? map) {
    if (map == null) {
      return const GnssBleBackgroundStatus(supported: true);
    }
    return GnssBleBackgroundStatus(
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
      other is GnssBleBackgroundStatus &&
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

class GnssBleDevice {
  const GnssBleDevice({
    required this.id,
    required this.name,
    required this.rssi,
  });
  final String id;
  final String name;
  final int rssi;

  bool get hasName => name.trim().isNotEmpty && name.trim() != '未命名设备';
}

/// Receives the ESP32 softAP firmware's Read + Notify GNSS characteristic.
class GnssBleService extends ChangeNotifier {
  GnssBleService({
    MethodChannel? methods,
    Stream<dynamic>? events,
    bool? backgroundSupported,
    DateTime Function()? clock,
  }) : _methods = methods ?? const MethodChannel('rtkmanager/gnss_ble'),
       _backgroundSupported =
           backgroundSupported ?? (!kIsWeb && Platform.isAndroid),
       _clock = clock ?? DateTime.now {
    backgroundStatus = GnssBleBackgroundStatus(supported: _backgroundSupported);
    _subscription =
        (events ??
                const EventChannel(
                  'rtkmanager/gnss_ble/events',
                ).receiveBroadcastStream())
            .listen(_onEvent, onError: _onStreamError);
  }

  static const _notificationTitle = 'RTK Manager · 蓝牙 GNSS';

  final MethodChannel _methods;
  final bool _backgroundSupported;
  final DateTime Function() _clock;
  late final StreamSubscription<dynamic> _subscription;
  final _gga = StreamController<String>.broadcast(sync: true);
  final _devices = <String, GnssBleDevice>{};
  DateTime? _lastNotificationAt;
  Timer? _notificationThrottle;
  Stream<String> get ggaStream => _gga.stream;
  // Map insertion order keeps each device in place when its RSSI changes.
  List<GnssBleDevice> get devices => _devices.values.toList();

  /// Search covers all discoveries, including unnamed devices, without changing
  /// discovery order or excluding receivers that omit advertised service UUIDs.
  List<GnssBleDevice> filteredDevices({
    String query = '',
    bool includeUnnamed = false,
  }) {
    final text = query.trim().toLowerCase();
    final address = text.replaceAll(RegExp(r'[\s:-]'), '');
    return _devices.values.where((device) {
      if (text.isEmpty) return includeUnnamed || device.hasName;
      return device.name.toLowerCase().contains(text) ||
          (address.isNotEmpty &&
              device.id
                  .toLowerCase()
                  .replaceAll(RegExp(r'[\s:-]'), '')
                  .contains(address));
    }).toList();
  }

  GnssBleConnection connection = GnssBleConnection.disconnected;
  GnssBleBackgroundStatus backgroundStatus = const GnssBleBackgroundStatus();
  GnssBleDevice? device;
  bool scanning = false;
  bool requestingScan = false;
  String? error;
  int sessionId = 0;
  int ggaCount = 0;
  int? mtu;
  String? latestGga;
  DateTime? lastReceived;
  bool _disposed = false;
  int _scanRequest = 0;
  int _connectionRequest = 0;
  bool get isActive => connection != GnssBleConnection.disconnected;

  Future<void> startScan() async {
    if (_disposed || isActive || requestingScan || scanning) return;
    final request = ++_scanRequest;
    _devices.clear();
    error = null;
    requestingScan = true;
    notifyListeners();
    try {
      await _methods.invokeMethod<void>('startScan');
    } catch (e) {
      if (!_disposed && request == _scanRequest) error = _errorText(e);
    } finally {
      if (!_disposed && request == _scanRequest) {
        requestingScan = false;
        notifyListeners();
      }
    }
  }

  Future<void> stopScan() async {
    if (_disposed) return;
    ++_scanRequest;
    requestingScan = false;
    scanning = false;
    await _command('stopScan');
  }

  Future<void> connect(GnssBleDevice selected) async {
    if (_disposed || isActive) return;
    final request = ++_connectionRequest;
    // Lock the UI before awaiting scan cancellation, preventing duplicate connects.
    sessionId++;
    connection = GnssBleConnection.connecting;
    device = selected;
    error = null;
    ggaCount = 0;
    latestGga = null;
    lastReceived = null;
    mtu = null;
    notifyListeners();
    await stopScan();
    if (_disposed ||
        request != _connectionRequest ||
        connection != GnssBleConnection.connecting) {
      return;
    }
    if (!await _command('connect', {'id': selected.id}) &&
        !_disposed &&
        request == _connectionRequest) {
      connection = GnssBleConnection.disconnected;
      notifyListeners();
    }
  }

  Future<void> disconnect() async {
    if (_disposed) return;
    ++_connectionRequest;
    await _command('disconnect');
    if (!_disposed) {
      connection = GnssBleConnection.disconnected;
      notifyListeners();
    }
  }

  Future<void> openSettings() => _command('openSettings');

  Future<void> refreshBackgroundStatus() async {
    if (_disposed || !_backgroundSupported) return;
    try {
      final result = await _methods.invokeMapMethod<Object?, Object?>(
        'getBackgroundStatus',
      );
      final next = GnssBleBackgroundStatus.fromMap(result);
      if (!_disposed && next != backgroundStatus) {
        backgroundStatus = next;
        notifyListeners();
      }
    } on MissingPluginException {
      // Safe fallback outside Android embedding.
    } on PlatformException {
      // Safe fallback when status lookup fails.
    }
  }

  Future<void> requestIgnoreBatteryOptimizations() async {
    if (_disposed || !_backgroundSupported) return;
    await _invokeOptional('requestIgnoreBatteryOptimizations');
  }

  Future<void> openNotificationSettings() async {
    if (_disposed || !_backgroundSupported) return;
    await _invokeOptional('openNotificationSettings');
  }

  void handleAppResumed() {
    if (_disposed || !_backgroundSupported) return;
    unawaited(refreshBackgroundStatus());
    if (connection == GnssBleConnection.reconnecting) {
      unawaited(_invokeOptional('retryReconnectNow'));
    }
  }

  Future<void> _invokeOptional(
    String method, [
    Map<String, Object>? arguments,
  ]) async {
    try {
      await _methods.invokeMethod<void>(method, arguments);
    } on MissingPluginException {
      // Ignore outside full Android embedding.
    } on PlatformException {
      // Ignore transient platform channel failures.
    }
  }

  void _scheduleNotificationUpdate() {
    if (_disposed ||
        !_backgroundSupported ||
        connection != GnssBleConnection.connected) {
      return;
    }
    const minInterval = Duration(seconds: 2);
    final now = _clock();
    if (_lastNotificationAt == null ||
        now.difference(_lastNotificationAt!) >= minInterval) {
      _notificationThrottle?.cancel();
      _notificationThrottle = null;
      _lastNotificationAt = now;
      _pushNotificationUpdate();
      return;
    }
    if (_notificationThrottle?.isActive == true) return;
    final remaining = minInterval - now.difference(_lastNotificationAt!);
    _notificationThrottle = Timer(remaining, () {
      _notificationThrottle = null;
      if (_disposed || connection != GnssBleConnection.connected) return;
      _lastNotificationAt = _clock();
      _pushNotificationUpdate();
    });
  }

  void _pushNotificationUpdate() {
    unawaited(
      _invokeOptional('updateNotification', {
        'title': _notificationTitle,
        'text': '已连接 ${device?.name ?? 'GNSS 设备'} · 已收 $ggaCount 条 GGA',
      }),
    );
  }

  Future<bool> _command(String method, [Map<String, Object>? arguments]) async {
    try {
      await _methods.invokeMethod<void>(method, arguments);
      return true;
    } catch (e) {
      if (!_disposed) error = _errorText(e);
      return false;
    } finally {
      if (!_disposed) notifyListeners();
    }
  }

  String _errorText(Object error) => error is PlatformException
      ? error.message ?? '蓝牙操作失败，请重试'
      : '蓝牙不可用，请检查手机蓝牙设置后重试';

  void _onStreamError(Object exception) {
    if (_disposed) return;
    error = _errorText(exception);
    scanning = false;
    connection = GnssBleConnection.disconnected;
    notifyListeners();
  }

  void _onEvent(dynamic event) {
    if (_disposed || event is! Map) return;
    switch (event['type']) {
      case 'device':
        final id = event['id'] as String;
        final name = (event['name'] as String).trim();
        _devices[id] = GnssBleDevice(
          id: id,
          // Scan responses can supply a name that later advertisements omit.
          name: name.isEmpty || name == '未命名设备'
              ? _devices[id]?.name ?? '未命名设备'
              : name,
          rssi: event['rssi'] as int,
        );
      case 'scanning':
        scanning = event['value'] == true;
      case 'state':
        final next = switch (event['state']) {
          'connected' => GnssBleConnection.connected,
          'disconnected' => GnssBleConnection.disconnected,
          'reconnecting' => GnssBleConnection.reconnecting,
          _ => GnssBleConnection.connecting,
        };
        connection = next;
        mtu = event['mtu'] as int?;
        error = event['message'] as String?;
        if (next == GnssBleConnection.connected ||
            next == GnssBleConnection.disconnected) {
          _notificationThrottle?.cancel();
          _notificationThrottle = null;
          if (_backgroundSupported) {
            unawaited(refreshBackgroundStatus());
          }
        }
      case 'data':
        if (connection != GnssBleConnection.connected) return;
        final sentences = decodeGnssNotification(
          (event['bytes'] as List).cast<int>(),
        );
        if (sentences.isEmpty) return;
        for (final sentence in sentences) {
          latestGga = sentence;
          lastReceived = DateTime.now();
          ggaCount++;
          _gga.add(sentence);
        }
        _scheduleNotificationUpdate();
      case 'error':
        error = event['message'] as String?;
      default:
        return;
    }
    notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _notificationThrottle?.cancel();
    _notificationThrottle = null;
    // Cancelling the native event channel also stops scanning and closes GATT.
    unawaited(_subscription.cancel());
    unawaited(_gga.close());
    super.dispose();
  }
}

/// Each firmware notification contains complete ASCII NMEA with CRLF. It may
/// omit *HH, but when present the checksum must match before plotting a fix.
/// Decoded by C++20 `rtk_core`.
final Pointer<Int32> _bleCountPtr = RtkNativeMemory.alloc<Int32>(4);
final Pointer<Int32> _bleOffPtr = RtkNativeMemory.alloc<Int32>(4 * 32);
final Pointer<Int32> _bleLenPtr = RtkNativeMemory.alloc<Int32>(4 * 32);
Pointer<Uint8> _bleInScratch = RtkNativeMemory.alloc<Uint8>(512);
int _bleInCap = 512;
Pointer<Char> _bleOutScratch = RtkNativeMemory.alloc<Char>(512);
int _bleOutCap = 512;

List<String> decodeGnssNotification(List<int> bytes) {
  final len = bytes.length;
  if (len < 2) return const [];
  if (len > _bleInCap) {
    RtkNativeMemory.free(_bleInScratch);
    _bleInCap = len < 512 ? 512 : len * 2;
    _bleInScratch = RtkNativeMemory.alloc<Uint8>(_bleInCap);
  }
  final inView = _bleInScratch.asTypedList(len);
  if (bytes is Uint8List) {
    inView.setRange(0, len, bytes);
  } else {
    for (var i = 0; i < len; i++) {
      final b = bytes[i];
      if (b < 0 || b > 127) return const [];
      inView[i] = b;
    }
  }
  if (len > _bleOutCap) {
    RtkNativeMemory.free(_bleOutScratch);
    _bleOutCap = len < 512 ? 512 : len * 2;
    _bleOutScratch = RtkNativeMemory.alloc<Char>(_bleOutCap);
  }
  RtkCoreBindings.instance.bleDecodeGnssNotification(
    _bleInScratch,
    len,
    _bleOutScratch,
    _bleOutCap,
    _bleOffPtr,
    _bleLenPtr,
    32,
    _bleCountPtr,
  );
  final count = _bleCountPtr.value;
  if (count <= 0) return const [];
  final out = <String>[];
  for (var i = 0; i < count; i++) {
    out.add(
      String.fromCharCodes(
        (_bleOutScratch.cast<Uint8>() + _bleOffPtr[i]).asTypedList(
          _bleLenPtr[i],
        ),
      ),
    );
  }
  return out;
}
