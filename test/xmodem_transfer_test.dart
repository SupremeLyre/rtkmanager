import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:rtkmanager/xmodem_transfer.dart';

class _FakeXmodemTransport implements FirmwareSerialTransport {
  _FakeXmodemTransport({
    required this.onWrite,
    this.initialBaudRate = 115200,
  }) : _currentBaudRate = initialBaudRate;

  final void Function(Uint8List data, _FakeXmodemTransport self) onWrite;
  final StreamController<Uint8List> _rxController =
      StreamController<Uint8List>.broadcast();
  final List<Uint8List> writes = [];
  int flushCount = 0;
  int drainCount = 0;

  @override
  final int initialBaudRate;

  int _currentBaudRate;

  @override
  int get currentBaudRate => _currentBaudRate;

  @override
  Stream<Uint8List> get rxStream => _rxController.stream;

  void emitRx(List<int> bytes) {
    _rxController.add(Uint8List.fromList(bytes));
  }

  @override
  Future<void> write(Uint8List data) async {
    writes.add(Uint8List.fromList(data));
    onWrite(data, this);
  }

  @override
  Future<void> drainTx() async {
    drainCount++;
  }

  @override
  Future<void> flushInput() async {
    flushCount++;
  }

  @override
  Future<void> setBaudRate(int baudRate) async {
    _currentBaudRate = baudRate;
  }

  Future<void> dispose() async {
    await _rxController.close();
  }
}

Uint8List _makeBootImage({
  required String header,
  required int baudCode,
  required String ack,
  required String version,
  required List<int> bodyAfterVersion,
}) {
  final headerBytes = Uint8List(kBootHeaderLength);
  headerBytes.setRange(0, 4, ascii.encode('BOOT'));
  final h = ascii.encode(header);
  headerBytes.setRange(4, 4 + h.length, h);
  ByteData.sublistView(headerBytes).setInt8(0x13, baudCode);
  final a = ascii.encode(ack);
  headerBytes.setRange(0x14, 0x14 + a.length, a);

  final versionBlock = Uint8List(0x40 - kBootHeaderLength);
  final v = ascii.encode(version);
  versionBlock.setRange(0, v.length, v);

  return Uint8List.fromList([...headerBytes, ...versionBlock, ...bodyAfterVersion]);
}

void main() {
  group('crc16Xmodem', () {
    test('matches standard CRC-16/XMODEM test vectors', () {
      expect(crc16Xmodem(Uint8List(0)), 0x0000);
      expect(crc16Xmodem(Uint8List.fromList(ascii.encode('123456789'))), 0x31C3);
      // Verify single-byte table entries match PISA table at 0x140464620.
      final expectedFirst8 = [
        0x0000,
        0x1021,
        0x2042,
        0x3063,
        0x4084,
        0x50A5,
        0x60C6,
        0x70E7,
      ];
      for (var i = 0; i < expectedFirst8.length; i++) {
        expect(crc16Xmodem(Uint8List.fromList([i])), expectedFirst8[i]);
      }
    });

    test('supports slice start and length', () {
      final data = Uint8List.fromList([0xAA, 0xBB, ...ascii.encode('123456789'), 0xCC]);
      expect(crc16Xmodem(data, 2, 9), 0x31C3);
    });
  });

  group('parseBootLoaderImage', () {
    test('parses 36-byte BOOT header, version string, and strips header from payload', () {
      final raw = _makeBootImage(
        header: 'DLS',
        baudCode: 2,
        ack: 'Delos >',
        version: '324',
        bodyAfterVersion: [1, 2, 3, 4],
      );
      final parsed = parseBootLoaderImage(raw);
      expect(parsed.hasBootHeader, isTrue);
      expect(parsed.headerString, 'DLS');
      expect(parsed.baudCode, 2);
      expect(parsed.targetBaudRate, 460800);
      expect(parsed.ackString, 'Delos >');
      expect(parsed.versionString, '324');
      expect(parsed.payload.length, raw.length - kBootHeaderLength);
      expect(parsed.payload.sublist(0, 3), ascii.encode('324'));
    });

    test('maps all PISA baud codes accurately', () {
      final cases = <int, int>{
        1: 230400,
        2: 460800,
        6: 3000000,
        12: 6000000,
        24: 12000000,
        0: 115200,
        99: 115200,
        -1: 115200,
      };
      cases.forEach((code, expectedBaud) {
        expect(mapBootHeaderBaudCode(code), expectedBaud, reason: 'code=$code');
        final raw = _makeBootImage(
          header: 'DLS',
          baudCode: code,
          ack: 'Delos >',
          version: '',
          bodyAfterVersion: [0x01],
        );
        final parsed = parseBootLoaderImage(raw);
        expect(parsed.targetBaudRate, expectedBaud);
        expect(parsed.versionString, '');
      });
    });

    test('returns raw payload untouched when BOOT magic is absent', () {
      final raw = Uint8List.fromList([0x10, 0x20, 0x30, 0x40, 0x50]);
      final parsed = parseBootLoaderImage(raw);
      expect(parsed.hasBootHeader, isFalse);
      expect(parsed.headerString, isNull);
      expect(parsed.ackString, isNull);
      expect(parsed.targetBaudRate, isNull);
      expect(parsed.baudCode, isNull);
      expect(parsed.versionString, '');
      expect(parsed.payload, raw);
    });
  });

  group('buildXmodem1kPacket', () {
    test('builds CRC-16 frame with single CTRL-Z followed by zero padding', () {
      final payload = Uint8List.fromList([0x41, 0x42, 0x43]);
      final frame = buildXmodem1kPacket(
        packetNumber: 1,
        payload: payload,
        offset: 0,
        length: 3,
        useCrc: true,
      );
      expect(frame.length, 1029);
      expect(frame[0], kXmodemStx);
      expect(frame[1], 1);
      expect(frame[2], 0xFE);
      expect(frame.sublist(3, 6), [0x41, 0x42, 0x43]);
      expect(frame[6], kXmodemCtrlZ);
      expect(frame.sublist(7, 1027).every((b) => b == 0), isTrue);
      final expectedCrc = crc16Xmodem(frame, 3, 1024);
      expect((frame[1027] << 8) | frame[1028], expectedCrc);
    });

    test('builds 8-bit checksum frame with exact 1024-byte block (no CTRL-Z)', () {
      final payload = Uint8List.fromList(List.filled(1024, 0x05));
      final frame = buildXmodem1kPacket(
        packetNumber: 255,
        payload: payload,
        offset: 0,
        length: 1024,
        useCrc: false,
      );
      expect(frame.length, 1028);
      expect(frame[0], kXmodemStx);
      expect(frame[1], 255);
      expect(frame[2], 0);
      expect(frame.sublist(3, 1027), payload);
      expect(frame[1027], (1024 * 0x05) & 0xFF);
    });
  });

  group('XmodemTransfer', () {
    test('transfers multi-block payload in CRC-16 mode and handles packet rollover', () async {
      // 257 * 1024 + 17 bytes -> forces packet number rollover 255 -> 0 -> 1 -> 2.
      final payload = Uint8List(257 * kXmodemBlockSize + 17);
      for (var i = 0; i < payload.length; i++) {
        payload[i] = i & 0xFF;
      }

      final received = <int>[];
      final seqNumbers = <int>[];
      final progress = <int>[];

      final transport = _FakeXmodemTransport(
        onWrite: (data, self) {
          if (data.length == 1029 && data[0] == kXmodemStx) {
            seqNumbers.add(data[1]);
            expect(data[2], (~data[1]) & 0xFF);
            final crc = crc16Xmodem(data, 3, kXmodemBlockSize);
            expect((data[1027] << 8) | data[1028], crc);
            received.addAll(data.sublist(3, 1027));
            self.emitRx([kXmodemAck]);
          } else if (data.length == 1 && data[0] == kXmodemEot) {
            self.emitRx([kXmodemAck]);
          }
        },
      );
      addTearDown(transport.dispose);

      final xmodem = XmodemTransfer(transport);
      final future = xmodem.transmit(
        payload,
        onProgress: (sent, _) => progress.add(sent),
      );
      await Future<void>.delayed(Duration.zero);
      transport.emitRx([kXmodemCrcRequest]);

      final status = await future;
      expect(status, XmodemStatus.success);
      expect(transport.flushCount, 1);
      expect(seqNumbers.length, 258);
      expect(seqNumbers.first, 1);
      expect(seqNumbers[254], 255);
      expect(seqNumbers[255], 0);
      expect(seqNumbers[256], 1);
      expect(seqNumbers[257], 2);
      expect(received.sublist(0, payload.length), payload);
      expect(received[payload.length], kXmodemCtrlZ);
      expect(progress.last, payload.length);
    });

    test('exact 1024-byte multiple sends exact blocks by default and pads when requested', () async {
      final payload = Uint8List.fromList(List.filled(2048, 0x33));
      var frameCount = 0;

      final t1 = _FakeXmodemTransport(
        onWrite: (data, self) {
          if (data[0] == kXmodemStx) {
            frameCount++;
            self.emitRx([kXmodemAck]);
          } else if (data[0] == kXmodemEot) {
            self.emitRx([kXmodemAck]);
          }
        },
      );
      addTearDown(t1.dispose);
      final f1 = XmodemTransfer(t1).transmit(payload);
      await Future<void>.delayed(Duration.zero);
      t1.emitRx([kXmodemCrcRequest]);
      expect(await f1, XmodemStatus.success);
      expect(frameCount, 2);

      var paddedFrameCount = 0;
      Uint8List? lastFrame;
      final t2 = _FakeXmodemTransport(
        onWrite: (data, self) {
          if (data[0] == kXmodemStx) {
            paddedFrameCount++;
            lastFrame = data;
            self.emitRx([kXmodemAck]);
          } else if (data[0] == kXmodemEot) {
            self.emitRx([kXmodemAck]);
          }
        },
      );
      addTearDown(t2.dispose);
      final f2 = XmodemTransfer(t2).transmit(payload, padExactMultiple: true);
      await Future<void>.delayed(Duration.zero);
      t2.emitRx([kXmodemCrcRequest]);
      expect(await f2, XmodemStatus.success);
      expect(paddedFrameCount, 3);
      expect(lastFrame![3], kXmodemCtrlZ);
      expect(lastFrame!.sublist(4, 1027).every((b) => b == 0), isTrue);
    });

    test('supports 8-bit checksum mode on NAK handshake and retries NAKed packet', () async {
      final payload = Uint8List.fromList(List.generate(50, (i) => i));
      var dataWrites = 0;
      final transport = _FakeXmodemTransport(
        onWrite: (data, self) {
          if (data[0] == kXmodemStx) {
            expect(data.length, 1028);
            dataWrites++;
            if (dataWrites == 1) {
              self.emitRx([kXmodemNak]);
            } else {
              self.emitRx([kXmodemAck]);
            }
          } else if (data[0] == kXmodemEot) {
            self.emitRx([kXmodemAck]);
          }
        },
      );
      addTearDown(transport.dispose);

      final future = XmodemTransfer(transport).transmit(payload);
      await Future<void>.delayed(Duration.zero);
      transport.emitRx([kXmodemNak]);

      expect(await future, XmodemStatus.success);
      expect(dataWrites, 2);
    });

    test('sends 3x CAN when packet retries are exhausted', () async {
      final payload = Uint8List.fromList([1, 2, 3]);
      final transport = _FakeXmodemTransport(
        onWrite: (data, self) {
          if (data[0] == kXmodemStx) {
            self.emitRx([kXmodemNak]);
          }
        },
      );
      addTearDown(transport.dispose);

      final future = XmodemTransfer(transport).transmit(payload, maxRetries: 3);
      await Future<void>.delayed(Duration.zero);
      transport.emitRx([kXmodemCrcRequest]);

      expect(await future, XmodemStatus.packetRetryExceeded);
      final trailingCans = transport.writes
          .where((w) => w.length == 1 && w[0] == kXmodemCan)
          .length;
      expect(trailingCans, 3);
    });

    test('replies ACK and aborts when remote sends CAN', () async {
      final transport = _FakeXmodemTransport(onWrite: (_, _) {});
      addTearDown(transport.dispose);

      final future = XmodemTransfer(transport).transmit(Uint8List.fromList([1]));
      await Future<void>.delayed(Duration.zero);
      transport.emitRx([kXmodemCan]);

      expect(await future, XmodemStatus.cancelledByRemote);
      expect(transport.writes.last, [kXmodemAck]);
    });

    test('sends 3x CAN on handshake timeout', () async {
      final transport = _FakeXmodemTransport(onWrite: (_, _) {});
      addTearDown(transport.dispose);

      final status = await XmodemTransfer(transport).transmit(
        Uint8List.fromList([1]),
        byteTimeout: const Duration(milliseconds: 20),
      );
      expect(status, XmodemStatus.syncTimeout);
      expect(transport.writes.length, 3);
      expect(transport.writes.every((w) => w.length == 1 && w[0] == kXmodemCan), isTrue);
    });

    test('supports immediate user cancellation', () async {
      final transport = _FakeXmodemTransport(onWrite: (_, _) {});
      addTearDown(transport.dispose);

      final xmodem = XmodemTransfer(transport);
      final future = xmodem.transmit(
        Uint8List.fromList([1, 2, 3]),
        byteTimeout: const Duration(seconds: 5),
      );
      await Future<void>.delayed(const Duration(milliseconds: 10));
      xmodem.cancel();

      expect(await future, XmodemStatus.cancelledByUser);
      final cans = transport.writes
          .where((w) => w.length == 1 && w[0] == kXmodemCan)
          .length;
      expect(cans, 3);
    });
  });
}
