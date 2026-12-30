import 'dart:async';
import 'dart:math' as math;

import '../../domain/models/fusion_home.dart';

import '../widgets/momo_mobile_layout.dart';
import '../widgets/momo_floating_dock.dart';
import '../widgets/momo_components.dart';
import '../../app/momo_typography.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../widgets/app_feedback.dart';

import '../../domain/models/nas_homeassistant_models.dart';
import '../../domain/models/smart_home_models.dart';
import '../controllers/providers.dart';
import '../controllers/smart_home_controller.dart';
import '../widgets/home_environment_card.dart';
import 'home_assistant_settings_screen.dart';

part 'home_floor_plan.dart';
part 'home_device_controls.dart';

class SmartHomeScreen extends ConsumerStatefulWidget {
  const SmartHomeScreen({super.key});

  @override
  ConsumerState<SmartHomeScreen> createState() => _SmartHomeScreenState();
}

class _SmartHomeScreenState extends ConsumerState<SmartHomeScreen> {
  String? _selectedRoom;
  Timer? _refreshTimer;
  bool _sheetOpen = false;
  bool _floorOpen = false;

  @override
  void initState() {
    super.initState();
    _refreshTimer = Timer.periodic(const Duration(seconds: 30), (_) {
      if (!mounted || WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed ||
          (!_floorOpen && !_sheetOpen && ModalRoute.of(context)?.isCurrent != true)) {
        return;
      }
      final home = ref.read(smartHomeControllerProvider);
      if (home.isLoading || home.isCommandLoading || home.integrations.isEmpty) return;
      unawaited(ref.read(smartHomeControllerProvider.notifier).refresh());
    });
  }

  @override
  void dispose() {
    _refreshTimer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final homeState = ref.watch(smartHomeControllerProvider);
    final controller = ref.read(smartHomeControllerProvider.notifier);
    final routines = controller.homeRoutines;

    return Scaffold(
      body: SafeArea(
        left: false, right: false, bottom: false,
        child: RefreshIndicator(
          onRefresh: () async {
            await controller.refresh();
            ref.read(publicWeatherServiceProvider).expireCache();
            ref.invalidate(publicWeatherReadingProvider);
            ref.invalidate(homeEnvironmentProvider);
          },
          child: ListView(
            key: const PageStorageKey('smart-home-page'),
            physics: const AlwaysScrollableScrollPhysics(),
            padding: MomoMobileLayout.pageInsets(context).add(
              EdgeInsets.only(bottom: 20 + MomoDockInsets.bottomOf(context))),
            children: [
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  const Expanded(child: MomoPageHeader(title: '家居')),
                  const SizedBox(width: 12),
                  Flexible(child: _buildHaRefreshButton(context, homeState)),
                ],
              ),
              if (homeState.fusion?.plan case final plan?) ...[
                _FloorPreview(plan: plan, onOpen: () async {
                  _floorOpen = true;
                  try {
                    await Navigator.of(context).push(MaterialPageRoute<void>(
                      builder: (_) => const HomeFloorPlanScreen(),
                    ));
                  } finally {
                    _floorOpen = false;
                  }
                }),
                const SizedBox(height: 12),
              ],
              const HomeEnvironmentCard(),
              const SizedBox(height: 24),
              Column(
                key: const ValueKey('smart-home-device-heading'),
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Padding(
                    padding: const EdgeInsets.only(bottom: 12),
                    child: Text('家里的设备', style: Theme.of(context).textTheme.titleLarge),
                  ),
                  if (homeState.haStatus != HaConnectionStatus.unconfigured &&
                      (homeState.message != null || homeState.commandError != null || homeState.linkageError != null))
                    _buildStateNotice(context, homeState),
                ],
              ),
              if (homeState.haStatus == HaConnectionStatus.unconfigured)
                _buildUnconfiguredState(context)
              else ...[
                  _buildRoomsAndDevices(context, ref, homeState.devices),
                  if (routines.isNotEmpty) ...[
                    const SizedBox(height: 16),
                    _buildSectionHeader(
                      context,
                      title: '场景与脚本',
                      icon: Icons.auto_awesome_outlined,
                    ),
                    const SizedBox(height: 10),
                    MomoCard(
                      padding: EdgeInsets.zero,
                      child: Column(
                        children: [
                          for (final routine in routines)
                            ListTile(
                              title: Text(routine.target),
                              subtitle: routine.unavailable == null
                                  ? null
                                  : Text(routine.unavailable!),
                              trailing: TextButton(
                                onPressed: routine.unavailable == null
                                    ? () => _confirmRoutine(
                                          routine.id, routine.target, routine.isScene,
                                        )
                                    : null,
                                child: Text(routine.isScene ? '激活场景' : '运行脚本'),
                              ),
                            ),
                        ],
                      ),
                    ),
                  ],
                  const SizedBox(height:16),
                  // 耗材联动建议与日志入口 (洗衣机耗材、制冰机等)
                  _buildSectionHeader(
                    context,
                    title: '设备耗材联动与建议',
                    icon: Icons.recycling_rounded,
                  ),
                  const SizedBox(height: 10),
                  _buildConsumableLinkageCard(context, ref, homeState.logs),

                  const SizedBox(height: 24),

              ],
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _confirmRoutine(String id, String target, bool isScene) async {
    final label = isScene ? '激活场景' : '运行脚本';
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text('$label $target？'),
        content: const Text('Home Assistant 将执行其中配置的操作。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: Text(label),
          ),
        ],
      ),
    );
    if (!mounted || confirmed != true) return;
    final receipt = await ref.read(smartHomeControllerProvider.notifier).invokeRoutine(id);
    if (!mounted) return;
    showAppSnackBar(context, SnackBar(content: Text(receipt)));
  }

  Widget _buildStateNotice(BuildContext context, SmartHomeState state) {
    final error = state.commandError ?? state.linkageError;
    final text = error ?? state.message!;
    final isError = error != null || state.haStatus == HaConnectionStatus.offline;
    final canDismiss = !isError && state.isPermissionNotice;
    final scheme = Theme.of(context).colorScheme;
    final color = isError ? scheme.onErrorContainer : scheme.onSurfaceVariant;
    return MomoCard(
      key: const ValueKey('smart-home-notice'),
      margin: const EdgeInsets.only(bottom: 16),
      padding: EdgeInsets.zero,
      borderRadius: 14,
      color: isError ? scheme.errorContainer : scheme.surfaceContainerLow,
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(left: 14, top: 16),
            child: Icon(
              isError ? Icons.error_outline_rounded :
                  canDismiss ? Icons.lock_outline_rounded : Icons.info_outline_rounded,
              size: 18,
              color: color,
            ),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 14),
              child: Text(text, style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                color: color,
                height: 1.5,
              )),
            ),
          ),
          if (canDismiss)
            Padding(
              padding: const EdgeInsets.only(top: 2, right: 2),
              child: IconButton(
                tooltip: '关闭权限提示',
                constraints: const BoxConstraints(minWidth: 44, minHeight: 44),
                icon: const Icon(Icons.close_rounded, size: 18),
                color: color,
                onPressed: () => ref
                    .read(smartHomeControllerProvider.notifier)
                    .dismissPermissionNotice(),
              ),
            )
          else
            const SizedBox(width: 14),
        ],
      ),
    );
  }

  Widget _buildHaRefreshButton(BuildContext context, SmartHomeState state) {
    final scheme = Theme.of(context).colorScheme;
    final (label, color) = switch (state.haStatus) {
      HaConnectionStatus.online => ('HA 已连接', scheme.primary),
      HaConnectionStatus.syncing => ('同步中', scheme.primary),
      HaConnectionStatus.offline => ('HA 离线', scheme.error),
      HaConnectionStatus.stale => ('HA 状态过期', scheme.tertiary),
      HaConnectionStatus.unconfigured => ('HA 未配置', scheme.onSurfaceVariant),
    };
    return Tooltip(
      message: state.isLoading ? '正在刷新设备状态' : '刷新设备状态',
      child: TextButton.icon(
        onPressed: state.isLoading ? null :
            () => ref.read(smartHomeControllerProvider.notifier).refresh(),
        style: TextButton.styleFrom(
          foregroundColor: color,
          disabledForegroundColor: color,
          backgroundColor: color.withValues(alpha: 0.06),
          minimumSize: const Size(44, 30),
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
          // Keep the compact capsule inside a full-size native tap target.
          tapTargetSize: MaterialTapTargetSize.padded,
          visualDensity: VisualDensity.standard,
          shape: const StadiumBorder(),
        ),
        icon: state.isLoading
            ? SizedBox.square(dimension: 14, child: CircularProgressIndicator(
                strokeWidth: 1.5, color: color, semanticsLabel: '正在刷新设备状态'))
            : const Icon(Icons.refresh_rounded, size: 14),
        label: Text(state.isLoading ? '刷新中…' : label,
          style: Theme.of(context).textTheme.bodySmall?.copyWith(color: color),
          textAlign: TextAlign.center),
      ),
    );
  }

  Widget _buildUnconfiguredState(BuildContext context) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 20),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.home_outlined, size: 30, color: Theme.of(context).colorScheme.primary),
            const SizedBox(height: 12),
            const Text('Home Assistant 尚未配置', style: TextStyle(fontSize: MomoTextSize.section, fontWeight: FontWeight.bold)),
            const SizedBox(height: 8),
            OutlinedButton.icon(
              onPressed: () => Navigator.of(context, rootNavigator: true).push(
                MaterialPageRoute<void>(builder: (_) => const HomeAssistantSettingsScreen()),
              ),
              icon: const Icon(Icons.add_rounded),
              label: const Text('连接 Home Assistant'),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildSectionHeader(
    BuildContext context, {
    required String title,
    required IconData icon,
  }) {
    final theme = Theme.of(context);
    return Row(
      children: [
        Icon(icon, size: 20, color: theme.colorScheme.primary),
        const SizedBox(width: 8),
        Expanded(child: Text(title, style: theme.textTheme.titleLarge)),
      ],
    );
  }

  Widget _buildConsumableLinkageCard(
    BuildContext context,
    WidgetRef ref,
    List<ConsumableLinkageLog> logs,
  ) {
    final theme = Theme.of(context);
    final controller = ref.read(smartHomeControllerProvider.notifier);
    if (logs.isEmpty) {
      return MomoCard(
          padding: const EdgeInsets.all(16),
        margin: EdgeInsets.zero,
          child: Text(
            '暂无耗材联动建议。建议、库存扣减和采购提示均由 NAS 服务端返回。',
            style: theme.textTheme.bodySmall,
          ),
        );
    }

    return MomoCard(
        padding: const EdgeInsets.all(16),
      margin: EdgeInsets.zero,
        child: Column(
          children: logs.map((log) {
            final isPending = log.status == ConsumableActionStatus.pending;
            final isDeducted = log.status == ConsumableActionStatus.deducted;
            final isInsufficient = log.status == ConsumableActionStatus.insufficientStock;
            final isActing = ref.read(smartHomeControllerProvider).linkageActionId == log.id;
            final statusColor = isPending
                ? Colors.amber.shade800
                : (isDeducted ? Colors.green : (isInsufficient ? Colors.orange : Colors.grey));
            final statusLabel = isPending
                ? '待确认'
                : (isDeducted
                    ? '已扣减'
                    : (isInsufficient ? '库存不足' : '已忽略'));

            return MomoCard(
              margin: const EdgeInsets.only(bottom: 8),
              padding: const EdgeInsets.all(12),
                borderRadius: 16,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Icon(
                        isInsufficient
                            ? Icons.inventory_2_outlined
                            : (isPending ? Icons.pending_actions_rounded : Icons.check_circle_outline),
                        color: statusColor,
                        size: 18,
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          log.ruleDescription,
                          style: const TextStyle(fontSize: MomoTextSize.body, fontWeight: FontWeight.bold),
                        ),
                      ),
                      Container(
                        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                        decoration: BoxDecoration(
                          color: statusColor.withValues(alpha: 0.15),
                          borderRadius: BorderRadius.circular(6),
                        ),
                        child: Text(
                          statusLabel,
                          style: TextStyle(fontSize: MomoTextSize.caption, fontWeight: FontWeight.bold, color: statusColor),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 6),
                  Text(
                    '${log.deviceName} · ${log.eventSummary}',
                    style: const TextStyle(fontSize: MomoTextSize.caption, color: Colors.grey),
                  ),
                  const SizedBox(height: 8),
                  Text(
                    '耗材建议：${log.consumableName}'
                    '${log.quantity == null ? '' : ' × ${log.quantity} ${log.unit}'}',
                    style: TextStyle(fontSize: MomoTextSize.caption, fontWeight: FontWeight.w600, color: Theme.of(context).colorScheme.primary),
                  ),
                  if (isInsufficient && log.purchaseSuggestions.isNotEmpty) ...[
                    const SizedBox(height: 8),
                    Text('库存不足，NAS 已生成采购建议：', style: TextStyle(fontSize: MomoTextSize.caption, color: statusColor)),
                    const SizedBox(height: 4),
                    ...log.purchaseSuggestions.map(
                      (item) => Padding(
                        padding: const EdgeInsets.only(bottom: 2),
                        child: Text(
                          '• ${item.productName} × ${item.quantity} ${item.unit}',
                          style: const TextStyle(fontSize: MomoTextSize.caption),
                        ),
                      ),
                    ),
                  ],
                  if (isPending) ...[
                    const SizedBox(height: 10),
                      Wrap(
                        alignment: WrapAlignment.end,
                        spacing: 8,
                        runSpacing: 8,
                      children: [
                          MomoCapsuleButton(
                            onPressed: isActing
                              ? null
                              : () async {
                                  await controller.ignoreConsumableLog(log.id);
                                  if (context.mounted) {
                                    final current = ref.read(smartHomeControllerProvider);
                                    showAppSnackBar(
                                      context,
                                      SnackBar(content: Text(current.commandError ?? '已忽略该耗材建议。')),
                                    );
                                  }
                                },
                            label: '忽略',
                            isPrimary: false,
                        ),

                          MomoCapsuleButton(
                            onPressed: isActing
                              ? null
                              : () async {
                                  await controller.confirmConsumableLog(log.id);
                                  if (context.mounted) {
                                    final current = ref.read(smartHomeControllerProvider);
                                    showAppSnackBar(
                                      context,
                                      SnackBar(content: Text(current.commandError ?? '已提交 NAS 服务端处理。')),
                                    );
                                  }
                                },
                            label: '确认扣减',
                            isLoading: isActing,
                            padding: const EdgeInsets.symmetric(horizontal: 16),
                        ),
                      ],
                    ),
                  ],
                ],
              ),
            );
          }).toList(),
      ),
    );
  }

  Widget _buildRoomsAndDevices(
    BuildContext context,
    WidgetRef ref,
    List<SmartDevice> devices,
  ) {
    final rooms = devices.map((device) => device.room).toSet().toList()..sort();
    // Permission changes can remove a room while its tab was selected.
    final selected = rooms.contains(_selectedRoom) ? _selectedRoom : null;
    final visible = devices.where((device) => selected == null || device.room == selected);
    final theme = Theme.of(context);
    return Column(key: const ValueKey('smart-home-devices'),
      crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      SingleChildScrollView(scrollDirection: Axis.horizontal,
        child: Row(children: [
          for (final room in <String?>[null, ...rooms]) Padding(
            padding: const EdgeInsets.only(right: 16),
            child: Semantics(selected: selected == room, child: TextButton(
              key: ValueKey('smart-home-room-${room ?? 'all'}'),
              style: TextButton.styleFrom(
                minimumSize: const Size(44, 44),
                foregroundColor: selected == room ? theme.colorScheme.primary : theme.colorScheme.onSurfaceVariant,
                padding: EdgeInsets.zero,
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.zero,
                  side: BorderSide.none),
              ),
              onPressed: () => setState(() => _selectedRoom = room),
              child: Container(
                padding: const EdgeInsets.symmetric(vertical: 8),
                decoration: BoxDecoration(border: Border(bottom: BorderSide(
                  color: selected == room ? theme.colorScheme.primary : Colors.transparent,
                  width: 2))),
                child: Text(room ?? '全部', style: theme.textTheme.bodySmall),
              ),
            )),
          ),
        ])),
      const SizedBox(height: 12),
      if (devices.isEmpty) Padding(padding: const EdgeInsets.symmetric(vertical: 16),
        child: Text('暂无已授权设备', style: theme.textTheme.bodyMedium)),
      MomoAdaptiveTiles(minimumWidth: 148,
        children: visible.map((device) => _buildDeviceCard(context, ref, device)).toList()),
    ]);
  }

  Widget _buildDeviceCard(
    BuildContext context,
    WidgetRef ref,
    SmartDevice device,
  ) {
    final theme = Theme.of(context);
    final controller = ref.read(smartHomeControllerProvider.notifier);

    final icon = _deviceIcon(device);

    return MomoCard(
      margin:EdgeInsets.zero,
      color:device.isOn ? theme.colorScheme.primaryContainer : null,
      onTap:() => _showDeviceControlSheet(context,device),
      padding:const EdgeInsets.all(14),
      child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[
        Row(mainAxisAlignment: MainAxisAlignment.spaceBetween,children:[
          Flexible(child: Icon(icon,size:24,color:theme.colorScheme.primary)),
          if (device.hasPower && device.isReachable) Switch.adaptive(value:device.isOn,
            key:ValueKey('smart-home-power-${device.id}'),
            onChanged:controller.powerUnavailableReason(device.id,turnOn:!device.isOn)!=null ? null :
              (value)=>controller.setDevicePower(device.id,value)),
        ]),
        const SizedBox(height:8),
        Text(device.name,style:theme.textTheme.titleSmall),
        const SizedBox(height:4),
        Text(device.statusText,style:theme.textTheme.bodySmall?.copyWith(color:theme.colorScheme.onSurfaceVariant)),
        if(device.hasTarget && device.isReachable && device.isOn)
          Text('设定 ${device.temperature}° · ${device.mode}',style:theme.textTheme.bodySmall),
        if(device.hasBrightness && device.hasBrightnessReading && device.isReachable && device.isOn)
          Text('亮度 ${device.brightness}%',style:theme.textTheme.bodySmall),
      ]),
    );
  }

  /// 弹出设备精细化操作弹窗 (BottomSheet)
  void _showDeviceControlSheet(
    BuildContext context,
    SmartDevice device,
  ) {
    _sheetOpen = true;
    var closeScheduled = false;
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
      ),
      builder: (modalCtx) {
        return Consumer(
          builder: (sheetCtx, modalRef, _) {
            final homeState = modalRef.watch(smartHomeControllerProvider);
            final matchingDevices = homeState.devices.where((d) => d.cardKey == device.cardKey);
            if (matchingDevices.isEmpty) {
              // Do not keep presenting the snapshot captured when the sheet
              // opened after a refresh, logout, or permission change removed
              // this device. Pop only after the current build completes.
              if (!closeScheduled) {
                closeScheduled = true;
                WidgetsBinding.instance.addPostFrameCallback((_) {
                  if (sheetCtx.mounted && ModalRoute.of(sheetCtx)?.isCurrent == true) {
                    Navigator.of(sheetCtx).pop();
                  }
                });
              }
              return const SizedBox.shrink();
            }
            final card = matchingDevices.first;
            return _devicePanel(sheetCtx, modalRef, homeState, card,
                () => Navigator.of(modalCtx).pop());
          },
        );
      },
    ).whenComplete(() => _sheetOpen = false);
  }
}

class _BrightnessControl extends StatefulWidget {
  const _BrightnessControl({super.key, required this.value, this.onSubmit});
  final int? value;
  final ValueChanged<int>? onSubmit;

  @override
  State<_BrightnessControl> createState() => _BrightnessControlState();
}

class _BrightnessControlState extends State<_BrightnessControl> {
  double? _draft;

  @override
  Widget build(BuildContext context) => Slider(
    value: _draft ?? (widget.value ?? 1).clamp(1, 100).toDouble(),
    min: 1,
    max: 100,
    divisions: 99,
    label: _draft == null ? null : '${_draft!.round()}%',
    onChanged: widget.onSubmit == null ? null : (v) => setState(() => _draft = v),
    onChangeEnd: (v) {
      setState(() => _draft = null);
      if (v.round() != widget.value) widget.onSubmit?.call(v.round());
    },
  );
}

IconData _deviceIcon(SmartDevice device) => switch (device.domain) {
      'sensor' => device.deviceClass == 'humidity' ? Icons.water_drop_outlined : Icons.sensors,
      'binary_sensor' => Icons.sensors,
      'camera' => Icons.videocam_outlined,
      'fan' => Icons.air_rounded,
      _ => switch (device.type) {
      DeviceType.tv => Icons.tv_rounded,
      DeviceType.light => Icons.lightbulb_outline_rounded,
      DeviceType.climate => Icons.ac_unit_rounded,
      DeviceType.iceMaker => Icons.kitchen_rounded,
      DeviceType.washer => Icons.local_laundry_service_rounded,
      DeviceType.switchDevice => Icons.power_settings_new_rounded,
      },
    };

Widget _devicePanel(BuildContext sheetCtx, WidgetRef modalRef,
    SmartHomeState homeState, SmartDevice card, VoidCallback onClose,
    {bool embedded = false}) {
  final theme = Theme.of(sheetCtx);
  final controller = modalRef.read(smartHomeControllerProvider.notifier);
  Widget featureControls(SmartDevice latestDevice) {
    final remote = homeState.entityStates[latestDevice.id];
    final attrs = remote?.attributes ?? const <String, dynamic>{};
    final muted = attrs['is_volume_muted'];
    final volume = attrs['volume_level'];
    final features = attrs['supported_features'];
    final fanModes = controller.climateFanModes(latestDevice.id);
    String? blocked(NasHaCommand command) =>
        controller.commandUnavailableReason(latestDevice.id, command: command);
    final temperatureRange = latestDevice.type == DeviceType.light ? _deviceColorTemp(attrs) : null;
    final lightControlIssue = latestDevice.type == DeviceType.light
        ? (latestDevice.hasBrightness ? blocked(NasHaCommand.setBrightness) : null) ??
            (temperatureRange != null ? blocked(NasHaCommand.setColorTemp) : null)
        : null;
    bool canUse(NasHaCommand command) =>
        latestDevice.isReachable &&
        (latestDevice.isOn ||
            const {
              NasHaCommand.setBrightness,
              NasHaCommand.setColorTemp,
              NasHaCommand.setLightColor,
              NasHaCommand.setLightEffect,
              NasHaCommand.setHvacMode,
            }.contains(command)) &&
        blocked(command) == null;
    return Column(
      key: ValueKey('smart-home-function-${latestDevice.id}'),
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (latestDevice.hasPower && latestDevice.isReachable)
        SwitchListTile(
          title: Text(card.features.length > 1 ? latestDevice.name : '设备电源', style: const TextStyle(fontSize: MomoTextSize.body, fontWeight: FontWeight.bold)),
          subtitle: Text(
            '${latestDevice.statusText}'
            '${card.features.length > 1 || homeState.commandError == null ? '' : '\n${homeState.commandError}'}',
          ),
          isThreeLine: card.features.length <= 1 && homeState.commandError != null,
          value: latestDevice.isOn,
          activeTrackColor: Theme.of(sheetCtx).colorScheme.primary,
          key: ValueKey('smart-home-sheet-power-${latestDevice.id}'),
          onChanged: controller.powerUnavailableReason(latestDevice.id, turnOn: !latestDevice.isOn) != null
              ? null
              : (val) async {
                  await controller.setDevicePower(latestDevice.id, val);
                  if (!sheetCtx.mounted || !controller.mounted) {
                      return;
                    }
                    if (!identical(
                    modalRef.read(smartHomeControllerProvider.notifier),
                    controller,
                  )) {
                    return;
                  }
                  final error = modalRef.read(smartHomeControllerProvider).commandError;
                  if (error != null) {
                    showAppSnackBar(sheetCtx, SnackBar(content: Text(error)));
                  }
                },
        )
        else
          ListTile(
            title: Text(switch (latestDevice.deviceClass) {
              'power' => '实时功率',
              'energy' => '累计电量',
              _ => latestDevice.name,
            }),
            subtitle: Text(latestDevice.statusText),
            trailing: latestDevice.isReachable ? null : const Icon(Icons.cloud_off_outlined),
          ),
        if (latestDevice.isReachable) ...[
        // 空调高级操作面板
        if (latestDevice.type == DeviceType.climate) ...[
          const SizedBox(height: 12),
          if (latestDevice.modes.isNotEmpty) const Text('运行模式', style: TextStyle(fontSize: MomoTextSize.body, fontWeight: FontWeight.bold)),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            children: latestDevice.modes.map((m) {
              final isSelected = latestDevice.mode == m;
              return ChoiceChip(
                label: Text(m),
                selected: isSelected,
                selectedColor: Theme.of(sheetCtx).colorScheme.primary.withValues(alpha: 0.18),
                onSelected: canUse(NasHaCommand.setHvacMode)
                    ? (sel) {
                        if (sel) {
                                controller.setClimateMode(latestDevice.id, m);
                              }
                            }
                    : null,
              );
            }).toList(),
          ),
          const SizedBox(height: 16),
          const Text('风速档位', style: TextStyle(fontSize: MomoTextSize.body, fontWeight: FontWeight.bold)),
          const SizedBox(height: 8),
          if (fanModes.isEmpty)
            const Text('设备未提供风速档位。')
          else
            Wrap(
              spacing: 8,
              children: fanModes.map((mode) {
                final label = switch (mode.toLowerCase()) {
                  'auto' => '自动',
                  'low' => '低速',
                  'medium' => '中速',
                  'high' => '高速',
                  _ => mode,
                };
                final selected = remote?.attributes['fan_mode'] == mode;
                return ChoiceChip(
                  label: Text(label),
                  selected: selected,
                  selectedColor: theme.colorScheme.primary.withValues(alpha: 0.18),
                  onSelected: canUse(NasHaCommand.setFanMode)
                      ? (value) {
                          if (value) {
                            controller.setClimateWindSpeed(latestDevice.id, mode);
                          }
                        }
                      : null,
                );
              }).toList(),
            ),
          _DeviceOptionChips(
            label: '摆风',
            options: _deviceOptions(attrs['swing_modes']),
            selected: attrs['swing_mode'],
            labels: const {'on': '开启', 'off': '关闭', 'both': '双向',
              'vertical': '上下', 'horizontal': '左右'},
            onSelect: canUse(NasHaCommand.setSwingMode)
                ? (mode) => controller.setClimateSwingMode(latestDevice.id, mode)
                : null,
          ),
          const SizedBox(height: 16),
          if (_finiteAttribute(attrs['current_temperature']) case final current?)
            Text('室温 · $current°C'),
          if (remote?.state == 'heat_cool' &&
              _finiteAttribute(attrs['target_temp_low']) != null &&
              _finiteAttribute(attrs['target_temp_high']) != null)
            for (final lower in [true, false])
              ListTile(
                contentPadding: EdgeInsets.zero,
                title: Text(lower ? '设定下限' : '设定上限'),
                subtitle: Text('${attrs[lower ? 'target_temp_low' : 'target_temp_high']}°C'),
                trailing: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    for (final delta in [-1.0, 1.0])
                      IconButton(
                        tooltip: '${delta < 0 ? '降低' : '提高'}${lower ? '设定下限' : '设定上限'}',
                        icon: Icon(delta < 0 ? Icons.remove_circle_outline : Icons.add_circle_outline),
                        onPressed: canUse(NasHaCommand.setTemperature) &&
                            features is int && (features & 2) != 0
                            ? () => controller.updateClimateTemperatureRange(latestDevice.id, delta, lower: lower)
                            : null,
                      ),
                  ],
                ),
              ),
          if (latestDevice.hasTarget && remote?.state != 'heat_cool') Wrap(
            alignment: WrapAlignment.spaceBetween,
            crossAxisAlignment: WrapCrossAlignment.center,
            spacing: 12,
            runSpacing: 8,
            children: [
              const Text('设定温度', style: TextStyle(fontSize: MomoTextSize.body, fontWeight: FontWeight.bold)),
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  IconButton(
                    icon: const Icon(Icons.remove_circle_outline),
                    onPressed: canUse(NasHaCommand.setTemperature)
                        ? () => controller.updateClimateTemperature(latestDevice.id, -1.0)
                        : null,
                  ),
                  Flexible(child: Text(
                    '${latestDevice.temperature}°C',
                    style: const TextStyle(fontSize: MomoTextSize.section, fontWeight: FontWeight.bold),
                    textAlign: TextAlign.center,
                  )),
                  IconButton(
                    icon: const Icon(Icons.add_circle_outline),
                    onPressed: canUse(NasHaCommand.setTemperature)
                        ? () => controller.updateClimateTemperature(latestDevice.id, 1.0)
                        : null,
                  ),
                ],
              ),
            ],
          ),
        ],
        if (latestDevice.type == DeviceType.light) ...[
          if (lightControlIssue != null)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
              child: Text(lightControlIssue, style: theme.textTheme.bodySmall),
            ),
          if (temperatureRange case (final low, final high))
            _LightTemperatureControl(
              key: ValueKey('color-temperature-${latestDevice.id}'),
              low: low,
              high: high,
              value: _finiteAttribute(attrs['color_temp_kelvin'])?.round(),
              onSubmit: canUse(NasHaCommand.setColorTemp)
                  ? (kelvin) => controller.setLightColorTemperature(latestDevice.id, kelvin)
                  : null,
            ),
          if (_deviceOptions(attrs['supported_color_modes']).any(
              const {'hs', 'rgb', 'rgbw', 'rgbww', 'xy'}.contains))
            _LightColorControl(
              key: ValueKey('light-color-${latestDevice.id}'),
              color: _reportedLightColor(attrs['hs_color']),
              onSubmit: canUse(NasHaCommand.setLightColor)
                  ? (hue, saturation) => controller.setLightColor(latestDevice.id, hue, saturation)
                  : null,
            ),
          _DeviceOptionChips(
            label: '灯效',
            options: _deviceOptions(attrs['effect_list']),
            selected: attrs['effect'],
            onSelect: canUse(NasHaCommand.setLightEffect)
                ? (effect) => controller.setLightEffect(latestDevice.id, effect)
                : null,
          ),
        ],

        // 灯光高级操作面板
        if (latestDevice.type == DeviceType.light && latestDevice.hasBrightness) ...[
          const SizedBox(height: 12),
          const Text('亮度调节', style: TextStyle(fontSize: MomoTextSize.body, fontWeight: FontWeight.bold)),
          _BrightnessControl(
            key: ValueKey(latestDevice.id),
            value: latestDevice.isOn && latestDevice.hasBrightnessReading
                ? latestDevice.brightness : null,
            onSubmit: canUse(NasHaCommand.setBrightness)
                ? (value) => controller.updateLightBrightness(latestDevice.id, value)
                : null,
          ),
          Center(
            child: Text(
              latestDevice.hasBrightnessReading
                  ? '当前亮度: ${latestDevice.brightness}%'
                  : '亮度未上报',
              style: const TextStyle(fontSize: MomoTextSize.caption, color: Colors.grey),
            ),
          ),
        ],

        // 电视高级操作面板
        if (latestDevice.type == DeviceType.tv) ...[
          const SizedBox(height: 12),
          const Text('常用多媒体快捷指令', style: TextStyle(fontSize: MomoTextSize.body, fontWeight: FontWeight.bold)),
          if (volume is num && volume.isFinite && volume >= 0 && volume <= 1)
            Text('当前音量 ${(volume * 100).round()}%'),
          const SizedBox(height: 10),
          Wrap(
            alignment: WrapAlignment.spaceAround,
            spacing: 8,
            runSpacing: 8,
            children: [
              MomoCapsuleButton(
                onPressed: canUse(NasHaCommand.volumeDown)
                    ? () => controller.stepMediaVolume(latestDevice.id, increase: false)
                    : null,
                label: '音量 -',
                isPrimary: false,
                icon: const Icon(Icons.volume_down),
              ),
              MomoCapsuleButton(
                onPressed: canUse(NasHaCommand.volumeUp)
                    ? () => controller.stepMediaVolume(latestDevice.id, increase: true)
                    : null,
                label: '音量 +',
                isPrimary: false,
                icon: const Icon(Icons.volume_up),
              ),
              MomoCapsuleButton(
                onPressed: canUse(NasHaCommand.volumeMute)
                    ? () => controller.toggleMediaMute(latestDevice.id)
                    : null,
                label: muted == true ? '取消静音' : '静音',
                isPrimary: false,
                icon: const Icon(Icons.volume_mute),
              ),
            ],
          ),
        ],

        // 洗衣机高级操作面板
        if (latestDevice.type == DeviceType.washer) ...[
          const SizedBox(height: 12),
          const Text('洗护状态', style: TextStyle(fontSize: MomoTextSize.body, fontWeight: FontWeight.bold)),
          const SizedBox(height: 6),
          Container(
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: Theme.of(sheetCtx).colorScheme.primary.withValues(alpha: 0.08),
              borderRadius: BorderRadius.circular(12),
            ),
            child: Row(
              children: [
                const Icon(Icons.info_outline, size: 18),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    latestDevice.statusText,
                    style: const TextStyle(fontSize: MomoTextSize.caption),
                  ),
                ),
              ],
            ),
          ),
        ],
        ],
      ],
    );
  }

  final functions = card.functions;
  final primaryLight = functions.where((feature) => feature.id == card.id && feature.domain == 'light').firstOrNull;
  final lightDetails = primaryLight == null ? const <SmartDevice>[] : functions
      .where((feature) => feature.id != primaryLight.id && !feature.hasPower &&
          const {'sensor', 'binary_sensor', 'number', 'select', 'event'}.contains(feature.domain))
      .toList(growable: false);

  return SingleChildScrollView(
    key: ValueKey(card.cardKey),
    padding: EdgeInsets.fromLTRB(20, 16, 20, MediaQuery.of(sheetCtx).padding.bottom + 20),
    child: Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (!embedded) Center(
          child: Container(
            width: 40,
            height: 4,
            decoration: BoxDecoration(
              color: Colors.grey.withValues(alpha: 0.3),
              borderRadius: BorderRadius.circular(2),
            ),
          ),
        ),
        if (!embedded) const SizedBox(height: 16),
        Row(
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    card.name,
                    style: theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.bold),
                  ),
                  Text(
                    '${card.room} · ${card.hardware.isEmpty ? card.statusText : card.hardware}',
                    style: const TextStyle(fontSize: MomoTextSize.caption, color: Colors.grey),
                  ),
                ],
              ),
            ),
            IconButton(
              icon: const Icon(Icons.close_rounded),
              onPressed: onClose,
            ),
          ],
        ),
        const Divider(height: 24),

        if (homeState.commandError != null && (card.features.length > 1 || !card.hasPower || !card.isReachable))
          Text(homeState.commandError!, style: TextStyle(color: theme.colorScheme.error)),
        if (primaryLight != null) featureControls(primaryLight),
        for (final feature in functions)
          if (feature.id != primaryLight?.id && !lightDetails.contains(feature)) featureControls(feature),
        if (lightDetails.isNotEmpty)
          ExpansionTile(
            key: PageStorageKey('light-other-functions-${card.cardKey}'),
            title: const Text('其他设备数据'),
            children: lightDetails.map(featureControls).toList(),
          ),
      ],
    ),
  );
}
