import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:pingtools/core/models.dart';
import 'package:pingtools/core/native_bridge.dart';
import 'package:pingtools/core/net/concurrent_pool.dart';
import 'package:pingtools/core/net/geo_engine.dart';
import 'package:pingtools/core/util/format.dart';

/// The platform seam used by [NetworkMonitor].
///
/// Everything the dashboard needs from the outside world is expressed here:
/// bridge snapshots, public geo data, one-shot latency probes and a cheap
/// last-octet sweep for the subnet activity matrix. Tests implement this with
/// a deterministic fake; production uses [PlatformNetworkTelemetryAdapter].
abstract class NetworkTelemetryAdapter {
  /// Current Wi-Fi / cellular / LAN details from the native bridge.
  Future<ConnectionInfo> connectionInfo();

  /// One timestamped live telemetry sample (signal + traffic counters).
  Future<NetworkTelemetry> networkTelemetry();

  /// Public IP geolocation.
  Future<PublicIpInfo> publicIp();

  /// Measures reachability latency to [host], preferably with a TCP connect
  /// and an ICMP fallback. Returns null when the host did not answer.
  Future<double?> probeLatency(
    String host, {
    int port = 443,
    Duration timeout = const Duration(milliseconds: 900),
  });

  /// Quick sweep of the local IPv4 `/24`, returning the last octet of every
  /// host that answered. Implementations should always include the local and
  /// gateway octets when they can determine them.
  Future<Set<int>> sampleActiveSubnetOctets({
    String? localIp,
    String? gateway,
    Duration timeout = const Duration(milliseconds: 150),
    int concurrency = 48,
  });
}

/// Production adapter: native bridge, GeoEngine and small socket probes.
class PlatformNetworkTelemetryAdapter implements NetworkTelemetryAdapter {
  const PlatformNetworkTelemetryAdapter();

  static const List<int> _lanProbePorts = <int>[443, 80];
  static const Duration _icmpTimeout = Duration(seconds: 2);

  static final RegExp _icmpTimePattern = RegExp(
    r'time[=<]\s*([0-9]+(?:\.[0-9]+)?)\s*ms',
  );

  @override
  Future<ConnectionInfo> connectionInfo() => NativeBridge.connectionInfo();

  @override
  Future<NetworkTelemetry> networkTelemetry() =>
      NativeBridge.networkTelemetry();

  @override
  Future<PublicIpInfo> publicIp() => GeoEngine.publicIp();

  @override
  Future<double?> probeLatency(
    String host, {
    int port = 443,
    Duration timeout = const Duration(milliseconds: 900),
  }) async {
    final tcp = await _tcpLatency(host, port, timeout);
    if (tcp != null) return tcp;
    return _icmpLatency(host);
  }

  @override
  Future<Set<int>> sampleActiveSubnetOctets({
    String? localIp,
    String? gateway,
    Duration timeout = const Duration(milliseconds: 150),
    int concurrency = 48,
  }) async {
    var effectiveLocal = localIp;
    var effectiveGateway = gateway;

    // The first dashboard refresh may race the connection read, so fall back
    // to one bridge call rather than scanning an unknown network.
    if (effectiveLocal == null) {
      try {
        final info = await NativeBridge.connectionInfo();
        effectiveLocal = info.localIpv4;
        effectiveGateway ??= info.gateway;
      } catch (_) {
        // Leave the sweep empty; the monitor still marks local/gateway.
      }
    }

    final active = <int>{};
    final gatewayValue = ipv4ToInt(effectiveGateway ?? '');
    if (gatewayValue != null) active.add(gatewayValue & 0xFF);

    final localValue = ipv4ToInt(effectiveLocal ?? '');
    if (localValue == null) return active;

    final localOctet = localValue & 0xFF;
    final prefix = localValue & 0xFFFFFF00;
    active.add(localOctet);

    final hosts = <String>[
      for (var octet = 1; octet <= 254; octet++)
        if (octet != localOctet) intToIpv4(prefix | octet),
    ];

    try {
      await ConcurrentPool.run<String, bool>(
        items: hosts,
        concurrency: concurrency,
        isCanceled: () => false,
        worker: (host) => _hostAlive(host, timeout),
        onResult: (host, alive, _) {
          if (!alive) return;
          final value = ipv4ToInt(host);
          if (value != null) active.add(value & 0xFF);
        },
      );
    } catch (_) {
      // A failed sweep is a normal state; return what was discovered so far.
    }
    return active;
  }

  /// A refused TCP connection still proves the host is alive, so the sampler
  /// treats `ECONNREFUSED` as a positive discovery.
  static Future<bool> _hostAlive(String ip, Duration timeout) async {
    for (final port in _lanProbePorts) {
      final result = await _tcpProbe(ip, port, timeout);
      if (result != _TcpProbeResult.failed) return true;
    }
    return false;
  }

  static Future<_TcpProbeResult> _tcpProbe(
    String host,
    int port,
    Duration timeout,
  ) async {
    Socket? socket;
    final connect = Socket.connect(host, port, timeout: timeout);
    try {
      socket = await connect;
      return _TcpProbeResult.open;
    } on SocketException catch (error) {
      unawaited(_destroyLate(connect));
      return _isConnectionRefused(error)
          ? _TcpProbeResult.refused
          : _TcpProbeResult.failed;
    } catch (_) {
      unawaited(_destroyLate(connect));
      return _TcpProbeResult.failed;
    } finally {
      socket?.destroy();
    }
  }

  static Future<double?> _tcpLatency(
    String host,
    int port,
    Duration timeout,
  ) async {
    final stopwatch = Stopwatch()..start();
    Socket? socket;
    final connect = Socket.connect(host, port, timeout: timeout);
    try {
      socket = await connect;
      stopwatch.stop();
      return stopwatch.elapsedMicroseconds / 1000.0;
    } catch (_) {
      unawaited(_destroyLate(connect));
      return null;
    } finally {
      socket?.destroy();
    }
  }

  /// If a connect resolves after its timeout, close the late socket so the
  /// sampler cannot leak file descriptors.
  static Future<void> _destroyLate(Future<Socket> connect) {
    return connect.then<void>(
      (socket) => socket.destroy(),
      onError: (Object _) {},
    );
  }

  static bool _isConnectionRefused(SocketException error) {
    final code = error.osError?.errorCode;
    if (code == 111 || code == 61 || code == 10061) return true;
    return error.message.toLowerCase().contains('refused');
  }

  static Future<double?> _icmpLatency(String host) async {
    for (final executable in const <String>['/system/bin/ping', 'ping']) {
      try {
        final result = await Process.run(executable, <String>[
          '-c',
          '1',
          '-W',
          '1',
          host,
        ]).timeout(_icmpTimeout);
        if (result.exitCode != 0) continue;
        final match = _icmpTimePattern.firstMatch('${result.stdout}');
        if (match == null) continue;
        final value = double.tryParse(match.group(1)!);
        if (value != null && value >= 0) return value;
      } catch (_) {
        // Try the other ping binary, then give up.
      }
    }
    return null;
  }
}

enum _TcpProbeResult { open, refused, failed }

/// Creates the periodic timer used by [NetworkMonitor].
///
/// This is only a test seam: production always uses [Timer.periodic], while
/// tests record every timer so they can prove that `stop()`/`dispose()` leave
/// nothing pending.
typedef NetworkMonitorTimerFactory = Timer Function(
  Duration duration,
  void Function() callback,
);

/// Live network telemetry engine behind the dashboard.
///
/// The monitor owns four rolling views:
///
/// * topology latency (gateway + internet) and eight service watchers,
/// * a 40-point Wi-Fi / cellular signal history,
/// * a 40-point Rx/Tx traffic history derived from cumulative counters,
/// * a 256-cell subnet activity matrix with a 0.55 per-sweep decay.
///
/// Public surface is intentionally small: [start], [stop], [refresh],
/// [dispose] and [snapshot]. Everything else stays inside the module.
class NetworkMonitor extends ChangeNotifier {
  NetworkMonitor({
    NetworkTelemetryAdapter? adapter,
    List<ServiceWatcher>? watchers,
    this.refreshInterval = const Duration(seconds: 4),
    this.subnetSweepInterval = const Duration(seconds: 30),
    this.publicInfoInterval = const Duration(minutes: 10),
    this.probeTimeout = const Duration(milliseconds: 900),
    NetworkMonitorTimerFactory? timerFactory,
  }) : _adapter = adapter ?? const PlatformNetworkTelemetryAdapter(),
       _watchers = List<ServiceWatcher>.of(watchers ?? defaultWatchers),
       _timerFactory = timerFactory ?? _defaultTimerFactory {
    _snapshot = _buildSnapshot();
  }

  static Timer _defaultTimerFactory(
    Duration duration,
    void Function() callback,
  ) => Timer.periodic(duration, (_) => callback());

  /// The eight always-on dashboard watchers.
  static const List<ServiceWatcher> defaultWatchers = <ServiceWatcher>[
    ServiceWatcher(code: 'CF', name: 'Cloudflare', host: '1.1.1.1', port: 443),
    ServiceWatcher(code: 'GO', name: 'Google', host: '8.8.8.8', port: 443),
    ServiceWatcher(code: 'GH', name: 'GitHub', host: 'github.com', port: 443),
    ServiceWatcher(
      code: 'DH',
      name: 'Docker Hub',
      host: 'hub.docker.com',
      port: 443,
    ),
    ServiceWatcher(
      code: 'NP',
      name: 'npm',
      host: 'registry.npmjs.org',
      port: 443,
    ),
    ServiceWatcher(
      code: 'MS',
      name: 'Microsoft',
      host: 'microsoft.com',
      port: 443,
    ),
    ServiceWatcher(code: 'AW', name: 'AWS', host: 'aws.amazon.com', port: 443),
    ServiceWatcher(code: 'CG', name: 'ChatGPT', host: 'chatgpt.com', port: 443),
  ];

  /// RTT at or below this value is `online`; anything above is `slow`.
  static const double slowRttThresholdMs = 150.0;

  /// Number of samples retained by the signal and traffic histories.
  static const int historyLimit = 40;

  /// Number of cells in the subnet activity matrix.
  static const int subnetCellCount = 256;

  /// Multiplier applied to every cell on each subsequent subnet sweep.
  static const double subnetDecay = 0.55;

  static const String _internetProbeHost = '1.1.1.1';
  static const int _internetProbePort = 443;
  static const int _gatewayProbePort = 80;

  final NetworkTelemetryAdapter _adapter;
  final NetworkMonitorTimerFactory _timerFactory;

  /// How often the periodic loop refreshes telemetry and watchers.
  final Duration refreshInterval;

  /// Minimum time between subnet sweeps.
  final Duration subnetSweepInterval;

  /// Minimum time between public-IP lookups.
  final Duration publicInfoInterval;

  /// Per-host latency budget handed to the adapter.
  final Duration probeTimeout;

  final List<SignalSample> _signalHistory = <SignalSample>[];
  final List<TrafficSample> _trafficHistory = <TrafficSample>[];
  final List<double> _subnetActivity = List<double>.filled(
    subnetCellCount,
    0.0,
  );

  late DashboardSnapshot _snapshot;
  List<ServiceWatcher> _watchers;

  Timer? _timer;
  Future<void>? _refreshing;
  bool _disposed = false;
  bool _loading = false;
  int _session = 0;

  ConnectionInfo? _connection;
  PublicIpInfo? _publicInfo;
  String? _deviceName;
  double? _gatewayRttMs;
  double? _internetRttMs;
  String? _wifiLabel;
  int? _wifiPercent;
  String? _cellularLabel;
  int? _cellularPercent;
  double _currentDownBps = 0;
  double _currentUpBps = 0;
  String? _connectionError;
  String? _publicError;

  int? _lastRxBytes;
  int? _lastTxBytes;
  int? _lastTelemetryMs;
  int? _lastSubnetSweepMs;
  int? _lastPublicAttemptMs;
  int _activeSubnetHosts = 0;

  /// Latest immutable dashboard view.
  DashboardSnapshot get snapshot => _snapshot;

  /// Whether the periodic loop is active.
  bool get isRunning => _timer?.isActive ?? false;

  /// Classifies a watcher RTT: null -> offline, <=150 ms -> online,
  /// >150 ms -> slow.
  static WatcherState stateForRtt(double? rttMs) {
    if (rttMs == null || !rttMs.isFinite || rttMs < 0) {
      return WatcherState.offline;
    }
    return rttMs > slowRttThresholdMs ? WatcherState.slow : WatcherState.online;
  }

  /// Starts the periodic loop and kicks off an immediate refresh.
  ///
  /// Safe to call more than once: a second call while running is a no-op.
  void start() {
    if (_disposed || _timer != null) return;
    // A fresh session must not fold the gap since the last sample into one
    // giant B/s spike on the first tick.
    _lastRxBytes = null;
    _lastTxBytes = null;
    _lastTelemetryMs = null;
    _timer = _timerFactory(refreshInterval, () {
      unawaited(refresh());
    });
    unawaited(refresh());
  }

  /// Stops the periodic loop and discards in-flight results.
  ///
  /// The last snapshot stays available for display; the next [start] begins a
  /// fresh traffic baseline.
  void stop() {
    _timer?.cancel();
    _timer = null;
    _session++;
    _refreshing = null;
    _lastRxBytes = null;
    _lastTxBytes = null;
    _lastTelemetryMs = null;
    if (_loading) {
      _loading = false;
      if (_disposed) {
        // Keep the saved snapshot consistent without notifying listeners.
        _snapshot = _buildSnapshot();
      } else {
        _publish();
      }
    }
  }

  /// Refreshes every live view once.
  ///
  /// Concurrent calls are coalesced into the in-flight refresh. Completes when
  /// this refresh has been applied (or discarded because [stop]/[dispose] ran
  /// in the meantime).
  Future<void> refresh() {
    if (_disposed) return Future<void>.value();
    final inFlight = _refreshing;
    if (inFlight != null) return inFlight;

    // Publish the coalescing future *before* _runRefresh can notify listeners:
    // a listener that calls refresh() from the initial "loading" tick must join
    // this pass instead of starting a nested one.
    final completer = Completer<void>();
    final future = completer.future;
    _refreshing = future;
    unawaited(() async {
      try {
        await _runRefresh();
      } catch (_) {
        // A live dashboard keeps the last good snapshot on transient errors.
      } finally {
        if (identical(_refreshing, future)) _refreshing = null;
        if (!completer.isCompleted) completer.complete();
      }
    }());
    return future;
  }

  @override
  void dispose() {
    if (_disposed) return;
    // Mark disposed before stopping so the cancel path cannot notify a widget
    // that is already tearing down.
    _disposed = true;
    stop();
    super.dispose();
  }

  Future<void> _runRefresh() async {
    final session = _session;
    _loading = true;
    _publish();

    try {
      ConnectionInfo? connection;
      Object? connectionFailure;
      try {
        connection = await _adapter.connectionInfo();
      } catch (error) {
        connectionFailure = error;
      }
      if (!_isCurrent(session)) return;

      if (connection != null) {
        _connection = connection;
        _connectionError = null;
      } else if (connectionFailure != null) {
        _connectionError = _describeError(connectionFailure);
      }

      final currentConnection = _connection;
      final nowMs = DateTime.now().millisecondsSinceEpoch;

      final sweepDue = _isDue(_lastSubnetSweepMs, subnetSweepInterval, nowMs);
      if (sweepDue) _lastSubnetSweepMs = nowMs;
      final publicDue = _isDue(_lastPublicAttemptMs, publicInfoInterval, nowMs);
      if (publicDue) _lastPublicAttemptMs = nowMs;

      // Start every independent operation before awaiting any of them so a
      // slow public-IP lookup does not serialise behind the watcher probes.
      final telemetryFuture = _guard(_adapter.networkTelemetry);
      final publicFuture = publicDue
          ? _guard(_adapter.publicIp)
          : Future<PublicIpInfo?>.value(null);
      final topologyFuture = _probeTopology(currentConnection);
      final subnetFuture = sweepDue
          ? _guard(
              () => _adapter.sampleActiveSubnetOctets(
                localIp: currentConnection?.localIpv4,
                gateway: currentConnection?.gateway,
              ),
            )
          : Future<Set<int>?>.value(null);

      final telemetry = await telemetryFuture;
      final publicInfo = await publicFuture;
      final topology = await topologyFuture;
      final subnet = await subnetFuture;
      if (!_isCurrent(session)) return;

      if (publicInfo != null) _applyPublicInfo(publicInfo);
      if (topology != null) _applyTopology(topology);
      if (telemetry != null) _applyTelemetry(telemetry, currentConnection);
      if (subnet != null) _applySubnet(subnet, currentConnection);
    } finally {
      // A stop/dispose already cleared the flag and invalidated the session.
      if (_isCurrent(session)) {
        _loading = false;
        _publish();
      }
    }
  }

  Future<_TopologyProbe?> _probeTopology(ConnectionInfo? connection) async {
    try {
      final gateway = connection?.gateway;
      final gatewayFuture = gateway != null && isValidIpv4(gateway)
          ? _probeOne(gateway, _gatewayProbePort)
          : Future<double?>.value(null);
      final internetFuture = _probeOne(_internetProbeHost, _internetProbePort);
      final watcherFutures = <Future<double?>>[
        for (final watcher in _watchers) _probeOne(watcher.host, watcher.port),
      ];

      final gatewayRtt = await gatewayFuture;
      final internetRtt = await internetFuture;
      final watcherRtts = await Future.wait(watcherFutures);
      return _TopologyProbe(
        gatewayRttMs: gatewayRtt,
        internetRttMs: internetRtt,
        watcherRtts: watcherRtts,
      );
    } catch (_) {
      return null;
    }
  }

  Future<double?> _probeOne(String host, int port) async {
    try {
      final rtt = await _adapter.probeLatency(
        host,
        port: port,
        timeout: probeTimeout,
      );
      if (rtt == null || !rtt.isFinite || rtt < 0) return null;
      return rtt;
    } catch (_) {
      return null;
    }
  }

  void _applyTopology(_TopologyProbe probe) {
    _gatewayRttMs = probe.gatewayRttMs;
    _internetRttMs = probe.internetRttMs;
    _watchers = <ServiceWatcher>[
      for (var i = 0; i < _watchers.length; i++)
        _watchers[i].copyWith(
          state: stateForRtt(
            i < probe.watcherRtts.length ? probe.watcherRtts[i] : null,
          ),
          rttMs: i < probe.watcherRtts.length ? probe.watcherRtts[i] : null,
          clearRtt:
              i >= probe.watcherRtts.length || probe.watcherRtts[i] == null,
        ),
    ];
  }

  void _applyPublicInfo(PublicIpInfo info) {
    // Keep the last useful result when a refresh fails; still surface the
    // error so the dashboard can show a retry hint.
    if (info.error == null || info.ip != null || _publicInfo == null) {
      _publicInfo = info;
    }
    _publicError = info.error;
  }

  void _applyTelemetry(NetworkTelemetry sample, ConnectionInfo? connection) {
    _deviceName = sample.deviceName ?? connection?.deviceName ?? _deviceName;
    _wifiLabel = sample.wifiSsid ?? connection?.wifi?.ssid;
    _wifiPercent = sample.wifiSignalPercent ?? connection?.wifi?.signalPercent;
    _cellularLabel = sample.mobileOperator ?? connection?.mobileOperator;
    _cellularPercent =
        sample.cellularSignalPercent ?? connection?.cellularSignalPercent;

    final timestampMs = sample.timestampMs > 0
        ? sample.timestampMs
        : DateTime.now().millisecondsSinceEpoch;

    _signalHistory.add(
      SignalSample(
        timestampMs: timestampMs,
        wifiPercent: sample.wifiSignalPercent?.toDouble(),
        cellularPercent: sample.cellularSignalPercent?.toDouble(),
      ),
    );
    _trimHistory(_signalHistory);

    _applyTrafficSample(sample, timestampMs);
  }

  void _applyTrafficSample(NetworkTelemetry sample, int timestampMs) {
    final rxBytes = sample.rxBytes;
    final txBytes = sample.txBytes;
    // Negative counters mean "unsupported" on this platform; leave the
    // baseline untouched so a later valid sample can still be paired with it.
    if (rxBytes < 0 || txBytes < 0) return;

    final lastRx = _lastRxBytes;
    final lastTx = _lastTxBytes;
    final lastTimestamp = _lastTelemetryMs;

    if (lastRx == null || lastTx == null || lastTimestamp == null) {
      // First valid sample establishes the baseline; it is a zero-rate point,
      // never a huge delta since boot.
      _lastRxBytes = rxBytes;
      _lastTxBytes = txBytes;
      _lastTelemetryMs = timestampMs;
      _currentDownBps = 0;
      _currentUpBps = 0;
      _trafficHistory.add(
        TrafficSample(
          timestampMs: timestampMs,
          downBytesPerSec: 0,
          upBytesPerSec: 0,
        ),
      );
      _trimHistory(_trafficHistory);
      return;
    }

    final elapsedMs = timestampMs - lastTimestamp;
    // Non-positive elapsed time (clock reset, duplicate sample) falls back to
    // one second so the rate stays finite.
    final elapsedSeconds = elapsedMs > 0 ? elapsedMs / 1000.0 : 1.0;
    final downDelta = rxBytes - lastRx;
    final upDelta = txBytes - lastTx;
    final downBps = downDelta < 0 ? 0.0 : downDelta / elapsedSeconds;
    final upBps = upDelta < 0 ? 0.0 : upDelta / elapsedSeconds;

    _lastRxBytes = rxBytes;
    _lastTxBytes = txBytes;
    _lastTelemetryMs = timestampMs;
    _currentDownBps = downBps;
    _currentUpBps = upBps;
    _trafficHistory.add(
      TrafficSample(
        timestampMs: timestampMs,
        downBytesPerSec: downBps,
        upBytesPerSec: upBps,
      ),
    );
    _trimHistory(_trafficHistory);
  }

  void _applySubnet(Set<int> octets, ConnectionInfo? connection) {
    final active = <int>{};
    for (final octet in octets) {
      if (octet >= 0 && octet < subnetCellCount) active.add(octet);
    }
    // Local and gateway are always shown as active even when the sweep cannot
    // probe them (routers commonly drop TCP/ICMP).
    for (final ip in <String?>[connection?.localIpv4, connection?.gateway]) {
      final value = ipv4ToInt(ip ?? '');
      if (value != null) active.add(value & 0xFF);
    }

    for (var i = 0; i < subnetCellCount; i++) {
      final value = _subnetActivity[i] * subnetDecay;
      _subnetActivity[i] = value.clamp(0.0, 1.0).toDouble();
    }
    for (final octet in active) {
      _subnetActivity[octet] = 1.0;
    }
    _activeSubnetHosts = active.length;
  }

  void _trimHistory<T>(List<T> history) {
    if (history.length > historyLimit) {
      history.removeRange(0, history.length - historyLimit);
    }
  }

  Future<T?> _guard<T>(Future<T> Function() action) async {
    try {
      return await action();
    } catch (_) {
      return null;
    }
  }

  bool _isCurrent(int session) => !_disposed && session == _session;

  static bool _isDue(int? lastMs, Duration interval, int nowMs) {
    if (lastMs == null) return true;
    if (interval <= Duration.zero) return true;
    if (nowMs < lastMs) return true;
    return nowMs - lastMs >= interval.inMilliseconds;
  }

  static String _describeError(Object error) {
    final text = error.toString().replaceFirst('Exception: ', '').trim();
    return text.isEmpty ? 'Network telemetry unavailable' : text;
  }

  void _publish() {
    if (_disposed) return;
    _snapshot = _buildSnapshot();
    notifyListeners();
  }

  DashboardSnapshot _buildSnapshot() {
    return DashboardSnapshot(
      connection: _connection,
      publicInfo: _publicInfo,
      deviceName: _deviceName,
      gatewayRttMs: _gatewayRttMs,
      internetRttMs: _internetRttMs,
      watchers: List<ServiceWatcher>.unmodifiable(_watchers),
      signalHistory: List<SignalSample>.unmodifiable(_signalHistory),
      trafficHistory: List<TrafficSample>.unmodifiable(_trafficHistory),
      subnetActivity: List<double>.unmodifiable(_subnetActivity),
      activeSubnetHosts: _activeSubnetHosts,
      wifiLabel: _wifiLabel,
      wifiPercent: _wifiPercent,
      cellularLabel: _cellularLabel,
      cellularPercent: _cellularPercent,
      currentDownBps: _currentDownBps,
      currentUpBps: _currentUpBps,
      loading: _loading,
      connectionError: _connectionError,
      publicError: _publicError,
    );
  }
}

class _TopologyProbe {
  final double? gatewayRttMs;
  final double? internetRttMs;
  final List<double?> watcherRtts;

  const _TopologyProbe({
    required this.gatewayRttMs,
    required this.internetRttMs,
    required this.watcherRtts,
  });
}
