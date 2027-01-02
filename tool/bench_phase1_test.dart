import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:latlong2/latlong.dart';
import 'package:rtkmanager/accuracy_evaluation.dart';
import 'package:rtkmanager/gga_sentence_extractor.dart';
import 'package:rtkmanager/imu_batch_decode_page.dart';
import 'package:rtkmanager/imu_data_parser.dart';
import 'package:rtkmanager/imu_file_data.dart';
import 'package:rtkmanager/native/rtk_core_bindings.dart';
import 'package:rtkmanager/native/rtk_ffi_memory.dart';
import 'package:rtkmanager/positioning_page.dart';
import 'package:rtkmanager/satellite_info.dart';
import 'package:rtkmanager/stm32_config_protocol.dart';
import 'package:rtkmanager/truth_data.dart';
import 'package:rtkmanager/xmodem_transfer.dart';

void _writeU16Le(BytesBuilder b, int v) {
  b.addByte(v & 0xFF);
  b.addByte((v >> 8) & 0xFF);
}

void _writeI16Le(BytesBuilder b, int v) => _writeU16Le(b, v & 0xFFFF);

void _writeI32Le(BytesBuilder b, int v) {
  b.addByte(v & 0xFF);
  b.addByte((v >> 8) & 0xFF);
  b.addByte((v >> 16) & 0xFF);
  b.addByte((v >> 24) & 0xFF);
}

void _writeU32Le(BytesBuilder b, int v) => _writeI32Le(b, v);

void _writeI64Le(BytesBuilder b, int v) {
  for (var i = 0; i < 8; i++) {
    b.addByte((v >> (8 * i)) & 0xFF);
  }
}

void _writeU64Le(BytesBuilder b, int v) => _writeI64Le(b, v);

Uint8List _makeImuFrame(int idx, {bool withGpsTime = false}) {
  final payload = BytesBuilder(copy: false);
  payload.addByte(0x01);
  payload.addByte(2);
  _writeI16Le(payload, 2500 + (idx % 200));
  payload.addByte(0x10);
  payload.addByte(12);
  _writeI32Le(payload, 1000000 + (idx % 1000) * 10);
  _writeI32Le(payload, -200000 + (idx % 500) * 20);
  _writeI32Le(payload, 9800000 + (idx % 300) * 5);
  payload.addByte(0x20);
  payload.addByte(12);
  _writeI32Le(payload, 100000 + (idx % 400) * 100);
  _writeI32Le(payload, -50000 + (idx % 200) * 50);
  _writeI32Le(payload, 20000 - (idx % 100) * 30);
  payload.addByte(0x30);
  payload.addByte(12);
  _writeI32Le(payload, 25000 + (idx % 100));
  _writeI32Le(payload, -12000 + (idx % 50));
  _writeI32Le(payload, 41000 - (idx % 80));
  payload.addByte(0x40);
  payload.addByte(12);
  _writeI32Le(payload, 1500000 + (idx % 1000));
  _writeI32Le(payload, -500000 + (idx % 800));
  _writeI32Le(payload, (idx * 100) % 360000000);
  final totalSec = idx ~/ 100;
  final usec = (idx % 100) * 10000;
  payload.addByte(0x50);
  payload.addByte(11);
  _writeU32Le(payload, usec ~/ 1000);
  _writeU16Le(payload, 26);
  payload.addByte(10);
  payload.addByte(29);
  payload.addByte((1 + totalSec ~/ 3600) % 24);
  payload.addByte((totalSec ~/ 60) % 60);
  payload.addByte(totalSec % 60);
  payload.addByte(0x51);
  payload.addByte(4);
  _writeU32Le(payload, usec);
  if (withGpsTime) {
    payload.addByte(0x52);
    payload.addByte(10);
    _writeU16Le(payload, 2442);
    _writeU64Le(payload, 351158000000000 + idx * 10000000);
  }
  payload.addByte(0x68);
  payload.addByte(20);
  _writeI64Le(payload, 305281423570 + (idx % 10000) * 100);
  _writeI64Le(payload, 1143557089380 + (idx % 10000) * 120);
  _writeI32Le(payload, 21443 + (idx % 500));
  payload.addByte(0x70);
  payload.addByte(12);
  _writeI32Le(payload, 100 + (idx % 50));
  _writeI32Le(payload, -50 + (idx % 40));
  _writeI32Le(payload, 10 - (idx % 20));
  payload.addByte(0x80);
  payload.addByte(1);
  payload.addByte(0x44);

  final pBytes = payload.takeBytes();
  final frame = Uint8List(5 + pBytes.length + 2);
  frame[0] = 0x59;
  frame[1] = 0x53;
  final tid = idx % 60000;
  frame[2] = tid & 0xFF;
  frame[3] = (tid >> 8) & 0xFF;
  frame[4] = pBytes.length;
  frame.setRange(5, 5 + pBytes.length, pBytes);
  var ck1 = 0;
  var ck2 = 0;
  for (var i = 2; i < 5 + pBytes.length; i++) {
    ck1 = (ck1 + frame[i]) & 0xFF;
    ck2 = (ck2 + ck1) & 0xFF;
  }
  frame[5 + pBytes.length] = ck1;
  frame[5 + pBytes.length + 1] = ck2;
  return frame;
}

String _makeGgaSentence(int idx) {
  final s = idx % 60;
  final m = (idx ~/ 60) % 60;
  final h = (1 + idx ~/ 3600) % 24;
  final hh = h.toString().padLeft(2, '0');
  final mm = m.toString().padLeft(2, '0');
  final ss = s.toString().padLeft(2, '0');
  final latMin = (31.6885 + (idx % 1000) * 0.0001).toStringAsFixed(6);
  final lonMin = (21.3425 + (idx % 1000) * 0.0001).toStringAsFixed(6);
  final body =
      'GNGGA,$hh$mm$ss.00,30$latMin,N,114$lonMin,E,4,18,0.8,35.2,M,-14.4,M,1.2,0000';
  var cs = 0;
  for (var i = 0; i < body.length; i++) {
    cs ^= body.codeUnitAt(i);
  }
  return '\$$body*${cs.toRadixString(16).toUpperCase().padLeft(2, '0')}';
}

String _makePppsolSentence(int idx) {
  final s = idx % 60;
  final m = (idx ~/ 60) % 60;
  final h = (1 + idx ~/ 3600) % 24;
  final ts =
      '20261029${h.toString().padLeft(2, '0')}${m.toString().padLeft(2, '0')}${s.toString().padLeft(2, '0')}.00';
  final lon = (114.355708 + (idx % 1000) * 1e-6).toStringAsFixed(9);
  final lat = (30.528142 + (idx % 1000) * 1e-6).toStringAsFixed(9);
  return '\$PPPSOL,$ts,4,16,$lon,0.02,$lat,0.02,21.44,0.04,0.0,0.01,0.01,0.02,0.01,0.00,0.02,0,0,0,0.8,1.1,1.3';
}

String _makeGsvSentence(int sysIdx, int idx) {
  const talkers = ['GP', 'GL', 'GA', 'GB'];
  final talker = talkers[sysIdx % 4];
  final prnBase = (idx % 20) + 1;
  final body =
      '${talker}GSV,2,${(idx % 2) + 1},08,'
      '${prnBase.toString().padLeft(2, '0')},45,120,${30 + (idx % 20)},'
      '${(prnBase + 1).toString().padLeft(2, '0')},55,210,${35 + (idx % 15)},'
      '${(prnBase + 2).toString().padLeft(2, '0')},30,045,${25 + (idx % 25)},'
      '${(prnBase + 3).toString().padLeft(2, '0')},70,300,${40 + (idx % 10)},1';
  var cs = 0;
  for (var i = 0; i < body.length; i++) {
    cs ^= body.codeUnitAt(i);
  }
  return '\$$body*${cs.toRadixString(16).toUpperCase().padLeft(2, '0')}';
}

Future<Map<String, Object?>> _measure(
  String name,
  double workloadSize,
  String unit,
  Future<Object?> Function() action, {
  int warmup = 1,
  int runs = 5,
}) async {
  for (var i = 0; i < warmup; i++) {
    await action();
  }
  final samplesMs = <double>[];
  var rssPeakDelta = 0;
  Object? lastCheck;
  for (var i = 0; i < runs; i++) {
    final rssBefore = ProcessInfo.currentRss;
    final sw = Stopwatch()..start();
    lastCheck = await action();
    sw.stop();
    final rssAfter = ProcessInfo.currentRss;
    final delta = rssAfter - rssBefore;
    if (delta > rssPeakDelta) rssPeakDelta = delta;
    samplesMs.add(sw.elapsedMicroseconds / 1000.0);
  }
  samplesMs.sort();
  final medianMs = samplesMs[samplesMs.length ~/ 2];
  final throughput = medianMs > 0 ? workloadSize / (medianMs / 1000.0) : 0.0;
  // ignore: avoid_print
  print(
    '[BENCH] $name: median=${medianMs.toStringAsFixed(2)} ms '
    '(${throughput.toStringAsFixed(2)} $unit/s), '
    'rssDelta=${(rssPeakDelta / (1024 * 1024)).toStringAsFixed(2)} MiB, '
    'runs=${samplesMs.map((e) => e.toStringAsFixed(1)).toList()}, check=$lastCheck',
  );
  return {
    'name': name,
    'median_ms': medianMs,
    'min_ms': samplesMs.first,
    'max_ms': samplesMs.last,
    'samples_ms': samplesMs,
    'workload': workloadSize,
    'unit': unit,
    'throughput_per_s': throughput,
    'rss_delta_bytes': rssPeakDelta,
    'check': '$lastCheck',
  };
}

void main() {
  test('Phase 1 C++20 benchmark suite', () async {
    final outPath = Platform.environment['RTK_BENCH_OUT'];
    final tempDir = Directory.systemTemp.createTempSync('rtk_bench_');
    addTearDown(() {
      try {
        tempDir.deleteSync(recursive: true);
      } catch (_) {}
    });

    final results = <Map<String, Object?>>[];

    const imuCount = 200000;
    final sampleFrame = _makeImuFrame(0, withGpsTime: false);
    final imuBytes = Uint8List(sampleFrame.length * imuCount);
    for (var i = 0; i < imuCount; i++) {
      final f = _makeImuFrame(i, withGpsTime: false);
      imuBytes.setRange(i * f.length, (i + 1) * f.length, f);
    }
    final imuFile = File('${tempDir.path}/imu_200k.bin')
      ..writeAsBytesSync(imuBytes);
    final imuMb = imuBytes.length / (1024 * 1024);

    results.add(
      await _measure('imu_stream_parse', imuMb, 'MiB', () async {
        final parser = ImuDataParser();
        var count = 0;
        var sumAx = 0.0;
        for (var off = 0; off < imuBytes.length; off += 4096) {
          final end = math.min(off + 4096, imuBytes.length);
          parser.parseData(
            Uint8List.sublistView(imuBytes, off, end),
            (d) {
              count++;
              sumAx += d.ax ?? 0.0;
            },
            broadcast: false,
          );
        }
        return '$count:${sumAx.toStringAsFixed(1)}';
      }),
    );

    final csvFile = File('${tempDir.path}/imu_200k.csv');
    results.add(
      await _measure('imu_batch_decode_csv', imuMb, 'MiB', () async {
        await decodeImuFileNative(
          inputPath: imuFile.path,
          outputPath: csvFile.path,
          useTidCompensation: true,
          outputTid: true,
          outputEuler: true,
          outputQuat: true,
          outputPos: true,
          outputVel: true,
          outputStatus: true,
          outputTemp: true,
          outputMag: true,
        );
        return csvFile.lengthSync();
      }),
    );

    results.add(
      await _measure('imu_file_load_decimate', imuMb, 'MiB', () async {
        final ds = await loadImuFile(imuFile.path);
        return '${ds.frameCount}:${ds.series[ImuFileVector.acceleration]!.length}';
      }),
    );

    final posBuilder = BytesBuilder(copy: false);
    for (var i = 0; i < 80000; i++) {
      posBuilder.add(ascii.encode('${_makeGgaSentence(i)}\r\n'));
      if (i % 2 == 0) {
        posBuilder.add(ascii.encode('${_makePppsolSentence(i ~/ 2)}\r\n'));
      }
      posBuilder.add(_makeImuFrame(i));
    }
    final posBytes = posBuilder.takeBytes();
    final posFile = File('${tempDir.path}/mixed_pos.log')
      ..writeAsBytesSync(posBytes);
    final posMb = posBytes.length / (1024 * 1024);
    results.add(
      await _measure('position_file_import', posMb, 'MiB', () async {
        final res = await loadPositionFileNative(posFile.path);
        return '${res.points.length}:${res.dataset.frameCount}';
      }),
    );

    const evalN = 50000;
    final truthSb = StringBuffer(
      'Week,GPSTime,VEast,VNorth,VUp,Roll,Pitch,Heading,Latitude,Longitude,H-Ell\n',
    );
    final baseTime = DateTime.utc(2026, 10, 29, 1, 32, 20);
    final evalPoints = <PositionHistoryPoint>[];
    for (var i = 0; i < evalN; i++) {
      final t = baseTime.add(Duration(milliseconds: i * 1000));
      final stationary = i < 30;
      final lat = 30.528142 + (stationary ? 0.0 : i * 1e-6);
      final lon = 114.355708 + (stationary ? 0.0 : i * 1e-6);
      final ve = stationary ? 0.01 : 5.0;
      final vn = stationary ? 0.01 : 3.0;
      final roll = 1.0 + math.sin(i * 0.01);
      final pitch = -0.5 + math.cos(i * 0.01);
      final yaw = (i * 0.5) % 360.0;
      truthSb.writeln(
        '2442,${(351158.0 + i).toStringAsFixed(3)},${ve.toStringAsFixed(4)},'
        '${vn.toStringAsFixed(4)},0.0100,${roll.toStringAsFixed(5)},'
        '${pitch.toStringAsFixed(5)},${yaw.toStringAsFixed(5)},'
        '${lat.toStringAsFixed(9)},${lon.toStringAsFixed(9)},21.4437',
      );
      final imu = ImuData()
        ..lat = lat + 1e-6
        ..lon = lon - 1e-6
        ..alt = 21.55
        ..ve = ve + 0.05
        ..vn = vn - 0.03
        ..vu = 0.02
        ..roll = roll + 0.3
        ..pitch = pitch - 0.2
        ..yaw = (yaw + 0.8) % 360.0
        ..gnssState = 4
        ..fusionState = 4;
      evalPoints.add(
        PositionHistoryPoint(
          location: LatLng(lat, lon),
          status: 4,
          isImu: true,
          type: PointType.imu,
          sourcePath: 'eval.bin',
          wgs84Latitude: lat + 1e-6,
          wgs84Longitude: lon - 1e-6,
          ellipsoidHeight: 21.55,
          velocityEast: ve + 0.05,
          velocityNorth: vn - 0.03,
          velocityUp: 0.02,
          utcDateTime: t,
          imuData: imu,
        ),
      );
    }
    final truthFile = File('${tempDir.path}/truth_50k.pos')
      ..writeAsStringSync(truthSb.toString());
    results.add(
      await _measure('truth_parse_and_accuracy_eval', evalN.toDouble(), 'pts',
          () async {
        final truth = await readTruthFile(truthFile.path);
        final res = evaluateAccuracy(points: evalPoints, truth: truth);
        return '${res.records.length}:${res.layers.first.statistics['position']!.horizontalRmse!.toStringAsFixed(4)}';
      }),
    );

    const projN = 100000;
    final latPtr = RtkNativeMemory.alloc<Double>(projN * 8);
    final lonPtr = RtkNativeMemory.alloc<Double>(projN * 8);
    final xPtr = RtkNativeMemory.alloc<Double>(projN * 8);
    final yPtr = RtkNativeMemory.alloc<Double>(projN * 8);
    addTearDown(() {
      RtkNativeMemory.free(latPtr);
      RtkNativeMemory.free(lonPtr);
      RtkNativeMemory.free(xPtr);
      RtkNativeMemory.free(yPtr);
    });
    final lats = latPtr.asTypedList(projN);
    final lons = lonPtr.asTypedList(projN);
    for (var i = 0; i < projN; i++) {
      lats[i] = 30.5 + (i % 1000) * 1e-4;
      lons[i] = 114.3 + (i ~/ 1000) * 1e-4;
    }
    results.add(
      await _measure('trajectory_project_100k', projN.toDouble(), 'pts',
          () async {
        RtkCoreBindings.instance.epsg3857ProjectBatch(
          latPtr,
          lonPtr,
          projN,
          14.0,
          xPtr,
          yPtr,
        );
        return '${xPtr[projN - 1].toStringAsFixed(2)},${yPtr[projN - 1].toStringAsFixed(2)}';
      }),
    );

    final crcBuf4 = Uint8List(4 * 1024 * 1024);
    for (var i = 0; i < crcBuf4.length; i++) {
      crcBuf4[i] = (i * 31 + 7) & 0xFF;
    }
    results.add(
      await _measure('stm32f4_crc32_4mb', 4.0, 'MiB', () async {
        return stm32f4Crc32(crcBuf4).toRadixString(16);
      }),
    );

    final crcBuf16 = Uint8List(16 * 1024 * 1024);
    for (var i = 0; i < crcBuf16.length; i++) {
      crcBuf16[i] = (i * 17 + 3) & 0xFF;
    }
    results.add(
      await _measure('xmodem_crc16_16mb', 16.0, 'MiB', () async {
        return crc16Xmodem(crcBuf16).toRadixString(16);
      }),
    );

    final muxFrame = encodeUartMuxFrame(
      type: kUartMuxTypeCmdResp,
      seq: 1,
      payload: Uint8List.fromList(utf8.encode('set navrate 20 OK\r\n')),
    );
    final muxNoise = Uint8List.fromList(List.filled(64, 0x59));
    final muxUnitLen = muxFrame.length + muxNoise.length;
    final muxStream = Uint8List(8 * 1024 * 1024);
    for (var off = 0; off + muxUnitLen <= muxStream.length; off += muxUnitLen) {
      muxStream.setRange(off, off + muxNoise.length, muxNoise);
      muxStream.setRange(off + muxNoise.length, off + muxUnitLen, muxFrame);
    }
    results.add(
      await _measure('uart_mux_parse_8mb', 8.0, 'MiB', () async {
        final parser = UartMuxParser();
        var count = 0;
        for (var off = 0; off < muxStream.length; off += 4096) {
          final end = math.min(off + 4096, muxStream.length);
          parser.feed(Uint8List.sublistView(muxStream, off, end), (_) {
            count++;
          });
        }
        return count;
      }),
    );

    final ggaBytes = ascii.encode('${_makeGgaSentence(42)}\r\n');
    final ggaUnitLen = ggaBytes.length + 32;
    final ggaStream = Uint8List(8 * 1024 * 1024);
    for (var off = 0; off + ggaUnitLen <= ggaStream.length; off += ggaUnitLen) {
      ggaStream.setRange(off + 32, off + ggaUnitLen, ggaBytes);
    }
    results.add(
      await _measure('gga_extractor_8mb', 8.0, 'MiB', () async {
        final ext = GgaSentenceExtractor();
        var count = 0;
        for (var off = 0; off < ggaStream.length; off += 4096) {
          final end = math.min(off + 4096, ggaStream.length);
          count += ext.add(Uint8List.sublistView(ggaStream, off, end)).length;
        }
        return count;
      }),
    );

    final gsvLines = List<String>.generate(
      20000,
      (i) => _makeGsvSentence(i ~/ 2, i),
      growable: false,
    );
    results.add(
      await _measure('satellite_gsv_20k', 20000.0, 'msg', () async {
        final svc = SatelliteService();
        svc.clear();
        for (final line in gsvLines) {
          svc.processGsvSentence(line);
        }
        return svc.totalVisibleSatellites;
      }),
    );

    if (outPath != null && outPath.isNotEmpty) {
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
      print('[BENCH] Wrote $outPath');
    }
  });
}
