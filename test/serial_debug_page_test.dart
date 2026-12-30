import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rtkmanager/app_ui.dart';
import 'package:rtkmanager/imu_data_parser.dart';
import 'package:rtkmanager/serial_debug_page.dart';
import 'package:rtkmanager/serial_service.dart';
import 'package:rtkmanager/stm32_config_protocol.dart';

Uint8List _buildImuFrame() {
  final payload = <int>[
    0x10,
    12,
    ...List.filled(12, 0),
    0x20,
    12,
    ...List.filled(12, 0),
  ];
  final buf = Uint8List(5 + payload.length + 2);
  buf[0] = 0x59;
  buf[1] = 0x53;
  buf[2] = 0x01; // TID lo
  buf[3] = 0x00; // TID hi
  buf[4] = payload.length;
  buf.setRange(5, 5 + payload.length, payload);
  var ck1 = 0;
  var ck2 = 0;
  for (var i = 2; i < 5 + payload.length; i++) {
    ck1 = (ck1 + buf[i]) & 0xFF;
    ck2 = (ck2 + ck1) & 0xFF;
  }
  buf[5 + payload.length] = ck1;
  buf[5 + payload.length + 1] = ck2;
  return buf;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets(
    'STM32 config mode encodes commands, parses replies, and filters IMU/Nav without blocking imuDataStream',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1280, 900);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);

      final sentPackets = <Uint8List>[];
      final receivedImu = <ImuData>[];
      final service = SerialService()
        ..attachOpenPortForTest(
          portName: 'COM6',
          baudRate: 460800,
          onWrite: sentPackets.add,
        );
      addTearDown(service.detachOpenPortForTest);
      final imuSub = service.imuDataStream.listen(receivedImu.add);
      addTearDown(imuSub.cancel);

      await tester.pumpWidget(
        MaterialApp(
          theme: mobileTheme(ThemeData()),
          home: SerialDebugPage(onOpenDrawer: () {}),
        ),
      );
      await tester.pumpAndSettle();

      // Turning on STM32配置模式 automatically turns on 过滤IMU/导航.
      final configChip = find.byKey(const ValueKey('serial-stm32-config-mode'));
      final filterChip = find.byKey(const ValueKey('serial-filter-config-only'));
      await tester.tap(configChip);
      await tester.pumpAndSettle();
      expect(tester.widget<FilterChip>(configChip).selected, isTrue);
      expect(tester.widget<FilterChip>(filterChip).selected, isTrue);
      expect(find.byKey(const ValueKey('serial-filter-banner')), findsOneWidget);

      // Quick button sends encoded uart_mux CMD_REQ for "get config".
      await tester.tap(find.byKey(const ValueKey('stm32-cmd-get-config')));
      await tester.pumpAndSettle();
      expect(sentPackets, hasLength(1));
      expect(sentPackets.last, encodeStm32ConfigCommand('get config', seq: 0).frame);

      // Sending Wi-Fi command auto-encodes SSID to Base64.
      await tester.enterText(find.byType(TextField), 'set wifi_ssid Lab 2.4G');
      final sendButton = find.text('发送配置');
      await tester.ensureVisible(sendButton);
      await tester.pumpAndSettle();
      await tester.tap(sendButton);
      await tester.pumpAndSettle();
      expect(sentPackets, hasLength(2));
      expect(
        sentPackets.last,
        encodeStm32ConfigCommand('set wifi_ssid Lab 2.4G', seq: 1).frame,
      );

      // Inject interleaved binary IMU frame, UAV CSV, NMEA GGA, and CMD_RESP frames.
      final imuFrame = _buildImuFrame();
      final csvBytes = Uint8List.fromList(
        utf8.encode('I,2400,123.0,30.0,0.0,0.0,1.0,0.0,0.0,0.0,1.0\r\n'),
      );
      final nmeaBytes = Uint8List.fromList(
        utf8.encode(r'$GPGGA,120000.00,3000.0000,N,11400.0000,E,4,12,0.8,30.0,M,,M,,*00' '\r\n'),
      );
      final respOk = encodeUartMuxFrame(
        type: kUartMuxTypeCmdResp,
        seq: 0,
        payload: Uint8List.fromList(
          utf8.encode(
            'config {"ntrip_url":"u:p@host:8001/M","apn":"cmnet",'
            '"four_g_enabled":true,"net_mode":"4g","mqtt_enabled":true,'
            '"wifi_ssid":"Lab 2.4G","wifi_password":"secret",'
            '"mqtt_host":"121.37.254.162","mqtt_port":1883,'
            '"mqtt_username":"app","mqtt_password":"pw",'
            '"mqtt_topic":"app","mqtt_client_id":"","mqtt_qos":0,'
            '"leverarm_m":[-0.2,0,-0.8],"nav_rate_hz":10,'
            '"device_sn":"fusion_0102","nav_fw_version":"1.1.0"}\r\n'
            'get config OK\r\n'
            'set navrate 15 ERR NAVRATE\r\n',
          ),
        ),
      );
      service.injectRxBytesForTest(
        Uint8List.fromList([...imuFrame, ...csvBytes, ...nmeaBytes, ...respOk]),
      );
      await tester.pump(const Duration(milliseconds: 100));
      await tester.pumpAndSettle();

      // Background IMU stream still decodes normally while terminal filters it.
      expect(receivedImu, isNotEmpty);
      expect(find.textContaining('I,2400,123.0'), findsNothing);
      expect(find.textContaining(r'$GPGGA,120000.00'), findsNothing);
      expect(find.textContaining('[当前配置] SN: fusion_0102'), findsOneWidget);
      expect(find.textContaining('[执行成功] get config OK'), findsOneWidget);
      expect(find.textContaining('ERR NAVRATE — 解算频率仅支持 10、20 或 50 Hz'), findsOneWidget);
      expect(find.textContaining('已过滤 IMU/导航 ('), findsOneWidget);

      // Toggling filter OFF resumes showing normal serial lines.
      await tester.ensureVisible(filterChip);
      await tester.pumpAndSettle();
      await tester.tap(filterChip);
      await tester.pumpAndSettle();
      service.injectRxBytesForTest(
        Uint8List.fromList(utf8.encode('RAW_LINE_VISIBLE\r\n')),
      );
      await tester.pump(const Duration(milliseconds: 100));
      await tester.pumpAndSettle();
      expect(find.text('RAW_LINE_VISIBLE'), findsOneWidget);

      await tester.pumpWidget(const SizedBox());
      await tester.pumpAndSettle();
    },
  );

  for (final (size, scale, brightness) in [
    (const Size(375, 812), 1.0, Brightness.light),
    (const Size(812, 375), 2.0, Brightness.light),
    (const Size(1280, 900), 1.0, Brightness.dark),
  ]) {
    testWidgets(
      'SerialDebugPage STM32 config UI renders cleanly at $size / $scale / $brightness',
      (tester) async {
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = size;
        addTearDown(tester.view.resetDevicePixelRatio);
        addTearDown(tester.view.resetPhysicalSize);

        await tester.pumpWidget(
          MaterialApp(
            theme: mobileTheme(
              ThemeData(
                colorScheme: ColorScheme.fromSeed(
                  seedColor: Colors.blue,
                  brightness: brightness,
                ),
                useMaterial3: true,
              ),
            ),
            builder: (context, child) => MediaQuery(
              data: MediaQuery.of(context).copyWith(
                textScaler: TextScaler.linear(scale),
                disableAnimations: true,
              ),
              child: child!,
            ),
            home: SerialDebugPage(onOpenDrawer: () {}),
          ),
        );
        await tester.pumpAndSettle();

        final configChip = find.byKey(const ValueKey('serial-stm32-config-mode'));
        await tester.ensureVisible(configChip);
        await tester.tap(configChip);
        await tester.pumpAndSettle();

        expect(find.byKey(const ValueKey('stm32-cmd-get-config')), findsOneWidget);
        expect(find.byKey(const ValueKey('stm32-cmd-template')), findsOneWidget);
        expect(tester.takeException(), isNull);

        await tester.pumpWidget(const SizedBox());
        await tester.pumpAndSettle();
      },
    );
  }
}
