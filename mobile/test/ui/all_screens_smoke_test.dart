import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter_localizations/flutter_localizations.dart'
    show GlobalWidgetsLocalizations;
import 'package:flutter_test/flutter_test.dart';
import 'package:pingtools/core/app_settings.dart';
import 'package:pingtools/core/native_bridge.dart';
import 'package:pingtools/ui/screens/connection_screen.dart';
import 'package:pingtools/ui/screens/dns_screen.dart';
import 'package:pingtools/ui/screens/geo_ping_screen.dart';
import 'package:pingtools/ui/screens/http_screen.dart';
import 'package:pingtools/ui/screens/ping_screen.dart';
import 'package:pingtools/ui/screens/port_scanner_screen.dart';
import 'package:pingtools/ui/screens/settings_screen.dart';
import 'package:pingtools/ui/screens/traceroute_screen.dart';
import 'package:pingtools/ui/screens/whois_screen.dart';
import 'package:pingtools/ui/screens/wol_screen.dart';
import 'package:pingtools/ui/theme.dart';
import 'package:pingtools/ui/tool_registry.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await AppSettings.instance.init();
    // Pin language/appearance so each test starts from the same state,
    // regardless of the host platform locale.
    await AppSettings.instance.setLocale('en');
    await AppSettings.instance.setThemeMode('system');

    // Install safe, network-free host replies on the real app channel.
    messenger.setMockMethodCallHandler(NativeBridge.channel, (call) async {
      switch (call.method) {
        case 'connectionInfo':
          return <String, Object?>{
            'connectionType': 'Wi-Fi',
            'localIpv4': '192.168.1.27',
            'prefixLength': 24,
            'gateway': '192.168.1.1',
            'dnsServers': <String>['1.1.1.1', '8.8.8.8'],
            'isVpn': false,
            'wifi': <String, Object?>{
              'ssid': 'Home Wi-Fi 5G',
              'bssid': 'aa:bb:cc:dd:ee:ff',
              'rssiDbm': -58,
              'linkSpeedMbps': 433,
              'frequencyMhz': 5180,
            },
          };
        case 'appVersion':
          return '2.0.1';
        case 'networkTelemetry':
          return <String, Object?>{
            'timestampMs': 1733778000123,
            'wifiSsid': 'Home Wi-Fi 5G',
            'wifiRssiDbm': -58,
            'rxBytes': 1024,
            'txBytes': 2048,
          };
        case 'requestWifiPermissions':
          return true;
        case 'openUrl':
        case 'canInstallPackages':
          return false;
        case 'installApk':
          return <String, Object?>{
            'status': 'error',
            'message': 'Installer is unavailable in widget tests.',
          };
        default:
          return null;
      }
    });
  });

  tearDown(() {
    messenger.setMockMethodCallHandler(NativeBridge.channel, null);
  });

  group('tool_registry', () {
    test('exposes ten unique, fully localised tools', () {
      expect(tools, hasLength(10));

      final ids = tools.map((tool) => tool.id).toList();
      expect(ids.toSet(), hasLength(10));
      expect(
        ids,
        containsAll(<String>[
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
        ]),
      );

      for (final tool in tools) {
        expect(tool.titleEn.trim(), isNotEmpty, reason: '${tool.id} EN title');
        expect(tool.titleZh.trim(), isNotEmpty, reason: '${tool.id} ZH title');
        expect(
          tool.subtitleEn.trim(),
          isNotEmpty,
          reason: '${tool.id} EN subtitle',
        );
        expect(
          tool.subtitleZh.trim(),
          isNotEmpty,
          reason: '${tool.id} ZH subtitle',
        );
        expect(toolById(tool.id), same(tool));
      }
      expect(toolById('does-not-exist'), isNull);
    });
  });

  group('PingScreen', () {
    testWidgets('renders prefilled host and validates an empty host (EN/ZH)', (
      tester,
    ) async {
      await _pumpScreen(tester, const PingScreen(initialHost: '1.1.1.1'));

      expect(find.text('Ping'), findsOneWidget);
      expect(find.text('ICMP latency, loss & jitter'), findsOneWidget);
      expect(find.text('Host'), findsOneWidget);
      _expectFieldText(tester, 0, '1.1.1.1');

      await tester.enterText(_fieldAt(0), '');
      await tester.tap(find.text('Start'));
      await tester.pump();
      expect(find.text('Enter a host name or IP address.'), findsOneWidget);

      await _switchLocale(tester, 'zh');
      expect(find.text('Ping 測試'), findsOneWidget);
      expect(find.text('ICMP 延遲、封包遺失與抖動'), findsOneWidget);
      expect(find.text('主機'), findsOneWidget);
      await tester.tap(find.text('開始'));
      await tester.pumpAndSettle();
      expect(find.text('請輸入主機名稱或 IP 位址。'), findsOneWidget);

      await _disposeScreen(tester);
    });
  });

  group('GeoPingScreen', () {
    testWidgets('renders host input and validates an empty host (EN/ZH)', (
      tester,
    ) async {
      await _pumpScreen(tester, const GeoPingScreen());

      expect(find.text('Geo Ping'), findsOneWidget);
      expect(find.text('Target location & latency'), findsOneWidget);
      expect(find.text('Host'), findsOneWidget);
      _expectFieldText(tester, 0, '8.8.8.8');

      await tester.enterText(_fieldAt(0), '');
      await tester.tap(find.text('Start'));
      await tester.pump();
      expect(find.text('Enter a host name or IP address.'), findsOneWidget);

      await _switchLocale(tester, 'zh');
      expect(find.text('地理 Ping'), findsOneWidget);
      expect(find.text('目標位置與延遲'), findsOneWidget);
      expect(find.text('主機'), findsOneWidget);
      await tester.tap(find.text('開始'));
      await tester.pumpAndSettle();
      expect(find.text('請輸入主機名稱或 IP 位址。'), findsOneWidget);

      await _disposeScreen(tester);
    });
  });

  group('TracerouteScreen', () {
    testWidgets('renders host input and validates an empty host (EN/ZH)', (
      tester,
    ) async {
      await _pumpScreen(tester, const TracerouteScreen());

      expect(find.text('Traceroute'), findsOneWidget);
      expect(find.text('Hop-by-hop network path'), findsOneWidget);
      expect(find.text('Host'), findsOneWidget);
      _expectFieldText(tester, 0, 'github.com');

      await tester.enterText(_fieldAt(0), '');
      await tester.tap(find.text('Start'));
      await tester.pump();
      expect(find.text('Enter a host name or IP address.'), findsOneWidget);

      await _switchLocale(tester, 'zh');
      expect(find.text('路由追蹤'), findsOneWidget);
      expect(find.text('逐跳網路路徑'), findsOneWidget);
      expect(find.text('主機'), findsOneWidget);
      await tester.tap(find.text('開始'));
      await tester.pumpAndSettle();
      expect(find.text('請輸入主機名稱或 IP 位址。'), findsOneWidget);

      await _disposeScreen(tester);
    });
  });

  group('PortScannerScreen', () {
    testWidgets('renders prefilled host, presets and port validation (EN/ZH)', (
      tester,
    ) async {
      await _pumpScreen(
        tester,
        const PortScannerScreen(initialHost: '192.168.1.1'),
      );

      expect(find.text('Port Scanner'), findsOneWidget);
      expect(find.text('TCP ports & service banners'), findsOneWidget);
      expect(find.text('Host'), findsOneWidget);
      _expectFieldText(tester, 0, '192.168.1.1');
      expect(find.text('Top 20'), findsOneWidget);
      expect(find.text('Web'), findsOneWidget);
      expect(find.text('Remote'), findsOneWidget);
      expect(find.text('Database'), findsOneWidget);
      expect(find.text('Full 1-1024'), findsOneWidget);

      await tester.enterText(_fieldAt(1), 'not-a-port');
      await tester.tap(find.text('Start'));
      await tester.pump();
      expect(find.textContaining('Invalid port spec'), findsOneWidget);

      await _switchLocale(tester, 'zh');
      expect(find.text('連接埠掃描'), findsOneWidget);
      expect(find.text('TCP 連接埠與服務橫幅'), findsOneWidget);
      expect(find.text('主機'), findsOneWidget);
      expect(find.text('常用 20 埠'), findsOneWidget);
      expect(find.text('網頁'), findsOneWidget);
      expect(find.text('遠端'), findsOneWidget);
      expect(find.text('資料庫'), findsOneWidget);
      expect(find.text('完整 1-1024'), findsOneWidget);

      await tester.enterText(_fieldAt(1), 'oops');
      await tester.tap(find.text('開始'));
      await tester.pump();
      expect(find.textContaining('連接埠格式錯誤'), findsOneWidget);

      await tester.enterText(_fieldAt(0), '');
      await tester.enterText(_fieldAt(1), '80');
      await tester.tap(find.text('開始'));
      await tester.pump();
      expect(find.text('請輸入主機名稱或 IP 位址。'), findsOneWidget);

      await _disposeScreen(tester);
    });
  });

  group('DnsScreen', () {
    testWidgets(
      'renders domain, type/resolver pickers and empty validation (EN/ZH)',
      (tester) async {
        await _pumpScreen(tester, const DnsScreen());

        expect(find.text('DNS Lookup'), findsOneWidget);
        expect(find.text('A · AAAA · MX · TXT · PTR'), findsOneWidget);
        _expectFieldText(tester, 0, 'example.com');
        expect(find.text('TYPE'), findsOneWidget);
        expect(find.text('RESOLVER'), findsOneWidget);
        expect(find.text('System'), findsOneWidget);

        // Record-type picker opens and lists DNS record types.
        await tester.ensureVisible(find.text('TYPE'));
        await tester.tap(find.text('TYPE'));
        await tester.pumpAndSettle();
        expect(find.text('Record type'), findsOneWidget);
        expect(find.text('AAAA'), findsOneWidget);
        await tester.tap(find.text('Cancel'));
        await tester.pumpAndSettle();

        // Resolver picker opens and lists DNS servers.
        await tester.tap(find.text('RESOLVER'));
        await tester.pumpAndSettle();
        expect(find.text('DNS resolver'), findsOneWidget);
        expect(find.text('Cloudflare'), findsOneWidget);
        await tester.tap(find.text('Cancel'));
        await tester.pumpAndSettle();

        // Empty-domain validation.
        await tester.enterText(_fieldAt(0), '');
        await tester.tap(find.text('Lookup'));
        await tester.pump();
        expect(find.text('Enter a domain or IP address.'), findsOneWidget);

        await _switchLocale(tester, 'zh');
        expect(find.text('DNS 查詢'), findsOneWidget);
        expect(find.text('A · AAAA · MX · TXT · PTR'), findsOneWidget);
        expect(find.text('類型'), findsOneWidget);
        expect(find.text('DNS 伺服器'), findsOneWidget);
        expect(find.text('系統'), findsOneWidget);
        await tester.tap(find.text('查詢'));
        await tester.pumpAndSettle();
        expect(find.text('請輸入網域或 IP 位址。'), findsOneWidget);

        await _disposeScreen(tester);
      },
    );
  });

  group('WhoisScreen', () {
    testWidgets('renders query field and empty validation (EN/ZH)', (
      tester,
    ) async {
      await _pumpScreen(tester, const WhoisScreen());

      expect(find.text('WHOIS'), findsOneWidget);
      expect(find.text('Domain & IP registration'), findsOneWidget);
      _expectFieldText(tester, 0, 'example.com');

      await tester.enterText(_fieldAt(0), '');
      await tester.tap(find.text('Lookup'));
      await tester.pump();
      expect(find.text('Enter a domain or IP address.'), findsOneWidget);

      await _switchLocale(tester, 'zh');
      expect(find.text('WHOIS 查詢'), findsOneWidget);
      expect(find.text('網域與 IP 註冊資訊'), findsOneWidget);
      await tester.tap(find.text('查詢'));
      await tester.pumpAndSettle();
      expect(find.text('請輸入網域或 IP 位址。'), findsOneWidget);

      await _disposeScreen(tester);
    });
  });

  group('WolScreen', () {
    testWidgets(
      'renders prefilled MAC/name, saved devices and invalid MAC (EN/ZH)',
      (tester) async {
        await _pumpScreen(
          tester,
          const WolScreen(
            initialMac: 'AA:BB:CC:DD:EE:FF',
            initialName: 'Desktop',
          ),
        );

        expect(find.text('Wake-on-LAN'), findsOneWidget);
        expect(find.text('Send a magic packet'), findsOneWidget);
        expect(find.text('SAVED DEVICES'), findsOneWidget);
        _expectFieldText(tester, 0, 'Desktop');
        _expectFieldText(tester, 1, 'AA:BB:CC:DD:EE:FF');
        expect(find.text('No saved devices'), findsOneWidget);

        // Adding the prefilled device populates the saved-devices list.
        await tester.ensureVisible(find.text('Add device'));
        await tester.tap(find.text('Add device'));
        await tester.pumpAndSettle();
        expect(find.text('Desktop'), findsOneWidget);
        // The cleared MAC field shows the same string as its placeholder, so
        // the saved device card and the placeholder both match.
        expect(find.text('AA:BB:CC:DD:EE:FF'), findsWidgets);

        // Invalid MAC validation.
        await tester.enterText(_fieldAt(1), 'AA:BB');
        await tester.tap(find.text('Add device'));
        await tester.pump();
        expect(
          find.text(
            'Enter a valid MAC address, for example AA:BB:CC:DD:EE:FF.',
          ),
          findsOneWidget,
        );

        await _switchLocale(tester, 'zh');
        expect(find.text('網路喚醒'), findsOneWidget);
        expect(find.text('傳送魔法封包'), findsOneWidget);
        expect(find.text('已儲存裝置'), findsOneWidget);
        expect(
          find.text('請輸入有效的 MAC 位址，例如 AA:BB:CC:DD:EE:FF。'),
          findsOneWidget,
        );

        await _disposeScreen(tester);
      },
    );
  });

  group('ConnectionScreen', () {
    testWidgets('renders mocked Wi-Fi connection info while offline', (
      tester,
    ) async {
      await _pumpScreen(tester, const ConnectionScreen());

      expect(find.text('Connection Info'), findsOneWidget);
      expect(find.text('Local & public network'), findsOneWidget);
      expect(find.text('Wi-Fi'), findsWidgets);
      expect(find.text('192.168.1.27'), findsWidgets);
      expect(find.text('192.168.1.1'), findsOneWidget);
      expect(find.text('Home Wi-Fi 5G'), findsWidgets);
      // The public-IP lookup fails in widget tests (no real network); the
      // local details must still render and the failure must stay contained.
      expect(
        find.textContaining('Public IP information is unavailable'),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);

      await _switchLocale(tester, 'zh');
      expect(find.text('連線資訊'), findsOneWidget);
      expect(find.text('區域與公開網路'), findsOneWidget);
      expect(find.textContaining('無法取得公開 IP 資訊'), findsOneWidget);

      await _disposeScreen(tester);
    });
  });

  group('HttpScreen', () {
    testWidgets(
      'renders prefilled URL, redirect toggle and empty URL validation (EN/ZH)',
      (tester) async {
        await _pumpScreen(
          tester,
          const HttpScreen(initialUrl: 'https://example.com'),
        );

        expect(find.text('HTTP Inspector'), findsOneWidget);
        expect(find.text('Status, headers & TLS'), findsOneWidget);
        _expectFieldText(tester, 0, 'https://example.com');
        expect(find.text('Follow redirects'), findsOneWidget);

        final redirectSwitch = find.byType(CupertinoSwitch);
        expect(redirectSwitch, findsOneWidget);
        expect(tester.widget<CupertinoSwitch>(redirectSwitch).value, isTrue);
        await tester.tap(redirectSwitch);
        await tester.pump();
        expect(tester.widget<CupertinoSwitch>(redirectSwitch).value, isFalse);

        await tester.enterText(_fieldAt(0), '');
        await tester.tap(find.text('Inspect'));
        await tester.pump();
        expect(
          find.text('Enter a valid http:// or https:// URL.'),
          findsOneWidget,
        );

        await _switchLocale(tester, 'zh');
        expect(find.text('HTTP 檢查器'), findsOneWidget);
        expect(find.text('狀態、標頭與 TLS'), findsOneWidget);
        expect(find.text('跟隨重新導向'), findsOneWidget);
        await tester.tap(find.text('檢查'));
        await tester.pumpAndSettle();
        expect(find.text('請輸入有效的 http:// 或 https:// 網址。'), findsOneWidget);

        await _disposeScreen(tester);
      },
    );
  });

  group('SettingsScreen', () {
    testWidgets(
      'switches locale/appearance and shows the update check section',
      (tester) async {
        await _pumpScreen(tester, const SettingsScreen());

        expect(AppSettings.instance.localeCode, 'en');
        expect(AppSettings.instance.themeMode, 'system');
        expect(find.text('Settings'), findsOneWidget);
        expect(find.text('Preferences & updates'), findsOneWidget);
        expect(find.text('Language'), findsOneWidget);
        expect(find.text('Appearance'), findsOneWidget);
        expect(find.text('Updates'), findsOneWidget);
        expect(find.text('Current version'), findsOneWidget);
        expect(find.text('v2.0.1'), findsOneWidget);
        expect(find.text('Check now'), findsOneWidget);

        // Language: EN -> ZH -> EN updates AppSettings.localeCode.
        await tester.ensureVisible(find.text('繁體中文'));
        await tester.tap(find.text('繁體中文'));
        await tester.pumpAndSettle();
        expect(AppSettings.instance.localeCode, 'zh');
        expect(find.text('設定'), findsOneWidget);
        expect(find.text('偏好設定與更新'), findsOneWidget);
        expect(find.text('語言'), findsOneWidget);
        expect(find.text('外觀'), findsOneWidget);
        expect(find.text('更新'), findsOneWidget);

        await tester.ensureVisible(find.text('English'));
        await tester.tap(find.text('English'));
        await tester.pumpAndSettle();
        expect(AppSettings.instance.localeCode, 'en');
        expect(find.text('Settings'), findsOneWidget);

        // Appearance: Light / Dark / System all update AppSettings.themeMode.
        await tester.ensureVisible(find.text('Dark'));
        await tester.tap(find.text('Dark'));
        await tester.pumpAndSettle();
        expect(AppSettings.instance.themeMode, 'dark');

        await tester.tap(find.text('Light'));
        await tester.pumpAndSettle();
        expect(AppSettings.instance.themeMode, 'light');

        await tester.tap(find.text('System'));
        await tester.pumpAndSettle();
        expect(AppSettings.instance.themeMode, 'system');

        await _disposeScreen(tester);
      },
    );
  });
}

// ---------------------------------------------------------------------------
// Helpers
// ---------------------------------------------------------------------------

Finder _fieldAt(int index) => find.byType(CupertinoTextField).at(index);

void _expectFieldText(WidgetTester tester, int index, String value) {
  final field = tester.widget<CupertinoTextField>(_fieldAt(index));
  expect(field.controller?.text, value);
}

Widget _host(Widget screen) {
  final settings = AppSettings.instance;
  return AnimatedBuilder(
    animation: settings,
    builder: (context, _) {
      final brightness = switch (settings.themeMode) {
        'light' => Brightness.light,
        'dark' => Brightness.dark,
        _ => Brightness.light,
      };
      return CupertinoApp(
        theme: buildAppTheme(brightness),
        locale: Locale(settings.localeCode),
        supportedLocales: const [Locale('en'), Locale('zh')],
        localizationsDelegates: const [
          GlobalCupertinoLocalizations.delegate,
          GlobalWidgetsLocalizations.delegate,
        ],
        localeResolutionCallback: (locale, supportedLocales) =>
            locale?.languageCode == 'zh'
            ? const Locale('zh')
            : const Locale('en'),
        home: screen,
      );
    },
  );
}

Future<void> _pumpScreen(WidgetTester tester, Widget screen) async {
  tester.view.physicalSize = const Size(430, 932);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);

  await tester.pumpWidget(_host(screen));
  await tester.pumpAndSettle();
  expect(
    tester.takeException(),
    isNull,
    reason: 'layout overflow on first pump',
  );
}

Future<void> _switchLocale(WidgetTester tester, String code) async {
  await AppSettings.instance.setLocale(code);
  await tester.pumpAndSettle();
  expect(
    tester.takeException(),
    isNull,
    reason: 'layout overflow after switching to $code',
  );
}

Future<void> _disposeScreen(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox.shrink());
  await tester.pump();
  expect(tester.takeException(), isNull, reason: 'exception during disposal');
}
