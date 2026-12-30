import 'dart:async';
import 'dart:convert';

import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:momo_box/application/ai_assistant_service.dart';
import 'package:momo_box/application/ai_conversation_store.dart';
import 'package:momo_box/application/nas_connection_service.dart';
import 'package:momo_box/application/settings_service.dart';
import 'package:momo_box/core/database/app_database.dart';
import 'package:momo_box/data/nas/nas_api_client.dart';
import 'package:momo_box/domain/models/nas_models.dart';
import 'package:momo_box/presentation/controllers/nas_account_controller.dart';
import 'package:momo_box/presentation/controllers/nas_setup_controller.dart';
import 'package:momo_box/presentation/controllers/providers.dart';
import 'package:momo_box/presentation/screens/assistant_screen.dart';
import 'package:momo_box/presentation/screens/home_assistant_settings_screen.dart';
import 'package:momo_box/presentation/screens/nas_settings_screen.dart';
import 'package:momo_box/presentation/screens/settings_screen.dart';
import 'package:momo_box/services/nas_credentials_service.dart';
import 'package:momo_box/services/local_network_permission_service.dart';

import '../support/memory_settings_repository.dart';

http.Response _json(Map<String, Object?> body, [int status = 200]) =>
    http.Response(
      jsonEncode(body),
      status,
      headers: {'content-type': 'application/json; charset=utf-8'},
    );

http.Response _apiError(int status, String code, String message) =>
    _json({'error': {'code': code, 'message': message}}, status);

http.Response _missingFamily() =>
    _apiError(404, 'NOT_FOUND', 'current family was not found');

http.Response _auth(String token) => _json({
  'user': {'id': 'user', 'email': 'user@example.com', 'nickname': '家人'},
  'access_token': token,
  'refresh_token': 'refresh-$token',
  'expires_in': 900,
});

http.Response _family([String role = 'owner']) => _json({
  'family': {
    'id': 'family',
    'name': '家庭',
    'created_at': '2026-11-11T00:00:00Z',
  },
  'membership': {'family_id': 'family', 'user_id': 'user', 'role': role},
});

Map<String, Object?> _application(String status, {String userId = 'user'}) => {
  'id': 'application',
  'family_id': 'family',
  'applicant': {'id': userId, 'email': '$userId@example.com', 'nickname': '申请人'},
  'status': status,
  'created_at': '2026-12-20T00:00:00Z',
  if (status != 'pending') ...{
    'reviewed_at': '2026-12-21T00:00:00Z',
    'reviewed_by': 'reviewer',
  },
};

http.Response _boundDeviceList() => _json({
  'devices': [
    {'id': 'test-phone', 'device_name': '测试手机', 'platform': 'ios',
     'is_current': true, 'created_at': '2026-11-11T00:00:00Z'},
  ],
});

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => FlutterSecureStorage.setMockInitialValues({}));

  for (final proxy404 in [false, true]) {
    test('family route 404 is visible and does not initialize: proxy=$proxy404', () async {
      final requests = <String>[];
      var routeFixed = false;
      final fixture = _Fixture((request) async {
        requests.add('${request.method} ${request.url.path}');
        return switch (request.url.path) {
          '/api/v1/auth/login' => _auth('access'),
          '/api/v1/families/join-requests/me' => _json({'request': null}),
          '/api/v1/families/current' => routeFixed
              ? _missingFamily()
              : proxy404
                  ? http.Response('<html>Not found</html>', 404)
                  : _apiError(404, 'NOT_FOUND', 'route not found'),
          '/api/v1/families/initialize' =>
            _apiError(403, 'FORBIDDEN', 'family already initialized; invite required'),
          _ => throw StateError('unexpected request: ${request.url.path}'),
        };
      });
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      final setup = _setupController(fixture, db);
      addTearDown(fixture.close);
      addTearDown(db.close);
      addTearDown(setup.dispose);

      await fixture.login();
      expect(fixture.account.state.isAuthenticated, isTrue);
      expect(fixture.account.state.family.status, NasFamilyStatus.error);
      await setup.prepare();
      expect(setup.state.status, NasSetupStatus.failed);
      expect(setup.state.message, contains('HTTP 404'));
      expect(requests, [
        'POST /api/v1/auth/login',
        'GET /api/v1/families/current',
        'GET /api/v1/families/current',
      ]);

      routeFixed = true;
      requests.clear();
      await setup.prepare();
      expect(setup.state.status, NasSetupStatus.inviteRequired);
      expect(setup.state.message, contains('邀请码'));
      expect(requests, [
        'GET /api/v1/families/current',
        'GET /api/v1/families/join-requests/me',
        'POST /api/v1/families/initialize',
      ]);
    });
  }

  test('initialization endpoint 404 is not an invite requirement', () async {
    final fixture = _Fixture((request) async {
      return switch (request.url.path) {
        '/api/v1/auth/login' => _auth('access'),
        '/api/v1/families/current' => _missingFamily(),
        '/api/v1/families/join-requests/me' => _json({'request': null}),
        '/api/v1/families/initialize' => _apiError(404, 'NOT_FOUND', 'route not found'),
        _ => throw StateError('unexpected request: ${request.url.path}'),
      };
    });
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    final setup = _setupController(fixture, db);
    addTearDown(fixture.close);
    addTearDown(db.close);
    addTearDown(setup.dispose);

    await fixture.login();
    expect(fixture.account.state.family.status, NasFamilyStatus.missing);
    await setup.prepare();
    expect(setup.state.status, NasSetupStatus.failed);
    expect(setup.state.message, contains('HTTP 404'));
  });

  testWidgets('Android17主动连接申请权限时禁用重复点击，拒绝后公网NAS仍可连接', (tester) async {
    final response = Completer<String>();
    final methods = <String>[];
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(LocalNetworkPermissionService.channel, (
      call,
    ) async {
      methods.add(call.method);
      return call.method == 'request' ? response.future : 'denied';
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(
        LocalNetworkPermissionService.channel,
        null,
      ),
    );
    var healthRequests = 0;
    final fixture = _Fixture(
      (_) async => _json({}, 404),
      health: (_) async {
        healthRequests++;
        return _json({'status': 'ok', 'database': 'ok'});
      },
    );
    await tester.binding.setSurfaceSize(const Size(430, 1000));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          settingsRepositoryProvider.overrideWithValue(
            fixture.settingsRepository,
          ),
          nasConnectionServiceProvider.overrideWithValue(fixture.connection),
          nasAccountProvider.overrideWith((ref) => fixture.account),
        ],
        child: const MaterialApp(home: NasSettingsScreen()),
      ),
    );
    await tester.pumpAndSettle();
    final initialRequests = healthRequests;
    expect(methods, isEmpty, reason: '被动恢复连接不能弹系统授权框');
    final connect = find.text('测试并保存 NAS 连接');
    await tester.ensureVisible(connect);
    await tester.pumpAndSettle();
    await tester.tap(connect);
    await tester.pump();
    await tester.pump();
    expect(methods, ['request']);
    expect(healthRequests, initialRequests);
    final busy = find.widgetWithText(FilledButton, '检测中…');
    expect(tester.widget<FilledButton>(busy).onPressed, isNull);
    await tester.tap(busy);
    response.complete('denied');
    await tester.pumpAndSettle();
    expect(methods, ['request']);
    expect(healthRequests, initialRequests + 1);
    final container = ProviderScope.containerOf(
      tester.element(find.byType(NasSettingsScreen)),
    );
    expect(container.read(nasConnectionProvider).isConnected, isTrue);
    expect(find.text('测试并保存 NAS 连接'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
    await fixture.close(disposeAccount: false);
  });

  test('待审和拒绝均不初始化家庭，拒绝后可重新申请', () async {
    var status = 'pending';
    var submissions = 0;
    final paths = <String>[];
    final fixture = _Fixture((request) async {
      final path = request.url.path;
      paths.add(path);
      if (path.endsWith('/auth/register')) {
        expect(jsonDecode(request.body)['invite_code'], 'register-code');
        return _auth('applicant');
      }
      if (path.endsWith('/families/current')) return _missingFamily();
      if (path.endsWith('/families/join-requests/me')) {
        return _json({'request': _application(status)});
      }
      if (path.endsWith('/families/join')) {
        submissions++;
        expect(jsonDecode(request.body), {'code': 'second-code'});
        return _json({'request': {..._application('pending'), 'id': 'second'}});
      }
      throw StateError('unexpected request: $path');
    });
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    final setup = _setupController(fixture, db);
    addTearDown(fixture.close);
    addTearDown(db.close);
    addTearDown(setup.dispose);
    await fixture.account.register(const NasRegisterRequest(
      email: 'user@example.com', password: 'valid-password',
      nickname: '申请人', inviteCode: 'register-code',
    ));
    await setup.prepare();
    expect(setup.state.status, NasSetupStatus.joinPending);
    await fixture.account.joinFamily('second-code');
    expect(submissions, 0);
    status = 'rejected';
    await fixture.account.refreshJoinStatus();
    await setup.prepare();
    expect(setup.state.status, NasSetupStatus.joinRejected);
    expect(fixture.account.state.family.hasFamily, isFalse);
    await fixture.account.joinFamily('second-code');
    expect(submissions, 1);
    expect(fixture.account.state.family.joinRequest?.id, 'second');
    expect(fixture.account.state.family.status, NasFamilyStatus.joinPending);
    expect(paths, isNot(contains('/api/v1/families/initialize')));
    expect(paths, isNot(contains('/api/v1/devices')));
  });

  for (final userId in [null, 'someone-else']) {
    test('家庭归属缺失或错配时禁止访问成员和设备 userId=$userId', () async {
      final paths = <String>[];
      final fixture = _Fixture((request) async {
        final path = request.url.path;
        paths.add(path);
        if (path.endsWith('/auth/login')) return _auth('access');
        if (path.endsWith('/families/current')) {
          return _json({
            'family': {'id': 'family', 'name': '家庭', 'created_at': '2026-11-11T00:00:00Z'},
            'membership': {
              'family_id': 'family', 'role': 'owner', if (userId != null) 'user_id': userId,
            },
          });
        }
        throw StateError('unexpected request: $path');
      });
      addTearDown(fixture.close);
      await fixture.login();
      expect(fixture.account.state.family.status, NasFamilyStatus.error);
      expect(fixture.account.state.hasBoundDevice, isFalse);
      expect(paths, ['/api/v1/auth/login', '/api/v1/families/current']);
    });
  }

  test('批准后旧令牌失效，自动续签一次再开放当前家庭', () async {
    var approved = false;
    var refreshes = 0;
    final fixture = _Fixture((request) async {
      final path = request.url.path;
      if (path.endsWith('/auth/login')) return _auth('pending');
      if (path.endsWith('/auth/refresh')) {
        refreshes++;
        expect(jsonDecode(request.body), {'refresh_token': 'refresh-pending'});
        return _auth('approved');
      }
      if (path.endsWith('/families/current') && !approved) return _missingFamily();
      if (path.endsWith('/families/join-requests/me')) {
        if (approved && request.headers['Authorization'] == 'Bearer pending') {
          return _apiError(401, 'AUTH_INVALID_TOKEN', 'scope changed');
        }
        return _json({'request': _application(approved ? 'approved' : 'pending')});
      }
      expect(request.headers['Authorization'], 'Bearer approved');
      if (path.endsWith('/families/current')) return _family('member');
      if (path.endsWith('/families/members')) return _json({'members': []});
      if (path.endsWith('/devices')) return _json({'devices': []});
      throw StateError('unexpected request: $path');
    });
    addTearDown(fixture.close);
    await fixture.login();
    expect(fixture.account.state.family.status, NasFamilyStatus.joinPending);
    approved = true;
    await fixture.account.refreshJoinStatus();
    expect(refreshes, 1);
    expect(fixture.account.state.family.hasFamily, isTrue);
    expect(fixture.account.state.family.canManage, isFalse);
    expect(fixture.account.state.devices.status, NasDeviceStatus.needsRegistration);
  });

  test('前台复核保留未变的会话，降权时清除待审信息，移除后关闭访问', () async {
    var role = 'admin';
    final fixture = _Fixture((request) async {
      final path = request.url.path;
      if (path.endsWith('/auth/login')) return _auth('manager');
      if (path.endsWith('/families/current')) {
        if (role == 'removed') return _apiError(401, 'AUTH_INVALID_TOKEN', 'removed');
        return _family(role);
      }
      if (path.endsWith('/auth/refresh')) {
        return _apiError(401, 'AUTH_REFRESH_REVOKED', 'revoked');
      }
      if (path.endsWith('/families/members')) return _json({'members': []});
      if (path.endsWith('/families/join-requests')) {
        return _json({'requests': [_application('pending', userId: 'new')]});
      }
      if (path.endsWith('/devices')) return _boundDeviceList();
      throw StateError('unexpected request: $path');
    });
    addTearDown(fixture.close);
    await fixture.login();
    final account = fixture.account;
    await account.refreshFamilyManagement();
    expect(account.state.family.joinRequests, hasLength(1));
    final original = account.state;
    await account.recheckMembership();
    expect(account.state, same(original));
    role = 'member';
    await account.recheckMembership();
    expect(account.state.family.canManage, isFalse);
    expect(account.state.family.joinRequests, isEmpty);
    expect(account.state.hasBoundDevice, isTrue);
    expect(await account.reviewJoinRequest('application', approve: true), isFalse);
    role = 'removed';
    await account.recheckMembership();
    expect(account.state.isAuthenticated, isFalse);
    expect(account.state.hasBoundDevice, isFalse);
    expect(account.state.family.hasFamily, isFalse);
  });

  for (final role in ['owner', 'admin', 'member']) {
    testWidgets('家庭管理按当前角色展示和提交复核操作 $role', (tester) async {
      var requestsRead = 0;
      var reviews = 0;
      final fixture = _Fixture((request) async {
        final path = request.url.path;
        if (path.endsWith('/auth/login')) return _auth('access');
        if (path.endsWith('/families/current')) return _family(role);
        if (path.endsWith('/families/members')) {
          return _json({'members': [
            for (final target in ['owner', 'admin', 'member'])
              {'id': target, 'nickname': target, 'email': '$target@example.com',
               'role': target, 'joined_at': '2026-12-10T00:00:00Z'},
          ]});
        }
        if (path.endsWith('/devices')) return _boundDeviceList();
        if (path.endsWith('/families/join-requests')) {
          requestsRead++;
          return _json({'requests': [
            if (reviews == 0) _application('pending', userId: 'new'),
          ]});
        }
        if (path.endsWith('/families/join-requests/review')) {
          reviews++;
          expect(jsonDecode(request.body), {
            'request_id': 'application', 'decision': 'approve',
          });
          return _json({'request': _application('approved', userId: 'new')});
        }
        throw StateError('unexpected request: $path');
      }, health: (_) async => _json({'status': 'ok', 'database': 'ok'}));
      await fixture.login();
      await tester.binding.setSurfaceSize(const Size(430, 1800));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(ProviderScope(overrides: [
        settingsRepositoryProvider.overrideWithValue(fixture.settingsRepository),
        nasConnectionServiceProvider.overrideWithValue(fixture.connection),
        nasAccountProvider.overrideWith((ref) => fixture.account),
      ], child: const MaterialApp(home: NasSettingsScreen())));
      await tester.pumpAndSettle();
      final manager = role != 'member';
      expect(requestsRead, manager ? 1 : 0);
      expect(find.text('生成邀请码'), manager ? findsOneWidget : findsNothing);
      expect(find.text('批准加入'), manager ? findsOneWidget : findsNothing);
      expect(find.text('拒绝申请'), manager ? findsOneWidget : findsNothing);
      expect(find.byTooltip('管理成员 owner@example.com'), findsNothing);
      expect(find.byTooltip('管理成员 admin@example.com'), role == 'owner' ? findsOneWidget : findsNothing);
      expect(find.byTooltip('管理成员 member@example.com'), manager ? findsOneWidget : findsNothing);
      if (manager) {
        await tester.tap(find.byTooltip('管理成员 member@example.com'));
        await tester.pumpAndSettle();
        expect(find.text('设为管理员'), role == 'owner' ? findsOneWidget : findsNothing);
        await tester.tap(find.text('移出家庭'));
        await tester.pumpAndSettle();
        expect(find.text('确认移出家庭'), findsOneWidget);
        await tester.tap(find.text('取消'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('批准加入'));
        await tester.pumpAndSettle();
        expect(reviews, 0);
        await tester.tap(find.text('确认批准加入'));
        await tester.pumpAndSettle();
        expect(reviews, 1);
        expect(find.text('new@example.com'), findsNothing);
        expect(find.text('批准加入'), findsNothing);
      }
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      await fixture.close(disposeAccount: false);
    });
  }

  for (final join in [false, true]) {
    for (final refreshFails in [false, true]) {
      test(
        '${join ? 'join' : 'create'} refreshes family scope before members, devices and HA; refresh failure=$refreshFails remains blocked',
        () async {
          var familyCreated = false;
          String? registeredId;
          var refreshCalls = 0;
          var haCalls = 0;
          var familyCalls = 0;
          final refreshEntered = Completer<void>();
          final refreshResult = Completer<http.Response>();
          final fixture = _Fixture((request) async {
            final path = request.url.path;
            if (path.endsWith('/auth/login')) return _auth('without-family');
            if (path.endsWith('/families/current')) {
              if (!familyCreated) return _missingFamily();
              expect(request.headers['Authorization'], 'Bearer with-family');
              return _family(join ? 'member' : 'owner');
            }
            if (path.endsWith('/families/join-requests/me')) {
              return _json({'request': familyCreated ? _application('approved') : null});
            }
            if (path.endsWith('/families/join')) {
              familyCalls++;
              expect(jsonDecode(request.body), {'code': 'invite-code'});
              return _json({'request': _application('pending')});
            }
            if (path.endsWith('/families')) {
              familyCalls++;
              familyCreated = true;
              return _family();
            }
            if (path.endsWith('/auth/refresh')) {
              refreshCalls++;
              if (registeredId != null) {
                expect((jsonDecode(request.body) as Map<String, dynamic>)['device_id'], registeredId);
                return _auth('with-device');
              }
              refreshEntered.complete();
              return refreshResult.future;
            }
            expect(request.headers['Authorization'], path.endsWith('/home-assistant/integrations')
                ? 'Bearer with-device' : 'Bearer with-family');
            if (path.endsWith('/devices') && request.method == 'POST') {
              final body = jsonDecode(request.body) as Map<String, dynamic>;
              registeredId = body['device_id'] as String;
              return _json({...body, 'id': registeredId, 'created_at': '2026-11-11T00:00:00Z'}, 201);
            }
            if (path.endsWith('/families/members')) {
              return _json({'members': []});
            }
            if (path.endsWith('/devices')) return _json({'devices': []});
            if (path.endsWith('/home-assistant/integrations')) {
              haCalls++;
              return _json({'integrations': []});
            }
            return _json({}, 404);
          });
          addTearDown(fixture.close);
          await fixture.login();
          final missing = fixture.account.createHomeAssistantRepository();
          addTearDown(missing.close);
          expect(await missing.restoreCredentials(), isFalse);
          if (join) {
            await fixture.account.joinFamily('invite-code');
            expect(fixture.account.state.family.status, NasFamilyStatus.joinPending);
            expect(refreshCalls, 0);
            expect(fixture.account.state.family.hasFamily, isFalse);
            familyCreated = true;
          }
          final operation = join
              ? fixture.account.refreshJoinStatus()
              : fixture.account.createFamily('家庭');
          await refreshEntered.future;
          expect(fixture.account.state.family.hasFamily, isFalse);
          final pending = fixture.account.createHomeAssistantRepository();
          addTearDown(pending.close);
          expect(await pending.restoreCredentials(), isFalse);
          // Exercise both a successful refresh and an unavailable NAS after the
          // family was actually saved; no protected request uses the old scope.
          refreshResult.complete(
            refreshFails ? _json({}, 503) : _auth('with-family'),
          );
          await operation;
          expect(refreshCalls, 1);
          expect(familyCalls, 1);
          final repository = fixture.account.createHomeAssistantRepository();
          addTearDown(repository.close);
          expect(await repository.restoreCredentials(), isFalse,
              reason: '家庭身份刷新后，仍需等待本机设备绑定');
          expect(haCalls, 0);
          expect(fixture.account.state.family.hasFamily, !refreshFails);
          if (refreshFails) {
            expect(fixture.account.state.errorMessage, isNotNull);
          } else {
            await fixture.account.prepareCurrentDevice();
            expect(refreshCalls, 2);
            expect(fixture.account.state.hasBoundDevice, isTrue);
            expect(await repository.restoreCredentials(), isFalse);
            final bound = fixture.account.createHomeAssistantRepository();
            addTearDown(bound.close);
            expect(await bound.restoreCredentials(), isTrue);
            expect(await bound.listIntegrations(), isEmpty);
            expect(haCalls, 1);
          }
        },
      );
    }
  }

  for (final (role, fromSettings) in [
    (null, false),
    (null, true),
    ('member', false),
    ('admin', false),
    ('owner', false),
  ]) {
    testWidgets(
      'HA setup guides family prerequisites and restricts management: $role, from settings: $fromSettings',
      (tester) async {
        var haCalls = 0;
        final fixture = _Fixture((request) async {
          final path = request.url.path;
          if (path.endsWith('/auth/login')) return _auth('access');
          if (path.endsWith('/families/join-requests/me')) return _json({'request': null});
          if (path.endsWith('/families/current')) {
            return role == null ? _missingFamily() : _family(role);
          }
          if (path.endsWith('/families/members')) return _json({'members': []});
          if (path.endsWith('/devices')) return _boundDeviceList();
          if (path.endsWith('/home-assistant/integrations')) {
            haCalls++;
            return _json({'integrations': []});
          }
          return _json({}, 404);
        });
        await fixture.login();
        await tester.binding.setSurfaceSize(const Size(390, 844));
        addTearDown(() => tester.binding.setSurfaceSize(null));
        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              settingsRepositoryProvider.overrideWithValue(
                fixture.settingsRepository,
              ),
              nasConnectionServiceProvider.overrideWithValue(
                fixture.connection,
              ),
              nasAccountProvider.overrideWith((ref) => fixture.account),
            ],
            child: MaterialApp(
              home: fromSettings
                  ? const SettingsScreen()
                  : const HomeAssistantSettingsScreen(),
            ),
          ),
        );
        await tester.pumpAndSettle();
        if (fromSettings) {
          await tester.tap(find.text('连接与服务'));
          await tester.pumpAndSettle();
          await tester.tap(find.text('Home Assistant 连接配置'));
          await tester.pumpAndSettle();
        }
        final save = tester.widget<FilledButton>(
          find.widgetWithText(FilledButton, '保存配置'),
        );
        final probe = tester.widget<OutlinedButton>(
          find.byKey(const ValueKey('ha-test-connection')),
        );
        final mayManage = role == 'owner' || role == 'admin';
        expect(save.onPressed != null, mayManage);
        expect(probe.onPressed != null, mayManage);
        if (role == null) {
          expect(haCalls, 0);
          expect(find.textContaining('创建或加入家庭'), findsWidgets);
          await tester.ensureVisible(find.text('前往 NAS 与家庭设置'));
          await tester.tap(find.text('前往 NAS 与家庭设置'));
          await tester.pumpAndSettle();
          expect(find.byType(NasSettingsScreen), findsOneWidget);
          await tester.tap(find.byType(BackButton));
          await tester.pumpAndSettle();
          if (fromSettings) {
            expect(find.byType(SettingsCategoryScreen), findsOneWidget);
            expect(find.byType(HomeAssistantSettingsScreen), findsNothing);
          } else {
            expect(find.byType(HomeAssistantSettingsScreen), findsOneWidget);
          }
        } else if (role == 'member') {
          expect(find.textContaining('仅家庭创建者或管理员'), findsOneWidget);
        } else {
          // The health provider may rebuild the HA controller once.
          expect(haCalls, greaterThanOrEqualTo(1));
          expect(find.text('前往 NAS 与家庭设置'), findsNothing);
        }
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        await fixture.close(disposeAccount: false);
      },
    );
  }
  test('前台重连不能打断退出所有设备，限流提示保留等待秒数', () async {
    final entered = Completer<void>();
    final release = Completer<http.Response>();
    final fixture = _Fixture((request) async {
      final path = request.url.path;
      if (path.endsWith('/auth/login')) return _auth('owner-session');
      if (path.endsWith('/families/current')) return _missingFamily();
      if (path.endsWith('/families/join-requests/me')) return _json({'request': null});
      if (path.endsWith('/auth/logout-all')) {
        entered.complete();
        return release.future;
      }
      return _json({}, 404);
    });
    addTearDown(fixture.close);
    await fixture.login();
    final logout = fixture.account.logout(allDevices: true);
    await entered.future;
    await fixture.account.restore();
    release.complete(http.Response('', 429, headers: {'retry-after': '38'}));
    await logout;
    expect(fixture.account.state.status, NasAccountStatus.signedOut);
    expect(fixture.account.state.errorMessage, contains('38 秒'));
    expect(fixture.account.state.errorMessage, contains('未能确认 NAS 已注销所有设备'));
  });

  testWidgets('退出所有设备须确认，远程失败仍退出本机并提示', (tester) async {
    final calls = <http.Request>[];
    final fixture = _Fixture((request) async {
      final path = request.url.path;
      if (path.endsWith('/auth/login')) return _auth('owner-session');
      if (path.endsWith('/families/current')) return _missingFamily();
      if (path.endsWith('/families/join-requests/me')) return _json({'request': null});
      if (path.endsWith('/auth/logout-all')) {
        calls.add(request);
        return _json({}, 503);
      }
      return _json({}, 404);
    }, health: (_) async => _json({'status': 'ok', 'database': 'ok'}));
    await fixture.login();
    await tester.binding.setSurfaceSize(const Size(390, 980));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(ProviderScope(overrides: [
      settingsRepositoryProvider.overrideWithValue(fixture.settingsRepository),
      nasConnectionServiceProvider.overrideWithValue(fixture.connection),
      nasAccountProvider.overrideWith((ref) => fixture.account),
    ], child: const MaterialApp(home: NasSettingsScreen())));
    await tester.pumpAndSettle();
    final button = find.text('退出所有设备');
    await tester.ensureVisible(button);
    await tester.pumpAndSettle();
    await tester.tap(button);
    await tester.pumpAndSettle();
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(calls, isEmpty);
    expect(fixture.account.state.isAuthenticated, isTrue);
    await tester.tap(button);
    await tester.pumpAndSettle();
    await tester.tap(find.text('确认退出'));
    await tester.pumpAndSettle();
    expect(jsonDecode(calls.single.body), {'confirm': true});
    expect(fixture.account.state.isAuthenticated, isFalse);
    expect(find.textContaining('未能确认 NAS 已注销所有设备'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
    await fixture.close(disposeAccount: false);
  });

  testWidgets('HA 首次配置先测试，测试中禁止重复请求，改动令牌清除结果', (tester) async {
    final gate = Completer<void>();
    final posts = <http.Request>[];
    final fixture = _Fixture((request) async {
      final path = request.url.path;
      if (path.endsWith('/auth/login')) return _auth('owner-session');
      if (path.endsWith('/families/current')) return _family();
      if (path.endsWith('/families/members')) return _json({'members': []});
      if (path.endsWith('/devices')) return _boundDeviceList();
      if (path.contains('/home-assistant/') && request.method != 'GET') {
        posts.add(request);
      }
      if (path.endsWith('/integrations')) return _json({'integrations': []});
      if (path.endsWith('/connection-test')) {
        await gate.future;
        return _json({'connected': true, 'checked_at': '2026-12-29T01:00:00Z'});
      }
      return _json({}, 404);
    });
    await fixture.login();
    await tester.binding.setSurfaceSize(const Size(390, 844));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(ProviderScope(overrides: [
      settingsRepositoryProvider.overrideWithValue(fixture.settingsRepository),
      nasConnectionServiceProvider.overrideWithValue(fixture.connection),
      nasAccountProvider.overrideWith((ref) => fixture.account),
    ], child: const MaterialApp(home: HomeAssistantSettingsScreen())));
    await tester.pumpAndSettle();
    final fields = find.descendant(
      of: find.byKey(const ValueKey('ha-connection-form')),
      matching: find.byType(TextFormField),
    );
    await tester.enterText(fields.at(0), '');
    await tester.enterText(fields.at(1), 'http://ha.local:8123');
    await tester.enterText(fields.at(2), 'temporary-ha-token');
    final testButton = find.byKey(const ValueKey('ha-test-connection'));
    await tester.ensureVisible(testButton);
    await tester.pumpAndSettle();
    await tester.tap(testButton);
    await tester.pump();
    expect(find.text('测试中'), findsOneWidget);
    expect(tester.widget<OutlinedButton>(testButton).onPressed, isNull);
    final save = find.byKey(const ValueKey('ha-save-connection'));
    expect(tester.widget<FilledButton>(save).onPressed, isNull);
    gate.complete();
    await tester.pumpAndSettle();
    expect(posts.single.url.path, '/api/v1/home-assistant/connection-test');
    expect(jsonDecode(posts.single.body), {
      'base_url': 'http://ha.local:8123', 'access_token': 'temporary-ha-token',
    });
    expect(find.text('连接成功，当前输入尚未保存。'), findsOneWidget);
    expect(tester.widget<FilledButton>(save).onPressed, isNotNull);
    final scope = ProviderScope.containerOf(tester.element(testButton), listen: false);
    expect(scope.read(smartHomeControllerProvider).integrations, isEmpty);
    await tester.enterText(fields.at(2), 'bad');
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('ha-connection-test-result')), findsNothing);
    await tester.ensureVisible(testButton);
    await tester.pumpAndSettle();
    await tester.tap(testButton);
    await tester.pumpAndSettle();
    expect(find.text('请输入有效的长期访问令牌。'), findsOneWidget);
    expect(posts, hasLength(1));
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
    await fixture.close(disposeAccount: false);
  });

  testWidgets('同一台设备的开关和只读功能共用权限卡，助手按编号确认后才提交', (tester) async {
    final writes = <Map<String, dynamic>>[];
    final features = [
      for (final (id, name, control) in [('switch.socket', '插座电源', true), ('sensor.power', '用电功率', false)])
        {
          'id': 'row-$id', 'integration_id': 'ha', 'entity_id': id, 'domain': id.split('.').first,
          'device_id': 'device', 'device_name': '书房插座', 'is_visible': true,
          'is_controllable': control, 'capabilities': [if (control) 'on_off'],
          'card': 'device/device', 'device': '书房插座', 'area': '书房',
          'name': name, 'view': false, 'control': false, 'commands': [if (control) 'turn_on'],
        },
    ];
    final fixture = _Fixture((request) async {
      final path = request.url.path;
      if (path.endsWith('/auth/login')) return _auth('owner-session');
      if (path.endsWith('/families/current')) return _family();
      if (path.endsWith('/families/members')) {
        return _json({'members': [
          for (final (id, name) in [('alice', '小明'), ('bob', '小红')])
            {'id': id, 'nickname': name, 'email': '$id@example.com', 'role': 'member',
             'joined_at': '2026-11-11T00:00:00Z'},
        ]});
      }
      if (path.endsWith('/devices')) return _boundDeviceList();
      if (path.endsWith('/integrations')) {
        return _json({'integrations': [{
          'id': 'ha', 'name': 'HA', 'base_url': 'http://ha.local:8123',
          'status': 'healthy', 'created_at': '2026-11-12T00:00:00Z',
        }]});
      }
      if (path.endsWith('/test')) return _json({'connected': true, 'checked_at': DateTime.now().toUtc().toIso8601String()});
      if (path.endsWith('/catalog')) return _json({'entities': features});
      if (path.endsWith('/entities')) return _json({'entities': []});
      if (path.endsWith('/permissions')) return _json({'permissions': []});
      if (path.endsWith('/permission-grants')) {
        final body = jsonDecode(request.body) as Map<String, dynamic>;
        if (body['operation'] == 'preview') {
          return _json({
            'target': {'user_id': 'alice', 'nickname': '小明', 'email': 'alice@example.com', 'role': 'member'},
            'revision': 'a' * 64, 'features': features, 'applied': 0,
          });
        }
        writes.add(body);
        return _json({'applied': 2});
      }
      for (final name in ['groups', 'recipes', 'rules', 'suggestions']) {
        if (path.endsWith('-$name')) return _json({name: []});
      }
      return _json({}, 404);
    });
    await fixture.login();
    fixture.settingsRepository.values['ai_assistant_context_consent_backend_v2'] = 'true';
    await tester.binding.setSurfaceSize(const Size(430, 1100));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(db.close);
    final service = _GrantAssistant();
    await tester.pumpWidget(ProviderScope(overrides: [
      databaseProvider.overrideWithValue(db),
      settingsRepositoryProvider.overrideWithValue(fixture.settingsRepository),
      nasConnectionServiceProvider.overrideWithValue(fixture.connection),
      nasAccountProvider.overrideWith((ref) => fixture.account),
      nasAppAccessProvider.overrideWithValue(NasAppAccess.connected),
      selectedAiModelProvider.overrideWith((ref) => Stream.value(null)),
      aiAssistantServiceProvider.overrideWithValue(service),
    ], child: const MaterialApp(home: HomeAssistantSettingsScreen())));
    await tester.pumpAndSettle();
    final card = find.byKey(const ValueKey('ha-device-ha/device/device'));
    expect(card, findsOneWidget);
    await tester.ensureVisible(card);
    await tester.pumpAndSettle();
    await tester.tap(find.text('书房插座'));
    await tester.pumpAndSettle();
    expect(find.text('插座电源'), findsOneWidget);
    expect(find.text('用电功率'), findsOneWidget);
    unawaited(Navigator.of(tester.element(card)).push<void>(
      MaterialPageRoute<void>(builder: (_) => const AssistantScreen()),
    ));
    await tester.pumpAndSettle();
    Future<void> ask(String question) async {
      await tester.enterText(find.byType(TextField), question);
      await tester.tap(find.byTooltip('发送消息'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump(const Duration(milliseconds: 400));
    }
    await ask('小明有哪些未授权设备？');
    expect(find.textContaining('1. 书房插座'), findsOneWidget);
    expect(fixture.settingsRepository.values[AiConversationStore.storageKey], isNot(contains('书房插座')));
    const grant = '授权第1台并允许控制';
    await ask(grant);
    expect(find.text('确认设备授权'), findsOneWidget);
    expect(writes, isEmpty);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(writes, isEmpty);
    await ask(grant);
    await tester.tap(find.text('确认执行'));
    await tester.pumpAndSettle();
    expect(writes.single['user_id'], 'alice');
    expect(writes.single.containsKey('role'), isFalse);
    expect(service.history, isNot(contains('alice@example.com')));
    expect(writes.single['ids'], ['row-switch.socket', 'row-sensor.power']);
    expect(service.history, isNot(contains('书房插座')));
    expect(fixture.settingsRepository.values[AiConversationStore.storageKey], contains('更新 2 项设备权限'));
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpAndSettle();
    await fixture.close(disposeAccount: false);
  });

  testWidgets('single-entity permissions grant all supported commands and can revoke them independently', (tester) async {
    final grants = <String, Map<String, dynamic>>{
      'peer': {
        'integration_id': 'ha', 'entity_id': 'light.kitchen', 'role': 'owner',
        'user_id': 'peer', 'can_view': true, 'can_control': true,
        'allowed_commands': ['turn_on'],
      },
    };
    final writes = <Map<String, dynamic>>[];
    final entity = {'id': 'row', 'integration_id': 'ha', 'entity_id': 'light.kitchen',
      'domain': 'light', 'name': '厨房灯', 'is_visible': true, 'is_controllable': true,
      'capabilities': ['on_off', 'brightness', 'set_color_temp']};
    final sensor = {'id': 'sensor-row', 'integration_id': 'ha', 'entity_id': 'sensor.living_temperature',
      'domain': 'sensor', 'name': '客厅温度', 'is_visible': true, 'is_controllable': false,
      'capabilities': <String>[]};
    final fixture = _Fixture((request) async {
      final path = request.url.path;
      if (path.endsWith('/auth/login')) return _auth('owner-session');
      if (path.endsWith('/families/current')) return _family();
      if (path.endsWith('/families/members')) return _json({'members': []});
      if (path.endsWith('/devices')) return _boundDeviceList();
      if (path.endsWith('/integrations')) {
        return _json({'integrations': [{
          'id': 'ha', 'name': 'HA', 'base_url': 'http://ha.local:8123',
          'status': 'healthy', 'created_at': '2026-11-12T00:00:00Z',
        }]});
      }
      if (path.endsWith('/test')) return _json({'connected': true, 'checked_at': DateTime.now().toUtc().toIso8601String()});
      if (path.endsWith('/catalog')) return _json({'entities': [entity, sensor]});
      if (path.endsWith('/entities')) return _json({'entities': grants['user']?['can_view'] == true ? [entity] : []});
      if (path.endsWith('/permissions')) {
        if (request.method == 'POST') {
          final body = jsonDecode(request.body) as Map<String, dynamic>;
          final permission = (body['permissions'] as List).cast<Map<String, dynamic>>().single;
          writes.add(permission);
          grants[permission['user_id'] as String] = permission;
          return http.Response('', 204);
        }
        return _json({'permissions': grants.values.toList()});
      }
      if (path.endsWith('/state')) return _json({'entity_id': 'light.kitchen', 'state': 'off', 'attributes': {}, 'fetched_at': DateTime.now().toUtc().toIso8601String()});
      for (final name in ['groups', 'recipes', 'rules', 'suggestions']) {
        if (path.endsWith('-$name')) return _json({name: []});
      }
      return _json({}, 404);
    });
    await fixture.login();
    await tester.binding.setSurfaceSize(const Size(390, 844));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(ProviderScope(overrides: [
      settingsRepositoryProvider.overrideWithValue(fixture.settingsRepository),
      nasConnectionServiceProvider.overrideWithValue(fixture.connection),
      nasAccountProvider.overrideWith((ref) => fixture.account),
      nasAppAccessProvider.overrideWithValue(NasAppAccess.connected),
    ], child: const MaterialApp(home: HomeAssistantSettingsScreen())));
    await tester.pumpAndSettle();
    expect(writes, isEmpty);
    expect(find.text('客厅温度'), findsOneWidget);
    expect(find.byType(ChoiceChip), findsNothing);
    await tester.ensureVisible(find.text('客厅温度'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('客厅温度'));
    await tester.pumpAndSettle();
    expect(find.widgetWithText(SwitchListTile, '允许查看状态'), findsOneWidget);
    expect(find.byType(CheckboxListTile), findsNothing);
    expect(writes, isEmpty);
    await tester.tap(find.text('客厅温度'));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('厨房灯'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('厨房灯'));
    await tester.pumpAndSettle();
    final view = find.widgetWithText(SwitchListTile, '允许查看状态');
    final colorTemp = find.widgetWithText(CheckboxListTile, '色温');
    final grantAll = find.text('允许此项查看与全部控制');
    expect(tester.widget<SwitchListTile>(view).value, isFalse);
    expect(find.text('允许控制实体'), findsNothing);
    expect(tester.widget<CheckboxListTile>(colorTemp).onChanged, isNull);
    await tester.ensureVisible(grantAll);
    await tester.pumpAndSettle();
    await tester.tap(grantAll);
    await tester.pumpAndSettle();
    expect(writes, isEmpty);
    expect(find.textContaining('厨房灯 ·'), findsOneWidget);
    await tester.tap(find.text('确认授权'));
    await tester.pumpAndSettle();
    expect(writes.single['role'], 'owner');
    expect(writes.single['user_id'], 'user');
    expect(writes.single['entity_row_id'], 'row');
    expect(writes.single['can_view'], isTrue);
    expect(writes.single['can_control'], isTrue);
    expect(writes.single['allowed_commands'], unorderedEquals([
      'turn_on', 'turn_off', 'toggle', 'set_brightness', 'set_color_temp',
    ]));
    expect(tester.widget<CheckboxListTile>(colorTemp).value, isTrue);
    await tester.ensureVisible(colorTemp);
    await tester.pumpAndSettle();
    await tester.tap(colorTemp);
    await tester.pumpAndSettle();
    expect(writes.last['can_control'], isTrue);
    expect(writes.last['allowed_commands'], unorderedEquals([
      'turn_on', 'turn_off', 'toggle', 'set_brightness',
    ]));
    expect(tester.widget<CheckboxListTile>(colorTemp).value, isFalse);
    await tester.ensureVisible(view);
    await tester.pumpAndSettle();
    await tester.tap(find.text('允许查看状态'));
    await tester.pumpAndSettle();
    expect(writes.last['can_view'], isFalse);
    expect(writes.last['can_control'], isFalse);
    expect(writes.last['allowed_commands'], isEmpty);
    final roles = find.byType(DropdownButtonFormField<String>);
    await tester.ensureVisible(roles);
    await tester.pumpAndSettle();
    await tester.tap(roles);
    await tester.pumpAndSettle();
    await tester.tap(find.text('角色默认 · 普通成员').last);
    await tester.pumpAndSettle();
    expect(tester.widget<SwitchListTile>(view).value, isFalse);
    expect(writes, hasLength(3));
    expect(grants['peer']!['allowed_commands'], ['turn_on']);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
    await fixture.close(disposeAccount: false);
  });
  testWidgets('a device card grants the light and its sensor in one request without granting control of read-only data', (tester) async {
    final saved = <Map<String, dynamic>>[];
    var batchWrites = 0;
    const group = {
      'integration_id': 'ha', 'device_id': 'bed', 'device_name': '床头灯',
      'area_name': '卧室', 'is_visible': true,
    };
    const light = {
      ...group, 'id': 'light-row', 'entity_id': 'light.bed', 'domain': 'light', 'name': '灯光',
      'is_controllable': true, 'capabilities': ['on_off', 'brightness', 'set_color_temp'],
    };
    const sensor = {
      ...group, 'id': 'sensor-row', 'entity_id': 'sensor.power', 'domain': 'sensor', 'name': '功率',
      'is_controllable': false, 'capabilities': <String>[],
    };
    final fixture = _Fixture((request) async {
      final path = request.url.path;
      if (path.endsWith('/auth/login')) return _auth('owner-session');
      if (path.endsWith('/families/current')) return _family();
      if (path.endsWith('/families/members')) return _json({'members': []});
      if (path.endsWith('/devices')) return _boundDeviceList();
      if (path.endsWith('/integrations')) {
        return _json({'integrations': [{
          'id': 'ha', 'name': 'HA', 'base_url': 'http://ha.local:8123',
          'status': 'healthy', 'created_at': '2026-11-12T00:00:00Z',
        }]});
      }
      if (path.endsWith('/test')) return _json({'connected': true, 'checked_at': DateTime.now().toUtc().toIso8601String()});
      if (path.endsWith('/catalog')) return _json({'entities': [light, sensor]});
      if (path.endsWith('/entities')) return _json({'entities': saved.isEmpty ? [] : [light, sensor]});
      if (path.endsWith('/permissions')) {
        if (request.method == 'POST') {
          batchWrites++;
          final body = jsonDecode(request.body) as Map<String, dynamic>;
          saved.addAll((body['permissions'] as List).cast<Map<String, dynamic>>());
          return http.Response('', 204);
        }
        return _json({'permissions': saved});
      }
      if (path.endsWith('/state')) {
        return _json({
          'entity_id': request.url.pathSegments[request.url.pathSegments.length - 2],
          'state': 'off', 'attributes': {}, 'fetched_at': DateTime.now().toUtc().toIso8601String(),
        });
      }
      return _json({}, 404);
    });
    await fixture.login();
    await tester.binding.setSurfaceSize(const Size(420, 960));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(ProviderScope(overrides: [
      settingsRepositoryProvider.overrideWithValue(fixture.settingsRepository),
      nasConnectionServiceProvider.overrideWithValue(fixture.connection),
      nasAccountProvider.overrideWith((ref) => fixture.account),
      nasAppAccessProvider.overrideWithValue(NasAppAccess.connected),
    ], child: const MaterialApp(home: HomeAssistantSettingsScreen())));
    await tester.pumpAndSettle();
    final card = find.text('床头灯');
    expect(card, findsOneWidget);
    await Scrollable.ensureVisible(tester.element(card), alignment: 0.35);
    await tester.pumpAndSettle();
    await tester.tap(card.hitTestable());
    await tester.pumpAndSettle();
    expect(find.text('灯光'), findsOneWidget);
    expect(find.text('功率'), findsOneWidget);
    final grant = find.text('整台允许查看与控制');
    await Scrollable.ensureVisible(tester.element(grant), alignment: 0.35);
    await tester.pumpAndSettle();
    await tester.tap(grant.hitTestable());
    await tester.pumpAndSettle();
    expect(batchWrites, 0);
    await tester.tap(find.text('确认授权'));
    await tester.pumpAndSettle();
    expect(batchWrites, 1);
    expect(saved.map((item) => item['user_id']), everyElement('user'));
    final lightGrant = saved.singleWhere((item) => item['entity_row_id'] == 'light-row');
    expect(lightGrant['allowed_commands'], containsAll(['turn_on', 'set_brightness', 'set_color_temp']));
    final sensorGrant = saved.singleWhere((item) => item['entity_row_id'] == 'sensor-row');
    expect(sensorGrant['can_view'], isTrue);
    expect(sensorGrant['can_control'], isFalse);
    expect(sensorGrant['allowed_commands'], isEmpty);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpAndSettle();
    await fixture.close(disposeAccount: false);
  });
  for (final (fails, scrollDuringSave) in [
    (false, false),
    (true, false),
    (false, true),
  ]) {
    testWidgets(
      'permission update preserves expanded entities and the current viewport; fails=$fails, scroll=$scrollDuringSave',
      (tester) async {
        final grants = <String, Map<String, dynamic>>{};
        final entities = List.generate(
          18,
          (index) => <String, dynamic>{
            'id': 'row-$index',
            'integration_id': 'ha',
            'entity_id': 'light.room_$index',
            'domain': 'light',
            'name': '房间灯 $index',
            'is_visible': true,
            'is_controllable': true,
            'capabilities': ['on_off'],
          },
        );
        var writes = 0;
        final permissionGate = Completer<void>();
        addTearDown(() {
          if (!permissionGate.isCompleted) permissionGate.complete();
        });
        final fixture = _Fixture((request) async {
          final path = request.url.path;
          if (path.endsWith('/auth/login')) return _auth('owner-session');
          if (path.endsWith('/families/current')) return _family();
          if (path.endsWith('/families/members')) return _json({'members': []});
          if (path.endsWith('/devices')) return _boundDeviceList();
          if (path.endsWith('/integrations')) {
            return _json({
              'integrations': [
                {
                  'id': 'ha',
                  'name': 'HA',
                  'base_url': 'http://ha.local:8123',
                  'status': 'healthy',
                  'created_at': '2026-11-12T00:00:00Z',
                },
              ],
            });
          }
          if (path.endsWith('/test')) {
            return _json({
              'connected': true,
              'checked_at': DateTime.now().toUtc().toIso8601String(),
            });
          }
          if (path.endsWith('/catalog')) return _json({'entities': entities});
          if (path.endsWith('/entities')) {
            return _json({
              'entities': entities
                  .where(
                    (entity) =>
                        grants[entity['entity_id']]?['can_view'] == true,
                  )
                  .map((entity) => {...entity, 'is_controllable': false})
                  .toList(),
            });
          }
          if (path.endsWith('/permissions')) {
            if (request.method == 'POST') {
              writes++;
              if (scrollDuringSave) await permissionGate.future;
              if (fails) {
                return _json({
                  'error': {
                    'code': 'UNAVAILABLE',
                    'message': 'permission save failed',
                  },
                }, 503);
              }
              final body = jsonDecode(request.body) as Map<String, dynamic>;
              final permission = (body['permissions'] as List).cast<Map<String, dynamic>>().single;
              grants[permission['entity_id'] as String] = permission;
              return http.Response('', 204);
            }
            return _json({'permissions': grants.values.toList()});
          }
          if (path.endsWith('/state')) {
            return _json({
              'entity_id':
                  request.url.pathSegments[request.url.pathSegments.length - 2],
              'state': 'off',
              'attributes': {},
              'fetched_at': DateTime.now().toUtc().toIso8601String(),
            });
          }
          for (final name in ['groups', 'recipes', 'rules', 'suggestions']) {
            if (path.endsWith('-$name')) return _json({name: []});
          }
          return _json({}, 404);
        });
        await fixture.login();
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = const Size(390, 844);
        addTearDown(tester.view.reset);
        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              settingsRepositoryProvider.overrideWithValue(
                fixture.settingsRepository,
              ),
              nasConnectionServiceProvider.overrideWithValue(
                fixture.connection,
              ),
              nasAccountProvider.overrideWith((ref) => fixture.account),
              nasAppAccessProvider.overrideWithValue(NasAppAccess.connected),
            ],
            child: const MaterialApp(home: HomeAssistantSettingsScreen()),
          ),
        );
        await tester.pumpAndSettle();
        for (var index = 0; index < 6; index++) {
          await tester.ensureVisible(find.text('房间灯 $index'));
          await tester.pumpAndSettle();
          await tester.tap(find.text('房间灯 $index'));
          await tester.pumpAndSettle();
        }
        final entity = find.ancestor(
          of: find.text('房间灯 4'),
          matching: find.byType(ExpansionTile),
        );
        final view = find.descendant(
          of: entity,
          matching: find.widgetWithText(SwitchListTile, '允许查看状态'),
        );
        await Scrollable.ensureVisible(tester.element(view), alignment: .3);
        await tester.pumpAndSettle();
        final tileState = tester.state(entity);
        final beforeTop = tester.getTopLeft(view).dy;
        final beforeExpanded = find
            .widgetWithText(SwitchListTile, '允许查看状态')
            .evaluate()
            .length;
        await tester.tap(view);
        if (scrollDuringSave) {
          await tester.pump(const Duration(milliseconds: 50));
          final scroll = find
              .descendant(
                of: find.byType(HomeAssistantSettingsScreen),
                matching: find.byType(Scrollable),
              )
              .first;
          await tester.drag(scroll, const Offset(0, -350));
          await tester.pump(const Duration(milliseconds: 100));
          permissionGate.complete();
        }
        await tester.pumpAndSettle();
        expect(writes, 1);
        expect(tester.state(entity), same(tileState));
        expect(
          find.widgetWithText(SwitchListTile, '允许查看状态'),
          findsNWidgets(beforeExpanded),
        );
        expect(tester.widget<SwitchListTile>(view).value, !fails);
        if (scrollDuringSave) {
          expect(
            (tester.getTopLeft(view).dy - beforeTop).abs(),
            greaterThan(50),
            reason: 'Do not undo scrolling while a request is in flight.',
          );
        } else {
          expect(tester.getTopLeft(view).dy, closeTo(beforeTop, 1));
        }
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        await fixture.close(disposeAccount: false);
      },
    );
  }
}

NasSetupController _setupController(_Fixture fixture, AppDatabase db) =>
    NasSetupController(
      database: db,
      accountReader: () => fixture.account,
      refreshAccess: () async => fail('must not bind a workspace'),
      workspaceReady: () async => fail('must not sync'),
      engineReader: () => null,
      importReader: () => null,
      cleanLocalMedia: () async => fail('must not reset local media'),
    );

class _GrantAssistant implements AiAssistantService {
  String history = '';

  @override
  Future<String> ask(String question, List<ChatMessage> history, {
    String? requestToken, void Function()? assertCurrent, void Function(String)? onText,
  }) async {
    this.history = history.map((m) => m.content).join();
    return question.contains('哪些')
        ? '{"reply":"","haPermissions":{"account":"小明","access":"query","targets":[]}}'
        : '{"reply":"","haPermissions":{"account":"previous","access":"control","targets":["1"]}}';
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Fixture {
  _Fixture(Future<http.Response> Function(http.Request) handler, {
    Future<http.Response> Function(http.Request)? health,
  }) {
    settingsRepository.values[nasServerUrlKey] = 'https://nas.example';
    final settings = SettingsService(settingsRepository);
    connection = NasConnectionService(
      settings,
      client: MockClient(health ?? (_) async => _json({'status': 'ok'})),
    );
    account = NasAccountController(
      settings: settings,
      connection: connection,
      credentials: NasCredentialsService(),
      apiClientFactory: (url) => NasApiClient(url, client: MockClient((request) async {
        if (request.url.path.endsWith('/auth/refresh') &&
            (jsonDecode(request.body) as Map<String, dynamic>)['device_id'] == 'test-phone') {
          return _auth('bound-phone');
        }
        return handler(request);
      })),
    );
  }
  final settingsRepository = MemorySettingsRepository();
  late final NasConnectionService connection;
  late final NasAccountController account;

  Future<void> login() => account.login(
    const NasLoginRequest(
      email: 'user@example.com',
      password: 'valid-password',
    ),
  );
  Future<void> close({bool disposeAccount = true}) async {
    if (disposeAccount) account.dispose();
    connection.close();
    await settingsRepository.close();
  }
}
