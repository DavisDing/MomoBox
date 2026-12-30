import 'dart:convert';
import 'dart:io';

import 'package:image_picker/image_picker.dart';
import '../widgets/nas_ai_models.dart';
import '../widgets/assistant_message_body.dart';
import '../widgets/assistant_action_review.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:uuid/uuid.dart';

import '../../app/momo_theme.dart';
import '../../app/momo_typography.dart';
import '../../application/ai_assistant_service.dart';
import '../../application/ai_conversation_store.dart';
import '../../application/ai_inventory_action_service.dart';
import '../../application/backend_processing_error.dart';
import '../../data/nas/nas_api_error.dart';
import '../../domain/models/ha_grant_review.dart';
import '../controllers/providers.dart';
import '../controllers/smart_home_controller.dart';
import '../widgets/app_feedback.dart';
import '../widgets/intake_sheet.dart';
import '../widgets/momo_floating_dock.dart';
import '../widgets/momo_mobile_layout.dart';
import '../widgets/momo_components.dart';
import '../widgets/receipt_intake_flow.dart';
import 'alerts_screen.dart';
import 'home_assistant_settings_screen.dart';
import 'household_ai_screen.dart';
import 'inventory_screen.dart';
import 'nas_settings_screen.dart';
import 'settings_screen.dart';
import 'shopping_screen.dart';
import 'statistics_screen.dart';
import 'sync_settings_screen.dart';

class AssistantScreen extends ConsumerStatefulWidget {
  const AssistantScreen({super.key});

  @override
  ConsumerState<AssistantScreen> createState() => _AssistantScreenState();
}

class _AssistantScreenState extends ConsumerState<AssistantScreen> {
  AiConversationStore get _store => ref.read(aiConversationStoreProvider);
  List<AiSession> get _sessions => _store.sessions;
  String get _currentSessionId => _store.currentId;
  bool get _isLoading => !_store.ready || _store.isLoading;
  final _textController = TextEditingController();
  final _composerFocus = FocusNode();
  // Conversation entry always starts at the newest message. Do not restore an
  // older reading position from the route's PageStorage when returning here.
  final _scrollController = ScrollController(keepScrollOffset: false);

  bool _checkingConsent = false;
  bool _handlingReceipt = false;
  String? _receiptProgress;
  ({String messageId, AiSession session, SmartHomeController home, HaGrantReview review})?
      _grantList;
  ({AiConversationStore store, AiSession session, String? workspace, XFile image})?
      _imageDraft;

  XFile? get _attachedImage {
    final draft = _imageDraft;
    if (draft == null ||
        !identical(draft.store, _store) ||
        !identical(draft.session, _currentSession) ||
        draft.workspace != ref.read(syncWorkspaceIdentityProvider)?.encode()) {
      return null;
    }
    return draft.image;
  }

  AiSession get _currentSession {
    return _sessions.firstWhere(
      (s) => s.id == _currentSessionId,
      orElse: () => _sessions.first,
    );
  }

  List<ChatMessage> get _messages => _currentSession.messages;

  void _createNewSession() {
    _grantList = null;
    _composerFocus.unfocus();
    _imageDraft = null;
    _store.create();
    _scrollToBottom();
  }

  Future<void> _recoverConversationArchive() async {
    final confirmed = await showDialog<bool>(context: context, builder: (context) => AlertDialog(
      title: const Text('保留原存档并重建会话？'),
      content: const Text('损坏的原始存档会先另存到本机，再创建空白会话；不会删除库存或执行任何 AI 操作。'),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('取消')),
        FilledButton(onPressed: () => Navigator.pop(context, true), child: const Text('保留并重建')),
      ],
    ));
    if (confirmed != true || !mounted) return;
    try {
      await _store.recoverCorruptArchive();
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('重建失败，原存档已保留，请重试。')),
        );
      }
    }
  }

  void _switchSession(String sessionId) {
    if (sessionId != _currentSessionId) _grantList = null;
    _composerFocus.unfocus();
    if (sessionId != _currentSessionId) _imageDraft = null;
    _store.select(sessionId);
    _scrollToBottom();
  }

  void _deleteSession(String sessionId) {
    if (_grantList?.session.id == sessionId) _grantList = null;
    if (_imageDraft?.session.id == sessionId) _imageDraft = null;
    final previousSessionId = _currentSessionId;
    _store.delete(sessionId);
    if (_currentSessionId != previousSessionId) _scrollToBottom();
  }

  @override
  void dispose() {
    _composerFocus.dispose();
    _textController.dispose();
    _scrollController.dispose();
    super.dispose();
  }

  void _scrollToBottom() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _scrollController.hasClients) {
        if (MediaQuery.disableAnimationsOf(context) || MediaQuery.accessibleNavigationOf(context)) {
          _scrollController.jumpTo(_scrollController.position.minScrollExtent);
          return;
        }
        _scrollController.animateTo(
          _scrollController.position.minScrollExtent,
          duration: const Duration(milliseconds: 300),
          curve: Curves.easeOut,
        );
      }
    });
  }

  void _openHousehold(HouseholdAiPage page, {String query = ''}) {
    _composerFocus.unfocus();
    Navigator.of(context).push(MaterialPageRoute<void>(
      builder: (_) => HouseholdAiScreen(page, initialQuery: query),
    ));
  }

  ({HouseholdAiPage page, String query})? _householdLink(String content) {
    try {
      final envelope = jsonDecode(content);
      if (envelope case {'household': {'page': final String page, 'query': final String query}}) {
        final target = HouseholdAiPage.values.where((value) => value.name == page).firstOrNull;
        if (target != null && query.runes.length <= 500) return (page: target, query: query);
      }
    } on FormatException {
      // Most conversation replies have no household destination.
    }
    return null;
  }

  Future<void> _sendMessage([String? presetText]) async {
    if (_isLoading || _checkingConsent || _handlingReceipt) return;
    final text = (presetText ?? _textController.text).trim();
    final image = presetText == null ? _attachedImage : null;
    if (image != null) {
      await _sendImageQuestion(image, text);
      return;
    }
    if (text.isEmpty) return;
    _composerFocus.unfocus();
    final store = _store;
    final session = store.current;
    final assertWorkspace = _workspaceGuard();
    bool canSend() {
      if (!mounted) return false;
      assertWorkspace();
      return identical(store, _store) && identical(session, store.current) &&
          !_isLoading && (ModalRoute.of(context)?.isCurrent ?? true);
    }
    _checkingConsent = true;
    try {
      final settings = ref.read(settingsRepositoryProvider);
      const consentKey = 'ai_assistant_context_consent_backend_v2';
      if (await settings.getValue(consentKey) != 'true') {
        if (!mounted || !canSend()) return;
        final consent = await showDialog<bool>(context: context, builder: (ctx) => AlertDialog(
          title: const Text('发送给你配置的 AI 服务？'), scrollable: true,
          content: const Text('提问会携带近期对话，以及当前库存/批次、待购项、待处理提醒、已保存家务和已授权设备状态。'
            '数据先发送到家庭 NAS，再由 NAS 转交给配置的主 AI 服务，必要时也可能发送到备用服务。'
            '不会向模型发送图片、密钥或账号凭据。'
            '\n同意发送不代表同意操作，任何变更仍须逐次确认。此选择会保存在本机。'),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('取消')),
            FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('同意并发送')),
          ],
        ));
        if (consent != true || !canSend()) return;
        await settings.setValue(consentKey, 'true');
      }
      if (!canSend()) return;
    } on BackendProcessingSetupException catch (error) {
      if (mounted) showAppSnackBar(context, SnackBar(content: Text(error.message)));
      return;
    } catch (_) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('发送授权保存失败，请重试。')));
      return;
    } finally {
      _checkingConsent = false;
    }
    if (presetText == null && _textController.text.trim() == text) _textController.clear();
    final service = ref.read(aiAssistantServiceProvider);
    final operation = store.send(text, service, assertWorkspace: assertWorkspace,
      reviewGrants: (intent, id, check) => _reviewGrants(store, session, intent, id, check),
    );
    _scrollToBottom();
    await operation;
    if (mounted) _scrollToBottom();
  }

  Future<String> _reviewGrants(AiConversationStore store, AiSession session,
      HaGrantIntent intent, String id, void Function() check) async {
    const stopped = '当前会话或家庭已变化，请重新查询。';
    if (!mounted || !identical(store, _store) || !identical(session, store.current) ||
        !(ModalRoute.of(context)?.isCurrent ?? true)) {
      return stopped;
    }
    final account = ref.read(nasAccountProvider);
    final actor = account.family.current?.membership.role;
    if (actor != 'owner' && actor != 'admin') return '只有家庭创建者或管理员可以查询和分配设备权限。';
    final workspace = _workspaceGuard(requireConnected: true);
    final home = ref.read(smartHomeControllerProvider.notifier);
    final list = _grantList;
    final previous = list != null && identical(list.session, session) && identical(list.home, home)
        ? list.review : null;
    void guard() {
      check();
      workspace();
      if (!mounted || !identical(store, _store) || !identical(session, store.current) ||
          !identical(home, ref.read(smartHomeControllerProvider.notifier)) ||
          !(ModalRoute.of(context)?.isCurrent ?? true)) {
        throw StateError(stopped);
      }
    }
    var submitted = false;
    try {
      guard();
      if (intent.access == 'query' && list != null) setState(() => _grantList = null);
      final userId = intent.resolve(account.auth.user?.id, account.family.members, previous);
      final review = await home.previewAssistantGrants(userId);
      if (intent.account != 'self' && intent.account != 'previous' &&
          intent.account.toLowerCase() != review.nickname.toLowerCase() &&
          intent.account.toLowerCase() != review.email.toLowerCase()) {
        return '家庭成员资料已变更，请刷新后重新查询。';
      }
      guard();
      if (intent.access == 'query') {
        setState(() => _grantList = (messageId: id, session: session, home: home, review: review));
        return review.summary;
      }
      final service = ref.read(aiInventoryActionServiceProvider);
      await service.checkPermission();
      guard();
      final plan = review.select(intent, previous: previous);
      if (!mounted) return stopped;
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (_) => Consumer(builder: (context, ref, _) {
          if (!identical(store, ref.watch(aiConversationStoreProvider)) ||
              !identical(session, store.current) ||
              ref.watch(nasAppAccessProvider) != NasAppAccess.connected ||
              !identical(home, ref.watch(smartHomeControllerProvider.notifier))) {
            return AlertDialog(
              content: const Text(stopped),
              actions: [TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('返回'))],
            );
          }
          return AssistantActionReviewDialog(kind: 'ha_permissions', description: plan.description);
        }),
      );
      if (confirmed != true) return '已取消，设备权限未修改。';
      guard();
      await service.checkPermission();
      guard();
      store.actionReceipts[id] = AiConversationStore.pendingGrant;
      try {
        await store.save();
      } catch (_) {
        return '无法保存确认记录，未提交设备授权。';
      }
      guard();
      final refreshed = await home.applyAssistantGrants(
        plan,
        checkPermission: service.checkPermission,
        onSubmitting: () {
          guard();
          setState(() => _grantList = null);
          submitted = true;
        },
      );
      store.actionReceipts[id] = '已执行';
      return '已为指定账号更新 ${plan.changes.length} 项设备权限。'
          '${refreshed ? "" : "家居页未完全刷新，请稍后刷新核对。"}';
    } on NasApiError catch (error) {
      if (error.kind == NasApiErrorKind.rateLimited) {
        submitted = false;
        return error.message;
      }
      if (const {NasApiErrorKind.notFound, NasApiErrorKind.forbidden,
          NasApiErrorKind.validation, NasApiErrorKind.conflict}.contains(error.kind)) {
        submitted = false;
      }
      if (error.kind == NasApiErrorKind.notFound) return '未找到家庭账号、连接或授权接口，请核对成员和 NAS 版本。';
      if (error.kind == NasApiErrorKind.forbidden) return '当前账号不能管理设备授权，请核对家庭角色。';
      if (error.kind == NasApiErrorKind.validation || error.kind == NasApiErrorKind.conflict) {
        return '设备或权限已变化，未提交授权，请重新查询。';
      }
    } on StateError catch (error) {
      if (!submitted) return error.message;
    } on BackendProcessingSetupException {
      return stopped;
    } catch (_) {
      // Never surface request data, provider errors or raw NAS responses.
    } finally {
      if (store.actionReceipts[id] != '已执行') {
        if (submitted) {
          store.actionReceipts[id] = '授权结果待核实';
        } else {
          store.actionReceipts.remove(id);
        }
      }
    }
    return submitted ? '授权结果未确认，请重新查询权限，勿重复提交。' : '未能读取设备权限或保存确认记录，未执行授权。';
  }

  Future<void> _pickImage() async {
    if (_isLoading || _checkingConsent || _handlingReceipt) return;
    _composerFocus.unfocus();
    if (ref.read(nasAppAccessProvider) != NasAppAccess.connected) {
      showAppSnackBar(
        context,
        const SnackBar(content: Text('请连接家庭 NAS 后上传图片。')),
      );
      return;
    }
    final store = _store;
    final origin = store.current;
    final workspace = ref.read(syncWorkspaceIdentityProvider)?.encode();
    setState(() => _checkingConsent = true);
    try {
      final image = await pickReceiptImage(context, useReceiptLabels: false);
      if (!mounted || image == null ||
          !identical(store, _store) || !identical(origin, store.current) ||
          workspace != ref.read(syncWorkspaceIdentityProvider)?.encode() ||
          !(ModalRoute.of(context)?.isCurrent ?? true)) {
        return;
      }
      _imageDraft = (store: store, session: origin, workspace: workspace, image: image);
    } on ReceiptRecognitionException catch (error) {
      if (mounted) showAppSnackBar(context, SnackBar(content: Text(error.message)));
    } finally {
      if (mounted) setState(() => _checkingConsent = false);
    }
  }

  void Function() _workspaceGuard({bool requireConnected = false}) {
    final container = ProviderScope.containerOf(context, listen: false);
    final workspace = ref.read(syncWorkspaceIdentityProvider)?.encode();
    return () {
      if (workspace != container.read(syncWorkspaceIdentityProvider)?.encode() ||
          (requireConnected && container.read(nasAppAccessProvider) != NasAppAccess.connected)) {
        throw const BackendProcessingSetupException('NAS 会话已变更或连接不可用，请检查连接后重试。');
      }
    };
  }

  Future<void> _sendImageQuestion(XFile image, String question) async {
    _composerFocus.unfocus();
    final assertWorkspace = _workspaceGuard(requireConnected: true);
    setState(() => _checkingConsent = true);
    Future<void>? operation;
    try {
      assertWorkspace();
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: const Text('发送图片给 AI？'),
          scrollable: true,
          content: const Text(
            '图片、问题和近期对话会发送到家庭 NAS，再由 NAS 将处理后的图片和文字转交给你配置的 AI 服务。'
            '启用备用服务时，也可能发给备用服务。',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext, false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(dialogContext, true),
              child: const Text('同意并发送'),
            ),
          ],
        ),
      );
      if (!mounted || confirmed != true || !identical(_attachedImage, image)) return;
      final length = await image.length();
      if (!mounted || !identical(_attachedImage, image)) return;
      if (length == 0 || length > AiAssistantService.maxImageBytes) {
        throw const BackendProcessingSetupException('请选择不超过 8 MiB 的 JPEG 或 PNG 图片。');
      }
      final bytes = await image.readAsBytes();
      if (!mounted || _isLoading || !identical(_attachedImage, image) ||
          !(ModalRoute.of(context)?.isCurrent ?? true)) {
        return;
      }
      assertWorkspace();
      final store = _store;
      final service = ref.read(aiAssistantServiceProvider);
      _imageDraft = null;
      if (_textController.text.trim() == question) _textController.clear();
      operation = store.send(
        question.isEmpty ? AiAssistantService.defaultImageQuestion : question,
        service,
        image: bytes,
        assertWorkspace: assertWorkspace,
      );
    } on BackendProcessingSetupException catch (error) {
      if (mounted) showAppSnackBar(context, SnackBar(content: Text(error.message)));
    } catch (_) {
      if (mounted) {
        showAppSnackBar(context, const SnackBar(content: Text('无法读取图片，请重新选择。')));
      }
    } finally {
      if (mounted) setState(() => _checkingConsent = false);
    }
    if (operation == null) return;
    _scrollToBottom();
    await operation;
    if (mounted) _scrollToBottom();
  }

  Future<void> _sendReceipt(XFile image) async {
    if (_isLoading || _checkingConsent || _handlingReceipt ||
        !identical(_attachedImage, image)) {
      return;
    }
    _composerFocus.unfocus();
    if (ref.read(nasAppAccessProvider) != NasAppAccess.connected) {
      showAppSnackBar(context, const SnackBar(content: Text('请连接家庭 NAS 后上传图片。')));
      return;
    }
    final store = _store;
    final origin = store.current;
    final workspace = ref.read(syncWorkspaceIdentityProvider)?.encode();
    bool canContinue() =>
        mounted &&
        identical(store, _store) &&
        store.currentId == origin.id &&
        store.sessions.contains(origin) &&
        workspace == ref.read(syncWorkspaceIdentityProvider)?.encode() &&
        (ModalRoute.of(context)?.isCurrent ?? true);

    void addMessage(String text, {bool fromUser = false}) {
      store.addReceiptMessage(origin, text, fromUser: fromUser);
      if (mounted && store.currentId == origin.id) _scrollToBottom();
    }

    setState(() => _handlingReceipt = true);
    var sent = false;
    try {
      final confirmed = await confirmReceiptImage(
        context,
        image,
      );
      if (!mounted || confirmed != true || !canContinue()) return;
      _imageDraft = null;
      sent = true;
      addMessage('图片', fromUser: true);
      setState(() => _receiptProgress = '正在识别小票文字…');
      final items = await recognizeReceipt(
        context,
        image: image,
        media: ref.read(mediaServiceProvider),
        ai: ref.read(aiDraftServiceProvider),
        canContinue: canContinue,
        onParsing: () => setState(() => _receiptProgress = '正在提取小票商品…'),
        onCleanupFailure: () => addMessage(receiptCleanupWarning),
      );
      if (mounted) setState(() => _receiptProgress = null);
      if (items == null) {
        addMessage('小票识别已取消。');
        return;
      }
      addMessage([
        '识别到 ${items.length} 项商品',
        for (final item in items)
          '• ${item.name}${item.quantity == null ? '（数量待核对）' : ' × ${item.quantity}'}',
      ].join('\n'));
      if (!mounted || !canContinue()) return;
      final actions = ref.read(aiInventoryActionServiceProvider);
      final inventory = ref.read(inventoryServiceProvider);
      final allowed = await actions.proposalsAllowed;
      if (!mounted || !canContinue()) return;
      if (!allowed) {
        addMessage('AI 操作建议已关闭。可以在库存页手动入库。');
        return;
      }
      final count = await reviewReceiptIntake(
        context,
        items: items,
        inventory: inventory,
        canContinue: canContinue,
        beforeWrite: actions.checkPermission,
      );
      addMessage(count == null ? '已取消入库。' : '已批量入库 $count 项。');
    } on ReceiptRecognitionException catch (error) {
      if (sent) {
        addMessage(error.message);
      } else if (mounted) {
        showAppSnackBar(context, SnackBar(content: Text(error.message)));
      }
    } catch (_) {
      const message = '小票处理未完成，请检查库存、AI 权限和 NAS 连接。';
      if (sent) {
        addMessage(message);
      } else if (mounted) {
        showAppSnackBar(context, const SnackBar(content: Text(message)));
      }
    } finally {
      if (mounted) {
        setState(() {
          _handlingReceipt = false;
          _receiptProgress = null;
        });
      }
    }
  }

  Future<void> _confirmInventoryAction(ChatMessage message) async {
    final action = AiInventoryAction.parse(message.content);
    if (action == null) return;
    final store = _store;
    final origin = _currentSession;
    final service = ref.read(aiInventoryActionServiceProvider);
    final assertWorkspace = _workspaceGuard();
    void checkOrigin({bool inSheet = false}) {
      if (!mounted || !identical(store, _store) || !identical(origin, store.current) ||
          !origin.messages.contains(message) ||
          (!inSheet && !(ModalRoute.of(context)?.isCurrent ?? true))) {
        throw StateError('当前会话已变化，请重新确认。');
      }
      assertWorkspace();
    }
    // Lock before opening the confirmation route to prevent duplicate dialogs.
    if (store.actionReceipts.containsKey(message.id)) return;
    setState(() => store.actionReceipts[message.id] = '等待确认');
    bool executing = false;
    try {
      final purchasePlan = action.isPurchasePlan
          ? await service.describePurchasePlan(action) : null;
      final description = purchasePlan?.description ?? await service.describe(action);
      if (!mounted) return;
      checkOrigin();
      if (action.kind == 'intake') {
        await showModalBottomSheet<void>(
          context: context, isScrollControlled: true, useSafeArea: true,
          builder: (sheetContext) => IntakeSheet(
            initialDraft: action.intakeDraft,
            initialCategoryFromAi: true,
            beforeIntake: () async {
              checkOrigin(inSheet: true);
              if (executing) throw StateError('本次入库已提交，请先核实库存。');
              // This guard must precede any await: closing the sheet while a
              // permission/save future is pending must not unlock the proposal.
              executing = true;
              try {
                await service.checkPermission();
                checkOrigin(inSheet: true);
                store.actionReceipts[message.id] = '执行中／中断后请核实结果，勿重复提交';
                await store.save();
                await service.checkPermission();
                checkOrigin(inSheet: true);
                if (!sheetContext.mounted || !(ModalRoute.of(sheetContext)?.isCurrent ?? true)) {
                  throw StateError('入库草稿已关闭，请重新确认。');
                }
              } catch (_) {
                // Intake has not reached the inventory service yet. A failed
                // preflight must remain retryable, including after dismissal.
                executing = false;
                store.actionReceipts.remove(message.id);
                try { await store.save(); } catch (_) { /* storage warning */ }
                rethrow;
              }
            },
            onIntakeSuccess: (productId) async {
              store.actionReceipts[message.id] = '已执行';
              if (store.sessions.contains(origin)) {
                origin.messages.add(ChatMessage(id: const Uuid().v4(), role: 'assistant',
                  content: '已按你确认的草稿完成入库。', timestamp: DateTime.now()));
              }
              await store.save();
            },
          ),
        );
        if (executing && store.actionReceipts[message.id] != '已执行') {
          store.actionReceipts[message.id] = '提交结果待核实，请先检查库存';
        }
        return;
      }
      final Set<int>? purchaseSelection;
      if (purchasePlan != null) {
        purchaseSelection = await showDialog<Set<int>>(
          context: context,
          builder: (_) => AssistantPurchaseReviewDialog(items: purchasePlan.items),
        );
        if (purchaseSelection == null) return;
      } else {
        purchaseSelection = null;
        final confirmed = await showDialog<bool>(
          context: context,
          animationStyle: MediaQuery.disableAnimationsOf(context) ||
                  MediaQuery.accessibleNavigationOf(context)
              ? AnimationStyle.noAnimation
              : null,
          builder: (_) => AssistantActionReviewDialog(
            kind: action.kind,
            description: description,
          ),
        );
        if (confirmed != true) return;
      }
      checkOrigin();
      await service.checkPermission();
      checkOrigin();
      store.actionReceipts[message.id] = '执行中／中断后请核实结果，勿重复提交';
      await store.save();
      checkOrigin();
      late final String completionMessage;
      if (action.kind == 'open_page') {
        await service.checkPermission();
        if (!mounted) return;
        checkOrigin();
        executing = true;
        await Navigator.of(context).push<void>(MaterialPageRoute(
          builder: (_) => _actionPage(action.string('page')!),
        ));
        completionMessage = '已打开${AiInventoryAction.pages[action.string('page')]}页面；具体操作以页面结果为准。';
      } else {
        completionMessage = await service.executeWithResult(
          action,
          confirmedDescription: description,
          purchaseSelection: purchaseSelection,
          onSubmitting: () {
            checkOrigin();
            executing = true;
          },
        );
      }
      store.actionReceipts[message.id] = action.kind == 'open_page' ? '已打开页面' : '已执行';
      if (store.sessions.contains(origin)) {
        origin.messages.add(ChatMessage(id: const Uuid().v4(), role: 'assistant',
          content: completionMessage, timestamp: DateTime.now()));
      }
      await store.save();
    } catch (error) {
      if (executing && !{'已执行', '已打开页面'}.contains(store.actionReceipts[message.id])) {
        store.actionReceipts[message.id] = '执行结果未确认，请核实后重新提问';
      }
      final detail = switch (error) {
        StateError() => error.message,
        BackendProcessingSetupException() => error.message,
        FormatException() when !executing => '建议已失效，请重新提问。',
        _ => executing ? '操作或记录保存失败，请先核实实际结果。' : '操作未提交，请重新确认。',
      };
      if (executing && !{'已执行', '已打开页面'}.contains(store.actionReceipts[message.id]) &&
          store.sessions.contains(origin)) {
        origin.messages.add(ChatMessage(id: const Uuid().v4(), role: 'assistant',
          content: '本次操作未确认完成：$detail', timestamp: DateTime.now()));
      }
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(detail)));
      }
    } finally {
      if (!executing) store.actionReceipts.remove(message.id);
      try { await store.save(); } catch (_) { /* visible storage warning */ }
      if (mounted) setState(() {});
    }
  }

  Widget _actionPage(String page) => switch (page) {
    'backup' => const BackupSettingsScreen(),
    'storage' => const StorageManagementScreen(),
    'ai_settings' => const AiSettingsScreen(),
    'nas_settings' => const NasSettingsScreen(),
    'ha_settings' => const HomeAssistantSettingsScreen(),
    'sync_settings' => const SyncSettingsScreen(),
    'notifications' => const NotificationSettingsScreen(),
    'privacy' => const PrivacySettingsScreen(),
    'statistics' => const StatisticsScreen(),
    'inventory' => const InventoryScreen(),
    'shopping' => const ShoppingScreen(),
    'alerts' => const AlertsScreen(),
    _ => const SettingsScreen(),
  };

  @override
  Widget build(BuildContext context) {
    ref.watch(aiConversationStoreProvider);
    ref.watch(aiInventoryPermissionProvider);
    ref.watch(syncWorkspaceIdentityProvider);
    final grantList = _grantList;
    final liveGrants = grantList != null && identical(grantList.session, _currentSession) &&
        ref.watch(nasAppAccessProvider) == NasAppAccess.connected &&
        identical(grantList.home, ref.watch(smartHomeControllerProvider.notifier))
        ? grantList : null;
    final palette = MomoPalette.fromStoredValue(ref.watch(themeNameProvider).valueOrNull);
    final theme = Theme.of(context);

    final welcome = _messages.length == 1 && _messages.first.content.startsWith('你好呀！');
    final preview = _store.replyPreview;
    final hasPreview = preview.trim().isNotEmpty;
    final content = LayoutBuilder(
      builder: (context, constraints) => SafeArea(
          left: false, right: false,
          bottom: false,
          child: Column(
            children: [
              // Session tools share one menu when text or screen size needs space.
              Padding(
                padding: MomoMobileLayout.pageInsets(context),
                child: LayoutBuilder(builder: (context, constraints) {
                  final modelInMenu = MediaQuery.textScalerOf(context).scale(14) > 17;
                  final compact = modelInMenu ||
                      MomoMobileLayout.stack(context, constraints.maxWidth, minimum: 390);
                  return Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    const Expanded(child: MomoPageHeader(title: '助手')),
                    const SizedBox(width: 8),
                    if (!compact) ...[
                      IconButton(tooltip: '新建会话', icon: const Icon(Icons.add_comment_outlined), onPressed: _createNewSession),
                      IconButton(tooltip: '历史会话', icon: const Icon(Icons.history_rounded),
                        onPressed: () => _showHistorySessionsSheet(context)),
                    ],
                    PopupMenuButton<String>(
                      tooltip: '会话选项',
                      icon: const Icon(Icons.more_horiz_rounded),
                      onSelected: (value) {
                        _composerFocus.unfocus();
                        if (value.startsWith('household:')) {
                          final page = HouseholdAiPage.values.byName(value.split(':').last);
                          _openHousehold(page);
                        }
                        if (value == 'new') _createNewSession();
                        if (value == 'history') _showHistorySessionsSheet(context);
                        if (value == 'model') NasAiModels.show(context);
                      },
                      itemBuilder: (_) => [
                        if (compact) const PopupMenuItem(value: 'new', child: Text('新建会话')),
                        if (compact) const PopupMenuItem(value: 'history', child: Text('历史会话')),
                        if (modelInMenu)
                          const PopupMenuItem(value: 'model', child: Text('选择 AI 模型')),
                        if (compact) const PopupMenuDivider(),
                        for (final page in HouseholdAiPage.values)
                          PopupMenuItem(value: 'household:${page.name}', child: Text(page.title)),
                      ],
                    ),
                    if (!modelInMenu && constraints.maxWidth < 360)
                      IconButton(tooltip:'选择 AI 模型',icon:const Icon(Icons.tune_rounded),
                        onPressed:()=>NasAiModels.show(context))
                    else if (!modelInMenu) ConstrainedBox(constraints:BoxConstraints(
                      maxWidth: (constraints.maxWidth - 265).clamp(75.0, 170.0),
                    ),
                      child:OutlinedButton.icon(icon:const Icon(Icons.tune_rounded,size:16),
                        label:Text(ref.watch(selectedAiModelProvider).valueOrNull?.isNotEmpty == true
                          ? ref.watch(selectedAiModelProvider).valueOrNull! : 'NAS 默认模型',maxLines:1,overflow:TextOverflow.ellipsis),
                        onPressed:()=>NasAiModels.show(context))),
                  ]);
                }),
              ),

              if (_store.storageError != null)
                ListTile(
                  title: Text(_store.storageError!, style: const TextStyle(color: Colors.red)),
                  trailing: Wrap(children: [TextButton(onPressed: () async {
                    if (_store.ready) {
                      try { await _store.save(); } catch (_) { /* visible in store */ }
                    } else {
                      await _store.load();
                    }
                  }, child: const Text('重试')),
                    if (_store.canRecoverArchive)
                      TextButton(onPressed: _recoverConversationArchive,
                        child: const Text('重建会话')),
                  ]),
                ),
              if (_store.isRecoveringArchive) const LinearProgressIndicator(),
              // 对话列表
              Expanded(
                child: ListView.builder(
                  controller: _scrollController,
                  keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
                  reverse: !welcome,
                  padding: MomoMobileLayout.pageInsets(context).add(const EdgeInsets.only(bottom: 16)),
                  itemCount: _messages.length + (hasPreview ? 1 : 0),
                  itemBuilder: (context, index) {
                    if (welcome) return _buildWelcome(theme);
                    if (hasPreview && index == 0) {
                      return Padding(
                        padding: const EdgeInsets.fromLTRB(14, 10, 14, 22),
                        child: Text(preview, style: TextStyle(
                          color: theme.colorScheme.onSurface,
                          fontSize: MomoTextSize.title,
                          height: 1.5,
                        )),
                      );
                    }
                    final messageIndex = _messages.length - 1 - index + (hasPreview ? 1 : 0);
                    final msg = _messages[messageIndex];
                    final isUser = msg.role == 'user';
                    final readOnly = msg.role != 'assistant' || msg.isReceipt || msg.isImageQuestion;
                    final action = readOnly ? null : AiInventoryAction.parse(msg.content);
                    final householdLink = readOnly ? null : _householdLink(msg.content);
                    return Align(
                      key: ValueKey(msg.id),
                      alignment: isUser ? Alignment.centerRight : Alignment.centerLeft,
                      child: Container(
                        margin: const EdgeInsets.only(bottom: 12),
                        constraints: BoxConstraints(maxWidth: MediaQuery.sizeOf(context).width * (isUser ? 0.82 : 1)),
                        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                        decoration: BoxDecoration(
                          color: isUser ? theme.colorScheme.primaryContainer : Colors.transparent,
                          borderRadius: BorderRadius.only(
                            topLeft: const Radius.circular(16),
                            topRight: const Radius.circular(16),
                            bottomLeft: Radius.circular(isUser ? 16 : 4),
                            bottomRight: Radius.circular(isUser ? 4 : 16),
                          ),
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            if (isUser && msg.isReceipt)
                              const Icon(Icons.receipt_long_outlined, size: 20),
                            if (isUser && msg.isImageQuestion)
                              const Icon(Icons.image_outlined, size: 20, semanticLabel: '图片'),
                            if (!readOnly)
                              AssistantMessageBody(content: msg.content)
                            else
                              SelectableText(
                                msg.content,
                                style: TextStyle(
                                  color: theme.colorScheme.onSurface,
                                  fontSize: MomoTextSize.title,
                                  height: 1.5,
                                ),
                              ),
                            if (liveGrants != null && !isUser && messageIndex > 0 &&
                                _messages[messageIndex - 1].id == liveGrants.messageId &&
                                liveGrants.review.features.isNotEmpty)
                              Padding(
                                padding: const EdgeInsets.only(top: 12),
                                child: SelectableText(liveGrants.review.listing),
                              ),
                            if (householdLink != null)
                              TextButton(
                                onPressed: () => _openHousehold(householdLink.page, query: householdLink.query),
                                child: Text(householdLink.page.title),
                              ),
                            if (action != null)
                              AssistantActionEntry(
                                label: action.isPurchasePlan
                                    ? '加入采购清单'
                                    : '查看并确认操作',
                                receipt: _store.actionReceipts[msg.id],
                                onPressed: _store.actionReceipts.containsKey(msg.id) ||
                                    !(ref.watch(aiInventoryPermissionProvider).valueOrNull ?? false)
                                    ? null : () => _confirmInventoryAction(msg),
                              ),
                          ],
                        ),
                      ),
                    );
                  },
                ),
              ),

              if (_receiptProgress != null || (_isLoading && !hasPreview && _store.storageError == null))
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 6),
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(strokeWidth: 2, color: theme.colorScheme.primary),
                      ),
                      const SizedBox(width: 8),
                      Flexible(child: Text(_receiptProgress ?? '${palette.mascotName} 正在思考…', style: theme.textTheme.bodySmall)),
                    ],
                  ),
                ),

              _buildComposer(constraints.maxHeight),
            ],
          ),
        ),
    );
    return Scaffold(body: Padding(
      padding: EdgeInsets.only(bottom: MomoDockInsets.bottomOf(context)),
      child: content,
    ));
  }

  Widget _buildComposer(double availableHeight) {
    final disabled = _isLoading || _handlingReceipt || _checkingConsent;
    final image = _attachedImage;
    return Padding(
      padding: MomoMobileLayout.pageInsets(context).add(
        const EdgeInsets.only(top: 8, bottom: 12),
      ),
      child: MomoCard(
        margin: EdgeInsets.zero,
        borderRadius: 22,
        padding: const EdgeInsets.fromLTRB(14, 10, 8, 8),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (image != null) _buildImagePreview(image, disabled),
            Row(
              crossAxisAlignment: CrossAxisAlignment.end,
              children: [
                IconButton(
                  tooltip: '添加图片',
                  icon: const Icon(Icons.add_photo_alternate_outlined),
                  onPressed: disabled ? null : _pickImage,
                ),
                Expanded(
                  child: ConstrainedBox(
                    constraints: BoxConstraints(
                      maxHeight: (availableHeight / 3).clamp(48.0, double.infinity),
                    ),
                    child: TextField(
                      controller: _textController,
                      focusNode: _composerFocus,
                      // Read-only SelectableText bubbles have their own tap region.
                      groupId: _composerFocus,
                      onTapOutside: (_) => _composerFocus.unfocus(),
                      decoration: const InputDecoration(
                        hintText: '问问家里的事…',
                        hintStyle: TextStyle(fontSize: MomoTextSize.body),
                        border: InputBorder.none,
                        enabledBorder: InputBorder.none,
                        focusedBorder: InputBorder.none,
                        filled: false,
                        contentPadding: EdgeInsets.symmetric(vertical: 10),
                        isDense: true,
                      ),
                      minLines: 1,
                      maxLines: 5,
                      onSubmitted: (_) => _sendMessage(),
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                IconButton.filled(
                  tooltip: '发送消息',
                  icon: const Icon(Icons.arrow_upward_rounded, size: 20),
                  onPressed: disabled ? null : () => _sendMessage(),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildImagePreview(XFile image, bool disabled) => Row(
    children: [
      ClipRRect(
        borderRadius: BorderRadius.circular(8),
        child: Image.file(
          File(image.path),
          width: 52,
          height: 52,
          cacheWidth: 156,
          fit: BoxFit.cover,
          semanticLabel: '待发送图片',
          errorBuilder: (_, _, _) => const SizedBox(
            width: 52,
            height: 52,
            child: Icon(Icons.image_outlined),
          ),
        ),
      ),
      IconButton(
        tooltip: '移除图片',
        icon: const Icon(Icons.close_rounded),
        onPressed: disabled ? null : () => setState(() => _imageDraft = null),
      ),
      PopupMenuButton<String>(
        tooltip: '图片操作',
        enabled: !disabled,
        onSelected: (_) => _sendReceipt(image),
        itemBuilder: (_) => const [
          PopupMenuItem(value: 'receipt', child: Text('识别小票并入库')),
        ],
      ),
    ],
  );

  Widget _buildWelcome(ThemeData theme) => Padding(
    padding: const EdgeInsets.only(top: 24, bottom: 12),
    child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Container(padding: const EdgeInsets.all(17),
        decoration: BoxDecoration(color: theme.colorScheme.primaryContainer,
          borderRadius: BorderRadius.circular(24)),
        child: Icon(Icons.auto_awesome_outlined, size: 32, color: theme.colorScheme.primary)),
      const SizedBox(height: 22),
      for (final entry in [
        (Icons.schedule_outlined, '哪些物品需要先用？'),
        (Icons.shopping_bag_outlined, '帮我整理下次采买清单'),
        (Icons.chair_outlined, '家里有哪些已授权设备？'),
      ]) DecoratedBox(decoration: BoxDecoration(border: Border(bottom: BorderSide(
        color: theme.colorScheme.onSurface.withValues(alpha: .08)))),
        child: ListTile(contentPadding: EdgeInsets.zero,
        leading: Icon(entry.$1, color: theme.colorScheme.primary),
        title: Text(entry.$2, style: theme.textTheme.bodyMedium),
        trailing: const Icon(Icons.north_east_rounded, size: 16),
        onTap: _isLoading || _handlingReceipt ? null : () => _sendMessage(entry.$2))),
    ]),
  );

  void _showHistorySessionsSheet(BuildContext context) {
    final theme = Theme.of(context);

    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (sheetCtx) {
        return StatefulBuilder(
          builder: (ctx, setSheetState) {
            return Container(
              constraints: BoxConstraints(
                maxHeight: MediaQuery.sizeOf(context).height * 0.65,
              ),
              padding: EdgeInsets.fromLTRB(16, 16, 16, MediaQuery.of(sheetCtx).padding.bottom + 16),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Center(
                    child: Container(
                      width: 40,
                      height: 4,
                      decoration: BoxDecoration(
                        color: Colors.grey.withValues(alpha: 0.3),
                        borderRadius: BorderRadius.circular(2),
                      ),
                    ),
                  ),
                  const SizedBox(height: 16),
                  Row(
                    children: [
                      const Icon(Icons.history_rounded, size: 20),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          '对话历史与会话列表',
                          style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.bold),
                        ),
                      ),
                      FilledButton.tonalIcon(
                        onPressed: () {
                          Navigator.of(sheetCtx).pop();
                          _createNewSession();
                        },
                        icon: const Icon(Icons.add, size: 16),
                        label: const Text('新会话', style: TextStyle(fontSize: MomoTextSize.caption)),
                      ),
                    ],
                  ),
                  const SizedBox(height: 12),
                  const Divider(height: 1),
                  const SizedBox(height: 8),
                  Expanded(
                    child: ListView.separated(
                      itemCount: _sessions.length,
                      separatorBuilder: (_, __) => const SizedBox(height: 8),
                      itemBuilder: (ctx, index) {
                        final session = _sessions[index];
                        final isCurrent = session.id == _currentSessionId;
                        final userMessagesCount = session.messages.where((m) => m.role == 'user').length;
                        final timeStr = '${session.createdAt.month}月${session.createdAt.day}日 ${session.createdAt.hour.toString().padLeft(2, "0")}:${session.createdAt.minute.toString().padLeft(2, "0")}';

                        return Material(
                          color: isCurrent
                              ? theme.colorScheme.primary.withValues(alpha: 0.12)
                              : theme.colorScheme.surface,
                          borderRadius: BorderRadius.circular(14),
                          child: InkWell(
                            borderRadius: BorderRadius.circular(14),
                            onTap: () {
                              Navigator.of(sheetCtx).pop();
                              _switchSession(session.id);
                            },
                            child: Padding(
                              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                              child: Row(
                                children: [
                                  Icon(
                                    isCurrent ? Icons.chat_bubble : Icons.chat_bubble_outline,
                                    size: 18,
                                    color: isCurrent ? theme.colorScheme.primary : Colors.grey,
                                  ),
                                  const SizedBox(width: 12),
                                  Expanded(
                                    child: Column(
                                      crossAxisAlignment: CrossAxisAlignment.start,
                                      children: [
                                        Text(
                                          session.title,
                                          style: TextStyle(
                                            fontSize: MomoTextSize.body,
                                            fontWeight: isCurrent ? FontWeight.bold : FontWeight.w500,
                                            color: isCurrent ? theme.colorScheme.primary : null,
                                          ),
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                        ),
                                        const SizedBox(height: 2),
                                        Text(
                                          '$timeStr · $userMessagesCount 条对话',
                                          style: const TextStyle(fontSize: MomoTextSize.caption, color: Colors.grey),
                                        ),
                                      ],
                                    ),
                                  ),
                                  IconButton(
                                    visualDensity: VisualDensity.compact,
                                    icon: const Icon(Icons.delete_outline, size: 18, color: Colors.grey),
                                    onPressed: () {
                                      _deleteSession(session.id);
                                      setSheetState(() {});
                                    },
                                  ),
                                ],
                              ),
                            ),
                          ),
                        );
                      },
                    ),
                  ),
                ],
              ),
            );
          },
        );
      },
    );
  }

}
