import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:momo_box/application/nas_family_service.dart';
import 'package:momo_box/data/nas/nas_api_client.dart';
import 'package:momo_box/data/nas/nas_api_error.dart';
import 'package:momo_box/data/nas/nas_family_device_api.dart';

void main() {
  const request = {
    'id': 'application',
    'family_id': 'family',
    'applicant': {'id': 'candidate', 'email': 'a@example.com', 'nickname': '小明'},
    'status': 'pending',
    'created_at': '2026-12-01T08:00:00+08:00',
  };
  late NasFamilyService service;
  late http.Response response;
  late http.Request sent;
  http.Response json(Object value, [int status = 200]) => http.Response(
    jsonEncode(value), status, headers: {'content-type': 'application/json; charset=utf-8'},
  );

  setUp(() {
    final client = NasApiClient('https://nas.example', client: MockClient((message) async {
      sent = message;
      return response;
    }))..setAccessToken('access');
    addTearDown(client.close);
    service = NasFamilyService(NasFamilyDeviceApi(apiClient: client));
  });

  void expectRequest(String method, String path, [Map<String, String>? body]) {
    expect(sent.method, method);
    expect(sent.url.path, '/api/v1/families/$path');
    expect(sent.headers['Authorization'], 'Bearer access');
    expect(sent.body.isEmpty ? null : jsonDecode(sent.body), body);
  }

  test('邀请码只提交申请，个人状态查询允许明确的空记录', () async {
    response = json({'request': request});
    final application = await service.joinFamily('test-code');
    expectRequest('POST', 'join', {'code': 'test-code'});
    expect(application.status, 'pending');
    expect(application.applicant.nickname, '小明');
    expect(application.createdAt, DateTime.utc(2026, 12));
    response = json({'request': null});
    expect(await service.myJoinRequest(), isNull);
    expectRequest('GET', 'join-requests/me');
  });

  test('申请列表和审核结果使用申请 ID，处理成员时使用用户 ID', () async {
    response = json({'requests': [request]});
    final application = (await service.listJoinRequests()).single;
    expectRequest('GET', 'join-requests');
    for (final approve in [false, true]) {
      final status = approve ? 'approved' : 'rejected';
      response = json({'request': {
        ...request, 'status': status, 'reviewed_at': '2026-12-02T10:00:00Z',
        'reviewed_by': 'reviewer',
      }});
      final result = await service.reviewJoinRequest(application.id, approve: approve);
      expectRequest('POST', 'join-requests/review', {
        'request_id': 'application', 'decision': approve ? 'approve' : 'reject',
      });
      expect(result.status, status);
      expect(result.reviewedBy, 'reviewer');
      expect(result.reviewedAt, DateTime.utc(2026, 12, 2, 10));
    }
    response = http.Response('', 204);
    await service.changeMemberRole(application.applicant.id, 'admin');
    expectRequest('POST', 'members/role', {'user_id': 'candidate', 'role': 'admin'});
    await service.removeMember(application.applicant.id);
    expectRequest('POST', 'members/remove', {'user_id': 'candidate'});
  });

  test('未知状态、缺字段或异常列表不能被解释为无申请或已批准', () async {
    final invalid = throwsA(isA<NasApiError>().having(
      (error) => error.kind, 'kind', NasApiErrorKind.invalidResponse,
    ));
    for (final body in [
      {},
      {'request': {...request, 'status': 'accepted'}},
      {'request': {...request, 'applicant': null}},
      {'request': {...request, 'created_at': 'invalid'}},
    ]) {
      response = json(body);
      await expectLater(service.myJoinRequest(), invalid);
    }
    response = json({'request': null});
    await expectLater(service.joinFamily('test-code'), invalid);
    await expectLater(service.reviewJoinRequest('application', approve: true), invalid);
    response = json({'requests': [request, null]});
    await expectLater(service.listJoinRequests(), invalid);
  });

  test('邀请码错误按业务码展示，保留与接口缺失的区别', () async {
    for (final entry in {'INVALID': '无效', 'EXPIRED': '过期', 'EXHAUSTED': '用完'}.entries) {
      response = json({'error': {'code': 'FAMILY_INVITE_${entry.key}'}}, 404);
      await expectLater(service.joinFamily('test-code'), throwsA(
        isA<NasApiError>().having((error) => error.message, 'message', contains(entry.value)),
      ));
    }
  });
}
