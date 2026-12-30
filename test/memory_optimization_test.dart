import 'dart:async';
import 'dart:collection';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:latlong2/latlong.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rtkmanager/accuracy_controller.dart';
import 'package:rtkmanager/accuracy_evaluation.dart';
import 'package:rtkmanager/gga_sentence_extractor.dart';
import 'package:rtkmanager/imu_data_parser.dart';
import 'package:rtkmanager/imu_history.dart';
import 'package:rtkmanager/positioning_page.dart';
import 'package:rtkmanager/trajectory_layer.dart';
import 'package:rtkmanager/truth_data.dart';

class _FakeCompactPoints extends ListBase<TrajectoryPoint>
    implements CompactTrajectoryPoints {
  final List<LatLng> coords = [];
  final List<int> styleIds = [];
  Object token = Object();
  int geomRev = 0;
  int dropped = 0;
  int styleRev = 0;
  double sizeScale = 1.0;

  @override
  int get length => coords.length;

  @override
  set length(int newLength) => throw UnsupportedError('readonly');

  @override
  TrajectoryPoint operator [](int index) {
    final s = styleAt(styleIds[index]);
    return TrajectoryPoint(
      point: coords[index],
      shape: s.shape,
      size: s.size,
      color: s.color,
      borderColor: s.borderColor,
      strokeWidth: s.strokeWidth,
      fillOpacity: s.fillOpacity,
    );
  }

  @override
  void operator []=(int index, TrajectoryPoint value) =>
      throw UnsupportedError('readonly');

  @override
  Object get geometryToken => token;

  @override
  int get geometryRevision => geomRev;

  @override
  int get droppedPrefixCount => dropped;

  @override
  int get styleRevision => styleRev;

  @override
  double latitudeAt(int index) => coords[index].latitude;

  @override
  double longitudeAt(int index) => coords[index].longitude;

  @override
  int styleIndexAt(int index) => styleIds[index];

  @override
  int get styleCount => 2;

  @override
  TrajectoryStyleSpec styleAt(int styleIndex) => (
    shape: styleIndex == 0 ? TrajectoryShape.circle : TrajectoryShape.square,
    size: (styleIndex == 0 ? 6.0 : 5.0) * sizeScale,
    color: styleIndex == 0 ? Colors.green : Colors.cyan,
    borderColor: Colors.transparent,
    strokeWidth: 0,
    fillOpacity: 0.88,
  );
}

class _CountingMercator extends Epsg3857 {
  final counter = ValueNotifier<int>(0);
  int get projections => counter.value;

  @override
  Offset latLngToOffset(LatLng latlng, double zoom) {
    counter.value++;
    return super.latLngToOffset(latlng, zoom);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('unboxed ImuData preserves null, zero, and NaN semantics', () {
    final data = ImuData();
    expect(data.ax, isNull);
    expect(data.hasRawImu, isFalse);
    expect(data.hasMag, isFalse);
    expect(data.horizontalAttitudeReady, isFalse);
    expect(data.headingReady, isFalse);

    data.ax = 0.0;
    expect(data.ax, 0.0);
    expect(data.hasRawImu, isTrue);

    data.ay = double.nan;
    expect(data.ay!.isNaN, isTrue);

    data.ax = null;
    expect(data.ax, isNull);

    data.mx = 1.0;
    data.my = 2.0;
    expect(data.hasMag, isFalse);
    data.mz = 0.0;
    expect(data.hasMag, isTrue);
    data.my = null;
    expect(data.hasMag, isFalse);

    data.fusionState = 4;
    expect(data.horizontalAttitudeReady, isTrue);
    expect(data.headingReady, isTrue);
    data.startupStage = 1;
    expect(data.horizontalAttitudeReady, isTrue);
    expect(data.headingReady, isFalse);
    data.startupStage = null;
    expect(data.headingReady, isTrue);
  });

  test('compact GGA/PPPSOL points preserve exact fields, formatting, and identity', () {
    final gga = parsePositionLine(
      r'$GNGGA,000005.123456,3031.7071,N,11421.4181,E,4,18,0.8,35.2,M,-14.4,M,1.5,0000*00',
      sourcePath: 'a.gga',
    )!;
    expect(gga.posInfo!.utcTime, '00:00:05.123456');
    expect(gga.posInfo!.satellites, 18);
    expect(gga.posInfo!.dop1, 0.8);
    expect(gga.posInfo!.altitude, 35.2);
    expect(gga.posInfo!.differentialAge, 1.5);
    expect(gga.ellipsoidHeight, closeTo(20.8, 1e-9));

    final ggaNoFrac = parsePositionLine(
      r'$GPGGA,235959,3031.7071,N,11421.4181,E,1,9,1.2,10.0,M,0.0,M,,0000*00',
    )!;
    expect(ggaNoFrac.posInfo!.utcTime, '23:59:59');
    expect(ggaNoFrac.posInfo!.differentialAge, isNull);

    final gga7Frac = parsePositionLine(
      r'$GPGGA,123456.1234567,3031.7071,N,11421.4181,E,4,12,0.7,20.0,M,0.0,M,0.5,0000*00',
    )!;
    expect(gga7Frac.posInfo!.utcTime, '12:34:56.1234567');

    final ppp = parsePositionLine(
      r'$PPPSOL,20261226123456.12,4,20,114.35,0.01,30.52,0.02,35.5,0.03,0,3.0,0.1,4.0,0.2,0.0,0.3,0,0,0,1.1,2.2,3.3,*00',
    )!;
    expect(ppp.posInfo!.utcTime, '12:34:56.12');
    expect(ppp.posInfo!.speed, closeTo(5.0, 1e-12));
    expect(ppp.posInfo!.dop1, 1.1);
    expect(ppp.posInfo!.dop2, 2.2);
    expect(ppp.posInfo!.dop3, 3.3);
    expect(ppp.utcDateTime, DateTime.utc(2026, 12, 26, 12, 34, 56, 120));

    final map = HashMap<PositionHistoryPoint, int>.identity();
    map[gga] = 1;
    map[ppp] = 2;
    expect(map[gga], 1);
    expect(map[ppp], 2);
  });

  test('unboxed ErrorVector and TruthSample preserve null and finite values', () {
    const empty = ErrorVector();
    expect(empty.x, isNull);
    expect(empty.y, isNull);
    expect(empty.z, isNull);
    expect(empty.horizontal, isNull);
    expect(empty.norm, isNull);

    const v = ErrorVector(x: 3.0, y: 4.0);
    expect(v.horizontal, closeTo(5.0, 1e-12));
    expect(v.norm, isNull);

    const full = ErrorVector(x: 0.0, y: 0.0, z: 0.0);
    expect(full.x, 0.0);
    expect(full.horizontal, 0.0);
    expect(full.norm, 0.0);

    final sample = TruthSample(
      utcTime: DateTime.utc(2026, 12, 26, 1, 2, 3, 456, 789),
      latitude: 30.5,
      longitude: 114.3,
      height: 0.0,
    );
    expect(sample.utcTime, DateTime.utc(2026, 12, 26, 1, 2, 3, 456, 789));
    expect(sample.height, 0.0);
    expect(sample.velocityEast, isNull);
    expect(sample.heading, isNull);
  });

  test('NmeaParser handles split chunks and long garbage safely', () {
    final parser = NmeaParser();
    final lines = <String>[];
    final msg = '\$GNGGA,123456.00,3031.7071,N,11421.4181,E,4,18,0.8,35.2,M,0,M,1.0,0000*00\r\n';
    parser.parseChunk(msg.codeUnits.sublist(0, 10), lines.add);
    expect(lines, isEmpty);
    parser.parseChunk(msg.codeUnits.sublist(10), lines.add);
    expect(lines, hasLength(1));
    expect(lines.single, startsWith(r'$GNGGA,123456.00'));

    // Exceeding 4096 bytes without newline discards stale prefix safely.
    parser.parseChunk(List<int>.filled(6000, 0x41), lines.add);
    parser.parseChunk(msg.codeUnits, lines.add);
    expect(lines, hasLength(2));
  });

  testWidgets('CompactTrajectoryPoints uses append, shift, and style-only fast paths', (
    tester,
  ) async {
    final controller = MapController();
    final crs = _CountingMercator();
    addTearDown(crs.counter.dispose);
    final compact = _FakeCompactPoints();
    for (var i = 0; i < 1000; i++) {
      compact.coords.add(LatLng(30.53 + i * 0.00001, 114.35));
      compact.styleIds.add(i & 1);
    }

    late StateSetter update;
    await tester.pumpWidget(
      Directionality(
        textDirection: TextDirection.ltr,
        child: StatefulBuilder(
          builder: (context, setState) {
            update = setState;
            return FlutterMap(
              mapController: controller,
              options: MapOptions(
                crs: crs,
                initialCenter: const LatLng(30.53, 114.35),
                initialZoom: 17,
              ),
              children: [TrajectoryLayer(points: compact)],
            );
          },
        ),
      ),
    );
    await tester.pumpAndSettle();

    // Incremental append projects only 1 point.
    final beforeAppend = crs.projections;
    update(() {
      compact.coords.add(const LatLng(30.55, 114.35));
      compact.styleIds.add(0);
      compact.geomRev++;
    });
    await tester.pump();
    expect(crs.projections - beforeAppend, lessThan(10));

    // Shift-by-1 projects only 1 point.
    final beforeShift = crs.projections;
    update(() {
      compact.coords.removeAt(0);
      compact.styleIds.removeAt(0);
      compact.coords.add(const LatLng(30.551, 114.35));
      compact.styleIds.add(1);
      compact.dropped++;
      compact.geomRev++;
    });
    await tester.pump();
    expect(crs.projections - beforeShift, lessThan(10));

    // Style-only update reprojects 0 points.
    final beforeStyle = crs.projections;
    update(() {
      compact.sizeScale = 0.65;
      compact.styleRev++;
    });
    await tester.pump();
    expect(crs.projections - beforeStyle, lessThan(5));

    // Clear releases without throwing.
    update(() {
      compact.coords.clear();
      compact.styleIds.clear();
      compact.token = Object();
      compact.geomRev++;
    });
    await tester.pump();
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('MobilePositioningPage defers TileLayer until active', (
    tester,
  ) async {
    const pathProvider = MethodChannel('plugins.flutter.io/path_provider');
    late Directory cacheDir;
    await tester.runAsync(() async {
      cacheDir = await Directory.systemTemp.createTemp('lazy_tile_test_');
    });
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(pathProvider, (call) async => cacheDir.path);
    addTearDown(() async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(pathProvider, null);
      await tester.runAsync(() async {
        try {
          if (await cacheDir.exists()) {
            await cacheDir.delete(recursive: true);
          }
        } catch (_) {}
      });
    });

    await tester.pumpWidget(
      const MaterialApp(home: MobilePositioningPage(active: false)),
    );
    await tester.pump();
    expect(find.byType(TileLayer), findsNothing);
    expect(find.byType(TrajectoryLayer), findsOneWidget);

    await tester.pumpWidget(
      const MaterialApp(home: MobilePositioningPage(active: true)),
    );
    await tester.pump();
    expect(find.byType(TileLayer), findsOneWidget);
    expect(tester.takeException(), isNull);

    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(milliseconds: 200));
  });

  test('200k points + 200k truth compact evaluation stays well within budget', () async {
    const count = 200000;
    final start = DateTime.utc(2026, 12, 26, 0, 0, 0);
    final points = List<PositionHistoryPoint>.generate(count, (i) {
      final t = start.add(Duration(milliseconds: i * 100));
      return PositionHistoryPoint(
        location: LatLng(30.52 + i * 1e-6, 114.35),
        status: 4,
        type: PointType.pppsol,
        sourcePath: 'bench.log',
        wgs84Latitude: 30.52 + i * 1e-6,
        wgs84Longitude: 114.35,
        ellipsoidHeight: 35.0,
        utcDateTime: t,
        utcSecondsOfDay: (i * 0.1) % 86400,
      );
    }, growable: false);
    final truth = TruthDataset(
      sourcePath: 'bench.pos',
      samples: List<TruthSample>.generate(count, (i) {
        final t = start.add(Duration(milliseconds: i * 100));
        return TruthSample(
          utcTime: t,
          latitude: 30.52 + i * 1e-6 + 1e-7,
          longitude: 114.35,
          height: 35.0,
        );
      }, growable: false),
    );

    final controller = AccuracyController();
    addTearDown(controller.dispose);
    controller.setPoints(points);
    controller.setTruthDataset(truth);
    await controller.evaluate(
      options: const EvaluationOptions(calibrate: false),
    );

    expect(controller.evaluation, isNotNull);
    expect(controller.evaluation!.records, hasLength(count));
    expect(identical(controller.evaluation!.records.first.point, points.first), isTrue);
    expect(identical(controller.evaluation!.records.last.point, points.last), isTrue);
    // Dart test process RSS should stay far below the 1 GB application ceiling.
    final rssMb = ProcessInfo.currentRss / (1024 * 1024);
    expect(rssMb, lessThan(800));
  });

  test('PackedPositionBatch round-trips interleaved GGA, PPPSOL, and IMU exactly', () {
    final gga = parsePositionLine(
      r'$GNGGA,000005.123456,3031.7071,N,11421.4181,E,4,18,0.8,35.2,M,-14.4,M,1.5,0000*00',
    )!;
    final ppp = parsePositionLine(
      r'$PPPSOL,20261226123456.12,4,20,114.35,0.01,30.52,0.02,35.5,0.03,0,3.0,0.1,4.0,0.2,0.0,0.3,0,0,0,1.1,2.2,3.3,*00',
    )!;
    final imu = ImuData()
      ..lat = 30.53
      ..lon = 114.36
      ..alt = 40.0
      ..gnssState = 4
      ..fusionState = 4;
    final ggaRaw = parsePositionLine(
      r'$GPGGA,123456.1234567,3031.7071,N,11421.4181,E,1,12,0.7,20.0,M,0.0,M,,0000*00',
    )!;

    final packer = PositionBatchPacker()
      ..addPoint(gga)
      ..addImu(
        data: imu,
        status: 4,
        gcjLat: 30.528,
        gcjLon: 114.365,
        utcMicros: DateTime.utc(2026, 12, 26, 12, 0, 0).microsecondsSinceEpoch,
      )
      ..addPoint(ppp)
      ..addPoint(ggaRaw);

    final unpacked = unpackPositionBatch(packer.build(), 'mixed.log');
    expect(unpacked, hasLength(4));
    expect(unpacked[0].type, PointType.gga);
    expect(unpacked[0].sourcePath, 'mixed.log');
    expect(unpacked[0].posInfo!.utcTime, '00:00:05.123456');
    expect(unpacked[0].posInfo!.differentialAge, 1.5);
    expect(unpacked[0].ellipsoidHeight, closeTo(20.8, 1e-9));

    expect(unpacked[1].type, PointType.imu);
    expect(unpacked[1].isImu, isTrue);
    expect(unpacked[1].locationLatitude, 30.528);
    expect(unpacked[1].utcDateTime, DateTime.utc(2026, 12, 26, 12, 0, 0));

    expect(unpacked[2].type, PointType.pppsol);
    expect(unpacked[2].posInfo!.utcTime, '12:34:56.12');
    expect(unpacked[2].posInfo!.speed, closeTo(5.0, 1e-12));
    expect(unpacked[2].utcDateTime, DateTime.utc(2026, 12, 26, 12, 34, 56, 120));

    expect(unpacked[3].type, PointType.gga);
    expect(unpacked[3].posInfo!.utcTime, '12:34:56.1234567');
    expect(unpacked[3].posInfo!.differentialAge, isNull);
  });

  test('GgaSentenceExtractor sliding buffer handles binary noise and fragmentation', () {
    final extractor = GgaSentenceExtractor();
    const s1 =
        r'$GNGGA,123456.00,3031.7071,N,11421.4181,E,4,18,0.8,35.2,M,0,M,1.0,0000*5A';
    const s2 =
        r'$GPGGA,123457.00,3031.7072,N,11421.4182,E,4,18,0.8,35.2,M,0,M,1.0,0000*42';
    final noise = List<int>.filled(6000, 0x01);
    final payload = <int>[
      ...noise,
      ...s1.codeUnits.sublist(0, 12),
    ];
    expect(extractor.add(payload), isEmpty);
    final tail = <int>[
      ...s1.codeUnits.sublist(12),
      0xFF,
      0x00,
      ...r'$GNGGA,broken'.codeUnits,
      ...s2.codeUnits,
    ];
    final out = extractor.add(tail);
    expect(out, [s1, s2]);
  });

  test('unboxed ImuHistory handles 20k samples with exact values and rate', () {
    final history = ImuHistory(maxPoints: 12000, retentionSeconds: 300);
    final now = DateTime.utc(2026, 12, 26);
    for (var i = 0; i < 20000; i++) {
      final d = ImuData()
        ..gpsWeek = 2400
        ..gpsTowNanos = i * 10000000
        ..ax = i * 0.001
        ..ay = -1.0
        ..az = 0.0;
      history.add(d, arrivalUs: i * 10000, now: now);
    }
    final pts = history.points(ImuVector.acceleration, 300);
    expect(pts, hasLength(12000));
    expect(pts.last.x, closeTo(19.999, 1e-12));
    expect(pts.last.y, -1.0);
    expect(pts.last.z, 0.0);
    expect(pts.last.axis(0), pts.last.x);
    expect(pts.last.values, [pts.last.x, pts.last.y, pts.last.z]);
    expect(history.rate(ImuVector.acceleration, now), closeTo(100.0, 1e-3));
  });

  test('inline Epsg3857 zoom-0 formula matches flutter_map within 1e-11', () {
    const crs = Epsg3857();
    for (final p in const [
      LatLng(30.52845181, 114.35696878),
      LatLng(0.0, 0.0),
      LatLng(0.0, 180.0),
      LatLng(0.0, -180.0),
      LatLng(85.0511287798, 120.0),
      LatLng(-85.0511287798, -120.0),
      LatLng(89.0, 45.0),
    ]) {
      final expected = crs.latLngToOffset(p, 0.0);
      final clampedLat = p.latitude.clamp(
        -SphericalMercator.maxLatitude,
        SphericalMercator.maxLatitude,
      );
      final sinLat = math.sin(clampedLat * (math.pi / 180.0));
      final x = 256.0 * (p.longitude / 360.0 + 0.5);
      final y =
          256.0 *
          (0.5 -
              0.5 * math.log((1.0 + sinLat) / (1.0 - sinLat)) * (0.5 / math.pi));
      expect((x - expected.dx).abs(), lessThan(1e-11));
      expect((y - expected.dy).abs(), lessThan(1e-11));
    }
  });

  test('AccuracyController.importTruth loads via isolate and matches EpochError', () async {
    final dir = await Directory.systemTemp.createTemp('truth_iso_test_');
    try {
      final file = File('${dir.path}/truth.csv')
        ..writeAsStringSync(
          'utc_time,latitude,longitude,height\n'
          '2026-12-26T00:00:00.000Z,30.528000,114.356000,35.0\n'
          '2026-12-26T00:00:01.000Z,30.528100,114.356100,35.5\n',
        );
      final controller = AccuracyController();
      addTearDown(controller.dispose);
      await controller.importTruth(file.path);
      expect(controller.error, isNull);
      expect(controller.truth, isNotNull);
      expect(controller.truth!.samples, hasLength(2));
      expect(controller.truth!.samples.last.height, 35.5);
      expect(controller.truth!.samples.last.velocityEast, isNull);

      final point = PositionHistoryPoint(
        location: const LatLng(30.528, 114.356),
        status: 4,
        type: PointType.pppsol,
        wgs84Latitude: 30.528,
        wgs84Longitude: 114.356,
        ellipsoidHeight: 35.0,
        utcDateTime: DateTime.utc(2026, 12, 26, 0, 0, 0),
      );
      controller.setPoints([point]);
      await controller.evaluate(
        options: const EvaluationOptions(calibrate: false),
      );
      expect(controller.errorForPoint(point), isNotNull);
      expect(
        controller.errorForPoint(point)!.utcTime,
        DateTime.utc(2026, 12, 26, 0, 0, 0),
      );
    } finally {
      if (await dir.exists()) await dir.delete(recursive: true);
    }
  });

  group('CameraIdleTileProvider hardening', () {
    setUp(() {
      PaintingBinding.instance.imageCache.clear();
      PaintingBinding.instance.imageCache.clearLiveImages();
    });

    tearDown(() {
      PaintingBinding.instance.imageCache.clear();
      PaintingBinding.instance.imageCache.clearLiveImages();
    });

    test('pre-decode cancellation never invokes decode and returns cloned 1x1', () async {
      final gate = CameraActivityGate();
      final provider = CameraIdleTileProvider(gate);
      addTearDown(() async {
        await provider.dispose();
        gate.dispose();
      });

      final cancel = Completer<void>();
      final beforeDecode = Completer<void>();
      final inner = _FakeInnerImageProvider(
        id: 'pre-decode',
        beforeDecode: beforeDecode.future,
      );
      final key = CameraIdleImageProvider(inner, provider, cancel.future);

      var decodeCalls = 0;
      Future<ui.Codec> countingDecode(
        ui.ImmutableBuffer buffer, {
        ui.TargetImageSizeCallback? getTargetSize,
      }) async {
        decodeCalls++;
        return _FakeCodec(onGetNextFrame: () async => _TestFrameInfo(_makeTestImage()));
      }

      final cache = PaintingBinding.instance.imageCache;
      final stream = cache.putIfAbsent(
        key,
        () => key.loadImage(key, countingDecode),
      )!;
      final infoCompleter = Completer<ImageInfo>();
      late ImageStreamListener listener;
      listener = ImageStreamListener(
        (info, _) {
          stream.removeListener(listener);
          infoCompleter.complete(info);
        },
        onError: (e, s) {
          stream.removeListener(listener);
          infoCompleter.completeError(e, s);
        },
      );
      stream.addListener(listener);

      expect(cache.containsKey(key), isTrue);
      cancel.complete();
      await Future<void>.microtask(() {});
      expect(cache.containsKey(key), isFalse);

      beforeDecode.complete();
      final info = await infoCompleter.future;
      addTearDown(info.image.dispose);

      expect(decodeCalls, 0);
      expect(cache.containsKey(key), isFalse);
      expect(info.image.width, 1);
      expect(info.image.height, 1);
      expect(info.image.debugDisposed, isFalse);
    });

    test('queued cancellation skips getNextFrame, disposes codecs, and keeps clones independent', () async {
      final gate = CameraActivityGate();
      final provider = CameraIdleTileProvider(gate);
      addTearDown(() async {
        await provider.dispose();
        gate.dispose();
      });

      gate.notifyCameraMoved(idleDelay: const Duration(milliseconds: 50));

      final cancel1 = Completer<void>();
      final cancel2 = Completer<void>();
      final codec1 = _FakeCodec(
        onGetNextFrame: () async => _TestFrameInfo(_makeTestImage()),
      );
      final codec2 = _FakeCodec(
        onGetNextFrame: () async => _TestFrameInfo(_makeTestImage()),
      );
      final key1 = CameraIdleImageProvider(
        _FakeInnerImageProvider(id: 'queued-1'),
        provider,
        cancel1.future,
      );
      final key2 = CameraIdleImageProvider(
        _FakeInnerImageProvider(id: 'queued-2'),
        provider,
        cancel2.future,
      );

      final info1Future = _resolveWithCodec(key1, codec1);
      final info2Future = _resolveWithCodec(key2, codec2);
      await Future<void>.delayed(const Duration(milliseconds: 10));

      cancel1.complete();
      cancel2.complete();

      final info1 = await info1Future;
      final info2 = await info2Future;
      final cache = PaintingBinding.instance.imageCache;

      expect(codec1.getNextFrameCalls, 0);
      expect(codec2.getNextFrameCalls, 0);
      expect(codec1.disposeCalls, 1);
      expect(codec2.disposeCalls, 1);
      expect(cache.containsKey(key1), isFalse);
      expect(cache.containsKey(key2), isFalse);
      expect(info1.image.width, 1);
      expect(info1.image.height, 1);
      expect(info2.image.width, 1);
      expect(info2.image.height, 1);

      info1.image.dispose();
      expect(info2.image.debugDisposed, isFalse);
      final extra = provider.cloneTransparentFrame();
      addTearDown(extra.image.dispose);
      expect(extra.image.debugDisposed, isFalse);
      info2.image.dispose();
    });

    test('mid-decode cancellation disposes late real image and evicts cache key', () async {
      final gate = CameraActivityGate();
      final provider = CameraIdleTileProvider(gate);
      addTearDown(() async {
        await provider.dispose();
        gate.dispose();
      });

      final cancel = Completer<void>();
      final decodeStarted = Completer<void>();
      final lateFrameCompleter = Completer<ui.FrameInfo>();
      final realImage = _makeTestImage();
      final codec = _FakeCodec(
        onGetNextFrame: () {
          decodeStarted.complete();
          return lateFrameCompleter.future;
        },
      );
      final key = CameraIdleImageProvider(
        _FakeInnerImageProvider(id: 'mid-decode'),
        provider,
        cancel.future,
      );

      final infoFuture = _resolveWithCodec(key, codec);
      await decodeStarted.future;

      cancel.complete();
      await Future<void>.microtask(() {});
      expect(codec.disposeCalls, 0);

      lateFrameCompleter.complete(_TestFrameInfo(realImage));
      final info = await infoFuture;
      addTearDown(info.image.dispose);
      final cache = PaintingBinding.instance.imageCache;

      expect(realImage.debugDisposed, isTrue);
      expect(codec.disposeCalls, 1);
      expect(cache.containsKey(key), isFalse);
      expect(info.image.width, 1);
      expect(info.image.height, 1);
      expect(info.image.debugDisposed, isFalse);
    });

    test('active camera serializes uploads and retains succeeded tile in cache', () async {
      final gate = CameraActivityGate();
      final provider = CameraIdleTileProvider(gate);
      addTearDown(() async {
        await provider.dispose();
        gate.dispose();
      });

      gate.notifyCameraMoved(idleDelay: const Duration(milliseconds: 60));

      var inFlight = 0;
      var maxConcurrent = 0;
      var startedCount = 0;
      Future<ui.FrameInfo> trackedDecode() async {
        startedCount++;
        inFlight++;
        maxConcurrent = math.max(maxConcurrent, inFlight);
        await Future<void>.delayed(const Duration(milliseconds: 15));
        inFlight--;
        return _TestFrameInfo(_makeTestImage());
      }

      final cancel1 = Completer<void>();
      final cancel2 = Completer<void>();
      final key1 = CameraIdleImageProvider(
        _FakeInnerImageProvider(id: 'serial-1'),
        provider,
        cancel1.future,
      );
      final key2 = CameraIdleImageProvider(
        _FakeInnerImageProvider(id: 'serial-2'),
        provider,
        cancel2.future,
      );

      final info1Future = _resolveWithCodec(
        key1,
        _FakeCodec(onGetNextFrame: trackedDecode),
      );
      final info2Future = _resolveWithCodec(
        key2,
        _FakeCodec(onGetNextFrame: trackedDecode),
      );

      await Future<void>.delayed(const Duration(milliseconds: 15));
      expect(startedCount, 0);

      final info1 = await info1Future;
      final info2 = await info2Future;
      addTearDown(info1.image.dispose);
      addTearDown(info2.image.dispose);

      expect(startedCount, 2);
      expect(maxConcurrent, 1);
      final cache = PaintingBinding.instance.imageCache;
      expect(cache.containsKey(key1), isTrue);

      cancel1.complete();
      await Future<void>.microtask(() {});
      expect(cache.containsKey(key1), isTrue);
    });

    test('CameraIdleTileProvider.dispose is idempotent and post-dispose clone stays valid', () async {
      final gate = CameraActivityGate();
      final provider = CameraIdleTileProvider(gate);
      addTearDown(gate.dispose);

      final initial = provider.cloneTransparentFrame();
      addTearDown(initial.image.dispose);
      expect(initial.image.width, 1);
      expect(initial.image.height, 1);

      await provider.dispose();
      await provider.dispose();
      expect(provider.isDisposed, isTrue);

      final afterDispose = provider.cloneTransparentFrame();
      addTearDown(afterDispose.image.dispose);
      expect(afterDispose.image.width, 1);
      expect(afterDispose.image.height, 1);
      expect(afterDispose.image.debugDisposed, isFalse);
      expect(initial.image.debugDisposed, isFalse);
    });
  });
}

ui.Image _makeTestImage() {
  final recorder = ui.PictureRecorder();
  ui.Canvas(recorder);
  final picture = recorder.endRecording();
  try {
    return picture.toImageSync(1, 1);
  } finally {
    picture.dispose();
  }
}

Future<ImageInfo> _resolveWithCodec(
  CameraIdleImageProvider key,
  ui.Codec codec,
) {
  final cache = PaintingBinding.instance.imageCache;
  final stream = cache.putIfAbsent(
    key,
    () => key.loadImage(
      key,
      (buffer, {getTargetSize}) async {
        buffer.dispose();
        return codec;
      },
    ),
  )!;
  final completer = Completer<ImageInfo>();
  late ImageStreamListener listener;
  listener = ImageStreamListener(
    (info, _) {
      stream.removeListener(listener);
      completer.complete(info);
    },
    onError: (error, stackTrace) {
      stream.removeListener(listener);
      completer.completeError(error, stackTrace);
    },
  );
  stream.addListener(listener);
  return completer.future;
}

class _TestFrameInfo implements ui.FrameInfo {
  const _TestFrameInfo(this.image);

  @override
  final ui.Image image;

  @override
  Duration get duration => Duration.zero;
}

class _FakeCodec implements ui.Codec {
  _FakeCodec({required this.onGetNextFrame});

  final Future<ui.FrameInfo> Function() onGetNextFrame;
  int getNextFrameCalls = 0;
  int disposeCalls = 0;

  @override
  int get frameCount => 1;

  @override
  int get repetitionCount => 0;

  @override
  Future<ui.FrameInfo> getNextFrame() {
    getNextFrameCalls++;
    return onGetNextFrame();
  }

  @override
  void dispose() {
    disposeCalls++;
  }
}

class _FakeInnerImageProvider
    extends ImageProvider<_FakeInnerImageProvider> {
  const _FakeInnerImageProvider({required this.id, this.beforeDecode});

  final String id;
  final Future<void>? beforeDecode;

  @override
  Future<_FakeInnerImageProvider> obtainKey(
    ImageConfiguration configuration,
  ) => SynchronousFuture(this);

  @override
  ImageStreamCompleter loadImage(
    _FakeInnerImageProvider key,
    ImageDecoderCallback decode,
  ) {
    return MultiFrameImageStreamCompleter(
      codec: _load(decode),
      scale: 1,
    );
  }

  Future<ui.Codec> _load(ImageDecoderCallback decode) async {
    if (beforeDecode != null) {
      await beforeDecode;
    }
    final buffer = await ui.ImmutableBuffer.fromUint8List(
      Uint8List.fromList(TileProvider.transparentImage),
    );
    return decode(buffer);
  }

  @override
  bool operator ==(Object other) =>
      other is _FakeInnerImageProvider && id == other.id;

  @override
  int get hashCode => id.hashCode;
}
