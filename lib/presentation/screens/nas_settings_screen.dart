import '../../app/momo_typography.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../application/nas_connection_service.dart';
import '../../application/nas_auth_service.dart';
import '../../domain/models/nas_family_device_models.dart';
import '../../domain/models/nas_models.dart';
import '../controllers/nas_account_controller.dart';
import '../controllers/providers.dart';
import '../widgets/momo_components.dart';
import '../widgets/momo_floating_dock.dart';
import '../widgets/app_feedback.dart';
import '../widgets/nas_auth_dialog.dart';

class NasSettingsScreen extends ConsumerStatefulWidget {
  const NasSettingsScreen({super.key}) : setupFeedback = null;

  const NasSettingsScreen.setup({super.key, required Widget feedback})
    : setupFeedback = feedback;

  final Widget? setupFeedback;

  @override
  ConsumerState<NasSettingsScreen> createState() => _NasSettingsScreenState();
}

class _NasSettingsScreenState extends ConsumerState<NasSettingsScreen> {
  final _serverUrlController = TextEditingController();
  final _familyCodeController = TextEditingController();
  bool _controllersInitialized = false;
  bool _testingConnection = false;

  @override
  void dispose() {
    _serverUrlController.dispose();
    _familyCodeController.dispose();
    super.dispose();
  }

  String _statusTitle(NasConnectionState state) {
    return switch (state.status) {
      NasConnectionStatus.unconfigured => '未配置',
      NasConnectionStatus.checking => '连接中',
      NasConnectionStatus.connected =>
        widget.setupFeedback == null ? '已连接' : '服务可达',
      NasConnectionStatus.unavailable => '服务不可用',
      NasConnectionStatus.failed => '连接失败',
    };
  }

  Color _statusColor(BuildContext context, NasConnectionStatus status) {
    return switch (status) {
      NasConnectionStatus.connected => Colors.green,
      NasConnectionStatus.checking => Theme.of(context).colorScheme.primary,
      NasConnectionStatus.unconfigured => Colors.blueGrey,
      NasConnectionStatus.unavailable || NasConnectionStatus.failed => Colors.orange,
    };
  }

  Future<void> _testConnection() async {
    if (_testingConnection) return;
    FocusManager.instance.primaryFocus?.unfocus();
    setState(() => _testingConnection = true);
    try {
      if (NasConnectionService.normalizeServerUrl(_serverUrlController.text) !=
          null) {
        await ref
            .read(nasConnectionServiceProvider)
            .requestLocalNetworkAccess();
        if (!mounted) return;
      }
      // A denial must not block a NAS reached through a public reverse proxy.
      await ref
          .read(nasConnectionProvider.notifier)
          .refresh(
            serverUrl: _serverUrlController.text,
            familyCode: _familyCodeController.text,
          );
      if (!mounted) return;
      final connection = ref.read(nasConnectionProvider);
      showAppSnackBar(
        context,
        SnackBar(content: Text(connection.message ?? _statusTitle(connection))),
      );

      if (connection.status == NasConnectionStatus.connected) {
        await ref.read(nasAccountProvider.notifier).restore();
      }
    } finally {
      if (mounted) setState(() => _testingConnection = false);
    }
  }

  Future<void> _login() => _showAuthDialog(register: false);

  Future<void> _register() => _showAuthDialog(register: true);

  Future<void> _showAuthDialog({required bool register}) async {
    final success = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (_) => NasAuthDialog(
        register: register,
        onSubmit: (email, password, nickname) async {
          final controller = ref.read(nasAccountProvider.notifier);
          if (register) {
            await controller.register(NasRegisterRequest(
              email: email, password: password, nickname: nickname,
              inviteCode:_familyCodeController.text.trim(),
            ));
          } else {
            await controller.login(NasLoginRequest(email: email, password: password));
          }
          if (!mounted) return 'NAS 设置页面已关闭，请重试。';
          final account = ref.read(nasAccountProvider);
          if (account.isAuthenticated) return null;
          return account.errorMessage ?? 'NAS 账号操作未完成，请重试。';
        },
      ),
    );
    if (success != true || !mounted) return;
    final account = ref.read(nasAccountProvider);
    showAppSnackBar(context, SnackBar(content: Text(
      account.family.hasFamily ? 'NAS 账号已登录，正在自动准备同步。' : 'NAS 账号已登录，正在连接家庭。',
    )));
  }

  Future<void> _joinFamily() async {
    final code = _familyCodeController.text.trim();
    if (code.isEmpty) {
      showAppSnackBar(context, const SnackBar(content: Text('请先填写邀请码。')));
      return;
    }
    await ref.read(nasAccountProvider.notifier).joinFamily(code);
    if (mounted) _showFamilyResult();
  }

  void _showFamilyResult() {
    final account = ref.read(nasAccountProvider);
    showAppSnackBar(
      context,
      SnackBar(
        content: Text(
          account.family.errorMessage ??
              account.errorMessage ??
              (account.family.hasFamily ? '家庭已更新。' : '家庭操作未完成。'),
        ),
      ),
    );
  }

  Future<void> _createInvite() async {
    final invite = await ref.read(nasAccountProvider.notifier).createInvite();
    if (!mounted || invite == null) {
      if (mounted) _showFamilyResult();
      return;
    }
    await showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('家庭邀请码'),
        content: SelectableText(
          '邀请码：${invite.code}\n\n有效期至：${_formatDateTime(invite.expiresAt)}\n剩余次数：${invite.remainingUses}',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('关闭'),
          ),
        ],
      ),
    );
  }

  Future<void> _logoutAll() async {
    final account = ref.read(nasAccountProvider);
    final user = account.auth.user;
    if (user == null || !account.isAuthenticated) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('退出所有设备？'),
        content: Text('${user.email} 将在本机和其他设备上退出登录。其他家庭成员不受影响。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('确认退出'),
          ),
        ],
      ),
    );
    if (!mounted || confirmed != true) return;
    final current = ref.read(nasAccountProvider);
    if (!identical(current.auth, account.auth) || !current.isAuthenticated) return;
    await ref.read(nasAccountProvider.notifier).logout(allDevices: true);
    if (!mounted) return;
    final result = ref.read(nasAccountProvider);
    if (result.status == NasAccountStatus.signedOut && result.errorMessage == null) {
      showAppSnackBar(context, const SnackBar(content: Text('已退出所有设备。')));
    }
  }

  Future<void> _revokeDevice(NasDeviceDto device) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('撤销设备？'),
        content: Text('撤销“${device.deviceName}”后，该设备将不能继续使用 NAS 同步。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('撤销'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    await ref.read(nasAccountProvider.notifier).revokeDevice(device.id);
    if (mounted) _showDeviceResult();
  }

  void _showDeviceResult() {
    final account = ref.read(nasAccountProvider);
    showAppSnackBar(
      context,
      SnackBar(content: Text(account.devices.errorMessage ?? account.errorMessage ?? '设备状态已更新。')),
    );
  }

  String _formatDateTime(DateTime value) {
    final local = value.toLocal();
    String twoDigits(int number) => number.toString().padLeft(2, '0');
    return '${local.year}-${twoDigits(local.month)}-${twoDigits(local.day)} '
        '${twoDigits(local.hour)}:${twoDigits(local.minute)}';
  }

  @override
  Widget build(BuildContext context) {
    final connection = ref.watch(nasConnectionProvider);
    final account = ref.watch(nasAccountProvider);
    final statusColor = _statusColor(context, connection.status);

    if (!_controllersInitialized && connection.serverUrl.isNotEmpty) {
      _serverUrlController.text = connection.serverUrl;
      _familyCodeController.text = connection.familyCode;
      _controllersInitialized = true;
    }

    return Scaffold(
      appBar: MomoAppBar.adaptive(
        context,
        title: Text(
          widget.setupFeedback == null ? 'NAS 协同与家庭共享' : '连接家庭 NAS',
        ),
      ),
      body: ListView(
        padding: EdgeInsets.fromLTRB(
          16, 16, 16, 16 + MomoDockInsets.bottomOf(context),
        ),
        children: [
          _buildConnectionSummary(context, connection, statusColor),
          const SizedBox(height: 12),
          _buildConnectionCard(context, connection),
          const SizedBox(height: 12),
          _buildAccountCard(context, account, connection),
          if (widget.setupFeedback case final feedback?) feedback,
          if (account.isAuthenticated) ...[
            const SizedBox(height: 12),
            _buildFamilyCard(context, account),
            if (account.family.hasFamily) ...[
              const SizedBox(height: 12),
              _buildDeviceCard(context, account),
            ],
          ],
          const SizedBox(height: 12),
          _buildScopeCard(context, connection, statusColor),
        ],
      ),
    );
  }

  Widget _buildConnectionSummary(
    BuildContext context,
    NasConnectionState state,
    Color statusColor,
  ) {
    return MomoCard(
      child: Row(
        children: [
          Container(
            padding: const EdgeInsets.all(10),
            decoration: BoxDecoration(
              color: statusColor.withValues(alpha: 0.15),
              shape: BoxShape.circle,
            ),
            child: Icon(Icons.dns_rounded, color: statusColor, size: 24),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text('NAS 协同服务', style: TextStyle(fontWeight: FontWeight.bold, fontSize: MomoTextSize.title)),
                const SizedBox(height: 4),
                Text(
                  state.serverUrl.isEmpty ? '配置服务地址后进行真实健康检查' : state.serverUrl,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontSize: MomoTextSize.caption, color: Colors.grey),
                ),
              ],
            ),
          ),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
            decoration: BoxDecoration(
              color: statusColor.withValues(alpha: 0.12),
              borderRadius: BorderRadius.circular(12),
            ),
            child: Text(
              _statusTitle(state),
              style: TextStyle(fontSize: MomoTextSize.caption, color: statusColor, fontWeight: FontWeight.bold),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildConnectionCard(
    BuildContext context,
    NasConnectionState state,
  ) {
    final isChecking = _testingConnection || state.status == NasConnectionStatus.checking;
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text('NAS 服务端配置', style: TextStyle(fontWeight: FontWeight.bold, fontSize: MomoTextSize.body)),
            const SizedBox(height: 12),
            TextField(
              controller: _serverUrlController,
              keyboardType: TextInputType.url,
              decoration: const InputDecoration(
                labelText: 'NAS 服务器地址',
                hintText: 'http://192.168.x.x:18473',
                prefixIcon: Icon(Icons.link_rounded),
              ),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _familyCodeController,
              decoration: const InputDecoration(
                labelText: '邀请码（用于加入家庭，可选）',
                hintText: '如 MOMO-FAMILY-888',
                prefixIcon: Icon(Icons.group_work_outlined),
              ),
            ),
            const SizedBox(height: 6),
            Text(
              '连接 NAS 并登录后自动接入家庭和同步。首次使用者创建家庭，后续成员须填写邀请码。账号凭据由安全存储管理。',
              style: Theme.of(context).textTheme.bodySmall,
            ),
            const SizedBox(height: 8),
            const SizedBox(height: 12),
            SizedBox(
              width: double.infinity,
              child: FilledButton.icon(
                onPressed: isChecking ? null : _testConnection,
                icon: isChecking
                    ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
                    : const Icon(Icons.network_check_rounded),
                label: Text(isChecking ? '检测中…' : '测试并保存 NAS 连接'),
              ),
            ),
            if (state.message != null) ...[
              const SizedBox(height: 8),
              Text(state.message!, style: TextStyle(fontSize: MomoTextSize.caption, color: _statusColor(context, state.status))),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildAccountCard(
    BuildContext context,
    NasAccountState account,
    NasConnectionState connection,
  ) {
    final normalizedInput = NasConnectionService.normalizeServerUrl(_serverUrlController.text);
    final canUseAccount = connection.status == NasConnectionStatus.connected &&
        normalizedInput != null &&
        normalizedInput == connection.serverUrl;
    final auth = account.auth;
    final isBusy = account.status == NasAccountStatus.restoring ||
        account.status == NasAccountStatus.signingIn ||
        account.status == NasAccountStatus.signingOut;
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                const Expanded(child: Text('NAS 账号', style: TextStyle(fontWeight: FontWeight.bold, fontSize: MomoTextSize.body))),
                if (isBusy) const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2)),
              ],
            ),
            const SizedBox(height: 8),
            if (!canUseAccount && !auth.isAuthenticated)
              const Text('请先测试并保存可用的 NAS 地址，再登录或注册账号。', style: TextStyle(fontSize: MomoTextSize.caption))
            else if (auth.isAuthenticated) ...[
              Text(auth.user?.nickname ?? '已登录', style: const TextStyle(fontWeight: FontWeight.bold)),
              if (auth.user?.email != null) Text(auth.user!.email, style: const TextStyle(fontSize: MomoTextSize.caption, color: Colors.grey)),
              const SizedBox(height: 10),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  OutlinedButton.icon(
                    onPressed: isBusy || !canUseAccount ? null : () => ref.read(nasAccountProvider.notifier).refreshFamilyAndDevices(),
                    icon: const Icon(Icons.refresh, size: 18),
                    label: const Text('刷新家庭与设备'),
                  ),
                  TextButton.icon(
                    onPressed: isBusy ? null : () => ref.read(nasAccountProvider.notifier).logout(),
                    icon: const Icon(Icons.logout, size: 18),
                    label: const Text('退出登录'),
                  ),
                  TextButton.icon(
                    onPressed: isBusy || !canUseAccount ? null : _logoutAll,
                    icon: const Icon(Icons.devices_outlined, size: 18),
                    label: const Text('退出所有设备'),
                  ),
                ],
              ),
            ] else ...[
              Text(
                auth.status == NasAuthStatus.error ? '登录状态异常，请重试或检查 NAS 服务。' : '未登录 NAS 账号。',
                style: const TextStyle(fontSize: MomoTextSize.caption),
              ),
              const SizedBox(height: 10),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  FilledButton.icon(
                    onPressed: isBusy ? null : _login,
                    icon: const Icon(Icons.login, size: 18),
                    label: const Text('登录'),
                  ),
                  OutlinedButton.icon(
                    onPressed: isBusy ? null : _register,
                    icon: const Icon(Icons.person_add_alt_1, size: 18),
                    label: const Text('注册账号'),
                  ),
                ],
              ),
            ],
            if (account.errorMessage != null) ...[
              const SizedBox(height: 8),
              Text(account.errorMessage!, style: TextStyle(fontSize: MomoTextSize.caption, color: Theme.of(context).colorScheme.error)),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildFamilyCard(
    BuildContext context,
    NasAccountState account,
  ) {
    final family = account.family;
    final isLoading = family.status == NasFamilyStatus.loading;
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                const Expanded(child: Text('家庭与邀请码', style: TextStyle(fontWeight: FontWeight.bold, fontSize: MomoTextSize.body))),
                if (isLoading) const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2)),
              ],
            ),
            const SizedBox(height: 8),
            if (family.hasFamily) ...[
              Text(family.current!.family.name, style: const TextStyle(fontWeight: FontWeight.bold)),
              const SizedBox(height: 4),
              Text('角色：${family.current!.membership.role} · 成员：${family.members.length} 人', style: const TextStyle(fontSize: MomoTextSize.caption, color: Colors.grey)),
              if (family.members.isNotEmpty) ...[
                const SizedBox(height: 8),
                ...family.members.map(
                  (member) => ListTile(
                    dense: true,
                    contentPadding: EdgeInsets.zero,
                    leading: const Icon(Icons.person_outline, size: 20),
                    title: Text(member.nickname),
                    subtitle: Text('${member.email} · ${member.role}'),
                  ),
                ),
              ],
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  FilledButton.icon(
                    onPressed: isLoading ? null : _createInvite,
                    icon: const Icon(Icons.qr_code_2, size: 18),
                    label: const Text('生成邀请码'),
                  ),
                  OutlinedButton.icon(
                    onPressed: isLoading ? null : () => ref.read(nasAccountProvider.notifier).refreshFamilyAndDevices(),
                    icon: const Icon(Icons.refresh, size: 18),
                    label: const Text('刷新成员'),
                  ),
                ],
              ),
            ] else ...[
              const Text('首次使用者将自动创建家庭；此 NAS 已有家庭时，请填写创建者提供的邀请码加入。', style: TextStyle(fontSize: MomoTextSize.caption)),
              const SizedBox(height: 10),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  OutlinedButton.icon(
                    onPressed: isLoading ? null : _joinFamily,
                    icon: const Icon(Icons.group_add_outlined, size: 18),
                    label: const Text('使用邀请码加入'),
                  ),
                ],
              ),
            ],
            if (family.errorMessage != null) ...[
              const SizedBox(height: 8),
              Text(family.errorMessage!, style: TextStyle(fontSize: MomoTextSize.caption, color: Theme.of(context).colorScheme.error)),
            ],
            if (family.membersErrorMessage != null) ...[
              const SizedBox(height: 4),
              Text(family.membersErrorMessage!, style: TextStyle(fontSize: MomoTextSize.caption, color: Theme.of(context).colorScheme.error)),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildDeviceCard(
    BuildContext context,
    NasAccountState account,
  ) {
    final devices = account.devices;
    final isLoading = devices.status == NasDeviceStatus.loading;
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                const Expanded(child: Text('已注册设备', style: TextStyle(fontWeight: FontWeight.bold, fontSize: MomoTextSize.body))),
                if (isLoading) const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2)),
              ],
            ),
            const SizedBox(height: 8),
            if (devices.devices.isEmpty)
              const Text('当前家庭还没有注册设备。', style: TextStyle(fontSize: MomoTextSize.caption))
            else
              ...devices.devices.map(
                (device) => ListTile(
                  dense: true,
                  contentPadding: EdgeInsets.zero,
                  leading: Icon(
                    device.id == devices.currentDeviceId ? Icons.phone_android : Icons.devices_other,
                    color: device.id == devices.currentDeviceId ? Theme.of(context).colorScheme.primary : null,
                  ),
                  title: Text(device.deviceName),
                  subtitle: Text('${device.platform}${device.isCurrent == true ? ' · 当前设备' : ''}'),
                  trailing: IconButton(
                    tooltip: '撤销设备',
                    onPressed: isLoading ? null : () => _revokeDevice(device),
                    icon: const Icon(Icons.remove_circle_outline),
                  ),
                ),
              ),
            const SizedBox(height: 4),
            OutlinedButton.icon(
              onPressed: isLoading ? null : () => ref.read(nasSetupProvider.notifier).prepare(),
              icon: const Icon(Icons.app_registration, size: 18),
              label: const Text('重试设备连接'),
            ),
            if (devices.errorMessage != null) ...[
              const SizedBox(height: 8),
              Text(devices.errorMessage!, style: TextStyle(fontSize: MomoTextSize.caption, color: Theme.of(context).colorScheme.error)),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildScopeCard(
    BuildContext context,
    NasConnectionState state,
    Color statusColor,
  ) {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text('当前接入范围', style: TextStyle(fontWeight: FontWeight.bold, fontSize: MomoTextSize.body)),
            const SizedBox(height: 6),
            Text(
              '登录后自动准备设备和家庭数据。日常同步无需配置；断网时可以查看已缓存资料，恢复连接后自动同步。HA 可选，AI 服务由 NAS 部署者配置。',
              style: TextStyle(fontSize: MomoTextSize.caption, height: 1.5, color: Theme.of(context).textTheme.bodySmall?.color),
            ),
            if (state.message != null) ...[
              const SizedBox(height: 8),
              Text(state.message!, style: TextStyle(fontSize: MomoTextSize.caption, color: statusColor)),
            ],
          ],
        ),
      ),
    );
  }
}
