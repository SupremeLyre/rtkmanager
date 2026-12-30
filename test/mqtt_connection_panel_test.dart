import 'dart:io';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:rtkmanager/app_ui.dart';
import 'package:rtkmanager/mqtt_background_guard.dart';
import 'package:rtkmanager/mqtt_connection_panel.dart';
import 'package:rtkmanager/mqtt_position_archive.dart';
import 'package:rtkmanager/mqtt_position_service.dart';

void main() {
  for (final (size, scale, dark) in [
    (const Size(375, 812), 1.0, false),
    (const Size(320, 640), 2.0, true),
    (const Size(640, 360), 1.3, false),
    (const Size(1000, 760), 1.0, true),
  ]) {
    testWidgets(
      'MQTT collapsed settings preserve credentials and controls at $size / $scale',
      (tester) async {
        final directory = Directory.systemTemp.createTempSync('mqtt_panel_');
        final service = _PanelService(
          MqttPositionArchive(directory: () async => directory),
        );
        addTearDown(() async {
          await tester.runAsync(() async {
            service.dispose();
            await service.archive.close();
            directory.deleteSync(recursive: true);
          });
        });
        tester.view.physicalSize = size;
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        var receives = 0, opens = 0;
        await tester.pumpWidget(
          MaterialApp(
            theme: mobileTheme(
              ThemeData(brightness: dark ? Brightness.dark : Brightness.light),
            ),
            builder: (context, child) => MediaQuery(
              data: MediaQuery.of(context).copyWith(
                textScaler: TextScaler.linear(scale),
                disableAnimations: true,
              ),
              child: child!,
            ),
            home: Scaffold(
              body: SafeArea(
                child: Center(
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 560),
                    child: MqttConnectionPanel(
                      service: service,
                      onReceive: () => receives++,
                      onOpenLogs: () => opens++,
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.text('未连接'), findsOneWidget);
        expect(find.byKey(const ValueKey('mqtt-username')), findsNothing);
        expect(find.text('地图缓存'), findsNothing);
        Future<void> tap(Finder finder) async {
          await tester.ensureVisible(finder);
          await tester.pumpAndSettle();
          await tester.tap(finder);
          await tester.pumpAndSettle();
        }

        Future<void> enter(String key, String text) async {
          final field = find.byKey(ValueKey(key));
          await tester.ensureVisible(field);
          await tester.enterText(field, text);
          await tester.pump();
        }

        await tap(find.text('账号与安全'));
        await enter('mqtt-username', 'test-user');
        await enter('mqtt-password', 'test-password');
        tester.view.viewInsets = const FakeViewPadding(bottom: 160);
        addTearDown(tester.view.resetViewInsets);
        await tester.pumpAndSettle();
        await tester.ensureVisible(find.byKey(const ValueKey('mqtt-password')));
        await tester.pumpAndSettle();
        expect(
          tester.getBottomRight(find.byKey(const ValueKey('mqtt-password'))).dy,
          lessThanOrEqualTo(size.height - 160),
        );
        tester.view.resetViewInsets();
        await tester.pumpAndSettle();
        expect(
          tester
              .widget<TextFormField>(
                find.byKey(const ValueKey('mqtt-password')),
              )
              .controller!
              .text,
          'test-password',
        );
        await tap(find.byTooltip('显示密码'));
        expect(find.byTooltip('隐藏密码'), findsOneWidget);
        await tap(find.byType(SwitchListTile));
        expect(
          tester
              .widget<TextFormField>(find.byKey(const ValueKey('mqtt-port')))
              .controller!
              .text,
          '8883',
        );
        await enter('mqtt-port', '2883');
        await tap(find.byType(SwitchListTile));
        expect(
          tester
              .widget<TextFormField>(find.byKey(const ValueKey('mqtt-port')))
              .controller!
              .text,
          '2883',
        );
        await tap(find.text('账号与安全'));
        expect(find.byKey(const ValueKey('mqtt-username')), findsNothing);
        await enter('mqtt-topic', 'devices/+/position');
        await tap(find.text('连接并接收'));
        expect(receives, 1);
        expect(service.settings.username, 'test-user');
        expect(service.settings.password, 'test-password');
        expect(service.settings.port, 2883);
        expect(service.settings.tls, isFalse);
        expect(service.settings.topic, 'devices/+/position');
        expect(
          tester
              .widget<TextFormField>(find.byKey(const ValueKey('mqtt-host')))
              .enabled,
          isFalse,
        );
        expect(find.text('已连接'), findsOneWidget);
        await tap(find.text('接收详情'));
        expect(find.text('地图缓存'), findsOneWidget);
        await tap(find.text('接收日志'));
        expect(opens, 1);
        await tap(find.text('断开连接'));
        expect(
          tester
              .widget<TextFormField>(find.byKey(const ValueKey('mqtt-host')))
              .enabled,
          isTrue,
        );
        service.fail();
        await tester.pumpAndSettle();
        expect(find.text('连接失败，请重试'), findsOneWidget);
        expect(find.text('日志写入失败，请检查存储空间'), findsOneWidget);
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox());
      },
    );
  }
  for (final (size, scale, dark) in [
    (const Size(375, 812), 1.0, false),
    (const Size(320, 640), 2.0, true),
  ]) {
    testWidgets(
      'MQTT Android background hints and diagnostics do not overflow at $size / $scale',
      (tester) async {
        final directory = Directory.systemTemp.createTempSync('mqtt_panel_bg_');
        final guard = _FakePanelGuard();
        final service = _PanelService(
          MqttPositionArchive(directory: () async => directory),
          backgroundGuard: guard,
        );
        addTearDown(() async {
          await tester.runAsync(() async {
            service.dispose();
            await service.archive.close();
            directory.deleteSync(recursive: true);
          });
        });
        tester.view.physicalSize = size;
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        await tester.pumpWidget(
          MaterialApp(
            theme: mobileTheme(
              ThemeData(brightness: dark ? Brightness.dark : Brightness.light),
            ),
            builder: (context, child) => MediaQuery(
              data: MediaQuery.of(context).copyWith(
                textScaler: TextScaler.linear(scale),
                disableAnimations: true,
              ),
              child: child!,
            ),
            home: Scaffold(
              body: SafeArea(
                child: Center(
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 560),
                    child: MqttConnectionPanel(
                      service: service,
                      onReceive: () {},
                      onOpenLogs: () {},
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey('mqtt-battery-hint')), findsOneWidget);
        expect(find.byKey(const ValueKey('mqtt-notification-hint')), findsOneWidget);
        expect(find.byKey(const ValueKey('mqtt-oem-hint')), findsOneWidget);

        await tester.ensureVisible(find.text('去设置'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('去设置'));
        await tester.pumpAndSettle();
        expect(guard.batteryCalls, 1);

        await tester.ensureVisible(find.text('开启通知'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('开启通知'));
        await tester.pumpAndSettle();
        expect(guard.notificationCalls, 1);

        await tester.ensureVisible(find.text('后台权限'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('后台权限'));
        await tester.pumpAndSettle();
        expect(guard.oemCalls, 1);

        await tester.ensureVisible(find.text('接收详情'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('接收详情'));
        await tester.pumpAndSettle();
        expect(find.text('传输通道'), findsOneWidget);
        expect(find.text('Android 原生前台服务'), findsOneWidget);
        expect(find.text('后台保活'), findsOneWidget);
        expect(find.text('前台服务运行中'), findsOneWidget);
        expect(find.text('电池优化'), findsOneWidget);
        expect(find.text('受系统限制'), findsOneWidget);
        expect(find.text('累计重连'), findsOneWidget);
        expect(find.text('最近断连'), findsOneWidget);
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox());
      },
    );
  }
}

class _PanelService extends MqttPositionService {
  _PanelService(MqttPositionArchive archive, {super.backgroundGuard})
    : super(archive: archive);
  @override
  Future<void> connect(MqttPositionSettings value) async {
    settings = value;
    connection = MqttPositionConnection.connected;
    receivedMessages = 1234567;
    archive.savedRecords = 1234500;
    notifyListeners();
  }

  void fail() {
    connection = MqttPositionConnection.failed;
    error = '连接失败，请重试';
    archive.error = '日志写入失败，请检查存储空间';
    notifyListeners();
  }
}

class _FakePanelGuard extends MqttBackgroundGuard {
  int batteryCalls = 0;
  int notificationCalls = 0;
  int oemCalls = 0;

  @override
  bool get isSupported => true;

  @override
  bool get supportsNativeTransport => true;

  @override
  Stream<MqttBackgroundEvent> get events => const Stream.empty();

  @override
  Future<MqttBackgroundStatus> start({
    required String title,
    required String text,
  }) async => const MqttBackgroundStatus(
    supported: true,
    running: true,
    ignoringBatteryOptimizations: false,
    notificationsGranted: false,
    manufacturer: 'Xiaomi',
    nativeTransport: true,
  );

  @override
  Future<void> update({required String title, required String text}) async {}

  @override
  Future<void> stop() async {}

  @override
  Future<MqttNativeSnapshot?> getNativeSnapshot() async =>
      const MqttNativeSnapshot(
        status: MqttBackgroundStatus(
          supported: true,
          running: true,
          ignoringBatteryOptimizations: false,
          notificationsGranted: false,
          manufacturer: 'Xiaomi',
          nativeTransport: true,
        ),
        sessionId: 1,
        connection: 'connected',
        reconnectCount: 2,
        lastDisconnectReason: '心跳超时 (PINGRESP 未响应)',
      );

  @override
  Future<MqttBackgroundStatus> refreshStatus() async =>
      const MqttBackgroundStatus(
        supported: true,
        running: true,
        ignoringBatteryOptimizations: false,
        notificationsGranted: false,
        manufacturer: 'Xiaomi',
        nativeTransport: true,
      );

  @override
  Future<void> requestIgnoreBatteryOptimizations() async {
    batteryCalls++;
  }

  @override
  Future<void> openNotificationSettings() async {
    notificationCalls++;
  }

  @override
  Future<void> openOemBackgroundSettings() async {
    oemCalls++;
  }

  @override
  void dispose() {}
}
