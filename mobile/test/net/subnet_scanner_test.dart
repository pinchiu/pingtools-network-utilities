import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pingtools/core/models.dart';
import 'package:pingtools/core/net/subnet_scanner.dart';

/// In-memory [SubnetProbeAdapter] used to drive every scanner branch
/// deterministically.
class FakeSubnetProbeAdapter extends SubnetProbeAdapter {
  FakeSubnetProbeAdapter({
    this.connection = const ConnectionInfo(connectionType: 'Unknown'),
    Map<String, HostProbeOutcome>? outcomes,
    Map<String, String?>? hostnames,
    Map<String, String>? neighbors,
    Map<String, List<int>>? openPorts,
    this.throwOnConnection = false,
    this.throwOnNeighbors = false,
    this.throwOnReverseDns = false,
    this.throwOnPortProbe = false,
  }) : outcomes = {...?outcomes},
       hostnames = {...?hostnames},
       neighborMap = {...?neighbors},
       openPorts = {...?openPorts};

  final ConnectionInfo connection;
  final bool throwOnConnection;
  final bool throwOnNeighbors;
  final bool throwOnReverseDns;
  final bool throwOnPortProbe;
  final Map<String, HostProbeOutcome> outcomes;
  final Map<String, String?> hostnames;
  final Map<String, String> neighborMap;
  final Map<String, List<int>> openPorts;

  final List<String> probeCalls = <String>[];
  final List<bool> icmpFlags = <bool>[];
  final List<String> reverseDnsCalls = <String>[];
  final List<Duration> reverseDnsTimeouts = <Duration>[];
  final List<String> portProbeCalls = <String>[];
  final List<int> portProbeTimeouts = <int>[];
  final List<int> portProbeConcurrencies = <int>[];
  final Map<String, Completer<void>> blockers = <String, Completer<void>>{};
  final Map<String, Completer<void>> portBlockers = <String, Completer<void>>{};
  int cancelCalls = 0;

  @override
  Future<ConnectionInfo> connectionInfo() async {
    if (throwOnConnection) throw StateError('connection info unavailable');
    return connection;
  }

  @override
  Future<HostProbeOutcome> probeHost(
    String ip, {
    required int timeoutMs,
    required bool icmpEnabled,
  }) async {
    probeCalls.add(ip);
    icmpFlags.add(icmpEnabled);
    final blocker = blockers[ip];
    if (blocker != null) await blocker.future;
    return outcomes[ip] ?? const HostProbeOutcome.unreachable();
  }

  @override
  Future<String?> reverseDns(
    String ip, {
    Duration timeout = const Duration(milliseconds: 500),
  }) async {
    reverseDnsCalls.add(ip);
    reverseDnsTimeouts.add(timeout);
    if (throwOnReverseDns) throw StateError('reverse DNS unavailable');
    return hostnames[ip];
  }

  @override
  Future<Map<String, String>> neighbors() async {
    if (throwOnNeighbors) throw StateError('neighbour table unavailable');
    return neighborMap;
  }

  @override
  Future<List<int>> probePorts(
    String ip,
    List<int> ports, {
    int timeoutMs = 400,
    int concurrency = 8,
  }) async {
    portProbeCalls.add(ip);
    portProbeTimeouts.add(timeoutMs);
    portProbeConcurrencies.add(concurrency);
    final blocker = portBlockers[ip];
    if (blocker != null) await blocker.future;
    if (throwOnPortProbe) throw StateError('port probe unavailable');
    return openPorts[ip] ?? const <int>[];
  }

  @override
  void cancelActive() {
    cancelCalls++;
  }
}

ConnectionInfo wifi({
  String? localIp = '192.168.1.5',
  int? prefix = 24,
  String? gateway,
}) {
  return ConnectionInfo(
    connectionType: 'wifi',
    localIpv4: localIp,
    prefixLength: prefix,
    gateway: gateway,
  );
}

Future<List<SubnetScanEvent>> collectScan(
  String cidr,
  FakeSubnetProbeAdapter adapter, {
  bool includePortProbe = false,
  List<int> probePorts = const <int>[80],
  int concurrency = 8,
}) {
  return SubnetScanner.scan(
    SubnetConfig(
      cidr: cidr,
      includePortProbe: includePortProbe,
      probePorts: probePorts,
      concurrency: concurrency,
    ),
    adapter: adapter,
  ).toList();
}

List<LanHost> hostsOf(List<SubnetScanEvent> events) {
  return events.whereType<SubnetScanFinished>().single.hosts;
}

/// Writes an executable shell script for fake ping-binary tests.
Future<String> writePingScript(
  Directory directory,
  String name,
  String body,
) async {
  final file = File('${directory.path}/$name');
  await file.writeAsString(body);
  final chmod = await Process.run('chmod', <String>['+x', file.path]);
  expect(chmod.exitCode, 0);
  return file.path;
}

void main() {
  group('SubnetScanner.detectLocalSubnet', () {
    test('narrows a /16 to a /24 around the local address', () async {
      final adapter = FakeSubnetProbeAdapter(
        connection: wifi(localIp: '10.1.2.3', prefix: 16, gateway: '10.1.2.1'),
      );

      final info = await SubnetScanner.detectLocalSubnet(adapter: adapter);

      expect(info, isNotNull);
      expect(info!.cidr, '10.1.2.0/24');
      expect(info.prefixLength, 24);
      expect(info.localIp, '10.1.2.3');
      expect(info.gateway, '10.1.2.1');
      expect(info.totalHosts, 254);
    });

    test('narrows every prefix below /20, including /19 and /8', () async {
      for (final prefix in <int>[8, 12, 19]) {
        final adapter = FakeSubnetProbeAdapter(
          connection: wifi(
            localIp: '10.20.30.40',
            prefix: prefix,
            gateway: '10.20.30.1',
          ),
        );
        final info = await SubnetScanner.detectLocalSubnet(adapter: adapter);
        expect(info!.cidr, '10.20.30.0/24', reason: 'prefix=$prefix');
        expect(info.prefixLength, 24, reason: 'prefix=$prefix');
        expect(info.gateway, '10.20.30.1', reason: 'prefix=$prefix');
      }
    });

    test('keeps scannable prefixes (for example /20) intact', () async {
      final adapter = FakeSubnetProbeAdapter(
        connection: wifi(localIp: '10.1.2.3', prefix: 20, gateway: '10.1.0.1'),
      );

      final info = await SubnetScanner.detectLocalSubnet(adapter: adapter);

      expect(info!.cidr, '10.1.0.0/20');
      expect(info.prefixLength, 20);
      expect(info.gateway, '10.1.0.1');
      expect(info.totalHosts, 4094);
    });

    test('keeps a normal /24 network', () async {
      final adapter = FakeSubnetProbeAdapter(
        connection: wifi(
          localIp: '192.168.7.77',
          prefix: 24,
          gateway: '192.168.7.1',
        ),
      );

      final info = await SubnetScanner.detectLocalSubnet(adapter: adapter);

      expect(info!.cidr, '192.168.7.0/24');
      expect(info.gateway, '192.168.7.1');
      expect(info.totalHosts, 254);
    });

    test(
      'defaults missing, invalid and point-to-point prefixes to /24',
      () async {
        for (final prefix in <int?>[null, 0, 4, 31, 32]) {
          final adapter = FakeSubnetProbeAdapter(
            connection: wifi(
              localIp: '192.168.1.9',
              prefix: prefix,
              gateway: '192.168.1.1',
            ),
          );
          final info = await SubnetScanner.detectLocalSubnet(adapter: adapter);
          expect(info!.cidr, '192.168.1.0/24', reason: 'prefix=$prefix');
          expect(info.totalHosts, 254);
        }
      },
    );

    test('rejects missing, invalid and loopback local addresses', () async {
      for (final localIp in <String?>[
        null,
        '',
        '300.1.1.1',
        'not-an-ip',
        '127.0.0.1',
        '127.9.9.9',
      ]) {
        final adapter = FakeSubnetProbeAdapter(
          connection: wifi(localIp: localIp),
        );
        expect(
          await SubnetScanner.detectLocalSubnet(adapter: adapter),
          isNull,
          reason: 'localIp=$localIp',
        );
      }
    });

    test('drops a gateway that falls outside a narrowed /24', () async {
      final adapter = FakeSubnetProbeAdapter(
        connection: wifi(localIp: '10.1.5.3', prefix: 16, gateway: '10.1.6.1'),
      );

      final info = await SubnetScanner.detectLocalSubnet(adapter: adapter);

      expect(info!.cidr, '10.1.5.0/24');
      expect(info.gateway, isNull);
    });

    test('drops zero, self and out-of-subnet gateways', () async {
      for (final gateway in <String?>[
        '0.0.0.0',
        '192.168.1.5',
        '192.168.2.1',
        '255.255.255.255',
        'bogus',
      ]) {
        final adapter = FakeSubnetProbeAdapter(
          connection: wifi(
            localIp: '192.168.1.5',
            prefix: 24,
            gateway: gateway,
          ),
        );
        final info = await SubnetScanner.detectLocalSubnet(adapter: adapter);
        expect(info!.gateway, isNull, reason: 'gateway=$gateway');
      }
    });

    test('returns null when the adapter cannot read connection info', () async {
      final adapter = FakeSubnetProbeAdapter(throwOnConnection: true);
      expect(await SubnetScanner.detectLocalSubnet(adapter: adapter), isNull);
    });
  });

  group('SubnetScanner.scan host discovery', () {
    test('hybrid ICMP/TCP discovery, gateway and local tagging', () async {
      final adapter = FakeSubnetProbeAdapter(
        connection: wifi(
          localIp: '192.168.1.5',
          prefix: 24,
          gateway: '192.168.1.1',
        ),
        outcomes: <String, HostProbeOutcome>{
          '192.168.1.1': const HostProbeOutcome(
            reachable: true,
            rttMs: 2.5,
            method: 'icmp',
          ),
          '192.168.1.2': const HostProbeOutcome(
            reachable: true,
            rttMs: 3.5,
            method: 'tcp',
          ),
        },
        hostnames: <String, String?>{
          '192.168.1.1': 'router.lan',
          '192.168.1.2': 'nas.lan',
          '192.168.1.5': 'phone.lan',
        },
      );

      final events = await collectScan('192.168.1.0/29', adapter);

      final started = events.whereType<SubnetScanStarted>().single;
      expect(started.info.totalHosts, 6);
      expect(started.info.gateway, '192.168.1.1');
      expect(started.info.localIp, '192.168.1.5');

      final progress = events.whereType<SubnetScanProgress>().toList();
      expect(progress, hasLength(6));
      expect(progress.every((event) => event.phase == 'hosts'), isTrue);
      expect(progress.last.scanned, 6);
      expect(progress.last.total, 6);
      for (var i = 0; i < progress.length; i++) {
        expect(progress[i].scanned, i + 1);
      }

      final hosts = hostsOf(events);
      expect(
        hosts.map((host) => host.ip).toList(),
        orderedEquals(<String>['192.168.1.1', '192.168.1.2', '192.168.1.5']),
      );
      final byIp = <String, LanHost>{for (final host in hosts) host.ip: host};
      expect(byIp['192.168.1.1']!.isGateway, isTrue);
      expect(byIp['192.168.1.1']!.probeMethod, 'icmp');
      expect(byIp['192.168.1.1']!.rttMs, 2.5);
      expect(byIp['192.168.1.1']!.hostname, 'router.lan');
      expect(byIp['192.168.1.2']!.probeMethod, 'tcp');
      expect(byIp['192.168.1.2']!.hostname, 'nas.lan');
      expect(byIp['192.168.1.5']!.isLocal, isTrue);
      expect(byIp['192.168.1.5']!.probeMethod, 'local');
      expect(byIp['192.168.1.5']!.rttMs, 0.1);
      expect(byIp['192.168.1.5']!.hostname, 'phone.lan');

      expect(adapter.probeCalls, isNot(contains('192.168.1.5')));
      expect(adapter.probeCalls, hasLength(5));
      expect(adapter.reverseDnsCalls, contains('192.168.1.5'));
      expect(
        events.whereType<SubnetScanFinished>().single.durationMs,
        greaterThanOrEqualTo(0),
      );
    });

    test(
      'always adds a reachable local host inside an explicit range',
      () async {
        final adapter = FakeSubnetProbeAdapter(
          connection: wifi(localIp: '192.168.1.5', prefix: 24),
          outcomes: <String, HostProbeOutcome>{
            '192.168.1.5': const HostProbeOutcome.unreachable(),
          },
        );

        final events = await collectScan('192.168.1.5-6', adapter);
        final hosts = hostsOf(events);
        final local = hosts.firstWhere((host) => host.ip == '192.168.1.5');

        expect(local.isLocal, isTrue);
        expect(local.probeMethod, 'local');
        expect(adapter.probeCalls, isNot(contains('192.168.1.5')));
      },
    );

    test(
      'scans a bare single-IP target containing only the local host',
      () async {
        final adapter = FakeSubnetProbeAdapter(
          connection: wifi(
            localIp: '192.168.1.5',
            prefix: 24,
            gateway: '192.168.1.1',
          ),
        );

        final events = await collectScan('192.168.1.5', adapter);

        final started = events.whereType<SubnetScanStarted>().single;
        expect(started.info.cidr, '192.168.1.5');
        expect(started.info.localIp, '192.168.1.5');
        expect(started.info.totalHosts, 1);
        expect(started.info.gateway, isNull);

        final hosts = hostsOf(events);
        expect(hosts.single.ip, '192.168.1.5');
        expect(hosts.single.isLocal, isTrue);
        expect(hosts.single.probeMethod, 'local');
        expect(adapter.probeCalls, isEmpty);
      },
    );

    test(
      'attaches a gateway inside an explicit range, never outside it',
      () async {
        final adapter = FakeSubnetProbeAdapter(
          connection: wifi(
            localIp: '192.168.1.5',
            prefix: 24,
            gateway: '192.168.1.15',
          ),
          outcomes: <String, HostProbeOutcome>{
            '192.168.1.11': const HostProbeOutcome(
              reachable: true,
              method: 'tcp',
            ),
            '192.168.1.15': const HostProbeOutcome(
              reachable: true,
              method: 'tcp',
            ),
          },
        );

        final insideEvents = await collectScan('192.168.1.10-20', adapter);
        expect(
          insideEvents.whereType<SubnetScanStarted>().single.info.gateway,
          '192.168.1.15',
        );
        final gatewayHost = hostsOf(insideEvents)
            .firstWhere((host) => host.ip == '192.168.1.15');
        expect(gatewayHost.isGateway, isTrue);

        final outsideAdapter = FakeSubnetProbeAdapter(
          connection: wifi(
            localIp: '192.168.1.5',
            prefix: 24,
            gateway: '192.168.1.1',
          ),
          outcomes: <String, HostProbeOutcome>{
            '192.168.1.12': const HostProbeOutcome(
              reachable: true,
              method: 'tcp',
            ),
          },
        );
        final outsideEvents = await collectScan(
          '192.168.1.10-20',
          outsideAdapter,
        );
        expect(
          outsideEvents.whereType<SubnetScanStarted>().single.info.gateway,
          isNull,
        );
        expect(hostsOf(outsideEvents).where((host) => host.isGateway), isEmpty);
        expect(
          outsideEvents.whereType<SubnetScanStarted>().single.info.localIp,
          '192.168.1.10',
        );
        expect(
          hostsOf(outsideEvents).map((host) => host.ip),
          isNot(contains('192.168.1.5')),
        );
      },
    );

    test('disables ICMP for the rest of the scan when it is blocked', () async {
      final adapter = FakeSubnetProbeAdapter(
        connection: wifi(localIp: '10.0.0.5'),
        outcomes: <String, HostProbeOutcome>{
          '192.168.1.10': const HostProbeOutcome.unreachable(icmpBlocked: true),
          '192.168.1.11': const HostProbeOutcome(
            reachable: true,
            method: 'tcp',
          ),
          '192.168.1.12': const HostProbeOutcome(
            reachable: true,
            method: 'tcp',
          ),
        },
      );

      final events = await collectScan(
        '192.168.1.10-14',
        adapter,
        concurrency: 1,
      );

      expect(adapter.icmpFlags, <bool>[true, false, false, false, false]);
      final hosts = hostsOf(events);
      expect(hosts.map((host) => host.ip), <String>[
        '192.168.1.11',
        '192.168.1.12',
      ]);
      expect(hosts.every((host) => host.probeMethod == 'tcp'), isTrue);
    });

    test('disables ICMP after three ping launch failures', () async {
      final adapter = FakeSubnetProbeAdapter(
        connection: wifi(localIp: '10.0.0.5'),
        outcomes: <String, HostProbeOutcome>{
          '192.168.1.10': const HostProbeOutcome.unreachable(
            launchFailed: true,
          ),
          '192.168.1.11': const HostProbeOutcome.unreachable(
            launchFailed: true,
          ),
          '192.168.1.12': const HostProbeOutcome.unreachable(
            launchFailed: true,
          ),
          '192.168.1.13': const HostProbeOutcome(
            reachable: true,
            method: 'tcp',
          ),
        },
      );

      final events = await collectScan(
        '192.168.1.10-14',
        adapter,
        concurrency: 1,
      );

      expect(adapter.icmpFlags, <bool>[true, true, true, false, false]);
      expect(hostsOf(events).map((host) => host.ip), <String>['192.168.1.13']);
    });

    test('fails only when every probe could not even launch', () async {
      final adapter = FakeSubnetProbeAdapter(
        connection: wifi(localIp: '10.0.0.5'),
        outcomes: <String, HostProbeOutcome>{
          '192.168.1.10': const HostProbeOutcome.unreachable(
            launchFailed: true,
          ),
          '192.168.1.11': const HostProbeOutcome.unreachable(
            launchFailed: true,
          ),
        },
      );

      final events = await collectScan(
        '192.168.1.10-11',
        adapter,
        concurrency: 1,
      );

      final failed = events.whereType<SubnetScanFailed>().single;
      expect(failed.message, contains('Unable to run ping'));
      expect(events.whereType<SubnetScanFinished>(), isEmpty);
    });

    test('ARP neighbours rescue a scan when ping cannot launch', () async {
      final adapter = FakeSubnetProbeAdapter(
        connection: wifi(localIp: '10.0.0.5'),
        outcomes: <String, HostProbeOutcome>{
          '192.168.1.10': const HostProbeOutcome.unreachable(
            launchFailed: true,
          ),
          '192.168.1.11': const HostProbeOutcome.unreachable(
            launchFailed: true,
          ),
        },
        neighbors: <String, String>{'192.168.1.11': 'aa:bb:cc:dd:ee:ff'},
      );

      final events = await collectScan(
        '192.168.1.10-11',
        adapter,
        concurrency: 1,
      );

      expect(events.whereType<SubnetScanFailed>(), isEmpty);
      final hosts = hostsOf(events);
      expect(hosts, hasLength(1));
      expect(hosts.single.ip, '192.168.1.11');
      expect(hosts.single.mac, 'AA:BB:CC:DD:EE:FF');
      expect(hosts.single.probeMethod, 'arp');
    });

    test('streams fast probes while a slow host is still running', () async {
      final adapter = FakeSubnetProbeAdapter(
        connection: wifi(localIp: '10.0.0.5'),
        outcomes: <String, HostProbeOutcome>{
          '192.168.1.11': const HostProbeOutcome(
            reachable: true,
            method: 'tcp',
          ),
          '192.168.1.12': const HostProbeOutcome(
            reachable: true,
            method: 'tcp',
          ),
          '192.168.1.13': const HostProbeOutcome(
            reachable: true,
            method: 'tcp',
          ),
        },
      );
      final slow = Completer<void>();
      adapter.blockers['192.168.1.10'] = slow;

      final events = <SubnetScanEvent>[];
      final fastResults = Completer<void>();
      final done = Completer<void>();
      final subscription =
          SubnetScanner.scan(
            const SubnetConfig(cidr: '192.168.1.10-13', concurrency: 2),
            adapter: adapter,
          ).listen(
            (event) {
              events.add(event);
              if (event is SubnetScanProgress &&
                  event.scanned >= 2 &&
                  !fastResults.isCompleted) {
                fastResults.complete();
              }
            },
            onDone: done.complete,
            onError: done.completeError,
          );

      await fastResults.future.timeout(const Duration(seconds: 2));
      expect(slow.isCompleted, isFalse);
      slow.complete();
      await done.future.timeout(const Duration(seconds: 2));
      await subscription.cancel();

      expect(hostsOf(events), hasLength(3));
    });

    test(
      'cancellation stops probing and never emits a finished event',
      () async {
        final adapter = FakeSubnetProbeAdapter(
          connection: wifi(localIp: '10.0.0.5'),
        );
        final slow = Completer<void>();
        adapter.blockers['192.168.1.10'] = slow;

        final events = <SubnetScanEvent>[];
        final started = Completer<void>();
        final subscription =
            SubnetScanner.scan(
              const SubnetConfig(cidr: '192.168.1.10-14', concurrency: 2),
              adapter: adapter,
            ).listen((event) {
              events.add(event);
              if (event is SubnetScanStarted && !started.isCompleted) {
                started.complete();
              }
            });

        await started.future.timeout(const Duration(seconds: 2));
        await subscription.cancel();
        expect(adapter.cancelCalls, greaterThan(0));

        final countAtCancel = events.length;
        slow.complete();
        await Future<void>.delayed(const Duration(milliseconds: 120));

        expect(events.length, countAtCancel);
        expect(events.whereType<SubnetScanFinished>(), isEmpty);
      },
    );

    test(
      'cancelling the port phase stops probing without a finished event',
      () async {
        final adapter = FakeSubnetProbeAdapter(
          connection: wifi(localIp: '192.168.1.5', prefix: 24),
          outcomes: <String, HostProbeOutcome>{
            '192.168.1.11': const HostProbeOutcome(
              reachable: true,
              method: 'tcp',
            ),
            '192.168.1.12': const HostProbeOutcome(
              reachable: true,
              method: 'tcp',
            ),
          },
        );
        final first = Completer<void>();
        final second = Completer<void>();
        adapter.portBlockers['192.168.1.11'] = first;
        adapter.portBlockers['192.168.1.12'] = second;

        final events = <SubnetScanEvent>[];
        final portsPhase = Completer<void>();
        final subscription =
            SubnetScanner.scan(
              const SubnetConfig(
                cidr: '192.168.1.10-13',
                includePortProbe: true,
                probePorts: <int>[80],
                concurrency: 2,
              ),
              adapter: adapter,
            ).listen((event) {
              events.add(event);
              if (event is SubnetScanProgress &&
                  event.phase == 'ports' &&
                  !portsPhase.isCompleted) {
                portsPhase.complete();
              }
            });

        await portsPhase.future.timeout(const Duration(seconds: 2));
        await subscription.cancel();
        expect(adapter.cancelCalls, greaterThan(0));

        final countAtCancel = events.length;
        first.complete();
        second.complete();
        await Future<void>.delayed(const Duration(milliseconds: 150));

        expect(events.length, countAtCancel);
        expect(events.whereType<SubnetScanFinished>(), isEmpty);
        expect(events.whereType<SubnetScanFailed>(), isEmpty);
      },
    );

    test('rejects invalid and oversized subnets before probing', () async {
      for (final cidr in <String>['not-a-subnet', '10.0.0.0/16', '']) {
        final adapter = FakeSubnetProbeAdapter(
          connection: wifi(localIp: '10.0.0.5'),
        );
        final events = await collectScan(cidr, adapter);
        expect(events.single, isA<SubnetScanFailed>(), reason: 'cidr=$cidr');
        expect(adapter.probeCalls, isEmpty);
      }
    });
  });

  group('SubnetScanner.scan enrichment', () {
    test(
      'discovers neighbours in range, ignores the rest and resolves names',
      () async {
        final adapter = FakeSubnetProbeAdapter(
          connection: wifi(
            localIp: '192.168.1.5',
            prefix: 24,
            gateway: '192.168.1.12',
          ),
          outcomes: <String, HostProbeOutcome>{
            '192.168.1.11': const HostProbeOutcome(
              reachable: true,
              method: 'tcp',
            ),
          },
          neighbors: <String, String>{
            '192.168.1.12': 'aa-bb-cc-dd-ee-ff',
            '192.168.1.20': 'aa:bb:cc:dd:ee:01',
            '192.168.1.13': '00:00:00:00:00:00',
          },
          hostnames: <String, String?>{
            '192.168.1.11': 'printer.lan',
            '192.168.1.12': 'gateway.lan',
          },
        );

        final events = await collectScan('192.168.1.10-13', adapter);
        final hosts = hostsOf(events);
        final byIp = <String, LanHost>{for (final host in hosts) host.ip: host};

        expect(
          byIp.keys,
          unorderedEquals(<String>['192.168.1.11', '192.168.1.12']),
        );
        expect(byIp['192.168.1.11']!.probeMethod, 'tcp');
        expect(byIp['192.168.1.11']!.hostname, 'printer.lan');
        expect(byIp['192.168.1.12']!.probeMethod, 'arp');
        expect(byIp['192.168.1.12']!.mac, 'AA:BB:CC:DD:EE:FF');
        expect(byIp['192.168.1.12']!.isGateway, isTrue);
        expect(byIp['192.168.1.12']!.hostname, 'gateway.lan');
        expect(byIp.containsKey('192.168.1.20'), isFalse);
        expect(byIp.containsKey('192.168.1.13'), isFalse);
        expect(
          adapter.reverseDnsCalls,
          containsAll(<String>['192.168.1.11', '192.168.1.12']),
        );
        expect(
          adapter.reverseDnsTimeouts,
          everyElement(const Duration(milliseconds: 500)),
        );
      },
    );

    test('emits ports-phase progress and stores open ports', () async {
      final adapter = FakeSubnetProbeAdapter(
        connection: wifi(
          localIp: '192.168.1.5',
          prefix: 24,
          gateway: '192.168.1.1',
        ),
        outcomes: <String, HostProbeOutcome>{
          '192.168.1.1': const HostProbeOutcome(
            reachable: true,
            method: 'icmp',
          ),
          '192.168.1.2': const HostProbeOutcome(reachable: true, method: 'tcp'),
        },
        openPorts: <String, List<int>>{
          '192.168.1.2': <int>[80],
          '192.168.1.5': <int>[22, 80],
        },
      );

      final events = await collectScan(
        '192.168.1.0/29',
        adapter,
        includePortProbe: true,
        probePorts: const <int>[80, 22, 99999, 0],
      );

      final byIp = <String, LanHost>{
        for (final host in hostsOf(events)) host.ip: host,
      };
      expect(byIp['192.168.1.1']!.openPorts, isEmpty);
      expect(byIp['192.168.1.2']!.openPorts, <int>[80]);
      expect(byIp['192.168.1.5']!.openPorts, <int>[22, 80]);
      expect(byIp['192.168.1.5']!.isLocal, isTrue);

      final portProgress = events
          .whereType<SubnetScanProgress>()
          .where((event) => event.phase == 'ports')
          .toList();
      expect(portProgress, isNotEmpty);
      expect(portProgress.first.probedHosts, 0);
      expect(portProgress.first.totalProbeHosts, 3);
      expect(portProgress.last.probedHosts, 3);
      expect(portProgress.last.totalProbeHosts, 3);
      expect(portProgress.map((event) => event.probedHosts).toSet(), <int>{
        0,
        1,
        2,
        3,
      });
      expect(portProgress.every((event) => event.scanned == 6), isTrue);
      expect(adapter.portProbeCalls.toSet(), <String>{
        '192.168.1.1',
        '192.168.1.2',
        '192.168.1.5',
      });
      // Sockets stay bounded: 400 ms per connect with 8 in flight per host.
      expect(adapter.portProbeTimeouts, everyElement(400));
      expect(adapter.portProbeConcurrencies, everyElement(8));
    });

    test('adapter enrichment failures never fail the scan', () async {
      final adapter = FakeSubnetProbeAdapter(
        connection: wifi(localIp: '192.168.1.5', prefix: 24),
        outcomes: <String, HostProbeOutcome>{
          '192.168.1.11': const HostProbeOutcome(
            reachable: true,
            method: 'tcp',
          ),
        },
        throwOnNeighbors: true,
        throwOnReverseDns: true,
        throwOnPortProbe: true,
      );

      final events = await collectScan(
        '192.168.1.10-12',
        adapter,
        includePortProbe: true,
        probePorts: const <int>[80],
      );

      expect(events.whereType<SubnetScanFailed>(), isEmpty);
      final hosts = hostsOf(events);
      expect(hosts.map((host) => host.ip), <String>['192.168.1.11']);
      expect(hosts.single.hostname, isNull);
      expect(hosts.single.openPorts, isEmpty);
      expect(adapter.reverseDnsCalls, contains('192.168.1.11'));
    });
  });

  group('PlatformSubnetProbeAdapter parsing', () {
    test('exposes the hybrid TCP probe port list', () {
      expect(PlatformSubnetProbeAdapter.defaultTcpProbePorts, <int>[
        80,
        443,
        445,
        22,
        135,
        53,
        8080,
        62078,
      ]);
    });

    test('parses ip neigh output and skips unusable states', () {
      const text = '''
192.168.1.1 dev wlan0 lladdr aa:bb:cc:dd:ee:ff REACHABLE
192.168.1.2 dev wlan0  FAILED
192.168.1.3 dev wlan0 lladdr 11:22:33:44:55:66 STALE
192.168.1.4 dev wlan0
not-an-ip dev wlan0 lladdr 11:22:33:44:55:67 REACHABLE
192.168.1.5 dev wlan0 lladdr 00:00:00:00:00:00 REACHABLE
''';

      final parsed = PlatformSubnetProbeAdapter.parseIpNeigh(text);

      expect(parsed, <String, String>{
        '192.168.1.1': 'AA:BB:CC:DD:EE:FF',
        '192.168.1.3': '11:22:33:44:55:66',
      });
    });

    test('parses /proc/net/arp and skips zero flags and bad MACs', () {
      const text = '''
IP address       HW type     Flags       HW address            Mask     Device
192.168.1.1      0x1         0x2         AA:BB:CC:DD:EE:FF     *        wlan0
192.168.1.2      0x1         0x0         00:00:00:00:00:00     *        wlan0
192.168.1.3      0x1         0x2         not-a-mac             *        wlan0
192.168.1.4      0x1         0x2         00:00:00:00:00:00     *        wlan0
garbage
''';

      final parsed = PlatformSubnetProbeAdapter.parseArpTable(text);

      expect(parsed, <String, String>{'192.168.1.1': 'AA:BB:CC:DD:EE:FF'});
    });

    test('detects ICMP permission failures in stderr', () {
      expect(
        PlatformSubnetProbeAdapter.icmpPermissionDenied(
          'ping: socket: Operation not permitted',
        ),
        isTrue,
      );
      expect(
        PlatformSubnetProbeAdapter.icmpPermissionDenied(
          'ping: permission denied',
        ),
        isTrue,
      );
      expect(
        PlatformSubnetProbeAdapter.icmpPermissionDenied(
          '64 bytes from 1.1.1.1: time=1.2 ms',
        ),
        isFalse,
      );
      expect(PlatformSubnetProbeAdapter.icmpPermissionDenied(''), isFalse);
    });

    test('recognizes refused connections across platforms', () {
      SocketException refused(int code) => SocketException(
        'connect failed',
        osError: OSError('Connection refused', code),
      );

      for (final code in <int>[111, 61, 10061]) {
        expect(
          PlatformSubnetProbeAdapter.isConnectionRefused(refused(code)),
          isTrue,
          reason: 'errno=$code',
        );
      }
      expect(
        PlatformSubnetProbeAdapter.isConnectionRefused(
          const SocketException('Connection refused'),
        ),
        isTrue,
      );
      expect(
        PlatformSubnetProbeAdapter.isConnectionRefused(
          const SocketException(
            'connect failed',
            osError: OSError('ECONNREFUSED', 99),
          ),
        ),
        isTrue,
      );
      expect(
        PlatformSubnetProbeAdapter.isConnectionRefused(
          SocketException(
            'timed out',
            osError: OSError('Connection timed out', 110),
          ),
        ),
        isFalse,
      );
      expect(
        PlatformSubnetProbeAdapter.isConnectionRefused(
          SocketException(
            'network is unreachable',
            osError: OSError('Network is unreachable', 101),
          ),
        ),
        isFalse,
      );
    });
  });

  group('PlatformSubnetProbeAdapter live probes', () {
    late Directory scriptDir;
    late String okPing;
    late String blockedPing;
    late String blockedHangPing;
    late String missPing;
    late String hangPing;

    setUpAll(() async {
      if (Platform.isWindows) return;
      scriptDir = await Directory.systemTemp.createTemp('pingtools_ping_');
      okPing = await writePingScript(
        scriptDir,
        'ok.sh',
        '#!/bin/sh\n'
            'printf "64 bytes from 127.0.0.1: icmp_seq=1 ttl=64 time=0.123 ms\\n"\n'
            'exit 0\n',
      );
      blockedPing = await writePingScript(
        scriptDir,
        'blocked.sh',
        '#!/bin/sh\n'
            'echo "ping: socket: Operation not permitted" >&2\n'
            'exit 2\n',
      );
      blockedHangPing = await writePingScript(
        scriptDir,
        'blocked_hang.sh',
        '#!/bin/sh\n'
            'echo "ping: socket: Operation not permitted" >&2\n'
            'sleep 5\n'
            'exit 2\n',
      );
      missPing = await writePingScript(
        scriptDir,
        'miss.sh',
        '#!/bin/sh\nexit 1\n',
      );
      hangPing = await writePingScript(
        scriptDir,
        'hang.sh',
        '#!/bin/sh\nsleep 5\nexit 1\n',
      );
    });

    tearDownAll(() async {
      if (Platform.isWindows) return;
      if (scriptDir.existsSync()) {
        await scriptDir.delete(recursive: true);
      }
    });

    test('treats an ICMP reply as reachable', () async {
      if (Platform.isWindows) return;
      final adapter = PlatformSubnetProbeAdapter(
        pingExecutables: <String>[okPing],
        tcpProbePorts: const <int>[],
      );

      final outcome = await adapter.probeHost(
        '127.0.0.1',
        timeoutMs: 500,
        icmpEnabled: true,
      );

      expect(outcome.reachable, isTrue);
      expect(outcome.method, 'icmp');
      expect(outcome.icmpBlocked, isFalse);
      expect(outcome.rttMs, closeTo(0.123, 0.001));
    });

    test('flags ICMP permission denial for the scan-level fallback', () async {
      if (Platform.isWindows) return;
      final adapter = PlatformSubnetProbeAdapter(
        pingExecutables: <String>[blockedPing],
        tcpProbePorts: const <int>[],
      );

      final outcome = await adapter.probeHost(
        '127.0.0.1',
        timeoutMs: 500,
        icmpEnabled: true,
      );

      expect(outcome.reachable, isFalse);
      expect(outcome.icmpBlocked, isTrue);
      expect(outcome.launchFailed, isFalse);
    });

    test(
      'signals ICMP permission denial immediately while ping hangs',
      () async {
        if (Platform.isWindows) return;
        final adapter = PlatformSubnetProbeAdapter(
          pingExecutables: <String>[blockedHangPing],
          tcpProbePorts: const <int>[],
        );

        final clock = Stopwatch()..start();
        final outcome = await adapter.probeHost(
          '127.0.0.1',
          timeoutMs: 3000,
          icmpEnabled: true,
        );
        clock.stop();

        expect(outcome.icmpBlocked, isTrue);
        // The normal process timeout would be timeoutMs + 800 ms; a hanging
        // ping would blow past this bound.
        expect(clock.elapsed, lessThan(const Duration(milliseconds: 1500)));
      },
    );

    test('falls back to a TCP RST when ICMP is blocked', () async {
      if (Platform.isWindows) return;
      final closedPort = await closedLoopbackPort();
      final adapter = PlatformSubnetProbeAdapter(
        pingExecutables: <String>[blockedPing],
        tcpProbePorts: <int>[closedPort],
      );

      final outcome = await adapter.probeHost(
        '127.0.0.1',
        timeoutMs: 500,
        icmpEnabled: true,
      );

      expect(outcome.reachable, isTrue);
      expect(outcome.method, 'tcp');
      expect(outcome.icmpBlocked, isTrue);
    });

    test('flags a missing ping binary as launchFailed', () async {
      final adapter = PlatformSubnetProbeAdapter(
        pingExecutables: const <String>['/definitely/missing/ping'],
        tcpProbePorts: const <int>[],
      );

      final outcome = await adapter.probeHost(
        '127.0.0.1',
        timeoutMs: 300,
        icmpEnabled: true,
      );

      expect(outcome.reachable, isFalse);
      expect(outcome.launchFailed, isTrue);
      expect(outcome.icmpBlocked, isFalse);
    });

    test('still probes TCP when the ping binary cannot launch', () async {
      final closedPort = await closedLoopbackPort();
      final adapter = PlatformSubnetProbeAdapter(
        pingExecutables: const <String>['/definitely/missing/ping'],
        tcpProbePorts: <int>[closedPort],
      );

      final outcome = await adapter.probeHost(
        '127.0.0.1',
        timeoutMs: 300,
        icmpEnabled: true,
      );

      expect(outcome.reachable, isTrue);
      expect(outcome.method, 'tcp');
      expect(outcome.launchFailed, isTrue);
    });

    test(
      'cancelActive leaves the adapter reusable for the next scan',
      () async {
        final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(server.close);
        final adapter = PlatformSubnetProbeAdapter(
          tcpProbePorts: <int>[server.port],
        );

        adapter.cancelActive();

        final host = await adapter.probeHost(
          '127.0.0.1',
          timeoutMs: 300,
          icmpEnabled: false,
        );
        expect(host.reachable, isTrue);
        expect(host.method, 'tcp');

        final ports = await adapter.probePorts('127.0.0.1', <int>[server.port]);
        expect(ports, <int>[server.port]);
      },
    );

    test('cancelActive aborts an in-flight hung ping', () async {
      if (Platform.isWindows) return;
      final adapter = PlatformSubnetProbeAdapter(
        pingExecutables: <String>[hangPing],
        tcpProbePorts: const <int>[],
      );

      final clock = Stopwatch()..start();
      final pending = adapter.probeHost(
        '127.0.0.1',
        timeoutMs: 5000,
        icmpEnabled: true,
      );
      await Future<void>.delayed(const Duration(milliseconds: 200));
      adapter.cancelActive();
      final outcome = await pending.timeout(const Duration(seconds: 2));
      clock.stop();

      expect(outcome.reachable, isFalse);
      // Without cancellation the ping would run until timeoutMs + 800 ms.
      expect(clock.elapsed, lessThan(const Duration(milliseconds: 1500)));
    });

    test('reverseDns rejects malformed addresses without throwing', () async {
      final adapter = PlatformSubnetProbeAdapter();

      expect(await adapter.reverseDns('not-an-ip'), isNull);
    });

    test('neighbors reads a custom ARP table fixture', () async {
      final directory = await Directory.systemTemp.createTemp('pingtools_arp_');
      addTearDown(() => directory.delete(recursive: true));
      final arpFile = File('${directory.path}/arp');
      await arpFile.writeAsString('''
IP address       HW type     Flags       HW address            Mask     Device
192.168.44.1     0x1         0x2         AA:BB:CC:DD:EE:FF     *        wlan0
192.168.44.2     0x1         0x0         00:00:00:00:00:00     *        wlan0
''');
      final adapter = PlatformSubnetProbeAdapter(arpFilePath: arpFile.path);

      final neighbors = await adapter.neighbors();

      expect(neighbors['192.168.44.1'], 'AA:BB:CC:DD:EE:FF');
      expect(neighbors.containsKey('192.168.44.2'), isFalse);
    });

    test('treats a refused TCP connect (RST) as proof of life', () async {
      final closedPort = await closedLoopbackPort();
      final adapter = PlatformSubnetProbeAdapter(
        tcpProbePorts: <int>[closedPort],
      );

      final outcome = await adapter.probeHost(
        '127.0.0.1',
        timeoutMs: 300,
        icmpEnabled: false,
      );

      expect(outcome.reachable, isTrue);
      expect(outcome.method, 'tcp');
      expect(outcome.rttMs, greaterThanOrEqualTo(0));
      expect(outcome.icmpBlocked, isFalse);
    });

    test('treats an accepted TCP connect as reachable', () async {
      final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(server.close);
      final adapter = PlatformSubnetProbeAdapter(
        tcpProbePorts: <int>[server.port],
      );

      final outcome = await adapter.probeHost(
        '127.0.0.1',
        timeoutMs: 300,
        icmpEnabled: false,
      );

      expect(outcome.reachable, isTrue);
      expect(outcome.method, 'tcp');
    });

    test('falls back to TCP when ICMP misses', () async {
      if (Platform.isWindows) return;
      final closedPort = await closedLoopbackPort();
      final adapter = PlatformSubnetProbeAdapter(
        pingExecutables: <String>[missPing],
        tcpProbePorts: <int>[closedPort],
      );

      final outcome = await adapter.probeHost(
        '127.0.0.1',
        timeoutMs: 300,
        icmpEnabled: true,
      );

      expect(outcome.reachable, isTrue);
      expect(outcome.method, 'tcp');
      expect(outcome.icmpBlocked, isFalse);
    });

    test('kills a hung ping and still falls back to TCP', () async {
      if (Platform.isWindows) return;
      final closedPort = await closedLoopbackPort();
      final adapter = PlatformSubnetProbeAdapter(
        pingExecutables: <String>[hangPing],
        tcpProbePorts: <int>[closedPort],
      );

      final clock = Stopwatch()..start();
      final outcome = await adapter.probeHost(
        '127.0.0.1',
        timeoutMs: 150,
        icmpEnabled: true,
      );
      clock.stop();

      expect(outcome.reachable, isTrue);
      expect(outcome.method, 'tcp');
      expect(clock.elapsed, lessThan(const Duration(seconds: 3)));
    });

    test('returns unreachable when no TCP ports are configured', () async {
      final adapter = PlatformSubnetProbeAdapter(tcpProbePorts: const <int>[]);

      final outcome = await adapter.probeHost(
        '203.0.113.7',
        timeoutMs: 150,
        icmpEnabled: false,
      );

      expect(outcome.reachable, isFalse);
      expect(outcome.method, isNull);
    });

    test('probePorts reports only listening loopback ports', () async {
      final openServer = await ServerSocket.bind(
        InternetAddress.loopbackIPv4,
        0,
      );
      addTearDown(openServer.close);
      final closedPort = await closedLoopbackPort();
      final adapter = PlatformSubnetProbeAdapter();

      final open = await adapter.probePorts('127.0.0.1', <int>[
        openServer.port,
        closedPort,
      ]);

      expect(open, <int>[openServer.port]);
    });
  });
}

Future<int> closedLoopbackPort() async {
  final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  final port = server.port;
  await server.close();
  return port;
}
