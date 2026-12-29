import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:uuid/uuid.dart';

import '../domain/models/ha_grant_review.dart';
import '../data/repositories/settings_repository.dart';
import 'ai_assistant_service.dart';
import 'ai_fallback_executor.dart';

class AiSession {
  AiSession({
    required this.id,
    required this.title,
    required this.createdAt,
    required this.messages,
  });
  final String id;
  String title;
  final DateTime createdAt;
  final List<ChatMessage> messages;

  Map<String, Object?> toJson() => {
    'id': id,
    'title': title,
    'createdAt': createdAt.toIso8601String(),
    'messages':
        messages
            .map(
              (m) => {
                'id': m.id,
                'role': m.role,
                'content': m.content,
                'timestamp': m.timestamp.toIso8601String(),
                if (m.isReceipt) 'isReceipt': true,
                if (m.isImageQuestion) 'isImageQuestion': true,
              },
            )
            .toList(),
  };

  factory AiSession.fromJson(Map<String, dynamic> value) => AiSession(
    id: value['id'] as String,
    title: value['title'] as String,
    createdAt: DateTime.parse(value['createdAt'] as String),
    messages:
        (value['messages'] as List)
            .map(
              (m) => ChatMessage(
                id: m['id'] as String,
                role: m['role'] as String,
                content: m['content'] as String,
                timestamp: DateTime.parse(m['timestamp'] as String),
                isReceipt: m['isReceipt'] == true,
                isImageQuestion: m['isImageQuestion'] == true,
              ),
            )
            .toList(),
  );
}

/// App-scoped, not sheet-scoped: closing a route cannot lose an in-flight reply.
/// Every mutation is saved through one ordered queue; deletion invalidates replies.
class AiConversationStore extends ChangeNotifier {
  static const pendingGrant = '授权提交中，中断后请重新查询权限';
  AiConversationStore(this._settings) {
    sessions.add(_newSession('新对话'));
    currentId = sessions.first.id;
  }
  static const storageKey = 'ai_conversations_v1';
  final SettingsRepository _settings;
  final List<AiSession> sessions = [];
  late String currentId;
  bool ready = false;
  String? storageError;
  String? _corruptArchive;
  Future<void>? _recovery;
  bool get isRecoveringArchive => _recovery != null;
  bool get canRecoverArchive => !ready && !isRecoveringArchive && _corruptArchive != null;
  Future<void> _writes = Future.value();
  Object? _request;
  String? _requestSession;
  String _preview = '';
  void Function()? _assertWorkspace;
  bool _disposed = false;
  // Execution receipts are persisted with conversations so a proposal cannot
  // be clicked twice, including after reopening/restarting the app.
  final Map<String, String> actionReceipts = {};
  bool get isLoading => _request != null;
  String get replyPreview {
    if (_requestSession != currentId || !_workspaceIsCurrent()) return '';
    return _preview;
  }

  bool _workspaceIsCurrent() {
    try {
      _assertWorkspace?.call();
      return true;
    } catch (_) {
      return false;
    }
  }
  AiSession get current => sessions.firstWhere(
    (s) => s.id == currentId,
    orElse: () => sessions.first,
  );

  static AiSession _newSession(String title) => AiSession(
    id: const Uuid().v4(),
    title: title,
    createdAt: DateTime.now(),
    messages: [
      ChatMessage(
        id: const Uuid().v4(),
        role: 'assistant',
        content:
            '你好呀！我是 MomoBox 的随身智能管家。\n'
            '我可以查询真实库存、效期和存放位置，提供采买建议。\n'
            '入库、采购、家务、提醒及已授权设备操作，均由你查看并确认后执行。',
        timestamp: DateTime.now(),
      ),
    ],
  );

  void _changed() {
    if (!_disposed) notifyListeners();
  }

  Future<void> load() async {
    if (_recovery != null) return _recovery!;
    String? raw;
    try {
      raw = await _settings.getValue(storageKey);
      if (raw != null && raw.isNotEmpty) {
        final data = jsonDecode(raw) as Map<String, dynamic>;
        final saved =
            (data['sessions'] as List)
                .map(
                  (s) =>
                      AiSession.fromJson(Map<String, dynamic>.from(s as Map)),
                )
                .toList();
        final savedCurrentId = data['currentId'] as String;
        final receipts = Map<String, String>.from(data['receipts'] as Map? ?? {});
        final pendingId = data['pendingSession'] as String?;
        if (saved.isNotEmpty) {
          sessions
            ..clear()
            ..addAll(saved);
          currentId = saved.any((session) => session.id == savedCurrentId)
              ? savedCurrentId : saved.first.id;
        }
        actionReceipts..clear()..addAll(receipts);
        actionReceipts.removeWhere((_, value) => value == '等待确认');
        final interrupted =
            sessions.where((s) => s.id == pendingId).firstOrNull;
        if (interrupted != null) {
          final interruptedGrant = actionReceipts[interrupted.messages.lastOrNull?.id] == pendingGrant;
          final wasImage = interrupted.messages.lastOrNull?.isImageQuestion == true;
          interrupted.messages.add(_reply(
            interruptedGrant
                ? '上次设备授权中断，结果未确认，请先重新查询权限。'
                : wasImage
                ? '上次图片问答因应用退出而中断，请重新附图后发送。'
                : '上次请求因应用退出而中断，未执行任何操作，请重新发送。',
            isImageQuestion: wasImage,
          ));
        }
      }
      ready = true;
      _corruptArchive = null;
      storageError = null;
    } catch (_) {
      ready = false;
      _corruptArchive = raw;
      storageError = raw == null
          ? '会话读取失败，原记录未覆盖。请重试。'
          : '会话存档损坏，原记录未覆盖。可重试，或保留原存档后新建会话。';
      _changed();
      return;
    }
    try { await save(); } catch (_) { /* save keeps a visible storage error */ }
    _changed();
  }

  /// Called only after an explicit UI confirmation. Preserve the exact bytes
  /// before replacing the active archive; a failed preservation must abort.
  Future<void> recoverCorruptArchive() {
    if (_recovery != null) return _recovery!;
    _recovery = _recoverCorruptArchive().whenComplete(() {
      _recovery = null;
      _changed();
    });
    _changed();
    return _recovery!;
  }

  Future<void> _recoverCorruptArchive() async {
    final raw = _corruptArchive;
    if (!canRecoverArchive || raw == null) throw StateError('当前会话无需重建。');
    await _writes;
    final saved = await _settings.getValue(storageKey);
    if (_disposed) return;
    if (saved != raw) {
      throw StateError('会话存档已变化，请先重试读取。');
    }
    await _settings.setValue('ai_conversations_quarantine:${const Uuid().v4()}', raw);
    sessions..clear()..add(_newSession('新对话'));
    currentId = sessions.first.id;
    actionReceipts.clear();
    ready = true;
    try {
      await save();
      _corruptArchive = null;
    } catch (_) {
      ready = false;
      storageError = '新会话保存失败，原存档已保留。请重试。';
      rethrow;
    } finally {
      _changed();
    }
  }

  Future<void> save() {
    if (_disposed) return Future.value();
    if (!ready) return Future.error(StateError('会话尚未读取，不能覆盖存档。'));
    final snapshot = jsonEncode({
      'sessions': sessions.map((s) => s.toJson()).toList(),
      'currentId': currentId,
      'pendingSession': _requestSession,
      'receipts': actionReceipts,
    });
    final operation = _writes.then((_) async {
      if (!_disposed) await _settings.setValue(storageKey, snapshot);
    });
    _writes = operation.then<void>(
      (_) {
        storageError = null;
        _changed();
      },
      onError: (Object error, StackTrace stack) {
        storageError = '会话保存失败，请重试；退出应用可能丢失未保存内容。';
        _changed();
      },
    );
    return operation;
  }

  void _saveAndNotify() {
    // Error remains visible, and a later write can recover the queue.
    save().catchError((Object _) {});
    _changed();
  }

  void create() {
    if (!ready) return;
    final session = _newSession('新会话 ${sessions.length + 1}');
    sessions.insert(0, session);
    currentId = session.id;
    _saveAndNotify();
  }

  void select(String id) {
    if (!ready || !sessions.any((session) => session.id == id)) return;
    currentId = id;
    _saveAndNotify();
  }

  void delete(String id) {
    if (!ready || !sessions.any((session) => session.id == id)) return;
    if (_requestSession == id) {
      _clearRequest();
    }
    if (sessions.length == 1) {
      sessions[0] = _newSession('新对话');
    } else {
      sessions.removeWhere((s) => s.id == id);
    }
    if (!sessions.any((s) => s.id == currentId)) currentId = sessions.first.id;
    _saveAndNotify();
  }

  void addReceiptMessage(AiSession origin, String content, {bool fromUser = false}) {
    if (_disposed || !ready || !sessions.contains(origin)) return;
    if (fromUser && (origin.title == '新对话' || origin.title.startsWith('新会话'))) {
      origin.title = '识别购物小票';
    }
    origin.messages.add(ChatMessage(
      id: const Uuid().v4(),
      role: fromUser ? 'user' : 'assistant',
      content: content,
      timestamp: DateTime.now(),
      isReceipt: true,
    ));
    _saveAndNotify();
  }

  static ChatMessage _reply(String content, {required bool isImageQuestion}) => ChatMessage(
    id: const Uuid().v4(),
    role: 'assistant',
    content: content,
    timestamp: DateTime.now(),
    isImageQuestion: isImageQuestion,
  );

  Future<void> send(
    String text,
    AiAssistantService service, {
    String? localReply,
    Future<String> Function(HaGrantIntent, String, void Function())? reviewGrants,
    Uint8List? image,
    void Function()? assertWorkspace,
  }) async {
    if (!ready || isLoading || text.trim().isEmpty) return;
    final origin = current;
    final history = List<ChatMessage>.of(origin.messages);
    final token = Object();
    _request = token;
    _requestSession = origin.id;
    _assertWorkspace = assertWorkspace;
    if (origin.title == '新对话' || origin.title.startsWith('新会话')) {
      origin.title = text.length > 12 ? '${text.substring(0, 12)}...' : text;
    }
    final questionId = const Uuid().v4();
    origin.messages.add(
      ChatMessage(
        id: questionId,
        role: 'user',
        content: text,
        timestamp: DateTime.now(),
        isImageQuestion: image != null,
      ),
    );
    _changed();
    bool isCurrent() => identical(_request, token) && sessions.contains(origin);
    void assertCurrent() {
      if (!isCurrent()) throw StateError('原会话已删除。');
      assertWorkspace?.call();
    }
    void appendPreview(String text) {
      assertCurrent();
      _preview += text;
      if (currentId == origin.id) _changed();
    }
    try {
      await save();
      if (!isCurrent()) return;
      assertCurrent();
      final answer = image == null
          ? localReply ?? await service.ask(text, history,
              assertCurrent: assertCurrent, onText: appendPreview)
          : await service.askImage(text, history, image: image,
              assertCurrent: assertCurrent, onText: appendPreview);
      assertCurrent();
      var reply = _reply(answer, isImageQuestion: image != null);
      if (image == null && localReply == null && reviewGrants != null) {
        String? receipt;
        try {
          final intent = HaGrantIntent.parse(answer, text);
          if (intent != null) {
            _preview = '';
            receipt = await reviewGrants(intent, questionId, assertCurrent);
            assertCurrent();
          }
        } on FormatException catch (error) {
          receipt = error.message;
        }
        if (receipt != null) {
          // Persist plain feedback only. Never archive a reusable grant or
          // the management catalog, or pass either to a later model request.
          reply = ChatMessage(id: reply.id, role: 'assistant',
              content: receipt, timestamp: DateTime.now());
        }
      }
      origin.messages.add(reply);
    } catch (error) {
      if (isCurrent() && _workspaceIsCurrent()) {
        origin.messages.add(
          _reply(
            image == null
                ? '本次请求失败，未执行任何库存或设备操作。${aiFailureMessage(error)}'
                : '图片问答失败。${aiFailureMessage(error)}',
            isImageQuestion: image != null,
          ),
        );
      }
    } finally {
      if (isCurrent()) {
        _clearRequest();
        _saveAndNotify();
      }
    }
  }

  void _clearRequest() {
    _request = null;
    _requestSession = null;
    _preview = '';
    _assertWorkspace = null;
  }

  @override
  void dispose() {
    _disposed = true;
    _clearRequest();
    super.dispose();
  }
}
