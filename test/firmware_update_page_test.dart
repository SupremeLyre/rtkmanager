import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rtkmanager/firmware_update_page.dart';
import 'package:rtkmanager/firmware_update_service.dart';
import 'package:rtkmanager/main.dart';
import 'package:rtkmanager/serial_debug_page.dart';
import 'package:rtkmanager/serial_service.dart';
import 'package:rtkmanager/xmodem_transfer.dart';

class _QueueFilePicker extends FilePicker {
  _QueueFilePicker(this.paths);
  final List<String> paths;
  int _index = 0;

  @override
  Future<FilePickerResult?> pickFiles({
    String? dialogTitle,
    String? initialDirectory,
    FileType type = FileType.any,
    List<String>? allowedExtensions,
    Function(FilePickerStatus)? onFileLoading,
    bool allowCompression = false,
    int compressionQuality = 0,
    bool allowMultiple = false,
    bool withData = false,
    bool withReadStream = false,
    bool lockParentWindow = false,
    bool readSequential = false,
  }) async {
    final path = paths[_index++];
    return FilePickerResult([
      PlatformFile(
        path: path,
        name: path.split(Platform.pathSeparator).last,
        size: File(path).lengthSync(),
      ),
    ]);
  }
}

class _InstantDelosTransport implements FirmwareSerialTransport {
  _InstantDelosTransport({
    required this.initialBaudRate,
    required this.onMonitor,
  }) : _currentBaudRate = initialBaudRate;

  final void Function(String line) onMonitor;
  final StreamController<Uint8List> _rx = StreamController<Uint8List>.broadcast();
  int _step = 0;

  @override
  final int initialBaudRate;

  int _currentBaudRate;

  @override
  int get currentBaudRate => _currentBaudRate;

  @override
  Stream<Uint8List> get rxStream => _rx.stream;

  void _emit(List<int> bytes) {
    final data = Uint8List.fromList(bytes);
    onMonitor(formatSerialMonitorBytes(data, isSend: false));
    scheduleMicrotask(() {
      if (!_rx.isClosed) _rx.add(data);
    });
  }

  @override
  Future<void> write(Uint8List data) async {
    onMonitor(formatSerialMonitorBytes(data, isSend: true));
    final text = latin1.decode(data);
    if (_step == 0 && text == 'DLS') {
      _step = 1;
      _emit(latin1.encode('CCC'));
      Timer(const Duration(milliseconds: 25), () => _emit([kXmodemCrcRequest]));
    } else if (_step == 1 && data[0] == kXmodemStx) {
      _emit([kXmodemAck]);
    } else if (_step == 1 && data[0] == kXmodemEot) {
      _step = 2;
      _emit([kXmodemAck]);
    } else if (_step == 2 && text == 'xmodem pkg\r\n') {
      _step = 3;
      _emit(latin1.encode('Waiting for XMODEM transfer ... '));
      Timer(const Duration(milliseconds: 25), () => _emit([kXmodemCrcRequest]));
    } else if (_step == 3 && data[0] == kXmodemStx) {
      _emit([kXmodemAck]);
    } else if (_step == 3 && data[0] == kXmodemEot) {
      _step = 4;
      _emit([kXmodemAck]);
      Timer(
        const Duration(milliseconds: 5),
        () => _emit(latin1.encode('Download and flash success')),
      );
    }
  }

  @override
  Future<void> drainTx() async {}

  @override
  Future<void> flushInput() async {}

  @override
  Future<void> setBaudRate(int baudRate) async {
    _currentBaudRate = baudRate;
    onMonitor('[Baud]$baudRate');
    if (_step == 2 && baudRate == 460800) {
      _emit(latin1.encode('Delos >'));
    }
  }

  Future<void> dispose() => _rx.close();
}

Uint8List _syntheticBootLoader() {
  final bytes = Uint8List(kBootHeaderLength + 256);
  bytes.setRange(0, 4, ascii.encode('BOOT'));
  bytes.setRange(4, 7, ascii.encode('DLS'));
  ByteData.sublistView(bytes).setInt8(0x13, 2);
  bytes.setRange(0x14, 0x1B, ascii.encode('Delos >'));
  bytes.setRange(kBootHeaderLength, kBootHeaderLength + 3, ascii.encode('324'));
  return bytes;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('loads BOOT loader metadata, validates auth code, and completes update UI', (
    tester,
  ) async {
    final tempDir = Directory.systemTemp.createTempSync('fw_page_test_');
    addTearDown(() => tempDir.deleteSync(recursive: true));
    final loaderFile = File('${tempDir.path}${Platform.pathSeparator}utility.pkg')
      ..writeAsBytesSync(_syntheticBootLoader());
    final fwFile = File('${tempDir.path}${Platform.pathSeparator}app.pkg')
      ..writeAsBytesSync(Uint8List.fromList(List.filled(128, 0x42)));

    FilePicker.platform = _QueueFilePicker([loaderFile.path, fwFile.path]);

    late _InstantDelosTransport fakeTransport;
    final controller = FirmwareUpdateController(
      transportFactory: ({
        required portName,
        required baudRate,
        required onMonitor,
      }) async {
        fakeTransport = _InstantDelosTransport(
          initialBaudRate: baudRate,
          onMonitor: onMonitor,
        );
        return (transport: fakeTransport, close: fakeTransport.dispose);
      },
    );
    addTearDown(controller.dispose);

    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1200, 900);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);

    await tester.pumpWidget(
      MaterialApp(
        home: FirmwareUpdatePage(
          controller: controller,
          listSerialPorts: () => ['COM9'],
        ),
      ),
    );
    await tester.pumpAndSettle();

    // Pick loader & firmware files via UI buttons.
    await tester.tap(find.byKey(const ValueKey('fw-pick-loader')));
    for (var i = 0;
        i < 100 && controller.loaderBytes == null && controller.loaderError == null;
        i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
      await tester.pump();
    }
    await tester.pumpAndSettle();
    expect(controller.loaderError, isNull);
    expect(controller.loaderBytes, isNotNull);
    expect(find.text('Header: DLS'), findsOneWidget);
    expect(find.text('波特率: 460800'), findsOneWidget);
    expect(find.text('Ack: Delos >'), findsOneWidget);
    expect(find.text('版本: 324'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('fw-pick-pkg')));
    for (var i = 0;
        i < 100 && controller.firmwareBytes == null && controller.firmwareError == null;
        i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
      await tester.pump();
    }
    await tester.pumpAndSettle();
    expect(controller.firmwareError, isNull);
    expect(controller.firmwareBytes, isNotNull);

    // Authorization mode blocks wrong auth code.
    controller.setMode(FirmwareUpdateMode.authorizationFile);
    controller.setAuthCode('bad');
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('fw-start-button')));
    await tester.pumpAndSettle();
    expect(find.textContaining('授权码校验失败'), findsWidgets);

    // Switch back to receiver firmware mode and execute full update.
    controller.setMode(FirmwareUpdateMode.receiverFirmware);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('fw-start-button')));
    for (var i = 0; i < 200 && controller.isUpdating; i++) {
      await tester.pump(const Duration(milliseconds: 20));
    }
    await tester.pumpAndSettle();

    expect(controller.isUpdating, isFalse);
    expect(controller.lastResult?.succeeded, isTrue);
    expect(find.byType(Card), findsOneWidget);
    expect(find.text('100%'), findsOneWidget);
    expect(find.textContaining('固件升级成功'), findsOneWidget);
    expect(find.textContaining('7. 升级完成'), findsWidgets);

    await tester.pumpWidget(const SizedBox());
    await tester.pumpAndSettle();
  });

  testWidgets('HomePage drawer navigates to FirmwareUpdatePage at index 7', (
    tester,
  ) async {
    await tester.pumpWidget(const MyApp());
    await tester.tap(find.byIcon(Icons.menu));
    await tester.pumpAndSettle();

    final navItem = find.byKey(const ValueKey('desktop-nav-7'));
    await tester.scrollUntilVisible(
      navItem,
      200,
      scrollable: find.descendant(
        of: find.byType(Drawer),
        matching: find.byType(Scrollable),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.widgetWithText(ListTile, '固件更新'), findsOneWidget);
    await tester.tap(navItem);
    await tester.pumpAndSettle();

    expect(find.text('XMODEM-1K 双阶段串口烧录'), findsOneWidget);
    expect(find.widgetWithText(AppBar, '固件更新'), findsOneWidget);
    expect(find.text('GNSS 固件更新'), findsOneWidget);
    expect(find.byType(Card), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets(
    'prioritizes open serial debug port and syncs non-standard baud rate',
    (tester) async {
      final tempDir = Directory.systemTemp.createTempSync('fw_reuse_test_');
      addTearDown(() => tempDir.deleteSync(recursive: true));
      final loaderFile = File(
        '${tempDir.path}${Platform.pathSeparator}utility.pkg',
      )..writeAsBytesSync(_syntheticBootLoader());
      final fwFile = File('${tempDir.path}${Platform.pathSeparator}app.pkg')
        ..writeAsBytesSync(Uint8List.fromList(List.filled(128, 0x42)));

      final openSvc = SerialService.create()
        ..attachOpenPortForTest(portName: 'COM9', baudRate: 3000000);
      addTearDown(openSvc.detachOpenPortForTest);

      String? capturedPort;
      int? capturedBaud;
      final controller = FirmwareUpdateController(
        transportFactory: ({
          required portName,
          required baudRate,
          required onMonitor,
        }) async {
          capturedPort = portName;
          capturedBaud = baudRate;
          final fakeTransport = _InstantDelosTransport(
            initialBaudRate: baudRate,
            onMonitor: onMonitor,
          );
          return (transport: fakeTransport, close: fakeTransport.dispose);
        },
      );
      addTearDown(controller.dispose);
      await tester.runAsync(() async {
        await controller.loadLoaderFile(loaderFile.path);
        await controller.loadFirmwareFile(fwFile.path);
      });

      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1200, 900);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);

      await tester.pumpWidget(
        MaterialApp(
          home: FirmwareUpdatePage(
            controller: controller,
            listSerialPorts: () => ['COM1', 'COM9'],
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(controller.selectedPort, 'COM9');
      expect(controller.initialBaudRate, 3000000);
      expect(find.text('直接复用串口调试助手 (3000000 bps)'), findsOneWidget);
      expect(find.byKey(const ValueKey('fw-connected-port-COM9')), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('fw-start-button')));
      for (var i = 0; i < 200 && controller.isUpdating; i++) {
        await tester.pump(const Duration(milliseconds: 20));
      }
      await tester.pumpAndSettle();

      expect(capturedPort, 'COM9');
      expect(capturedBaud, 3000000);
      expect(controller.lastResult?.succeeded, isTrue);
      expect(
        controller.stepLogs.any((l) => l.contains('直接复用串口调试助手已打开的串口 COM9')),
        isTrue,
      );

      await tester.pumpWidget(const SizedBox());
      await tester.pumpAndSettle();
    },
  );

  testWidgets('reacts when a serial port opens after page mount', (
    tester,
  ) async {
    final controller = FirmwareUpdateController();
    addTearDown(controller.dispose);

    await tester.pumpWidget(
      MaterialApp(
        home: FirmwareUpdatePage(
          controller: controller,
          listSerialPorts: () => ['COM1'],
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(controller.selectedPort, 'COM1');

    final openSvc = SerialService.create()
      ..attachOpenPortForTest(portName: 'COM7', baudRate: 460800);
    addTearDown(openSvc.detachOpenPortForTest);
    await tester.pumpAndSettle();

    expect(controller.selectedPort, 'COM7');
    expect(controller.initialBaudRate, 460800);
    expect(find.byKey(const ValueKey('fw-connected-port-COM7')), findsOneWidget);

    await tester.pumpWidget(const SizedBox());
    await tester.pumpAndSettle();
  });

  testWidgets('SerialDebugPage hands off open port directly to firmware update', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1280, 900);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);

    final mainSvc = SerialService()
      ..attachOpenPortForTest(portName: 'COM5', baudRate: 921600);
    addTearDown(mainSvc.detachOpenPortForTest);

    await tester.pumpWidget(const MyApp());
    await tester.pumpAndSettle();

    final openFwBtn = find.byKey(const ValueKey('serial-open-firmware-update'));
    expect(openFwBtn, findsOneWidget);
    await tester.ensureVisible(openFwBtn);
    await tester.tap(openFwBtn);
    await tester.pumpAndSettle();

    expect(find.widgetWithText(AppBar, '固件更新'), findsOneWidget);
    expect(find.text('GNSS 固件更新'), findsOneWidget);
    expect(find.byKey(const ValueKey('fw-connected-port-COM5')), findsOneWidget);
    expect(find.text('直接复用串口调试助手 (921600 bps)'), findsOneWidget);
    expect(tester.takeException(), isNull);

    await tester.pumpWidget(const SizedBox());
    await tester.pumpAndSettle();
  });

  testWidgets('SerialDebugPage blocks closing a tab locked by firmware update', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1280, 900);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);

    await tester.pumpWidget(
      MaterialApp(
        home: SerialDebugPage(onOpenFirmwareUpdate: (_) {}),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byTooltip('新建串口连接'));
    await tester.pumpAndSettle();

    final content = tester.widget<SerialDebugContent>(
      find.byType(SerialDebugContent),
    );
    final secondService = content.serialService
      ..attachOpenPortForTest(portName: 'COM6', baudRate: 115200)
      ..setLockedForFirmwareUpdateForTest(true);
    addTearDown(secondService.detachOpenPortForTest);
    await tester.pumpAndSettle();

    await tester.tap(find.byTooltip('关闭串口 2'));
    await tester.pumpAndSettle();

    expect(find.text('串口 2'), findsOneWidget);
    expect(find.text('该串口正在进行固件升级，请先停止升级后再关闭标签页'), findsOneWidget);
    expect(secondService.isOpen, isTrue);

    await tester.pumpWidget(const SizedBox());
    await tester.pumpAndSettle();
  });

  for (final (size, scale, brightness) in [
    (const Size(375, 812), 1.0, Brightness.light),
    (const Size(812, 375), 2.0, Brightness.light),
    (const Size(1440, 900), 1.0, Brightness.dark),
  ]) {
    testWidgets(
      'FirmwareUpdatePage renders single card at $size / $scale / $brightness',
      (tester) async {
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = size;
        addTearDown(tester.view.resetDevicePixelRatio);
        addTearDown(tester.view.resetPhysicalSize);

        final controller = FirmwareUpdateController();
        addTearDown(controller.dispose);

        await tester.pumpWidget(
          MaterialApp(
            theme: ThemeData(
              colorScheme: ColorScheme.fromSeed(
                seedColor: Colors.blue,
                brightness: brightness,
              ),
              useMaterial3: true,
            ),
            builder: (context, child) => MediaQuery(
              data: MediaQuery.of(context).copyWith(
                textScaler: TextScaler.linear(scale),
                disableAnimations: true,
              ),
              child: child!,
            ),
            home: FirmwareUpdatePage(
              controller: controller,
              listSerialPorts: () => ['COM9'],
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.byType(Card), findsOneWidget);
        expect(find.widgetWithText(AppBar, '固件更新'), findsOneWidget);
        expect(find.text('GNSS 固件更新'), findsOneWidget);
        expect(tester.takeException(), isNull);

        await tester.pumpWidget(const SizedBox());
        await tester.pumpAndSettle();
      },
    );
  }
}
