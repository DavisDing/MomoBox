import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../domain/models/nas_family_device_models.dart';
import '../controllers/nas_account_controller.dart';
import '../controllers/providers.dart';
import 'app_feedback.dart';

String familyRoleName(String role) => switch (role) {
  'owner' => '创建人',
  'admin' => '管理员',
  'member' => '普通成员',
  _ => '未知角色',
};

enum _MemberAction { promote, demote, remove }

class NasFamilyMembers extends ConsumerStatefulWidget {
  const NasFamilyMembers({super.key});

  @override
  ConsumerState<NasFamilyMembers> createState() => _NasFamilyMembersState();
}

class _NasFamilyMembersState extends ConsumerState<NasFamilyMembers> {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && ref.read(nasAccountProvider).family.canManage) {
        ref.read(nasAccountProvider.notifier).refreshFamilyManagement();
      }
    });
  }

  Future<void> _confirm({
    required NasAccountState account,
    required String action,
    required String description,
    required Future<bool> Function(NasAccountController) submit,
  }) async {
    final accepted = await showDialog<bool>(
      context: context,
      builder: (dialog) => AlertDialog(
        scrollable: true,
        title: Text('$action？'),
        content: Text(description),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialog, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialog, true),
            child: Text('确认$action'),
          ),
        ],
      ),
    );
    if (!mounted || accepted != true) return;
    final current = ref.read(nasAccountProvider);
    if (!identical(current.auth, account.auth) ||
        !identical(current.family, account.family) ||
        !current.isAuthenticated || !current.family.canManage ||
        current.family.managementBusy) {
      showAppSnackBar(context, const SnackBar(content: Text('家庭信息已更新，请重新确认。')));
      return;
    }
    final success = await submit(ref.read(nasAccountProvider.notifier));
    if (!mounted) return;
    final family = ref.read(nasAccountProvider).family;
    final message = success ? '已$action' : family.managementErrorMessage ?? '操作未完成，请刷新后重试。';
    showAppSnackBar(context, SnackBar(content: Text(message)));
  }

  Widget _request(NasAccountState account, NasJoinRequestDto request) {
    final applicant = request.applicant;
    final submitted = MaterialLocalizations.of(context);
    final time = request.createdAt.toLocal();
    void review(bool approve) {
      final outcome = approve ? '对方将以普通成员身份访问家庭数据。' : '对方需使用有效邀请码重新申请。';
      _confirm(
        account: account,
        action: approve ? '批准加入' : '拒绝申请',
        description: '${applicant.nickname}（${applicant.email}）\n$outcome',
        submit: (controller) => controller.reviewJoinRequest(request.id, approve: approve),
      );
    }
    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(applicant.nickname, style: const TextStyle(fontWeight: FontWeight.bold)),
          Text(applicant.email),
          Text(
            '${submitted.formatShortDate(time)} ${submitted.formatTimeOfDay(TimeOfDay.fromDateTime(time))}',
            style: Theme.of(context).textTheme.bodySmall,
          ),
          Wrap(
            spacing: 8,
            children: [
              FilledButton(
                onPressed: account.family.managementBusy ? null : () => review(true),
                child: const Text('批准加入'),
              ),
              TextButton(
                onPressed: account.family.managementBusy ? null : () => review(false),
                child: const Text('拒绝申请'),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _member(NasAccountState account, NasFamilyMemberDto member) {
    final family = account.family;
    final manageable = family.canManage &&
        member.id != account.auth.user?.id &&
        (member.role == 'member' || (family.isOwner && member.role == 'admin'));
    final promote = member.role == 'member';
    final roleAction = promote ? '设为管理员' : '取消管理员';
    return ListTile(
      dense: true,
      contentPadding: EdgeInsets.zero,
      leading: const Icon(Icons.person_outline, size: 20),
      title: Text(member.nickname),
      subtitle: Text('${member.email} · ${familyRoleName(member.role)}'),
      trailing: !manageable ? null : PopupMenuButton<_MemberAction>(
        enabled: !family.managementBusy,
        tooltip: '管理成员 ${member.email}',
        itemBuilder: (_) => [
          if (family.isOwner)
            PopupMenuItem(
              value: promote ? _MemberAction.promote : _MemberAction.demote,
              child: Text(roleAction),
            ),
          const PopupMenuItem(value: _MemberAction.remove, child: Text('移出家庭')),
        ],
        onSelected: (action) {
          final remove = action == _MemberAction.remove;
          final effect = remove
              ? '对方的家庭访问和设备会话将失效。再次加入需要重新申请。'
              : '角色变更会清除个人 HA 实体和户型图授权，改用新角色的默认权限。';
          _confirm(
            account: account,
            action: remove ? '移出家庭' : roleAction,
            description: '${member.nickname}（${member.email}）\n$effect',
            submit: (controller) => remove
                ? controller.removeMember(member.id)
                : controller.changeMemberRole(member.id, promote ? 'admin' : 'member'),
          );
        },
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final account = ref.watch(nasAccountProvider);
    final family = account.family;
    if (!family.hasFamily) return const SizedBox.shrink();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (family.canManage && family.joinRequests.isNotEmpty) ...[
          const Divider(),
          Text('待审核申请（${family.joinRequests.length}）'),
          for (final request in family.joinRequests) _request(account, request),
          const Divider(),
        ],
        for (final member in family.members) _member(account, member),
      ],
    );
  }
}
