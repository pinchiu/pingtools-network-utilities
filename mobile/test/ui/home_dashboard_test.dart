import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter_localizations/flutter_localizations.dart'
    show GlobalWidgetsLocalizations;
import 'package:flutter_test/flutter_test.dart';
import 'package:pingtools/core/app_settings.dart';
import 'package:pingtools/core/models.dart';
import 'package:pingtools/core/native_bridge.dart';
import 'package:pingtools/core/net/network_monitor.dart';
import 'package:pingtools/ui/screens/home_screen.dart';
import 'package:pingtools/ui/screens/ping_screen.dart';
import 'package:pingtools/ui/theme.dart';
import 'package:pingtools/ui/tool_registry.dart';
import 'package:pingtools/ui/widgets/dashboard_charts.dart';
import 'package:shared_preferences/shared_preferences.dart';

const List<String> _watcherCodes = <String>[
  'CF',
  'GO',
  'GH',
  'DH',
  'NP',
  'MS',
  'AW',
  'CG',
];

const List<String> _toolIds = <String>[
  'ping',
  'geo',
  'trace',
  'ports',
  'dns',
  'whois',
  'subnet',
  'wol',
  'connection',
  'http',
];

const List<Brightness> _brightnesses = <Brightness>[
  Brightness.dark,
  Brightness.light,
];

const List<Locale> _locales = <Locale>[Locale('en'), Locale('zh')];

/// Deterministic dashboard source: fixed topology, fixed latencies and a
/// telemetry stream whose second sample yields exactly D 75 KB/s / U 9.8 KB/s.
class _FakeNetworkTelemetryAdapter implements NetworkTelemetryAdapter {
  static const int _baseTimestampMs = 1700000000000;
  static const int _baseRxBytes = 512000;
  static const int _baseTxBytes = 128000;

  /// 75 * 1024 bytes over a one-second window renders as `75 KB/s`.
  static const int _downDeltaBytes = 75 * 1024;

  /// 10036 bytes over a one-second window renders as `9.8 KB/s`.
  static const int _upDeltaBytes = 10036;

  int telemetryCalls = 0;

  @override
  Future<ConnectionInfo> connectionInfo() async => const ConnectionInfo(
    connectionType: 'Wi-Fi',
    deviceName: 'Pixel',
    localIpv4: '192.168.1.27',
    prefixLength: 24,
    gateway: '192.168.1.1',
    wifi: WifiDetails(ssid: 'Home Wi-Fi 5G', rssiDbm: -64, signalPercent: 72),
    mobileOperator: 'T-Mobile',
    cellularSignalPercent: 62,
  );

  @override
  Future<NetworkTelemetry> networkTelemetry() async {
    final tick = telemetryCalls++;
    return NetworkTelemetry(
      timestampMs: _baseTimestampMs + tick * 1000,
      rxBytes: _baseRxBytes + tick * _downDeltaBytes,
      txBytes: _baseTxBytes + tick * _upDeltaBytes,
    );
  }

  @override
  Future<PublicIpInfo> publicIp() async =>
      const PublicIpInfo(ip: '73.162.24.117', isp: 'Comcast Cable');

  @override
  Future<double?> probeLatency(
    String host, {
    int port = 443,
    Duration timeout = const Duration(milliseconds: 900),
  }) async {
    if (host == '192.168.1.1') return 2.0;
    return 15.0;
  }

  @override
  Future<Set<int>> sampleActiveSubnetOctets({
    String? localIp,
    String? gateway,
    Duration timeout = const Duration(milliseconds: 150),
    int concurrency = 48,
  }) async => <int>{1, 27, 42, 88};
}

Widget _host({
  required Widget home,
  required Brightness brightness,
  required Locale locale,
}) {
  return CupertinoApp(
    theme: buildAppTheme(brightness),
    locale: locale,
    supportedLocales: const <Locale>[Locale('en'), Locale('zh')],
    localizationsDelegates: const <LocalizationsDelegate<dynamic>>[
      GlobalCupertinoLocalizations.delegate,
      GlobalWidgetsLocalizations.delegate,
    ],
    home: home,
  );
}

/// Builds a monitor whose dashboard is fully populated: two refreshes make the
/// traffic history contain a real delta instead of only the zero baseline.
Future<NetworkMonitor> _readyMonitor() async {
  final monitor = NetworkMonitor(adapter: _FakeNetworkTelemetryAdapter());
  await monitor.refresh();
  await monitor.refresh();
  return monitor;
}

/// Pumps the dashboard on a realistic phone viewport and returns its monitor.
Future<NetworkMonitor> _pumpDashboard(
  WidgetTester tester, {
  Brightness brightness = Brightness.dark,
  Locale locale = const Locale('en'),
}) async {
  tester.view.physicalSize = const Size(1170, 2532);
  tester.view.devicePixelRatio = 3.0;
  addTearDown(tester.view.reset);

  final monitor = await _readyMonitor();
  addTearDown(monitor.dispose);

  await tester.pumpWidget(
    _host(
      brightness: brightness,
      locale: locale,
      home: HomeScreen(monitor: monitor, checkUpdatesOnStart: false),
    ),
  );
  await tester.pumpAndSettle();
  return monitor;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  setUp(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    await AppSettings.instance.init();
    messenger.setMockMethodCallHandler(NativeBridge.channel, (call) async {
      if (call.method == 'appVersion') return '2.0.1';
      return null;
    });
  });

  tearDown(() {
    messenger.setMockMethodCallHandler(NativeBridge.channel, null);
  });

  group('dashboard snapshot', () {
    for (final brightness in _brightnesses) {
      for (final locale in _locales) {
        final themeName = brightness == Brightness.dark ? 'dark' : 'light';
        final localeName = locale.languageCode;

        testWidgets(
          'renders topology, watchers, signal and traffic ($themeName/$localeName)',
          (tester) async {
            final monitor = await _pumpDashboard(
              tester,
              brightness: brightness,
              locale: locale,
            );

            // The fake adapter must actually drive the snapshot the widgets read.
            expect(monitor.snapshot.currentDownBps, closeTo(75 * 1024, 0.001));
            expect(monitor.snapshot.currentUpBps, closeTo(10036, 0.001));
            expect(monitor.snapshot.activeSubnetHosts, 4);
            for (final octet in const <int>[1, 27, 42, 88]) {
              expect(
                monitor.snapshot.subnetActivity[octet],
                1.0,
                reason: 'octet $octet is active',
              );
            }
            expect(
              monitor.snapshot.watchers.every(
                (watcher) => watcher.state == WatcherState.online,
              ),
              isTrue,
            );

            // Topology: device -> router -> internet with RTT connectors.
            expect(find.text('Pixel'), findsOneWidget);
            expect(find.text('192.168.1.27'), findsOneWidget);
            expect(find.text('Home Wi-Fi 5G'), findsOneWidget);
            expect(find.text('192.168.1.1'), findsOneWidget);
            expect(find.text('Comcast Cable'), findsOneWidget);
            expect(find.text('73.162.24.117'), findsOneWidget);
            // 2 ms / 15 ms are the rendered forms of the requested 2 / 15 ms.
            expect(find.text('2 ms'), findsOneWidget);
            expect(find.text('15 ms'), findsOneWidget);
            expect(
              find.descendant(
                of: find.byKey(const ValueKey<String>('gateway-rtt')),
                matching: find.text('2 ms'),
              ),
              findsOneWidget,
              reason: 'gateway connector shows its measured RTT',
            );
            expect(
              find.descendant(
                of: find.byKey(const ValueKey<String>('internet-rtt')),
                matching: find.text('15 ms'),
              ),
              findsOneWidget,
              reason: 'internet connector shows its measured RTT',
            );

            // All eight service watcher tiles plus their online tally.
            for (final code in _watcherCodes) {
              expect(
                find.byKey(ValueKey<String>('watcher-$code')),
                findsOneWidget,
                reason: 'watcher $code',
              );
              expect(find.text(code), findsOneWidget);
            }
            expect(find.text('8/8'), findsOneWidget);

            // Signal legend labels come from connection details.
            expect(find.textContaining('72%'), findsOneWidget);
            expect(find.textContaining('62%'), findsOneWidget);
            expect(find.text('Home Wi-Fi 5G 72%'), findsOneWidget);
            expect(find.text('T-Mobile 62%'), findsOneWidget);

            // All painted charts are mounted with their live model inputs.
            expect(find.byType(SignalHistoryChart), findsOneWidget);
            final signal = tester.widget<SignalHistoryChart>(
              find.byType(SignalHistoryChart),
            );
            expect(signal.wifiPercent, 72);
            expect(signal.cellularPercent, 62);
            expect(signal.wifiLabel, 'Home Wi-Fi 5G');
            expect(signal.cellularLabel, 'T-Mobile');

            expect(find.byType(SubnetMatrixChart), findsOneWidget);
            final subnet = tester.widget<SubnetMatrixChart>(
              find.byType(SubnetMatrixChart),
            );
            expect(subnet.activity, hasLength(NetworkMonitor.subnetCellCount));
            for (final octet in const <int>[1, 27, 42, 88]) {
              expect(
                subnet.activity[octet],
                1.0,
                reason: 'subnet chart lights up octet $octet',
              );
            }

            expect(find.byType(TrafficHistoryChart), findsOneWidget);
            final traffic = tester.widget<TrafficHistoryChart>(
              find.byType(TrafficHistoryChart),
            );
            expect(traffic.currentDownBps, closeTo(75 * 1024, 0.001));
            expect(traffic.currentUpBps, closeTo(10036, 0.001));
            expect(find.text('D 75 KB/s'), findsOneWidget);
            expect(find.text('U 9.8 KB/s'), findsOneWidget);
            expect(
              find.descendant(
                of: find.byType(TrafficHistoryChart),
                matching: find.text('D 75 KB/s'),
              ),
              findsOneWidget,
              reason: 'traffic chart overlay shows the live download rate',
            );
            expect(
              find.descendant(
                of: find.byType(TrafficHistoryChart),
                matching: find.text('U 9.8 KB/s'),
              ),
              findsOneWidget,
              reason: 'traffic chart overlay shows the live upload rate',
            );
            expect(
              find.text(locale.languageCode == 'zh' ? '4 台' : '4 hosts'),
              findsOneWidget,
            );

            expect(tester.takeException(), isNull);
          },
        );
      }
    }
  });

  testWidgets(
    'hamburger opens the tools drawer with all ten tools + Settings',
    (tester) async {
      await _pumpDashboard(tester);

      expect(find.byKey(const ValueKey<String>('tools-drawer')), findsNothing);
      expect(
        find.byKey(const ValueKey<String>('all-tools-grid')),
        findsOneWidget,
      );

      await tester.tap(find.byKey(const ValueKey<String>('tools-menu-button')));
      await tester.pumpAndSettle();

      expect(
        find.byKey(const ValueKey<String>('tools-drawer')),
        findsOneWidget,
      );
      expect(_toolIds, hasLength(10));
      for (final id in _toolIds) {
        final row = find.byKey(ValueKey<String>('drawer-tool-$id'));
        expect(row, findsOneWidget, reason: 'drawer row for $id');
        final tool = toolById(id);
        expect(tool, isNotNull, reason: 'registry entry for $id');
        expect(
          find.descendant(of: row, matching: find.text(tool!.titleEn)),
          findsOneWidget,
          reason: 'drawer row for $id shows its title',
        );
      }
      final settingsRow = find.byKey(const ValueKey<String>('drawer-settings'));
      expect(settingsRow, findsOneWidget);
      expect(
        find.descendant(of: settingsRow, matching: find.text('Settings')),
        findsOneWidget,
      );

      // The page grid is suspended behind the opaque drawer.
      expect(
        find.byKey(const ValueKey<String>('all-tools-grid')),
        findsNothing,
      );

      await tester.tap(find.byKey(const ValueKey<String>('close-tools-menu')));
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey<String>('tools-drawer')), findsNothing);
      expect(
        find.byKey(const ValueKey<String>('all-tools-grid')),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('tapping the CF watcher opens Ping pre-filled with 1.1.1.1', (
    tester,
  ) async {
    await _pumpDashboard(tester);

    await tester.tap(find.byKey(const ValueKey<String>('watcher-CF')));
    await tester.pumpAndSettle();

    expect(find.byType(PingScreen), findsOneWidget);
    final field = tester.widget<EditableText>(
      find.descendant(
        of: find.byType(PingScreen),
        matching: find.byType(EditableText),
      ),
    );
    expect(field.controller.text, '1.1.1.1');
    expect(tester.takeException(), isNull);
  });

  testWidgets('no layout overflow in light, dark, English or 繁體中文', (
    tester,
  ) async {
    for (final brightness in _brightnesses) {
      for (final locale in _locales) {
        final themeName = brightness == Brightness.dark ? 'dark' : 'light';
        final reason = '$themeName/${locale.languageCode}';

        await _pumpDashboard(tester, brightness: brightness, locale: locale);

        // Every dashboard panel participates in layout, including off-screen
        // scroll content, so any RenderFlex overflow surfaces here.
        expect(
          find.byKey(const ValueKey<String>('topology-card')),
          findsOneWidget,
          reason: reason,
        );
        expect(
          find.byKey(const ValueKey<String>('all-tools-grid')),
          findsOneWidget,
          reason: reason,
        );
        expect(tester.takeException(), isNull, reason: reason);

        // Exercise the scroll path down to the tools grid and footer.
        await tester.drag(
          find.byType(SingleChildScrollView),
          const Offset(0, -700),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull, reason: '$reason after scroll');

        await tester.tap(
          find.byKey(const ValueKey<String>('tools-menu-button')),
        );
        await tester.pumpAndSettle();
        expect(
          find.byKey(const ValueKey<String>('tools-drawer')),
          findsOneWidget,
          reason: reason,
        );
        expect(tester.takeException(), isNull, reason: reason);

        await tester.tap(
          find.byKey(const ValueKey<String>('close-tools-menu')),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull, reason: reason);
      }
    }
  });
}
