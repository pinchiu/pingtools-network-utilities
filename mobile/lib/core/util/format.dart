import 'dart:math' as math;

import '../models.dart';

String fmtLatency(double ms) {
  if (ms.isNaN || ms.isInfinite) return '--';
  if (ms < 1) return '${ms.toStringAsFixed(2)} ms';
  if (ms < 100) return '${ms.toStringAsFixed(1)} ms';
  return '${ms.toStringAsFixed(0)} ms';
}

String fmtPercent(double value, [int decimals = 1]) {
  return '${value.toStringAsFixed(decimals)}%';
}

String formatBytes(int bytes) {
  if (bytes < 0) return '--';
  if (bytes < 1024) return '$bytes B';
  const units = ['KB', 'MB', 'GB', 'TB'];
  var value = bytes / 1024.0;
  var index = 0;
  while (value >= 1024 && index < units.length - 1) {
    value /= 1024.0;
    index++;
  }
  return '${value.toStringAsFixed(1)} ${units[index]}';
}

/// Formats a byte-per-second rate using binary units.
///
/// Sub-kilobyte rates are whole bytes (`0 B/s`, `512 B/s`), rates below
/// 10 KB/s keep one decimal (`9.8 KB/s`), larger kilobyte rates are whole
/// numbers (`75 KB/s`), megabytes keep one decimal (`1.4 MB/s`) and gigabytes
/// keep two (`1.25 GB/s`).
String formatSpeed(double bytesPerSec) {
  if (bytesPerSec.isNaN || bytesPerSec.isInfinite || bytesPerSec < 0) {
    return '0 B/s';
  }
  if (bytesPerSec < 1024) return '${bytesPerSec.round()} B/s';
  if (bytesPerSec < 1024 * 1024) {
    final kb = bytesPerSec / 1024;
    return kb < 10
        ? '${kb.toStringAsFixed(1)} KB/s'
        : '${kb.toStringAsFixed(0)} KB/s';
  }
  if (bytesPerSec < 1024 * 1024 * 1024) {
    return '${(bytesPerSec / (1024 * 1024)).toStringAsFixed(1)} MB/s';
  }
  return '${(bytesPerSec / (1024 * 1024 * 1024)).toStringAsFixed(2)} GB/s';
}

String formatDuration(int ms) {
  if (ms < 1000) return '${ms}ms';
  if (ms < 60000) return '${(ms / 1000).toStringAsFixed(1)}s';
  return '${ms ~/ 60000}m ${((ms % 60000) / 1000).round()}s';
}

String normalizeHost(String input) {
  var host = input.trim();
  if (host.startsWith('http://')) host = host.substring(7);
  if (host.startsWith('https://')) host = host.substring(8);
  host = host.split('/').first.split('?').first.split('#').first;
  if (host.startsWith('[') && host.contains(']')) {
    host = host.substring(1, host.indexOf(']'));
  } else if (':'.allMatches(host).length == 1) {
    host = host.split(':').first;
  }
  while (host.endsWith('.')) {
    host = host.substring(0, host.length - 1);
  }
  return host.trim();
}

final RegExp _ipv4Pattern = RegExp(
  r'^(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})$',
);

bool isValidIpv4(String value) {
  final match = _ipv4Pattern.firstMatch(value.trim());
  if (match == null) return false;
  for (var i = 1; i <= 4; i++) {
    final part = match.group(i)!;
    final number = int.tryParse(part);
    if (number == null || number < 0 || number > 255) return false;
    if (part.length > 1 && part.startsWith('0')) return false;
  }
  return true;
}

bool isPrivateIp(String value) {
  final match = _ipv4Pattern.firstMatch(value.trim());
  if (match == null) return false;
  final a = int.parse(match.group(1)!);
  final b = int.parse(match.group(2)!);
  return a == 10 ||
      (a == 172 && b >= 16 && b <= 31) ||
      (a == 192 && b == 168) ||
      (a == 169 && b == 254) ||
      a == 127;
}

int? ipv4ToInt(String ip) {
  if (!isValidIpv4(ip)) return null;
  final parts = ip.split('.').map(int.parse).toList();
  return ((parts[0] << 24) | (parts[1] << 16) | (parts[2] << 8) | parts[3]) &
      0xFFFFFFFF;
}

String intToIpv4(int value) {
  final v = value & 0xFFFFFFFF;
  return '${(v >> 24) & 0xFF}.${(v >> 16) & 0xFF}.${(v >> 8) & 0xFF}.${v & 0xFF}';
}

int prefixMask(int prefix) => (0xFFFFFFFF << (32 - prefix)) & 0xFFFFFFFF;

class PortPreset {
  final String label;
  final String spec;
  const PortPreset(this.label, this.spec);
}

const List<PortPreset> portPresets = [
  PortPreset(
    'Top 20',
    '21,22,23,25,53,80,110,139,143,443,445,1433,1521,3306,3389,5432,5900,6379,8080,8443',
  ),
  PortPreset('Web', '80,443,8000,8080,8081,8443,8888'),
  PortPreset('Remote', '22,23,3389,5900,5985,5986'),
  PortPreset('Database', '1433,1521,3306,5432,6379,27017'),
  PortPreset('Full 1-1024', '1-1024'),
];

List<int> parsePortSpec(String spec) {
  final trimmed = spec.trim();
  if (trimmed.isEmpty) throw const FormatException('Enter at least one port');
  final ports = <int>{};
  for (final rawPart in trimmed.split(RegExp(r'[,\s]+'))) {
    final part = rawPart.trim();
    if (part.isEmpty) continue;
    if (part.contains('-')) {
      final bounds = part.split('-');
      if (bounds.length != 2) {
        throw FormatException('Invalid port: $part');
      }
      final start = int.tryParse(bounds[0].trim());
      final end = int.tryParse(bounds[1].trim());
      if (start == null || end == null) {
        throw FormatException('Invalid port: $part');
      }
      if (start > end) {
        throw FormatException('Range start must be <= end: $part');
      }
      if (start < 1 || end > 65535) {
        throw const FormatException('Ports must be 1-65535');
      }
      if (end - start > 4096) {
        throw const FormatException('Range too large (max 4096 ports)');
      }
      for (var p = start; p <= end; p++) {
        ports.add(p);
      }
    } else {
      final port = int.tryParse(part);
      if (port == null) throw FormatException('Invalid port: $part');
      if (port < 1 || port > 65535) {
        throw const FormatException('Ports must be 1-65535');
      }
      ports.add(port);
    }
  }
  if (ports.isEmpty) throw const FormatException('Enter at least one port');
  if (ports.length > 4096) {
    throw const FormatException('Too many ports (max 4096)');
  }
  final sorted = ports.toList()..sort();
  return sorted;
}

const Map<int, String> _serviceNames = {
  7: 'echo',
  9: 'discard',
  20: 'ftp-data',
  21: 'ftp',
  22: 'ssh',
  23: 'telnet',
  25: 'smtp',
  53: 'dns',
  67: 'dhcp',
  69: 'tftp',
  80: 'http',
  110: 'pop3',
  111: 'rpcbind',
  123: 'ntp',
  135: 'msrpc',
  137: 'netbios-ns',
  138: 'netbios-dgm',
  139: 'netbios-ssn',
  143: 'imap',
  161: 'snmp',
  389: 'ldap',
  443: 'https',
  445: 'smb',
  465: 'smtps',
  500: 'isakmp',
  514: 'syslog',
  587: 'submission',
  631: 'ipp',
  636: 'ldaps',
  993: 'imaps',
  995: 'pop3s',
  1080: 'socks',
  1194: 'openvpn',
  1433: 'mssql',
  1521: 'oracle',
  1723: 'pptp',
  1883: 'mqtt',
  2049: 'nfs',
  2375: 'docker',
  3128: 'squid',
  3306: 'mysql',
  3389: 'rdp',
  5060: 'sip',
  5432: 'postgresql',
  5672: 'amqp',
  5900: 'vnc',
  6379: 'redis',
  8000: 'http-alt',
  8080: 'http-proxy',
  8443: 'https-alt',
  8888: 'http-alt',
  9000: 'http-alt',
  9090: 'http-alt',
  9100: 'jetdirect',
  27017: 'mongodb',
};

String serviceNameForPort(int port) => _serviceNames[port] ?? '';

String? normalizeMac(String input) {
  final hex = input.replaceAll(RegExp(r'[^0-9A-Fa-f]'), '');
  if (hex.length != 12) return null;
  final buffer = StringBuffer();
  for (var i = 0; i < 12; i += 2) {
    if (i > 0) buffer.write(':');
    buffer.write(hex.substring(i, i + 2).toUpperCase());
  }
  return buffer.toString();
}

/// Parses a subnet target into its inclusive IPv4 host range.
///
/// Accepted forms:
/// * CIDR `a.b.c.d/8`..`/32`. Prefixes `/8`..`/30` expand to usable hosts,
///   while `/31` and `/32` keep every address (`/32` is one host).
/// * Full range `a-b`, including `a == b`.
/// * Shorthand range `192.168.1.1-50` (last octet only).
/// * Bare IPv4 `192.168.1.1` (a single host).
///
/// Returns null for malformed addresses, prefixes outside `/8`..`/32`, or a
/// range larger than 4096 hosts.
SubnetRange? parseSubnetRange(String input) =>
    _parseSubnetRange(input, enforceHostLimit: true);

SubnetRange? _parseSubnetRange(String input, {required bool enforceHostLimit}) {
  final value = input.trim();
  if (value.isEmpty) return null;

  final slash = value.indexOf('/');
  if (slash >= 0) {
    if (value.indexOf('/', slash + 1) >= 0) return null;
    final address = value.substring(0, slash).trim();
    final prefix = int.tryParse(value.substring(slash + 1).trim());
    if (!isValidIpv4(address) || prefix == null) return null;
    if (prefix < 8 || prefix > 32) return null;

    final ip = ipv4ToInt(address)!;
    final mask = prefixMask(prefix);
    final network = ip & mask;
    final broadcast = network | ((~mask) & 0xFFFFFFFF);
    final everyAddressUsable = prefix >= 31;
    final start = everyAddressUsable ? network : network + 1;
    final end = everyAddressUsable ? broadcast : broadcast - 1;
    if (end < start) return null;
    if (enforceHostLimit && end - start + 1 > 4096) return null;

    return SubnetRange(
      startIp: start,
      endIp: end,
      network: network,
      broadcast: broadcast,
      prefixLength: prefix,
    );
  }

  final dash = value.indexOf('-');
  if (dash < 0) {
    if (!isValidIpv4(value)) return null;
    final ip = ipv4ToInt(value)!;
    return SubnetRange(
      startIp: ip,
      endIp: ip,
      network: ip,
      broadcast: ip,
      prefixLength: 32,
    );
  }

  final startText = value.substring(0, dash).trim();
  final endText = value.substring(dash + 1).trim();
  if (!isValidIpv4(startText)) return null;
  final start = ipv4ToInt(startText)!;

  final int end;
  if (endText.contains('.')) {
    if (!isValidIpv4(endText)) return null;
    end = ipv4ToInt(endText)!;
  } else {
    if (!RegExp(r'^\d{1,3}$').hasMatch(endText)) return null;
    final octet = int.parse(endText);
    if (octet > 255) return null;
    end = (start & 0xFFFFFF00) | octet;
  }
  if (end < start) return null;
  final count = end - start + 1;
  if (enforceHostLimit && count > 4096) return null;

  final prefix = _enclosingPrefix(start, end);
  final mask = prefixMask(prefix);
  final network = start & mask;
  final broadcast = network | ((~mask) & 0xFFFFFFFF);
  return SubnetRange(
    startIp: start,
    endIp: end,
    network: network,
    broadcast: broadcast,
    prefixLength: prefix,
    isRange: true,
  );
}

/// Smallest CIDR prefix that covers both [start] and [end] (inclusive).
int _enclosingPrefix(int start, int end) {
  var differing = start ^ end;
  var prefix = 32;
  while (differing != 0) {
    differing >>= 1;
    prefix--;
  }
  return prefix;
}

SubnetInfo? parseSubnetInput(String input) {
  final value = input.trim();
  if (value.isEmpty) return null;

  final slash = value.indexOf('/');
  if (slash >= 0) {
    final address = value.substring(0, slash).trim();
    final prefix = int.tryParse(value.substring(slash + 1).trim());
    if (!isValidIpv4(address) || prefix == null) return null;
    // Preserve the legacy contract: /31 is rejected by this entry point while
    // /32 is a valid single-host target.
    if (prefix == 31 || prefix < 8 || prefix > 32) return null;
    return SubnetInfo(
      cidr: '$address/$prefix',
      localIp: address,
      prefixLength: prefix,
      totalHosts: prefix == 32 ? 1 : (1 << (32 - prefix)) - 2,
    );
  }

  final range = _parseSubnetRange(value, enforceHostLimit: true);
  if (range == null) return null;
  return SubnetInfo(
    cidr: value,
    localIp: intToIpv4(range.startIp),
    prefixLength: range.prefixLength,
    totalHosts: range.count,
  );
}

/// Network address + broadcast information for a parsed subnet.
({int network, int broadcast, int prefix}) subnetRange(SubnetInfo info) {
  final value = ipv4ToInt(info.localIp) ?? 0;
  final mask = prefixMask(info.prefixLength);
  final network = value & mask;
  final broadcast = network | ((~mask) & 0xFFFFFFFF);
  return (network: network, broadcast: broadcast, prefix: info.prefixLength);
}

List<String> hostsFor(SubnetInfo info) {
  final range = _parseSubnetRange(info.cidr, enforceHostLimit: false);
  if (range == null) return const [];
  final count = math.min(range.count, 4096);
  return List.generate(count, (i) => intToIpv4(range.startIp + i));
}
