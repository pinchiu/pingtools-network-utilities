import 'dart:async';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter_localizations/flutter_localizations.dart'
    show GlobalWidgetsLocalizations;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pingtools/core/app_settings.dart';
import 'package:pingtools/core/models.dart';
import 'package:pingtools/core/native_bridge.dart';
import 'package:pingtools/core/net/subnet_scanner.dart';
import 'package:pingtools/ui/screens/ping_screen.dart';
import 'package:pingtools/ui/screens/subnet_screen.dart';
import 'package:pingtools/ui/theme.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Deterministic in-memory adapter for the subnet discovery seam.
///
/// The fixture models the production hybrid behaviour:
/// * `.1` answers ICMP (gateway),
/// * `.2` is the local device (the scanner tags it without probing),
/// * `.3` misses ICMP and is proven alive by a TCP RST/connect fallback,
///   with reverse DNS and ARP enrichment, plus an open SSH port.
class FakeSubnetProbeAdapter extends SubnetProbeAdapter {
  FakeSubnetProbeAdapter({
    this.connection = const ConnectionInfo(
      connectionType: 'wifi',
      localIpv4: '192.168.1.2',
      prefixLength: 24,
      gateway: '192.168.1.1',
    ),
    Map<String, HostProbeOutcome>? outcomes,
    Map<String, String?>? hostnames,
    Map<String, String>? neighbors,
    Map<String, List<int>>? openPorts,
    this.throwOnConnection = false,
  }) : outcomes = {...?outcomes},
       hostnames = {...?hostnames},
       neighborMap = {...?neighbors},
       openPorts = {...?openPorts};

  final ConnectionInfo connection;
  final bool throwOnConnection;
  final Map<String, HostProbeOutcome> outcomes;
  final Map<String, String?> hostnames;
  final Map<String, String> neighborMap;
  final Map<String, List<int>> openPorts;

  final List<String> probeCalls = <String>[];
  final List<bool> icmpFlags = <bool>[];
  final List<String> reverseDnsCalls = <String>[];
  final List<String> portProbeCalls = <String>[];
  final Map<String, Completer<void>> blockers = <String, Completer<void>>{};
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
    return hostnames[ip];
  }

  @override
  Future<Map<String, String>> neighbors() async => neighborMap;

  @override
  Future<List<int>> probePorts(
    String ip,
    List<int> ports, {
    int timeoutMs = 400,
    int concurrency = 8,
  }) async {
    portProbeCalls.add(ip);
    return openPorts[ip] ?? const <int>[];
  }

  @override
  void cancelActive() {
    cancelCalls++;
  }
}

/// The deterministic LAN fixture shared by the widget and ViewModel tests.
FakeSubnetProbeAdapter lanAdapter() {
  return FakeSubnetProbeAdapter(
    outcomes: <String, HostProbeOutcome>{
      '192.168.1.1': const HostProbeOutcome(
        reachable: true,
        rttMs: 2.0,
        method: 'icmp',
      ),
      // `.3` is the TCP-only host: ICMP missed, a TCP RST/connect succeeded.
      '192.168.1.3': const HostProbeOutcome(
        reachable: true,
        rttMs: 11.4,
        method: 'tcp',
      ),
    },
    hostnames: <String, String?>{
      '192.168.1.1': 'router.local',
      '192.168.1.2': 'phone.local',
      '192.168.1.3': 'nas.local',
    },
    neighbors: <String, String>{
      '192.168.1.1': 'AA:BB:CC:DD:EE:01',
      '192.168.1.2': 'AA:BB:CC:DD:EE:02',
      '192.168.1.3': 'AA:BB:CC:DD:EE:03',
    },
    openPorts: <String, List<int>>{
      '192.168.1.3': <int>[22],
    },
  );
}

Widget hostApp(Widget child, {Locale locale = const Locale('en')}) {
  return CupertinoApp(
    theme: buildAppTheme(Brightness.dark),
    locale: locale,
    supportedLocales: const <Locale>[Locale('en'), Locale('zh')],
    localizationsDelegates: const [
      GlobalCupertinoLocalizations.delegate,
      GlobalWidgetsLocalizations.delegate,
    ],
    home: child,
  );
}

/// Settles frames plus the 300 ms `AppSettings.rememberInput` debounce timer.
Future<void> settle(WidgetTester tester) async {
  await tester.pumpAndSettle();
  await tester.pump(const Duration(milliseconds: 350));
  await tester.pumpAndSettle();
}

Finder get cidrField => find.byType(CupertinoTextField).first;

Finder get filterField => find.byType(CupertinoTextField).last;

String cidrText(WidgetTester tester) {
  return tester
      .widget<CupertinoTextField>(find.byType(CupertinoTextField).first)
      .controller!
      .text;
}

double hostTop(WidgetTester tester, String ip) {
  return tester.getTopLeft(find.text(ip)).dy;
}

void expectIpOrder(WidgetTester tester, List<String> ips) {
  final tops = <String, double>{for (final ip in ips) ip: hostTop(tester, ip)};
  for (var i = 1; i < ips.length; i++) {
    expect(
      tops[ips[i - 1]]! < tops[ips[i]]!,
      isTrue,
      reason: '${ips[i - 1]} should render above ${ips[i]}',
    );
  }
}

Future<void> pumpScannedSubnet(
  WidgetTester tester,
  FakeSubnetProbeAdapter adapter, {
  Locale locale = const Locale('en'),
  Size size = const Size(800, 600),
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);

  await tester.pumpWidget(
    hostApp(SubnetScreen(probeAdapter: adapter), locale: locale),
  );
  await settle(tester);

  await tester.enterText(cidrField, '192.168.1.1-5');
  await tester.pump();
  await tester.tap(find.byType(CupertinoSwitch));
  await tester.pump();
  await tester.tap(find.text(locale.languageCode == 'zh' ? '掃描' : 'Scan'));
  await settle(tester);
}

Future<void> waitForScan(SubnetViewModel vm) async {
  final deadline = DateTime.now().add(const Duration(seconds: 3));
  while (vm.scanning) {
    if (DateTime.now().isAfter(deadline)) {
      fail('subnet scan did not finish');
    }
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late TestDefaultBinaryMessenger messenger;
  late List<MethodCall> nativeCalls;

  const connectionPayload = <String, Object?>{
    'connectionType': 'wifi',
    'localIpv4': '192.168.1.2',
    'localIpv6': null,
    'prefixLength': 24,
    'gateway': '192.168.1.1',
    'dnsServers': <String>['192.168.1.1'],
    'isVpn': false,
    'wifi': <String, Object?>{'ssid': 'Deterministic Wi-Fi'},
  };

  setUp(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    await AppSettings.instance.init();
    await AppSettings.instance.flushInputs();

    messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    nativeCalls = <MethodCall>[];
    messenger.setMockMethodCallHandler(NativeBridge.channel, (call) async {
      nativeCalls.add(call);
      switch (call.method) {
        case 'connectionInfo':
          return connectionPayload;
        case 'appVersion':
          return '2.0.1';
        default:
          return null;
      }
    });
  });

  tearDown(() async {
    await AppSettings.instance.flushInputs();
    messenger.setMockMethodCallHandler(NativeBridge.channel, null);
  });

  group('SubnetViewModel', () {
    test(
      'auto-detect fills an empty CIDR input and exposes suggestions',
      () async {
        final vm = SubnetViewModel(probeAdapter: lanAdapter());
        addTearDown(vm.dispose);

        expect(vm.cidrController.text, isEmpty);

        await vm.detect();

        expect(vm.detecting, isFalse);
        expect(vm.detectError, isNull);
        expect(vm.cidrController.text, '192.168.1.0/24');
        expect(vm.detected?.localIp, '192.168.1.2');
        expect(vm.detected?.gateway, '192.168.1.1');
        // Gateway and local IP share the same network, so only the subnet is
        // offered as a distinct suggestion.
        expect(vm.suggestions.map((suggestion) => suggestion.value), <String>[
          '192.168.1.0/24',
        ]);
        expect(vm.suggestions.single.kind, SubnetSuggestionKind.subnet);
        expect(vm.plannedHosts, 254);
      },
    );

    test('detect(forceApply: true) overwrites a user-typed CIDR', () async {
      final vm = SubnetViewModel(probeAdapter: lanAdapter());
      addTearDown(vm.dispose);

      await vm.detect();
      vm.cidrController.text = '10.0.0.0/24';
      vm.markEdited();

      // An implicit detection never clobbers an edited field...
      await vm.detect();
      expect(vm.cidrController.text, '10.0.0.0/24');

      // ...but the explicit Detect tap must force-apply the detected subnet.
      await vm.detect(forceApply: true);
      expect(vm.cidrController.text, '192.168.1.0/24');
      expect(
        vm.cidrController.selection,
        const TextSelection.collapsed(offset: '192.168.1.0/24'.length),
      );
    });

    test(
      'scan streams gateway, local and TCP-only hosts with enrichment',
      () async {
        await AppSettings.instance.setPrefBool('subnet_ports', true);
        final adapter = lanAdapter();
        final vm = SubnetViewModel(probeAdapter: adapter);
        addTearDown(vm.dispose);

        vm.cidrController.text = '192.168.1.1-5';
        expect(vm.plannedHosts, 5);

        await vm.scan();
        await waitForScan(vm);

        expect(vm.error, isNull);
        expect(vm.info?.cidr, '192.168.1.1-5');
        expect(vm.scanned, 5);
        expect(vm.total, 5);
        expect(vm.hosts.map((host) => host.ip), <String>[
          '192.168.1.1',
          '192.168.1.2',
          '192.168.1.3',
        ]);

        final byIp = <String, LanHost>{
          for (final host in vm.hosts) host.ip: host,
        };
        expect(byIp['192.168.1.1']!.isGateway, isTrue);
        expect(byIp['192.168.1.1']!.probeMethod, 'icmp');
        expect(byIp['192.168.1.2']!.isLocal, isTrue);
        expect(byIp['192.168.1.2']!.probeMethod, 'local');
        expect(byIp['192.168.1.3']!.probeMethod, 'tcp');
        expect(byIp['192.168.1.3']!.hostname, 'nas.local');
        expect(byIp['192.168.1.3']!.mac, 'AA:BB:CC:DD:EE:03');
        expect(byIp['192.168.1.3']!.openPorts, <int>[22]);
        expect(vm.includePortProbe, isTrue);
        // `.3` was attempted over ICMP first; the fake then reports the TCP
        // fallback outcome, mirroring a TCP RST after an ICMP miss.
        final tcpIndex = adapter.probeCalls.indexOf('192.168.1.3');
        expect(tcpIndex, greaterThanOrEqualTo(0));
        expect(adapter.icmpFlags[tcpIndex], isTrue);
        expect(adapter.portProbeCalls, contains('192.168.1.3'));
      },
    );

    test('filter narrows hosts and sort reorders them', () async {
      await AppSettings.instance.setPrefBool('subnet_ports', true);
      final vm = SubnetViewModel(probeAdapter: lanAdapter());
      addTearDown(vm.dispose);

      vm.cidrController.text = '192.168.1.1-5';
      await vm.scan();
      await waitForScan(vm);

      expect(vm.visibleHosts.map((host) => host.ip), <String>[
        '192.168.1.1',
        '192.168.1.2',
        '192.168.1.3',
      ]);

      vm.setFilter('nas');
      expect(vm.filter, 'nas');
      expect(vm.matchingHostCount, 1);
      expect(vm.visibleHosts.map((host) => host.ip), <String>['192.168.1.3']);

      vm.setFilter('aa:bb:cc:dd:ee:01');
      expect(vm.visibleHosts.map((host) => host.ip), <String>['192.168.1.1']);

      vm.setFilter('22');
      expect(vm.visibleHosts.map((host) => host.ip), <String>['192.168.1.3']);

      vm.setFilter('');
      vm.setSort(SubnetHostSort.rtt);
      expect(vm.visibleHosts.map((host) => host.ip), <String>[
        '192.168.1.2',
        '192.168.1.1',
        '192.168.1.3',
      ]);

      vm.setSort(SubnetHostSort.ports);
      expect(vm.visibleHosts.map((host) => host.ip), <String>[
        '192.168.1.3',
        '192.168.1.1',
        '192.168.1.2',
      ]);
    });

    test('stop leaves a clean stopped state and ignores late events', () async {
      final adapter = lanAdapter();
      final blocked = Completer<void>();
      adapter.blockers['192.168.1.1'] = blocked;
      final vm = SubnetViewModel(probeAdapter: adapter);
      addTearDown(vm.dispose);

      vm.cidrController.text = '192.168.1.1-5';
      await vm.scan();
      await Future<void>.delayed(const Duration(milliseconds: 30));

      expect(vm.scanning, isTrue);
      await vm.stop();

      expect(vm.scanning, isFalse);
      expect(vm.stopped, isTrue);
      expect(vm.error, isNull);
      final hostsAtStop = vm.hosts.length;

      // A late probe result from the cancelled run must be discarded.
      blocked.complete();
      await Future<void>.delayed(const Duration(milliseconds: 30));

      expect(vm.scanning, isFalse);
      expect(vm.stopped, isTrue);
      expect(vm.error, isNull);
      expect(vm.hosts, hasLength(hostsAtStop));
    });

    test('a manual scan clears a stale detect error', () async {
      final adapter = FakeSubnetProbeAdapter(
        throwOnConnection: true,
        outcomes: <String, HostProbeOutcome>{
          '192.168.1.1': const HostProbeOutcome(
            reachable: true,
            rttMs: 2.0,
            method: 'icmp',
          ),
        },
      );
      final vm = SubnetViewModel(probeAdapter: adapter);
      addTearDown(vm.dispose);

      await vm.detect();
      expect(vm.detectError, 'detectFailed');

      vm.cidrController.text = '192.168.1.1-5';
      await vm.scan();
      expect(vm.detectError, isNull);

      await waitForScan(vm);
      expect(vm.detectError, isNull);
      expect(vm.hosts.map((host) => host.ip), <String>['192.168.1.1']);
    });
  });

  group('SubnetScreen auto-detect', () {
    testWidgets('fills the empty CIDR input with the detected subnet', (
      tester,
    ) async {
      await tester.pumpWidget(
        hostApp(SubnetScreen(probeAdapter: lanAdapter())),
      );
      await settle(tester);

      expect(cidrText(tester), '192.168.1.0/24');
      // The fake adapter keeps the widget tree off the native channel.
      expect(nativeCalls, isEmpty);
    });

    testWidgets(
      'REGRESSION: tapping Detect overwrites a typed CIDR with the detected one',
      (tester) async {
        await tester.pumpWidget(
          hostApp(SubnetScreen(probeAdapter: lanAdapter())),
        );
        await settle(tester);

        await tester.enterText(cidrField, '10.0.0.0/24');
        await tester.pump();
        expect(cidrText(tester), '10.0.0.0/24');

        await tester.tap(find.byIcon(CupertinoIcons.location));
        await settle(tester);

        expect(cidrText(tester), '192.168.1.0/24');
        expect(find.text('10.0.0.0/24'), findsNothing);
      },
    );
  });

  group('SubnetScreen scan results', () {
    testWidgets('renders gateway, local and TCP-only hosts with badges', (
      tester,
    ) async {
      final adapter = lanAdapter();
      await tester.pumpWidget(hostApp(SubnetScreen(probeAdapter: adapter)));
      await settle(tester);

      await tester.enterText(cidrField, '192.168.1.1-5');
      await tester.pump();
      await tester.tap(find.byType(CupertinoSwitch));
      await tester.pump();
      await tester.tap(find.text('Scan'));
      await settle(tester);

      expect(find.text('192.168.1.1'), findsOneWidget);
      expect(find.text('192.168.1.2'), findsOneWidget);
      expect(find.text('192.168.1.3'), findsOneWidget);

      expect(find.text('Gateway'), findsOneWidget);
      expect(find.text('This device'), findsOneWidget);
      expect(find.text('nas.local'), findsOneWidget);
      expect(find.text('AA:BB:CC:DD:EE:03'), findsOneWidget);
      expect(find.text('22 · ssh'), findsOneWidget);
      expect(find.text('ICMP'), findsOneWidget);
      expect(find.text('TCP'), findsOneWidget);

      // `.2` is local, so the scanner never probes it through the adapter.
      expect(adapter.probeCalls, isNot(contains('192.168.1.2')));
      expect(adapter.portProbeCalls, contains('192.168.1.3'));
    });

    testWidgets('filter narrows the host list and sort reorders it', (
      tester,
    ) async {
      await tester.pumpWidget(
        hostApp(SubnetScreen(probeAdapter: lanAdapter())),
      );
      await settle(tester);

      await tester.enterText(cidrField, '192.168.1.1-5');
      await tester.pump();
      await tester.tap(find.byType(CupertinoSwitch));
      await tester.pump();
      await tester.tap(find.text('Scan'));
      await settle(tester);

      expectIpOrder(tester, <String>[
        '192.168.1.1',
        '192.168.1.2',
        '192.168.1.3',
      ]);

      await tester.ensureVisible(filterField);
      await tester.enterText(filterField, 'nas');
      await tester.pump();

      expect(find.text('nas.local'), findsOneWidget);
      expect(find.text('192.168.1.1'), findsNothing);
      expect(find.text('192.168.1.2'), findsNothing);

      await tester.enterText(filterField, '');
      await tester.pump();
      expect(find.text('192.168.1.1'), findsOneWidget);

      await tester.ensureVisible(find.text('RTT'));
      await tester.tap(find.text('RTT'));
      await tester.pump();
      expectIpOrder(tester, <String>[
        '192.168.1.2',
        '192.168.1.1',
        '192.168.1.3',
      ]);

      await tester.ensureVisible(find.text('Ports'));
      await tester.tap(find.text('Ports'));
      await tester.pump();
      expectIpOrder(tester, <String>[
        '192.168.1.3',
        '192.168.1.1',
        '192.168.1.2',
      ]);
    });

    testWidgets('stopping an active scan shows the stopped state cleanly', (
      tester,
    ) async {
      final adapter = lanAdapter();
      final blocked = Completer<void>();
      // Block every probe in a range that excludes the local device, so the
      // stopped scan has zero hosts. Removing the `stopped` guard would make
      // the misleading "No hosts found" empty state reappear here.
      final targets = <String>[
        '192.168.1.10',
        '192.168.1.11',
        '192.168.1.12',
        '192.168.1.13',
        '192.168.1.14',
      ];
      for (final ip in targets) {
        adapter.blockers[ip] = blocked;
      }

      await tester.pumpWidget(hostApp(SubnetScreen(probeAdapter: adapter)));
      await settle(tester);

      await tester.enterText(cidrField, '192.168.1.10-14');
      await tester.pump();
      await tester.tap(find.text('Scan'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      expect(find.text('Stop'), findsOneWidget);
      await tester.tap(find.text('Stop'));
      await tester.pump();

      expect(find.text('Scan stopped'), findsOneWidget);
      expect(find.textContaining('0 hosts found'), findsOneWidget);
      expect(find.text('No hosts found'), findsNothing);

      blocked.complete();
      await tester.pump(const Duration(milliseconds: 50));
      expect(find.text('Scan stopped'), findsOneWidget);
      expect(find.textContaining('0 hosts found'), findsOneWidget);
      expect(find.text('No hosts found'), findsNothing);
    });
  });

  group('SubnetScreen host actions', () {
    testWidgets(
      'action sheet lists cross-tool actions and Ping prefills host',
      (tester) async {
        await tester.pumpWidget(
          hostApp(SubnetScreen(probeAdapter: lanAdapter())),
        );
        await settle(tester);

        await tester.enterText(cidrField, '192.168.1.1-5');
        await tester.pump();
        await tester.tap(find.text('Scan'));
        await settle(tester);

        await tester.ensureVisible(find.text('192.168.1.3'));
        await tester.tap(find.text('192.168.1.3'));
        await settle(tester);

        expect(find.byType(CupertinoActionSheet), findsOneWidget);
        for (final action in <String>[
          'Ping',
          'Port Scan',
          'HTTP Inspect',
          'Wake-on-LAN',
          'Copy IP',
        ]) {
          expect(find.text(action), findsOneWidget, reason: action);
        }
        // The sheet message uses the enriched hostname.
        expect(
          find.descendant(
            of: find.byType(CupertinoActionSheet),
            matching: find.text('nas.local'),
          ),
          findsOneWidget,
        );

        await tester.tap(find.text('Ping'));
        await settle(tester);

        expect(find.byType(PingScreen), findsOneWidget);
        expect(find.text('ICMP latency, loss & jitter'), findsOneWidget);
        final fields = find.byType(CupertinoTextField);
        expect(fields, findsOneWidget);
        expect(
          tester.widget<CupertinoTextField>(fields).controller!.text,
          '192.168.1.3',
        );
      },
    );
  });

  group('SubnetScreen detect error', () {
    testWidgets('manual scan clears a stale detect error banner', (
      tester,
    ) async {
      final adapter = FakeSubnetProbeAdapter(
        throwOnConnection: true,
        outcomes: <String, HostProbeOutcome>{
          '192.168.1.1': const HostProbeOutcome(
            reachable: true,
            rttMs: 2.0,
            method: 'icmp',
          ),
        },
      );

      await tester.pumpWidget(hostApp(SubnetScreen(probeAdapter: adapter)));
      await settle(tester);

      expect(
        find.text('Could not detect your network. Enter a subnet manually.'),
        findsOneWidget,
      );

      await tester.enterText(cidrField, '192.168.1.1-5');
      await tester.pump();
      // Editing alone must not silently hide the stale detection error.
      expect(
        find.text('Could not detect your network. Enter a subnet manually.'),
        findsOneWidget,
      );

      await tester.tap(find.text('Scan'));
      await settle(tester);

      expect(
        find.text('Could not detect your network. Enter a subnet manually.'),
        findsNothing,
      );
      expect(find.text('192.168.1.1'), findsOneWidget);
      expect(find.text('Scan stopped'), findsNothing);
    });
  });

  group('SubnetScreen localisation layout', () {
    for (final locale in const <Locale>[Locale('en'), Locale('zh')]) {
      testWidgets('renders ${locale.languageCode} without overflow', (
        tester,
      ) async {
        final adapter = lanAdapter();
        await pumpScannedSubnet(
          tester,
          adapter,
          locale: locale,
          size: const Size(320, 640),
        );

        expect(tester.takeException(), isNull, reason: 'layout overflow');

        if (locale.languageCode == 'zh') {
          expect(find.text('子網路掃描'), findsOneWidget);
          expect(find.text('閘道'), findsOneWidget);
          expect(find.text('本機'), findsOneWidget);
        } else {
          expect(find.text('Subnet Scanner'), findsOneWidget);
          expect(find.text('Gateway'), findsOneWidget);
          expect(find.text('This device'), findsOneWidget);
        }
        expect(find.text('nas.local'), findsOneWidget);
        expect(find.text('AA:BB:CC:DD:EE:03'), findsOneWidget);
        expect(find.text('22 · ssh'), findsOneWidget);
        expect(tester.takeException(), isNull, reason: 'layout overflow');
      });
    }
  });
}
