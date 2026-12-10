import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pingtools/core/models.dart';
import 'package:pingtools/core/net/port_scanner.dart';

/// Starts a loopback server that answers one connection with [banner] and
/// immediately closes it again, so banner reads complete quickly.
Future<ServerSocket> bannerServer(String banner) async {
  final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  server.listen((socket) async {
    try {
      socket.write(banner);
      await socket.flush();
    } catch (_) {
      // The scanner may already have closed the socket.
    } finally {
      socket.destroy();
    }
  });
  return server;
}

/// Starts a loopback server that waits [delay] before sending [banner], then
/// closes the connection. Used to prove a slow probe cannot block a fast one.
Future<ServerSocket> delayedBannerServer(String banner, Duration delay) async {
  final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  server.listen((socket) async {
    await Future<void>.delayed(delay);
    try {
      socket.write(banner);
      await socket.flush();
    } catch (_) {
      // The scanner may already have given up on the banner.
    } finally {
      socket.destroy();
    }
  });
  return server;
}

Future<int> closedLoopbackPort() async {
  final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  final port = server.port;
  await server.close();
  return port;
}

PortScanFinished finishedOf(List<PortScanEvent> events) {
  return events.whereType<PortScanFinished>().single;
}

void main() {
  group('PortScanner loopback scans', () {
    test('reports an open port and grabs its banner', () async {
      final server = await bannerServer('SSH-2.0-OpenSSH_9.6 test\r\n');
      addTearDown(server.close);

      final events = await PortScanner.scan(
        PortScanConfig(
          host: '127.0.0.1',
          ports: <int>[server.port],
          timeoutMs: 600,
          grabBanners: true,
        ),
      ).toList();

      final started = events.whereType<PortScanStarted>().single;
      expect(started.host, '127.0.0.1');
      expect(started.resolvedIp, '127.0.0.1');
      expect(started.total, 1);

      final progress = events
          .whereType<PortScanProgressEvent>()
          .single
          .progress;
      expect(progress.scanned, 1);
      expect(progress.total, 1);
      expect(progress.open, hasLength(1));
      expect(progress.open.single.port, server.port);
      expect(progress.open.single.state, PortState.open);

      final finished = finishedOf(events);
      expect(finished.results, hasLength(1));
      final result = finished.results.single;
      expect(result.port, server.port);
      expect(result.state, PortState.open);
      expect(result.banner, contains('SSH-2.0-OpenSSH'));
      expect(finished.durationMs, greaterThanOrEqualTo(0));
    });

    test('skips banner reads when grabBanners is false', () async {
      final server = await bannerServer('SSH-2.0-OpenSSH_9.6 test\r\n');
      addTearDown(server.close);

      final events = await PortScanner.scan(
        PortScanConfig(
          host: '127.0.0.1',
          ports: <int>[server.port],
          timeoutMs: 600,
          grabBanners: false,
        ),
      ).toList();

      final result = finishedOf(events).results.single;
      expect(result.state, PortState.open);
      expect(result.banner, isNull);
    });

    test('classifies a refused connection as closed (TCP RST)', () async {
      final closedPort = await closedLoopbackPort();

      final events = await PortScanner.scan(
        PortScanConfig(
          host: '127.0.0.1',
          ports: <int>[closedPort],
          timeoutMs: 600,
          grabBanners: true,
        ),
      ).toList();

      final finished = finishedOf(events);
      expect(finished.results.single.state, PortState.closed);
      expect(finished.results.single.banner, isNull);
      expect(
        events.whereType<PortScanProgressEvent>().single.progress.open,
        isEmpty,
      );
    });

    test(
      'streams one progress event per completed port (no batch barrier)',
      () async {
        final first = await bannerServer('220 first ready\r\n');
        addTearDown(first.close);
        final second = await bannerServer('220 second ready\r\n');
        addTearDown(second.close);
        final closedPort = await closedLoopbackPort();

        final ports = <int>[first.port, closedPort, second.port];
        final events = await PortScanner.scan(
          PortScanConfig(
            host: '127.0.0.1',
            ports: ports,
            concurrency: 8,
            timeoutMs: 600,
            grabBanners: true,
          ),
        ).toList();

        final progress = events
            .whereType<PortScanProgressEvent>()
            .map((event) => event.progress)
            .toList();
        expect(progress, hasLength(3));
        expect(progress.map((event) => event.scanned).toList(), <int>[1, 2, 3]);
        for (final event in progress) {
          expect(event.total, 3);
          final openPorts = event.open.map((result) => result.port).toList();
          final sorted = List<int>.of(openPorts)..sort();
          expect(openPorts, orderedEquals(sorted));
          expect(
            event.open.every((result) => result.state == PortState.open),
            isTrue,
          );
        }

        final finished = finishedOf(events);
        expect(finished.results, hasLength(3));
        expect(
          finished.results
              .where((result) => result.state == PortState.open)
              .length,
          2,
        );
        expect(
          finished.results
              .where((result) => result.state == PortState.closed)
              .length,
          1,
        );
      },
    );

    test('a fast closed port is not held back by a slow banner', () async {
      final delayed = await delayedBannerServer(
        'SSH-2.0-slow\r\n',
        const Duration(milliseconds: 400),
      );
      addTearDown(delayed.close);
      final closedPort = await closedLoopbackPort();

      final events = await PortScanner.scan(
        PortScanConfig(
          host: '127.0.0.1',
          ports: <int>[delayed.port, closedPort],
          concurrency: 2,
          timeoutMs: 900,
          grabBanners: true,
        ),
      ).toList();

      final progress = events
          .whereType<PortScanProgressEvent>()
          .map((event) => event.progress)
          .toList();
      expect(progress, hasLength(2));
      // The refused port resolves first and streams immediately; with a batch
      // barrier no progress event would appear until the banner read finished.
      expect(progress.first.scanned, 1);
      expect(progress.first.open, isEmpty);
      expect(progress.last.scanned, 2);
      expect(progress.last.open.single.port, delayed.port);
      expect(progress.last.open.single.banner, contains('SSH-2.0-slow'));
    });

    test('skips out-of-range ports and never scans an empty list', () async {
      final server = await bannerServer('HTTP/1.0 200 OK\r\n\r\n');
      addTearDown(server.close);

      final events = await PortScanner.scan(
        PortScanConfig(
          host: '127.0.0.1',
          ports: <int>[0, 70000, server.port],
          timeoutMs: 600,
          grabBanners: true,
        ),
      ).toList();

      expect(finishedOf(events).results.single.port, server.port);

      final empty = await PortScanner.scan(
        const PortScanConfig(host: '127.0.0.1', ports: <int>[]),
      ).toList();
      expect(empty.single, isA<PortScanFailed>());
      expect((empty.single as PortScanFailed).message, 'No ports to scan.');
    });

    test('rejects an empty host before connecting', () async {
      final events = await PortScanner.scan(
        const PortScanConfig(host: '   ', ports: <int>[80]),
      ).toList();

      expect(events.single, isA<PortScanFailed>());
      expect(
        (events.single as PortScanFailed).message,
        'Enter a host to scan.',
      );
    });
  });

  group('PortScanner classification', () {
    test('recognizes refused connections across platforms', () {
      SocketException refused(int code) => SocketException(
        'connect failed',
        osError: OSError('Connection refused', code),
      );

      for (final code in <int>[111, 61, 10061]) {
        expect(
          PortScanner.isConnectionRefused(refused(code)),
          isTrue,
          reason: 'errno=$code',
        );
      }
      expect(
        PortScanner.isConnectionRefused(
          const SocketException('Connection refused'),
        ),
        isTrue,
      );
      expect(
        PortScanner.isConnectionRefused(
          const SocketException(
            'connect failed',
            osError: OSError('ECONNREFUSED', 99),
          ),
        ),
        isTrue,
      );
      expect(
        PortScanner.isConnectionRefused(
          SocketException(
            'timed out',
            osError: OSError('Connection timed out', 110),
          ),
        ),
        isFalse,
      );
    });

    test('sanitizes banners for display', () {
      expect(
        PortScanner.sanitizeBanner('\x1B[31mSSH-2.0-OpenSSH\x1B[0m\r\n'),
        'SSH-2.0-OpenSSH',
      );
      expect(PortScanner.sanitizeBanner('a\x00b\t c'), 'a b c');
      expect(PortScanner.sanitizeBanner(''), isNull);
      expect(PortScanner.sanitizeBanner(' \x00\x01 '), isNull);
      expect(PortScanner.sanitizeBanner('x' * 200)!.length, 160);
    });
  });

  group('PortScanner cancellation', () {
    test('cancelling during a banner read stops the run cleanly', () async {
      final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final accepted = <Socket>[];
      server.listen((socket) {
        accepted.add(socket);
        // Keep the connection open so the scanner stays in its banner read.
      });
      addTearDown(() async {
        for (final socket in accepted) {
          socket.destroy();
        }
        await server.close();
      });

      final events = <PortScanEvent>[];
      final started = Completer<void>();
      final subscription =
          PortScanner.scan(
            PortScanConfig(
              host: '127.0.0.1',
              ports: <int>[server.port],
              concurrency: 1,
              timeoutMs: 5000,
              grabBanners: true,
            ),
          ).listen((event) {
            events.add(event);
            if (event is PortScanStarted && !started.isCompleted) {
              started.complete();
            }
          });

      await started.future.timeout(const Duration(seconds: 2));
      await subscription.cancel();
      final countAtCancel = events.length;

      // Give the in-flight connect/banner machinery time to settle.
      await Future<void>.delayed(const Duration(milliseconds: 700));

      expect(events.length, countAtCancel);
      expect(events.whereType<PortScanFinished>(), isEmpty);
      expect(events.whereType<PortScanFailed>(), isEmpty);
      expect(events.whereType<PortScanProgressEvent>(), isEmpty);
    });

    test('cancelling a multi-port scan stops pulling new ports', () async {
      // Hold several listeners open so every probe parks in the banner read
      // until the scan is cancelled.
      final servers = <ServerSocket>[];
      final heldSockets = <Socket>[];
      for (var i = 0; i < 8; i++) {
        final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
        server.listen(heldSockets.add);
        servers.add(server);
      }
      addTearDown(() async {
        for (final socket in heldSockets) {
          socket.destroy();
        }
        for (final server in servers) {
          await server.close();
        }
      });

      final events = <PortScanEvent>[];
      final firstProgress = Completer<void>();
      final subscription =
          PortScanner.scan(
            PortScanConfig(
              host: '127.0.0.1',
              ports: servers.map((server) => server.port).toList(),
              concurrency: 4,
              timeoutMs: 5000,
              grabBanners: true,
            ),
          ).listen((event) {
            events.add(event);
            if (event is PortScanProgressEvent && !firstProgress.isCompleted) {
              firstProgress.complete();
            }
          });

      await firstProgress.future.timeout(const Duration(seconds: 5));
      await subscription.cancel();
      final countAtCancel = events.length;

      await Future<void>.delayed(const Duration(milliseconds: 400));

      expect(events.length, countAtCancel);
      expect(events.whereType<PortScanFinished>(), isEmpty);
    });
  });
}
