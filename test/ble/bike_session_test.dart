import 'dart:async';

import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:superduper/src/ble/bike_protocol.dart';
import 'package:superduper/src/ble/bike_session.dart';
import 'package:superduper/src/ble/bike_transport.dart';
import 'package:superduper/src/diagnostics/debug_log.dart';
import 'package:superduper/src/domain/bike.dart';

import '../support/fake_bike_transport.dart';
import '../support/recording_debug_log.dart';

void main() {
  late FakeBikeConnection connection;
  late BikeSession session;

  BikeSession createSession({
    BikeControlPatch setOnConnect = const BikeControlPatch(),
    BikeProtocolVersion protocol = BikeProtocolVersion.v1,
    List<int> authenticationKey = BikeProtocol.defaultAuthenticationKey,
    VersionsRead? onVersionsRead,
    OdometerRead? onOdometerRead,
    ManualConnectionPauseChanged? onManualConnectionPauseChanged,
    List<Duration> reconnectDelays = const [],
    bool readDiagnosticsOnConnect = true,
    Duration? pollInterval,
    BikeProtocolDefinition? connectedProtocol,
    bool streetLegalOnQuickRestart = false,
    int streetLegalStockMode = 0,
    Duration counterSampleTimeout = const Duration(seconds: 3),
    Duration startupRevertWindow = const Duration(seconds: 3),
    DateTime Function()? clock,
    DebugLog debugLog = const NoopDebugLog(),
  }) {
    return BikeSession(
      connection: connection,
      setOnConnect: setOnConnect,
      protocol: protocol,
      authenticationKey: authenticationKey,
      onVersionsRead: onVersionsRead,
      onOdometerRead: onOdometerRead,
      onManualConnectionPauseChanged: onManualConnectionPauseChanged,
      readDiagnosticsOnConnect: readDiagnosticsOnConnect,
      pollInterval: pollInterval,
      reconnectDelays: reconnectDelays,
      connectedProtocol: connectedProtocol,
      streetLegalOnQuickRestart: streetLegalOnQuickRestart,
      streetLegalStockMode: streetLegalStockMode,
      counterSampleTimeout: counterSampleTimeout,
      startupRevertWindow: startupRevertWindow,
      clock: clock,
      debugLog: debugLog,
    );
  }

  setUp(() {
    connection = FakeBikeConnection(deviceId: 'bike');
  });

  tearDown(() async {
    await session.dispose();
  });

  test('the log never holds the authentication key or the response', () async {
    final log = RecordingDebugLog();
    connection.readFrames.add([0, 0, 2, 0, 1, 3]);
    session = createSession(debugLog: log);

    await session.connect();

    final text = log.entries.map((e) => e.message).join('\n');
    final response = connection.writes
        .firstWhere(
          (w) => w.characteristicUuid == BikeGatt.authenticationResponse,
        )
        .value;
    for (final bytes in [BikeProtocol.defaultAuthenticationKey, response]) {
      final hex = [for (final b in bytes) b.toRadixString(16).padLeft(2, '0')];
      expect(text, isNot(contains(bytes.toString())));
      expect(text, isNot(contains(hex.join())));
      expect(text, isNot(contains(hex.join(' '))));
      expect(text, isNot(contains(hex.join(':'))));
    }
    expect(log.has('auth', 'state bytes=[1]'), isTrue);
  });

  test(
    'connects, discovers, reads, and becomes ready without settings',
    () async {
      connection.readFrames.add([0, 0, 2, 0, 1, 3]);
      session = createSession();

      await session.connect();

      expect(connection.connectCalls, 1);
      expect(connection.discoveryCalls, 1);
      expect(session.state.value, isA<SessionReady>());
      expect(
        session.observed.value,
        const BikeConfiguration(light: true, mode: 3, assist: 2),
      );
      expect(connection.authenticated, isTrue);
      expect(connection.notificationsEnabled, isTrue);
      final selectorWrites = connection.writes
          .where(
            (write) => write.characteristicUuid == BikeGatt.registerSelector,
          )
          .toList();
      expect(selectorWrites.map((write) => write.value), [
        BikeGatt.displayVersionSelector,
        BikeGatt.v1StateSelector,
        BikeGatt.v1OdometerSelector,
        BikeGatt.displayVersionSelector,
        BikeGatt.componentVersionsSelector,
        BikeGatt.rideDataSelector,
      ]);
      expect(session.odometerMeters.value, connection.odometerMeters);
      final authenticationWrite = connection.writes.singleWhere(
        (write) => write.characteristicUuid == BikeGatt.authenticationResponse,
      );
      expect(
        authenticationWrite.value,
        BikeProtocol.authenticationResponse(
          challenge: connection.authenticationChallenge,
          key: BikeProtocol.defaultAuthenticationKey,
        ),
      );
      expect(_configurationWrites(connection).single.value, [
        0,
        0xd1,
        1,
        2,
        3,
        1,
        0,
        0,
        0,
        0,
      ]);
    },
  );

  test('V1 publishes its read before writing it back', () async {
    connection.readFrames.add([3, 0, 2, 0, 1, 3]);
    connection.configurationWriteGate = Completer<void>();
    session = createSession(readDiagnosticsOnConnect: false);

    final connect = session.connect();
    await _waitUntil(() => connection.configurationWriteStarts == 1);

    expect(
      session.observed.value,
      const BikeConfiguration(light: true, mode: 3, assist: 2),
    );
    connection.configurationWriteGate!.complete();
    await connect;

    expect(_configurationWrites(connection).single.value, [
      0,
      0xd1,
      1,
      2,
      3,
      1,
      0,
      0,
      0,
      0,
    ]);
  });

  test('V2 publishes its read before writing it back', () async {
    connection.readFrames.addAll([
      [0, 0xd0, 2, 0, 1, 0, 0, 0, 0, 0],
      [0, 0xd9, 0, 0, 0, 3, 0, 0, 0, 0],
    ]);
    connection.configurationWriteGate = Completer<void>();
    session = createSession(
      protocol: BikeProtocolVersion.v2,
      readDiagnosticsOnConnect: false,
    );

    final connect = session.connect();
    await _waitUntil(() => connection.configurationWriteStarts == 1);

    expect(
      session.observed.value,
      const BikeConfiguration(light: true, mode: 3, assist: 2),
    );
    connection.configurationWriteGate!.complete();
    await connect;

    expect(_configurationWrites(connection).single.value, [
      0,
      0xc1,
      1,
      2,
      3,
      1,
      0,
      0,
      0,
      0,
    ]);
  });

  test('session orchestration can use a connected protocol object', () async {
    const configuration = BikeConfiguration(light: false, mode: 2, assist: 3);
    final protocol = _FakeConnectedProtocol(configuration);
    session = createSession(
      readDiagnosticsOnConnect: false,
      connectedProtocol: protocol,
    );

    await session.connect();

    expect(session.observed.value, configuration);
    expect(session.state.value, isA<SessionReady>());
    expect(protocol.configurationReads, 1);
    expect(protocol.configurationWrites, [configuration]);
    expect(
      connection.writes.where(
        (write) => write.characteristicUuid == BikeGatt.registerSelector,
      ),
      isEmpty,
    );
  });

  test('a refused ride-data request does not fail the connect', () async {
    const configuration = BikeConfiguration(light: false, mode: 2, assist: 3);
    final protocol = _FakeConnectedProtocol(configuration)
      ..rideDataError = StateError('The bike refused ride data.');
    session = createSession(
      readDiagnosticsOnConnect: false,
      connectedProtocol: protocol,
    );

    await session.connect();

    expect(protocol.rideDataRequests, 1);
    expect(session.state.value, isA<SessionReady>());
    expect(session.observed.value, configuration);
  });

  test('invalidates a same-ID history result before accepting state', () async {
    connection
      ..selectedHistoryId = List<int>.from(BikeGatt.v1StateSelector)
      ..delayHistorySelectionUntilRead = true
      ..readFrames.addAll([
        [0, 0, 2, 0, 1, 3],
        [0, 0, 2, 0, 0, 3],
      ]);
    session = createSession(readDiagnosticsOnConnect: false);

    await session.connect();

    expect(session.observed.value?.light, isFalse);
  });

  test(
    'invalidates a same-ID V2 control result before accepting state',
    () async {
      connection
        ..selectedHistoryId = List<int>.from(BikeGatt.v2ControlSelector)
        ..delayHistorySelectionUntilRead = true
        ..readFrames.addAll([
          [0, 0xd0, 2, 0, 1, 0, 0, 0, 0, 0],
          [0, 0xd0, 2, 0, 0, 0, 0, 0, 0, 0],
          [0, 0xd9, 0, 0, 0, 3, 0, 0, 0, 0],
        ]);
      session = createSession(
        protocol: BikeProtocolVersion.v2,
        readDiagnosticsOnConnect: false,
      );

      await session.connect();

      expect(session.observed.value?.light, isFalse);
      expect(session.observed.value?.mode, 3);
    },
  );

  test('continues when the optional cache-barrier record is absent', () async {
    connection
      ..displayVersionFrame = [0xaa, 0xaa, 0, 0, 0, 0, 0, 0, 0, 0]
      ..readFrames.add([0, 0, 2, 0, 1, 3]);
    session = createSession(readDiagnosticsOnConnect: false);

    await session.connect();

    expect(session.state.value, isA<SessionReady>());
    expect(session.observed.value?.light, isTrue);
  });

  test('does not add a barrier between different V2 selectors', () async {
    connection.readFrames.addAll([
      [0, 0xd0, 2, 0, 1, 0, 0, 0, 0, 0],
      [0, 0xd9, 0, 0, 0, 3, 0, 0, 0, 0],
      [0, 0xd0, 2, 0, 1, 0, 0, 0, 0, 0],
      [0, 0xd9, 0, 0, 0, 2, 0, 0, 0, 0],
    ]);
    session = createSession(
      protocol: BikeProtocolVersion.v2,
      readDiagnosticsOnConnect: false,
    );
    await session.connect();
    final initialBarriers = connection.writes
        .where(
          (write) =>
              write.characteristicUuid == BikeGatt.registerSelector &&
              _sameBytes(write.value, BikeGatt.displayVersionSelector),
        )
        .length;

    await session.setMode(2);

    final barriers = connection.writes.where(
      (write) =>
          write.characteristicUuid == BikeGatt.registerSelector &&
          _sameBytes(write.value, BikeGatt.displayVersionSelector),
    );
    expect(initialBarriers, 1);
    expect(barriers, hasLength(1));
  });

  test('a retained wrong history record fails the session', () async {
    connection.readFrames.add([0xaa, 0xaa, 0, 0, 0, 0, 0, 0, 0, 0]);
    session = createSession(readDiagnosticsOnConnect: false);

    await session.connect();

    expect(
      session.state.value,
      isA<SessionFailed>().having(
        (state) => state.failure.message,
        'failure message',
        contains('invalid data'),
      ),
    );
  });

  test('invalidates observed configuration when the connection ends', () async {
    connection.readFrames.add([0, 0, 2, 0, 1, 3]);
    session = createSession(readDiagnosticsOnConnect: false);
    await session.connect();

    await session.pauseForBackground();

    expect(session.observed.value, isNull);
  });

  test('pushes matching Set on connect settings on every connection', () async {
    connection.readFrames.addAll([
      [0, 0, 4, 0, 1, 3],
      [0, 0, 4, 0, 1, 3],
      [0, 0, 4, 0, 1, 3],
      [0, 0, 4, 0, 1, 3],
    ]);
    session = createSession(
      setOnConnect: const BikeControlPatch(light: true, assist: 4),
    );

    await session.connect();
    await session.pauseForBackground();
    await session.resumeFromBackground();

    final configurationWrites = _configurationWrites(connection);
    expect(configurationWrites, hasLength(4));
    expect(configurationWrites.map((write) => write.value), [
      [0, 0xd1, 1, 4, 3, 1, 0, 0, 0, 0],
      [0, 0xd1, 1, 4, 3, 1, 0, 0, 0, 0],
      [0, 0xd1, 1, 4, 3, 1, 0, 0, 0, 0],
      [0, 0xd1, 1, 4, 3, 1, 0, 0, 0, 0],
    ]);
    expect(session.state.value, isA<SessionReady>());
  });

  test('writes back the read before writing the startup target', () async {
    connection.readFrames.add([3, 0, 1, 0, 0, 0]);
    session = createSession(
      setOnConnect: const BikeControlPatch(mode: 3),
      readDiagnosticsOnConnect: false,
    );

    await session.connect();

    final writes = _configurationWrites(connection)
        .map((write) => write.value)
        .toList();
    expect(writes, hasLength(2));
    expect(writes.first, [0, 0xd1, 0, 1, 0, 1, 0, 0, 0, 0]);
    expect(writes.last, [0, 0xd1, 0, 1, 3, 1, 0, 0, 0, 0]);
  });

  test(
    'a startup write preserves controls that are not in the intent',
    () async {
      connection.readFrames.addAll([
        [3, 0, 2, 0, 1, 2],
        [3, 0, 2, 0, 1, 3],
      ]);
      session = createSession(
        setOnConnect: const BikeControlPatch(mode: 3),
        readDiagnosticsOnConnect: false,
      );

      await session.connect();

      final writes = _configurationWrites(connection);
      expect(writes, hasLength(2));
      final write = writes.last;
      expect(write.value[2], 1);
      expect(session.observed.value?.light, isTrue);
      expect(
        session.state.value,
        isA<SessionReady>().having(
          (state) => state.configuration.light,
          'configuration.light',
          isTrue,
        ),
      );
    },
  );

  test(
    'a V2 startup write preserves controls that are not in the intent',
    () async {
      connection.readFrames.addAll([
        [0, 0xd0, 0, 0, 1, 0, 0, 0, 0, 0],
        [0, 0xd9, 0, 0, 0, 2, 0, 0, 0, 0],
        [0, 0xd0, 0, 0, 1, 0, 0, 0, 0, 0],
        [0, 0xd9, 0, 0, 0, 3, 0, 0, 0, 0],
      ]);
      session = createSession(
        protocol: BikeProtocolVersion.v2,
        setOnConnect: const BikeControlPatch(mode: 3),
        readDiagnosticsOnConnect: false,
      );

      await session.connect();

      final writes = _configurationWrites(connection);
      expect(writes, hasLength(2));
      final write = writes.last;
      expect(write.value[2], 1);
      expect(session.observed.value?.light, isTrue);
    },
  );

  test(
    'rejects an invalid authentication response before reading state',
    () async {
      connection.authenticationKey = List<int>.filled(20, 0);
      session = createSession();

      await session.connect();

      expect(
        session.state.value,
        isA<SessionFailed>().having(
          (state) => state.failure,
          'failure',
          isA<BikeAuthenticationFailed>(),
        ),
      );
      expect(connection.authenticated, isFalse);
      expect(connection.notificationsEnabled, isFalse);
      expect(
        connection.reads.where(
          (read) => read.characteristicUuid == BikeGatt.stateRegister,
        ),
        isEmpty,
      );
    },
  );

  test('retries a transport failure during authentication', () async {
    connection
      ..firmwareRevision = null
      ..readErrors[BikeGatt.authenticationChallenge] =
          const BikeConnectionFailure('Read', 'The link was lost.');
    session = createSession(reconnectDelays: const [Duration(hours: 1)]);

    await session.connect();

    expect(session.state.value, isA<SessionReconnecting>());
  });

  test('firmware revision is metadata and does not affect protocol', () async {
    connection
      ..firmwareRevision = '260101'
      ..softwareRevision = '260101'
      ..readFrames.add([0, 0, 2, 0, 1, 3]);
    session = createSession();

    await session.connect();

    expect(session.state.value, isA<SessionReady>());
    expect(session.protocolVersion, BikeProtocolVersion.v1);
    expect(session.versions.value?.firmwareRevision, '260101');
  });

  test('reads every bike version on each successful connection', () async {
    connection.readFrames.addAll([
      [0, 0, 2, 0, 1, 3],
      [0, 0, 2, 0, 1, 3],
    ]);
    final snapshots = <BikeVersionInfo>[];
    session = createSession(
      onVersionsRead: (versions) async {
        snapshots.add(versions);
      },
    );

    await session.connect();
    await session.pauseForBackground();
    await session.resumeFromBackground();

    const expected = BikeVersionInfo(
      hardwareRevision: 'v3.2.0',
      firmwareRevision: '221122',
      softwareRevision: '221122',
      stmFirmwareVersion: 0x010203,
      controllerVariant: 0x0196,
      bootloaderHandoff: 8,
      motorControllerVersion: 0x12345678,
      bmsVersion: 0xabcdef01,
    );
    expect(snapshots, [expected, expected]);
    expect(session.versions.value, expected);
    expect(
      connection.writes.where(
        (write) =>
            write.characteristicUuid == BikeGatt.registerSelector &&
            write.value[0] == 0xfc,
      ),
      hasLength(4),
    );
  });

  test(
    'reads the V1 odometer at 100-meter resolution on every connection',
    () async {
      connection
        ..odometerMeters = 12345678
        ..readFrames.addAll([
          [0, 0, 2, 0, 1, 3],
          [0, 0, 2, 0, 1, 3],
        ]);
      final readings = <int>[];
      session = createSession(
        onOdometerRead: (meters) async => readings.add(meters),
      );

      await session.connect();
      await session.pauseForBackground();
      await session.resumeFromBackground();

      expect(readings, [12345600, 12345600]);
      expect(session.odometerMeters.value, 12345600);
      expect(
        connection.writes.where(
          (write) =>
              write.characteristicUuid == BikeGatt.registerSelector &&
              write.value[0] == 0x02 &&
              write.value[1] == 0x02,
        ),
        hasLength(2),
      );
    },
  );

  test('reuses the V2 control record as its odometer reading', () async {
    connection.readFrames.addAll([
      [0, 0xd0, 1, 0, 0, 0, 0x40, 0xe2, 0x01, 0],
      [0, 0xd9, 0, 0, 0, 2, 0, 0, 0, 0],
    ]);
    final readings = <int>[];
    session = createSession(
      protocol: BikeProtocolVersion.v2,
      onOdometerRead: (meters) async => readings.add(meters),
    );

    await session.connect();

    expect(readings, [123456]);
    expect(session.odometerMeters.value, 123456);
    expect(
      connection.writes.where(
        (write) =>
            write.characteristicUuid == BikeGatt.registerSelector &&
            write.value[0] == 0 &&
            write.value[1] == 0xd0,
      ),
      hasLength(1),
    );
  });

  test('a version cache failure does not prevent ride readiness', () async {
    connection.readFrames.add([0, 0, 2, 0, 1, 3]);
    session = createSession(
      onVersionsRead: (_) async {
        throw StateError('database unavailable');
      },
    );

    await session.connect();

    expect(session.state.value, isA<SessionReady>());
    expect(session.versions.value, isNotNull);
  });

  test('advertised-name protocol wins over firmware metadata', () async {
    connection
      ..firmwareRevision = '221122'
      ..readFrames.addAll([
        [0, 0xd0, 1, 0, 0, 0, 0, 0, 0, 0],
        [0, 0xd9, 0, 0, 0, 2, 0, 0, 0, 0],
      ]);
    session = createSession(protocol: BikeProtocolVersion.v2);

    await session.connect();

    expect(session.state.value, isA<SessionReady>());
    expect(session.protocolVersion, BikeProtocolVersion.v2);
    expect(connection.authenticated, isTrue);
  });

  test(
    'advertised-name protocol works without revision characteristics',
    () async {
      connection
        ..firmwareRevision = null
        ..readFrames.add([3, 0, 2, 0, 1, 3, 0, 0, 0, 0]);
      session = createSession();

      await session.connect();

      expect(session.protocolVersion, BikeProtocolVersion.v1);
      expect(session.state.value, isA<SessionReady>());
      expect(session.versions.value, isNull);
    },
  );

  test('ignores the connection stream initial disconnected snapshot', () async {
    connection.emitInitialDisconnectedState = true;
    connection.readFrames.add([0, 0, 2, 0, 1, 3]);
    session = createSession();

    await session.connect();
    await Future<void>.delayed(Duration.zero);

    expect(session.state.value, isA<SessionReady>());
    expect(connection.connectCalls, 1);
    expect(connection.discoveryCalls, 1);
  });

  test('keeps reconnecting until a powered-off bike returns', () async {
    connection.readFrames.addAll([
      [0, 0, 2, 0, 1, 3],
      [0, 0, 2, 0, 1, 3],
    ]);
    session = createSession(
      reconnectDelays: const [Duration(milliseconds: 20)],
    );
    await session.connect();

    connection
      ..connectError = StateError('bike is off')
      ..emitState(BikeConnectionState.disconnected);
    await _waitUntil(() => connection.connectCalls == 2);
    connection.connectError = null;

    await _waitUntil(() => session.state.value is SessionReady);
    expect(connection.connectCalls, 3);
    expect(session.observed.value?.mode, 3);
  });

  group('long reconnect', () {
    /// A session with the default delays. The bike is off after the first
    /// connection, so each attempt fails. Returns the states it passed.
    List<BikeSessionState> dropAndFail(FakeAsync async, RecordingDebugLog log) {
      connection.readFrames.add([0, 0, 0, 0, 0, 0]);
      session = BikeSession(
        connection: connection,
        setOnConnect: const BikeControlPatch(),
        protocol: BikeProtocolVersion.v1,
        readDiagnosticsOnConnect: false,
        clock: () => async.getClock(DateTime(2026)).now(),
        debugLog: log,
      );
      unawaited(session.connect());
      async.flushMicrotasks();
      final states = <BikeSessionState>[];
      session.state.subscribe(states.add);
      connection
        ..connectError = StateError('bike is off')
        ..emitState(BikeConnectionState.disconnected);
      async.flushMicrotasks();
      return states;
    }

    void elapse(FakeAsync async, Duration total) {
      for (var i = 0; i < total.inSeconds; i++) {
        async.elapse(const Duration(seconds: 1));
      }
    }

    test('the default delays are 2, 5, 10, 20 and 30 seconds', () {
      fakeAsync((async) {
        final states = dropAndFail(async, RecordingDebugLog());

        elapse(async, const Duration(seconds: 160));

        final delays = [
          for (final state in states)
            if (state is SessionReconnecting) state.retryAfter.inSeconds,
        ];
        expect(delays.take(8), [2, 5, 10, 20, 30, 30, 30, 30]);
        unawaited(session.dispose());
        async.flushMicrotasks();
      });
    });

    test('from attempt 11 the log has one summary each 5 minutes', () {
      fakeAsync((async) {
        final log = RecordingDebugLog();
        dropAndFail(async, log);

        elapse(async, const Duration(minutes: 22));

        List<String> link(Pattern pattern) => [
          for (final message in log.messages('link'))
            if (message.contains(pattern)) message,
        ];
        expect(link('reconnect attempt='), hasLength(10));
        expect(link('reconnect timer fired'), hasLength(10));
        expect(link('connect failed'), hasLength(10));
        expect(link(RegExp(r'Reconnecting.* -> Connecting$')), hasLength(10));
        final summaries = link('reconnect continues: ');
        expect(summaries.length, inInclusiveRange(4, 5));
        expect(summaries.first, contains('attempt=11 delay=30000ms'));
        expect(summaries.first, contains('last failure='));
        unawaited(session.dispose());
        async.flushMicrotasks();
      });
    });

    test('a connect after attempt 10 logs the number of attempts', () {
      fakeAsync((async) {
        final log = RecordingDebugLog();
        dropAndFail(async, log);
        elapse(async, const Duration(minutes: 6));
        connection
          ..connectError = null
          ..readFrames.add([0, 0, 0, 0, 0, 0]);

        elapse(async, const Duration(seconds: 31));

        expect(session.state.value, isA<SessionReady>());
        expect(
          log.has('link', RegExp(r'reconnected after \d+ attempts')),
          isTrue,
        );
        unawaited(session.dispose());
        async.flushMicrotasks();
      });
    });

    group('background connect', () {
      List<BikeSessionState> waiting(FakeAsync async, RecordingDebugLog log) {
        connection.supportsBackgroundConnect = true;
        final states = dropAndFail(async, log);
        elapse(async, const Duration(seconds: 160));
        return states;
      }

      List<String> linkLines(RecordingDebugLog log, Pattern pattern) => [
        for (final message in log.messages('link'))
          if (message.contains(pattern)) message,
      ];

      test('after the quick retries the session waits for a background '
          'connect', () {
        fakeAsync((async) {
          final log = RecordingDebugLog();
          final states = waiting(async, log);
          final directAttempts = connection.connectCalls;

          elapse(async, const Duration(minutes: 2));

          expect(connection.backgroundConnectCalls, 1);
          expect(connection.connectCalls, directAttempts);
          final last = session.state.value as SessionReconnecting;
          expect(last.waitsForBike, isTrue);
          expect(last.retryAfter, const Duration(minutes: 5));
          final delays = [
            for (final state in states)
              if (state is SessionReconnecting) state.retryAfter.inSeconds,
          ];
          expect(delays, [2, 5, 10, 20, 300]);
          expect(
            log.has('link', 'background connect requested: attempt=5'),
            isTrue,
          );
          unawaited(session.dispose());
          async.flushMicrotasks();
        });
      });

      test('a platform connect during the wait connects the session', () {
        fakeAsync((async) {
          final log = RecordingDebugLog();
          waiting(async, log);

          connection
            ..connectError = null
            ..readFrames.add([0, 0, 0, 0, 0, 0])
            ..emitState(BikeConnectionState.connected);
          elapse(async, const Duration(seconds: 5));

          expect(session.state.value, isA<SessionReady>());
          expect(
            log.has('link', 'background connect: the platform connected'),
            isTrue,
          );
          unawaited(session.dispose());
          async.flushMicrotasks();
        });
      });

      test('the wait requests the background connect again each 5 minutes', () {
        fakeAsync((async) {
          final log = RecordingDebugLog();
          waiting(async, log);
          final failuresBefore = linkLines(log, 'connect failed').length;

          elapse(async, const Duration(minutes: 10));

          expect(connection.backgroundConnectCalls, 3);
          expect(
            linkLines(log, RegExp(r'background connect re-armed: attempt=\d+')),
            hasLength(2),
          );
          expect(linkLines(log, 'connect failed'), hasLength(failuresBefore));
          unawaited(session.dispose());
          async.flushMicrotasks();
        });
      });

      test('reconnectNow during the wait does nothing', () {
        fakeAsync((async) {
          final log = RecordingDebugLog();
          waiting(async, log);
          final directAttempts = connection.connectCalls;

          session.reconnectNow('test');
          async.flushMicrotasks();

          expect(connection.connectCalls, directAttempts);
          expect(
            log.has('link', 'reconnect now ignored: background connect waits'),
            isTrue,
          );
          unawaited(session.dispose());
          async.flushMicrotasks();
        });
      });

      test('a pause during the wait ends it', () {
        fakeAsync((async) {
          waiting(async, RecordingDebugLog());
          final disconnects = connection.disconnectCalls;

          unawaited(session.pauseForBackground());
          async.flushMicrotasks();
          elapse(async, const Duration(minutes: 10));

          expect(connection.disconnectCalls, disconnects + 1);
          expect(connection.backgroundConnectCalls, 1);
          unawaited(session.dispose());
          async.flushMicrotasks();
        });
      });

      test('a failed background request is logged and the re-arm runs', () {
        fakeAsync((async) {
          final log = RecordingDebugLog();
          connection.backgroundConnectError = StateError('no scanner');
          waiting(async, log);

          elapse(async, const Duration(minutes: 5, seconds: 30));

          expect(connection.backgroundConnectCalls, 2);
          expect(linkLines(log, 'background connect failed'), hasLength(2));
          unawaited(session.dispose());
          async.flushMicrotasks();
        });
      });

      test('a dispose during the wait ends it', () {
        fakeAsync((async) {
          waiting(async, RecordingDebugLog());
          final disconnects = connection.disconnectCalls;

          unawaited(session.dispose());
          async.flushMicrotasks();
          elapse(async, const Duration(minutes: 10));

          expect(connection.disconnectCalls, greaterThan(disconnects));
          expect(connection.backgroundConnectCalls, 1);
        });
      });

      test('the background lines come after attempt 11 too', () {
        fakeAsync((async) {
          final log = RecordingDebugLog();
          waiting(async, log);

          elapse(async, const Duration(minutes: 40));

          expect(
            linkLines(
              log,
              RegExp('background connect re-armed: attempt=1[2-9]'),
            ),
            isNotEmpty,
          );
          expect(linkLines(log, 'background connect re-armed'), hasLength(8));
          unawaited(session.dispose());
          async.flushMicrotasks();
        });
      });

      test('a failed connect flow on a live platform link ends the link '
          'first', () {
        fakeAsync((async) {
          final log = RecordingDebugLog();
          waiting(async, log);
          final lossesBefore = linkLines(log, 'unexpected loss').length;
          final meterBefore = log.messages('meter').length;
          final disconnects = connection.disconnectCalls;
          connection
            ..connectError = null
            ..discoveryError = StateError('no services')
            ..readFrames.add([0, 0, 0, 0, 0, 0])
            ..emitState(BikeConnectionState.connected);

          elapse(async, const Duration(seconds: 5));

          expect(session.state.value, isA<SessionReconnecting>());
          expect(
            (session.state.value as SessionReconnecting).waitsForBike,
            isTrue,
          );
          expect(connection.disconnectCalls, disconnects + 1);
          expect(connection.backgroundConnectCalls, 2);
          expect(linkLines(log, 'unexpected loss'), hasLength(lossesBefore));
          expect(log.messages('meter'), hasLength(meterBefore));
          elapse(async, const Duration(minutes: 5, seconds: 5));
          expect(connection.backgroundConnectCalls, 3);
          unawaited(session.dispose());
          async.flushMicrotasks();
        });
      });

      test('the link of a background connect ends the platform request at the '
          'next loss', () {
        fakeAsync((async) {
          final log = RecordingDebugLog();
          waiting(async, log);
          connection
            ..connectError = null
            ..readFrames.add([0, 0, 0, 0, 0, 0])
            ..emitState(BikeConnectionState.connected);
          elapse(async, const Duration(seconds: 5));
          expect(session.state.value, isA<SessionReady>());
          final disconnects = connection.disconnectCalls;
          final directConnects = connection.connectCalls;

          connection.emitState(BikeConnectionState.disconnected);
          async.flushMicrotasks();

          expect(connection.disconnectCalls, disconnects + 1);
          expect(connection.connectCalls, directConnects);
          expect(
            log.has('link', 'background connect ended: link lost'),
            isTrue,
          );
          elapse(async, const Duration(seconds: 3));
          expect(connection.connectCalls, directConnects + 1);
          unawaited(session.dispose());
          async.flushMicrotasks();
        });
      });

      test('a request that returns after a pause cancels the platform '
          'request', () {
        fakeAsync((async) {
          final log = RecordingDebugLog();
          connection.backgroundConnectGate = Completer<void>();
          waiting(async, log);

          unawaited(session.pauseForBackground());
          async.flushMicrotasks();
          final disconnects = connection.disconnectCalls;
          connection.backgroundConnectGate!.complete();
          async.flushMicrotasks();

          expect(connection.disconnectCalls, disconnects + 1);
          expect(
            log.has('link', 'background connect cancelled: the wait ended'),
            isTrue,
          );
          unawaited(session.dispose());
          async.flushMicrotasks();
        });
      });

      test('a manual disconnect during the wait ends it', () {
        fakeAsync((async) {
          waiting(async, RecordingDebugLog());
          final disconnects = connection.disconnectCalls;

          unawaited(session.disconnect());
          async.flushMicrotasks();
          elapse(async, const Duration(minutes: 10));

          expect(connection.disconnectCalls, disconnects + 1);
          expect(connection.backgroundConnectCalls, 1);
          unawaited(session.dispose());
          async.flushMicrotasks();
        });
      });
    });
  });

  group('reconnectNow', () {
    Future<RecordingDebugLog> dropped({
      Duration delay = const Duration(seconds: 30),
    }) async {
      final log = RecordingDebugLog();
      connection.readFrames.addAll([
        [0, 0, 0, 0, 0, 0],
        [0, 0, 0, 0, 0, 0],
      ]);
      session = createSession(
        readDiagnosticsOnConnect: false,
        reconnectDelays: [delay],
        debugLog: log,
      );
      await session.connect();
      connection.emitState(BikeConnectionState.disconnected);
      await _waitUntil(() => session.state.value is SessionReconnecting);
      return log;
    }

    test('connects at once while a reconnect timer runs', () async {
      final log = await dropped();
      expect(connection.connectCalls, 1);

      session.reconnectNow('test');

      await _waitUntil(() => session.state.value is SessionReady);
      expect(connection.connectCalls, 2);
      expect(log.has('link', 'reconnect now: test'), isTrue);
    });

    test('keeps the attempt counter', () async {
      await dropped();
      connection.connectError = StateError('bike is off');

      session.reconnectNow('test');

      await _waitUntil(
        () =>
            connection.connectCalls == 2 &&
            session.state.value is SessionReconnecting &&
            (session.state.value as SessionReconnecting).attempt == 2,
      );
    });

    test('does nothing after the foreground pause', () async {
      final log = await dropped();

      await session.pauseForBackground();
      session.reconnectNow('paused');
      await Future<void>.delayed(Duration.zero);

      expect(connection.connectCalls, 1);
      expect(log.has('link', 'reconnect now ignored'), isTrue);
    });

    test('does nothing after the manual pause', () async {
      final log = await dropped();

      await session.disconnect();
      session.reconnectNow('manual');
      await Future<void>.delayed(Duration.zero);

      expect(connection.connectCalls, 1);
      expect(log.has('link', 'reconnect now ignored'), isTrue);
    });

    test('does not start a second connect while one is in flight', () async {
      final log = await dropped(delay: const Duration(milliseconds: 10));
      connection.connectGate = Completer<void>();
      await _waitUntil(() => connection.connectCalls == 2);

      session.reconnectNow('in flight');
      await Future<void>.delayed(Duration.zero);

      expect(connection.connectCalls, 2);
      expect(log.has('link', 'reconnect now ignored'), isTrue);
      connection.connectGate!.complete();
    });

    test('does nothing in the other states', () async {
      final log = RecordingDebugLog();
      connection.readFrames.add([0, 0, 0, 0, 0, 0]);
      session = createSession(
        readDiagnosticsOnConnect: false,
        reconnectDelays: const [Duration(seconds: 30)],
        debugLog: log,
      );
      await session.connect();

      session.reconnectNow('ready');
      await session.disconnect();
      session.reconnectNow('paused');
      await Future<void>.delayed(Duration.zero);

      expect(connection.connectCalls, 1);
      expect(log.has('link', 'reconnect now ignored: state=Ready'), isTrue);
      expect(
        log.has('link', 'reconnect now ignored: state=Disconnected'),
        isTrue,
      );
    });
  });

  test(
    'reconnect reads state and an acknowledged control does not reread',
    () async {
      connection.readFrames.addAll([
        [3, 0, 2, 0, 1, 3],
        [3, 0, 2, 0, 1, 3],
      ]);
      session = createSession(
        readDiagnosticsOnConnect: false,
        reconnectDelays: const [Duration.zero],
      );
      await session.connect();
      expect(session.observed.value?.light, isTrue);

      connection.emitState(BikeConnectionState.disconnected);
      await _waitUntil(
        () =>
            connection.connectCalls == 2 && session.state.value is SessionReady,
      );

      expect(session.observed.value?.light, isTrue);
      final readsBeforeWrite = connection.reads
          .where((read) => read.characteristicUuid == BikeGatt.stateRegister)
          .length;

      final written = await session.setLight(false);

      expect(written.light, isFalse);
      expect(session.observed.value?.light, isFalse);
      expect(
        connection.reads.where(
          (read) => read.characteristicUuid == BikeGatt.stateRegister,
        ),
        hasLength(readsBeforeWrite),
      );
      expect(_configurationWrites(connection).last.value[2], 0);
    },
  );

  test('re-arms reconnect after a late platform disconnect event', () async {
    connection.readErrors[BikeGatt.authenticationChallenge] =
        const BikeConnectionFailure('Read', 'The link was lost.');
    session = createSession(
      reconnectDelays: const [Duration(milliseconds: 20)],
    );

    await session.connect();
    expect(session.state.value, isA<SessionReconnecting>());
    expect(connection.connectCalls, 1);

    connection.emitState(BikeConnectionState.disconnected);
    await _waitUntil(() => connection.connectCalls > 1);

    expect(session.state.value, isA<SessionReconnecting>());
  });

  test(
    'retries Set on connect while the controller finishes booting',
    () async {
      connection.readFrames.addAll([
        [0, 0, 2, 0, 1, 3],
        [0, 0, 2, 0, 1, 3],
        [0, 0, 2, 0, 1, 0],
        [0, 0, 2, 0, 1, 0],
        [0, 0, 2, 0, 1, 3],
      ]);
      session = createSession(
        setOnConnect: const BikeControlPatch(light: true, mode: 3, assist: 2),
        reconnectDelays: const [Duration.zero],
      );
      await session.connect();

      connection.emitState(BikeConnectionState.disconnected);
      await _waitUntil(() => connection.connectCalls == 2);
      await _waitUntil(
        () =>
            session.state.value is SessionReady &&
            session.observed.value?.mode == 3,
      );

      expect(_configurationWrites(connection), hasLength(4));
    },
  );

  test(
    'a failed state read reconnects instead of ending the session',
    () async {
      connection.readFrames.addAll([
        [0, 0, 2, 0, 1, 3],
        [0, 0, 2, 0, 1, 3],
      ]);
      session = createSession(
        reconnectDelays: const [Duration(milliseconds: 20)],
      );
      await session.connect();

      connection.readError = StateError('bike stopped responding');
      await expectLater(
        session.synchronize(),
        throwsA(isA<BikeSessionTransportFailure>()),
      );
      expect(session.state.value, isA<SessionReconnecting>());
      connection.readError = null;

      await _waitUntil(() => session.state.value is SessionReady);
      expect(connection.connectCalls, 2);
    },
  );

  test('applies all Set on connect settings in one write', () async {
    connection.readFrames.addAll([
      [0, 0, 0, 0, 0, 0],
      [0, 0, 4, 0, 1, 3],
    ]);
    session = createSession(
      setOnConnect: const BikeControlPatch(light: true, mode: 3, assist: 4),
    );

    await session.connect();

    final configurationWrites = _configurationWrites(connection);
    expect(configurationWrites, hasLength(2));
    expect(configurationWrites.last.value, [0, 0xd1, 1, 4, 3, 1, 0, 0, 0, 0]);
    expect(session.state.value, isA<SessionReady>());
  });

  test('an acknowledged Set on connect write becomes observed', () async {
    connection.readFrames.add([0, 0, 0, 0, 0, 0]);
    session = createSession(setOnConnect: const BikeControlPatch(mode: 3));

    await session.connect();

    expect(session.state.value, isA<SessionReady>());
    expect(session.observed.value?.mode, 3);
    final configurationWrites = _configurationWrites(connection);
    expect(configurationWrites, hasLength(2));
    expect(configurationWrites.last.value, [0, 0xd1, 0, 0, 3, 1, 0, 0, 0, 0]);
  });

  test('serializes live control writes', () async {
    connection.operationDelay = const Duration(milliseconds: 2);
    connection.readFrames.addAll([
      [0, 0, 0, 0, 0, 0],
      [0, 0, 4, 0, 1, 0],
    ]);
    session = createSession();
    await session.connect();

    final light = session.setLight(true);
    final assist = session.setAssist(4);
    await Future.wait([light, assist]);

    expect(connection.maxConcurrentOperations, 1);
    expect(session.observed.value?.assist, 4);
  });

  test(
    'live controls preserve physical changes to Set on connect fields',
    () async {
      connection.readFrames.addAll([
        [0, 0, 0, 0, 0, 0],
        [0, 0, 0, 0, 1, 0],
        [0, 0, 0, 0, 0, 3],
      ]);
      session = createSession(
        setOnConnect: const BikeControlPatch(light: true),
      );
      await session.connect();
      connection.emitNotification([3, 0, 0, 0, 0, 0, 0, 0, 0, 0]);
      await _waitUntil(() => session.observed.value?.light == false);

      await session.setMode(3);

      final write = connection.writes.lastWhere(
        (candidate) => candidate.characteristicUuid == BikeGatt.stateRegister,
      );
      expect(write.value[2], 0);
      expect(write.value[4], 3);
    },
  );

  test('coalesces rapid configuration changes to the latest value', () async {
    connection.readFrames.addAll([
      [0, 0, 0, 0, 0, 0],
      [0, 0, 0, 0, 1, 0],
      [0, 0, 0, 0, 0, 0],
    ]);
    session = createSession();
    await session.connect();
    connection.operationDelay = const Duration(milliseconds: 5);

    final first = session.setLight(true);
    await _waitUntil(
      () => connection.writes.any(
        (write) => write.characteristicUuid == BikeGatt.stateRegister,
      ),
    );
    final changes = [
      session.setLight(false),
      session.setLight(true),
      session.setLight(false),
    ];
    await Future.wait([first, ...changes]);

    final writes = connection.writes
        .where((write) => write.characteristicUuid == BikeGatt.stateRegister)
        .where((write) => write.value[1] != 3)
        .skip(1)
        .toList();
    expect(writes, hasLength(2));
    expect(writes.first.value[2], 1);
    expect(writes.last.value[2], 0);
    expect(session.observed.value?.light, isFalse);
    expect(session.pending.value, isNull);
  });

  test(
    'writes the final explicit command when cached state already matches it',
    () async {
      connection.readFrames.addAll([
        [0, 0, 0, 0, 1, 0],
        [0, 0, 0, 0, 1, 0],
      ]);
      session = createSession();
      await session.connect();

      final off = session.setLight(false);
      final on = session.setLight(true);
      await Future.wait([off, on]);

      final writes = _configurationWrites(connection);
      expect(writes, hasLength(2));
      expect(writes.last.value[2], 1);
      expect(session.observed.value?.light, isTrue);
    },
  );

  test('preserves a user command queued during Set on connect', () async {
    connection.readFrames.addAll([
      [0, 0, 0, 0, 0, 0],
      [0, 0, 0, 0, 0, 0],
      [0, 0, 0, 0, 0, 3],
      [0, 0, 0, 0, 1, 3],
    ]);
    session = createSession(setOnConnect: const BikeControlPatch(mode: 3));

    final connect = session.connect();
    await _waitUntil(() => connection.configurationWriteStarts >= 2);
    final change = session.setLight(true);

    await connect;
    final confirmed = await change;

    expect(confirmed.light, isTrue);
    expect(confirmed.mode, 3);
    expect(session.pending.value, isNull);
    expect(session.state.value, isA<SessionReady>());
  });

  test(
    'a confirmed command updates the observed configuration immediately',
    () async {
      connection.readFrames.addAll([
        [0, 0, 0, 0, 0, 0],
        [0, 0, 0, 0, 0, 0],
        [0, 0, 0, 0, 1, 0],
        [0, 0, 0, 0, 1, 0],
        [0, 0, 0, 0, 0, 0],
      ]);
      session = createSession(
        setOnConnect: const BikeControlPatch(light: true),
      );
      await session.connect();

      await session.setLight(true);
      final writesBeforeNotification = connection.writes
          .where((write) => write.characteristicUuid == BikeGatt.stateRegister)
          .length;
      connection.emitNotification([3, 0, 0, 0, 1, 0, 0, 0, 0, 0]);
      await Future<void>.delayed(const Duration(milliseconds: 20));

      expect(
        connection.writes.where(
          (write) => write.characteristicUuid == BikeGatt.stateRegister,
        ),
        hasLength(writesBeforeNotification),
      );
      expect(session.observed.value?.light, isTrue);
    },
  );

  test('an acknowledged command writes once without rereading', () async {
    connection.readFrames.add([0, 0, 0, 0, 0, 0]);
    session = createSession();
    await session.connect();
    final readsBeforeWrite = connection.reads.length;

    final written = await session.setLight(true);

    expect(written.light, isTrue);
    expect(session.state.value, isA<SessionReady>());
    expect(_configurationWrites(connection), hasLength(2));
    expect(connection.reads, hasLength(readsBeforeWrite));
  });

  test('a failed GATT write fails the command', () async {
    connection.readFrames.add([0, 0, 0, 0, 0, 0]);
    session = createSession();
    await session.connect();
    connection.writeError = StateError('write rejected');

    await expectLater(
      session.setLight(true),
      throwsA(isA<BikeSessionTransportFailure>()),
    );

    expect(session.state.value, isA<SessionFailed>());
    expect(session.observed.value, isNull);
  });

  test('accepts Set on connect when its GATT write is acknowledged', () async {
    connection.readFrames.add([0, 0, 0, 0, 0, 0]);
    session = createSession(setOnConnect: const BikeControlPatch(light: true));

    await session.connect();

    expect(session.state.value, isA<SessionReady>());
    expect(session.observed.value?.light, isTrue);
    expect(_configurationWrites(connection), hasLength(2));
  });

  test('writes a V1 wire mode unchanged', () async {
    connection.readFrames.addAll([
      [0, 0, 0, 0, 0, 0],
      [0, 0, 0, 0, 0, 7],
    ]);
    session = createSession();
    await session.connect();

    await session.setMode(7);

    final write = connection.writes.lastWhere(
      (candidate) => candidate.characteristicUuid == BikeGatt.stateRegister,
    );
    expect(write.value[4], 7);
    expect(session.observed.value?.mode, 7);
  });

  test('keeps the observed V1 wire for the acknowledged write', () async {
    connection.readFrames.addAll([
      [0, 0, 0, 0, 0, 5],
      [0, 0, 0, 0, 1, 5],
    ]);
    session = createSession();
    await session.connect();

    final confirmed = await session.setLight(true);

    final writes = _configurationWrites(connection);
    expect(writes, hasLength(2));
    expect(writes.map((write) => write.value[4]), everyElement(5));
    expect(confirmed.mode, 5);
    expect(session.observed.value?.mode, 5);
  });

  test('does not schedule configuration polling by default', () {
    fakeAsync((async) {
      connection.readFrames.add([0, 0, 0, 0, 0, 0]);
      session = BikeSession(
        connection: connection,
        setOnConnect: const BikeControlPatch(),
        protocol: BikeProtocolVersion.v1,
        reconnectDelays: const [],
      );
      unawaited(session.connect());
      async.flushMicrotasks();
      expect(async.periodicTimerCount, 0);

      unawaited(session.dispose());
      async.flushMicrotasks();
    });
  });

  test('does not leak an enabled poll timer when readiness is republished', () {
    fakeAsync((async) {
      connection.readFrames.addAll([
        [0, 0, 0, 0, 0, 0],
        [0, 0, 0, 0, 0, 0],
      ]);
      session = BikeSession(
        connection: connection,
        setOnConnect: const BikeControlPatch(),
        protocol: BikeProtocolVersion.v1,
        pollInterval: const Duration(seconds: 30),
        reconnectDelays: const [],
      );
      unawaited(session.connect());
      async.flushMicrotasks();
      expect(async.periodicTimerCount, 1);

      unawaited(session.setLight(false));
      async.flushMicrotasks();
      expect(async.periodicTimerCount, 1);

      unawaited(session.dispose());
      async.flushMicrotasks();
      expect(async.periodicTimerCount, 0);
    });
  });

  test('reads and writes the V2 control and ride-mode records', () async {
    connection.firmwareRevision = '250426';
    connection.readFrames.addAll([
      [0, 0xd0, 1, 0, 0, 0, 0, 0, 0, 0],
      [0, 0xd9, 0, 0, 0, 2, 0, 0, 0, 0],
      [0, 0xd0, 1, 0, 0, 0, 0, 0, 0, 0],
      [0, 0xd9, 0, 0, 0, 3, 0, 0, 0, 0],
    ]);
    session = createSession(protocol: BikeProtocolVersion.v2);
    await session.connect();

    final confirmed = await session.setMode(3);

    expect(session.protocolVersion, BikeProtocolVersion.v2);
    expect(confirmed.mode, 3);
    final write = connection.writes.lastWhere(
      (candidate) => candidate.characteristicUuid == BikeGatt.stateRegister,
    );
    expect(write.value, [0, 0xc1, 0, 1, 3, 1, 0, 0, 0, 0]);
  });

  test('uses V2 notifications as the live source of bike state', () async {
    connection.firmwareRevision = '250426';
    connection.readFrames.addAll([
      [0, 0xd0, 1, 0, 0, 0, 0, 0, 0, 0],
      [0, 0xd9, 0, 0, 0, 2, 0, 0, 0, 0],
    ]);
    session = createSession(protocol: BikeProtocolVersion.v2);
    await session.connect();
    final initialStateReads = connection.reads
        .where((read) => read.characteristicUuid == BikeGatt.stateRegister)
        .length;

    connection
      ..emitNotification([0, 0xd0, 4, 0, 1, 0, 0, 0, 0, 0])
      ..emitNotification([0, 0xd9, 0, 0, 0, 3, 0, 0, 0, 0]);
    await _waitUntil(
      () =>
          session.observed.value?.light == true &&
          session.observed.value?.assist == 4 &&
          session.observed.value?.mode == 3,
    );

    expect(
      connection.reads
          .where((read) => read.characteristicUuid == BikeGatt.stateRegister)
          .length,
      initialStateReads,
    );
  });

  test(
    'drops one malformed telemetry packet without failing the session',
    () async {
      connection.readFrames.add([0, 0, 2, 0, 1, 3]);
      session = createSession();
      await session.connect();

      connection.emitNotification([3]);
      await Future<void>.delayed(Duration.zero);

      expect(session.state.value, isA<SessionReady>());
      expect(session.observed.value?.mode, 3);
    },
  );

  test('an acknowledged command does not trigger a state read', () async {
    connection.firmwareRevision = '250426';
    connection.readFrames.addAll([
      [0, 0xd0, 1, 0, 0, 0, 0, 0, 0, 0],
      [0, 0xd9, 0, 0, 0, 2, 0, 0, 0, 0],
    ]);
    session = createSession(protocol: BikeProtocolVersion.v2);
    await session.connect();
    final initialStateReads = connection.reads
        .where((read) => read.characteristicUuid == BikeGatt.stateRegister)
        .length;

    expect((await session.setMode(3)).mode, 3);
    expect(
      connection.reads
          .where((read) => read.characteristicUuid == BikeGatt.stateRegister)
          .length,
      initialStateReads,
    );
  });

  test('does not re-apply a set-on-connect value after telemetry', () async {
    connection.firmwareRevision = '250426';
    connection.readFrames.addAll([
      [0, 0xd0, 1, 0, 1, 0, 0, 0, 0, 0],
      [0, 0xd9, 0, 0, 0, 2, 0, 0, 0, 0],
      [0, 0xd0, 1, 0, 1, 0, 0, 0, 0, 0],
      [0, 0xd9, 0, 0, 0, 2, 0, 0, 0, 0],
    ]);
    session = createSession(
      protocol: BikeProtocolVersion.v2,
      setOnConnect: const BikeControlPatch(light: true),
    );
    await session.connect();
    await Future<void>.delayed(Duration.zero);
    expect(session.state.value, isA<SessionReady>());
    final initialConfigurationWrites = connection.writes
        .where(
          (write) =>
              write.characteristicUuid == BikeGatt.stateRegister &&
              write.value[1] == 0xc1,
        )
        .length;
    expect(initialConfigurationWrites, 2);

    connection.emitNotification([0, 0xd0, 1, 0, 0, 0, 0, 0, 0, 0]);
    await _waitUntil(() => session.observed.value?.light == false);
    await Future<void>.delayed(const Duration(milliseconds: 20));

    expect(session.observed.value?.light, isFalse);
    expect(
      connection.writes.where(
        (write) =>
            write.characteristicUuid == BikeGatt.stateRegister &&
            write.value[1] == 0xc1,
      ),
      hasLength(initialConfigurationWrites),
    );
  });

  test(
    'polling observes changes without re-applying set-on-connect values',
    () async {
      connection.readFrames.addAll([
        [0, 0, 0, 0, 1, 0],
        [0, 0, 0, 0, 1, 0],
        [0, 0, 0, 0, 0, 0],
        [0, 0, 0, 0, 0, 0],
      ]);
      session = createSession(
        setOnConnect: const BikeControlPatch(light: true),
        pollInterval: const Duration(milliseconds: 5),
      );
      await session.connect();
      await _waitUntil(() => session.observed.value?.light == false);
      await Future<void>.delayed(const Duration(milliseconds: 20));

      expect(session.observed.value?.light, isFalse);
      expect(_configurationWrites(connection), hasLength(2));
    },
  );

  test(
    'manual disconnect pauses reconnect and disposal rejects commands',
    () async {
      connection.readFrames.add([0, 0, 0, 0, 0, 0]);
      session = createSession();
      await session.connect();

      await session.disconnect();

      expect(
        session.state.value,
        isA<SessionDisconnected>().having(
          (state) => state.manuallyPaused,
          'manuallyPaused',
          isTrue,
        ),
      );

      await session.dispose();
      expect(
        () => session.setLight(true),
        throwsA(isA<BikeSessionDisposedFailure>()),
      );
    },
  );

  test('manual disconnect and reconnect hand off the pause state', () async {
    connection.readFrames.addAll([
      [0, 0, 0, 0, 0, 0],
      [0, 0, 0, 0, 0, 0],
    ]);
    final pauseChanges = <bool>[];
    session = createSession(
      onManualConnectionPauseChanged: (paused) async {
        pauseChanges.add(paused);
      },
    );

    await session.connect();
    await session.disconnect();
    await session.retry();

    expect(pauseChanges, [false, true, false]);
    expect(session.state.value, isA<SessionReady>());
  });

  test(
    'disconnect waits for a pending command without overlapping GATT',
    () async {
      connection.operationDelay = const Duration(milliseconds: 5);
      connection.readFrames.addAll([
        [0, 0, 0, 0, 0, 0],
        [0, 0, 0, 0, 1, 0],
      ]);
      session = createSession();
      await session.connect();

      final change = session.setLight(true);
      while (connection.concurrentOperations == 0) {
        await Future<void>.delayed(Duration.zero);
      }
      final disconnect = session.disconnect();
      await expectLater(change, throwsA(isA<BikeSessionDisposedFailure>()));
      await disconnect;

      expect(connection.maxConcurrentOperations, 1);
      expect(connection.disconnectCalls, 1);
      expect(session.state.value, isA<SessionDisconnected>());
    },
  );

  test('foreground pause is idempotent and resume reconnects once', () async {
    connection.readFrames.addAll([
      [0, 0, 0, 0, 0, 0],
      [0, 0, 0, 0, 0, 0],
    ]);
    session = createSession();
    await session.connect();

    await Future.wait([
      session.pauseForBackground(),
      session.pauseForBackground(),
    ]);
    await session.resumeFromBackground();

    expect(connection.disconnectCalls, 1);
    expect(connection.connectCalls, 2);
    expect(
      connection.writes.where(
        (write) => write.characteristicUuid == BikeGatt.authenticationResponse,
      ),
      hasLength(2),
    );
    expect(session.state.value, isA<SessionReady>());
  });

  test(
    'configuration changes publish an optimistic value immediately',
    () async {
      connection.readFrames.addAll([
        [0, 0, 0, 0, 0, 0],
        [0, 0, 0, 0, 1, 0],
      ]);
      session = createSession();
      await session.connect();
      connection.operationDelay = const Duration(milliseconds: 10);

      final change = session.setLight(true);

      expect(session.pending.value?.light, isTrue);
      expect(session.canChangeConfiguration, isTrue);
      await change;
      expect(session.pending.value, isNull);
      expect(session.observed.value?.light, isTrue);
    },
  );

  test(
    'backgrounding aborts a pending connect and resume starts a new one',
    () async {
      final gate = Completer<void>();
      connection.connectGate = gate;
      session = createSession();

      final firstConnect = session.connect();
      await _waitUntil(() => connection.connectCalls == 1);
      final pause = session.pauseForBackground();
      await _waitUntil(() => connection.disconnectCalls == 1);

      connection.connectGate = null;
      gate.complete();
      await Future.wait([firstConnect, pause]);
      connection.readFrames.add([0, 0, 0, 0, 0, 0]);
      await session.resumeFromBackground();

      expect(connection.connectCalls, 2);
      expect(session.state.value, isA<SessionReady>());
    },
  );

  test(
    'resuming invalidates a background pause queued behind a command',
    () async {
      connection.readFrames.addAll([
        [0, 0, 0, 0, 0, 0],
        [0, 0, 0, 0, 1, 0],
        [0, 0, 0, 0, 1, 0],
      ]);
      session = createSession();
      await session.connect();

      final gate = Completer<void>();
      connection.operationGate = gate;
      final change = session.setLight(true);
      await _waitUntil(() => connection.concurrentOperations == 1);

      final pause = session.pauseForBackground();
      final resume = session.resumeFromBackground();
      gate.complete();

      await expectLater(change, throwsA(isA<BikeSessionDisposedFailure>()));
      await Future.wait([pause, resume]);

      expect(connection.connectCalls, 2);
      expect(session.state.value, isA<SessionReady>());
    },
  );

  test(
    'resuming while a pending connect is cancelled keeps the new connection',
    () async {
      final connectGate = Completer<void>();
      final disconnectGate = Completer<void>();
      connection
        ..connectGate = connectGate
        ..disconnectGate = disconnectGate;
      session = createSession();

      final firstConnect = session.connect();
      await _waitUntil(() => connection.connectCalls == 1);
      final pause = session.pauseForBackground();
      await _waitUntil(() => connection.disconnectCalls == 1);

      connection.connectGate = null;
      connection.readFrames.add([0, 0, 0, 0, 0, 0]);
      final resume = session.resumeFromBackground();
      disconnectGate.complete();
      await Future.wait([firstConnect, pause, resume]);

      expect(connection.connectCalls, 2);
      expect(connection.disconnectCalls, greaterThanOrEqualTo(1));
      expect(session.state.value, isA<SessionReady>());
    },
  );

  test('a quick reconnect invalidates a queued manual disconnect', () async {
    connection.readFrames.addAll([
      [0, 0, 0, 0, 0, 0],
      [0, 0, 0, 0, 0, 0],
    ]);
    session = createSession();
    await session.connect();

    final disconnect = session.disconnect();
    final reconnect = session.connect();
    await Future.wait([disconnect, reconnect]);

    expect(connection.connectCalls, 2);
    expect(session.state.value, isA<SessionReady>());
  });

  test('Set on connect edits wait until the next connection', () async {
    connection.readFrames.addAll([
      [0, 0, 0, 0, 0, 0],
      [0, 0, 0, 0, 0, 0],
      [0, 0, 0, 0, 1, 0],
    ]);
    session = createSession();
    await session.connect();
    final writesBeforeEdit = _configurationWrites(connection);

    session.updateSetOnConnect(const BikeControlPatch(light: true));
    await Future<void>.delayed(Duration.zero);
    expect(writesBeforeEdit, hasLength(1));

    await session.pauseForBackground();
    await session.resumeFromBackground();

    expect(session.state.value, isA<SessionReady>());
    expect(_configurationWrites(connection), hasLength(3));
  });

  test('V1 requests ride data after connecting and publishes speed', () async {
    connection.readFrames.add(v1StateFrame(mode: 1));
    session = createSession(readDiagnosticsOnConnect: false);

    await session.connect();

    final selectorWrites = connection.writes
        .where((write) => write.characteristicUuid == BikeGatt.registerSelector)
        .map((write) => write.value)
        .toList();
    expect(selectorWrites.last, BikeGatt.rideDataSelector);
    final stateWrites = connection.writes.where(
      (write) => write.characteristicUuid == BikeGatt.stateRegister,
    );
    expect(stateWrites.last.value, BikeGatt.rideDataRequest);
    expect(session.speedKmh.value, isNull);

    connection.emitNotification([2, 1, 0xc4, 0x09, 0, 0, 0, 0, 0, 0]);
    await Future<void>.delayed(Duration.zero);

    expect(session.speedKmh.value, 25.0);
    expect(session.lastSpeedAt, isNotNull);
  });

  test('speed resets on disconnect', () async {
    connection.readFrames.add(v1StateFrame());
    session = createSession(readDiagnosticsOnConnect: false);
    await session.connect();
    connection.emitNotification([2, 1, 0x10, 0x00, 0, 0, 0, 0, 0, 0]);
    await Future<void>.delayed(Duration.zero);
    expect(session.speedKmh.value, closeTo(0.16, 0.001));

    await session.disconnect();

    expect(session.speedKmh.value, isNull);
  });

  test('V2 does not request ride data', () async {
    connection.readFrames.addAll([
      [0, 0xd0, 2, 0, 1, 0, 0, 0, 0, 0],
      [0, 0xd9, 0, 0, 0, 2, 0, 0, 0, 0],
    ]);
    session = createSession(
      protocol: BikeProtocolVersion.v2,
      readDiagnosticsOnConnect: false,
    );
    await session.connect();
    expect(
      connection.writes.where(
        (write) => _sameBytes(write.value, BikeGatt.rideDataSelector),
      ),
      isEmpty,
    );
  });

  group('startup revert', () {
    late RecordingDebugLog log;
    const window = Duration(milliseconds: 250);

    List<int> packet({int mode = 4, int assist = 3, bool light = false}) => [
      3,
      0,
      assist,
      0,
      if (light) 1 else 0,
      mode,
      0,
      0,
      0,
      0,
    ];

    Future<void> settle() =>
        Future<void>.delayed(const Duration(milliseconds: 20));

    Future<void> startUp({
      int bootWire = 4,
      int target = 1,
      BikeProtocolVersion protocol = BikeProtocolVersion.v1,
    }) async {
      log = RecordingDebugLog();
      connection.readFrames.add(v1StateFrame(mode: bootWire, assist: 3));
      session = createSession(
        setOnConnect: BikeControlPatch(mode: target, assist: 3),
        protocol: protocol,
        readDiagnosticsOnConnect: false,
        startupRevertWindow: window,
        debugLog: log,
      );
      await session.connect();
    }

    int writeCount() => _configurationWrites(connection).length;

    test('a revert to the pre-write mode gets one second write', () async {
      await startUp();
      expect(
        log.has('config', 'revert check armed: before=4 target=1'),
        isTrue,
      );
      expect(log.has('config', 'marker=not read'), isTrue);
      final before = writeCount();

      connection.emitNotification(packet());
      await settle();

      final writes = _configurationWrites(connection).sublist(before);
      expect(writes, hasLength(1));
      expect(writes.single.value[4], 1);
      expect(writes.single.value[5], BikeGatt.sessionAppliedMarker);
      expect(session.observed.value?.mode, 1);
      expect(log.has('config', 'write wire 1 again (1/2)'), isTrue);
      expect(session.state.value, isA<SessionReady>());
    });

    test(
      'a revert packet keeps its new assist and the write carries it',
      () async {
        await startUp();
        final before = writeCount();

        connection.emitNotification(packet(assist: 1));
        await settle();

        final writes = _configurationWrites(connection).sublist(before);
        expect(writes, hasLength(1));
        expect(writes.single.value[3], 1);
        expect(writes.single.value[4], 1);
        expect(session.observed.value?.assist, 1);
        expect(session.observed.value?.mode, 1);
      },
    );

    test('packets while the second write is pending count once', () async {
      await startUp();
      final before = writeCount();
      connection
        ..configurationWriteGateAfterStarts =
            connection.configurationWriteStarts
        ..configurationWriteGate = Completer<void>();

      connection.emitNotification(packet());
      await settle();
      connection.emitNotification(packet(assist: 2));
      await settle();
      expect(session.observed.value?.mode, 1);
      expect(session.observed.value?.assist, 2);
      connection.configurationWriteGate!.complete();
      await settle();

      expect(writeCount() - before, 1);
      expect(log.has('config', '(1/2)'), isTrue);
      expect(log.has('config', '(2/2)'), isFalse);
      expect(session.observed.value?.mode, 1);
    });

    test('a pending write at the end of the window still runs', () async {
      await startUp();
      final before = writeCount();
      connection
        ..configurationWriteGateAfterStarts =
            connection.configurationWriteStarts
        ..configurationWriteGate = Completer<void>();

      connection.emitNotification(packet());
      await Future<void>.delayed(window + const Duration(milliseconds: 50));
      expect(log.has('config', 'check ended: timeout'), isFalse);
      connection.configurationWriteGate!.complete();
      await settle();

      expect(writeCount() - before, 1);
      expect(log.has('config', 'check ended: timeout'), isTrue);
    });

    test('a revert after the window is published', () async {
      await startUp();
      final before = writeCount();
      await Future<void>.delayed(window + const Duration(milliseconds: 50));

      connection.emitNotification(packet());
      await settle();

      expect(writeCount(), before);
      expect(session.observed.value?.mode, 4);
      expect(log.has('config', 'check ended: timeout'), isTrue);
    });

    test('a revert to another mode gets no write', () async {
      await startUp();
      final before = writeCount();

      connection.emitNotification(packet(mode: 7));
      await settle();

      expect(writeCount(), before);
      expect(session.observed.value?.mode, 7);
    });

    test('an app assist write keeps the check', () async {
      await startUp();
      await session.setAssist(2);
      final before = writeCount();

      connection.emitNotification(packet(assist: 2));
      await settle();

      final writes = _configurationWrites(connection).sublist(before);
      expect(writes, hasLength(1));
      expect(writes.single.value[3], 2);
      expect(writes.single.value[4], 1);
    });

    test('a second revert gets a second write, a third is accepted', () async {
      await startUp();
      final before = writeCount();

      connection.emitNotification(packet());
      await settle();
      connection.emitNotification(packet());
      await settle();
      expect(writeCount() - before, 2);
      expect(log.has('config', '(2/2)'), isTrue);
      expect(session.observed.value?.mode, 1);

      connection.emitNotification(packet());
      await settle();

      expect(writeCount() - before, 2);
      expect(session.observed.value?.mode, 4);
      expect(log.has('config', 'went back again'), isTrue);
    });

    test('a mode choice ends the check', () async {
      await startUp();
      await session.setMode(2);
      final before = writeCount();

      connection.emitNotification(packet());
      await settle();

      expect(writeCount(), before);
      expect(log.has('config', 'check ended: mode write'), isTrue);
    });

    test('a queued mode choice drops the second write', () async {
      await startUp();
      connection
        ..configurationWriteGateAfterStarts =
            connection.configurationWriteStarts
        ..configurationWriteGate = Completer<void>();
      final before = writeCount();
      final assist = session.setAssist(2);
      await settle();

      connection.emitNotification(packet(assist: 2));
      await settle();
      final choice = session.setMode(2);
      connection.configurationWriteGate!.complete();
      await assist;
      await choice;
      await settle();

      final writes = _configurationWrites(connection).sublist(before);
      expect(writes.last.value[4], 2);
      expect(
        writes.where((w) => w.value[4] == 1 && w.value[3] == 2),
        hasLength(1),
        reason: 'only the assist write carries the target mode',
      );
      expect(log.has('config', 'dropped: a mode write came first'), isTrue);
      expect(session.observed.value?.mode, 2);
    });

    test('a bike assist change then the revert keeps the new assist', () async {
      await startUp();
      final before = writeCount();

      connection.emitNotification(packet(mode: 1, assist: 2));
      await settle();
      expect(session.observed.value?.assist, 2);
      connection.emitNotification(packet(assist: 2));
      await settle();

      final writes = _configurationWrites(connection).sublist(before);
      expect(writes, hasLength(1));
      expect(writes.single.value[3], 2);
      expect(writes.single.value[4], 1);
    });

    test(
      'a revert while the connect command runs is written after it',
      () async {
        log = RecordingDebugLog();
        connection
          ..operationDelay = const Duration(milliseconds: 15)
          ..readFrames.add(v1StateFrame(mode: 4, assist: 3));
        session = createSession(
          setOnConnect: const BikeControlPatch(mode: 1, assist: 3),
          readDiagnosticsOnConnect: false,
          startupRevertWindow: window * 4,
          debugLog: log,
        );
        final connecting = session.connect();
        await _waitUntil(() => log.has('config', 'revert check armed'));
        final before = writeCount();

        connection.emitNotification(packet());
        await connecting;
        await Future<void>.delayed(const Duration(milliseconds: 100));

        final writes = _configurationWrites(connection).sublist(before);
        expect(writes, hasLength(1));
        expect(writes.single.value[4], 1);
        expect(log.has('config', '(1/2)'), isTrue);
      },
    );

    test('startStreetLegalLock ends the check', () async {
      await startUp();

      await session.startStreetLegalLock();

      expect(log.has('config', 'check ended: mode write'), isTrue);
    });

    test('a synchronize ends the check', () async {
      await startUp();
      connection.readFrames.add(v1StateFrame(mode: 1, assist: 3));

      await session.synchronize();

      expect(log.has('config', 'check ended: mode write'), isTrue);
    });

    test('a dispose ends the check without a timeout line', () async {
      await startUp();

      await session.dispose();
      await Future<void>.delayed(window + const Duration(milliseconds: 50));

      expect(log.has('config', 'check ended: dispose'), isTrue);
      expect(log.has('config', 'check ended: timeout'), isFalse);
    });

    test('a link loss ends the check', () async {
      await startUp();
      final before = writeCount();

      connection.emitState(BikeConnectionState.disconnected);
      await settle();

      expect(log.has('config', 'check ended: link loss'), isTrue);
      expect(writeCount(), before);
    });

    test('a pause ends the check', () async {
      await startUp();

      await session.pauseForBackground();

      expect(log.has('config', 'check ended: pause'), isTrue);
    });

    test('a manual disconnect ends the check', () async {
      await startUp();

      await session.disconnect();

      expect(log.has('config', 'check ended: disconnect'), isTrue);
    });

    test('a failed second write publishes the pre-write mode', () async {
      await startUp();
      connection
        ..writeError = const ShortBikeFrame(3)
        ..emitNotification(packet());
      await settle();

      expect(log.has('config', 'second write failed'), isTrue);
      expect(session.observed.value?.mode, 4);
      expect(session.state.value, isA<SessionReady>());
    });

    test('a connection failure of the second write reconnects', () async {
      await startUp();
      connection
        ..writeError = const BikeConnectionFailure('Write', 'lost')
        ..emitNotification(packet());
      await settle();

      expect(log.has('config', 'second write failed'), isTrue);
      expect(session.state.value, isNot(isA<SessionReady>()));
    });

    test('a target equal to the pre-write mode does not arm', () async {
      await startUp(target: 4);

      expect(log.has('config', 'revert check armed'), isFalse);
    });

    test('V2 does not arm', () async {
      connection.readFrames.addAll([
        [0, 0xd0, 2, 0, 1, 0, 0, 0, 0, 0],
        [0, 0xd9, 0, 0, 0, 2, 0, 0, 0, 0],
      ]);
      log = RecordingDebugLog();
      session = createSession(
        setOnConnect: const BikeControlPatch(mode: 1),
        protocol: BikeProtocolVersion.v2,
        readDiagnosticsOnConnect: false,
        debugLog: log,
      );
      await session.connect();

      expect(log.has('config', 'revert check armed'), isFalse);
    });

    group('with the preference', () {
      Future<void> connectWith(int marker, {int? counter = 1000}) async {
        log = RecordingDebugLog();
        connection
          ..auxiliaryCounter = counter
          ..readFrames.addAll([
            v1StateFrame(mode: 4, assist: 3),
            v1HistoryFrame(marker: marker, mode: 4),
          ]);
        session = createSession(
          setOnConnect: const BikeControlPatch(mode: 1, assist: 3),
          readDiagnosticsOnConnect: false,
          streetLegalOnQuickRestart: true,
          counterSampleTimeout: const Duration(milliseconds: 20),
          startupRevertWindow: window,
          debugLog: log,
        );
        await session.connect();
      }

      test('marker 0 arms', () async {
        await connectWith(0);
        expect(log.has('config', 'armed: before=4 target=1 marker=0'), isTrue);
      });

      test('marker 1 does not arm', () async {
        await connectWith(BikeGatt.sessionAppliedMarker);
        expect(log.has('config', 'revert check armed'), isFalse);
      });

      test('marker 2 does not arm', () async {
        await connectWith(BikeGatt.sessionLockedMarker);
        expect(log.has('config', 'revert check armed'), isFalse);
      });

      test('an unknown marker arms', () async {
        log = RecordingDebugLog();
        connection
          ..auxiliaryCounter = 1000
          ..readFrames.addAll([
            v1StateFrame(mode: 4, assist: 3),
            [0, 0xd1, 0],
          ]);
        session = createSession(
          setOnConnect: const BikeControlPatch(mode: 1, assist: 3),
          readDiagnosticsOnConnect: false,
          streetLegalOnQuickRestart: true,
          counterSampleTimeout: const Duration(milliseconds: 20),
          startupRevertWindow: window,
          debugLog: log,
        );
        await session.connect();
        expect(log.has('config', 'marker=unknown'), isTrue);
      });
    });
  });

  group('street-legal lock', () {
    late DateTime now;

    Future<void> connectLocking({
      int bootWire = 7,
      int marker = BikeGatt.sessionAppliedMarker,
      int? counter = 1000,
      DebugLog debugLog = const NoopDebugLog(),
    }) async {
      now = DateTime(2026, 10, 3, 12);
      connection
        ..auxiliaryCounter = counter
        ..readFrames.addAll([
          v1StateFrame(mode: bootWire),
          v1HistoryFrame(marker: marker, mode: bootWire),
        ]);
      session = createSession(
        setOnConnect: const BikeControlPatch(mode: 1, assist: 3),
        readDiagnosticsOnConnect: false,
        reconnectDelays: const [Duration(milliseconds: 10)],
        streetLegalOnQuickRestart: true,
        streetLegalStockMode: 4,
        counterSampleTimeout: const Duration(milliseconds: 20),
        clock: () => now,
        debugLog: debugLog,
      );
      await session.connect();
      // The counter sample of the first connection arrives.
      await Future<void>.delayed(Duration.zero);
    }

    /// The link drops, [offline] passes on the phone clock, and the bike
    /// connects again with [counter] and the control-history [marker].
    /// Returns the control writes of the new connection.
    Future<List<CharacteristicWrite>> reconnect({
      required Duration offline,
      required int marker,
      int? counter,
      int bootWire = 7,
    }) async {
      final before = _configurationWrites(connection).length;
      connection
        ..auxiliaryCounter = counter
        ..readFrames.addAll([
          v1StateFrame(mode: bootWire),
          v1HistoryFrame(marker: marker, mode: bootWire),
        ])
        ..emitState(BikeConnectionState.disconnected);
      // The fake reports the loss one event turn later (Part B defect 5).
      await Future<void>.delayed(Duration.zero);
      now = now.add(offline);
      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(session.state.value, isA<SessionReady>());
      return _configurationWrites(connection).sublist(before);
    }

    group('debug log', () {
      late RecordingDebugLog log;

      Future<void> connectLogged() async {
        log = RecordingDebugLog();
        now = DateTime(2026, 10, 3, 12);
        connection
          ..auxiliaryCounter = 1000
          ..readFrames.addAll([v1StateFrame(mode: 7), v1HistoryFrame()]);
        session = createSession(
          setOnConnect: const BikeControlPatch(mode: 1, assist: 3),
          readDiagnosticsOnConnect: false,
          reconnectDelays: const [Duration(milliseconds: 10)],
          streetLegalOnQuickRestart: true,
          streetLegalStockMode: 4,
          counterSampleTimeout: const Duration(milliseconds: 20),
          clock: () => now,
          debugLog: log,
        );
        await session.connect();
        await Future<void>.delayed(Duration.zero);
      }

      test('state changes carry the generation', () async {
        await connectLogged();

        expect(log.has('link', 'Idle -> Connecting'), isTrue);
        expect(log.has('link', 'Authenticating -> '), isTrue);
        expect(
          log.entries
              .firstWhere((e) => e.message.contains('Idle -> Connecting'))
              .generation,
          1,
        );
      });

      test('a quick restart logs marker, gap and the decision', () async {
        await connectLogged();
        connection
          ..auxiliaryCounter = 1008
          ..readFrames.addAll([
            v1StateFrame(mode: 7),
            v1HistoryFrame(marker: 0, mode: 7),
          ])
          ..emitState(BikeConnectionState.disconnected);
        await Future<void>.delayed(Duration.zero);
        now = now.add(const Duration(seconds: 20));
        await Future<void>.delayed(const Duration(milliseconds: 80));

        expect(
          log.has(
            'lock',
            'marker=0 offTime=12s onTime=8s source=counter quick=true -> '
                'lock ON, write stock wire 4',
          ),
          isTrue,
          reason: log.messages('lock').join('\n'),
        );
        expect(log.has('meter', 'takeGap'), isTrue);
      });

      test('a dropout logs the link loss and the reconnect', () async {
        await connectLogged();
        connection
          ..auxiliaryCounter = 1003
          ..readFrames.addAll([v1StateFrame(mode: 7), v1HistoryFrame()])
          ..emitState(BikeConnectionState.disconnected);
        await Future<void>.delayed(Duration.zero);
        now = now.add(const Duration(seconds: 3));
        await Future<void>.delayed(const Duration(milliseconds: 80));

        expect(log.has('link', 'unexpected loss'), isTrue);
        expect(log.has('link', 'reconnect attempt=1 delay=10ms'), isTrue);
        expect(log.has('link', 'reconnect timer fired'), isTrue);
        expect(log.has('lock', 'marker=1'), isTrue);
        expect(log.has('lock', 'lock OFF'), isTrue);
      });
    });

    test('the preference off reads no marker and starts no counter', () async {
      connection.readFrames.add(v1StateFrame(mode: 7));
      session = createSession(
        setOnConnect: const BikeControlPatch(mode: 1),
        readDiagnosticsOnConnect: false,
      );

      await session.connect();

      expect(
        connection.writes.any(
          (w) =>
              w.characteristicUuid == BikeGatt.registerSelector &&
              w.value[1] == 0xd1,
        ),
        isFalse,
      );
      expect(connection.auxiliaryNotificationsEnabled, isFalse);
      expect(
        _configurationWrites(connection).map((w) => w.value[5]),
        everyElement(BikeGatt.sessionAppliedMarker),
      );
      expect(session.observed.value?.mode, 1);
    });

    test('a dropout never starts the lock', () async {
      await connectLocking();

      final writes = await reconnect(
        offline: const Duration(seconds: 3),
        marker: BikeGatt.sessionAppliedMarker,
        counter: 1003,
        bootWire: 1,
      );

      expect(session.streetLegalLocked.value, isFalse);
      expect(session.observed.value?.mode, 1);
      expect(
        writes.map((w) => w.value[5]),
        everyElement(BikeGatt.sessionAppliedMarker),
      );
    });

    test('a quick restart starts the lock and writes the stock mode', () async {
      await connectLocking();

      // Probe row 4: a phone gap of 20 s, of which the bike was on for 8 s.
      final writes = await reconnect(
        offline: const Duration(seconds: 20),
        marker: 0,
        counter: 1008,
      );

      expect(session.streetLegalLocked.value, isTrue);
      expect(session.observed.value?.mode, 4);
      expect(session.observed.value?.assist, 3);
      expect(writes.map((w) => w.value[4]), everyElement(4));
      expect(
        writes.map((w) => w.value[5]),
        everyElement(BikeGatt.sessionLockedMarker),
      );
    });

    test('a lock state change drops the second write', () async {
      final log = RecordingDebugLog();
      await connectLocking(debugLog: log);
      await reconnect(
        offline: const Duration(seconds: 20),
        marker: 0,
        counter: 1008,
      );
      expect(session.streetLegalLocked.value, isTrue);
      expect(
        log.has('config', 'revert check armed: before=7 target=4'),
        isTrue,
      );
      connection
        ..configurationWriteGateAfterStarts =
            connection.configurationWriteStarts
        ..configurationWriteGate = Completer<void>();
      final assist = session.setAssist(2);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      connection.emitNotification([3, 0, 2, 0, 0, 7, 0, 0, 0, 0]);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      final before = _configurationWrites(connection).length;

      session.updateStreetLegalOnQuickRestart(false, stockMode: 4);
      connection.configurationWriteGate!.complete();
      await assist;
      await Future<void>.delayed(const Duration(milliseconds: 30));

      expect(log.has('config', 'second write dropped: the lock state'), isTrue);
      expect(log.has('config', 'check ended: lock'), isTrue);
      expect(session.observed.value?.mode, 7);
      expect(_configurationWrites(connection).length - before, 1);
    });

    test(
      'a revert after the stock write is written again with marker 2',
      () async {
        await connectLocking();
        await reconnect(
          offline: const Duration(seconds: 20),
          marker: 0,
          counter: 1008,
        );
        expect(session.streetLegalLocked.value, isTrue);
        final before = _configurationWrites(connection).length;

        connection.emitNotification([3, 0, 3, 0, 0, 7, 0, 0, 0, 0]);
        await Future<void>.delayed(const Duration(milliseconds: 30));

        final writes = _configurationWrites(connection).sublist(before);
        expect(writes, hasLength(1));
        expect(writes.single.value[4], 4);
        expect(writes.single.value[5], BikeGatt.sessionLockedMarker);
        expect(session.streetLegalLocked.value, isTrue);
        expect(session.observed.value?.mode, 4);
      },
    );

    test(
      'a quick restart writes no mode when the bike reports the stock mode',
      () async {
        await connectLocking();

        final writes = await reconnect(
          offline: const Duration(seconds: 10),
          marker: 0,
          counter: 1003,
          bootWire: 4,
        );

        expect(session.streetLegalLocked.value, isTrue);
        expect(writes.map((w) => w.value[4]), everyElement(4));
        expect(
          writes.map((w) => w.value[5]),
          everyElement(BikeGatt.sessionLockedMarker),
        );
      },
    );

    test('a dropout keeps the lock', () async {
      await connectLocking();
      await reconnect(
        offline: const Duration(seconds: 10),
        marker: 0,
        counter: 1003,
      );
      expect(session.streetLegalLocked.value, isTrue);

      final writes = await reconnect(
        offline: const Duration(seconds: 3),
        marker: BikeGatt.sessionLockedMarker,
        counter: 1006,
        bootWire: 4,
      );

      expect(session.streetLegalLocked.value, isTrue);
      expect(session.observed.value?.mode, 4);
      expect(writes.map((w) => w.value[4]), everyElement(4));
      expect(
        writes.map((w) => w.value[5]),
        everyElement(BikeGatt.sessionLockedMarker),
      );
    });

    test('a slow restart ends the lock', () async {
      await connectLocking();
      await reconnect(
        offline: const Duration(seconds: 10),
        marker: 0,
        counter: 1003,
      );
      expect(session.streetLegalLocked.value, isTrue);

      final writes = await reconnect(
        offline: const Duration(seconds: 40),
        marker: 0,
        counter: 1006,
      );

      expect(session.streetLegalLocked.value, isFalse);
      expect(session.observed.value?.mode, 1);
      expect(writes.last.value[5], BikeGatt.sessionAppliedMarker);
    });

    test('marker 2 keeps the lock after an app restart', () async {
      await connectLocking(marker: BikeGatt.sessionLockedMarker);

      expect(session.streetLegalLocked.value, isTrue);
      expect(session.observed.value?.mode, 7);
      final writes = _configurationWrites(connection);
      expect(writes.map((w) => w.value[4]), everyElement(7));
      expect(
        writes.map((w) => w.value[5]),
        everyElement(BikeGatt.sessionLockedMarker),
      );
    });

    test('a mode choice after the lock writes marker 1', () async {
      await connectLocking(marker: BikeGatt.sessionLockedMarker);

      session.endStreetLegalLock();
      await session.setMode(1);

      final last = _configurationWrites(connection).last;
      expect(last.value[4], 1);
      expect(last.value[5], BikeGatt.sessionAppliedMarker);
    });

    test('a deliberate disconnect gives an unknown off time', () async {
      await connectLocking();
      await session.disconnect();
      now = now.add(const Duration(seconds: 5));
      connection
        ..auxiliaryCounter = 1002
        ..readFrames.addAll([v1StateFrame(mode: 7), v1HistoryFrame(marker: 0)]);

      await session.connect();

      expect(session.streetLegalLocked.value, isFalse);
      expect(session.observed.value?.mode, 1);
    });

    test(
      'without the counter the phone clock decides with a 25-second window',
      () async {
        connection.missingCharacteristics.add(BikeGatt.auxiliaryCounter);
        await connectLocking(counter: null);
        connection.emitNotification([2, 1, 0, 0, 0, 0, 0, 0, 0, 0]);
        await Future<void>.delayed(Duration.zero);

        await reconnect(offline: const Duration(seconds: 20), marker: 0);

        expect(connection.auxiliaryNotificationsEnabled, isFalse);
        expect(session.streetLegalLocked.value, isTrue);
      },
    );

    test(
      'without a counter sample after the reconnect the phone clock decides',
      () async {
        await connectLocking();

        await reconnect(offline: const Duration(seconds: 22), marker: 0);

        expect(session.streetLegalLocked.value, isTrue);
      },
    );

    test('a failed marker read leaves the lock off', () async {
      await connectLocking();
      // Only the state frame is queued: each history read gets the retained
      // state frame, so both marker reads fail. A dropout has a gap near 0 s
      // and must not start the lock.
      connection
        ..auxiliaryCounter = 1002
        ..readFrames.add(v1StateFrame(mode: 7))
        ..emitState(BikeConnectionState.disconnected);
      await Future<void>.delayed(Duration.zero);
      now = now.add(const Duration(seconds: 5));
      await Future<void>.delayed(const Duration(milliseconds: 600));

      expect(session.state.value, isA<SessionReady>());
      expect(session.streetLegalLocked.value, isFalse);
      expect(session.lastSessionMarker, isNull);
    });

    test(
      'a failed marker read keeps a running lock and writes no mode',
      () async {
        await connectLocking(marker: BikeGatt.sessionLockedMarker);
        expect(session.streetLegalLocked.value, isTrue);
        final before = _configurationWrites(connection).length;
        connection
          ..auxiliaryCounter = 1002
          ..readFrames.add(v1StateFrame(mode: 7))
          ..emitState(BikeConnectionState.disconnected);
        await Future<void>.delayed(Duration.zero);
        now = now.add(const Duration(seconds: 5));
        await Future<void>.delayed(const Duration(milliseconds: 600));

        expect(session.state.value, isA<SessionReady>());
        expect(session.streetLegalLocked.value, isTrue);
        final writes = _configurationWrites(connection).sublist(before);
        expect(writes, isNotEmpty);
        expect(writes.map((w) => w.value[4]), everyElement(7));
        expect(
          writes.map((w) => w.value[5]),
          everyElement(BikeGatt.sessionLockedMarker),
        );
      },
    );

    test('turning the preference on forgets an earlier dropout', () async {
      now = DateTime(2026, 10, 3, 12);
      connection.readFrames.add(v1StateFrame(mode: 7));
      session = createSession(
        setOnConnect: const BikeControlPatch(mode: 1, assist: 3),
        readDiagnosticsOnConnect: false,
        reconnectDelays: const [Duration(milliseconds: 10)],
        streetLegalStockMode: 4,
        counterSampleTimeout: const Duration(milliseconds: 20),
        clock: () => now,
      );
      await session.connect();
      connection.emitNotification([2, 1, 0, 0, 0, 0, 0, 0, 0, 0]);
      await Future<void>.delayed(Duration.zero);

      // A dropout with the preference off.
      connection
        ..readFrames.add(v1StateFrame(mode: 7))
        ..emitState(BikeConnectionState.disconnected);
      await Future<void>.delayed(Duration.zero);
      now = now.add(const Duration(hours: 3));
      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(session.state.value, isA<SessionReady>());

      connection.auxiliaryCounter = 1000;
      session.updateStreetLegalOnQuickRestart(true, stockMode: 4);
      await Future<void>.delayed(const Duration(milliseconds: 50));

      await reconnect(
        offline: const Duration(seconds: 20),
        marker: 0,
        counter: 1008,
      );

      expect(session.streetLegalLocked.value, isTrue);
    });

    test('a marker read that fails once is read again', () async {
      await connectLocking();
      connection
        ..auxiliaryCounter = 1002
        ..readFrames.addAll([
          v1StateFrame(mode: 7),
          // The first read gets four frames that are not the record.
          for (var i = 0; i < 4; i++) v1StateFrame(mode: 7),
          v1HistoryFrame(mode: 7),
        ])
        ..emitState(BikeConnectionState.disconnected);
      await Future<void>.delayed(Duration.zero);
      now = now.add(const Duration(seconds: 5));
      await Future<void>.delayed(const Duration(milliseconds: 600));

      // Marker 1 is a dropout: the lock stays off.
      expect(session.state.value, isA<SessionReady>());
      expect(session.lastSessionMarker, BikeGatt.sessionAppliedMarker);
      expect(session.streetLegalLocked.value, isFalse);
    });

    test('a record shorter than 6 bytes is a failed read', () async {
      final protocol = _FakeConnectedProtocol(
        const BikeConfiguration(light: false, mode: 2, assist: 3),
      )..controlRecord = [0, 0xd1, 0, 0];
      session = createSession(
        readDiagnosticsOnConnect: false,
        connectedProtocol: protocol,
        streetLegalOnQuickRestart: true,
        streetLegalStockMode: 4,
        counterSampleTimeout: const Duration(milliseconds: 20),
      );

      await session.connect();

      expect(session.state.value, isA<SessionReady>());
      expect(session.streetLegalLocked.value, isFalse);
      expect(protocol.controlRecordReads, 2);
    });

    test('a mode choice during the lock write keeps the lock off', () async {
      await connectLocking();
      final gate = Completer<void>();
      connection
        ..configurationWriteGate = gate
        ..configurationWriteGateAfterStarts =
            connection.configurationWriteStarts;

      final lock = session.startStreetLegalLock();
      await Future<void>.delayed(const Duration(milliseconds: 5));
      session.endStreetLegalLock();
      gate.complete();
      connection.configurationWriteGate = null;
      await lock;

      expect(session.streetLegalLocked.value, isFalse);
    });

    test('turning the preference off stops the counter on the bike', () async {
      await connectLocking();
      expect(connection.auxiliaryNotificationsEnabled, isTrue);

      session.updateStreetLegalOnQuickRestart(false, stockMode: 4);
      await Future<void>.delayed(const Duration(milliseconds: 20));

      expect(connection.auxiliaryNotificationsEnabled, isFalse);
    });

    test('a dropout reports the bike on time of the dropout', () async {
      await connectLocking();

      await reconnect(
        offline: const Duration(seconds: 60),
        marker: BikeGatt.sessionAppliedMarker,
        counter: 1020,
        bootWire: 1,
      );

      expect(session.lastSessionMarker, BikeGatt.sessionAppliedMarker);
      expect(session.dropoutOnTime, const Duration(seconds: 20));
    });

    test('startStreetLegalLock writes the stock mode with marker 2', () async {
      await connectLocking();
      expect(session.observed.value?.mode, 1);

      await session.startStreetLegalLock();

      final last = _configurationWrites(connection).last;
      expect(last.value[4], 4);
      expect(last.value[5], BikeGatt.sessionLockedMarker);
      expect(session.observed.value?.mode, 4);
      expect(session.streetLegalLocked.value, isTrue);
      expect(session.state.value, isA<SessionReady>());
    });

    test('a failed lock write leaves the lock off', () async {
      await connectLocking();
      connection.writeError = StateError('write failed');

      await expectLater(
        session.startStreetLegalLock(),
        throwsA(isA<BikeSessionTransportFailure>()),
      );

      expect(session.streetLegalLocked.value, isFalse);
      connection.writeError = null;
    });
  });
}

final class _FakeConnectedProtocol extends BikeProtocolDefinition {
  new(this.configuration);

  final BikeConfiguration configuration;
  int configurationReads = 0;
  final List<BikeConfiguration> configurationWrites = [];
  int rideDataRequests = 0;
  Error? rideDataError;
  List<int>? controlRecord;
  int controlRecordReads = 0;

  @override
  Future<List<int>> readProtocolRecord(
    List<int> selector, {
    bool invalidateRetained = false,
  }) async {
    controlRecordReads++;
    return controlRecord ?? (throw UnsupportedError('No record is set.'));
  }

  @override
  Future<void> requestRideData() async {
    rideDataRequests++;
    if (rideDataError case final error?) {
      throw error;
    }
  }

  @override
  BikeControlPatch? decodeTelemetry(List<int> packet) => null;

  @override
  List<int> get controlHistorySelector => BikeGatt.v1ControlHistorySelector;

  @override
  List<int> encodeConfiguration(
    BikeConfiguration configuration, {
    int marker = BikeGatt.sessionAppliedMarker,
  }) {
    throw UnsupportedError('Writes are overridden in this test.');
  }

  @override
  Future<BikeConfiguration> readConfiguration({
    void Function(int meters)? onOdometer,
  }) async {
    configurationReads++;
    return configuration;
  }

  @override
  Future<List<int>> readHistoryRecord(List<int> selector) {
    throw UnsupportedError('Diagnostics are disabled in this test.');
  }

  @override
  Future<int> readOdometer({required int? cachedMeters}) {
    throw UnsupportedError('Diagnostics are disabled in this test.');
  }

  @override
  void reset() {}

  @override
  Future<void> writeConfiguration(
    BikeConfiguration configuration, {
    int marker = BikeGatt.sessionAppliedMarker,
  }) async {
    configurationWrites.add(configuration);
  }
}

Future<void> _waitUntil(bool Function() condition) async {
  final deadline = DateTime.now().add(const Duration(seconds: 1));
  while (!condition()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('Condition was not reached before the test timeout.');
    }
    await Future<void>.delayed(Duration.zero);
  }
}

bool _sameBytes(List<int> left, List<int> right) {
  if (left.length != right.length) {
    return false;
  }
  for (var index = 0; index < left.length; index++) {
    if (left[index] != right[index]) {
      return false;
    }
  }
  return true;
}

List<CharacteristicWrite> _configurationWrites(FakeBikeConnection connection) =>
    connection.writes
        .where((write) => write.characteristicUuid == BikeGatt.stateRegister)
        .where((write) => write.value[1] != 3)
        .toList();
