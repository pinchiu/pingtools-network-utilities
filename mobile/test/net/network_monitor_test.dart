import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pingtools/core/models.dart';
import 'package:pingtools/core/net/network_monitor.dart';

void main() {
  group('default configuration', () {
    test('ships the eight dashboard watchers in order and pending', () {
      final monitor = createMonitor(FakeNetworkTelemetryAdapter());
      final snapshot = monitor.snapshot;

      expect(snapshot.watchers, hasLength(8));
      expect(snapshot.watchers.map((watcher) => watcher.code), <String>[
        'CF',
        'GO',
        'GH',
        'DH',
        'NP',
        'MS',
        'AW',
        'CG',
      ]);
      expect(snapshot.watchers.map((watcher) => watcher.name), <String>[
        'Cloudflare',
        'Google',
        'GitHub',
        'Docker Hub',
        'npm',
        'Microsoft',
        'AWS',
        'ChatGPT',
      ]);
      expect(snapshot.watchers.map((watcher) => watcher.host), <String>[
        '1.1.1.1',
        '8.8.8.8',
        'github.com',
        'hub.docker.com',
        'registry.npmjs.org',
        'microsoft.com',
        'aws.amazon.com',
        'chatgpt.com',
      ]);
      expect(snapshot.watchers.every((watcher) => watcher.port == 443), isTrue);
      expect(
        snapshot.watchers.every(
          (watcher) => watcher.state == WatcherState.pending,
        ),
        isTrue,
      );
      expect(snapshot.subnetActivity, hasLength(256));
      expect(snapshot.subnetActivity.every((value) => value == 0), isTrue);
      expect(snapshot.signalHistory, isEmpty);
      expect(snapshot.trafficHistory, isEmpty);
      expect(snapshot.loading, isFalse);
      expect(monitor.isRunning, isFalse);
    });

    test('classifies RTT boundary values', () {
      expect(NetworkMonitor.stateForRtt(null), WatcherState.offline);
      expect(NetworkMonitor.stateForRtt(-0.1), WatcherState.offline);
      expect(NetworkMonitor.stateForRtt(double.nan), WatcherState.offline);
      expect(NetworkMonitor.stateForRtt(0), WatcherState.online);
      expect(NetworkMonitor.stateForRtt(150), WatcherState.online);
      expect(NetworkMonitor.stateForRtt(150.01), WatcherState.slow);
    });

    test('classifies non-finite RTTs as offline', () {
      expect(NetworkMonitor.stateForRtt(double.infinity), WatcherState.offline);
      expect(
        NetworkMonitor.stateForRtt(double.negativeInfinity),
        WatcherState.offline,
      );
    });

    test('exposes an immutable snapshot view', () {
      final monitor = createMonitor(FakeNetworkTelemetryAdapter());
      final snapshot = monitor.snapshot;

      expect(() => snapshot.watchers.clear(), throwsUnsupportedError);
      expect(
        () => snapshot.signalHistory.add(
          const SignalSample(timestampMs: 1, wifiPercent: 50),
        ),
        throwsUnsupportedError,
      );
      expect(() => snapshot.subnetActivity[0] = 1, throwsUnsupportedError);
    });
  });

  group('refresh', () {
    test('publishes topology, telemetry and watcher states', () async {
      final adapter = FakeNetworkTelemetryAdapter();
      adapter.latencies.addAll(<String, double?>{
        '192.168.1.1': 4.2,
        '1.1.1.1': 23.0,
        '8.8.8.8': 150.0,
        'github.com': 61.0,
        'hub.docker.com': null,
        'registry.npmjs.org': 149.0,
        'microsoft.com': 151.0,
        'aws.amazon.com': 200.0,
        'chatgpt.com': null,
      });
      final monitor = createMonitor(adapter);

      await monitor.refresh();

      final snapshot = monitor.snapshot;
      expect(snapshot.loading, isFalse);
      expect(snapshot.connection?.localIpv4, '192.168.1.100');
      expect(snapshot.publicInfo?.ip, '203.0.113.5');
      expect(snapshot.deviceName, 'Pixel 8');
      expect(snapshot.gatewayRttMs, 4.2);
      expect(snapshot.internetRttMs, 23.0);
      expect(snapshot.wifiLabel, 'Home Wi-Fi 5G');
      expect(snapshot.wifiPercent, 84);
      expect(snapshot.cellularLabel, 'T-Mobile');
      expect(snapshot.cellularPercent, 62);

      final byCode = <String, ServiceWatcher>{
        for (final watcher in snapshot.watchers) watcher.code: watcher,
      };
      expect(byCode['CF']!.state, WatcherState.online);
      expect(byCode['CF']!.rttMs, 23.0);
      expect(byCode['GO']!.state, WatcherState.online);
      expect(byCode['GO']!.rttMs, 150.0);
      expect(byCode['GH']!.state, WatcherState.online);
      expect(byCode['GH']!.rttMs, 61.0);
      expect(byCode['DH']!.state, WatcherState.offline);
      expect(byCode['DH']!.rttMs, isNull);
      expect(byCode['NP']!.state, WatcherState.online);
      expect(byCode['MS']!.state, WatcherState.slow);
      expect(byCode['MS']!.rttMs, 151.0);
      expect(byCode['AW']!.state, WatcherState.slow);
      expect(byCode['CG']!.state, WatcherState.offline);
      expect(byCode['CG']!.rttMs, isNull);

      expect(
        adapter.probedHosts,
        containsAll(<String>[
          '192.168.1.1:80',
          '1.1.1.1:443',
          '8.8.8.8:443',
          'github.com:443',
          'hub.docker.com:443',
          'registry.npmjs.org:443',
          'microsoft.com:443',
          'aws.amazon.com:443',
          'chatgpt.com:443',
        ]),
      );
      // One probe for the topology and one for the CF watcher.
      expect(
        adapter.probedHosts.where((host) => host == '1.1.1.1:443').length,
        2,
      );
      expect(adapter.connectionCalls, 1);
      expect(adapter.telemetryCalls, 1);
      expect(adapter.publicCalls, 1);
      expect(adapter.subnetCalls, 1);
    });

    test(
      'falls back to connection signal details when telemetry omits them',
      () async {
        final adapter = FakeNetworkTelemetryAdapter();
        adapter.telemetry = const NetworkTelemetry(timestampMs: 2000);
        final monitor = createMonitor(adapter);

        await monitor.refresh();

        final snapshot = monitor.snapshot;
        expect(snapshot.wifiLabel, 'Home Wi-Fi 5G');
        expect(snapshot.wifiPercent, 72);
        expect(snapshot.cellularLabel, 'T-Mobile');
        expect(snapshot.cellularPercent, 62);
        expect(snapshot.deviceName, 'Pixel 8');
        expect(snapshot.signalHistory, hasLength(1));
        expect(snapshot.signalHistory.single.wifiPercent, isNull);
        expect(snapshot.signalHistory.single.cellularPercent, isNull);
        expect(snapshot.trafficHistory, isEmpty);
      },
    );

    test('clears stale watcher RTTs when a later probe fails', () async {
      final adapter = FakeNetworkTelemetryAdapter();
      adapter.latencies['github.com'] = 42.0;
      final monitor = createMonitor(adapter);

      await monitor.refresh();
      var watcher = monitor.snapshot.watchers.firstWhere(
        (candidate) => candidate.code == 'GH',
      );
      expect(watcher.state, WatcherState.online);
      expect(watcher.rttMs, 42.0);

      adapter.latencies['github.com'] = null;
      await monitor.refresh();
      watcher = monitor.snapshot.watchers.firstWhere(
        (candidate) => candidate.code == 'GH',
      );
      expect(watcher.state, WatcherState.offline);
      expect(watcher.rttMs, isNull);
    });

    test('throttles public-IP lookups to publicInfoInterval', () async {
      final adapter = FakeNetworkTelemetryAdapter();
      final monitor = createMonitor(adapter);

      await monitor.refresh();
      await monitor.refresh();

      expect(adapter.publicCalls, 1);
    });

    test(
      'surfaces public-IP errors while retaining the last good result',
      () async {
        final adapter = FakeNetworkTelemetryAdapter();
        final monitor = createMonitor(
          adapter,
          publicInfoInterval: Duration.zero,
        );

        await monitor.refresh();
        expect(monitor.snapshot.publicInfo?.ip, '203.0.113.5');

        adapter.publicInfo = const PublicIpInfo(error: 'geo unavailable');
        await monitor.refresh();
        expect(monitor.snapshot.publicError, 'geo unavailable');
        expect(monitor.snapshot.publicInfo?.ip, '203.0.113.5');

        adapter.publicInfo = const PublicIpInfo(ip: '198.51.100.7');
        await monitor.refresh();
        expect(monitor.snapshot.publicError, isNull);
        expect(monitor.snapshot.publicInfo?.ip, '198.51.100.7');
      },
    );

    test('survives connection, telemetry, probe and subnet failures', () async {
      final adapter = FakeNetworkTelemetryAdapter();
      final monitor = createMonitor(
        adapter,
        subnetSweepInterval: Duration.zero,
      );

      await monitor.refresh();
      final signals = monitor.snapshot.signalHistory.length;
      final traffic = monitor.snapshot.trafficHistory.length;

      adapter.throwConnection = true;
      adapter.throwTelemetry = true;
      adapter.throwLatency = true;
      adapter.throwSubnet = true;
      await monitor.refresh();

      final snapshot = monitor.snapshot;
      expect(snapshot.loading, isFalse);
      expect(snapshot.connection?.localIpv4, '192.168.1.100');
      expect(snapshot.connectionError, contains('connection failed'));
      expect(snapshot.gatewayRttMs, isNull);
      expect(snapshot.internetRttMs, isNull);
      expect(
        snapshot.watchers.every(
          (watcher) => watcher.state == WatcherState.offline,
        ),
        isTrue,
      );
      expect(
        snapshot.watchers.every((watcher) => watcher.rttMs == null),
        isTrue,
      );
      expect(snapshot.signalHistory, hasLength(signals));
      expect(snapshot.trafficHistory, hasLength(traffic));
    });

    test('coalesces overlapping refresh calls into one adapter pass', () async {
      final adapter = FakeNetworkTelemetryAdapter();
      final gate = Completer<NetworkTelemetry>();
      adapter.telemetryGate = gate;
      final monitor = createMonitor(adapter);

      final first = monitor.refresh();
      final second = monitor.refresh();
      expect(identical(first, second), isTrue);

      await pumpEventQueue();
      expect(adapter.connectionCalls, 1);
      expect(adapter.telemetryCalls, 1);

      gate.complete(adapter.telemetry);
      await first;

      expect(monitor.snapshot.loading, isFalse);
      expect(monitor.snapshot.signalHistory, hasLength(1));
    });

    test(
      'a listener that refreshes during loading joins the same pass',
      () async {
        final adapter = FakeNetworkTelemetryAdapter();
        final gate = Completer<NetworkTelemetry>();
        adapter.telemetryGate = gate;
        final monitor = createMonitor(adapter);

        Future<void>? nested;
        monitor.addListener(() {
          nested ??= monitor.refresh();
        });

        final first = monitor.refresh();
        expect(nested, isNotNull);
        expect(identical(nested, first), isTrue);

        gate.complete(adapter.telemetry);
        await first;

        expect(adapter.connectionCalls, 1);
        expect(adapter.telemetryCalls, 1);
        expect(monitor.snapshot.loading, isFalse);
      },
    );

    test('recovers from a connection failure on the next refresh', () async {
      final adapter = FakeNetworkTelemetryAdapter();
      adapter.throwConnection = true;
      final monitor = createMonitor(adapter);

      await monitor.refresh();
      expect(monitor.snapshot.connectionError, contains('connection failed'));
      expect(monitor.snapshot.connection, isNull);

      adapter.throwConnection = false;
      await monitor.refresh();
      expect(monitor.snapshot.connectionError, isNull);
      expect(monitor.snapshot.connection?.localIpv4, '192.168.1.100');
    });
  });

  group('signal history', () {
    test('caps the buffer at the newest 40 samples', () async {
      final adapter = FakeNetworkTelemetryAdapter();
      final monitor = createMonitor(adapter);

      for (var i = 1; i <= 45; i++) {
        adapter.telemetry = NetworkTelemetry(
          timestampMs: i * 1000,
          wifiSignalPercent: i,
          cellularSignalPercent: 100 - i,
          rxBytes: i * 1000,
          txBytes: i * 500,
        );
        await monitor.refresh();
      }

      final history = monitor.snapshot.signalHistory;
      expect(history, hasLength(40));
      expect(history.first.timestampMs, 6000);
      expect(history.first.wifiPercent, 6);
      expect(history.first.cellularPercent, 94);
      expect(history.last.timestampMs, 45000);
      expect(history.last.wifiPercent, 45);
      expect(history.last.cellularPercent, 55);
    });
  });

  group('traffic history', () {
    test(
      'converts counters to rates, clamps resets and skips unknowns',
      () async {
        final adapter = FakeNetworkTelemetryAdapter();
        final monitor = createMonitor(adapter);

        adapter.telemetry = const NetworkTelemetry(
          timestampMs: 1000,
          rxBytes: 1000,
          txBytes: 500,
        );
        await monitor.refresh();
        var sample = monitor.snapshot.trafficHistory.single;
        expect(sample.downBytesPerSec, 0);
        expect(sample.upBytesPerSec, 0);
        expect(monitor.snapshot.currentDownBps, 0);
        expect(monitor.snapshot.currentUpBps, 0);

        adapter.telemetry = const NetworkTelemetry(
          timestampMs: 3000,
          rxBytes: 5000,
          txBytes: 2500,
        );
        await monitor.refresh();
        sample = monitor.snapshot.trafficHistory.last;
        expect(sample.downBytesPerSec, 2000);
        expect(sample.upBytesPerSec, 1000);
        expect(monitor.snapshot.currentDownBps, 2000);
        expect(monitor.snapshot.currentUpBps, 1000);

        // Both cumulative counters went backwards: a reset, not negative speed.
        adapter.telemetry = const NetworkTelemetry(
          timestampMs: 4000,
          rxBytes: 100,
          txBytes: 50,
        );
        await monitor.refresh();
        sample = monitor.snapshot.trafficHistory.last;
        expect(sample.downBytesPerSec, 0);
        expect(sample.upBytesPerSec, 0);

        // Rx reset while Tx kept growing: clamp only the reset direction.
        adapter.telemetry = const NetworkTelemetry(
          timestampMs: 5000,
          rxBytes: 50,
          txBytes: 1050,
        );
        await monitor.refresh();
        sample = monitor.snapshot.trafficHistory.last;
        expect(sample.downBytesPerSec, 0);
        expect(sample.upBytesPerSec, 1000);

        // Unknown counters are skipped and must not move the baseline.
        final countBeforeUnknown = monitor.snapshot.trafficHistory.length;
        adapter.telemetry = const NetworkTelemetry(
          timestampMs: 6000,
          rxBytes: -1,
          txBytes: -1,
        );
        await monitor.refresh();
        expect(monitor.snapshot.trafficHistory, hasLength(countBeforeUnknown));

        adapter.telemetry = const NetworkTelemetry(
          timestampMs: 7000,
          rxBytes: 150,
          txBytes: 1150,
        );
        await monitor.refresh();
        sample = monitor.snapshot.trafficHistory.last;
        // The skipped sample at 6000 does not move the baseline, so these
        // 100-byte deltas are averaged over the full two seconds since 5000.
        expect(sample.downBytesPerSec, 50);
        expect(sample.upBytesPerSec, 50);
        expect(sample.timestampMs, 7000);
      },
    );

    test('caps the buffer at the newest 40 samples', () async {
      final adapter = FakeNetworkTelemetryAdapter();
      final monitor = createMonitor(adapter);

      for (var i = 1; i <= 45; i++) {
        adapter.telemetry = NetworkTelemetry(
          timestampMs: i * 1000,
          rxBytes: i * 1000,
          txBytes: i * 500,
        );
        await monitor.refresh();
      }

      final history = monitor.snapshot.trafficHistory;
      expect(history, hasLength(40));
      expect(history.first.timestampMs, 6000);
      expect(history.last.timestampMs, 45000);
      expect(history.last.downBytesPerSec, 1000);
      expect(history.last.upBytesPerSec, 500);
    });

    test('clamps non-positive elapsed time to one second', () async {
      final adapter = FakeNetworkTelemetryAdapter();
      final monitor = createMonitor(adapter);

      adapter.telemetry = const NetworkTelemetry(
        timestampMs: 1000,
        rxBytes: 1000,
        txBytes: 1000,
      );
      await monitor.refresh();

      // Same millisecond: divide by one second instead of infinity.
      adapter.telemetry = const NetworkTelemetry(
        timestampMs: 1000,
        rxBytes: 3000,
        txBytes: 3000,
      );
      await monitor.refresh();
      var sample = monitor.snapshot.trafficHistory.last;
      expect(sample.downBytesPerSec, 2000);
      expect(sample.upBytesPerSec, 2000);

      // A backwards clock is treated the same way.
      adapter.telemetry = const NetworkTelemetry(
        timestampMs: 500,
        rxBytes: 4000,
        txBytes: 4000,
      );
      await monitor.refresh();
      sample = monitor.snapshot.trafficHistory.last;
      expect(sample.downBytesPerSec, 1000);
      expect(sample.upBytesPerSec, 1000);
    });
  });

  group('subnet matrix', () {
    test(
      'marks active octets and decays previous cells on each sweep',
      () async {
        final adapter = FakeNetworkTelemetryAdapter();
        final monitor = createMonitor(
          adapter,
          subnetSweepInterval: Duration.zero,
        );

        // Local .100 and gateway .1 are always marked, even though the sampler
        // only reported .10 and .20.
        await monitor.refresh();
        var cells = monitor.snapshot.subnetActivity;
        expect(cells, hasLength(256));
        expect(cells[10], 1.0);
        expect(cells[20], 1.0);
        expect(cells[1], 1.0);
        expect(cells[100], 1.0);
        expect(cells[5], 0.0);
        expect(monitor.snapshot.activeSubnetHosts, 4);
        expect(adapter.lastSubnetLocalIp, '192.168.1.100');
        expect(adapter.lastSubnetGateway, '192.168.1.1');

        adapter.activeOctets = <int>{10};
        await monitor.refresh();
        cells = monitor.snapshot.subnetActivity;
        expect(cells[10], 1.0);
        expect(cells[20], closeTo(0.55, 1e-9));
        expect(cells[1], 1.0);
        expect(cells[100], 1.0);
        expect(monitor.snapshot.activeSubnetHosts, 3);

        adapter.activeOctets = <int>{};
        await monitor.refresh();
        cells = monitor.snapshot.subnetActivity;
        expect(cells[10], closeTo(0.55, 1e-9));
        expect(cells[20], closeTo(0.3025, 1e-9));
        // Local and gateway remain active even with an empty sampler result.
        expect(cells[1], 1.0);
        expect(cells[100], 1.0);
        expect(monitor.snapshot.activeSubnetHosts, 2);
      },
    );

    test('ignores octets outside the matrix', () async {
      final adapter = FakeNetworkTelemetryAdapter();
      adapter.activeOctets = <int>{-1, 256, 42};
      final monitor = createMonitor(
        adapter,
        subnetSweepInterval: Duration.zero,
      );

      await monitor.refresh();

      final cells = monitor.snapshot.subnetActivity;
      expect(cells[42], 1.0);
      expect(cells[0], 0.0);
      expect(cells[255], 0.0);
      // .42 plus local .100 and gateway .1.
      expect(monitor.snapshot.activeSubnetHosts, 3);
    });
  });

  group('lifecycle', () {
    test(
      'start is idempotent and stop/dispose cancel the only timer',
      () async {
        final adapter = FakeNetworkTelemetryAdapter();
        final timers = <RecordingTimer>[];
        final monitor = createMonitor(
          adapter,
          timerFactory: (duration, callback) {
            final timer = RecordingTimer(duration, callback);
            timers.add(timer);
            return timer;
          },
        );

        monitor.start();
        await monitor.refresh();
        expect(timers, hasLength(1));
        expect(timers.single.duration, const Duration(seconds: 4));
        expect(timers.single.isActive, isTrue);
        expect(monitor.isRunning, isTrue);

        monitor.start();
        expect(timers, hasLength(1));

        final callsBeforeStop = adapter.totalCalls;
        monitor.stop();
        expect(monitor.isRunning, isFalse);
        expect(timers.single.isActive, isFalse);

        timers.single.fire();
        await pumpEventQueue();
        expect(adapter.totalCalls, callsBeforeStop);

        monitor.start();
        expect(timers, hasLength(2));
        monitor.dispose();
        expect(timers.every((timer) => !timer.isActive), isTrue);
        expect(monitor.isRunning, isFalse);

        final callsAfterDispose = adapter.totalCalls;
        await monitor.refresh();
        await pumpEventQueue();
        expect(adapter.totalCalls, callsAfterDispose);
      },
    );

    test('discards an in-flight refresh that finishes after dispose', () async {
      final adapter = FakeNetworkTelemetryAdapter();
      final gate = Completer<NetworkTelemetry>();
      adapter.telemetryGate = gate;
      final monitor = createMonitor(adapter);

      var notifications = 0;
      monitor.addListener(() {
        notifications++;
      });

      final refresh = monitor.refresh();
      await pumpEventQueue();
      expect(adapter.telemetryCalls, 1);

      final notificationsBeforeDispose = notifications;
      monitor.dispose();
      // Cancelling the in-flight loading state must not wake a tearing-down
      // widget.
      expect(notifications, notificationsBeforeDispose);
      final notificationsAtDispose = notifications;
      expect(monitor.snapshot.loading, isFalse);

      gate.complete(adapter.telemetry);
      await refresh;
      await pumpEventQueue();

      expect(notifications, notificationsAtDispose);
      expect(monitor.snapshot.loading, isFalse);
      expect(monitor.snapshot.signalHistory, isEmpty);
    });

    test('stop discards an in-flight refresh and clears loading', () async {
      final adapter = FakeNetworkTelemetryAdapter();
      final gate = Completer<NetworkTelemetry>();
      adapter.telemetryGate = gate;
      final monitor = createMonitor(adapter);

      final refresh = monitor.refresh();
      await pumpEventQueue();
      expect(monitor.snapshot.loading, isTrue);
      expect(adapter.telemetryCalls, 1);

      monitor.stop();
      expect(monitor.snapshot.loading, isFalse);
      expect(monitor.isRunning, isFalse);

      gate.complete(adapter.telemetry);
      await refresh;
      await pumpEventQueue();

      expect(monitor.snapshot.loading, isFalse);
      expect(monitor.snapshot.signalHistory, isEmpty);
    });
  });

  group('platform adapter', () {
    test('measures latency against an open loopback TCP port', () async {
      final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(server.close);
      server.listen((socket) => socket.destroy());

      final rtt = await const PlatformNetworkTelemetryAdapter().probeLatency(
        InternetAddress.loopbackIPv4.address,
        port: server.port,
        timeout: const Duration(milliseconds: 500),
      );

      expect(rtt, isNotNull);
      expect(rtt, greaterThanOrEqualTo(0));
    });
  });
}

NetworkMonitor createMonitor(
  FakeNetworkTelemetryAdapter adapter, {
  Duration subnetSweepInterval = const Duration(hours: 1),
  Duration publicInfoInterval = const Duration(hours: 1),
  NetworkMonitorTimerFactory? timerFactory,
}) {
  final monitor = NetworkMonitor(
    adapter: adapter,
    subnetSweepInterval: subnetSweepInterval,
    publicInfoInterval: publicInfoInterval,
    timerFactory: timerFactory,
  );
  addTearDown(monitor.dispose);
  return monitor;
}

class FakeNetworkTelemetryAdapter implements NetworkTelemetryAdapter {
  ConnectionInfo connection = const ConnectionInfo(
    connectionType: 'Wi-Fi',
    localIpv4: '192.168.1.100',
    prefixLength: 24,
    gateway: '192.168.1.1',
    wifi: WifiDetails(ssid: 'Home Wi-Fi 5G', signalPercent: 72),
    mobileOperator: 'T-Mobile',
    cellularSignalPercent: 62,
    deviceName: 'Pixel 8',
  );

  NetworkTelemetry telemetry = const NetworkTelemetry(
    timestampMs: 1000,
    deviceName: 'Pixel 8',
    wifiSsid: 'Home Wi-Fi 5G',
    wifiSignalPercent: 84,
    mobileOperator: 'T-Mobile',
    cellularSignalPercent: 62,
    rxBytes: 1000,
    txBytes: 500,
  );

  PublicIpInfo publicInfo = const PublicIpInfo(
    ip: '203.0.113.5',
    isp: 'Example ISP',
  );

  final Map<String, double?> latencies = <String, double?>{};
  Set<int> activeOctets = <int>{10, 20};

  bool throwConnection = false;
  bool throwTelemetry = false;
  bool throwLatency = false;
  bool throwSubnet = false;

  Completer<NetworkTelemetry>? telemetryGate;

  int connectionCalls = 0;
  int telemetryCalls = 0;
  int publicCalls = 0;
  int latencyCalls = 0;
  int subnetCalls = 0;

  final List<String> probedHosts = <String>[];
  String? lastSubnetLocalIp;
  String? lastSubnetGateway;

  int get totalCalls =>
      connectionCalls +
      telemetryCalls +
      publicCalls +
      latencyCalls +
      subnetCalls;

  @override
  Future<ConnectionInfo> connectionInfo() async {
    connectionCalls++;
    if (throwConnection) throw StateError('connection failed');
    return connection;
  }

  @override
  Future<NetworkTelemetry> networkTelemetry() async {
    telemetryCalls++;
    if (throwTelemetry) throw StateError('telemetry failed');
    final gate = telemetryGate;
    if (gate != null) return gate.future;
    return telemetry;
  }

  @override
  Future<PublicIpInfo> publicIp() async {
    publicCalls++;
    return publicInfo;
  }

  @override
  Future<double?> probeLatency(
    String host, {
    int port = 443,
    Duration timeout = const Duration(milliseconds: 900),
  }) async {
    latencyCalls++;
    probedHosts.add('$host:$port');
    if (throwLatency) throw StateError('probe failed');
    return latencies[host];
  }

  @override
  Future<Set<int>> sampleActiveSubnetOctets({
    String? localIp,
    String? gateway,
    Duration timeout = const Duration(milliseconds: 150),
    int concurrency = 48,
  }) async {
    subnetCalls++;
    lastSubnetLocalIp = localIp;
    lastSubnetGateway = gateway;
    if (throwSubnet) throw StateError('subnet failed');
    return Set<int>.of(activeOctets);
  }
}

/// A [Timer] that never runs on its own, so tests can prove cancellation
/// without waiting for wall-clock time.
class RecordingTimer implements Timer {
  RecordingTimer(this.duration, this._callback);

  final Duration duration;
  final void Function() _callback;
  bool _active = true;
  int _tick = 0;

  @override
  bool get isActive => _active;

  @override
  int get tick => _tick;

  @override
  void cancel() {
    _active = false;
  }

  void fire() {
    if (!_active) return;
    _tick++;
    _callback();
  }
}
