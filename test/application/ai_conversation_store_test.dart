import 'dart:async';
import 'dart:convert';
import 'package:flutter_test/flutter_test.dart';
import 'package:momo_box/application/ai_assistant_service.dart';
import 'package:momo_box/application/ai_conversation_store.dart';
import '../support/memory_settings_repository.dart';

class ControlledAssistant implements AiAssistantService {
  final result = Completer<String>();
  void Function(String)? onText;
  @override
  String createRequestToken() => 'test';
  @override
  Future<String> ask(
    String question,
    List<ChatMessage> history, {
    String? requestToken,
    void Function()? assertCurrent,
    void Function(String)? onText,
  }) {
    this.onText = onText;
    return result.future;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  test('设备授权提交时退出，恢复后要求核实且不会重放', () async {
    final settings = MemorySettingsRepository();
    addTearDown(settings.close);
    final store = AiConversationStore(settings);
    addTearDown(store.dispose);
    await store.load();
    final service = ControlledAssistant();
    service.result.complete('{"reply":"","haPermissions":{"account":"小明","access":"control","targets":["灯"]}}');
    String? pending;
    var attempts = 0;
    await store.send('给小明授权灯并允许控制', service, reviewGrants: (intent, id, check) async {
      attempts++;
      check();
      store.actionReceipts[id] = AiConversationStore.pendingGrant;
      await store.save();
      pending = settings.values[AiConversationStore.storageKey];
      return '授权结果待核实';
    });
    await store.save();
    expect(pending, isNotNull);
    expect(pending, isNot(contains('haPermissions')));
    settings.values[AiConversationStore.storageKey] = pending!;
    final restored = AiConversationStore(settings);
    addTearDown(restored.dispose);
    await restored.load();
    expect(restored.current.messages.last.content, contains('结果未确认'));
    expect(attempts, 1);
  });

  test('重置工作区后旧会话迟到的回复不会写回本机', () async {
    final settings = MemorySettingsRepository();
    addTearDown(settings.close);
    final store = AiConversationStore(settings);
    await store.load();
    final service = ControlledAssistant();
    final request = store.send('旧家庭库存查询', service);
    await store.save();
    store.dispose();
    settings.values.remove(AiConversationStore.storageKey);
    service.result.complete('旧家庭回复');
    await request;
    expect(settings.values[AiConversationStore.storageKey], isNull);
  });

  test('消息立即保存，关闭页面后回复仍持久化，重启恢复当前会话', () async {
    final settings = MemorySettingsRepository();
    addTearDown(settings.close);
    final store = AiConversationStore(settings);
    addTearDown(store.dispose);
    await store.load();
    final service = ControlledAssistant();
    final request = store.send('库存查询', service);
    await store.save();
    final data = jsonDecode(settings.values[AiConversationStore.storageKey]!);
    expect(data['sessions'][0]['messages'].last['content'], '库存查询');
    service.onText!('正在生成的回复');
    expect(store.replyPreview, '正在生成的回复');
    await store.save();
    expect(settings.values[AiConversationStore.storageKey], isNot(contains('正在生成的回复')));
    final origin = store.current;
    store.create();
    expect(store.replyPreview, isEmpty);
    service.result.complete('真实回复');
    await request;
    await store.save();
    expect(origin.messages.last.content, '真实回复');
    expect(store.current.messages.last.content, isNot('真实回复'));
    final restored = AiConversationStore(settings);
    addTearDown(restored.dispose);
    await restored.load();
    expect(restored.currentId, store.currentId);
    expect(restored.sessions.last.messages.last.content, '真实回复');
  });

  for (final clearLast in [true, false]) {
    test('删除/清空会话阻止迟到回复并持久化：$clearLast', () async {
      final settings = MemorySettingsRepository();
      addTearDown(settings.close);
      final store = AiConversationStore(settings);
      addTearDown(store.dispose);
      await store.load();
      final service = ControlledAssistant();
      final origin = store.currentId;
      final request = store.send('待删除', service);
      await store.save();
      if (!clearLast) store.create();
      store.delete(origin);
      expect(() => service.onText!('迟到片段'), throwsStateError);
      service.result.complete('迟到回复');
      await request;
      await store.save();
      expect(
        settings.values[AiConversationStore.storageKey],
        isNot(contains('迟到回复')),
      );
      expect(store.isLoading, isFalse);
    });
  }

  test('家庭身份变更后隐藏预览并丢弃最终结果', () async {
    final settings = MemorySettingsRepository();
    addTearDown(settings.close);
    final store = AiConversationStore(settings);
    addTearDown(store.dispose);
    await store.load();
    final service = ControlledAssistant();
    var identityChanged = false;
    final request = store.send('问一下库存', service, assertWorkspace: () {
      if (identityChanged) throw StateError('工作区已切换');
    });
    await store.save();
    service.onText!('旧家庭片段');
    expect(store.replyPreview, '旧家庭片段');
    identityChanged = true;
    expect(store.replyPreview, isEmpty);
    service.result.complete('旧家庭结果');
    await request;
    expect(store.current.messages.last.content, '问一下库存');
  });

  test('损坏存档不被空会话覆盖', () async {
    final settings = MemorySettingsRepository();
    addTearDown(settings.close);
    settings.values[AiConversationStore.storageKey] = '{broken';
    final store = AiConversationStore(settings);
    addTearDown(store.dispose);
    await store.load();
    expect(store.ready, isFalse);
    expect(store.storageError, isNotNull);
    expect(settings.values[AiConversationStore.storageKey], '{broken');
    await expectLater(store.save(), throwsStateError);
    expect(settings.values[AiConversationStore.storageKey], '{broken');
  });

  test('显式重建先保留损坏原文，重启可读取新会话', () async {
    final settings = MemorySettingsRepository();
    addTearDown(settings.close);
    settings.values[AiConversationStore.storageKey] = '{broken';
    final store = AiConversationStore(settings);
    addTearDown(store.dispose);
    await store.load();
    expect(store.canRecoverArchive, isTrue);
    await store.recoverCorruptArchive();
    expect(store.ready, isTrue);
    expect(store.canRecoverArchive, isFalse);
    expect(settings.values.entries.where((e) =>
        e.key.startsWith('ai_conversations_quarantine:')).single.value, '{broken');
    final restored = AiConversationStore(settings);
    addTearDown(restored.dispose);
    await restored.load();
    expect(restored.ready, isTrue);
    expect(restored.sessions, hasLength(1));
  });

  test('原文保留失败或存档已被修改时禁止重建覆盖', () async {
    final settings = MemorySettingsRepository();
    addTearDown(settings.close);
    settings.values[AiConversationStore.storageKey] = '{broken';
    final store = AiConversationStore(settings);
    addTearDown(store.dispose);
    await store.load();
    settings.failWrites = true;
    await expectLater(store.recoverCorruptArchive(), throwsStateError);
    expect(settings.values[AiConversationStore.storageKey], '{broken');
    expect(store.ready, isFalse);
    settings.failWrites = false;
    settings.values[AiConversationStore.storageKey] = '{changed';
    await expectLater(store.recoverCorruptArchive(), throwsStateError);
    expect(settings.values[AiConversationStore.storageKey], '{changed');
  });

  test('并发重建共用一次恢复，不覆盖恢复后新建的会话', () async {
    final settings = _DelayedQuarantineSettings();
    addTearDown(settings.close);
    settings.values[AiConversationStore.storageKey] = '{broken';
    final store = AiConversationStore(settings);
    addTearDown(store.dispose);
    await store.load();
    final first = store.recoverCorruptArchive();
    await settings.entered.future;
    final second = store.recoverCorruptArchive();
    expect(store.isRecoveringArchive, isTrue);
    settings.release.complete();
    await first;
    store.create();
    final newId = store.currentId;
    await second;
    await store.save();
    expect(store.currentId, newId);
    expect(store.sessions, hasLength(2));
    expect(settings.values.keys.where((k) =>
        k.startsWith('ai_conversations_quarantine:')), hasLength(1));
  });

  test('保存失败可重试，后续写队列仍可恢复', () async {
    final settings = MemorySettingsRepository();
    addTearDown(settings.close);
    final store = AiConversationStore(settings);
    addTearDown(store.dispose);
    await store.load();
    settings.failWrites = true;
    await expectLater(store.save(), throwsStateError);
    expect(store.storageError, isNotNull);
    settings.failWrites = false;
    await store.save();
    expect(store.storageError, isNull);
  });
}

class _DelayedQuarantineSettings extends MemorySettingsRepository {
  final entered = Completer<void>();
  final release = Completer<void>();

  @override
  Future<void> setValue(String key, String value) async {
    if (key.startsWith('ai_conversations_quarantine:')) {
      entered.complete();
      await release.future;
    }
    await super.setValue(key, value);
  }
}
