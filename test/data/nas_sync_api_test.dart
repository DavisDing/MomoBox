import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:momo_box/data/nas/nas_api_error.dart';
import 'package:momo_box/data/nas/nas_sync_api.dart';

http.Response _versions({int schema = 1, int protocol = 1}) => http.Response(
      jsonEncode({'schema_version': schema, 'sync_protocol_version': protocol}),
      200,
    );

Matcher _error(NasApiErrorKind kind) => isA<NasApiError>().having(
      (error) => error.kind,
      'kind',
      kind,
    );

void main() {
  testWidgets('media deadline aborts a stalled response body after token renewal', (tester) async {
    final body = StreamController<List<int>>();
    final tokens = <String?>[];
    var aborted = false;
    final api = NasSyncApi(
      'https://nas.example', accessToken: 'expired',
      refreshHandler: () async {
        await Future<void>.delayed(const Duration(seconds: 5));
        return 'renewed';
      },
      client: MockClient.streaming((request, _) async {
        tokens.add(request.headers['Authorization']);
        if (tokens.length == 1) {
          return http.StreamedResponse(const Stream.empty(), 401);
        }
        final abort = (request as http.AbortableRequest).abortTrigger!;
        unawaited(abort.then((_) async {
          aborted = true;
          await body.close();
        }));
        return http.StreamedResponse(body.stream, 200);
      }),
    );
    addTearDown(api.close);
    final check = expectLater(
      api.processingRequest('/media/image', method: 'GET', timeout: const Duration(seconds: 20)),
      throwsA(_error(NasApiErrorKind.timeout)),
    );
    await tester.pump();
    await tester.pump(const Duration(seconds: 5));
    expect(tokens, ['Bearer expired', 'Bearer renewed']);
    await tester.pump(const Duration(seconds: 14));
    expect(aborted, isFalse);
    await tester.pump(const Duration(seconds: 1));
    await check;
    expect(aborted, isTrue);
  });

  testWidgets('expired media requests do not start a late GET after token refresh', (tester) async {
    final refresh = Completer<String?>();
    var requests = 0;
    final api = NasSyncApi(
      'https://nas.example', accessToken: 'expired',
      refreshHandler: () => refresh.future,
      client: MockClient((_) async {
        requests++;
        return http.Response('{}', 401);
      }),
    );
    addTearDown(api.close);
    final check = expectLater(
      api.processingRequest('/media/changes', method: 'GET', timeout: const Duration(seconds: 15)),
      throwsA(_error(NasApiErrorKind.timeout)),
    );
    await tester.pump();
    await tester.pump(const Duration(seconds: 15));
    await check;
    refresh.complete('late');
    await tester.pump();
    expect(requests, 1);
  });

  test('AI delta reaches the caller before the NAS sends the final result', () async {
    final stream = StreamController<List<int>>();
    final first = Completer<String>();
    final api = NasSyncApi(
      'https://nas.example/prefix',
      accessToken: 'token',
      client: MockClient.streaming((request, _) async {
        expect(request.url.path, '/prefix/api/v1/ai/analyze');
        expect(request.headers['Accept'], 'text/event-stream');
        expect(request.headers['Authorization'], 'Bearer token');
        expect(request.followRedirects, isFalse);
        return http.StreamedResponse(
          stream.stream, 200, headers: {'content-type': 'text/event-stream; charset=utf-8'},
        );
      }),
    );
    addTearDown(api.close);
    final result = api.streamAiAnalysis({'request_id': 'request'}, first.complete);
    final bytes = utf8.encode('data: {"delta":"你好"}\r\n\r\n');
    stream.add(bytes.sublist(0, 17));
    stream.add(bytes.sublist(17));
    expect(await first.future, '你好');
    stream.add(utf8.encode('data: {"result":{"content":"你好"}}\n\n'));
    unawaited(stream.close());
    expect(await result, {'content': '你好'});
  });

  for (final stale in [false, true]) {
    test('AI stream aborts without retry or final content, stale session=$stale', () async {
      var requests = 0;
      var current = true;
      final first = Completer<String>();
      final stream = StreamController<List<int>>();
      final api = NasSyncApi(
        'https://nas.example',
        accessToken: 'token',
        isSessionCurrent: () => current,
        client: MockClient.streaming((_, _) async {
          requests++;
          return http.StreamedResponse(
            stream.stream, 200, headers: {'content-type': 'text/event-stream'},
          );
        }),
      );
      addTearDown(api.close);
      final result = api.streamAiAnalysis({}, first.complete);
      final failure = expectLater(
        result,
        throwsA(stale
            ? _error(NasApiErrorKind.unauthorized)
            : isA<NasApiError>().having((error) => error.code, 'code', 'AI_STREAM_INTERRUPTED')),
      );
      stream.add(utf8.encode('data: {"delta":"先生成"}\n\n'));
      expect(await first.future, '先生成');
      if (stale) {
        current = false;
        stream.add(utf8.encode('data: {"result":{"content":"旧会话"}}\n\n'));
      }
      unawaited(stream.close());
      await failure;
      expect(requests, 1);
    });
  }

  test('AI stream request refreshes once on HTTP 401 and accepts complete JSON', () async {
    final tokens = <String?>[];
    final ids = <String>[];
    final api = NasSyncApi(
      'https://nas.example',
      accessToken: 'old',
      refreshHandler: () async => 'fresh',
      client: MockClient.streaming((request, body) async {
        tokens.add(request.headers['Authorization']);
        ids.add((jsonDecode(await body.bytesToString()) as Map)['request_id'] as String);
        return http.StreamedResponse(
          Stream.value(utf8.encode(tokens.length == 1 ? '{}' : '{"content":"完整回答"}')),
          tokens.length == 1 ? 401 : 200,
          headers: {'content-type': 'application/json'},
        );
      }),
    );
    addTearDown(api.close);
    final result = await api.streamAiAnalysis({'request_id': 'same'}, (_) => fail('Unexpected delta'));
    expect(result['content'], '完整回答');
    expect(ids, ['same', 'same']);
    expect(tokens, ['Bearer old', 'Bearer fresh']);
  });

  group('capabilities transport contract', () {
    for (final base in ['https://nas.example/proxy', 'https://nas.example/proxy/api/v1/']) {
      test('GET preserves configured API prefix: $base', () async {
        final requests = <http.Request>[];
        final api = NasSyncApi(
          base,
          accessToken: ' token ',
          client: MockClient((request) async {
            requests.add(request);
            return _versions(schema: 1, protocol: 2);
          }),
        );
        addTearDown(api.close);

        final versions = await api.capabilities();
        expect(versions.schemaVersion, 1);
        // Compatibility policy belongs to the engine, not this transport.
        expect(versions.syncProtocolVersion, 2);
        expect(requests, hasLength(1));
        expect(requests.single.method, 'GET');
        expect(requests.single.url.toString(), 'https://nas.example/proxy/api/v1/capabilities');
        expect(requests.single.headers['Authorization'], 'Bearer token');
        expect(requests.single.headers['Accept'], 'application/json');
        expect(requests.single.body, isEmpty);
      });
    }

    final malformed = <String, String>{
      'empty body': '',
      'invalid JSON': '{',
      'non-object': '[]',
      'null root': 'null',
      'missing schema': '{"sync_protocol_version":1}',
      'missing protocol': '{"schema_version":1}',
      'null version': '{"schema_version":null,"sync_protocol_version":1}',
      'string version': '{"schema_version":1,"sync_protocol_version":"1"}',
      'fractional version': '{"schema_version":1.5,"sync_protocol_version":1}',
      'boolean version': '{"schema_version":true,"sync_protocol_version":1}',
      'nested version': '{"schema_version":1,"sync_protocol_version":{"version":1}}',
    };
    for (final entry in malformed.entries) {
      test('malformed capabilities fail closed: ${entry.key}', () async {
        var requests = 0;
        final api = NasSyncApi(
          'https://nas.example',
          accessToken: 'token',
          client: MockClient((_) async {
            requests++;
            return http.Response(entry.value, 200);
          }),
        );
        addTearDown(api.close);
        await expectLater(api.capabilities(), throwsA(_error(NasApiErrorKind.invalidResponse)));
        expect(requests, 1);
      });
    }

    test('401 refresh retries GET once with the returned token', () async {
      final requests = <http.Request>[];
      var refreshes = 0;
      final api = NasSyncApi(
        'https://nas.example',
        accessToken: 'old',
        refreshHandler: () async {
          refreshes++;
          return 'fresh';
        },
        client: MockClient((request) async {
          requests.add(request);
          return requests.length == 1 ? http.Response('{}', 401) : _versions();
        }),
      );
      addTearDown(api.close);
      expect((await api.capabilities()).syncProtocolVersion, 1);
      expect(refreshes, 1);
      expect(requests, hasLength(2));
      expect(requests.map((request) => request.method), ['GET', 'GET']);
      expect(requests[1].url, requests[0].url);
      expect(requests[0].headers['Authorization'], 'Bearer old');
      expect(requests[1].headers['Authorization'], 'Bearer fresh');
    });

    test('a second 401 does not loop refresh', () async {
      var requests = 0;
      var refreshes = 0;
      final api = NasSyncApi(
        'https://nas.example',
        accessToken: 'old',
        refreshHandler: () async {
          refreshes++;
          return 'fresh';
        },
        client: MockClient((_) async {
          requests++;
          return http.Response('{}', 401);
        }),
      );
      addTearDown(api.close);
      await expectLater(api.capabilities(), throwsA(_error(NasApiErrorKind.unauthorized)));
      expect(requests, 2);
      expect(refreshes, 1);
    });
  });

  group('capabilities session boundary', () {
    test('invalid session prevents network and refresh', () async {
      var requests = 0;
      var refreshes = 0;
      final api = NasSyncApi(
        'https://nas.example',
        accessToken: 'cached',
        isSessionCurrent: () => false,
        refreshHandler: () async {
          refreshes++;
          return 'fresh';
        },
        client: MockClient((_) async {
          requests++;
          return _versions();
        }),
      );
      addTearDown(api.close);
      await expectLater(api.capabilities(), throwsA(_error(NasApiErrorKind.unauthorized)));
      expect(requests, 0);
      expect(refreshes, 0);
    });

    for (final change in ['session', 'clear token', 'close', 'provider']) {
      test('$change while awaiting a successful response rejects it', () async {
        var current = true;
        String? token = 'current';
        final entered = Completer<void>();
        final release = Completer<http.Response>();
        var requests = 0;
        final api = NasSyncApi(
          'https://nas.example',
          accessToken: 'cached',
          accessTokenProvider: change == 'provider' ? () => token : null,
          isSessionCurrent: () => current,
          client: MockClient((_) async {
            requests++;
            entered.complete();
            return release.future;
          }),
        );
        addTearDown(api.close);
        final assertion = expectLater(
          api.capabilities(),
          throwsA(_error(NasApiErrorKind.unauthorized)),
        );
        await entered.future;
        if (change == 'session') current = false;
        if (change == 'clear token') api.setAccessToken(null);
        if (change == 'close') api.close();
        if (change == 'provider') token = null;
        release.complete(_versions());
        await assertion;
        await expectLater(api.capabilities(), throwsA(_error(NasApiErrorKind.unauthorized)));
        expect(requests, 1);
      });
    }

    for (final change in ['session', 'clear token', 'close', 'provider']) {
      test('$change during refresh cannot restore a token or send a retry', () async {
        var current = true;
        String? token = 'current';
        final entered = Completer<void>();
        final release = Completer<String?>();
        var requests = 0;
        final api = NasSyncApi(
          'https://nas.example',
          accessToken: 'cached',
          accessTokenProvider: change == 'provider' ? () => token : null,
          isSessionCurrent: () => current,
          refreshHandler: () {
            entered.complete();
            return release.future;
          },
          client: MockClient((_) async {
            requests++;
            return http.Response('{}', 401);
          }),
        );
        addTearDown(api.close);
        final assertion = expectLater(
          api.capabilities(),
          throwsA(_error(NasApiErrorKind.unauthorized)),
        );
        await entered.future;
        if (change == 'session') current = false;
        if (change == 'clear token') api.setAccessToken(null);
        if (change == 'close') api.close();
        if (change == 'provider') token = null;
        release.complete('late-refresh-token');
        await assertion;
        await expectLater(api.capabilities(), throwsA(_error(NasApiErrorKind.unauthorized)));
        expect(requests, 1);
      });
    }

    test('a replacement token does not make an old response current again', () async {
      final entered = Completer<void>();
      final release = Completer<http.Response>();
      final requests = <http.Request>[];
      final api = NasSyncApi(
        'https://nas.example',
        accessToken: 'old-account',
        client: MockClient((request) async {
          requests.add(request);
          if (requests.length == 1) {
            entered.complete();
            return release.future;
          }
          return _versions();
        }),
      );
      addTearDown(api.close);
      final assertion = expectLater(
        api.capabilities(),
        throwsA(_error(NasApiErrorKind.unauthorized)),
      );
      await entered.future;
      api.setAccessToken(null);
      api.setAccessToken('new-account');
      release.complete(_versions());
      await assertion;
      expect((await api.capabilities()).schemaVersion, 1);
      expect(requests, hasLength(2));
      expect(requests.last.headers['Authorization'], 'Bearer new-account');
    });

    test('null provider never falls back to a cached token', () async {
      var requests = 0;
      final api = NasSyncApi(
        'https://nas.example',
        accessToken: 'cached',
        accessTokenProvider: () => null,
        client: MockClient((_) async {
          requests++;
          return _versions();
        }),
      );
      addTearDown(api.close);
      await expectLater(api.capabilities(), throwsA(_error(NasApiErrorKind.unauthorized)));
      expect(requests, 0);
    });
  });
}
