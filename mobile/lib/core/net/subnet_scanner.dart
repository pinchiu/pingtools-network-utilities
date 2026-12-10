import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../models.dart';
import '../native_bridge.dart';
import '../util/format.dart';
import 'concurrent_pool.dart';

/// Result of probing a single host during a subnet scan.
///
/// [method] is `'icmp'` when the ping binary answered, `'tcp'` when a TCP
/// connect (or a TCP RST) proved the host alive, and `'local'` for the device
/// running the scan.
class HostProbeOutcome {
  final bool reachable;
  final double? rttMs;
  final String? method;

  /// True when ICMP could not be used because the process lacks the
  /// `net_raw` capability (`Permission denied` / `Operation not permitted`).
  final bool icmpBlocked;

  /// True when the ping binary itself could not be launched.
  final bool launchFailed;

  const HostProbeOutcome({
    required this.reachable,
    this.rttMs,
    this.method,
    this.icmpBlocked = false,
    this.launchFailed = false,
  });

  const HostProbeOutcome.unreachable({
    this.icmpBlocked = false,
    this.launchFailed = false,
  }) : reachable = false,
       rttMs = null,
       method = null;
}

/// Platform seam for LAN discovery.
///
/// The scanner only needs [connectionInfo] and [probeHost]; the remaining
/// members are optional enrichment capabilities with safe defaults so a fake
/// adapter can be tiny.
abstract class SubnetProbeAdapter {
  /// Raw IPv4/Wi-Fi information from the host platform.
  Future<ConnectionInfo> connectionInfo();

  /// Probes [ip] for reachability, using ICMP only when [icmpEnabled].
  ///
  /// Implementations must respect [timeoutMs], and should fall back to TCP
  /// probes when ICMP is disabled or misses.
  Future<HostProbeOutcome> probeHost(
    String ip, {
    required int timeoutMs,
    required bool icmpEnabled,
  });

  /// Best-effort reverse DNS for [ip]; null when there is no name.
  Future<String?> reverseDns(
    String ip, {
    Duration timeout = const Duration(milliseconds: 500),
  }) async {
    return null;
  }

  /// IPv4 -> MAC pairs from the ARP / neighbour tables.
  Future<Map<String, String>> neighbors() async {
    return const <String, String>{};
  }

  /// TCP connect scan used by the optional second scan phase.
  Future<List<int>> probePorts(
    String ip,
    List<int> ports, {
    int timeoutMs = 400,
    int concurrency = 8,
  }) async {
    return const <int>[];
  }

  /// Aborts any process or socket still in flight (called when the stream is
  /// cancelled). Defaults to a no-op for in-memory fakes.
  void cancelActive() {}
}

/// Production adapter: Android ping binary, TCP RST/connect probes,
/// `/proc/net/arp`, `ip neigh show` and `InternetAddress.reverse()`.
class PlatformSubnetProbeAdapter implements SubnetProbeAdapter {
  /// Ports probed when ICMP is unavailable or misses.
  static const List<int> defaultTcpProbePorts = <int>[
    80,
    443,
    445,
    22,
    135,
    53,
    8080,
    62078,
  ];

  PlatformSubnetProbeAdapter({
    List<String>? pingExecutables,
    List<int>? tcpProbePorts,
    this.arpFilePath = '/proc/net/arp',
  }) : _pingExecutables =
           pingExecutables ?? const <String>['/system/bin/ping', 'ping'],
       _tcpProbePorts = tcpProbePorts ?? defaultTcpProbePorts;

  /// Path of the legacy ARP table (overridable for tests).
  final String arpFilePath;

  final List<String> _pingExecutables;
  final List<int> _tcpProbePorts;
  final Set<Process> _processes = <Process>{};
  final Set<Socket> _sockets = <Socket>{};

  /// Bumped by [cancelActive]. Every probe captures the value when it starts,
  /// so a cancel only aborts work that began before it. The adapter therefore
  /// remains reusable for the next scan instead of latching "canceled" forever.
  int _generation = 0;

  bool _isStale(int generation) => generation != _generation;

  static final RegExp _rttPattern = RegExp(
    r'time[=<]\s*([0-9]+(?:\.[0-9]+)?)\s*ms',
  );

  @override
  Future<ConnectionInfo> connectionInfo() => NativeBridge.connectionInfo();

  @override
  Future<HostProbeOutcome> probeHost(
    String ip, {
    required int timeoutMs,
    required bool icmpEnabled,
  }) async {
    final generation = _generation;
    bool isCanceled() => _isStale(generation);
    if (isCanceled()) return const HostProbeOutcome.unreachable();

    final timeout = _clampInt(timeoutMs, 100, 30000);
    var icmpBlocked = false;
    var launchFailed = false;

    if (icmpEnabled) {
      final icmp = await _probeIcmp(ip, timeout, isCanceled);
      icmpBlocked = icmp.icmpBlocked;
      launchFailed = icmp.launchFailed;
      if (icmp.reachable) return icmp;
      if (isCanceled()) return const HostProbeOutcome.unreachable();
    }

    final tcp = await _probeTcp(ip, timeout, isCanceled);
    if (tcp.reachable) {
      return HostProbeOutcome(
        reachable: true,
        rttMs: tcp.rttMs,
        method: 'tcp',
        icmpBlocked: icmpBlocked,
        launchFailed: launchFailed,
      );
    }
    return HostProbeOutcome.unreachable(
      icmpBlocked: icmpBlocked,
      launchFailed: launchFailed,
    );
  }

  Future<HostProbeOutcome> _probeIcmp(
    String ip,
    int timeoutMs,
    bool Function() isCanceled,
  ) async {
    final waitSeconds = _clampInt((timeoutMs / 1000).ceil(), 1, 30);
    final args = <String>['-c', '1', '-W', '$waitSeconds', ip];

    Process? process;
    for (final executable in _pingExecutables) {
      try {
        process = await Process.start(executable, args);
        break;
      } on ProcessException {
        continue;
      } catch (_) {
        continue;
      }
    }
    if (process == null) {
      return const HostProbeOutcome.unreachable(launchFailed: true);
    }
    if (isCanceled()) {
      _kill(process);
      return const HostProbeOutcome.unreachable();
    }

    _processes.add(process);
    final clock = Stopwatch()..start();
    final stdoutText = StringBuffer();
    final stderrText = StringBuffer();
    final blockedSignal = Completer<void>();
    final stdoutDone = Completer<void>();
    final stderrDone = Completer<void>();

    void complete(Completer<void> completer) {
      if (!completer.isCompleted) completer.complete();
    }

    final stdoutSub = process.stdout
        .transform(utf8.decoder)
        .listen(
          (chunk) {
            if (stdoutText.length < 8192) stdoutText.write(chunk);
          },
          onError: (Object _) => complete(stdoutDone),
          onDone: () => complete(stdoutDone),
          cancelOnError: true,
        );
    final stderrSub = process.stderr
        .transform(utf8.decoder)
        .listen(
          (chunk) {
            if (stderrText.length < 4096) stderrText.write(chunk);
            if (!blockedSignal.isCompleted &&
                icmpPermissionDenied(stderrText.toString())) {
              blockedSignal.complete();
            }
          },
          onError: (Object _) => complete(stderrDone),
          onDone: () => complete(stderrDone),
          cancelOnError: true,
        );

    int? exitCode;
    var timedOut = false;
    try {
      exitCode = await Future.any<int?>([
        process.exitCode,
        blockedSignal.future.then<int?>((_) => null),
      ]).timeout(Duration(milliseconds: timeoutMs + 800));
    } on TimeoutException {
      timedOut = true;
    }

    final blockedEarly = blockedSignal.isCompleted;
    if (timedOut || blockedEarly) {
      _kill(process);
      try {
        await process.exitCode.timeout(const Duration(milliseconds: 400));
      } catch (_) {
        // The process was already gone.
      }
    }

    await Future.wait<void>([
      stdoutDone.future.timeout(
        const Duration(milliseconds: 300),
        onTimeout: () {},
      ),
      stderrDone.future.timeout(
        const Duration(milliseconds: 300),
        onTimeout: () {},
      ),
    ]);
    try {
      await stdoutSub.cancel();
    } catch (_) {
      // Already closed.
    }
    try {
      await stderrSub.cancel();
    } catch (_) {
      // Already closed.
    }

    _processes.remove(process);
    _kill(process);

    final blocked = blockedEarly || icmpPermissionDenied(stderrText.toString());
    if (blocked) {
      return const HostProbeOutcome.unreachable(icmpBlocked: true);
    }
    if (isCanceled()) return const HostProbeOutcome.unreachable();
    if (!timedOut && exitCode == 0) {
      return HostProbeOutcome(
        reachable: true,
        rttMs:
            _parseRtt(stdoutText.toString()) ??
            clock.elapsedMicroseconds / 1000.0,
        method: 'icmp',
      );
    }
    return const HostProbeOutcome.unreachable();
  }

  Future<_TcpProbe> _probeTcp(
    String ip,
    int timeoutMs,
    bool Function() isCanceled,
  ) async {
    if (_tcpProbePorts.isEmpty) return const _TcpProbe.unreachable();

    final connectTimeoutMs = timeoutMs < 250 ? timeoutMs : 250;
    var found = false;
    var winner = const _TcpProbe.unreachable();

    await ConcurrentPool.run<int, _TcpProbe>(
      items: _tcpProbePorts,
      concurrency: 4,
      isCanceled: () => found || isCanceled(),
      worker: (port) => _connectTcp(ip, port, connectTimeoutMs),
      onResult: (port, result, completed) {
        if (found || !result.reachable) return;
        found = true;
        winner = result;
      },
    );
    return winner;
  }

  Future<_TcpProbe> _connectTcp(String ip, int port, int timeoutMs) async {
    final clock = Stopwatch()..start();
    Socket? socket;
    try {
      socket = await Socket.connect(
        ip,
        port,
        timeout: Duration(milliseconds: timeoutMs),
      );
      _sockets.add(socket);
      return _TcpProbe(
        reachable: true,
        rttMs: clock.elapsedMicroseconds / 1000.0,
      );
    } on SocketException catch (error) {
      if (isConnectionRefused(error)) {
        return _TcpProbe(
          reachable: true,
          rttMs: clock.elapsedMicroseconds / 1000.0,
        );
      }
      return const _TcpProbe.unreachable();
    } on TimeoutException {
      return const _TcpProbe.unreachable();
    } catch (_) {
      return const _TcpProbe.unreachable();
    } finally {
      if (socket != null) {
        _sockets.remove(socket);
        try {
          socket.destroy();
        } catch (_) {
          // Already closed.
        }
      }
    }
  }

  @override
  Future<String?> reverseDns(
    String ip, {
    Duration timeout = const Duration(milliseconds: 500),
  }) async {
    try {
      final address = await InternetAddress(ip).reverse().timeout(timeout);
      final name = address.host.trim();
      if (name.isEmpty || name == ip) return null;
      return name;
    } catch (_) {
      return null;
    }
  }

  @override
  Future<Map<String, String>> neighbors() async {
    final result = <String, String>{};
    try {
      final text = await File(arpFilePath)
          .readAsString()
          .timeout(const Duration(milliseconds: 800));
      result.addAll(parseArpTable(text));
    } catch (_) {
      // Android 10+ often hides /proc/net/arp.
    }
    try {
      final run = await Process.run('ip', const <String>[
        'neigh',
        'show',
      ]).timeout(const Duration(milliseconds: 800));
      final output = run.stdout;
      if (run.exitCode == 0 && output is String) {
        result.addAll(parseIpNeigh(output));
      }
    } catch (_) {
      // `ip` is missing on some ROMs.
    }
    return result;
  }

  @override
  Future<List<int>> probePorts(
    String ip,
    List<int> ports, {
    int timeoutMs = 400,
    int concurrency = 8,
  }) async {
    final valid =
        ports.where((port) => port >= 1 && port <= 65535).toSet().toList()
          ..sort();
    final generation = _generation;
    bool isCanceled() => _isStale(generation);
    if (valid.isEmpty || isCanceled()) return const <int>[];

    final timeout = _clampInt(timeoutMs, 50, 10000);
    final open = <int>[];
    await ConcurrentPool.run<int, bool>(
      items: valid,
      concurrency: _clampInt(concurrency, 1, 32),
      isCanceled: isCanceled,
      worker: (port) => _portOpen(ip, port, timeout),
      onResult: (port, isOpen, completed) {
        if (isOpen) open.add(port);
      },
    );
    open.sort();
    return List<int>.unmodifiable(open);
  }

  Future<bool> _portOpen(String ip, int port, int timeoutMs) async {
    Socket? socket;
    try {
      socket = await Socket.connect(
        ip,
        port,
        timeout: Duration(milliseconds: timeoutMs),
      );
      _sockets.add(socket);
      return true;
    } catch (_) {
      return false;
    } finally {
      if (socket != null) {
        _sockets.remove(socket);
        try {
          socket.destroy();
        } catch (_) {
          // Already closed.
        }
      }
    }
  }

  @override
  void cancelActive() {
    _generation++;
    for (final process in _processes.toList()) {
      _kill(process);
    }
    _processes.clear();
    for (final socket in _sockets.toList()) {
      try {
        socket.destroy();
      } catch (_) {
        // Already closed.
      }
    }
    _sockets.clear();
  }

  /// True when ICMP is unavailable because of missing raw-socket privileges.
  @visibleForTesting
  static bool icmpPermissionDenied(String text) {
    final lower = text.toLowerCase();
    return lower.contains('permission denied') ||
        lower.contains('operation not permitted');
  }

  /// Parses `ip neigh show` output into IPv4 -> normalized MAC pairs.
  @visibleForTesting
  static Map<String, String> parseIpNeigh(String text) {
    final result = <String, String>{};
    for (final line in const LineSplitter().convert(text)) {
      final parts = line.trim().split(RegExp(r'\s+'));
      if (parts.length < 3 || !isValidIpv4(parts.first)) continue;

      final state = parts.last.toUpperCase();
      if (state == 'FAILED' || state == 'INCOMPLETE') continue;

      final index = parts.indexOf('lladdr');
      if (index < 0 || index + 1 >= parts.length) continue;
      final mac = normalizeMac(parts[index + 1]);
      if (mac == null || mac == '00:00:00:00:00:00') continue;
      result[parts.first] = mac;
    }
    return result;
  }

  /// Parses `/proc/net/arp` into IPv4 -> normalized MAC pairs.
  @visibleForTesting
  static Map<String, String> parseArpTable(String text) {
    final result = <String, String>{};
    final lines = const LineSplitter().convert(text);
    for (var i = 0; i < lines.length; i++) {
      final parts = lines[i].trim().split(RegExp(r'\s+'));
      if (parts.length < 4 || !isValidIpv4(parts.first)) continue;
      final flags = int.tryParse(
        parts[2].replaceFirst(RegExp(r'^0[xX]'), ''),
        radix: 16,
      );
      if (flags == null || flags == 0) continue;
      final mac = normalizeMac(parts[3]);
      if (mac == null || mac == '00:00:00:00:00:00') continue;
      result[parts.first] = mac;
    }
    return result;
  }

  /// True when [error] is a TCP RST (refused connection).
  ///
  /// A refused connect still proves the remote host is alive, so the subnet
  /// probe treats it as reachable. Covers Linux (`111`), macOS (`61`) and
  /// Windows (`10061`) errno values plus localized message text.
  @visibleForTesting
  static bool isConnectionRefused(SocketException error) {
    final code = error.osError?.errorCode;
    if (code == 111 || code == 61 || code == 10061) return true;
    final text = '${error.message} ${error.osError?.message ?? ''}'
        .toLowerCase();
    return text.contains('refused');
  }

  static int _clampInt(int value, int min, int max) {
    if (value < min) return min;
    if (value > max) return max;
    return value;
  }

  static void _kill(Process process) {
    try {
      process.kill(ProcessSignal.sigkill);
    } catch (_) {
      // Already exited.
    }
  }

  static double? _parseRtt(String output) {
    final match = _rttPattern.firstMatch(output);
    if (match == null) return null;
    final value = double.tryParse(match.group(1)!);
    if (value == null) return null;
    return match.group(0)!.contains('<') ? 1.0 : value;
  }
}

/// LAN discovery with hybrid ICMP + TCP probes, rDNS and ARP enrichment.
class SubnetScanner {
  static const int _maxConcurrency = 128;
  static const int _maxLaunchFailures = 3;
  static const int _portHostConcurrency = 8;
  static const int _portSocketConcurrency = 8;
  static const int _rdnsConcurrency = 16;
  static const int _probeTimeoutMs = 400;
  static const Duration _rdnsTimeout = Duration(milliseconds: 500);

  /// Detects the local IPv4 subnet from the host platform.
  ///
  /// Prefixes narrower than `/20` (more than 4094 hosts, e.g. a campus `/16`)
  /// are narrowed to `/24` around the local address, so the auto-detected
  /// subnet is immediately scannable.
  ///
  /// Returns null when no usable IPv4 address is available.
  static Future<SubnetInfo?> detectLocalSubnet({
    SubnetProbeAdapter? adapter,
  }) async {
    final probe = adapter ?? PlatformSubnetProbeAdapter();
    try {
      final connection = await probe.connectionInfo().timeout(
        const Duration(seconds: 2),
        onTimeout: () => const ConnectionInfo(connectionType: 'Unknown'),
      );
      final localIp = connection.localIpv4?.trim();
      if (localIp == null ||
          !isValidIpv4(localIp) ||
          localIp.startsWith('127.')) {
        return null;
      }
      final address = ipv4ToInt(localIp);
      if (address == null) return null;

      var prefix = connection.prefixLength ?? 24;
      if (prefix < 8 || prefix > 30) prefix = 24;
      if (prefix < 20) prefix = 24;

      final mask = prefixMask(prefix);
      final network = address & mask;
      final broadcast = network | ((~mask) & 0xFFFFFFFF);

      String? gateway;
      final gatewayText = connection.gateway?.trim();
      if (gatewayText != null && gatewayText != '0.0.0.0') {
        final gatewayValue = ipv4ToInt(gatewayText);
        if (gatewayValue != null &&
            gatewayValue != address &&
            gatewayValue > network &&
            gatewayValue < broadcast) {
          gateway = intToIpv4(gatewayValue);
        }
      }

      return SubnetInfo(
        cidr: '${intToIpv4(network)}/$prefix',
        localIp: localIp,
        prefixLength: prefix,
        gateway: gateway,
        totalHosts: (1 << (32 - prefix)) - 2,
      );
    } catch (_) {
      return null;
    }
  }

  /// Scans a CIDR block or IP range, emitting progress and a final result.
  ///
  /// Host and port probes are pulled from a [ConcurrentPool], so fast results
  /// stream immediately instead of waiting for the slowest sibling in a batch.
  /// Cancelling the subscription kills active ping processes and sockets.
  static Stream<SubnetScanEvent> scan(
    SubnetConfig config, {
    SubnetProbeAdapter? adapter,
  }) {
    final probe = adapter ?? PlatformSubnetProbeAdapter();
    var canceled = false;
    late final StreamController<SubnetScanEvent> controller;
    controller = StreamController<SubnetScanEvent>(
      onListen: () {
        unawaited(
          _runScan(config, probe, controller, () => canceled).whenComplete(() {
            if (!controller.isClosed) {
              unawaited(controller.close());
            }
          }),
        );
      },
      onCancel: () {
        canceled = true;
        probe.cancelActive();
      },
    );
    return controller.stream;
  }

  static Future<void> _runScan(
    SubnetConfig config,
    SubnetProbeAdapter adapter,
    StreamController<SubnetScanEvent> controller,
    bool Function() isCanceled,
  ) async {
    final stopwatch = Stopwatch()..start();

    void emit(SubnetScanEvent event) {
      if (isCanceled() || controller.isClosed) return;
      controller.add(event);
    }

    try {
      final range = parseSubnetRange(config.cidr);
      if (range == null) {
        emit(
          const SubnetScanFailed(
            'Invalid subnet — enter a CIDR block (for example 192.168.1.0/24) '
            'or an IP range.',
          ),
        );
        return;
      }
      if (range.count <= 0) {
        emit(
          const SubnetScanFailed(
            'The subnet does not contain any usable host addresses.',
          ),
        );
        return;
      }

      SubnetInfo? detected;
      try {
        detected = await detectLocalSubnet(adapter: adapter);
      } catch (_) {
        // Local detection is optional; the scan can still run without it.
      }
      if (isCanceled()) return;

      final localIp = detected?.localIp;
      final localValue = localIp == null ? null : ipv4ToInt(localIp);
      final localInRange = localValue != null && range.containsIp(localValue);

      final gatewayText = detected?.gateway;
      final gatewayValue = gatewayText == null ? null : ipv4ToInt(gatewayText);
      final gatewayInRange =
          gatewayValue != null && range.containsIp(gatewayValue);

      final info = SubnetInfo(
        cidr: config.cidr.trim(),
        localIp: localInRange && localIp != null
            ? localIp
            : intToIpv4(range.startIp),
        prefixLength: range.prefixLength,
        gateway: gatewayInRange ? gatewayText : null,
        totalHosts: range.count,
      );
      emit(SubnetScanStarted(info));

      final targets = <String>[
        for (var offset = 0; offset < range.count; offset++)
          intToIpv4(range.startIp + offset),
      ];
      final total = targets.length;
      final concurrency = _clampInt(config.concurrency, 1, _maxConcurrency);
      final timeoutMs = _clampInt(config.timeoutMs, 100, 10000);
      final found = <String, LanHost>{};
      var scanned = 0;
      var launchFailures = 0;
      var icmpEnabled = true;

      await ConcurrentPool.run<String, HostProbeOutcome>(
        items: targets,
        concurrency: concurrency,
        isCanceled: isCanceled,
        worker: (ip) async {
          if (localInRange && ipv4ToInt(ip) == localValue) {
            return const HostProbeOutcome(
              reachable: true,
              rttMs: 0.1,
              method: 'local',
            );
          }
          return adapter.probeHost(
            ip,
            timeoutMs: timeoutMs,
            icmpEnabled: icmpEnabled,
          );
        },
        onResult: (ip, outcome, completed) {
          scanned = completed;
          if (outcome.icmpBlocked) {
            icmpEnabled = false;
          }
          if (outcome.launchFailed) {
            launchFailures++;
            if (launchFailures >= _maxLaunchFailures) icmpEnabled = false;
          }
          if (outcome.reachable) {
            final value = ipv4ToInt(ip);
            found[ip] = LanHost(
              ip: ip,
              rttMs: outcome.rttMs,
              isGateway: gatewayInRange && value == gatewayValue,
              isLocal: localInRange && value == localValue,
              probeMethod: outcome.method,
            );
          }
          emit(
            SubnetScanProgress(
              scanned: scanned,
              total: total,
              found: _sortedHosts(found),
            ),
          );
        },
      );
      if (isCanceled()) return;

      await _enrich(found, range, gatewayValue, adapter, isCanceled);
      if (isCanceled()) return;

      // ARP / ip neigh can still discover hosts whose probes were dropped, so
      // only report total probe failure after enrichment has run.
      final foundRemote = found.values.any((host) => !host.isLocal);
      if (launchFailures >= total && !foundRemote) {
        emit(
          const SubnetScanFailed(
            'Unable to run ping on this device, so the subnet could not be '
            'scanned.',
          ),
        );
        return;
      }

      if (config.includePortProbe &&
          config.probePorts.isNotEmpty &&
          found.isNotEmpty) {
        final ports =
            config.probePorts
                .where((port) => port > 0 && port <= 65535)
                .toSet()
                .toList()
              ..sort();
        if (ports.isNotEmpty) {
          final hosts = _sortedHosts(found);
          final totalProbeHosts = hosts.length;
          emit(
            SubnetScanProgress(
              scanned: total,
              total: total,
              found: hosts,
              phase: 'ports',
              probedHosts: 0,
              totalProbeHosts: totalProbeHosts,
            ),
          );

          await ConcurrentPool.run<LanHost, List<int>>(
            items: hosts,
            concurrency: _portHostConcurrency,
            isCanceled: isCanceled,
            worker: (host) async {
              try {
                return await adapter.probePorts(
                  host.ip,
                  ports,
                  timeoutMs: _probeTimeoutMs,
                  concurrency: _portSocketConcurrency,
                );
              } catch (_) {
                // Port discovery is optional enrichment; never fail the scan.
                return const <int>[];
              }
            },
            onResult: (host, openPorts, completed) {
              if (openPorts.isNotEmpty) {
                final current = found[host.ip] ?? host;
                found[host.ip] = current.copyWith(
                  openPorts: List<int>.unmodifiable(openPorts),
                );
              }
              emit(
                SubnetScanProgress(
                  scanned: total,
                  total: total,
                  found: _sortedHosts(found),
                  phase: 'ports',
                  probedHosts: completed,
                  totalProbeHosts: totalProbeHosts,
                ),
              );
            },
          );
          if (isCanceled()) return;
        }
      }

      emit(
        SubnetScanFinished(_sortedHosts(found), stopwatch.elapsedMilliseconds),
      );
    } catch (error) {
      if (!isCanceled()) {
        emit(SubnetScanFailed(_friendlyError(error)));
      }
    }
  }

  /// Adds ARP/neighbour-only hosts, fills MACs, then resolves names
  /// concurrently with a 500 ms per-host budget.
  static Future<void> _enrich(
    Map<String, LanHost> found,
    SubnetRange range,
    int? gatewayValue,
    SubnetProbeAdapter adapter,
    bool Function() isCanceled,
  ) async {
    Map<String, String> neighbors = const <String, String>{};
    try {
      neighbors = await adapter.neighbors();
    } catch (_) {
      neighbors = const <String, String>{};
    }
    if (isCanceled()) return;

    neighbors.forEach((ip, mac) {
      final value = ipv4ToInt(ip);
      if (value == null || !range.containsIp(value)) return;
      final normalized = normalizeMac(mac);
      if (normalized == null || normalized == '00:00:00:00:00:00') return;

      final host = found[ip];
      if (host == null) {
        found[ip] = LanHost(
          ip: ip,
          mac: normalized,
          isGateway: gatewayValue != null && value == gatewayValue,
          probeMethod: 'arp',
        );
      } else if (host.mac == null) {
        found[ip] = host.copyWith(mac: normalized);
      }
    });

    final pending = found.values
        .where((host) => host.hostname == null)
        .map((host) => host.ip)
        .toList();
    if (pending.isEmpty) return;

    await ConcurrentPool.run<String, String?>(
      items: pending,
      concurrency: _rdnsConcurrency,
      isCanceled: isCanceled,
      worker: (ip) async {
        try {
          return await adapter.reverseDns(ip, timeout: _rdnsTimeout);
        } catch (_) {
          // Reverse DNS is best-effort and never fails the scan.
          return null;
        }
      },
      onResult: (ip, hostname, completed) {
        final name = hostname?.trim();
        if (name == null || name.isEmpty) return;
        final host = found[ip];
        if (host == null) return;
        found[ip] = host.copyWith(hostname: name);
      },
    );
  }

  static List<LanHost> _sortedHosts(Map<String, LanHost> found) {
    final hosts = found.values.toList()
      ..sort((a, b) {
        final left = ipv4ToInt(a.ip) ?? 0;
        final right = ipv4ToInt(b.ip) ?? 0;
        return left.compareTo(right);
      });
    return List<LanHost>.unmodifiable(hosts);
  }

  static int _clampInt(int value, int min, int max) {
    if (value < min) return min;
    if (value > max) return max;
    return value;
  }

  static String _friendlyError(Object error) {
    final text = error.toString().replaceFirst('Exception: ', '');
    return text.isEmpty ? 'Subnet scan failed.' : text;
  }
}

class _TcpProbe {
  final bool reachable;
  final double? rttMs;

  const _TcpProbe({required this.reachable, this.rttMs});

  const _TcpProbe.unreachable() : reachable = false, rttMs = null;
}
