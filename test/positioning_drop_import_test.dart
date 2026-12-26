import 'dart:async';
import 'dart:io';

import 'package:desktop_drop/desktop_drop.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rtkmanager/android_home_page.dart';
import 'package:rtkmanager/app_ui.dart';
import 'package:rtkmanager/firmware_update_page.dart';
import 'package:rtkmanager/gga_log_service.dart';
import 'package:rtkmanager/gnss_ble_service.dart';
import 'package:rtkmanager/positioning_page.dart';
import 'package:rtkmanager/trajectory_layer.dart';

String _ggaLine(int second, String lat) {
  final body =
      'GPGGA,1235${second.toString().padLeft(2, '0')}.00,$lat,N,11421.4181,E,4,18,0.8,35.2,M,0,M,1.0,0000';
  final checksum = body.codeUnits.fold(0, (value, byte) => value ^ byte);
  return '\$$body*${checksum.toRadixString(16).toUpperCase().padLeft(2, '0')}\r\n';
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('positioning page supports drag-and-drop file import and guards', (
    tester,
  ) async {
    late Directory tempDir;
    late File ggaFile;
    await tester.runAsync(() async {
      tempDir = await Directory.systemTemp.createTemp('drop_import_test_');
      ggaFile = File('${tempDir.path}${Platform.pathSeparator}track.gga')
        ..writeAsStringSync(
          '${_ggaLine(10, '3031.7071')}${_ggaLine(11, '3031.7081')}',
        );
    });
    const pathProvider = MethodChannel('plugins.flutter.io/path_provider');
    late Directory cacheDir;
    await tester.runAsync(() async {
      cacheDir = await Directory.systemTemp.createTemp('drop_map_cache_');
    });
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(pathProvider, (call) async => cacheDir.path);
    addTearDown(() async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(pathProvider, null);
      await tester.runAsync(() async {
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
        try {
          if (await cacheDir.exists()) {
            await cacheDir.delete(recursive: true);
          }
        } catch (_) {
          // flutter_map may still hold the cache handle briefly during teardown.
        }
      });
    });

    await tester.pumpWidget(
      MaterialApp(
        theme: mobileTheme(ThemeData()),
        home: MobilePositioningPage(onOpenDrawer: () {}),
      ),
    );
    await tester.pump();

    void dismissSnackBar() {
      ScaffoldMessenger.of(
        tester.element(find.byType(MobilePositioningPage)),
      ).removeCurrentSnackBar();
    }

    final dropTarget = tester.widget<DropTarget>(find.byType(DropTarget));
    expect(find.byKey(const ValueKey('positioning-drop-overlay')), findsNothing);

    dropTarget.onDragEntered?.call(
      DropEventDetails(
        localPosition: const Offset(40, 40),
        globalPosition: const Offset(40, 40),
      ),
    );
    await tester.pump();
    expect(find.text('释放以导入轨迹文件'), findsOneWidget);

    dropTarget.onDragExited?.call(
      DropEventDetails(
        localPosition: const Offset(40, 40),
        globalPosition: const Offset(40, 40),
      ),
    );
    await tester.pump();
    expect(find.byKey(const ValueKey('positioning-drop-overlay')), findsNothing);

    // Dropping a directory shows a clear rejection message.
    dropTarget.onDragDone?.call(
      DropDoneDetails(
        files: [DropItemFile(tempDir.path)],
        localPosition: Offset.zero,
        globalPosition: Offset.zero,
      ),
    );
    await tester.pump();
    expect(find.text('请拖入轨迹文件（不支持文件夹）'), findsOneWidget);
    dismissSnackBar();
    await tester.pumpAndSettle();

    // Dropping a valid GGA file imports points directly.
    await tester.runAsync(() async {
      dropTarget.onDragDone?.call(
        DropDoneDetails(
          files: [DropItemFile(ggaFile.path)],
          localPosition: Offset.zero,
          globalPosition: Offset.zero,
        ),
      );
      final deadline = DateTime.now().add(const Duration(seconds: 5));
      while (DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
        await tester.pump();
        if (find.textContaining('共载入 2 个轨迹点').evaluate().isNotEmpty) break;
      }
    });
    expect(find.text('文件解析完成，共载入 2 个轨迹点'), findsOneWidget);
    expect(
      tester.widget<TrajectoryLayer>(find.byType(TrajectoryLayer)).points,
      hasLength(2),
    );
    dismissSnackBar();
    await tester.pumpAndSettle();

    // Dropping the same file again reports it was already imported.
    dropTarget.onDragDone?.call(
      DropDoneDetails(
        files: [DropItemFile(ggaFile.path)],
        localPosition: Offset.zero,
        globalPosition: Offset.zero,
      ),
    );
    await tester.pump();
    expect(find.text('所选文件已导入'), findsOneWidget);

    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(milliseconds: 200));
  });

  testWidgets('dropping file while BLE is connected warns without clearing', (
    tester,
  ) async {
    const channel = MethodChannel('test/drop_ble_active');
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

    events.add({'type': 'state', 'state': 'connected', 'mtu': 259});
    await tester.pump();

    final dropTarget = tester.widget<DropTarget>(find.byType(DropTarget));
    dropTarget.onDragDone?.call(
      DropDoneDetails(
        files: [DropItemFile('/tmp/fake.gga')],
        localPosition: Offset.zero,
        globalPosition: Offset.zero,
      ),
    );
    await tester.pump();
    expect(find.text('请先断开蓝牙后再导入文件'), findsOneWidget);
    expect(bluetooth.connection, GnssBleConnection.connected);

    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(milliseconds: 200));
  });

  testWidgets('AndroidHomePage excludes firmware update page and nav item', (
    tester,
  ) async {
    const channel = MethodChannel('test/android_no_fw');
    final events = StreamController<dynamic>.broadcast(sync: true);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async => null);
    final bluetooth = GnssBleService(
      methods: channel,
      events: events.stream,
      backgroundSupported: false,
    );
    late Directory tempDir;
    late GgaLogService logs;
    await tester.runAsync(() async {
      tempDir = await Directory.systemTemp.createTemp('android_no_fw_');
      logs = GgaLogService(
        messages: bluetooth.ggaStream,
        directory: () async => tempDir,
      );
      await logs.ready;
    });
    addTearDown(() async {
      bluetooth.dispose();
      logs.dispose();
      await events.close();
      await tester.runAsync(() async {
        await logs.flush();
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
    });

    await tester.pumpWidget(
      MaterialApp(
        theme: mobileTheme(ThemeData()),
        home: AndroidHomePage(bluetooth: bluetooth, logs: logs),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byType(FirmwareUpdatePage), findsNothing);
    await tester.tap(find.byTooltip('打开导航'));
    await tester.pumpAndSettle();
    expect(find.text('固件更新'), findsNothing);
    expect(find.byType(FirmwareUpdatePage), findsNothing);

    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(milliseconds: 200));
  });
}
