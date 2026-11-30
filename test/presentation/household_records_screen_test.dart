import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:momo_box/application/ai_fallback_executor.dart';
import 'package:momo_box/application/household_ai_service.dart';
import 'package:momo_box/data/nas/nas_sync_api.dart';
import 'package:momo_box/presentation/screens/household_records_screen.dart';

void main() {
  testWidgets('从家庭资料回答维修问题，确认发送后可点回真实记录', (tester) async {
    const id = '882a8771-27b9-46cb-9a10-aa038e5ec497';
    final calls = <http.Request>[];
    final api = NasSyncApi(
      'http://nas.example',
      accessToken: 'test-only',
      client: MockClient((request) async {
        calls.add(request);
        final Object data = switch (request.url.path) {
          '/api/v1/household/records' => {
            'records': [
              {
                'id': id,
                'kind': 'repair',
                'title': '水管维修',
                'body': '更换了漏水接头',
                'provider': '李师傅',
                'cost_minor': 17000,
                'currency': 'CNY',
              },
            ],
          },
          '/api/v1/capabilities' => {'backend_ai': true},
          '/api/v1/ai/analyze' => {
            'content': '李师傅修了水管，费用为 170 元。[1]',
            'model': 'test-model',
            'protocol': 'chat',
            'elapsed_ms': 1,
          },
          _ => throw StateError('Unexpected NAS request: ${request.url.path}'),
        };
        return http.Response(
          jsonEncode(data),
          200,
          headers: {'content-type': 'application/json; charset=utf-8'},
        );
      }),
    );
    addTearDown(api.close);
    final service = HouseholdAiService(
      api,
      AiFallbackExecutor(backendResolver: () async => api),
    );
    await tester.pumpWidget(MaterialApp(home: HouseholdRecordsScreen(service)));
    await tester.pumpAndSettle();

    await tester.enterText(find.byType(TextFormField), '上次是谁修的水管？');
    await tester.tap(find.text('问 AI'));
    await tester.pump();
    // The loading indicator keeps animating until the consent dialog closes.
    await tester.pump(const Duration(milliseconds: 350));
    expect(find.text('使用 AI 回答资料问题'), findsOneWidget);
    expect(calls.where((call) => call.method == 'POST'), isEmpty);

    await tester.tap(find.text('发送并回答'));
    await tester.pumpAndSettle();
    final analysis = calls.singleWhere((call) => call.method == 'POST');
    expect(analysis.body, contains('李师傅'));
    expect(find.text('李师傅修了水管，费用为 170 元。[1]'), findsOneWidget);

    await tester.tap(find.text('[1] 水管维修'));
    await tester.pumpAndSettle();
    expect(calls.last.url.queryParameters['id'], id);
    expect(find.text('更换了漏水接头'), findsOneWidget);
    expect(find.text('费用  CNY 170.00'), findsOneWidget);
  });
}
