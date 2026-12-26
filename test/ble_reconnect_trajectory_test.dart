import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rtkmanager/app_ui.dart';
import 'package:rtkmanager/gnss_ble_service.dart';
import 'package:rtkmanager/positioning_page.dart';
import 'package:rtkmanager/trajectory_layer.dart';

String _gga(int second, String lat) {
  final body =
      'GPGGA,1235${second.toString().padLeft(2, '0')}.00,$lat,N,11421.4181,E,4,18,0.8,35.2,M,0,M,1.0,0000';
  final checksum = body.codeUnits.fold(0, (value, byte) => value ^ byte);
  return '\$$body*${checksum.toRadixString(16).toUpperCase().padLeft(2, '0')}\r\n';
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets(
    'BLE auto-reconnect preserves map trajectory while new session clears it',
    (tester) async {
      const channel = MethodChannel('test/ble_trajectory_reconnect');
      const device = GnssBleDevice(
        id: '11:22:33:44:55:66',
        name: 'BlueNRG Rover',
        rssi: -50,
      );
      final events = StreamController<dynamic>.broadcast(sync: true);
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async => null);
      final bluetooth = GnssBleService(
        methods: channel,
        events: events.stream,
        backgroundSupported: false,
      );
      addTearDown(() async {
        bluetooth.dispose();
        await events.close();
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, null);
      });

      await tester.pumpWidget(
        MaterialApp(
          theme: mobileTheme(ThemeData()),
          home: MobilePositioningPage(
            mobileLayout: true,
            bluetooth: bluetooth,
            onOpenDrawer: () {},
          ),
        ),
      );
      await tester.pump();

      int pointCount() => tester
          .widget<TrajectoryLayer>(find.byType(TrajectoryLayer))
          .points
          .length;

      await bluetooth.connect(device);
      events.add({'type': 'state', 'state': 'connected', 'mtu': 259});
      events.add({'type': 'data', 'bytes': ascii.encode(_gga(10, '3031.7071'))});
      events.add({'type': 'data', 'bytes': ascii.encode(_gga(11, '3031.7081'))});
      await tester.pump();
      expect(pointCount(), 2);

      // Unexpected drop -> auto-reconnect keeps existing trajectory points.
      events.add({'type': 'state', 'state': 'reconnecting', 'mtu': 259});
      await tester.pump();
      events.add({'type': 'state', 'state': 'connected', 'mtu': 259});
      await tester.pump();
      expect(pointCount(), 2);

      events.add({'type': 'data', 'bytes': ascii.encode(_gga(12, '3031.7091'))});
      await tester.pump();
      expect(pointCount(), 3);

      // Explicit disconnect + new connect starts a fresh trajectory.
      await bluetooth.disconnect();
      events.add({'type': 'state', 'state': 'disconnected', 'mtu': 23});
      await tester.pump();
      await bluetooth.connect(device);
      events.add({'type': 'state', 'state': 'connected', 'mtu': 259});
      await tester.pump();
      expect(pointCount(), 0);
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(milliseconds: 200));
    },
  );
}
