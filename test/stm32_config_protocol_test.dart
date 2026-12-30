import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:rtkmanager/stm32_config_protocol.dart';

String _hex(Uint8List bytes) =>
    bytes.map((b) => b.toRadixString(16).padLeft(2, '0').toUpperCase()).join(' ');

void main() {
  group('STM32 CRC32 and uart_mux framing vectors', () {
    const vectors = <(String, String, String)>[
      (
        'get config',
        'get config*2F4D18CE',
        'AA 55 01 10 00 15 00 67 65 74 20 63 6F 6E 66 69 67 2A 32 46 34 44 31 38 43 45 0D 0A 41 69',
      ),
      (
        'saveconfig',
        'saveconfig*F7BC8AFD',
        'AA 55 01 10 00 15 00 73 61 76 65 63 6F 6E 66 69 67 2A 46 37 42 43 38 41 46 44 0D 0A 4F 6C',
      ),
      (
        'get platform',
        'get platform*915DF7BD',
        'AA 55 01 10 00 17 00 67 65 74 20 70 6C 61 74 66 6F 72 6D 2A 39 31 35 44 46 37 42 44 0D 0A 58 5D',
      ),
      (
        'set netmode 4g',
        'set netmode 4g*8DC493CC',
        'AA 55 01 10 00 19 00 73 65 74 20 6E 65 74 6D 6F 64 65 20 34 67 2A 38 44 43 34 39 33 43 43 0D 0A 8E AF',
      ),
      (
        'set netmode wifi',
        'set netmode wifi*3CE9ED89',
        'AA 55 01 10 00 1B 00 73 65 74 20 6E 65 74 6D 6F 64 65 20 77 69 66 69 2A 33 43 45 39 45 44 38 39 0D 0A 22 03',
      ),
      (
        'set navrate 20',
        'set navrate 20*63EDB460',
        'AA 55 01 10 00 19 00 73 65 74 20 6E 61 76 72 61 74 65 20 32 30 2A 36 33 45 44 42 34 36 30 0D 0A D2 34',
      ),
      (
        'set leverarm 0.20 0.05 -0.80',
        'set leverarm 0.20 0.05 -0.80*B3E00CDF',
        'AA 55 01 10 00 27 00 73 65 74 20 6C 65 76 65 72 61 72 6D 20 30 2E 32 30 20 30 2E 30 35 20 2D 30 2E 38 30 2A 42 33 45 30 30 43 44 46 0D 0A 97 1B',
      ),
      (
        'get sourcetable',
        'get sourcetable*7315C3C1',
        'AA 55 01 10 00 1A 00 67 65 74 20 73 6F 75 72 63 65 74 61 62 6C 65 2A 37 33 31 35 43 33 43 31 0D 0A 62 AB',
      ),
    ];

    for (final (cmd, expectedLine, expectedHex) in vectors) {
      test('encodes "$cmd" identically to STM32 docs vector', () {
        final encoded = encodeStm32ConfigCommand(cmd, seq: 0);
        expect(encoded.lineWithCrc, expectedLine);
        expect(_hex(encoded.frame), expectedHex);
      });
    }

    test('matches README set mqtt on/off CRC32 vectors', () {
      expect(encodeStm32ConfigCommand('set mqtt on').crc32Hex, 'C8BB6527');
      expect(encodeStm32ConfigCommand('set mqtt off').crc32Hex, 'F4D0AD50');
    });
  });

  group('Command preprocessing and validation', () {
    test('auto-encodes UTF-8 Wi-Fi SSID and password to Base64', () {
      expect(
        preprocessStm32Command('set wifi_ssid Lab 2.4G'),
        'set wifi_ssid_b64 TGFiIDIuNEc=',
      );
      expect(
        preprocessStm32Command('set wifi_pass p@ss word!'),
        'set wifi_pass_b64 cEBzcyB3b3JkIQ==',
      );
      expect(
        preprocessStm32Command('set wifi_ssid 办公室'),
        'set wifi_ssid_b64 ${base64Encode(utf8.encode('办公室'))}',
      );
      expect(preprocessStm32Command('set wifi_pass'), 'set wifi_pass_b64');
      expect(
        preprocessStm32Command('set wifi_ssid_b64 TGFiIDIuNEc='),
        'set wifi_ssid_b64 TGFiIDIuNEc=',
      );
    });

    test('reuses valid precomputed CRC32 suffix without double appending', () {
      final encoded = encodeStm32ConfigCommand('get config*2f4d18ce\r\n');
      expect(encoded.payload, 'get config');
      expect(encoded.crc32Hex, '2F4D18CE');
      expect(encoded.lineWithCrc, 'get config*2F4D18CE');
    });

    test('rejects empty, embedded newlines, and over-447-byte commands', () {
      expect(() => encodeStm32ConfigCommand('   '), throwsFormatException);
      expect(
        () => encodeStm32ConfigCommand('get config\r\nsaveconfig'),
        throwsFormatException,
      );
      expect(
        () => encodeStm32ConfigCommand('set ntrip ${'a' * 440}'),
        throwsFormatException,
      );
    });
  });

  group('UartMuxParser streaming and resync', () {
    test('skips IMU noise, false sync headers, and bad CRC16 across 1-byte reads', () {
      final goodFrame = encodeUartMuxFrame(
        type: kUartMuxTypeCmdResp,
        seq: 7,
        payload: Uint8List.fromList(utf8.encode('set navrate 20 OK\r\n')),
      );
      final badFrame = Uint8List.fromList(goodFrame);
      badFrame[badFrame.length - 1] ^= 0xFF;

      final noise = Uint8List.fromList([
        0x59,
        0x53,
        0x01,
        0x00,
        0x02,
        0xAA,
        0xAA,
        0x55,
        0x09, // bad version
        0xAA,
        0x55,
        0x01,
        0x01,
        0x00,
        0xFF,
        0x09, // payload len > 512
      ]);

      final stream = Uint8List.fromList([...noise, ...badFrame, ...goodFrame]);
      final parser = UartMuxParser();
      final frames = <UartMuxFrame>[];
      for (var i = 0; i < stream.length; i++) {
        parser.feed(Uint8List.sublistView(stream, i, i + 1), frames.add);
      }

      expect(frames, hasLength(1));
      expect(frames.single.type, kUartMuxTypeCmdResp);
      expect(frames.single.seq, 7);
      expect(utf8.decode(frames.single.payload), 'set navrate 20 OK\r\n');
      expect(parser.crcErrors, greaterThan(0));
      expect(
        parser.droppedNoiseBytes,
        noise.length + badFrame.length,
      );
    });
  });

  group('Stm32ConfigResponseParser classification', () {
    test('reassembles multi-chunk config JSON including split UTF-8 bytes', () {
      const json = '{"ntrip_url":"u:p@host:8001/M","apn":"cmnet",'
          '"four_g_enabled":true,"net_mode":"wifi","mqtt_enabled":true,'
          '"wifi_ssid":"办公室 2.4G","wifi_password":"secret",'
          '"mqtt_host":"121.37.254.162","mqtt_port":1883,'
          '"mqtt_username":"app","mqtt_password":"pw",'
          '"mqtt_topic":"app","mqtt_client_id":"","mqtt_qos":1,'
          '"leverarm_m":[-0.2,0,-0.8],"nav_rate_hz":20,'
          '"device_sn":"fusion_01020304","nav_fw_version":"1.1.0"}';
      final bytes = Uint8List.fromList(utf8.encode('config $json\r\nget config OK\r\n'));

      final parser = Stm32ConfigResponseParser();
      final events = <Stm32ConfigEvent>[];
      // Split aggressively every 5 bytes so multi-byte UTF-8 chars straddle chunks.
      for (var i = 0; i < bytes.length; i += 5) {
        final end = (i + 5 < bytes.length) ? i + 5 : bytes.length;
        parser.feedBytes(Uint8List.sublistView(bytes, i, end), events.add);
      }

      expect(events, hasLength(2));
      expect(events[0].kind, Stm32ConfigEventKind.configSnapshot);
      expect(events[0].config?.wifiSsid, '办公室 2.4G');
      expect(events[0].config?.navRateHz, 20);
      expect(events[0].displayLines.join('\n'), contains('办公室 2.4G'));
      expect(events[0].displayLines.join('\n'), contains('密码: 已配置'));
      expect(events[1].kind, Stm32ConfigEventKind.ok);
    });

    test('explains errors, platform, and sourcetable streams', () {
      final parser = Stm32ConfigResponseParser();
      final events = <Stm32ConfigEvent>[];
      const text = 'set navrate 15 ERR NAVRATE\r\n'
          'ERR CRC\r\n'
          'platform uav\r\n'
          'get platform OK\r\n'
          'sourcetable begin\r\n'
          'SOURCETABLE 200 OK\r\n'
          'STR;RTCM33_C;Beijing;RTCM 3.3;1004;2;GPS+BDS\r\n'
          'ENDSOURCETABLE\r\n'
          'sourcetable end OK 128\r\n';
      parser.feedBytes(Uint8List.fromList(utf8.encode(text)), events.add);

      expect(events[0].kind, Stm32ConfigEventKind.error);
      expect(events[0].errorCode, 'NAVRATE');
      expect(events[0].errorHint, isNotNull);
      expect(events[1].kind, Stm32ConfigEventKind.error);
      expect(events[1].errorCode, 'CRC');
      expect(events[2].kind, Stm32ConfigEventKind.platform);
      expect(events[2].displayLines.single, contains('uav'));
      expect(events[3].kind, Stm32ConfigEventKind.ok);
      expect(events[4].kind, Stm32ConfigEventKind.sourcetableBegin);
      expect(events[5].kind, Stm32ConfigEventKind.sourcetableMount);
      expect(events[5].mountpoint, 'RTCM33_C');
      expect(events[6].kind, Stm32ConfigEventKind.sourcetableEndOk);
      expect(events[6].displayLines.single, contains('1 个挂载点'));
    });
  });
}
