import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pingtools/core/models.dart';
import 'package:pingtools/core/net/dns_engine.dart';
import 'package:pingtools/core/net/geo_engine.dart';
import 'package:pingtools/core/net/http_engine.dart';
import 'package:pingtools/core/net/ping_engine.dart';
import 'package:pingtools/core/net/traceroute_engine.dart';
import 'package:pingtools/core/net/update_service.dart';
import 'package:pingtools/core/net/whois_engine.dart';
import 'package:pingtools/core/net/wol_engine.dart';

// ---------------------------------------------------------------------------
// Shared loopback helpers (127.0.0.1 only, ephemeral ports — no internet).
// ---------------------------------------------------------------------------

class _CapturedRequest {
  const _CapturedRequest(this.method, this.uri, this.headers);

  final String method;
  final Uri uri;
  final Map<String, String> headers;
}

typedef _HttpHandler = Future<void> Function(HttpRequest request);

class _TestHttpServer {
  _TestHttpServer._(this._server);

  final HttpServer _server;
  final List<_CapturedRequest> requests = <_CapturedRequest>[];
  StreamSubscription<HttpRequest>? _subscription;

  int get port => _server.port;
  String get origin => 'http://127.0.0.1:$port';

  static Future<_TestHttpServer> start(_HttpHandler handler) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final holder = _TestHttpServer._(server);
    holder._subscription = server.listen((request) async {
      final headers = <String, String>{};
      request.headers.forEach((name, values) {
        headers[name.toLowerCase()] = values.join(', ');
      });
      holder.requests.add(
        _CapturedRequest(request.method, request.uri, headers),
      );
      try {
        await handler(request);
      } catch (_) {
        try {
          await request.response.close();
        } catch (_) {
          // The client already went away.
        }
      }
    });
    return holder;
  }

  Future<void> close() async {
    await _subscription?.cancel();
    _subscription = null;
    await _server.close(force: true);
  }
}

Future<void> _json(HttpRequest request, Object body, {int status = 200}) async {
  final response = request.response;
  response.statusCode = status;
  response.headers.contentType = ContentType.json;
  response.write(jsonEncode(body));
  await response.close();
}

Future<void> _text(
  HttpRequest request,
  String body, {
  int status = 200,
  String contentType = 'text/plain; charset=utf-8',
}) async {
  final response = request.response;
  response.statusCode = status;
  response.headers.set(HttpHeaders.contentTypeHeader, contentType);
  response.write(body);
  await response.close();
}

Future<void> _bytes(HttpRequest request, List<int> bytes) async {
  final response = request.response;
  response.statusCode = 200;
  response.headers.contentType = ContentType.binary;
  response.contentLength = bytes.length;
  response.add(bytes);
  await response.close();
}

String? _headerValue(List<List<String>> headers, String name) {
  final needle = name.toLowerCase();
  for (final header in headers) {
    if (header.length >= 2 && header[0].toLowerCase() == needle) {
      return header[1];
    }
  }
  return null;
}

String _securityValue(List<List<String>> security, String name) {
  for (final entry in security) {
    if (entry.length >= 2 && entry[0] == name) return entry[1];
  }
  return 'Missing';
}

// ---------------------------------------------------------------------------
// DNS wire helpers for the loopback UDP server.
// ---------------------------------------------------------------------------

int _dnsId(List<int> message) => (message[0] << 8) | message[1];

({String name, int type, int end}) _dnsQuestion(List<int> message) {
  var offset = 12;
  final labels = <String>[];
  while (offset < message.length) {
    final length = message[offset];
    if (length == 0) {
      offset += 1;
      break;
    }
    if ((length & 0xC0) != 0) {
      throw const FormatException('compressed query name is not supported');
    }
    labels.add(utf8.decode(message.sublist(offset + 1, offset + 1 + length)));
    offset += length + 1;
  }
  if (offset + 4 > message.length) {
    throw const FormatException('truncated DNS question');
  }
  final type = (message[offset] << 8) | message[offset + 1];
  return (name: labels.join('.'), type: type, end: offset + 4);
}

List<int> _dnsResponse(
  List<int> query, {
  int? id,
  int rcode = 0,
  List<List<int>> answers = const <List<int>>[],
}) {
  final question = _dnsQuestion(query);
  final header = ByteData(12);
  header.setUint16(0, id ?? _dnsId(query));
  header.setUint16(2, 0x8180 | (rcode & 0x0F)); // QR + RD + RA + rcode.
  header.setUint16(4, 1); // One question.
  header.setUint16(6, answers.length);

  final builder = BytesBuilder(copy: false);
  builder.add(header.buffer.asUint8List());
  builder.add(query.sublist(12, question.end));
  for (final answer in answers) {
    builder.add(answer);
  }
  return builder.takeBytes();
}

List<int> _dnsAnswer(int type, List<int> rdata, {int ttl = 60}) {
  final builder = BytesBuilder(copy: false);
  builder.add(const <int>[0xC0, 0x0C]); // Compressed pointer to the question.
  builder.add(<int>[(type >> 8) & 0xFF, type & 0xFF]);
  builder.add(const <int>[0x00, 0x01]); // IN class.
  builder.add(<int>[
    (ttl >> 24) & 0xFF,
    (ttl >> 16) & 0xFF,
    (ttl >> 8) & 0xFF,
    ttl & 0xFF,
  ]);
  builder.add(<int>[(rdata.length >> 8) & 0xFF, rdata.length & 0xFF]);
  builder.add(rdata);
  return builder.takeBytes();
}

List<int> _dnsName(String name) {
  final builder = BytesBuilder(copy: false);
  for (final label in name.split('.')) {
    final bytes = utf8.encode(label);
    builder.addByte(bytes.length);
    builder.add(bytes);
  }
  builder.addByte(0);
  return builder.takeBytes();
}

typedef _DnsResponder = List<List<int>> Function(List<int> query);

class _DnsTestServer {
  _DnsTestServer._(this._socket);

  final RawDatagramSocket _socket;
  final List<({String name, int type})> queries = [];
  StreamSubscription<RawSocketEvent>? _subscription;
  bool _closed = false;

  int get port => _socket.port;

  static Future<_DnsTestServer> start(_DnsResponder responder) async {
    final socket = await RawDatagramSocket.bind(
      InternetAddress.loopbackIPv4,
      0,
    );
    final holder = _DnsTestServer._(socket);
    holder._subscription = socket.listen((event) {
      if (event != RawSocketEvent.read) return;
      Datagram? datagram;
      while ((datagram = socket.receive()) != null) {
        final received = datagram!;
        final question = _dnsQuestion(received.data);
        holder.queries.add((name: question.name, type: question.type));
        for (final response in responder(received.data)) {
          holder._send(response, received.address, received.port);
        }
      }
    });
    return holder;
  }

  void _send(List<int> data, InternetAddress address, int port) {
    if (_closed) return;
    try {
      _socket.send(data, address, port);
    } catch (_) {
      // The client socket may already be gone.
    }
  }

  Future<void> close() async {
    _closed = true;
    await _subscription?.cancel();
    _subscription = null;
    _socket.close();
  }
}

// ---------------------------------------------------------------------------
// WHOIS loopback TCP helpers. The bootstrap listener answers on 127.0.0.1 and
// the registry referral answers on 127.0.0.2, both on the same ephemeral port.
// ---------------------------------------------------------------------------

typedef _WhoisResponder = String Function(String query);

class _WhoisTestServer {
  _WhoisTestServer._(this._server, this._responder);

  final ServerSocket _server;
  final _WhoisResponder _responder;
  final List<String> queries = <String>[];
  StreamSubscription<Socket>? _subscription;

  int get port => _server.port;

  static Future<_WhoisTestServer> start(
    InternetAddress address,
    int port,
    _WhoisResponder responder,
  ) async {
    final socket = await ServerSocket.bind(address, port);
    final holder = _WhoisTestServer._(socket, responder);
    holder._subscription = socket.listen(holder._handle);
    return holder;
  }

  Future<void> _handle(Socket client) async {
    final buffer = <int>[];
    final received = Completer<String>();
    final subscription = client.listen(
      (chunk) {
        buffer.addAll(chunk);
        if (!received.isCompleted && buffer.contains(0x0A)) {
          received.complete(latin1.decode(buffer, allowInvalid: true));
        }
      },
      onError: (Object error) {
        if (!received.isCompleted) received.completeError(error);
      },
      onDone: () {
        if (!received.isCompleted) {
          received.completeError(
            const SocketException('closed before the query arrived'),
          );
        }
      },
    );

    try {
      final text = await received.future.timeout(const Duration(seconds: 5));
      final query = text.split('\n').first.trim();
      queries.add(query);
      client.write(_responder(query));
      await client.flush().timeout(const Duration(seconds: 5));
      await client.close().timeout(const Duration(seconds: 5));
    } catch (_) {
      client.destroy();
    } finally {
      await subscription.cancel();
      client.destroy();
    }
  }

  Future<void> close() async {
    await _subscription?.cancel();
    _subscription = null;
    await _server.close();
  }
}

// ---------------------------------------------------------------------------
// Packet helpers.
// ---------------------------------------------------------------------------

PingReply _reply(int seq, double rtt) =>
    PingReply(seq: seq, rttMs: rtt, from: '127.0.0.1');

void _expectMagicPacket(
  List<int> packet, {
  required List<int> mac,
  List<int>? secureOn,
}) {
  expect(packet, hasLength(secureOn == null ? 102 : 108));
  expect(packet.sublist(0, 6), everyElement(0xFF));
  for (var repeat = 0; repeat < 16; repeat++) {
    expect(
      packet.sublist(6 + repeat * 6, 12 + repeat * 6),
      mac,
      reason: 'MAC repetition ${repeat + 1}',
    );
  }
  if (secureOn != null) {
    expect(packet.sublist(102, 108), secureOn);
  }
}

void main() {
  // =========================================================================
  // 1) PingEngine — empty host, parser + summary edge cases, loopback run.
  // =========================================================================
  group('PingEngine', () {
    test('empty host fails immediately without touching the network', () async {
      final events = await PingEngine.ping(
        const PingConfig(host: '   ', count: 1),
      ).toList();

      expect(events, hasLength(1));
      expect(events.single, isA<PingFailedEvent>());
      expect(
        (events.single as PingFailedEvent).message,
        'Enter a host to ping.',
      );
    });

    test('PingOutputParser prefers the echo reply over TTL-expired lines', () {
      final reply = PingOutputParser.parseReply(
        'From 10.0.0.1 icmp_seq=1 Time to live exceeded\n'
        '64 bytes from 127.0.0.1: icmp_seq=1 ttl=64 time=0.041 ms',
        seq: 1,
      );

      expect(reply, isNotNull);
      expect(reply!.seq, 1);
      expect(reply.rttMs, closeTo(0.041, 1e-9));
      expect(reply.ttl, 64);
      expect(reply.bytes, 64);
      expect(reply.from, '127.0.0.1');
    });

    test('PingOutputParser handles busybox, time<1ms and fallbacks', () {
      final busybox = PingOutputParser.parseReply(
        '64 bytes from 127.0.0.1: seq=7 ttl=64 time=0.055 ms',
        seq: 7,
      );
      expect(busybox, isNotNull);
      expect(busybox!.rttMs, closeTo(0.055, 1e-9));
      expect(busybox.ttl, 64);

      final subMillisecond = PingOutputParser.parseReply(
        '64 bytes from 127.0.0.1: icmp_seq=2 ttl=64 time<1ms',
        seq: 2,
      );
      expect(subMillisecond, isNotNull);
      expect(subMillisecond!.rttMs, 1.0);

      final noSource = PingOutputParser.parseReply(
        'time=0.42 ms',
        seq: 3,
        defaultBytes: 56,
        fallbackFrom: '127.0.0.1',
      );
      expect(noSource, isNotNull);
      expect(noSource!.from, '127.0.0.1');
      expect(noSource.bytes, 56);
      expect(noSource.ttl, isNull);
    });

    test('PingOutputParser rejects malformed and unrelated output', () {
      expect(
        PingOutputParser.parseReply(
          'From 127.0.0.1 icmp_seq=1 Time to live exceeded',
          seq: 1,
        ),
        isNull,
      );
      expect(
        PingOutputParser.parseReply(
          '64 bytes from 127.0.0.1 time=-5 ms',
          seq: 1,
        ),
        isNull,
      );
      expect(
        PingOutputParser.parseReply(
          'ping: sendmsg: Operation not permitted',
          seq: 1,
        ),
        isNull,
      );
      expect(PingOutputParser.isTtlExpired('TTL expired in transit'), isTrue);
      expect(PingOutputParser.isTtlExpired('time=1 ms'), isFalse);
    });

    test('PingSummaryCalculator: zero replies means total loss', () {
      final summary = PingSummaryCalculator.summarize(sent: 4, replies: []);

      expect(summary.sent, 4);
      expect(summary.received, 0);
      expect(summary.lossPercent, 100);
      expect(summary.minMs, 0);
      expect(summary.avgMs, 0);
      expect(summary.maxMs, 0);
      expect(summary.jitterMs, 0);
      expect(summary.stdDevMs, 0);
    });

    test('PingSummaryCalculator: loopback latencies, jitter and std dev', () {
      final summary = PingSummaryCalculator.summarize(
        sent: 4,
        replies: [_reply(1, 0.041), _reply(2, 0.051), _reply(3, 0.046)],
      );

      expect(summary.sent, 4);
      expect(summary.received, 3);
      expect(summary.lossPercent, closeTo(25, 1e-9));
      expect(summary.minMs, 0.041);
      expect(summary.avgMs, closeTo(0.046, 1e-9));
      expect(summary.maxMs, 0.051);
      expect(summary.jitterMs, closeTo(0.0075, 1e-9));
      expect(summary.stdDevMs, closeTo(0.00408248, 1e-8));
    });

    test('PingSummaryCalculator: non-finite replies are discarded', () {
      final summary = PingSummaryCalculator.summarize(
        sent: 2,
        replies: [_reply(1, double.nan), _reply(2, double.infinity)],
      );

      expect(summary.received, 0);
      expect(summary.lossPercent, 100);
    });

    test('PingSummaryCalculator: a negative sent count clamps to zero', () {
      final summary = PingSummaryCalculator.summarize(sent: -3, replies: []);

      expect(summary.sent, 0);
      expect(summary.lossPercent, 100);
    });

    test(
      'loopback run emits started, a probe result and a finite summary',
      () async {
        final events = await PingEngine.ping(
          const PingConfig(host: '127.0.0.1', count: 1, timeoutMs: 400),
        ).toList();

        expect(events.first, isA<PingStarted>());
        final started = events.first as PingStarted;
        expect(started.target, '127.0.0.1');
        expect(started.resolvedIp, '127.0.0.1');

        final finished = events.whereType<PingFinishedEvent>().single;
        expect(finished.summary.sent, 1);
        expect(
          finished.summary.received,
          anyOf(0, 1),
          reason: 'ICMP or the TCP fallback may or may not answer',
        );
        expect(finished.replies.length, finished.summary.received);
      },
    );
  });

  // =========================================================================
  // 2) GeoEngine — ipwho.is JSON, ipapi.co fallback, private/invalid input.
  // =========================================================================

  group('GeoEngine', () {
    final servers = <_TestHttpServer>[];

    tearDown(() async {
      for (final server in servers) {
        await server.close();
      }
      servers.clear();
    });

    Future<_TestHttpServer> startServer(_HttpHandler handler) async {
      final server = await _TestHttpServer.start(handler);
      servers.add(server);
      return server;
    }

    test('publicIp parses the ipwho.is payload', () async {
      final server = await startServer((request) async {
        if (request.uri.path != '/ipwho/') {
          await _text(request, 'not found', status: 404);
          return;
        }
        await _json(request, <String, Object?>{
          'ip': '203.0.113.7',
          'success': true,
          'city': 'Loopback City',
          'region': 'Loopback Region',
          'country': 'Loopbackland',
          'country_code': 'LB',
          'latitude': 12.5,
          'longitude': -34.25,
          'connection': <String, Object?>{
            'isp': 'Loopback ISP',
            'org': 'Loopback Org',
            'asn': 64500,
          },
          'timezone': <String, Object?>{'id': 'Etc/UTC'},
        });
      });

      final info = await GeoEngine.publicIp(
        primaryBaseUrl: '${server.origin}/ipwho',
        fallbackBaseUrl: '${server.origin}/ipapi',
      );

      expect(info.error, isNull);
      expect(info.ip, '203.0.113.7');
      expect(info.isp, 'Loopback ISP');
      expect(info.org, 'Loopback Org');
      expect(info.asn, 'AS64500');
      expect(info.city, 'Loopback City');
      expect(info.region, 'Loopback Region');
      expect(info.country, 'Loopbackland');
      expect(info.countryCode, 'LB');
      expect(info.lat, 12.5);
      expect(info.lon, -34.25);
      expect(info.timezone, 'Etc/UTC');
      expect(server.requests.map((request) => request.uri.path), ['/ipwho/']);
    });

    test('publicIp falls back to ipapi.co when the primary fails', () async {
      final server = await startServer((request) async {
        if (request.uri.path == '/primary/') {
          await _json(request, <String, Object?>{
            'success': false,
          }, status: 500);
          return;
        }
        if (request.uri.path == '/fallback/json/') {
          await _json(request, <String, Object?>{
            'ip': '198.51.100.9',
            'city': 'Fallback City',
            'region': 'Fallback Region',
            'country_name': 'Fallbackland',
            'country_code': 'FL',
            'latitude': 45.0,
            'longitude': 90.0,
            'org': 'Fallback Org',
            'asn': 'AS64501',
            'timezone': 'UTC',
          });
          return;
        }
        await _text(request, 'not found', status: 404);
      });

      final info = await GeoEngine.publicIp(
        primaryBaseUrl: '${server.origin}/primary',
        fallbackBaseUrl: '${server.origin}/fallback',
      );

      expect(info.error, isNull);
      expect(info.ip, '198.51.100.9');
      expect(info.isp, 'Fallback Org');
      expect(info.org, 'Fallback Org');
      expect(info.asn, 'AS64501');
      expect(info.city, 'Fallback City');
      expect(info.country, 'Fallbackland');
      expect(info.timezone, 'UTC');
      expect(server.requests.map((request) => request.uri.path), [
        '/primary/',
        '/fallback/json/',
      ]);
    });

    test('private addresses are rejected before any request', () async {
      for (final address in <String>[
        '192.168.1.5',
        '10.1.2.3',
        '172.16.4.4',
        '127.0.0.1',
        '::1',
        'fe80::1',
      ]) {
        final info = await GeoEngine.lookup(
          address,
          primaryBaseUrl: 'http://127.0.0.1:1',
          fallbackBaseUrl: 'http://127.0.0.1:1',
        );
        expect(info.error, 'Private address — no public geolocation');
        expect(info.ip, address);
      }
    });

    test(
      'invalid and empty addresses are rejected before any request',
      () async {
        final empty = await GeoEngine.lookup('   ');
        expect(empty.error, 'Enter an IP address');

        for (final address in <String>['not-an-ip', '999.1.1.1', '1.2.3']) {
          final info = await GeoEngine.lookup(address);
          expect(info.error, 'Enter a valid IP address');
        }
      },
    );
  });

  // =========================================================================
  // 3) TracerouteEngine — parser hop shapes and empty host failure.
  // =========================================================================
  group('TracerouteEngine', () {
    test('TracerouteParser parses a TTL-exceeded router hop', () {
      final result = TracerouteParser.parse(
        'From 10.0.0.1 icmp_seq=1 Time to live exceeded',
        targetIp: '127.0.0.1',
        elapsedMs: 37,
      );

      expect(result, isNotNull);
      expect(result!.address, '10.0.0.1');
      expect(result.rttMs, 37);
      expect(result.reachedTarget, isFalse);
      expect(
        TracerouteParser.isTtlExpired(
          'From 10.0.0.1 icmp_seq=1 Time to live exceeded',
        ),
        isTrue,
      );
      expect(TracerouteParser.isTtlExpired('TTL expired in transit'), isTrue);
    });

    test('TracerouteParser marks an echo reply from the target as reached', () {
      final result = TracerouteParser.parse(
        '64 bytes from 127.0.0.1: icmp_seq=1 ttl=64 time=0.038 ms',
        targetIp: '127.0.0.1',
        elapsedMs: 250,
      );

      expect(result, isNotNull);
      expect(result!.address, '127.0.0.1');
      expect(result.rttMs, closeTo(0.038, 1e-9));
      expect(result.reachedTarget, isTrue);
    });

    test(
      'TracerouteParser does not trust a TTL-expired line from the target',
      () {
        final result = TracerouteParser.parse(
          'From 127.0.0.1 icmp_seq=1 Time to live exceeded',
          targetIp: '127.0.0.1',
          elapsedMs: 10,
        );

        expect(result, isNotNull);
        expect(result!.address, '127.0.0.1');
        expect(result.reachedTarget, isFalse);
      },
    );

    test('TracerouteParser returns null when a probe has no address', () {
      expect(
        TracerouteParser.parse('', targetIp: '127.0.0.1', elapsedMs: 1500),
        isNull,
      );
      expect(
        TracerouteParser.parse(
          'Request timeout for icmp_seq 0',
          targetIp: '127.0.0.1',
          elapsedMs: 1500,
        ),
        isNull,
      );
    });

    test('trace fails immediately on an empty host', () async {
      final events = await TracerouteEngine.trace(const TraceConfig(host: '  '))
          .toList();

      expect(events, hasLength(1));
      expect(events.single, isA<TraceFailed>());
      expect((events.single as TraceFailed).message, 'Enter a host to trace.');
    });
  });

  // =========================================================================
  // 4) DnsEngine — real loopback UDP resolver for every required record type.
  // =========================================================================
  group('DnsEngine', () {
    final servers = <_DnsTestServer>[];

    tearDown(() async {
      for (final server in servers) {
        await server.close();
      }
      servers.clear();
    });

    Future<_DnsTestServer> startServer(_DnsResponder responder) async {
      final server = await _DnsTestServer.start(responder);
      servers.add(server);
      return server;
    }

    test('resolves an A record from a loopback UDP server', () async {
      final server = await startServer((query) {
        return <List<int>>[
          _dnsResponse(
            query,
            answers: <List<int>>[
              _dnsAnswer(1, <int>[203, 0, 113, 10]),
            ],
          ),
        ];
      });

      final result = await DnsEngine.lookup(
        'a.loopback.test',
        DnsType.a,
        resolver: '127.0.0.1',
        port: server.port,
      );

      expect(result.error, isNull);
      expect(result.query, 'a.loopback.test');
      expect(result.type, DnsType.a);
      expect(result.records, hasLength(1));
      expect(result.records.single.type, 'A');
      expect(result.records.single.value, '203.0.113.10');
      expect(result.records.single.ttl, 60);
      expect(server.queries, hasLength(1));
      expect(server.queries.single.name, 'a.loopback.test');
      expect(server.queries.single.type, 1);
    });

    test('parses an MX record with preference and exchange', () async {
      final server = await startServer((query) {
        return <List<int>>[
          _dnsResponse(
            query,
            answers: <List<int>>[
              _dnsAnswer(15, <int>[0, 10, ..._dnsName('mail.loopback.test')]),
            ],
          ),
        ];
      });

      final result = await DnsEngine.lookup(
        'mx.loopback.test',
        DnsType.mx,
        resolver: '127.0.0.1',
        port: server.port,
      );

      expect(result.error, isNull);
      expect(result.records.single.type, 'MX');
      expect(result.records.single.value, '10 mail.loopback.test.');
      expect(server.queries.single.type, 15);
    });

    test('parses a TXT record', () async {
      final server = await startServer((query) {
        final text = utf8.encode('hello loopback');
        return <List<int>>[
          _dnsResponse(
            query,
            answers: <List<int>>[
              _dnsAnswer(16, <int>[text.length, ...text]),
            ],
          ),
        ];
      });

      final result = await DnsEngine.lookup(
        'txt.loopback.test',
        DnsType.txt,
        resolver: '127.0.0.1',
        port: server.port,
      );

      expect(result.error, isNull);
      expect(result.records.single.type, 'TXT');
      expect(result.records.single.value, '"hello loopback"');
      expect(server.queries.single.type, 16);
    });

    test('reverse() resolves a PTR record from the loopback server', () async {
      final server = await startServer((query) {
        return <List<int>>[
          _dnsResponse(
            query,
            answers: <List<int>>[_dnsAnswer(12, _dnsName('localhost'))],
          ),
        ];
      });

      final result = await DnsEngine.reverse(
        '127.0.0.1',
        resolver: '127.0.0.1',
        port: server.port,
      );

      expect(result.error, isNull);
      expect(result.type, DnsType.ptr);
      expect(result.records.single.type, 'PTR');
      expect(result.records.single.value, 'localhost.');
      expect(server.queries.single.name, '1.0.0.127.in-addr.arpa');
      expect(server.queries.single.type, 12);
    });

    test('reports NXDOMAIN with a friendly message', () async {
      final server = await startServer((query) {
        return <List<int>>[_dnsResponse(query, rcode: 3)];
      });

      final result = await DnsEngine.lookup(
        'missing.loopback.test',
        DnsType.a,
        resolver: '127.0.0.1',
        port: server.port,
      );

      expect(result.records, isEmpty);
      expect(result.error, 'Domain does not exist (NXDOMAIN)');
    });

    test('ignores a datagram with a mismatched ID', () async {
      final server = await startServer((query) {
        final id = _dnsId(query);
        return <List<int>>[
          _dnsResponse(
            query,
            id: (id + 1) & 0xFFFF,
            answers: <List<int>>[
              _dnsAnswer(1, <int>[203, 0, 113, 99]),
            ],
          ),
          _dnsResponse(
            query,
            answers: <List<int>>[
              _dnsAnswer(1, <int>[203, 0, 113, 10]),
            ],
          ),
        ];
      });

      final result = await DnsEngine.lookup(
        'spoof.loopback.test',
        DnsType.a,
        resolver: '127.0.0.1',
        port: server.port,
      );

      expect(result.error, isNull);
      expect(result.records.single.value, '203.0.113.10');
      expect(
        server.queries,
        hasLength(1),
        reason: 'the valid reply must complete the first attempt',
      );
    });

    test('times out after two unanswered attempts', () async {
      final server = await startServer((query) => <List<int>>[]);

      final result = await DnsEngine.lookup(
        'timeout.loopback.test',
        DnsType.a,
        resolver: '127.0.0.1',
        port: server.port,
      );

      expect(result.records, isEmpty);
      expect(result.error, 'No response from 127.0.0.1 (timeout)');
      expect(server.queries, hasLength(2));
    }, timeout: const Timeout(Duration(seconds: 30)));
  });

  // =========================================================================
  // 5) WhoisEngine — IANA bootstrap referral, field parsing, loop guard.
  // =========================================================================
  group('WhoisEngine', () {
    final servers = <_WhoisTestServer>[];

    tearDown(() async {
      for (final server in servers) {
        await server.close();
      }
      servers.clear();
    });

    Future<_WhoisTestServer> startWhois(
      InternetAddress address,
      int port,
      _WhoisResponder responder,
    ) async {
      final server = await _WhoisTestServer.start(address, port, responder);
      servers.add(server);
      return server;
    }

    test('follows the bootstrap referral and parses registry fields', () async {
      final bootstrap = await startWhois(
        InternetAddress.loopbackIPv4,
        0,
        (query) =>
            '% IANA loopback\n'
            'domain: TEST\n'
            'organisation: Loopback Test Registry\n'
            'refer: 127.0.0.2\n',
      );
      final registry = await startWhois(
        InternetAddress('127.0.0.2'),
        bootstrap.port,
        (query) =>
            '% Loopback registry\n'
            'Domain Name: EXAMPLE.TEST\n'
            'Registry Domain ID: 4242\n'
            'Registrar:\n'
            '    Loopback Registrar Inc.\n'
            '    support@example.test\n'
            'Name Server: NS1.LOOPBACK.TEST\n'
            'Name Server: NS2.LOOPBACK.TEST\n'
            '>>> Last update of whois database: 2026-01-01T00:00:00Z <<<\n',
      );

      final result = await WhoisEngine.lookup(
        'example.test',
        bootstrapServer: '127.0.0.1',
        port: bootstrap.port,
      );

      expect(result.error, isNull);
      expect(result.query, 'example.test');
      expect(result.server, '127.0.0.2');
      expect(result.raw, contains('Domain Name: EXAMPLE.TEST'));
      expect(bootstrap.queries, ['test']);
      expect(registry.queries, ['example.test']);

      final fields = <String, String>{
        for (final field in result.fields) field.key: field.value,
      };
      expect(fields['Domain Name'], 'EXAMPLE.TEST');
      expect(fields['Registry Domain ID'], '4242');
      expect(
        fields['Registrar'],
        'Loopback Registrar Inc. support@example.test',
      );
      expect(
        result.fields
            .where((field) => field.key == 'Name Server')
            .map((field) => field.value),
        ['NS1.LOOPBACK.TEST', 'NS2.LOOPBACK.TEST'],
      );
      expect(fields.containsKey('Last update of whois database'), isFalse);
    });

    test(
      'stops when a referral points back to an already visited server',
      () async {
        final bootstrap = await startWhois(
          InternetAddress.loopbackIPv4,
          0,
          (query) => 'domain: TEST\nrefer: 127.0.0.2\n',
        );
        final registry = await startWhois(
          InternetAddress('127.0.0.2'),
          bootstrap.port,
          (query) =>
              'Domain Name: EXAMPLE.TEST\n'
              'Registrar: Loopback Registrar\n'
              'refer: 127.0.0.1\n',
        );

        final result = await WhoisEngine.lookup(
          'example.test',
          bootstrapServer: '127.0.0.1',
          port: bootstrap.port,
        );

        expect(result.error, isNull);
        expect(result.server, '127.0.0.2');
        expect(
          result.fields.map((field) => field.key),
          containsAll(<String>['Domain Name', 'Registrar']),
        );
        expect(bootstrap.queries, hasLength(1));
        expect(registry.queries, hasLength(1));
      },
    );

    test('empty and invalid input fail before opening a socket', () async {
      final empty = await WhoisEngine.lookup('');
      expect(empty.error, 'Enter a domain or IP address');

      for (final input in <String>['not a host!', 'bad host', '..']) {
        final result = await WhoisEngine.lookup(input);
        expect(result.error, 'Enter a valid domain or IP address');
      }
    });
  });

  // =========================================================================
  // 6) WolEngine — real loopback UDP receiver counts the 3 magic packets.
  // =========================================================================
  group('WolEngine', () {
    final sockets = <RawDatagramSocket>[];

    tearDown(() async {
      for (final socket in sockets) {
        socket.close();
      }
      sockets.clear();
    });

    Future<List<List<int>>> receivePackets(
      RawDatagramSocket socket,
      int expected,
    ) async {
      final packets = <List<int>>[];
      final completer = Completer<List<List<int>>>();
      socket.listen((event) {
        if (event != RawSocketEvent.read) return;
        Datagram? datagram;
        while ((datagram = socket.receive()) != null) {
          packets.add(List<int>.of(datagram!.data));
          if (packets.length == expected && !completer.isCompleted) {
            completer.complete(List<List<int>>.of(packets));
          }
        }
      });
      return completer.future.timeout(const Duration(seconds: 2));
    }

    test('wake sends three valid 102-byte magic packets to loopback', () async {
      final receiver = await RawDatagramSocket.bind(
        InternetAddress.loopbackIPv4,
        0,
      );
      sockets.add(receiver);
      final received = receivePackets(receiver, 3);

      final outcome = await WolEngine.wake(
        mac: '00:11:22:33:44:55',
        broadcast: '127.0.0.1',
        port: receiver.port,
      );
      final packets = await received;

      expect(outcome.mac, '00:11:22:33:44:55');
      expect(outcome.address, '127.0.0.1');
      expect(outcome.port, receiver.port);
      expect(outcome.packetsSent, 3);
      expect(packets, hasLength(3));
      for (final packet in packets) {
        _expectMagicPacket(
          packet,
          mac: const <int>[0x00, 0x11, 0x22, 0x33, 0x44, 0x55],
        );
      }
    });

    test('SecureOn appends a six-byte password to every packet', () async {
      final receiver = await RawDatagramSocket.bind(
        InternetAddress.loopbackIPv4,
        0,
      );
      sockets.add(receiver);
      final received = receivePackets(receiver, 3);

      final outcome = await WolEngine.wake(
        mac: '00-11-22-33-44-55',
        broadcast: '127.0.0.1',
        port: receiver.port,
        secureOn: '01:02:03:04:05:06',
      );
      final packets = await received;

      expect(outcome.packetsSent, 3);
      expect(packets, hasLength(3));
      for (final packet in packets) {
        _expectMagicPacket(
          packet,
          mac: const <int>[0x00, 0x11, 0x22, 0x33, 0x44, 0x55],
          secureOn: const <int>[1, 2, 3, 4, 5, 6],
        );
      }
    });
  });

  // =========================================================================
  // 7) HttpEngine — HEAD, HEAD->GET Range fallback, redirects, headers.
  // =========================================================================
  group('HttpEngine', () {
    final servers = <_TestHttpServer>[];

    tearDown(() async {
      for (final server in servers) {
        await server.close();
      }
      servers.clear();
    });

    Future<_TestHttpServer> startServer(_HttpHandler handler) async {
      final server = await _TestHttpServer.start(handler);
      servers.add(server);
      return server;
    }

    test('HEAD 200 exposes status, meta and security headers', () async {
      final server = await startServer((request) async {
        final response = request.response;
        response.statusCode = 200;
        response.headers.set('server', 'loopback-http');
        response.headers.set('content-type', 'text/plain; charset=utf-8');
        response.headers.set('strict-transport-security', 'max-age=31536000');
        response.headers.set('content-security-policy', "default-src 'self'");
        response.headers.set('x-frame-options', 'DENY');
        response.headers.set('x-content-type-options', 'nosniff');
        response.headers.set('referrer-policy', 'no-referrer');
        response.headers.set('permissions-policy', 'geolocation=()');
        response.contentLength = 12;
        await response.close();
      });

      final info = await HttpEngine.inspect(server.origin);

      expect(info.error, isNull);
      expect(info.statusCode, 200);
      expect(info.statusMessage, 'OK');
      expect(info.finalUrl, server.origin);
      expect(info.server, 'loopback-http');
      expect(info.contentType, contains('text/plain'));
      expect(info.contentLength, 12);
      expect(_headerValue(info.headers, 'x-frame-options'), 'DENY');
      expect(_securityValue(info.security, 'HSTS'), 'max-age=31536000');
      expect(_securityValue(info.security, 'CSP'), "default-src 'self'");
      expect(_securityValue(info.security, 'X-Frame-Options'), 'DENY');
      expect(
        _securityValue(info.security, 'X-Content-Type-Options'),
        'nosniff',
      );
      expect(_securityValue(info.security, 'Referrer-Policy'), 'no-referrer');
      expect(
        _securityValue(info.security, 'Permissions-Policy'),
        'geolocation=()',
      );
      expect(_securityValue(info.security, 'Cleartext'), 'Yes — plain HTTP');
      expect(server.requests.single.method, 'HEAD');
    });

    test('HEAD 405 falls back to a ranged GET', () async {
      final server = await startServer((request) async {
        if (request.method == 'HEAD') {
          request.response.statusCode = 405;
          await request.response.close();
          return;
        }
        final response = request.response;
        response.statusCode = 206;
        response.headers.set('server', 'range-server');
        response.headers.set('content-range', 'bytes 0-0/1024');
        response.contentLength = 1;
        response.add(const <int>[0x41]);
        await response.close();
      });

      final info = await HttpEngine.inspect(server.origin);

      expect(info.error, isNull);
      expect(info.statusCode, 206);
      expect(info.server, 'range-server');
      expect(server.requests.map((request) => request.method), ['HEAD', 'GET']);
      expect(server.requests.last.headers['range'], 'bytes=0-0');
    });

    test('follows a 302 redirect to the final URL', () async {
      final server = await startServer((request) async {
        if (request.uri.path == '/start') {
          request.response.statusCode = HttpStatus.found;
          request.response.headers.set(HttpHeaders.locationHeader, '/final');
          await request.response.close();
          return;
        }
        if (request.uri.path == '/final') {
          request.response.statusCode = 200;
          request.response.headers.set('server', 'final-server');
          await request.response.close();
          return;
        }
        await _text(request, 'not found', status: 404);
      });

      final info = await HttpEngine.inspect('${server.origin}/start');

      expect(info.error, isNull);
      expect(info.statusCode, 200);
      expect(info.server, 'final-server');
      expect(info.finalUrl, '${server.origin}/final');
      expect(server.requests.map((request) => request.uri.path), [
        '/start',
        '/final',
      ]);
    });

    test('invalid URLs fail without opening a connection', () async {
      final empty = await HttpEngine.inspect('   ');
      expect(empty.error, 'Enter a URL');

      for (final url in <String>[
        'ftp://127.0.0.1/file',
        'http://',
        'http://[::1',
      ]) {
        final info = await HttpEngine.inspect(url);
        expect(info.error, 'Enter a valid http:// or https:// URL');
      }
    });
  });

  // =========================================================================
  // 8) UpdateService — GitHub release JSON, streaming APK + SHA-256.
  // =========================================================================
  group('UpdateService', () {
    final servers = <_TestHttpServer>[];
    final directories = <Directory>[];

    tearDown(() async {
      for (final server in servers) {
        await server.close();
      }
      servers.clear();
      for (final directory in directories) {
        if (await directory.exists()) {
          await directory.delete(recursive: true);
        }
      }
      directories.clear();
    });

    Future<_TestHttpServer> startServer(_HttpHandler handler) async {
      final server = await _TestHttpServer.start(handler);
      servers.add(server);
      return server;
    }

    Future<Directory> tempDirectory() async {
      final directory = await Directory.systemTemp.createTemp(
        'pingtools_all_engines_',
      );
      directories.add(directory);
      return directory;
    }

    List<int> apkBytes() =>
        List<int>.generate(300 * 1024, (index) => index & 0xFF);

    test('check() parses the release JSON and asset URLs', () async {
      late _TestHttpServer server;
      server = await startServer((request) async {
        if (request.uri.path != '/release') {
          await _text(request, 'not found', status: 404);
          return;
        }
        await _json(request, <String, Object?>{
          'tag_name': 'v2.1.0',
          'body': 'Loopback release notes',
          'html_url': 'https://example.test/releases/v2.1.0',
          'assets': <Object?>[
            <String, Object?>{
              'name': 'PingTools-flutter-v2.1.0.apk',
              'browser_download_url': '${server.origin}/download/app.apk',
            },
            <String, Object?>{
              'name': 'PingTools-flutter-v2.1.0.apk.sha256',
              'browser_download_url':
                  '${server.origin}/download/app.apk.sha256',
            },
          ],
        });
      });

      final info = await UpdateService.check(
        apiUrl: '${server.origin}/release',
        currentVersionOverride: '2.0.0',
      );

      expect(info.error, isNull);
      expect(info.currentVersion, '2.0.0');
      expect(info.latestVersion, '2.1.0');
      expect(info.tag, 'v2.1.0');
      expect(info.releaseNotes, 'Loopback release notes');
      expect(info.htmlUrl, 'https://example.test/releases/v2.1.0');
      expect(info.apkUrl, '${server.origin}/download/app.apk');
      expect(info.sha256Url, '${server.origin}/download/app.apk.sha256');
      expect(info.hasUpdate, isTrue);
      expect(
        server.requests.single.headers['user-agent'],
        'PingTools/2.0 (Android)',
      );
    });

    test(
      'download() streams the APK with progress and verifies SHA-256',
      () async {
        final bytes = apkBytes();
        final digest = sha256.convert(bytes).toString();
        late _TestHttpServer server;
        server = await startServer((request) async {
          switch (request.uri.path) {
            case '/release':
              await _json(request, <String, Object?>{
                'tag_name': 'v2.1.0',
                'body': 'Notes',
                'html_url': 'https://example.test/releases/v2.1.0',
                'assets': <Object?>[
                  <String, Object?>{
                    'name': 'PingTools-flutter-v2.1.0.apk',
                    'browser_download_url': '${server.origin}/download/app.apk',
                  },
                  <String, Object?>{
                    'name': 'PingTools-flutter-v2.1.0.apk.sha256',
                    'browser_download_url':
                        '${server.origin}/download/app.apk.sha256',
                  },
                ],
              });
            case '/download/app.apk':
              await _bytes(request, bytes);
            case '/download/app.apk.sha256':
              await _text(request, '$digest  PingTools-flutter-v2.1.0.apk\n');
            default:
              await _text(request, 'not found', status: 404);
          }
        });

        final info = await UpdateService.check(
          apiUrl: '${server.origin}/release',
          currentVersionOverride: '2.0.0',
        );
        final directory = await tempDirectory();
        final stale = File('${directory.path}/PingTools-old.apk');
        await stale.writeAsBytes(const <int>[1, 2, 3]);

        final progress = <double>[];
        final file = await UpdateService.download(
          info,
          onProgress: progress.add,
          downloadDirOverride: directory,
        );

        expect(file.path, '${directory.path}/PingTools-2.1.0.apk');
        expect(await file.exists(), isTrue);
        expect(await file.readAsBytes(), bytes);
        expect(progress, isNotEmpty);
        expect(progress.last, 1.0);
        for (var index = 1; index < progress.length; index++) {
          expect(progress[index], greaterThanOrEqualTo(progress[index - 1]));
        }
        expect(await stale.exists(), isFalse);
      },
    );

    test(
      'a tampered SHA-256 deletes the APK and throws UpdateException',
      () async {
        final bytes = apkBytes();
        final wrongDigest = sha256
            .convert(utf8.encode('tampered payload'))
            .toString();
        late _TestHttpServer server;
        server = await startServer((request) async {
          switch (request.uri.path) {
            case '/download/app.apk':
              await _bytes(request, bytes);
            case '/download/app.apk.sha256':
              await _text(request, wrongDigest);
            default:
              await _text(request, 'not found', status: 404);
          }
        });
        final directory = await tempDirectory();
        final target = File('${directory.path}/PingTools-2.1.0.apk');
        final info = UpdateInfo(
          currentVersion: '2.0.0',
          latestVersion: '2.1.0',
          apkUrl: '${server.origin}/download/app.apk',
          sha256Url: '${server.origin}/download/app.apk.sha256',
        );

        await expectLater(
          UpdateService.download(
            info,
            onProgress: (_) {},
            downloadDirOverride: directory,
          ),
          throwsA(
            isA<UpdateException>().having(
              (error) => error.message,
              'message',
              contains('checksum'),
            ),
          ),
        );
        expect(await target.exists(), isFalse);
      },
    );
  });
}
