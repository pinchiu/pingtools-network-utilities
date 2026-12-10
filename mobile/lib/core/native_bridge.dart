import 'package:flutter/services.dart';

import 'models.dart';

/// Thin wrapper around the Android host channel.
class NativeBridge {
  /// The single platform channel used by the Android host. Public so tests can
  /// install mock handlers against exactly the channel the app talks to.
  static const MethodChannel channel = MethodChannel(
    'com.pinchiu.pingtools/native',
  );

  /// Most host calls answer immediately; this bound only protects against a
  /// wedged platform thread.
  static const Duration _callTimeout = Duration(seconds: 5);

  /// Handing an APK to the system installer can take a little longer.
  static const Duration _installTimeout = Duration(seconds: 10);

  /// The Wi-Fi permission dialog waits for a human, so only bail out when the
  /// channel is genuinely stuck.
  static const Duration _permissionTimeout = Duration(minutes: 1);

  static Map<String, dynamic>? _map(dynamic value) {
    if (value is Map) return value.cast<String, dynamic>();
    return null;
  }

  static Future<ConnectionInfo> connectionInfo() async {
    try {
      final raw = await channel
          .invokeMethod<dynamic>('connectionInfo')
          .timeout(_callTimeout);
      final map = _map(raw);
      if (map == null) {
        return const ConnectionInfo(connectionType: 'Unknown');
      }
      final wifiMap = _map(map['wifi']);
      final dns =
          (map['dnsServers'] as List?)?.map((e) => '$e').toList() ??
          const <String>[];
      return ConnectionInfo(
        connectionType: map['connectionType'] as String? ?? 'Unknown',
        localIpv4: map['localIpv4'] as String?,
        localIpv6: map['localIpv6'] as String?,
        prefixLength: (map['prefixLength'] as num?)?.toInt(),
        gateway: map['gateway'] as String?,
        dnsServers: dns,
        mobileOperator: map['mobileOperator'] as String?,
        isVpn: map['isVpn'] == true,
        deviceName: map['deviceName'] as String?,
        cellularSignalPercent: (map['cellularSignalPercent'] as num?)?.toInt(),
        wifi: wifiMap == null
            ? null
            : WifiDetails(
                ssid: wifiMap['ssid'] as String?,
                bssid: wifiMap['bssid'] as String?,
                rssiDbm: (wifiMap['rssiDbm'] as num?)?.toInt(),
                linkSpeedMbps: (wifiMap['linkSpeedMbps'] as num?)?.toInt(),
                frequencyMhz: (wifiMap['frequencyMhz'] as num?)?.toInt(),
                signalPercent: (wifiMap['signalPercent'] as num?)?.toInt(),
              ),
      );
    } catch (_) {
      return const ConnectionInfo(connectionType: 'Unknown');
    }
  }

  /// One lightweight live-telemetry sample for the dashboard.
  ///
  /// Returns a timestamped fallback with unknown counters (`-1`) when the host
  /// channel is missing or misbehaves, so callers never have to handle errors.
  static Future<NetworkTelemetry> networkTelemetry() async {
    final now = DateTime.now().millisecondsSinceEpoch;
    try {
      final raw = await channel
          .invokeMethod<dynamic>('networkTelemetry')
          .timeout(_callTimeout);
      final map = _map(raw);
      if (map == null) return NetworkTelemetry(timestampMs: now);
      return NetworkTelemetry(
        timestampMs: (map['timestampMs'] as num?)?.toInt() ?? now,
        deviceName: map['deviceName'] as String?,
        wifiSsid: map['wifiSsid'] as String?,
        wifiSignalPercent: (map['wifiSignalPercent'] as num?)?.toInt(),
        wifiRssiDbm: (map['wifiRssiDbm'] as num?)?.toInt(),
        mobileOperator: map['mobileOperator'] as String?,
        cellularSignalPercent: (map['cellularSignalPercent'] as num?)?.toInt(),
        rxBytes: (map['rxBytes'] as num?)?.toInt() ?? -1,
        txBytes: (map['txBytes'] as num?)?.toInt() ?? -1,
      );
    } catch (_) {
      return NetworkTelemetry(timestampMs: now);
    }
  }

  static Future<String> appVersion() async {
    try {
      return await channel
              .invokeMethod<String>('appVersion')
              .timeout(_callTimeout) ??
          '2.0.0';
    } catch (_) {
      return '2.0.0';
    }
  }

  static Future<bool> requestWifiPermissions() async {
    try {
      return await channel
              .invokeMethod<bool>('requestWifiPermissions')
              .timeout(_permissionTimeout) ??
          false;
    } catch (_) {
      return false;
    }
  }

  static Future<bool> openUrl(String url) async {
    try {
      return await channel
              .invokeMethod<bool>('openUrl', {'url': url})
              .timeout(_callTimeout) ??
          false;
    } catch (_) {
      return false;
    }
  }

  static Future<bool> canInstallPackages() async {
    try {
      return await channel
              .invokeMethod<bool>('canInstallPackages')
              .timeout(_callTimeout) ??
          false;
    } catch (_) {
      return false;
    }
  }

  static Future<InstallOutcome> installApk(String path) async {
    try {
      final raw = await channel
          .invokeMethod<dynamic>('installApk', {'path': path})
          .timeout(_installTimeout);
      final map = _map(raw);
      final status = map?['status'] as String? ?? 'error';
      final message = map?['message'] as String?;
      switch (status) {
        case 'launched':
          return const InstallOutcome(InstallStatus.launched);
        case 'permissionRequired':
          return InstallOutcome(InstallStatus.permissionRequired, message);
        default:
          return InstallOutcome(
            InstallStatus.error,
            message ?? 'Install failed',
          );
      }
    } catch (e) {
      return InstallOutcome(InstallStatus.error, '$e');
    }
  }
}
