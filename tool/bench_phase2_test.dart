import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:rtkmanager/gnss_ble_service.dart';
import 'package:rtkmanager/imu_history.dart';
import 'package:rtkmanager/mqtt_position_archive.dart';
import 'package:rtkmanager/mqtt_position_service.dart';
import 'package:rtkmanager/serial_service.dart';
import 'package:rtkmanager/stm32_config_protocol.dart';

Map<String, Object> _runBench({
  required String name,
  required double workload,
  required String unit,
  required String Function() action,
  int runs = 5,
}) {
  // Warmup
  final warmupCheck = action();
  final samples = <double>[];
  final rssBefore = ProcessInfo.currentRss;
  String lastCheck = warmupCheck;
  for (var i = 0; i < runs; i++) {
    final sw = Stopwatch()..start();
    lastCheck = action();
    sw.stop();
    samples.add(sw.elapsedMicroseconds / 1000.0);
  }
  final rssAfter = ProcessInfo.currentRss;
  final sorted = List<double>.from(samples)..sort();
  final median = sorted[sorted.length ~/ 2];
  return {
    'name': name,
    'median_ms': median,
    'min_ms': sorted.first,
    'max_ms': sorted.last,
    'samples_ms': samples,
    'workload': workload,
    'unit': unit,
    'throughput_per_s': median > 0 ? workload / (median / 1000.0) : 0.0,
    'rss_delta_bytes': rssAfter - rssBefore,
    'check': lastCheck,
  };
}

String _makeGga({
  required int sec,
  required double latDeg,
  required double lonDeg,
  required int status,
  String talker = 'GN',
}) {
  final hh = (sec ~/ 3600) % 24;
  final mm = (sec ~/ 60) % 60;
  final ss = sec % 60;
  final latD = latDeg.floor();
  final latM = (latDeg - latD) * 60.0;
  final lonD = lonDeg.floor();
  final lonM = (lonDeg - lonD) * 60.0;
  final body =
      '${talker}GGA,'
      '${hh.toString().padLeft(2, '0')}${mm.toString().padLeft(2, '0')}${ss.toString().padLeft(2, '0')}.00,'
      '${latD.toString().padLeft(2, '0')}${latM.toStringAsFixed(6).padLeft(9, '0')},N,'
      '${lonD.toString().padLeft(3, '0')}${lonM.toStringAsFixed(6).padLeft(9, '0')},E,'
      '$status,16,0.7,42.500,M,-14.200,M,0.8,0000';
  var ck = 0;
  for (var i = 0; i < body.length; i++) {
    ck ^= body.codeUnitAt(i);
  }
  final hx = ck.toRadixString(16).padLeft(2, '0').toUpperCase();
  return '\$$body*$hx';
}

Uint8List _buildImuStreamBytes(int frameCount) {
  // Build deterministic 0x59 0x53 frames with accel, gyro, mag, euler, gps time.
  // Each frame: header(5) + [0x10(14) + 0x20(14) + 0x30(14) + 0x40(14) + 0x52(10) + 0x53(4) + 0x01(4) + 0x10(14) + 0x20(14) + 0x30(14)] + ck(2)
  const payloadLen = 14 + 14 + 14 + 14 + 12 + 4 + 14 + 14 + 14; // 114
  const frameLen = 5 + payloadLen + 2; // 121 bytes
  final out = Uint8List(frameCount * frameLen);
  final bd = ByteData.sublistView(out);
  for (var f = 0; f < frameCount; f++) {
    final base = f * frameLen;
    out[base] = 0x59;
    out[base + 1] = 0x53;
    bd.setUint16(base + 2, f & 0xFFFF, Endian.little);
    out[base + 4] = payloadLen;
    var p = base + 5;
    // 0x10 accel (int32 * 1e-6)
    out[p++] = 0x10;
    out[p++] = 12;
    bd.setInt32(p, f % 1000, Endian.little);
    bd.setInt32(p + 4, -2000, Endian.little);
    bd.setInt32(p + 8, 9806650, Endian.little);
    p += 12;
    // 0x20 gyro
    out[p++] = 0x20;
    out[p++] = 12;
    bd.setInt32(p, 100, Endian.little);
    bd.setInt32(p + 4, -100, Endian.little);
    bd.setInt32(p + 8, 50, Endian.little);
    p += 12;
    // 0x30 mag
    out[p++] = 0x30;
    out[p++] = 12;
    bd.setInt32(p, 25000, Endian.little);
    bd.setInt32(p + 4, -10000, Endian.little);
    bd.setInt32(p + 8, 40000, Endian.little);
    p += 12;
    // 0x40 euler (pitch, roll, yaw)
    out[p++] = 0x40;
    out[p++] = 12;
    bd.setInt32(p, 1000, Endian.little);
    bd.setInt32(p + 4, -500, Endian.little);
    bd.setInt32(p + 8, (f % 360000), Endian.little);
    p += 12;
    // 0x52 gps time (week u16 + tow_ns u64)
    out[p++] = 0x52;
    out[p++] = 10;
    bd.setUint16(p, 2400, Endian.little);
    bd.setUint64(p + 2, f * 10000000, Endian.little);
    p += 10;
    // 0x60 lat/lon (skip exact decoding mismatch by repeating harmless 0x10? No, use exact TLV)
    // 0x10 again or just 0x60 = 20B? Use 0x01 temp? Let's keep known safe TLVs: 0x01 len 2 or repeat 0x10!
    // Repeat 0x10/0x20/0x30 keeps total 110 bytes cleanly:
    out[p++] = 0x01;
    out[p++] = 2;
    bd.setInt16(p, 2500, Endian.little);
    p += 2;
    out[p++] = 0x10;
    out[p++] = 12;
    bd.setInt32(p, f % 1000, Endian.little);
    bd.setInt32(p + 4, -2000, Endian.little);
    bd.setInt32(p + 8, 9806650, Endian.little);
    p += 12;
    out[p++] = 0x20;
    out[p++] = 12;
    bd.setInt32(p, 100, Endian.little);
    bd.setInt32(p + 4, -100, Endian.little);
    bd.setInt32(p + 8, 50, Endian.little);
    p += 12;
    out[p++] = 0x30;
    out[p++] = 12;
    bd.setInt32(p, 25000, Endian.little);
    bd.setInt32(p + 4, -10000, Endian.little);
    bd.setInt32(p + 8, 40000, Endian.little);
    p += 12;
    var ck1 = 0;
    var ck2 = 0;
    for (var i = base + 2; i < base + 5 + payloadLen; i++) {
      ck1 = (ck1 + out[i]) & 0xFF;
      ck2 = (ck2 + ck1) & 0xFF;
    }
    out[base + 5 + payloadLen] = ck1;
    out[base + 5 + payloadLen + 1] = ck2;
  }
  return out;
}

class _BenchMqttBroker {
  _BenchMqttBroker(this.server) {
    server.listen((socket) {
      sockets.add(socket);
      final buf = <int>[];
      socket.listen((data) {
        buf.addAll(data);
        while (buf.length >= 2) {
          var remaining = 0;
          var mult = 1;
          var off = 1;
          int d;
          do {
            if (off >= buf.length) return;
            d = buf[off++];
            remaining += (d & 0x7F) * mult;
            mult *= 128;
          } while ((d & 0x80) != 0);
          if (buf.length < off + remaining) return;
          final type = buf[0] >> 4;
          final body = buf.sublist(off, off + remaining);
          buf.removeRange(0, off + remaining);
          if (type == 1) {
            socket.add([0x20, 0x02, 0x00, 0x00]);
          } else if (type == 8) {
            socket.add([0x90, 0x03, body[0], body[1], 0x00]);
          } else if (type == 12) {
            socket.add([0xD0, 0x00]);
          } else if (type == 14) {
            socket.destroy();
          }
        }
      }, onError: (_) {});
    });
  }
  final ServerSocket server;
  final sockets = <Socket>[];
  int get port => server.port;

  static Future<_BenchMqttBroker> start() async =>
      _BenchMqttBroker(await ServerSocket.bind(InternetAddress.loopbackIPv4, 0));

  void publishBatch(List<Uint8List> frames) {
    final total = frames.fold<int>(0, (s, f) => s + f.length);
    final packed = Uint8List(total);
    var off = 0;
    for (final f in frames) {
      packed.setRange(off, off + f.length, f);
      off += f.length;
    }
    sockets.last.add(packed);
  }

  static Uint8List encodePublish(String topic, String payload) {
    final tb = utf8.encode(topic);
    final pb = utf8.encode(payload);
    var rem = 2 + tb.length + pb.length;
    final hdr = <int>[0x30];
    do {
      var digit = rem & 0x7F;
      rem >>= 7;
      if (rem > 0) digit |= 0x80;
      hdr.add(digit);
    } while (rem > 0);
    final out = Uint8List(hdr.length + 2 + tb.length + pb.length);
    out.setRange(0, hdr.length, hdr);
    out[hdr.length] = (tb.length >> 8) & 0xFF;
    out[hdr.length + 1] = tb.length & 0xFF;
    out.setRange(hdr.length + 2, hdr.length + 2 + tb.length, tb);
    out.setRange(hdr.length + 2 + tb.length, out.length, pb);
    return out;
  }

  Future<void> close() async {
    for (final s in sockets) {
      s.destroy();
    }
    await server.close();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('Phase 2 benchmark suite', () async {
    final results = <Map<String, Object>>[];

    // 1. mqtt_fix_parse_50k
    final mqttPayloads = List<String>.generate(50000, (i) {
      if (i % 10 == 9) {
        return '{"device_id":"bad","gga":"\$GNGGA,broken*00"}';
      }
      final gga = _makeGga(
        sec: i,
        latDeg: 30.52 + (i % 1000) * 1e-5,
        lonDeg: 114.35 + (i % 1000) * 1e-5,
        status: (i % 5) + 1,
      );
      return jsonEncode({
        'device_id': 'dev_${i % 16}',
        'send_time': '2026-12-26T10:07:${(i % 60).toString().padLeft(2, '0')}.125Z',
        'gga': '$gga\r\n',
      });
    }, growable: false);
    final fixedNow = DateTime.utc(2026, 12, 26, 12, 0, 0);
    results.add(
      _runBench(
        name: 'mqtt_fix_parse_50k',
        workload: mqttPayloads.length.toDouble(),
        unit: 'msg',
        action: () {
          var valid = 0;
          var sum = 0.0;
          for (var i = 0; i < mqttPayloads.length; i++) {
            final fix = MqttPositionFix.parse(
              mqttPayloads[i],
              receivedAt: fixedNow,
            );
            if (fix != null) {
              valid++;
              sum += fix.position.location.latitude +
                  fix.position.location.longitude;
            }
          }
          return '$valid:${sum.toStringAsFixed(2)}';
        },
      ),
    );

    // 2. ble_gnss_decode_100k
    final bleNotifications = List<Uint8List>.generate(100000, (i) {
      final mode = i % 4;
      if (mode == 0) {
        return Uint8List.fromList(
          ascii.encode(
            '${_makeGga(sec: i, latDeg: 30.5, lonDeg: 114.3, status: 4)}\r\n',
          ),
        );
      } else if (mode == 1) {
        final full = _makeGga(sec: i, latDeg: 30.5, lonDeg: 114.3, status: 4);
        final noCk = full.substring(0, full.indexOf('*'));
        return Uint8List.fromList(ascii.encode('$noCk\r\n'));
      } else if (mode == 2) {
        return Uint8List.fromList(
          ascii.encode(
            '\$GNRMC,123519.00,A,3031.7071,N,11421.4181,E,0,0,180926,,,A*00\r\n',
          ),
        );
      } else {
        return Uint8List.fromList(
          ascii.encode(
            '${_makeGga(sec: i, latDeg: 30.5, lonDeg: 114.3, status: 4, talker: 'GB')}\r\n',
          ),
        );
      }
    }, growable: false);
    results.add(
      _runBench(
        name: 'ble_gnss_decode_100k',
        workload: bleNotifications.length.toDouble(),
        unit: 'pkt',
        action: () {
          var accepted = 0;
          for (var i = 0; i < bleNotifications.length; i++) {
            accepted += decodeGnssNotification(bleNotifications[i]).length;
          }
          return '$accepted';
        },
      ),
    );

    // 3. stm32_config_parse_50k
    final stm32Lines = <Uint8List>[];
    for (var i = 0; i < 50000; i++) {
      final line = switch (i % 5) {
        0 =>
          'config {"ntrip_url":"u:p@host:8001/M","apn":"cmnet",'
              '"four_g_enabled":true,"net_mode":"4g","mqtt_enabled":true,'
              '"wifi_ssid":"Lab_${i % 9}","wifi_password":"secret",'
              '"mqtt_host":"121.37.254.162","mqtt_port":1883,'
              '"mqtt_username":"app","mqtt_password":"pw",'
              '"mqtt_topic":"app","mqtt_client_id":"","mqtt_qos":0,'
              '"leverarm_m":[-0.2,0,-0.8],"nav_rate_hz":10,'
              '"device_sn":"fusion_${i % 100}","nav_fw_version":"1.1.0"}\r\n',
        1 => 'get config OK\r\n',
        2 => 'set navrate 15 ERR NAVRATE\r\n',
        3 => 'platform uav\r\n',
        _ => 'set mqtt on OK\r\n',
      };
      stm32Lines.add(Uint8List.fromList(utf8.encode(line)));
    }
    results.add(
      _runBench(
        name: 'stm32_config_parse_50k',
        workload: stm32Lines.length.toDouble(),
        unit: 'line',
        action: () {
          final parser = Stm32ConfigResponseParser();
          var cfgs = 0;
          var errs = 0;
          var oks = 0;
          for (var i = 0; i < stm32Lines.length; i++) {
            parser.feedBytes(stm32Lines[i], (evt) {
              if (evt.kind == Stm32ConfigEventKind.configSnapshot &&
                  evt.config != null) {
                cfgs++;
              } else if (evt.kind == Stm32ConfigEventKind.error) {
                errs++;
              } else if (evt.kind == Stm32ConfigEventKind.ok) {
                oks++;
              }
            });
          }
          return '$cfgs:$errs:$oks';
        },
      ),
    );

    // 4. serial_imu_live_pipeline_200k
    final imuBytes = _buildImuStreamBytes(200000);
    const chunkSize = 4096;
    final serialSamples = <double>[];
    String serialCheck = '';
    final serialRssBefore = ProcessInfo.currentRss;
    for (var run = 0; run < 4; run++) {
      final sw = Stopwatch()..start();
      final service = SerialService.create();
      final history = ImuHistory();
      final now = DateTime.utc(2026, 12, 26, 12, 0, 0);
      var arrived = 0;
      final sub = service.imuDataStream.listen((frame) {
        history.add(frame, arrivalUs: arrived * 10000, now: now);
        arrived++;
      });
      service.attachOpenPortForTest(portName: 'VIRTUAL_BENCH');
      var queryIdx = 0;
      var querySum = 0.0;
      for (var off = 0; off < imuBytes.length; off += chunkSize) {
        final end = (off + chunkSize) > imuBytes.length
            ? imuBytes.length
            : off + chunkSize;
        service.injectRxBytesForTest(Uint8List.sublistView(imuBytes, off, end));
        queryIdx++;
        if (queryIdx % 30 == 0) {
          final pts = history.points(ImuVector.acceleration, 10);
          if (pts.isNotEmpty) querySum += pts.last.x;
          history.rate(ImuVector.acceleration, now);
        }
      }
      // Drain async broadcast StreamController delivery so all 200k frames are measured.
      await Future<void>.delayed(Duration.zero);
      final finalPts = history.points(ImuVector.acceleration, 10);
      await sub.cancel();
      service.detachOpenPortForTest();
      service.dispose();
      sw.stop();
      final lastX = finalPts.isEmpty ? 0.0 : finalPts.last.x;
      serialCheck = '$arrived:${lastX.toStringAsFixed(6)}:${querySum > 0 ? 1 : 0}';
      if (run > 0) serialSamples.add(sw.elapsedMicroseconds / 1000.0);
    }
    final serialRssAfter = ProcessInfo.currentRss;
    final serialSorted = List<double>.from(serialSamples)..sort();
    final serialMed = serialSorted[serialSorted.length ~/ 2];
    results.add({
      'name': 'serial_imu_live_pipeline_200k',
      'median_ms': serialMed,
      'min_ms': serialSorted.first,
      'max_ms': serialSorted.last,
      'samples_ms': serialSamples,
      'workload': imuBytes.length / (1024 * 1024),
      'unit': 'MiB',
      'throughput_per_s':
          serialMed > 0 ? (imuBytes.length / (1024 * 1024)) / (serialMed / 1000.0) : 0.0,
      'rss_delta_bytes': serialRssAfter - serialRssBefore,
      'check': serialCheck,
    });

    // 4b. serial_imu_native_history_200k (Phase 3 zero-Dart-ImuData UI fast path)
    final nativeSamples = <double>[];
    String nativeCheck = '';
    final nativeRssBefore = ProcessInfo.currentRss;
    for (var run = 0; run < 4; run++) {
      final sw = Stopwatch()..start();
      final service = SerialService.create();
      service.attachOpenPortForTest(portName: 'VIRTUAL_NATIVE_BENCH');
      service.setNativeImuHistoryEnabled(true);
      final now = DateTime.utc(2026, 12, 26, 12, 0, 0);
      var queryIdx = 0;
      var querySum = 0.0;
      for (var off = 0; off < imuBytes.length; off += chunkSize) {
        final end = (off + chunkSize) > imuBytes.length
            ? imuBytes.length
            : off + chunkSize;
        service.injectRxBytesForTest(Uint8List.sublistView(imuBytes, off, end));
        queryIdx++;
        if (queryIdx % 30 == 0) {
          final pts = service.queryNativeImuPoints(ImuVector.acceleration, 10);
          if (pts.isNotEmpty) querySum += pts.last.x;
          service.nativeImuRate(ImuVector.acceleration, now);
        }
      }
      final finalPts = service.queryNativeImuPoints(ImuVector.acceleration, 10);
      final metaCount = service.nativeImuMeta().count;
      service.detachOpenPortForTest();
      service.dispose();
      sw.stop();
      final lastX = finalPts.isEmpty ? 0.0 : finalPts.last.x;
      nativeCheck = '$metaCount:${lastX.toStringAsFixed(6)}:${querySum > 0 ? 1 : 0}';
      if (run > 0) nativeSamples.add(sw.elapsedMicroseconds / 1000.0);
    }
    final nativeRssAfter = ProcessInfo.currentRss;
    final nativeSorted = List<double>.from(nativeSamples)..sort();
    final nativeMed = nativeSorted[nativeSorted.length ~/ 2];
    results.add({
      'name': 'serial_imu_native_history_200k',
      'median_ms': nativeMed,
      'min_ms': nativeSorted.first,
      'max_ms': nativeSorted.last,
      'samples_ms': nativeSamples,
      'workload': imuBytes.length / (1024 * 1024),
      'unit': 'MiB',
      'throughput_per_s':
          nativeMed > 0 ? (imuBytes.length / (1024 * 1024)) / (nativeMed / 1000.0) : 0.0,
      'rss_delta_bytes': nativeRssAfter - nativeRssBefore,
      'check': nativeCheck,
    });

    // 5. mqtt_loopback_5k
    final broker = await _BenchMqttBroker.start();
    final encodedPubs = List<Uint8List>.generate(5000, (i) {
      final gga = _makeGga(
        sec: i,
        latDeg: 30.52 + (i % 500) * 1e-5,
        lonDeg: 114.35 + (i % 500) * 1e-5,
        status: 4,
      );
      final payload = jsonEncode({
        'device_id': 'dev_${i % 8}',
        'send_time':
            '2026-12-26T${((i ~/ 3600) % 24).toString().padLeft(2, '0')}:${((i ~/ 60) % 60).toString().padLeft(2, '0')}:${(i % 60).toString().padLeft(2, '0')}.000Z',
        'gga': '$gga\r\n',
      });
      return _BenchMqttBroker.encodePublish('app', payload);
    }, growable: false);
    final loopSamples = <double>[];
    String loopCheck = '';
    for (var run = 0; run < 3; run++) {
      final tmpDir = Directory.systemTemp.createTempSync('mqtt_bench_');
      final service = MqttPositionService(
        maxPointsPerDevice: 1000,
        maxTotalPoints: 5000,
        archive: MqttPositionArchive(
          directory: () async => tmpDir,
          maxPendingRecords: 10000,
        ),
      );
      await service.connect(
        MqttPositionSettings(host: '127.0.0.1', port: broker.port, topic: 'app'),
      );
      final connEnd = DateTime.now().add(const Duration(seconds: 5));
      while (service.connection != MqttPositionConnection.connected &&
          DateTime.now().isBefore(connEnd)) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      expect(service.connection, MqttPositionConnection.connected);

      final sw = Stopwatch()..start();
      broker.publishBatch(encodedPubs);
      final end = DateTime.now().add(const Duration(seconds: 15));
      while (service.receivedMessages < encodedPubs.length &&
          DateTime.now().isBefore(end)) {
        await Future<void>.delayed(const Duration(milliseconds: 2));
      }
      await service.archive.flush();
      sw.stop();
      final files = await service.archive.recentFiles();
      final lineCount =
          files.isEmpty ? 0 : (await files.single.readAsLines()).length;
      loopCheck = '${service.receivedMessages}:$lineCount';
      loopSamples.add(sw.elapsedMicroseconds / 1000.0);
      service.dispose();
      await service.archive.close();
      tmpDir.deleteSync(recursive: true);
    }
    await broker.close();
    final loopSorted = List<double>.from(loopSamples)..sort();
    final loopMed = loopSorted[loopSorted.length ~/ 2];
    results.add({
      'name': 'mqtt_loopback_5k',
      'median_ms': loopMed,
      'min_ms': loopSorted.first,
      'max_ms': loopSorted.last,
      'samples_ms': loopSamples,
      'workload': encodedPubs.length.toDouble(),
      'unit': 'msg',
      'throughput_per_s': loopMed > 0 ? encodedPubs.length / (loopMed / 1000.0) : 0.0,
      'rss_delta_bytes': 0,
      'check': loopCheck,
    });

    final outPath = Platform.environment['RTK_BENCH_OUT'] ??
        'build/benchmarks/phase2_dart_baseline.json';
    final outFile = File(outPath);
    outFile.parent.createSync(recursive: true);
    outFile.writeAsStringSync(
      const JsonEncoder.withIndent('  ').convert({
        'timestamp': DateTime.now().toUtc().toIso8601String(),
        'dart_version': Platform.version,
        'os': Platform.operatingSystem,
        'results': results,
      }),
    );
    // ignore: avoid_print
    print('Wrote $outPath (${results.length} benchmarks)');
  }, timeout: const Timeout(Duration(minutes: 3)));
}
