import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_map/flutter_map.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:latlong2/latlong.dart';
import 'package:rtkmanager/accuracy_evaluation.dart';
import 'package:rtkmanager/gnss_ble_service.dart';
import 'package:rtkmanager/imu_data_parser.dart';
import 'package:rtkmanager/imu_file_data.dart';
import 'package:rtkmanager/imu_history.dart';
import 'package:rtkmanager/mqtt_position_service.dart';
import 'package:rtkmanager/native/rtk_core_bindings.dart';
import 'package:rtkmanager/native/rtk_core_loader.dart';
import 'package:rtkmanager/native/rtk_ffi_memory.dart';
import 'package:rtkmanager/position_data.dart';
import 'package:rtkmanager/serial_service.dart';
import 'package:rtkmanager/stm32_config_protocol.dart';
import 'package:rtkmanager/truth_data.dart';
import 'package:rtkmanager/xmodem_transfer.dart';

void main() {
  test('rtk_core native library loads and reports version 0.3.0', () {
    final version = RtkCoreBindings.instance.coreVersion();
    expect(RtkCoreLoader.isLoaded, isTrue);
    expect(version, 0x00000300);
  });

  test('C++ EPSG:3857 batch projection matches flutter_map Epsg3857', () {
    const crs = Epsg3857();
    final samples = <LatLng>[
      const LatLng(0, 0),
      const LatLng(30.528142, 114.355708),
      const LatLng(-33.8688, 151.2093),
      const LatLng(85.0511287798, 180),
      const LatLng(-85.0511287798, -180),
      const LatLng(89.5, 179.9),
    ];
    for (final zoom in [0.0, 10.5, 16.0]) {
      withRtkArena((arena) {
        final n = samples.length;
        final latPtr = arena.allocBytes<Double>(n * 8);
        final lonPtr = arena.allocBytes<Double>(n * 8);
        final xPtr = arena.allocBytes<Double>(n * 8);
        final yPtr = arena.allocBytes<Double>(n * 8);
        for (var i = 0; i < n; i++) {
          latPtr[i] = samples[i].latitude;
          lonPtr[i] = samples[i].longitude;
        }
        RtkCoreBindings.instance.epsg3857ProjectBatch(
          latPtr,
          lonPtr,
          n,
          zoom,
          xPtr,
          yPtr,
        );
        for (var i = 0; i < n; i++) {
          final expected = crs.latLngToOffset(samples[i], zoom);
          expect(xPtr[i], closeTo(expected.dx, 1e-6), reason: 'x z=$zoom i=$i');
          expect(yPtr[i], closeTo(expected.dy, 1e-6), reason: 'y z=$zoom i=$i');
        }
      });
    }
  });

  test('C++ WGS84->GCJ02 and Chinese UTF-8 file paths work cleanly', () {
    final gcj = CoordinateConverter.wgs84ToGcj02(30.528142, 114.355708);
    expect(gcj.latitude, isNot(30.528142));
    expect(gcj.longitude, isNot(114.355708));
    final outside = CoordinateConverter.wgs84ToGcj02(48.1173, 11.5166);
    expect(outside.latitude, closeTo(48.1173, 1e-12));
    expect(outside.longitude, closeTo(11.5166, 1e-12));

    final dir = Directory.systemTemp.createTempSync('rtk_中文目录_');
    addTearDown(() => dir.deleteSync(recursive: true));
    final fixture = File('test/fixtures/phone_imu_paired.bin').readAsBytesSync();
    final target = File('${dir.path}${Platform.pathSeparator}采样数据.bin')
      ..writeAsBytesSync(fixture);
    final loaded = loadImuFile(target.path);
    return expectLater(
      loaded.then((ds) => ds.frameCount),
      completion(1),
    );
  });

  test('C++ CRC32 and XMODEM CRC16 match firmware vectors', () {
    expect(
      stm32f4Crc32(Uint8List.fromList('get config'.codeUnits)),
      0x2F4D18CE,
    );
    expect(
      crc16Xmodem(Uint8List.fromList('123456789'.codeUnits)),
      0x31C3,
    );
  });

  test('C++ accuracy attitude calibration wraps across ±180 deg boundary', () {
    final t0 = DateTime.utc(2026, 10, 29, 1, 0, 0);
    final t1 = t0.add(const Duration(seconds: 1));
    final imu0 = ImuData()
      ..roll = 0.0
      ..pitch = 0.0
      ..yaw = 179.0
      ..gnssState = 4
      ..fusionState = 4;
    final imu1 = ImuData()
      ..roll = 0.0
      ..pitch = 0.0
      ..yaw = -179.0
      ..gnssState = 4
      ..fusionState = 4;
    final eval = evaluateAccuracy(
      points: [
        PositionHistoryPoint(
          location: const LatLng(30, 114),
          status: 4,
          isImu: true,
          type: PointType.imu,
          sourcePath: 'a.bin',
          wgs84Latitude: 30,
          wgs84Longitude: 114,
          ellipsoidHeight: 20,
          utcDateTime: t0,
          imuData: imu0,
        ),
        PositionHistoryPoint(
          location: const LatLng(30, 114),
          status: 4,
          isImu: true,
          type: PointType.imu,
          sourcePath: 'a.bin',
          wgs84Latitude: 30,
          wgs84Longitude: 114,
          ellipsoidHeight: 20,
          utcDateTime: t1,
          imuData: imu1,
        ),
      ],
      truth: TruthDataset(
        sourcePath: 't.pos',
        samples: [
          TruthSample(
            utcTime: t0,
            latitude: 30,
            longitude: 114,
            height: 20,
            roll: 0,
            pitch: 0,
            heading: 177,
          ),
          TruthSample(
            utcTime: t1,
            latitude: 30,
            longitude: 114,
            height: 20,
            roll: 0,
            pitch: 0,
            heading: 179,
          ),
        ],
      ),
      options: const EvaluationOptions(stableRtkMinDurationSeconds: 0),
    );
    expect(
      eval.layers.single.statistics['attitude']!.threeDimensionalRmse,
      closeTo(0, 1e-8),
    );
  });

  test('repeated native handle create/destroy does not crash or throw', () {
    for (var i = 0; i < 200; i++) {
      final p = ImuDataParser();
      p.parseData(Uint8List.fromList([0x59, 0x53, 0, 0, 0, 0, 0]), (_) {});
      final m = UartMuxParser();
      m.feed(Uint8List.fromList([0xAA, 0x55, 0x01]), (_) {});
      final b = ImuFileBuilder('test.bin');
      b.add(ImuData()..ax = 1.0);
      expect(b.build().frameCount, 1);
    }
  });

  test('Phase 2 native serial, MQTT parser, BLE decoder, STM32 config & hex LUT', () {
    // OS serial enumeration does not throw.
    expect(SerialService.availablePorts, isA<List<String>>());

    // Virtual serial + native C++20 IMU history (zero Dart ImuData allocation).
    final serial = SerialService.create();
    serial.attachOpenPortForTest(portName: 'VIRTUAL_FFI_TEST');
    serial.setNativeImuHistoryEnabled(true);
    final payload = <int>[
      0x10, 12,
      0x40, 0x42, 0x0F, 0x00, // 1.0
      0x80, 0x84, 0x1E, 0x00, // 2.0
      0xC0, 0xC6, 0x2D, 0x00, // 3.0
      0x52, 10, 0x60, 0x09, 0, 0, 0, 0, 0, 0, 0, 0,
    ];
    final frame = <int>[0x59, 0x53, 0x01, 0x00, payload.length, ...payload];
    var ck1 = 0, ck2 = 0;
    for (var i = 2; i < frame.length; i++) {
      ck1 = (ck1 + frame[i]) & 0xFF;
      ck2 = (ck2 + ck1) & 0xFF;
    }
    frame.addAll([ck1, ck2]);
    serial.injectRxBytesForTest(Uint8List.fromList(frame));
    final pts = serial.queryNativeImuPoints(ImuVector.acceleration, 10);
    expect(pts, hasLength(1));
    expect(pts.single.x, closeTo(1.0, 1e-6));
    expect(pts.single.y, closeTo(2.0, 1e-6));
    expect(pts.single.z, closeTo(3.0, 1e-6));
    serial.detachOpenPortForTest();
    serial.dispose();

    // yyjson MQTT fix parser.
    const body = 'GPGGA,100700.00,4807.038000,N,01131.000000,E,4,12,0.8,545.400,M,,M,,';
    final ck = body.codeUnits.fold<int>(0, (a, b) => a ^ b);
    final gga = '\$$body*${ck.toRadixString(16).padLeft(2, '0').toUpperCase()}';
    final fix = MqttPositionFix.parse(
      '{"device_id":"dev_ffi","send_time":"2026-12-26T10:07:00Z","gga":"$gga"}',
    );
    expect(fix, isNotNull);
    expect(fix!.deviceId, 'dev_ffi');
    expect(fix.position.wgs84Latitude, closeTo(48.1173, 1e-6));

    // BLE GNSS notification decoder.
    expect(decodeGnssNotification('$gga\r\n'.codeUnits), [gga]);

    // STM32 config JSON parser + preprocessor + hex LUT.
    final cfg = Stm32DeviceConfig.tryParseJson(
      '{"ntrip_url":"u:p@h:8001/M","apn":"cmnet","four_g_enabled":true,'
      '"net_mode":"4g","mqtt_enabled":false,"wifi_ssid":"W","wifi_password":"P",'
      '"mqtt_host":"h","mqtt_port":1883,"mqtt_username":"u","mqtt_password":"p",'
      '"mqtt_topic":"app","mqtt_client_id":"","mqtt_qos":1,'
      '"leverarm_m":[-0.2,0,-0.8],"nav_rate_hz":20,"device_sn":"SN9","nav_fw_version":"2.0"}',
    );
    expect(cfg, isNotNull);
    expect(cfg!.deviceSn, 'SN9');
    expect(cfg.navRateHz, 20);
    expect(preprocessStm32Command('set wifi_ssid Lab 2.4G'), 'set wifi_ssid_b64 TGFiIDIuNEc=');
    expect(formatHexBytesNative(Uint8List.fromList([0x0A, 0xBC, 0xFF])), '0A BC FF ');
  });
}
