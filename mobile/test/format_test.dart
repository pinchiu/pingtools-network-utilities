import 'package:flutter_test/flutter_test.dart';
import 'package:pingtools/core/models.dart';
import 'package:pingtools/core/net/concurrent_pool.dart';
import 'package:pingtools/core/net/update_service.dart';
import 'package:pingtools/core/util/format.dart';

void main() {
  group('format helpers', () {
    test('latency formatting', () {
      expect(fmtLatency(0.42), '0.42 ms');
      expect(fmtLatency(8.12), '8.1 ms');
      expect(fmtLatency(143.4), '143 ms');
      expect(fmtLatency(double.nan), '--');
    });

    test('host normalization', () {
      expect(normalizeHost('https://example.com/path?q=1'), 'example.com');
      expect(normalizeHost('example.com:443'), 'example.com');
      expect(normalizeHost(' 1.1.1.1 '), '1.1.1.1');
      expect(normalizeHost('[2606:4700::1111]'), '2606:4700::1111');
    });

    test('IPv4 validation and private ranges', () {
      expect(isValidIpv4('192.168.1.1'), isTrue);
      expect(isValidIpv4('256.1.1.1'), isFalse);
      expect(isValidIpv4('1.2.3'), isFalse);
      expect(isPrivateIp('10.1.2.3'), isTrue);
      expect(isPrivateIp('172.20.0.5'), isTrue);
      expect(isPrivateIp('192.168.0.2'), isTrue);
      expect(isPrivateIp('8.8.8.8'), isFalse);
    });

    test('port specs', () {
      expect(parsePortSpec('22, 80,443'), [22, 80, 443]);
      expect(parsePortSpec('8000-8002'), [8000, 8001, 8002]);
      expect(() => parsePortSpec('0'), throwsFormatException);
      expect(() => parsePortSpec('1-60000'), throwsFormatException);
    });

    test('MAC normalization', () {
      expect(normalizeMac('aabbccddeeff'), 'AA:BB:CC:DD:EE:FF');
      expect(normalizeMac('AA-BB-CC-DD-EE-FF'), 'AA:BB:CC:DD:EE:FF');
      expect(normalizeMac('nope'), isNull);
    });

    test('subnet parsing and host expansion', () {
      final cidr = parseSubnetInput('192.168.1.0/24');
      expect(cidr, isNotNull);
      expect(cidr!.totalHosts, 254);
      expect(cidr.prefixLength, 24);
      final hosts = hostsFor(cidr);
      expect(hosts.length, 254);
      expect(hosts.first, '192.168.1.1');
      expect(hosts.last, '192.168.1.254');

      final range = parseSubnetInput('10.0.0.10-10.0.0.20');
      expect(range, isNotNull);
      expect(hostsFor(range!).length, 11);
      expect(parseSubnetInput('192.168.1.0/31'), isNull);
    });

    test('parseSubnetRange handles CIDR, /31, /32 and limits', () {
      final cidr = parseSubnetRange('192.168.1.0/24')!;
      expect(cidr.prefixLength, 24);
      expect(cidr.isRange, isFalse);
      expect(cidr.count, 254);
      expect(cidr.startIp, ipv4ToInt('192.168.1.1'));
      expect(cidr.endIp, ipv4ToInt('192.168.1.254'));

      expect(parseSubnetRange('192.168.1.0/31')!.count, 2);
      expect(parseSubnetRange('192.168.1.0/32')!.count, 1);

      expect(parseSubnetRange('10.0.0.0/8'), isNull);
      expect(parseSubnetRange('192.168.1.0/7'), isNull);
      expect(parseSubnetRange('192.168.1.1-300'), isNull);
      expect(parseSubnetRange('192.168.1.9-2'), isNull);
      expect(parseSubnetRange('10.0.0.0-10.0.16.0'), isNull);
      expect(parseSubnetRange('10.0.0.0-10.0.15.255')!.count, 4096);
      expect(parseSubnetRange('192.168.1.256'), isNull);
      expect(parseSubnetRange(''), isNull);
    });

    test('shorthand ranges, start == end and single IPv4 hosts', () {
      final shorthand = parseSubnetRange('192.168.1.1-50')!;
      expect(shorthand.isRange, isTrue);
      expect(shorthand.count, 50);
      expect(shorthand.startIp, ipv4ToInt('192.168.1.1'));
      expect(shorthand.endIp, ipv4ToInt('192.168.1.50'));

      final same = parseSubnetRange('192.168.1.9-9')!;
      expect(same.count, 1);
      expect(same.startIp, same.endIp);

      final single = parseSubnetRange('192.168.1.7')!;
      expect(single.count, 1);
      expect(single.prefixLength, 32);

      final parsed = parseSubnetInput('192.168.1.1-50')!;
      expect(parsed.totalHosts, 50);
      expect(parsed.prefixLength, 26);
      final hosts = hostsFor(parsed);
      expect(hosts.length, 50);
      expect(hosts.first, '192.168.1.1');
      expect(hosts.last, '192.168.1.50');

      final singleInfo = parseSubnetInput('192.168.1.7')!;
      expect(singleInfo.totalHosts, 1);
      expect(singleInfo.prefixLength, 32);
      expect(hostsFor(singleInfo), ['192.168.1.7']);

      final sameInfo = parseSubnetInput('10.0.0.9-10.0.0.9')!;
      expect(hostsFor(sameInfo), ['10.0.0.9']);

      final slash32 = parseSubnetInput('192.168.1.7/32')!;
      expect(slash32.totalHosts, 1);
      expect(hostsFor(slash32), ['192.168.1.7']);
    });

    test('gateway containment inside parsed ranges', () {
      final cidr = parseSubnetRange('192.168.1.0/24')!;
      expect(cidr.containsIp(ipv4ToInt('192.168.1.1')!), isTrue);
      expect(cidr.containsIp(ipv4ToInt('192.168.1.255')!), isFalse);

      final full = parseSubnetRange('10.0.0.10-10.0.0.20')!;
      expect(full.containsIp(ipv4ToInt('10.0.0.10')!), isTrue);
      expect(full.containsIp(ipv4ToInt('10.0.0.20')!), isTrue);
      expect(full.containsIp(ipv4ToInt('10.0.0.21')!), isFalse);

      final shorthand = parseSubnetRange('192.168.1.1-50')!;
      expect(shorthand.containsIp(ipv4ToInt('192.168.1.1')!), isTrue);
      expect(shorthand.containsIp(ipv4ToInt('192.168.1.50')!), isTrue);
      expect(shorthand.containsIp(ipv4ToInt('192.168.1.51')!), isFalse);
    });

    test('speed formatting', () {
      expect(formatSpeed(0), '0 B/s');
      expect(formatSpeed(512), '512 B/s');
      expect(formatSpeed(1023), '1023 B/s');
      expect(formatSpeed(9.8 * 1024), '9.8 KB/s');
      expect(formatSpeed(10 * 1024), '10 KB/s');
      expect(formatSpeed(75 * 1024), '75 KB/s');
      expect(formatSpeed(1.4 * 1024 * 1024), '1.4 MB/s');
      expect(formatSpeed(1.25 * 1024 * 1024 * 1024), '1.25 GB/s');
    });

    test('IPv4 integer round trip', () {
      final value = ipv4ToInt('192.168.1.20');
      expect(value, isNotNull);
      expect(intToIpv4(value!), '192.168.1.20');
    });

    test('duration formatting', () {
      expect(formatDuration(930), '930ms');
      expect(formatDuration(1500), '1.5s');
    });
  });

  group('update version comparison', () {
    test('newer versions', () {
      expect(UpdateService.isNewer('2.0.0', '1.9.9'), isTrue);
      expect(UpdateService.isNewer('v2.0.1', '2.0.0'), isTrue);
      expect(UpdateService.isNewer('2.1', '2.0.9'), isTrue);
    });

    test('same or older versions', () {
      expect(UpdateService.isNewer('2.0.0', '2.0.0'), isFalse);
      expect(UpdateService.isNewer('1.0.0', '2.0.0'), isFalse);
      expect(UpdateService.isNewer('', '2.0.0'), isFalse);
    });
  });

  test('models stay value-oriented', () {
    const device = WolDevice(name: 'PC', mac: 'AA:BB:CC:DD:EE:FF');
    expect(device.port, 9);
    expect(WolDevice.fromJson(device.toJson()).mac, device.mac);
  });

  group('ConcurrentPool', () {
    test('bounds concurrency and reports every result once', () async {
      const itemCount = 24;
      const concurrency = 4;
      var active = 0;
      var peak = 0;
      var started = 0;
      final results = <int>[];

      await ConcurrentPool.run<int, int>(
        items: List<int>.generate(itemCount, (i) => i),
        concurrency: concurrency,
        isCanceled: () => false,
        worker: (item) async {
          started++;
          active++;
          if (active > peak) peak = active;
          await Future<void>.delayed(const Duration(milliseconds: 2));
          active--;
          return item * 2;
        },
        onResult: (item, result, completedCount) {
          expect(result, item * 2);
          expect(completedCount, results.length + 1);
          results.add(result);
        },
      );

      expect(peak, concurrency);
      expect(started, itemCount);
      expect(results.length, itemCount);
      expect(
        results.toSet(),
        List<int>.generate(itemCount, (i) => i * 2).toSet(),
      );
    });

    test('delivers fast results without waiting for slow siblings', () async {
      final order = <int>[];
      await ConcurrentPool.run<int, int>(
        items: const [0, 1],
        concurrency: 2,
        isCanceled: () => false,
        worker: (item) async {
          await Future<void>.delayed(
            Duration(milliseconds: item == 0 ? 40 : 5),
          );
          return item;
        },
        onResult: (item, result, completedCount) => order.add(item),
      );
      expect(order, [1, 0]);
    });

    test('stops pulling items once canceled', () async {
      var canceled = false;
      var started = 0;
      var completed = 0;
      const itemCount = 50;

      await ConcurrentPool.run<int, int>(
        items: List<int>.generate(itemCount, (i) => i),
        concurrency: 3,
        isCanceled: () => canceled,
        worker: (item) async {
          started++;
          await Future<void>.delayed(const Duration(milliseconds: 2));
          return item;
        },
        onResult: (item, result, completedCount) {
          completed = completedCount;
          if (completedCount >= 5) canceled = true;
        },
      );

      expect(completed, greaterThanOrEqualTo(5));
      expect(started, lessThan(itemCount));
      expect(started - completed, lessThanOrEqualTo(3));
    });

    test('honors cancellation before the first item', () async {
      var calls = 0;
      await ConcurrentPool.run<int, int>(
        items: const [1, 2, 3],
        concurrency: 2,
        isCanceled: () => true,
        worker: (item) async {
          calls++;
          return item;
        },
      );
      expect(calls, 0);
    });

    test('returns immediately for an empty list', () async {
      var calls = 0;
      await ConcurrentPool.run<int, int>(
        items: const [],
        concurrency: 4,
        isCanceled: () => false,
        worker: (item) async {
          calls++;
          return item;
        },
        onResult: (item, result, completedCount) => calls++,
      );
      expect(calls, 0);
    });
  });
}
