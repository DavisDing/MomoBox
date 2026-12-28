import '../../app/momo_typography.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../application/nas_connection_service.dart';
import '../../domain/models/nas_homeassistant_models.dart';
import '../../domain/models/smart_home_models.dart';
import '../controllers/providers.dart';
import '../widgets/momo_components.dart';
import '../widgets/momo_floating_dock.dart';
import '../controllers/smart_home_controller.dart';
import '../controllers/nas_account_controller.dart';
import 'ha_linkage_settings_screen.dart';
import 'ha_device_layout_screen.dart';
import 'nas_settings_screen.dart';

class HomeAssistantSettingsScreen extends ConsumerStatefulWidget {
  const HomeAssistantSettingsScreen({super.key, this.onOpenNasSettings});

  final VoidCallback? onOpenNasSettings;

  @override
  ConsumerState<HomeAssistantSettingsScreen> createState() => _HomeAssistantSettingsScreenState();
}

class _HomeAssistantSettingsScreenState extends ConsumerState<HomeAssistantSettingsScreen> {
  final _nameController = TextEditingController(text: 'Home Assistant');
  final _haUrlController = TextEditingController();
  final _tokenController = TextEditingController();
  final _formKey = GlobalKey<FormState>();
  final _scrollController = ScrollController();
  final _permissionAnchors = <String, GlobalKey>{};
  int _userScrollRevision = 0;

  String? _hydratedIntegrationId;
  bool _formDirty = false;
  String? _permissionRole;
  bool _showReadOnlyEntities = false;

  @override
  void initState() {
    super.initState();
    _nameController.addListener(_markFormDirty);
    _haUrlController.addListener(_markFormDirty);
    _tokenController.addListener(_markFormDirty);
  }

  @override
  void dispose() {
    _scrollController.dispose();
    _nameController
      ..removeListener(_markFormDirty)
      ..dispose();
    _haUrlController
      ..removeListener(_markFormDirty)
      ..dispose();
    _tokenController
      ..removeListener(_markFormDirty)
      ..dispose();
    super.dispose();
  }

  void _markFormDirty() {
    if (!_formDirty) _formDirty = true;
  }

  void _hydrateFromState(SmartHomeState homeState) {
    final integration = homeState.activeIntegration;
    if (integration == null || _formDirty || _hydratedIntegrationId == integration.id) return;

    _nameController.text = integration.name;
    _haUrlController.text = integration.baseUrl.toString();
    // The NAS API never returns the stored token. It must be entered again
    // when saving an existing integration, so it is never exposed in the UI.
    _tokenController.clear();
    _formDirty = false;
    _hydratedIntegrationId = integration.id;
  }

  Uri? _parseHaUrl(String value) {
    final uri = Uri.tryParse(value.trim());
    if (uri == null ||
        (uri.scheme != 'http' && uri.scheme != 'https') ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty ||
        uri.query.isNotEmpty ||
        uri.fragment.isNotEmpty ||
        (uri.path.isNotEmpty && uri.path != '/') ||
        (uri.port != -1 && (uri.port < 1 || uri.port > 65535))) {
      return null;
    }
    return uri.replace(path: '', query: '', fragment: '');
  }

  Future<void> _saveIntegration() async {
    if (!_canManageIntegration) return;
    if (!(_formKey.currentState?.validate() ?? false)) return;
    final url = _parseHaUrl(_haUrlController.text);
    if (url == null) return;

    final controller = ref.read(smartHomeControllerProvider.notifier);
    await controller.configureIntegration(
      name: _nameController.text.trim(),
      baseUrl: url,
      accessToken: _tokenController.text.trim(),
    );
    if (!mounted) return;
    final saved = ref.read(smartHomeControllerProvider);
    if (saved.commandError != null || saved.integrations.isEmpty) return;
    setState(() {
      _formDirty = false;
      _hydratedIntegrationId = ref.read(smartHomeControllerProvider).activeIntegration?.id;
    });
  }

  Future<void> _testIntegration() async {
    if (!_canManageIntegration) return;
    await ref.read(smartHomeControllerProvider.notifier).testIntegration();
  }

  bool get _canManageIntegration {
    final account = ref.read(nasAccountProvider);
    final role = account.family.current?.membership.role;
    return account.isAuthenticated && !account.isLoading &&
        account.family.hasFamily && (role == 'owner' || role == 'admin');
  }

  String? _setupRequirement(NasAccountState account) {
    if (account.isLoading) return '正在核验 NAS 登录和家庭身份，请稍候。';
    if (!account.isAuthenticated) return '请先配置并连接 NAS、登录 NAS 账号，再创建或加入家庭。';
    if (!account.family.hasFamily) {
      return account.family.status == NasFamilyStatus.error
          ? '家庭身份读取失败，请前往 NAS 设置刷新家庭与设备，必要时重新登录。'
          : '请先在 NAS 设置中创建或加入家庭，再配置 Home Assistant。';
    }
    final role = account.family.current?.membership.role;
    if (role != 'owner' && role != 'admin') return '仅家庭创建者或管理员可保存和测试 HA 连接；普通成员可使用已授权的设备。';
    return null;
  }

  Future<void> _refresh() async {
    await ref.read(smartHomeControllerProvider.notifier).refresh();
  }

  bool _searching = false;
  SmartHomeController? _scanned;
  int _changes = 0;

  Future<void> _discoverEntities({bool automatic = false}) async {
    if (!mounted || !_canManageIntegration || _searching) return;
    final controller = ref.read(smartHomeControllerProvider.notifier);
    setState(() => _searching = true);
    try {
      final plan = await controller.previewDiscovery();
      if (!mounted || !_canManageIntegration ||
          !identical(controller, ref.read(smartHomeControllerProvider.notifier))) {
        return;
      }
      setState(() => _changes = plan.changes.length);
      if (automatic) return;
      final apply = await showDialog<bool>(
        context: context,
        builder: (context) => Consumer(builder: (context, ref, _) {
          ref.watch(nasAccountProvider);
          if (!_canManageIntegration ||
              !identical(controller, ref.watch(smartHomeControllerProvider.notifier))) {
            return const AlertDialog(content: Text('账号已变化，请返回。'));
          }
          return AlertDialog(
            title: Text('${plan.devices} 台设备 · ${plan.entities} 个实体'),
            content: SizedBox(
              width: double.maxFinite,
              child: plan.changes.isEmpty ? const Text('没有目录变动。') : ListView.builder(
                shrinkWrap: true,
                itemCount: plan.changes.length,
                itemBuilder: (_, i) => Padding(
                  padding: const EdgeInsets.only(bottom: 10),
                  child: Text(plan.changes[i]),
                ),
              ),
            ),
            actions: [
              TextButton(onPressed: () => Navigator.pop(context), child: const Text('返回')),
              FilledButton(onPressed: () => Navigator.pop(context, true), child: const Text('更新目录')),
            ],
          );
        }),
      );
      if (apply == true && mounted && _canManageIntegration &&
          identical(controller, ref.read(smartHomeControllerProvider.notifier))) {
        final applied = await controller.discoverEntities(plan: plan);
        if (applied && mounted &&
            identical(controller, ref.read(smartHomeControllerProvider.notifier))) {
          setState(() => _changes = 0);
        }
      }
    } catch (_) {
      if (!automatic && mounted) {
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('无法预览，请检查 HA 连接并重试。')));
      }
    } finally {
      if (mounted) setState(() => _searching = false);
    }
  }

  NasHaEntityPermission? _permissionFor(SmartHomeState state, NasHaEntity entity) {
    final role = _permissionRole ?? ref.read(nasAccountProvider).family.current?.membership.role;
    final permission = state.permissions.where((permission) {
      return permission.integrationId == entity.integrationId && permission.entityId == entity.entityId && permission.role == role;
    }).firstOrNull;
    if (permission != null) return permission;
    if (!_canManageIntegration) return null;
    if (role == null) return null;
    return NasHaEntityPermission(
      integrationId: entity.integrationId,
      entityId: entity.entityId,
      role: role,
      canView: false,
      canControl: false,
      allowedCommands: const [],
    );
  }

  NasHaEntityState? _stateFor(SmartHomeState state, NasHaEntity entity) {
    return state.entityStates['${entity.integrationId}::${entity.entityId}'];
  }

  Future<void> _updatePermission(
    NasHaEntityPermission permission, {
    bool? canView,
    bool? canControl,
    List<String>? allowedCommands,
  }) async {
    final anchor = _permissionAnchor(permission, control: canControl != null);
    final before = anchor.currentContext?.findRenderObject();
    final beforeY = before is RenderBox
        ? before.localToGlobal(Offset.zero).dy
        : null;
    final scrollRevision = _userScrollRevision;
    final controller = ref.read(smartHomeControllerProvider.notifier);
    final nextCanView = canView ?? permission.canView;
    final nextCanControl = nextCanView ? (canControl ?? permission.canControl) : false;
    await controller.updatePermission(
      NasHaEntityPermission(
        integrationId: permission.integrationId,
        entityId: permission.entityId,
        role: permission.role,
        canView: nextCanView,
        canControl: nextCanControl,
        allowedCommands: nextCanControl
            ? (allowedCommands ?? permission.allowedCommands)
            : const [],
      ),
    );
    if (!mounted || beforeY == null) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted ||
          scrollRevision != _userScrollRevision ||
          !identical(controller, ref.read(smartHomeControllerProvider.notifier)) ||
          !_scrollController.hasClients) {
        return;
      }
      final after = anchor.currentContext?.findRenderObject();
      if (after is! RenderBox || !after.hasSize) return;
      final delta = after.localToGlobal(Offset.zero).dy - beforeY;
      if (delta.abs() < .5) return;
      final position = _scrollController.position;
      _scrollController.jumpTo(
        (position.pixels + delta).clamp(
          position.minScrollExtent,
          position.maxScrollExtent,
        ),
      );
    });
  }

  GlobalKey _permissionAnchor(
    NasHaEntityPermission permission, {
    required bool control,
  }) => _permissionAnchors.putIfAbsent(
    '${permission.integrationId}::${permission.entityId}:${permission.role}:${control ? 'control' : 'view'}',
    GlobalKey.new,
  );

  @override
  Widget build(BuildContext context) {
    final homeState = ref.watch(smartHomeControllerProvider);
    final nasState = ref.watch(nasConnectionProvider);
    final account = ref.watch(nasAccountProvider);
    final setupRequirement = _setupRequirement(account);
    _hydrateFromState(homeState);
    final controller = ref.watch(smartHomeControllerProvider.notifier);
    if (setupRequirement == null && homeState.integrations.isNotEmpty &&
        !homeState.isLoading && !_searching && !identical(_scanned, controller)) {
      _scanned = controller;
      _changes = 0;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && identical(controller, ref.read(smartHomeControllerProvider.notifier))) {
          _discoverEntities(automatic: true);
        }
      });
    }

    return Scaffold(
      appBar: MomoAppBar.adaptive(
        context,
        title: const Text('Home Assistant 连接配置'),
        actions: [
          IconButton(
            tooltip: '刷新集成、实体和权限',
            onPressed: homeState.isLoading ? null : _refresh,
            icon: const Icon(Icons.refresh_rounded),
          ),
        ],
      ),
      body: NotificationListener<UserScrollNotification>(
        onNotification: (notification) {
          if (notification.depth == 0) _userScrollRevision++;
          return false;
        },
        child: ListView(
          key: const PageStorageKey('ha-settings-page'),
          controller: _scrollController,
          padding: EdgeInsets.fromLTRB(
            16, 16, 16, 16 + MomoDockInsets.bottomOf(context),
          ),
          children: [
            _buildStatusCard(homeState, nasState),
            const SizedBox(height: 12),
            if (setupRequirement != null) ...[
              MomoCard(key:const ValueKey('ha-setup-required'),child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(setupRequirement),
                  TextButton.icon(
                    onPressed: widget.onOpenNasSettings ??
                        () => Navigator.of(context).push(MaterialPageRoute<void>(
                          builder: (_) => const NasSettingsScreen(),
                        )),
                    icon: const Icon(Icons.family_restroom),
                    label: const Text('前往 NAS 与家庭设置'),
                  ),
                ],
              )),
              const SizedBox(height: 12),
            ],
            if (homeState.message != null || homeState.commandError != null)
              _buildFeedbackCard(homeState),
            if (homeState.message != null || homeState.commandError != null) const SizedBox(height: 12),
            _buildConnectionForm(homeState),
            const SizedBox(height: 12),
            if (_canManageIntegration && homeState.integrations.isNotEmpty)
              Card(
                child: ListTile(
                  leading: const Icon(Icons.local_laundry_service_outlined),
                  title: const Text('设备耗材联动'),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () => Navigator.of(context).push(MaterialPageRoute<void>(
                    builder: (_) => const HaLinkageSettingsScreen(),
                  )),
                ),
              ),
            if (_canManageIntegration && homeState.integrations.isNotEmpty)
              Card(
                child: ListTile(
                  leading: const Icon(Icons.devices_other_rounded),
                  title: const Text('设备组合'),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () => Navigator.of(context).push(MaterialPageRoute<void>(
                    builder: (_) => const HaDeviceLayoutScreen(),
                  )),
                ),
              ),
            _buildEntitiesCard(homeState),
            const SizedBox(height: 12),
            _buildSecurityCard(),
          ],
        ),
      ),
    );
  }

  Widget _buildStatusCard(SmartHomeState state, NasConnectionState nasState) {
    final status = _statusPresentation(state, nasState);
    final integration = state.activeIntegration;

    return MomoCard(
      key: const ValueKey('ha-status'),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Container(
            padding: const EdgeInsets.all(8),
            decoration: BoxDecoration(
              color: status.color.withValues(alpha: 0.15),
              shape: BoxShape.circle,
            ),
            child: Icon(Icons.hub_rounded, color: status.color, size: 22),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text('Home Assistant 集成', style: TextStyle(fontWeight: FontWeight.bold, fontSize: MomoTextSize.body)),
                const SizedBox(height: 4),
                Text(status.description, style: const TextStyle(fontSize: MomoTextSize.caption, color: Colors.grey)),
                if (integration != null) ...[
                  const SizedBox(height: 6),
                  Text(
                    '${integration.name} · ${integration.baseUrl}',
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontSize: MomoTextSize.caption),
                  ),
                ],
              ],
            ),
          ),
          const SizedBox(width: 8),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
            decoration: BoxDecoration(
              color: status.color.withValues(alpha: 0.12),
              borderRadius: BorderRadius.circular(10),
            ),
            child: Text(
              status.label,
              style: TextStyle(fontSize: MomoTextSize.caption, color: status.color, fontWeight: FontWeight.bold),
            ),
          ),
        ],
      ),
    );
  }

  ({String label, String description, Color color}) _statusPresentation(
    SmartHomeState state,
    NasConnectionState nasState,
  ) {
    final account = ref.read(nasAccountProvider);
    if (account.isLoading) {
      return (label: '核验中', description: '正在核验 NAS 登录和家庭身份。', color: Colors.blue);
    }
    if (account.isAuthenticated && !account.family.hasFamily) {
      return (label: '需核验家庭', description: _setupRequirement(account)!, color: Colors.orange);
    }
    if (!account.isAuthenticated ||
        (nasState.status != NasConnectionStatus.connected && !state.nasOnline)) {
      return (
        label: '需先连接 NAS',
        description: '请先在 NAS 设置中登录并连接服务器。',
        color: Colors.orange,
      );
    }
    switch (state.haStatus) {
      case HaConnectionStatus.online:
        return (label: '在线', description: 'Home Assistant 连接正常，实体状态来自 NAS。', color: Colors.green);
      case HaConnectionStatus.stale:
        return (label: '状态过期', description: '已连接，但部分实体状态可能不是最新状态。', color: Colors.orange);
      case HaConnectionStatus.syncing:
        return (label: '连接中', description: '正在从 NAS 读取 Home Assistant 集成和实体。', color: Colors.blue);
      case HaConnectionStatus.offline:
        return (label: '离线', description: 'NAS 已连接，但 Home Assistant 当前不可用。', color: Colors.red);
      case HaConnectionStatus.unconfigured:
        return (label: '未配置', description: '尚未保存 Home Assistant 集成配置。', color: Colors.grey);
    }
  }

  Widget _buildFeedbackCard(SmartHomeState state) {
    final isError = state.commandError != null || state.haStatus == HaConnectionStatus.offline;
    final text = state.commandError ?? state.message!;
    return Card(
      key: const ValueKey('ha-feedback'),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(isError ? Icons.error_outline_rounded : Icons.info_outline_rounded,
                size: 20, color: isError ? Theme.of(context).colorScheme.error : Theme.of(context).colorScheme.primary),
            const SizedBox(width: 8),
            Expanded(child: Text(text, style: const TextStyle(fontSize: MomoTextSize.caption, height: 1.4))),
          ],
        ),
      ),
    );
  }

  Widget _buildConnectionForm(SmartHomeState state) {
    final isLoading = state.isLoading;
    return Card(
      key: const ValueKey('ha-connection-form'),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Form(
          key: _formKey,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text('连接参数配置', style: TextStyle(fontWeight: FontWeight.bold, fontSize: MomoTextSize.body)),
              const SizedBox(height: 6),
              const Text(
                '配置会保存到已连接的 NAS；令牌由 NAS 保管，页面不会回显已有令牌。',
                style: TextStyle(fontSize: MomoTextSize.caption, color: Colors.grey),
              ),
              const SizedBox(height: 12),
              TextFormField(
                controller: _nameController,
                enabled: !isLoading,
                textInputAction: TextInputAction.next,
                decoration: const InputDecoration(
                  labelText: '连接名称',
                  hintText: '例如：家里的 Home Assistant',
                  prefixIcon: Icon(Icons.label_outline_rounded),
                ),
                validator: (value) {
                  final text = value?.trim() ?? '';
                  if (text.isEmpty) return '请输入连接名称。';
                  if (text.length > 120) return '连接名称不能超过 120 个字符。';
                  return null;
                },
              ),
              const SizedBox(height: 12),
              TextFormField(
                controller: _haUrlController,
                enabled: !isLoading,
                keyboardType: TextInputType.url,
                textInputAction: TextInputAction.next,
                decoration: const InputDecoration(
                  labelText: 'Home Assistant 地址',
                  hintText: 'http://homeassistant.local:8123',
                  prefixIcon: Icon(Icons.link_rounded),
                ),
                validator: (value) => _parseHaUrl(value ?? '') == null
                    ? '请输入有效的 http(s) 地址，不要包含路径、查询参数或片段。'
                    : null,
              ),
              const SizedBox(height: 12),
              TextFormField(
                controller: _tokenController,
                enabled: !isLoading,
                obscureText: true,
                enableSuggestions: false,
                autocorrect: false,
                textInputAction: TextInputAction.done,
                decoration: const InputDecoration(
                  labelText: '长期访问令牌',
                  hintText: '新建或更新配置时重新输入令牌',
                  prefixIcon: Icon(Icons.key_rounded),
                ),
                validator: (value) {
                  final text = value?.trim() ?? '';
                  if (text.length < 16) return '请输入有效的长期访问令牌。';
                  if (text.length > 4096) return '令牌长度超过限制。';
                  if (text.contains(RegExp(r'[\u0000-\u001F\u007F]'))) return '令牌不能包含控制字符。';
                  return null;
                },
              ),
              const SizedBox(height: 14),
              Row(
                children: [
                  Expanded(
                    child: FilledButton.icon(
                      onPressed: isLoading || !_canManageIntegration ? null : _saveIntegration,
                      icon: isLoading
                          ? const SizedBox(
                              width: 16,
                              height: 16,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : const Icon(Icons.save_outlined),
                      label: const Text('保存配置'),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: OutlinedButton.icon(
                      onPressed: isLoading || !_canManageIntegration || state.integrations.isEmpty ? null : _testIntegration,
                      icon: const Icon(Icons.network_check_rounded),
                      label: const Text('测试连接'),
                    ),
                  ),
                ],
              ),
              if (isLoading) ...[
                const SizedBox(height: 10),
                const LinearProgressIndicator(),
              ],
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildEntitiesCard(SmartHomeState state) {
    final entities = _canManageIntegration && state.entityCatalog.isNotEmpty
        ? state.entityCatalog : state.entities;
    final controller = ref.read(smartHomeControllerProvider.notifier);
    final controllable = entities.where((entity) => controller.grantableCommands(entity).isNotEmpty).toList();
    final readOnly = entities.where((entity) => controller.grantableCommands(entity).isEmpty).toList();
    final visibleEntities = _showReadOnlyEntities ? readOnly : controllable;
    return Card(
      // Feedback can appear above this section after a grant or a failure.
      // Keep the same subtree so expanded rows do not collapse and clamp the
      // scroll position to the now-shorter list's end.
      key: const ValueKey('ha-entity-permissions'),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                const Icon(Icons.checklist_rounded, size: 20),
                const SizedBox(width: 8),
                const Expanded(
                  child: Text('实体权限与状态', style: TextStyle(fontWeight: FontWeight.bold, fontSize: MomoTextSize.body)),
                ),
              ],
            ),
            const SizedBox(height: 6),
            const Text(
              '实体来自 NAS 的真实发现结果。权限开关只修改 NAS 侧白名单，不会直接向 Home Assistant 发送未授权服务调用。',
              style: TextStyle(fontSize: MomoTextSize.caption, color: Colors.grey, height: 1.4),
            ),
            const Divider(height: 20),
            if (_canManageIntegration && state.integrations.isNotEmpty) ...[
              OutlinedButton.icon(
                onPressed: state.isLoading || state.isCommandLoading || _searching ? null : () => _discoverEntities(),
                icon: const Icon(Icons.search_rounded),
                label: Text(_changes > 0 ? '发现实体（$_changes 项变动）' : '发现实体'),
              ),
              SizedBox(height: 12 + MediaQuery.textScalerOf(context).scale(MomoTextSize.caption)),
              DropdownButtonFormField<String>(
                isExpanded: true,
                isDense: false,
                itemHeight: null,
                initialValue: _permissionRole ?? ref.read(nasAccountProvider).family.current?.membership.role,
                decoration: const InputDecoration(labelText: '授权角色'),
                items: const [
                  DropdownMenuItem(value: 'owner', child: Text('家庭创建者')),
                  DropdownMenuItem(value: 'admin', child: Text('管理员')),
                  DropdownMenuItem(value: 'member', child: Text('普通成员')),
                ],
                onChanged: state.isLoading ? null : (value) => setState(() => _permissionRole = value),
              ),
              const SizedBox(height: 16),
              if (state.catalogError != null) Text(state.catalogError!),
            ],
            if (entities.isNotEmpty) ...[
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  ChoiceChip(
                    label: Text('可控制 (${controllable.length})'),
                    selected: !_showReadOnlyEntities,
                    onSelected: (_) => setState(() => _showReadOnlyEntities = false),
                  ),
                  ChoiceChip(
                    label: Text('只读数据 (${readOnly.length})'),
                    selected: _showReadOnlyEntities,
                    onSelected: (_) => setState(() => _showReadOnlyEntities = true),
                  ),
                ],
              ),
              const SizedBox(height: 12),
            ],
            if (state.isLoading && entities.isEmpty)
              const Center(child: Padding(padding: EdgeInsets.all(12), child: CircularProgressIndicator()))
            else if (state.integrations.isEmpty)
              const _EmptyHint(icon: Icons.settings_input_component_outlined, text: '保存 Home Assistant 配置后，这里会显示已发现的实体。')
            else if (state.catalogError != null && state.entityCatalog.isEmpty && entities.isEmpty)
              _EmptyHint(icon: Icons.sync_problem_outlined, text: state.catalogError!)
            else if (state.haStatus == HaConnectionStatus.offline && entities.isEmpty)
              const _EmptyHint(icon: Icons.cloud_off_outlined, text: 'Home Assistant 当前离线，暂时无法读取实体。')
            else if (entities.isEmpty && _canManageIntegration)
              const _EmptyHint(icon: Icons.devices_other_outlined, text: '尚未发现实体。请点击“发现实体”重试，并检查 HA 地址和令牌。')
            else if (entities.isEmpty)
              const _EmptyHint(icon: Icons.devices_other_outlined, text: '当前没有可显示的实体，或账号没有查看权限。')
            else if (visibleEntities.isEmpty)
              _EmptyHint(icon: Icons.devices_other_outlined,
                text: _showReadOnlyEntities ? '暂无只读数据实体。' : '暂无可控制实体。')
            else
              ...visibleEntities.map((entity) => _buildEntityTile(state, entity)),
          ],
        ),
      ),
    );
  }

  Widget _buildEntityTile(SmartHomeState state, NasHaEntity entity) {
    final permission = _permissionFor(state, entity);
    final commands = ref.read(smartHomeControllerProvider.notifier).grantableCommands(entity);
    const individualCommands = {
      'set_fan_mode': '设置空调风速',
      'volume_down': '降低音量',
      'volume_up': '提高音量',
      'volume_mute': '静音与取消静音',
    };
    final defaultCommands = commands
        .where((command) => !individualCommands.containsKey(command))
        .toList(growable: false);
    final remoteState = _stateFor(state, entity);
    final key = '${entity.integrationId}::${entity.entityId}';
    final stale = state.staleEntityIds.contains(key);
    final denied = state.accessDeniedEntityIds.contains(key);
    final currentState = remoteState?.state ?? entity.currentState ?? '暂无状态';

    return Container(
      key: ValueKey('ha-entity-$key'),
      margin: const EdgeInsets.only(bottom: 8),
      decoration: BoxDecoration(
        border: Border.all(color: Theme.of(context).dividerColor),
        borderRadius: BorderRadius.circular(12),
      ),
      child: ExpansionTile(
        key: PageStorageKey('ha-entity-expansion-$key'),
        shape: const Border(),
        collapsedShape: const Border(),
        tilePadding: const EdgeInsets.symmetric(horizontal: 12),
        childrenPadding: const EdgeInsets.only(left: 12, right: 12, bottom: 8),
        leading: Icon(_entityIcon(entity.domain), color: Theme.of(context).colorScheme.primary),
        title: Text(entity.name, style: const TextStyle(fontSize: MomoTextSize.body, fontWeight: FontWeight.w600)),
        subtitle: Text(
          '${entity.entityId} · ${stale ? '状态可能过期' : _localizedEntityState(currentState)}',
          style: TextStyle(fontSize: MomoTextSize.caption, color: stale || denied ? Colors.orange : Colors.grey),
        ),
        trailing: _permissionBadge(permission, denied),
        children: [
          Align(
            alignment: Alignment.centerLeft,
            child: Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                _statusChip('域：${entity.domain}'),
                if (entity.areaName?.trim().isNotEmpty == true) _statusChip('区域：${entity.areaName}'),
                if (remoteState != null) _statusChip('读取：${_formatTime(remoteState.fetchedAt)}'),
                if (commands.isNotEmpty) _statusChip('支持控制') else _statusChip('只读'),
              ],
            ),
          ),
          if (permission == null)
            const ListTile(
              dense: true,
              contentPadding: EdgeInsets.zero,
              leading: Icon(Icons.lock_outline, size: 18),
              title: Text('未返回此实体的权限记录', style: TextStyle(fontSize: MomoTextSize.caption)),
              subtitle: Text('当前不会在客户端推断或扩大权限。', style: TextStyle(fontSize: MomoTextSize.caption)),
            )
          else ...[
            SwitchListTile.adaptive(
              key: _permissionAnchor(permission, control: false),
              dense: true,
              contentPadding: EdgeInsets.zero,
              title: const Text('允许查看状态', style: TextStyle(fontSize: MomoTextSize.caption)),
              subtitle: Text('角色：${permission.role}', style: const TextStyle(fontSize: MomoTextSize.caption)),
              value: permission.canView,
              activeThumbColor: Theme.of(context).colorScheme.primary,
              onChanged: state.isLoading || !_canManageIntegration ? null : (value) => _updatePermission(permission, canView: value),
            ),
            if (commands.isNotEmpty || permission.canControl)
              SwitchListTile.adaptive(
                key: _permissionAnchor(permission, control: true),
                dense: true,
                contentPadding: EdgeInsets.zero,
                title: const Text('允许控制实体', style: TextStyle(fontSize: MomoTextSize.caption)),
                subtitle: Text(
                  permission.allowedCommands.isNotEmpty
                      ? '允许命令：${permission.allowedCommands.join('、')}'
                      : defaultCommands.isEmpty ? '请勾选要授权的命令'
                      : '开启后允许：${defaultCommands.join('、')}',
                  style: const TextStyle(fontSize: MomoTextSize.caption),
                ),
                value: permission.canControl,
                activeThumbColor: Theme.of(context).colorScheme.primary,
                onChanged: state.isLoading || !_canManageIntegration || !permission.canView ||
                        (!permission.canControl && commands.isEmpty)
                    ? null
                    : (value) => _updatePermission(permission, canControl: value,
                        allowedCommands: permission.allowedCommands.isNotEmpty ? permission.allowedCommands : defaultCommands),
              ),
            if (permission.canControl)
              for (final command in individualCommands.entries)
                if (commands.contains(command.key))
                  CheckboxListTile(
                    key: ValueKey('ha-command-${permission.role}-$key-${command.key}'),
                    contentPadding: EdgeInsets.zero,
                    title: Text(command.value),
                    value: permission.allowedCommands.contains(command.key),
                    onChanged: state.isLoading || state.isCommandLoading ||
                            !_canManageIntegration || !permission.canView
                        ? null
                        : (allowed) {
                            final next = permission.allowedCommands.toSet();
                            if (allowed == true) {
                              next.add(command.key);
                            } else {
                              next.remove(command.key);
                            }
                            _updatePermission(permission, canControl: true,
                                allowedCommands: next.toList());
                          },
                  ),
          ],
        ],
      ),
    );
  }

  Widget _permissionBadge(NasHaEntityPermission? permission, bool denied) {
    final label = denied
        ? '无权限'
        : permission == null
            ? '未返回'
            : permission.canControl
                ? '可控制'
                : permission.canView
                    ? '只读'
                    : '隐藏';
    final color = denied || permission == null
        ? Colors.orange
        : permission.canControl
            ? Colors.green
            : Colors.grey;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 4),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(10),
      ),
      child: Text(label, style: TextStyle(fontSize: MomoTextSize.caption, color: color, fontWeight: FontWeight.bold)),
    );
  }

  Widget _statusChip(String text) {
    return Chip(
      label: Text(text, style: const TextStyle(fontSize: MomoTextSize.caption)),
      visualDensity: VisualDensity.compact,
      padding: EdgeInsets.zero,
    );
  }

  IconData _entityIcon(String domain) {
    switch (domain) {
      case 'light':
        return Icons.lightbulb_outline_rounded;
      case 'media_player':
        return Icons.tv_rounded;
      case 'climate':
        return Icons.thermostat_rounded;
      case 'switch':
        return Icons.toggle_on_outlined;
      case 'washer':
        return Icons.local_laundry_service_outlined;
      case 'lock':
        return Icons.lock_outline_rounded;
      case 'camera':
        return Icons.videocam_outlined;
      default:
        return Icons.devices_other_outlined;
    }
  }

  String _localizedEntityState(String value) {
    const labels = <String, String>{
      'on': '已开启',
      'off': '已关闭',
      'playing': '播放中',
      'paused': '已暂停',
      'idle': '空闲',
      'heat': '制热',
      'cool': '制冷',
      'dry': '除湿',
      'fan_only': '送风',
      'auto': '自动',
      'unavailable': '设备离线',
      'unknown': '状态未知',
    };
    return labels[value.toLowerCase()] ?? value;
  }

  String _formatTime(DateTime value) {
    final local = value.toLocal();
    String twoDigits(int number) => number.toString().padLeft(2, '0');
    return '${local.month}/${local.day} ${twoDigits(local.hour)}:${twoDigits(local.minute)}';
  }

  Widget _buildSecurityCard() {
    return const Card(
      child: Padding(
        padding: EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('安全与权限说明', style: TextStyle(fontWeight: FontWeight.bold, fontSize: MomoTextSize.body)),
            SizedBox(height: 6),
            Text(
              '• Home Assistant 长期访问令牌只提交给已登录的 NAS，并由 NAS 保存；本页面不会显示已保存的令牌。\n'
              '• 实体控制必须同时经过 NAS 权限和 typed command 白名单，客户端不会发送 raw service_data。\n'
              '• Home Assistant 离线、状态过期或权限不足时，页面会明确显示状态，不会伪造在线或执行成功。\n'
              '• 场景、脚本、洗衣机事件和库存自动扣减目前没有接入本页面。',
              style: TextStyle(fontSize: MomoTextSize.caption, height: 1.5, color: Colors.grey),
            ),
          ],
        ),
      ),
    );
  }
}

class _EmptyHint extends StatelessWidget {
  const _EmptyHint({required this.icon, required this.text});

  final IconData icon;
  final String text;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 14),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(icon, size: 20, color: Colors.grey),
          const SizedBox(width: 8),
          Expanded(child: Text(text, style: const TextStyle(fontSize: MomoTextSize.caption, color: Colors.grey, height: 1.4))),
        ],
      ),
    );
  }
}
