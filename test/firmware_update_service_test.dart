import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:rtkmanager/firmware_update_service.dart';
import 'package:rtkmanager/xmodem_transfer.dart';

Uint8List _buildBootLoader({
  String header = 'DLS',
  int baudCode = 2,
  String ack = 'Delos >',
  String version = '324',
  int bodySize = 1200,
}) {
  final headerBytes = Uint8List(kBootHeaderLength);
  headerBytes.setRange(0, 4, ascii.encode('BOOT'));
  final h = ascii.encode(header);
  headerBytes.setRange(4, 4 + h.length, h);
  ByteData.sublistView(headerBytes).setInt8(0x13, baudCode);
  final a = ascii.encode(ack);
  headerBytes.setRange(0x14, 0x14 + a.length, a);

  final payload = Uint8List(bodySize);
  final v = ascii.encode(version);
  payload.setRange(0, v.length, v);
  for (var i = v.length; i < bodySize; i++) {
    payload[i] = i & 0xFF;
  }
  return Uint8List.fromList([...headerBytes, ...payload]);
}

enum _DeviceStage {
  romWaitReset,
  romWaitLoaderXmodem,
  loaderWaitPrompt,
  loaderWaitPkgCmd,
  loaderWaitPkgXmodem,
  flashing,
  done,
}

class _VirtualDelosTransport implements FirmwareSerialTransport {
  _VirtualDelosTransport({
    required this.initialBaudRate,
    this.requireNoWakeup = false,
    this.failInStep4 = false,
    this.failInStep6Text,
  }) : _currentBaudRate = initialBaudRate;

  static const int _targetBaudRate = 460800;

  final bool requireNoWakeup;
  final bool failInStep4;
  final String? failInStep6Text;

  final StreamController<Uint8List> _rxController =
      StreamController<Uint8List>.broadcast();
  final List<int> baudHistory = [];
  final List<String> resetCommands = [];
  final List<int> loaderReceivedBytes = [];
  final List<int> pkgReceivedBytes = [];
  int noWakeupCount = 0;

  _DeviceStage _stage = _DeviceStage.romWaitReset;
  bool _sawResetCommand = false;
  int _dlsCount = 0;

  @override
  final int initialBaudRate;

  int _currentBaudRate;

  @override
  int get currentBaudRate => _currentBaudRate;

  @override
  Stream<Uint8List> get rxStream => _rxController.stream;

  void _emitText(String text) {
    scheduleMicrotask(() {
      if (!_rxController.isClosed) {
        _rxController.add(Uint8List.fromList(latin1.encode(text)));
      }
    });
  }

  void _emitBytes(List<int> bytes) {
    scheduleMicrotask(() {
      if (!_rxController.isClosed) {
        _rxController.add(Uint8List.fromList(bytes));
      }
    });
  }

  @override
  Future<void> write(Uint8List data) async {
    final text = latin1.decode(data);
    switch (_stage) {
      case _DeviceStage.romWaitReset:
        if (_currentBaudRate == initialBaudRate && text.contains(r'$KMDSOFTRST')) {
          resetCommands.add(text);
          _sawResetCommand = true;
        } else if (_currentBaudRate == 115200 && text == 'DLS') {
          _dlsCount++;
          if (_sawResetCommand || _dlsCount >= 2) {
            _stage = _DeviceStage.romWaitLoaderXmodem;
            _emitText('CCC');
            // Emit 'C' shortly after step 2 flushes input.
            Timer(const Duration(milliseconds: 5), () {
              if (!_rxController.isClosed &&
                  _stage == _DeviceStage.romWaitLoaderXmodem) {
                _emitBytes([kXmodemCrcRequest]);
              }
            });
          }
        }
      case _DeviceStage.romWaitLoaderXmodem:
        if (data.length == 1029 && data[0] == kXmodemStx) {
          loaderReceivedBytes.addAll(data.sublist(3, 1027));
          _emitBytes([kXmodemAck]);
        } else if (data.length == 1 && data[0] == kXmodemEot) {
          _stage = _DeviceStage.loaderWaitPrompt;
          _emitBytes([kXmodemAck]);
        }
      case _DeviceStage.loaderWaitPrompt:
        if (text == 'no\r\n') {
          noWakeupCount++;
          if (requireNoWakeup && _currentBaudRate == _targetBaudRate) {
            _stage = _DeviceStage.loaderWaitPkgCmd;
            _emitText('Delos >');
          }
        }
      case _DeviceStage.loaderWaitPkgCmd:
        if (text == 'xmodem pkg\r\n') {
          if (failInStep4) {
            return;
          }
          _stage = _DeviceStage.loaderWaitPkgXmodem;
          _emitText('Waiting for XMODEM transfer ... ');
          Timer(const Duration(milliseconds: 5), () {
            if (!_rxController.isClosed &&
                _stage == _DeviceStage.loaderWaitPkgXmodem) {
              _emitBytes([kXmodemCrcRequest]);
            }
          });
        }
      case _DeviceStage.loaderWaitPkgXmodem:
        if (data.length == 1029 && data[0] == kXmodemStx) {
          pkgReceivedBytes.addAll(data.sublist(3, 1027));
          _emitBytes([kXmodemAck]);
        } else if (data.length == 1 && data[0] == kXmodemEot) {
          _stage = _DeviceStage.flashing;
          _emitBytes([kXmodemAck]);
          Timer(const Duration(milliseconds: 10), () {
            if (!_rxController.isClosed) {
              _stage = _DeviceStage.done;
              _emitText(
                failInStep6Text ?? 'Download and flash success, 2100 bytes flashed',
              );
            }
          });
        }
      case _DeviceStage.flashing:
      case _DeviceStage.done:
        break;
    }
  }

  @override
  Future<void> drainTx() async {}

  @override
  Future<void> flushInput() async {}

  @override
  Future<void> setBaudRate(int baudRate) async {
    _currentBaudRate = baudRate;
    baudHistory.add(baudRate);
    if (_stage == _DeviceStage.loaderWaitPrompt &&
        baudRate == _targetBaudRate &&
        !requireNoWakeup) {
      _stage = _DeviceStage.loaderWaitPkgCmd;
      _emitText('Delos >');
    }
  }

  Future<void> dispose() async {
    await _rxController.close();
  }
}

const _fastTimings = FirmwareUpdateTimings(
  tickInterval: Duration(milliseconds: 1),
  autoResetPeriodTicks: 10,
  autoResetBurstTicks: 3,
  loaderStartDelayTicks: 2,
  promptWindowTicks: 5,
  maxPromptRetries: 4,
  waitXmodemTimeoutTicks: 10,
  flashTimeoutTicks: 80,
  flashProgressReportTicks: 5,
  xmodemByteTimeout: Duration(milliseconds: 200),
);

void main() {
  group('FirmwareUpdateEngine', () {
    test('completes full 7-step BOOT-header update and restores initial baud rate', () async {
      final loader = _buildBootLoader(bodySize: 1200);
      final firmware = Uint8List.fromList(List.generate(2100, (i) => (i * 7) & 0xFF));
      final transport = _VirtualDelosTransport(initialBaudRate: 921600);
      addTearDown(transport.dispose);

      final steps = <FirmwareUpdateStep>[];
      final engine = FirmwareUpdateEngine(
        transport,
        timings: _fastTimings,
        onProgress: (p) {
          if (steps.isEmpty || steps.last != p.step) {
            steps.add(p.step);
          }
        },
      );

      final result = await engine.run(
        FirmwareUpdateConfig(
          loaderBytes: loader,
          firmwareBytes: firmware,
          autoResetEnabled: true,
          autoResetCommand: r'$KMDSOFTRST',
          blCommand: 'xmodem pkg',
        ),
      );

      expect(result.succeeded, isTrue);
      expect(result.cancelled, isFalse);
      expect(result.finalStep, FirmwareUpdateStep.finish);
      expect(result.finalPercent, 100);
      expect(result.parsedBootLoader?.hasBootHeader, isTrue);
      expect(result.parsedBootLoader?.targetBaudRate, 460800);

      // Auto-reset command never accumulates repeated CRLFs.
      expect(transport.resetCommands, isNotEmpty);
      expect(
        transport.resetCommands.every((cmd) => cmd == '\$KMDSOFTRST\r\n'),
        isTrue,
      );

      // Loader had its 36-byte BOOT header stripped; firmware was sent verbatim.
      final expectedLoaderPayload = Uint8List.sublistView(loader, kBootHeaderLength);
      expect(
        transport.loaderReceivedBytes.sublist(0, expectedLoaderPayload.length),
        expectedLoaderPayload,
      );
      expect(transport.pkgReceivedBytes.sublist(0, firmware.length), firmware);

      // Step order and baud restoration.
      expect(steps, [
        FirmwareUpdateStep.waitReset,
        FirmwareUpdateStep.transferLoader,
        FirmwareUpdateStep.waitLoaderStart,
        FirmwareUpdateStep.waitPkgPrompt,
        FirmwareUpdateStep.transferPackage,
        FirmwareUpdateStep.waitFlash,
        FirmwareUpdateStep.finish,
      ]);
      expect(transport.baudHistory, containsAllInOrder([115200, 460800, 921600]));
      expect(transport.currentBaudRate, 921600);
    });

    test('wakes silent loader prompt in step 3 by sending no\\r\\n', () async {
      final loader = _buildBootLoader(bodySize: 512);
      final firmware = Uint8List.fromList(List.filled(512, 0x5A));
      final transport = _VirtualDelosTransport(
        initialBaudRate: 115200,
        requireNoWakeup: true,
      );
      addTearDown(transport.dispose);

      final result = await FirmwareUpdateEngine(
        transport,
        timings: _fastTimings,
      ).run(
        FirmwareUpdateConfig(
          loaderBytes: loader,
          firmwareBytes: firmware,
        ),
      );

      expect(result.succeeded, isTrue);
      expect(transport.noWakeupCount, greaterThanOrEqualTo(1));
      expect(transport.currentBaudRate, 115200);
    });

    test('fails fast on device flash error and restores initial baud rate', () async {
      final loader = _buildBootLoader(bodySize: 256);
      final firmware = Uint8List.fromList(List.filled(256, 0x11));
      final transport = _VirtualDelosTransport(
        initialBaudRate: 921600,
        failInStep6Text: 'Download and flash failed: -3',
      );
      addTearDown(transport.dispose);

      final result = await FirmwareUpdateEngine(
        transport,
        timings: _fastTimings,
      ).run(
        FirmwareUpdateConfig(
          loaderBytes: loader,
          firmwareBytes: firmware,
        ),
      );

      expect(result.succeeded, isFalse);
      expect(result.cancelled, isFalse);
      expect(result.finalStep, FirmwareUpdateStep.waitFlash);
      expect(result.errorMessage, contains('Download and flash failed'));
      expect(transport.currentBaudRate, 921600);
    });

    test('rejects step 4 timeout and restores initial baud rate', () async {
      final loader = _buildBootLoader(bodySize: 256);
      final firmware = Uint8List.fromList(List.filled(256, 0x22));
      final transport = _VirtualDelosTransport(
        initialBaudRate: 921600,
        failInStep4: true,
      );
      addTearDown(transport.dispose);

      final result = await FirmwareUpdateEngine(
        transport,
        timings: _fastTimings,
      ).run(
        FirmwareUpdateConfig(
          loaderBytes: loader,
          firmwareBytes: firmware,
        ),
      );

      expect(result.succeeded, isFalse);
      expect(result.finalStep, FirmwareUpdateStep.waitPkgPrompt);
      expect(transport.currentBaudRate, 921600);
    });

    test('cancels cleanly during step 1 and restores initial baud rate', () async {
      final loader = _buildBootLoader(bodySize: 256);
      final firmware = Uint8List.fromList(List.filled(256, 0x33));
      final transport = _SilentTransport(initialBaudRate: 230400);
      addTearDown(transport.dispose);

      final engine = FirmwareUpdateEngine(transport, timings: _fastTimings);
      final future = engine.run(
        FirmwareUpdateConfig(
          loaderBytes: loader,
          firmwareBytes: firmware,
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 10));
      engine.cancel();

      final result = await future;
      expect(result.succeeded, isFalse);
      expect(result.cancelled, isTrue);
      expect(result.finalStep, FirmwareUpdateStep.waitReset);
      expect(transport.currentBaudRate, 230400);
    });

    test('rejects wrong auth code and oversized files before touching serial', () async {
      final transport = _SilentTransport(initialBaudRate: 115200);
      addTearDown(transport.dispose);
      final engine = FirmwareUpdateEngine(transport, timings: _fastTimings);

      final authFail = await engine.run(
        FirmwareUpdateConfig(
          loaderBytes: _buildBootLoader(bodySize: 64),
          firmwareBytes: Uint8List(64),
          mode: FirmwareUpdateMode.authorizationFile,
          authCode: 'wrong',
        ),
      );
      expect(authFail.succeeded, isFalse);
      expect(authFail.errorMessage, contains('授权码'));
      expect(transport.writeCount, 0);

      final oversized = await engine.run(
        FirmwareUpdateConfig(
          loaderBytes: _buildBootLoader(bodySize: 64),
          firmwareBytes: Uint8List(kMaxFirmwareFileBytes + 1),
        ),
      );
      expect(oversized.succeeded, isFalse);
      expect(oversized.errorMessage, contains('16 MiB'));
      expect(transport.writeCount, 0);
    });

    test('flushes stale input before handshake and fails cleanly on rxStream error', () async {
      final transport = _SilentTransport(initialBaudRate: 115200);
      addTearDown(transport.dispose);
      final engine = FirmwareUpdateEngine(transport, timings: _fastTimings);

      final future = engine.run(
        FirmwareUpdateConfig(
          loaderBytes: _buildBootLoader(bodySize: 64),
          firmwareBytes: Uint8List(64),
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect(transport.events.first, 'flushInput');
      expect(transport.writeCount, greaterThan(0));

      transport.emitError(StateError('USB disconnected'));
      final result = await future;
      expect(result.succeeded, isFalse);
      expect(result.cancelled, isFalse);
      expect(result.errorMessage, contains('串口通信异常'));
      expect(result.errorMessage, contains('USB disconnected'));
    });
  });

  group('formatSerialMonitorBytes', () {
    test('formats single control bytes and previews long payloads', () {
      expect(formatSerialMonitorBytes(Uint8List.fromList([0x06]), isSend: false), '[Recv]1Byte: ACK');
      expect(formatSerialMonitorBytes(Uint8List.fromList([0x15]), isSend: false), '[Recv]1Byte: NAK');
      expect(formatSerialMonitorBytes(Uint8List.fromList([0x18]), isSend: false), '[Recv]1Byte: CAN');
      expect(formatSerialMonitorBytes(Uint8List.fromList([0x02]), isSend: false), '[Recv]1Byte: STX');
      expect(formatSerialMonitorBytes(Uint8List.fromList([0x04]), isSend: false), '[Recv]1Byte: EOT');
      expect(formatSerialMonitorBytes(Uint8List.fromList([0x1A]), isSend: false), '[Recv]1Byte: CTRLZ');
      expect(formatSerialMonitorBytes(Uint8List.fromList([0x43]), isSend: false), '[Recv]1Byte: 0x43');
      expect(
        formatSerialMonitorBytes(Uint8List.fromList(ascii.encode('0123456789')), isSend: true),
        '[Send]10Bytes: 01234567...',
      );
    });
  });
}

class _SilentTransport implements FirmwareSerialTransport {
  _SilentTransport({required this.initialBaudRate})
    : _currentBaudRate = initialBaudRate;

  final StreamController<Uint8List> _rxController =
      StreamController<Uint8List>.broadcast();
  final List<String> events = [];
  int writeCount = 0;

  void emitError(Object error) {
    if (!_rxController.isClosed) {
      _rxController.addError(error);
    }
  }

  @override
  final int initialBaudRate;

  int _currentBaudRate;

  @override
  int get currentBaudRate => _currentBaudRate;

  @override
  Stream<Uint8List> get rxStream => _rxController.stream;

  @override
  Future<void> write(Uint8List data) async {
    events.add('write');
    writeCount++;
  }

  @override
  Future<void> drainTx() async {}

  @override
  Future<void> flushInput() async {
    events.add('flushInput');
  }

  @override
  Future<void> setBaudRate(int baudRate) async {
    _currentBaudRate = baudRate;
  }

  Future<void> dispose() async {
    await _rxController.close();
  }
}
