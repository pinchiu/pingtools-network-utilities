import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pingtools/core/models.dart';
import 'package:pingtools/core/native_bridge.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late List<MethodCall> calls;

  setUp(() {
    calls = <MethodCall>[];
  });

  tearDown(() {
    messenger.setMockMethodCallHandler(NativeBridge.channel, null);
  });

  /// Installs a mock handler on the real app channel and records every call.
  void mock(Future<Object?> Function(MethodCall call) handler) {
    messenger.setMockMethodCallHandler(NativeBridge.channel, (call) {
      calls.add(call);
      return handler(call);
    });
  }

  group('channel', () {
    test('exposes the Android method channel used by every call', () {
      expect(NativeBridge.channel, isA<MethodChannel>());
      expect(NativeBridge.channel.name, 'com.pinchiu.pingtools/native');
    });
  });

  group('connectionInfo', () {
    test(
      'parses LAN details and Wi-Fi telemetry while a VPN is active',
      () async {
        mock((call) async {
          expect(call.method, 'connectionInfo');
          return <String, Object?>{
            'connectionType': 'VPN',
            'localIpv4': '192.168.1.42',
            'localIpv6': 'fd00::42',
            'prefixLength': 24,
            'gateway': '192.168.1.1',
            'dnsServers': <String>['1.1.1.1', '8.8.8.8'],
            'isVpn': true,
            'mobileOperator': 'T-Mobile',
            'deviceName': 'Pixel 8',
            'cellularSignalPercent': 75,
            'wifi': <String, Object?>{
              'ssid': 'Home Wi-Fi 5G',
              'bssid': 'aa:bb:cc:dd:ee:ff',
              'rssiDbm': -58,
              'linkSpeedMbps': 433,
              'frequencyMhz': 5180,
              'signalPercent': 84,
            },
          };
        });

        final info = await NativeBridge.connectionInfo();

        expect(info.connectionType, 'VPN');
        expect(info.isVpn, isTrue);
        expect(info.localIpv4, '192.168.1.42');
        expect(info.localIpv6, 'fd00::42');
        expect(info.prefixLength, 24);
        expect(info.gateway, '192.168.1.1');
        expect(info.dnsServers, <String>['1.1.1.1', '8.8.8.8']);
        expect(info.mobileOperator, 'T-Mobile');
        expect(info.deviceName, 'Pixel 8');
        expect(info.cellularSignalPercent, 75);
        expect(info.wifi, isNotNull);
        expect(info.wifi!.ssid, 'Home Wi-Fi 5G');
        expect(info.wifi!.bssid, 'aa:bb:cc:dd:ee:ff');
        expect(info.wifi!.rssiDbm, -58);
        expect(info.wifi!.linkSpeedMbps, 433);
        expect(info.wifi!.frequencyMhz, 5180);
        expect(info.wifi!.signalPercent, 84);
        expect(calls, hasLength(1));
      },
    );

    test('parses a cellular payload without Wi-Fi details', () async {
      mock((call) async {
        return <String, Object?>{
          'connectionType': 'Cellular',
          'localIpv4': '10.55.0.7',
          'localIpv6': null,
          'prefixLength': 30,
          'gateway': '10.55.0.1',
          'dnsServers': <String>['10.55.0.1'],
          'isVpn': false,
          'mobileOperator': 'T-Mobile',
          'deviceName': 'Pixel 8',
          'cellularSignalPercent': 50,
          'wifi': null,
        };
      });

      final info = await NativeBridge.connectionInfo();

      expect(info.connectionType, 'Cellular');
      expect(info.isVpn, isFalse);
      expect(info.localIpv4, '10.55.0.7');
      expect(info.localIpv6, isNull);
      expect(info.gateway, '10.55.0.1');
      expect(info.wifi, isNull);
      expect(info.cellularSignalPercent, 50);
    });

    test('accepts numeric fields encoded as doubles', () async {
      mock((call) async {
        return <String, Object?>{
          'connectionType': 'Wi-Fi',
          'prefixLength': 24.0,
          'cellularSignalPercent': 100.0,
          'wifi': <String, Object?>{
            'rssiDbm': -50.0,
            'linkSpeedMbps': 866.0,
            'frequencyMhz': 2412.0,
            'signalPercent': 100.0,
          },
        };
      });

      final info = await NativeBridge.connectionInfo();

      expect(info.prefixLength, 24);
      expect(info.cellularSignalPercent, 100);
      expect(info.wifi!.rssiDbm, -50);
      expect(info.wifi!.linkSpeedMbps, 866);
      expect(info.wifi!.frequencyMhz, 2412);
      expect(info.wifi!.signalPercent, 100);
      expect(info.deviceName, isNull);
      expect(info.dnsServers, isEmpty);
    });

    test('defaults absent fields to Unknown/empty/null', () async {
      mock((call) async => <String, Object?>{'connectionType': 'Ethernet'});

      final info = await NativeBridge.connectionInfo();

      expect(info.connectionType, 'Ethernet');
      expect(info.localIpv4, isNull);
      expect(info.localIpv6, isNull);
      expect(info.prefixLength, isNull);
      expect(info.gateway, isNull);
      expect(info.dnsServers, isEmpty);
      expect(info.wifi, isNull);
      expect(info.mobileOperator, isNull);
      expect(info.deviceName, isNull);
      expect(info.cellularSignalPercent, isNull);
      expect(info.isVpn, isFalse);
    });

    test('falls back to Unknown when the host returns a non-map', () async {
      mock((call) async => 'not-a-map');

      final info = await NativeBridge.connectionInfo();

      expect(info.connectionType, 'Unknown');
      expect(info.wifi, isNull);
    });

    test('falls back to Unknown on a PlatformException', () async {
      mock((call) async {
        throw PlatformException(code: 'boom', message: 'no network service');
      });

      final info = await NativeBridge.connectionInfo();

      expect(info.connectionType, 'Unknown');
      expect(info.isVpn, isFalse);
      expect(info.dnsServers, isEmpty);
    });

    test('falls back to Unknown when no handler is registered', () async {
      final info = await NativeBridge.connectionInfo();

      expect(info.connectionType, 'Unknown');
      expect(info.wifi, isNull);
    });
  });

  group('networkTelemetry', () {
    test('parses a full telemetry sample', () async {
      mock((call) async {
        expect(call.method, 'networkTelemetry');
        return <String, Object?>{
          'timestampMs': 1733778000123,
          'deviceName': 'Pixel 8',
          'wifiSsid': 'Home Wi-Fi 5G',
          'wifiSignalPercent': 84,
          'wifiRssiDbm': -58,
          'mobileOperator': 'T-Mobile',
          'cellularSignalPercent': 62,
          'rxBytes': 123456789,
          'txBytes': 9876543,
        };
      });

      final sample = await NativeBridge.networkTelemetry();

      expect(sample.timestampMs, 1733778000123);
      expect(sample.deviceName, 'Pixel 8');
      expect(sample.wifiSsid, 'Home Wi-Fi 5G');
      expect(sample.wifiSignalPercent, 84);
      expect(sample.wifiRssiDbm, -58);
      expect(sample.mobileOperator, 'T-Mobile');
      expect(sample.cellularSignalPercent, 62);
      expect(sample.rxBytes, 123456789);
      expect(sample.txBytes, 9876543);
      expect(calls, hasLength(1));
    });

    test('accepts double-encoded counters and signal values', () async {
      mock((call) async {
        return <String, Object?>{
          'timestampMs': 1733778000123.0,
          'wifiSignalPercent': 50.0,
          'wifiRssiDbm': -75.0,
          'cellularSignalPercent': 0.0,
          'rxBytes': 1.0e9,
          'txBytes': 2.0e9,
        };
      });

      final sample = await NativeBridge.networkTelemetry();

      expect(sample.timestampMs, 1733778000123);
      expect(sample.wifiSignalPercent, 50);
      expect(sample.wifiRssiDbm, -75);
      expect(sample.cellularSignalPercent, 0);
      expect(sample.rxBytes, 1000000000);
      expect(sample.txBytes, 2000000000);
    });

    test(
      'fills a timestamp and unknown counters for an empty payload',
      () async {
        mock((call) async => <String, Object?>{});

        final before = DateTime.now().millisecondsSinceEpoch;
        final sample = await NativeBridge.networkTelemetry();
        final after = DateTime.now().millisecondsSinceEpoch;

        expect(sample.timestampMs, inInclusiveRange(before, after));
        expect(sample.deviceName, isNull);
        expect(sample.wifiSsid, isNull);
        expect(sample.wifiSignalPercent, isNull);
        expect(sample.wifiRssiDbm, isNull);
        expect(sample.mobileOperator, isNull);
        expect(sample.cellularSignalPercent, isNull);
        expect(sample.rxBytes, -1);
        expect(sample.txBytes, -1);
      },
    );

    test('falls back when the host returns null', () async {
      mock((call) async => null);

      final sample = await NativeBridge.networkTelemetry();

      expect(sample.timestampMs, greaterThan(0));
      expect(sample.rxBytes, -1);
      expect(sample.txBytes, -1);
    });

    test('falls back on a PlatformException', () async {
      mock((call) async {
        throw PlatformException(code: 'dead', message: 'channel closed');
      });

      final before = DateTime.now().millisecondsSinceEpoch;
      final sample = await NativeBridge.networkTelemetry();
      final after = DateTime.now().millisecondsSinceEpoch;

      expect(sample.timestampMs, inInclusiveRange(before, after));
      expect(sample.wifiSignalPercent, isNull);
      expect(sample.rxBytes, -1);
      expect(sample.txBytes, -1);
    });

    test('falls back when no handler is registered', () async {
      final sample = await NativeBridge.networkTelemetry();

      expect(sample.timestampMs, greaterThan(0));
      expect(sample.deviceName, isNull);
      expect(sample.rxBytes, -1);
      expect(sample.txBytes, -1);
    });
  });

  group('appVersion', () {
    test('returns the host version', () async {
      mock((call) async {
        expect(call.method, 'appVersion');
        return '2.1.0';
      });

      expect(await NativeBridge.appVersion(), '2.1.0');
    });

    test('falls back to 2.0.0 when the host returns null', () async {
      mock((call) async => null);

      expect(await NativeBridge.appVersion(), '2.0.0');
    });

    test('falls back to 2.0.0 on a PlatformException', () async {
      mock((call) async {
        throw PlatformException(code: 'fail');
      });

      expect(await NativeBridge.appVersion(), '2.0.0');
    });

    test('falls back to 2.0.0 when no handler is registered', () async {
      expect(await NativeBridge.appVersion(), '2.0.0');
    });
  });

  group('requestWifiPermissions', () {
    test('returns true when the user grants the permissions', () async {
      mock((call) async {
        expect(call.method, 'requestWifiPermissions');
        return true;
      });

      expect(await NativeBridge.requestWifiPermissions(), isTrue);
    });

    test('returns false when the user denies the permissions', () async {
      mock((call) async => false);

      expect(await NativeBridge.requestWifiPermissions(), isFalse);
    });

    test('returns false when the host returns null', () async {
      mock((call) async => null);

      expect(await NativeBridge.requestWifiPermissions(), isFalse);
    });

    test('returns false on a PlatformException', () async {
      mock((call) async {
        throw PlatformException(code: 'denied');
      });

      expect(await NativeBridge.requestWifiPermissions(), isFalse);
    });
  });

  group('openUrl', () {
    test('forwards the URL and returns true when launched', () async {
      mock((call) async {
        expect(call.method, 'openUrl');
        expect(call.arguments, <String, Object?>{
          'url': 'https://pingtools.app',
        });
        return true;
      });

      expect(await NativeBridge.openUrl('https://pingtools.app'), isTrue);
      expect(calls, hasLength(1));
    });

    test('returns false when no activity can handle the URL', () async {
      mock((call) async => false);

      expect(await NativeBridge.openUrl('https://example.invalid'), isFalse);
    });

    test('returns false when the host returns null', () async {
      mock((call) async => null);

      expect(await NativeBridge.openUrl('https://example.com'), isFalse);
    });

    test('returns false on a PlatformException', () async {
      mock((call) async {
        throw PlatformException(code: 'no-activity');
      });

      expect(await NativeBridge.openUrl('https://example.com'), isFalse);
    });
  });

  group('canInstallPackages', () {
    test('returns the host capability', () async {
      mock((call) async {
        expect(call.method, 'canInstallPackages');
        return true;
      });

      expect(await NativeBridge.canInstallPackages(), isTrue);
    });

    test('returns false when the host returns false', () async {
      mock((call) async => false);

      expect(await NativeBridge.canInstallPackages(), isFalse);
    });

    test('returns false when the host returns null', () async {
      mock((call) async => null);

      expect(await NativeBridge.canInstallPackages(), isFalse);
    });

    test('returns false on a PlatformException', () async {
      mock((call) async {
        throw PlatformException(code: 'unsupported');
      });

      expect(await NativeBridge.canInstallPackages(), isFalse);
    });
  });

  group('installApk', () {
    test('forwards the path and reports a launched installer', () async {
      mock((call) async {
        expect(call.method, 'installApk');
        expect(call.arguments, <String, Object?>{
          'path': '/data/user/0/com.pinchiu.pingtools/updates/app.apk',
        });
        return <String, Object?>{'status': 'launched'};
      });

      final outcome = await NativeBridge.installApk(
        '/data/user/0/com.pinchiu.pingtools/updates/app.apk',
      );

      expect(outcome.status, InstallStatus.launched);
      expect(outcome.message, isNull);
      expect(calls, hasLength(1));
    });

    test('reports permissionRequired with the host message', () async {
      mock((call) async {
        return <String, Object?>{
          'status': 'permissionRequired',
          'message': 'Allow PingTools to install unknown apps, then retry.',
        };
      });

      final outcome = await NativeBridge.installApk('/tmp/app.apk');

      expect(outcome.status, InstallStatus.permissionRequired);
      expect(
        outcome.message,
        'Allow PingTools to install unknown apps, then retry.',
      );
    });

    test('reports an error with the host message', () async {
      mock((call) async {
        return <String, Object?>{
          'status': 'error',
          'message': 'APK file not found',
        };
      });

      final outcome = await NativeBridge.installApk('/tmp/missing.apk');

      expect(outcome.status, InstallStatus.error);
      expect(outcome.message, 'APK file not found');
    });

    test('treats an unknown status as an error', () async {
      mock((call) async => <String, Object?>{'status': 'sideways'});

      final outcome = await NativeBridge.installApk('/tmp/app.apk');

      expect(outcome.status, InstallStatus.error);
      expect(outcome.message, 'Install failed');
    });

    test('treats a missing status as an error', () async {
      mock((call) async => <String, Object?>{});

      final outcome = await NativeBridge.installApk('/tmp/app.apk');

      expect(outcome.status, InstallStatus.error);
      expect(outcome.message, 'Install failed');
    });

    test('treats a non-map payload as an error', () async {
      mock((call) async => 'launched');

      final outcome = await NativeBridge.installApk('/tmp/app.apk');

      expect(outcome.status, InstallStatus.error);
      expect(outcome.message, 'Install failed');
    });

    test('surfaces a PlatformException as an error outcome', () async {
      mock((call) async {
        throw PlatformException(code: 'install', message: 'boom');
      });

      final outcome = await NativeBridge.installApk('/tmp/app.apk');

      expect(outcome.status, InstallStatus.error);
      expect(outcome.message, contains('boom'));
    });

    test('surfaces a missing host channel as an error outcome', () async {
      final outcome = await NativeBridge.installApk('/tmp/app.apk');

      expect(outcome.status, InstallStatus.error);
      expect(outcome.message, isNotNull);
    });
  });
}
