import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:rtkmanager/map_layer_controller.dart';
import 'package:rtkmanager/mqtt_background_guard.dart';
import 'package:rtkmanager/mqtt_position_service.dart';
import 'package:rtkmanager/mqtt_position_archive.dart';

String testGga({
  int second = 0,
  int status = 4,
  String lat = '4807.038000',
  String talker = 'GP',
}) {
  final body =
      '${talker}GGA,1007${second.toString().padLeft(2, '0')}.023,$lat,N,01131.000000,E,$status,12,0.8,545.400,M,,M,,';
  final checksum = body.codeUnits.fold(0, (a, b) => a ^ b);
  return '\$$body*${checksum.toRadixString(16).padLeft(2, '0').toUpperCase()}\r\n';
}

String testPayload(
  String id, {
  int second = 0,
  int status = 4,
  bool upper = false,
  String? time = '2026-01-08T10:07:04.125Z',
}) => jsonEncode({
  'device_id': id,
  'send_time': time,
  upper ? 'GGA' : 'gga': testGga(second: second, status: status),
  'rmc': null,
});

Future<void> waitUntil(bool Function() check) async {
  final end = DateTime.now().add(const Duration(seconds: 12));
  while (!check() && DateTime.now().isBefore(end)) {
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
  expect(check(), isTrue);
}

late Directory archiveDirectory;
MqttPositionArchive testArchive() =>
    MqttPositionArchive(directory: () async => archiveDirectory);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() {
    archiveDirectory = Directory.systemTemp.createTempSync(
      'mqtt_archive_test_',
    );
  });
  tearDown(() {
    if (archiveDirectory.existsSync()) {
      archiveDirectory.deleteSync(recursive: true);
    }
  });
  test('firmware JSON decodes GGA, identity and separate timestamps', () {
    final received = DateTime.utc(2026, 1, 8, 10, 7, 5);
    final fix = MqttPositionFix.parse(
      testPayload('fusion_a'),
      receivedAt: received,
    )!;
    expect(fix.deviceId, 'fusion_a');
    expect(fix.position.posInfo!.utcTime, '10:07:00.023');
    expect(fix.sendTime, DateTime.utc(2026, 1, 8, 10, 7, 4, 125));
    expect(fix.receivedAt, received);
    expect(fix.position.location.latitude, closeTo(48.1173, 1e-7));
    expect(fix.position.location.longitude, closeTo(11.516666667, 1e-7));
    expect(fix.position.posInfo!.altitude, 545.4);
    expect(fix.position.posInfo!.satellites, 12);
    expect(
      MqttPositionFix.parse(
        testPayload('fusion_b', upper: true, time: null),
      )!.sendTime,
      isNull,
    );
  });

  test(
    'invalid JSON, checksums, no-fix and non-finite coordinates are ignored',
    () {
      for (final payload in [
        'not JSON',
        '[]',
        '{}',
        jsonEncode({'device_id': 123, 'gga': testGga()}),
        testPayload(''),
        testPayload('a', status: 0),
        jsonEncode({
          'device_id': 'a',
          'gga': testGga().replaceFirst('0.8', '0.9'),
        }),
        jsonEncode({'device_id': 'a', 'gga': testGga(lat: 'NaN')}),
        jsonEncode({'device_id': 'a', 'gga': testGga(lat: '4860.000')}),
      ]) {
        expect(MqttPositionFix.parse(payload), isNull, reason: payload);
      }
      expect(
        MqttPositionFix.parse(
          jsonEncode({
            'device_id': 'a',
            'gga': testGga(talker: 'GA', lat: '0000.000'),
          }),
        ),
        isNotNull,
      );
    },
  );

  test(
    'device tracks are independent, bounded and retain visibility/colors',
    () {
      final service = MqttPositionService(
        maxPointsPerDevice: 3,
        archive: testArchive(),
      );
      addTearDown(() async {
        service.dispose();
        await service.archive.close();
      });
      service.ingestPayload(testPayload('a'));
      service.ingestPayload(testPayload('b'));
      final color = service.layers['a']!.color;
      expect(service.layers['b']!.color, isNot(color));
      service.layers.setVisible('a', false);
      for (var second = 1; second < 5; second++) {
        service.ingestPayload(
          testPayload('a', second: second, status: second.isEven ? 1 : 4),
        );
      }
      expect(service.tracks['a']!.length, 3);
      expect(service.tracks['b']!.length, 1);
      expect(service.layers['a']!.color, color);
      expect(service.layers.isVisible('a'), isFalse);
      expect(
        service.ingestPayload(testPayload('a', second: 4, status: 1)),
        isFalse,
      );
      expect(
        service.ingestPayload(
          testPayload('a', second: 5, time: '2026-01-08T10:00:00Z'),
        ),
        isFalse,
      );
      service.clearTracks();
      service.ingestPayload(testPayload('a', second: 6));
      expect(service.layers['a']!.color, color);
      expect(service.layers.isVisible('a'), isFalse);
      expect(service.tracks['a']!.length, 1);
    },
  );

  test('reusable layers batch-toggle and preserve identity', () {
    final layers = MapLayerController();
    addTearDown(layers.dispose);
    for (var i = 0; i < 16; i++) {
      layers.ensureLayer('$i');
    }
    expect(layers.layers.map((e) => e.color).toSet().length, 16);
    layers.setAllVisible(false);
    expect(layers.layers.every((e) => !e.visible), isTrue);
    layers.ensureLayer('0');
    expect(layers.isVisible('0'), isFalse);
    layers.setAllVisible(true);
    expect(layers.layers.every((e) => e.visible), isTrue);
  });

  test(
    'global cache and device metadata remain bounded while disk keeps all fixes',
    () async {
      final service = MqttPositionService(
        maxPointsPerDevice: 5,
        maxTotalPoints: 6,
        maxDevices: 3,
        archive: testArchive(),
      );
      addTearDown(() async {
        service.dispose();
        await service.archive.close();
      });
      for (var i = 0; i < 200; i++) {
        service.ingestPayload(testPayload('device_${i % 5}', second: i % 60));
        expect(service.cachedPoints, lessThanOrEqualTo(6));
        expect(service.tracks.length, lessThanOrEqualTo(3));
        expect(service.layers.layers.length, lessThanOrEqualTo(3));
      }
      await service.archive.flush();
      final files = await service.archive.recentFiles();
      final records = await files.single.readAsLines();
      expect(records, hasLength(200));
      expect(service.evictedPoints, greaterThan(0));
      expect(service.evictedDevices, greaterThan(0));
      expect(jsonDecode(records.first)['received_at'], isNotNull);
      expect(MqttPositionFix.parse(records.first), isNotNull);
      service.clearTracks();
      expect(service.cachedPoints, 0);
      expect(await files.single.readAsLines(), hasLength(200));
    },
  );

  test(
    'global point cap also bounds a few continuously active hidden devices',
    () async {
      final service = MqttPositionService(
        maxPointsPerDevice: 20,
        maxTotalPoints: 6,
        archive: testArchive(),
      );
      addTearDown(() async {
        service.dispose();
        await service.archive.close();
      });
      for (var second = 0; second < 30; second++) {
        for (final id in ['a', 'b']) {
          service.ingestPayload(testPayload(id, second: second));
        }
        service.layers.setAllVisible(false);
        expect(service.cachedPoints, lessThanOrEqualTo(6));
        expect(
          service.tracks.values.fold(0, (sum, t) => sum + t.length),
          service.cachedPoints,
        );
      }
      expect(service.cachedPoints, 6);
      expect(service.evictedPoints, 54);
      await service.archive.flush();
      expect(service.archive.savedRecords, 60);
    },
  );

  test(
    'archive appends across restart and rolls over by UTC reception date',
    () async {
      final archive = testArchive();
      archive.record({'gga': 'first'}, DateTime.utc(2026, 9, 23, 23, 59));
      archive.record({'gga': 'second'}, DateTime.utc(2026, 9, 24));
      await archive.close();
      final reopened = testArchive();
      reopened.record({'gga': 'third'}, DateTime.utc(2026, 9, 24, 1));
      await reopened.close();
      expect(
        await File('${archiveDirectory.path}/MQTT20260923.jsonl').readAsLines(),
        hasLength(1),
      );
      final records = await File(
        '${archiveDirectory.path}/MQTT20260924.jsonl',
      ).readAsLines();
      expect(records.map((line) => jsonDecode(line)['gga']), [
        'second',
        'third',
      ]);
    },
  );

  test(
    'slow disk has a bounded write queue and reports unsaved records',
    () async {
      final gate = Completer<Directory>();
      final archive = MqttPositionArchive(
        directory: () => gate.future,
        maxPendingRecords: 3,
      );
      for (var i = 0; i < 10; i++) {
        archive.record({'i': i}, DateTime.utc(2026, 9, 24));
      }
      expect(archive.pendingRecords, 3);
      expect(archive.droppedRecords, 7);
      expect(archive.error, contains('未能保存'));
      gate.complete(archiveDirectory);
      await archive.close();
      expect(archive.pendingRecords, 0);
      expect(archive.savedRecords, 3);
    },
  );

  test(
    'disk errors keep pending records for retry without corrupting the log',
    () async {
      var fail = true;
      final archive = MqttPositionArchive(
        directory: () async {
          if (fail) throw const FileSystemException('test disk failure');
          return archiveDirectory;
        },
      );
      archive.record({'i': 1}, DateTime.utc(2026, 9, 24));
      await archive.flush();
      expect(archive.error, isNotNull);
      expect(archive.pendingRecords, 1);
      fail = false;
      await archive.flush();
      expect(archive.error, isNull);
      expect(archive.savedRecords, 1);
      await archive.close();
    },
  );

  test(
    'real MQTT socket subscribes, receives JSON and resubscribes after loss',
    () async {
      final broker = await _TestBroker.start();
      final service = MqttPositionService(archive: testArchive());
      addTearDown(() async {
        service.dispose();
        await broker.close();
      });
      await service.connect(
        MqttPositionSettings(
          host: '127.0.0.1',
          port: broker.port,
          topic: 'app',
        ),
      );
      await waitUntil(
        () => service.connection == MqttPositionConnection.connected,
      );
      expect(broker.topics, ['app']);
      broker.publish(testPayload('a'));
      broker.publish(testPayload('b'));
      await waitUntil(() => service.tracks.length == 2);
      broker.sockets.last.destroy();
      await waitUntil(
        () =>
            broker.topics.length == 2 &&
            service.connection == MqttPositionConnection.connected,
      );
      broker.publish(testPayload('a', second: 1));
      await waitUntil(() => service.tracks['a']!.length == 2);
      service.disconnect();
      expect(service.connection, MqttPositionConnection.disconnected);
      expect(service.tracks.length, 2);
    },
  );

  test(
    'subscription rejection is visible and releases the connection',
    () async {
      final broker = await _TestBroker.start(rejectSubscription: true);
      final service = MqttPositionService(archive: testArchive());
      addTearDown(() async {
        service.dispose();
        await broker.close();
      });
      await service.connect(
        MqttPositionSettings(host: '127.0.0.1', port: broker.port),
      );
      await waitUntil(
        () => service.connection == MqttPositionConnection.failed,
      );
      expect(service.error, contains('拒绝订阅'));
      expect(service.isActive, isFalse);
    },
  );

  test(
    'high-latency CONNACK connects and reconnects without 10ms timeout failure',
    () async {
      final broker = await _TestBroker.start(
        connAckDelay: const Duration(milliseconds: 80),
      );
      final service = MqttPositionService(
        archive: testArchive(),
        reconnectDelay: (_) => const Duration(milliseconds: 50),
      );
      addTearDown(() async {
        service.dispose();
        await broker.close();
      });
      await service.connect(
        MqttPositionSettings(host: '127.0.0.1', port: broker.port),
      );
      await waitUntil(
        () => service.connection == MqttPositionConnection.connected,
      );
      broker.sockets.last.destroy();
      await waitUntil(
        () =>
            broker.connectionCount == 2 &&
            service.connection == MqttPositionConnection.connected,
      );
      broker.publish(testPayload('delayed_dev', second: 1));
      await waitUntil(() => service.tracks['delayed_dev']?.length == 1);
    },
  );

  test(
    'missing PINGRESP triggers half-open disconnect detection and recovery',
    () async {
      final broker = await _TestBroker.start(
        respondToPing: (conn) => conn >= 2,
      );
      final service = MqttPositionService(
        archive: testArchive(),
        keepAliveSeconds: 1,
        pingTimeoutSeconds: 1,
        reconnectDelay: (_) => const Duration(milliseconds: 50),
      );
      addTearDown(() async {
        service.dispose();
        await broker.close();
      });
      await service.connect(
        MqttPositionSettings(host: '127.0.0.1', port: broker.port),
      );
      await waitUntil(
        () => service.connection == MqttPositionConnection.connected,
      );
      await waitUntil(
        () =>
            broker.connectionCount >= 2 &&
            service.connection == MqttPositionConnection.connected,
      );
      broker.publish(testPayload('recovered', second: 2));
      await waitUntil(() => service.tracks['recovered']?.length == 1);
    },
  );

  test(
    'app pause flushes archive and resume reconnects stale connection immediately',
    () async {
      var now = DateTime.utc(2026, 12, 26, 10, 0, 0);
      final broker = await _TestBroker.start();
      final service = MqttPositionService(
        archive: testArchive(),
        clock: () => now,
        reconnectDelay: (_) => const Duration(seconds: 30),
      );
      addTearDown(() async {
        service.dispose();
        await broker.close();
      });
      await service.connect(
        MqttPositionSettings(host: '127.0.0.1', port: broker.port),
      );
      await waitUntil(
        () => service.connection == MqttPositionConnection.connected,
      );
      broker.publish(testPayload('pause_dev', second: 1));
      await waitUntil(() => service.tracks['pause_dev']?.length == 1);
      await service.handleAppPaused();
      final files = await service.archive.recentFiles();
      expect(await files.single.readAsLines(), hasLength(1));

      now = now.add(const Duration(seconds: 31));
      service.handleAppResumed();
      await waitUntil(
        () =>
            broker.connectionCount == 2 &&
            service.connection == MqttPositionConnection.connected,
      );
      broker.publish(testPayload('pause_dev', second: 2));
      await waitUntil(() => service.tracks['pause_dev']?.length == 2);
    },
  );

  test(
    'network events force immediate reconnect and stop event disconnects cleanly',
    () async {
      final guard = _FakeBackgroundGuard();
      final broker = await _TestBroker.start();
      final service = MqttPositionService(
        archive: testArchive(),
        backgroundGuard: guard,
        reconnectDelay: (_) => const Duration(seconds: 30),
      );
      addTearDown(() async {
        service.dispose();
        await broker.close();
      });
      await service.connect(
        MqttPositionSettings(host: '127.0.0.1', port: broker.port),
      );
      await waitUntil(
        () => service.connection == MqttPositionConnection.connected,
      );
      expect(guard.startCalls, 1);

      guard.emit(MqttBackgroundEvent.networkLost);
      await waitUntil(
        () => service.connection == MqttPositionConnection.reconnecting,
      );
      guard.emit(MqttBackgroundEvent.networkAvailable);
      await waitUntil(
        () =>
            broker.connectionCount == 2 &&
            service.connection == MqttPositionConnection.connected,
      );

      // Switching directly from Wi-Fi to cellular while "connected" rebuilds socket.
      guard.emit(MqttBackgroundEvent.networkAvailable);
      await waitUntil(
        () =>
            broker.connectionCount == 3 &&
            service.connection == MqttPositionConnection.connected,
      );

      guard.emit(MqttBackgroundEvent.stopRequested);
      await waitUntil(
        () => service.connection == MqttPositionConnection.disconnected,
      );
      expect(guard.stopCalls, 1);
    },
  );

  test(
    'transient SUBACK timeout during reconnect retries instead of failing permanently',
    () async {
      final broker = await _TestBroker.start(
        sendSubAck: (conn) => conn != 2,
      );
      final service = MqttPositionService(
        archive: testArchive(),
        subscribeTimeout: const Duration(milliseconds: 120),
        reconnectDelay: (_) => const Duration(milliseconds: 50),
      );
      addTearDown(() async {
        service.dispose();
        await broker.close();
      });
      await service.connect(
        MqttPositionSettings(host: '127.0.0.1', port: broker.port),
      );
      await waitUntil(
        () => service.connection == MqttPositionConnection.connected,
      );
      broker.sockets.last.destroy();
      await waitUntil(
        () =>
            broker.connectionCount >= 3 &&
            service.connection == MqttPositionConnection.connected,
      );
      expect(service.error, isNull);
    },
  );

  test(
    'background guard starts, throttles notification updates and stops on disconnect or failure',
    () async {
      var now = DateTime.utc(2026, 12, 26, 12, 0, 0);
      final guard = _FakeBackgroundGuard();
      final broker = await _TestBroker.start();
      final service = MqttPositionService(
        archive: testArchive(),
        backgroundGuard: guard,
        clock: () => now,
      );
      addTearDown(() async {
        service.dispose();
        await broker.close();
      });
      await service.connect(
        MqttPositionSettings(host: '127.0.0.1', port: broker.port),
      );
      await waitUntil(
        () => service.connection == MqttPositionConnection.connected,
      );
      expect(guard.startCalls, 1);
      final afterConnectUpdates = guard.updates.length;

      service.ingestPayload(testPayload('dev_1', second: 1));
      now = now.add(const Duration(milliseconds: 200));
      service.ingestPayload(testPayload('dev_1', second: 2));
      now = now.add(const Duration(milliseconds: 200));
      service.ingestPayload(testPayload('dev_1', second: 3));
      expect(guard.updates.length, afterConnectUpdates);

      now = now.add(const Duration(seconds: 3));
      service.ingestPayload(testPayload('dev_1', second: 4));
      expect(guard.updates.length, afterConnectUpdates + 1);
      expect(guard.updates.last.$2, contains('已收 4 条'));
      expect(guard.updates.last.$2, contains('dev_1'));

      service.disconnect();
      await waitUntil(() => guard.stopCalls == 1);

      // Subscription failure also stops the foreground service guard.
      final rejectBroker = await _TestBroker.start(rejectSubscription: true);
      addTearDown(rejectBroker.close);
      await service.connect(
        MqttPositionSettings(host: '127.0.0.1', port: rejectBroker.port),
      );
      await waitUntil(
        () => service.connection == MqttPositionConnection.failed,
      );
      expect(guard.stopCalls, 2);
    },
  );

  test(
    'native transport replays buffered background fixes across pages without duplicate archive rows',
    () async {
      final guard = _FakeNativeGuard();
      final service = MqttPositionService(
        archive: testArchive(),
        backgroundGuard: guard,
      );
      addTearDown(() async {
        service.dispose();
        await service.archive.close();
      });

      await service.connect(
        const MqttPositionSettings(host: 'broker.example', port: 1883, topic: 'app'),
      );
      expect(service.usingNativeTransport, isTrue);
      expect(guard.connectCalls, 1);

      // Simulate native service delivering seq 1 and 2 live.
      final baseMs = DateTime.utc(2026, 12, 27, 2, 0, 0).millisecondsSinceEpoch;
      guard.emitState(
        const MqttNativeStateUpdate(
          sessionId: 1,
          connection: 'connected',
          running: true,
        ),
      );
      guard.emitMessage(
        MqttNativeMessage(
          sessionId: 1,
          seq: 1,
          receivedAtMs: baseMs,
          payload: testPayload('dev_native', second: 1),
        ),
      );
      guard.emitMessage(
        MqttNativeMessage(
          sessionId: 1,
          seq: 2,
          receivedAtMs: baseMs + 1000,
          payload: testPayload('dev_native', second: 2),
        ),
      );
      expect(service.tracks['dev_native']?.length, 2);
      expect(
        service.tracks['dev_native']!.points.first.receivedAt.toUtc(),
        DateTime.fromMillisecondsSinceEpoch(baseMs, isUtc: true),
      );

      // Simulate Activity killed and recreated while native service buffered seq 1..5.
      await service.archive.flush();
      service.archive.dispose();
      final archive2 = testArchive();
      guard.buffer = [
        for (var seq = 1; seq <= 5; seq++)
          MqttNativeMessage(
            sessionId: 1,
            seq: seq,
            receivedAtMs: baseMs + (seq - 1) * 1000,
            payload: testPayload('dev_native', second: seq),
          ),
      ];
      guard.lastArchivedSeq = 2;
      guard.pageSize = 2;
      final restored = MqttPositionService(
        archive: archive2,
        backgroundGuard: guard,
      );
      addTearDown(() async {
        restored.dispose();
        await archive2.close();
      });

      await waitUntil(() => restored.tracks['dev_native']?.length == 5);
      await archive2.flush();
      expect(restored.connection, MqttPositionConnection.connected);
      expect(restored.settings.host, 'broker.example');
      expect(guard.lastAckedSeq, 5);
      // seq 1 & 2 were already archived before recreation, so only seq 3..5 append.
      final lines = await (await archive2.recentFiles()).single.readAsLines();
      expect(lines, hasLength(5));

      // Resuming triggers watchdog poke and drains any gap (seq 6..7).
      guard.buffer.add(
        MqttNativeMessage(
          sessionId: 1,
          seq: 6,
          receivedAtMs: baseMs + 5000,
          payload: testPayload('dev_native', second: 6),
        ),
      );
      guard.buffer.add(
        MqttNativeMessage(
          sessionId: 1,
          seq: 7,
          receivedAtMs: baseMs + 6000,
          payload: testPayload('dev_native', second: 7),
        ),
      );
      restored.handleAppResumed();
      await waitUntil(() => restored.tracks['dev_native']?.length == 7);
      expect(guard.pokeCalls, 1);

      restored.disconnect();
      await waitUntil(() => guard.disconnectCalls == 1);
      expect(restored.connection, MqttPositionConnection.disconnected);
    },
  );
}

class _FakeNativeGuard extends MqttBackgroundGuard {
  final _states = StreamController<MqttNativeStateUpdate>.broadcast(sync: true);
  final _messages = StreamController<MqttNativeMessage>.broadcast(sync: true);
  int connectCalls = 0;
  int disconnectCalls = 0;
  int pokeCalls = 0;
  int lastArchivedSeq = 0;
  int lastAckedSeq = 0;
  int pageSize = 500;
  List<MqttNativeMessage> buffer = [];

  void emitState(MqttNativeStateUpdate update) => _states.add(update);
  void emitMessage(MqttNativeMessage msg) => _messages.add(msg);

  @override
  bool get isSupported => true;

  @override
  bool get supportsNativeTransport => true;

  @override
  Stream<MqttBackgroundEvent> get events => const Stream.empty();

  @override
  Stream<MqttNativeStateUpdate> get nativeStates => _states.stream;

  @override
  Stream<MqttNativeMessage> get nativeMessages => _messages.stream;

  @override
  Future<MqttNativeSnapshot?> connectNative(
    MqttNativeConnectRequest request,
  ) async {
    connectCalls++;
    return MqttNativeSnapshot(
      status: const MqttBackgroundStatus(
        supported: true,
        running: true,
        ignoringBatteryOptimizations: true,
        notificationsGranted: true,
        manufacturer: 'Xiaomi',
        nativeTransport: true,
      ),
      sessionId: 1,
      connection: 'connecting',
      configMap: request.toMap(),
    );
  }

  @override
  Future<void> disconnectNative() async {
    disconnectCalls++;
  }

  @override
  Future<MqttNativeSnapshot?> getNativeSnapshot() async => MqttNativeSnapshot(
    status: const MqttBackgroundStatus(
      supported: true,
      running: true,
      ignoringBatteryOptimizations: true,
      notificationsGranted: true,
      manufacturer: 'Xiaomi',
      nativeTransport: true,
    ),
    sessionId: 1,
    connection: buffer.isEmpty ? 'disconnected' : 'connected',
    lastSeq: buffer.isEmpty ? 0 : buffer.last.seq,
    lastArchivedSeq: lastArchivedSeq,
    configMap: const {
      'host': 'broker.example',
      'port': 1883,
      'topic': 'app',
      'username': '',
      'password': '',
      'tls': false,
    },
  );

  @override
  Future<MqttNativeDrainResult?> drainNativeMessages({
    required int sinceSeq,
    int limit = 500,
  }) async {
    final effLimit = pageSize < limit ? pageSize : limit;
    final remaining = buffer.where((m) => m.seq > sinceSeq).toList();
    final page = remaining.take(effLimit).toList();
    return MqttNativeDrainResult(
      sessionId: 1,
      messages: page,
      lastSeq: page.isEmpty ? sinceSeq : page.last.seq,
      hasMore: remaining.length > page.length,
    );
  }

  @override
  Future<void> ackNativeArchivedSeq({
    required int sessionId,
    required int seq,
  }) async {
    if (seq > lastAckedSeq) lastAckedSeq = seq;
    if (seq > lastArchivedSeq) lastArchivedSeq = seq;
  }

  @override
  Future<void> pokeNativeWatchdog() async {
    pokeCalls++;
  }

  @override
  Future<MqttBackgroundStatus> start({
    required String title,
    required String text,
  }) async => const MqttBackgroundStatus(supported: true, running: true);

  @override
  Future<void> update({required String title, required String text}) async {}

  @override
  Future<void> stop() async {}

  @override
  Future<MqttBackgroundStatus> refreshStatus() async =>
      const MqttBackgroundStatus(supported: true, running: true);

  @override
  Future<void> requestIgnoreBatteryOptimizations() async {}

  @override
  Future<void> openNotificationSettings() async {}

  @override
  void dispose() {
    unawaited(_states.close());
    unawaited(_messages.close());
  }
}

class _FakeBackgroundGuard extends MqttBackgroundGuard {
  final _events = StreamController<MqttBackgroundEvent>.broadcast(sync: true);
  int startCalls = 0;
  int stopCalls = 0;
  final updates = <(String, String)>[];

  void emit(MqttBackgroundEvent event) => _events.add(event);

  @override
  bool get isSupported => true;

  @override
  Stream<MqttBackgroundEvent> get events => _events.stream;

  @override
  Future<MqttBackgroundStatus> start({
    required String title,
    required String text,
  }) async {
    startCalls++;
    return const MqttBackgroundStatus(
      supported: true,
      running: true,
      ignoringBatteryOptimizations: true,
      notificationsGranted: true,
    );
  }

  @override
  Future<void> update({required String title, required String text}) async {
    updates.add((title, text));
  }

  @override
  Future<void> stop() async {
    stopCalls++;
  }

  @override
  Future<MqttBackgroundStatus> refreshStatus() async =>
      const MqttBackgroundStatus(
        supported: true,
        running: false,
        ignoringBatteryOptimizations: true,
        notificationsGranted: true,
      );

  @override
  Future<void> requestIgnoreBatteryOptimizations() async {}

  @override
  Future<void> openNotificationSettings() async {}

  @override
  void dispose() {
    unawaited(_events.close());
  }
}

/// Minimal local MQTT 3.1.1 broker: exercises the actual client socket/protocol.
class _TestBroker {
  _TestBroker(
    this.server,
    this.rejectSubscription,
    this.connAckDelay,
    this.respondToPing,
    this.sendSubAck,
  ) {
    server.listen((socket) {
      final connectionIndex = ++connectionCount;
      sockets.add(socket);
      final buffer = <int>[];
      void safeAdd(List<int> bytes) {
        try {
          socket.add(bytes);
        } catch (_) {}
      }

      socket.listen((data) {
        buffer.addAll(data);
        while (buffer.length >= 2) {
          var remaining = 0, multiplier = 1, offset = 1;
          int digit;
          do {
            if (offset >= buffer.length) return;
            digit = buffer[offset++];
            remaining += (digit & 127) * multiplier;
            multiplier *= 128;
          } while (digit & 128 != 0);
          if (buffer.length < offset + remaining) return;
          final type = buffer[0] >> 4;
          final body = buffer.sublist(offset, offset + remaining);
          buffer.removeRange(0, offset + remaining);
          if (type == 1) {
            if (connAckDelay > Duration.zero) {
              Timer(connAckDelay, () => safeAdd([0x20, 2, 0, 0]));
            } else {
              safeAdd([0x20, 2, 0, 0]);
            }
          }
          if (type == 8) {
            final length = body[2] * 256 + body[3];
            topics.add(utf8.decode(body.sublist(4, 4 + length)));
            if (sendSubAck(connectionIndex)) {
              safeAdd([
                0x90,
                3,
                body[0],
                body[1],
                rejectSubscription ? 0x80 : 0,
              ]);
            }
          }
          if (type == 12 && respondToPing(connectionIndex)) {
            safeAdd([0xD0, 0]);
          }
          if (type == 14) socket.destroy();
        }
      }, onError: (_) {});
    });
  }
  final ServerSocket server;
  final bool rejectSubscription;
  final Duration connAckDelay;
  final bool Function(int connectionIndex) respondToPing;
  final bool Function(int connectionIndex) sendSubAck;
  final sockets = <Socket>[];
  final topics = <String>[];
  int connectionCount = 0;
  int get port => server.port;
  static Future<_TestBroker> start({
    bool rejectSubscription = false,
    Duration connAckDelay = Duration.zero,
    bool Function(int connectionIndex)? respondToPing,
    bool Function(int connectionIndex)? sendSubAck,
  }) async => _TestBroker(
    await ServerSocket.bind(InternetAddress.loopbackIPv4, 0),
    rejectSubscription,
    connAckDelay,
    respondToPing ?? (_) => true,
    sendSubAck ?? (_) => true,
  );
  void publish(String payload) {
    final body = [0, 3, ...utf8.encode('app'), ...utf8.encode(payload)];
    var length = body.length;
    final header = <int>[0x30];
    do {
      var digit = length % 128;
      length ~/= 128;
      if (length > 0) digit |= 128;
      header.add(digit);
    } while (length > 0);
    sockets.last.add([...header, ...body]);
  }

  Future<void> close() async {
    for (final socket in sockets) {
      socket.destroy();
    }
    await server.close();
  }
}
