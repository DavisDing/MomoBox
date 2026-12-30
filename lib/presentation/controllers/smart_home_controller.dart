import 'dart:async';
import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:uuid/uuid.dart';

import '../../data/nas/nas_api_error.dart';
import '../../data/repositories/nas_smart_home_repository.dart';
import '../../domain/models/ha_grant_review.dart';
import '../../domain/models/fusion_home.dart';
import '../../domain/models/nas_homeassistant_models.dart';
import '../../domain/models/ai_action.dart';
import '../../domain/models/smart_home_models.dart';

const _unset = Object();
const _permissionNotice = '部分设备当前没有控制权限，控制请求仍以 NAS 服务端授权为准。';
const _staleNotice = '部分设备状态已过期，当前仅展示最近已知状态。';

NasHaIntegration _selectIntegration(List<NasHaIntegration> integrations) =>
    integrations.where((item) => item.status == NasHaIntegrationStatus.healthy).firstOrNull ??
    integrations.first;

/// The HA controller deliberately owns the remote-to-UI mapping.
///
/// No device is created until it has come from the NAS entity endpoint. An
/// unavailable NAS/HA cannot be rendered as an online or successfully
/// controlled device.
class SmartHomeState {
  const SmartHomeState({
    required this.devices,
    required this.logs,
    required this.haStatus,
    required this.haAddress,
    required this.nasAddress,
    required this.nasOnline,
    this.integrations = const <NasHaIntegration>[],
    this.entities = const <NasHaEntity>[],
    this.entityCatalog = const <NasHaEntity>[],
    this.fusion,
    this.catalogError,
    this.permissions = const <NasHaEntityPermission>[],
    this.consumableGroups = const <NasHaConsumableGroup>[],
    this.consumableRecipes = const <NasHaConsumableRecipe>[],
    this.linkageRules = const <NasHaLinkageRule>[],
    this.linkageActionId,
    this.linkageError,
    this.entityStates = const <String, NasHaEntityState>{},
    this.staleEntityIds = const <String>{},
    this.accessDeniedEntityIds = const <String>{},
    this.isLoading = false,
    this.isCommandLoading = false,
    this.commandDeviceId,
    this.message,
    this.commandError,
    this.lastRefreshedAt,
  });

  final List<SmartDevice> devices;
  // Linkage logs are always projected from NAS suggestions; local inventory
  // matching and local deduction are intentionally not performed.
  final List<ConsumableLinkageLog> logs;
  final HaConnectionStatus haStatus;
  final String haAddress;
  final String nasAddress;
  final bool nasOnline;
  final List<NasHaIntegration> integrations;
  final List<NasHaEntity> entities;
  final List<NasHaEntity> entityCatalog;
  final FusionHome? fusion;
  final String? catalogError;
  final List<NasHaEntityPermission> permissions;
  final List<NasHaConsumableGroup> consumableGroups;
  final List<NasHaConsumableRecipe> consumableRecipes;
  final List<NasHaLinkageRule> linkageRules;
  final String? linkageActionId;
  final String? linkageError;
  final Map<String, NasHaEntityState> entityStates;
  final Set<String> staleEntityIds;
  final Set<String> accessDeniedEntityIds;
  final bool isLoading;
  final bool isCommandLoading;
  final String? commandDeviceId;
  final String? message;
  final String? commandError;
  final DateTime? lastRefreshedAt;

  NasHaIntegration? get activeIntegration =>
      integrations.isEmpty ? null : _selectIntegration(integrations);

  bool get hasPermissionError => accessDeniedEntityIds.isNotEmpty;
  bool get isPermissionNotice => message == _permissionNotice;

  Set<OrbitPin> get litFloorPins {
    final plan = fusion?.plan;
    if (plan == null) return const {};
    final lights = {
      for (final row in entities)
        if (row.domain == 'light' && row.isDailyVisible && row.revision == fusion!.revision)
          row.id: (row.cardKey, row.target),
    };
    final on = {
      for (final card in devices)
        for (final feature in card.functions)
          if (feature.domain == 'light' && feature.isReachable && feature.isOn)
            (card.cardKey, feature.id),
    };
    return {
      for (final pin in plan.pins)
        if (lights[pin.lampId]?.$1 == pin.key && on.contains(lights[pin.lampId])) pin,
    };
  }

  SmartHomeState copyWith({
    List<SmartDevice>? devices,
    List<ConsumableLinkageLog>? logs,
    HaConnectionStatus? haStatus,
    String? haAddress,
    String? nasAddress,
    bool? nasOnline,
    List<NasHaIntegration>? integrations,
    List<NasHaEntity>? entities,
    List<NasHaEntity>? entityCatalog,
    Object? fusion = _unset,
    Object? catalogError = _unset,
    List<NasHaEntityPermission>? permissions,
    List<NasHaConsumableGroup>? consumableGroups,
    List<NasHaConsumableRecipe>? consumableRecipes,
    List<NasHaLinkageRule>? linkageRules,
    Object? linkageActionId = _unset,
    Object? linkageError = _unset,
    Map<String, NasHaEntityState>? entityStates,
    Set<String>? staleEntityIds,
    Set<String>? accessDeniedEntityIds,
    bool? isLoading,
    bool? isCommandLoading,
    Object? commandDeviceId = _unset,
    Object? message = _unset,
    Object? commandError = _unset,
    Object? lastRefreshedAt = _unset,
  }) {
    return SmartHomeState(
      devices: devices ?? this.devices,
      logs: logs ?? this.logs,
      haStatus: haStatus ?? this.haStatus,
      haAddress: haAddress ?? this.haAddress,
      nasAddress: nasAddress ?? this.nasAddress,
      nasOnline: nasOnline ?? this.nasOnline,
      integrations: integrations ?? this.integrations,
      entities: entities ?? this.entities,
      entityCatalog: entityCatalog ?? this.entityCatalog,
      fusion: identical(fusion, _unset) ? this.fusion : fusion as FusionHome?,
      catalogError: identical(catalogError, _unset) ? this.catalogError : catalogError as String?,
      permissions: permissions ?? this.permissions,
      consumableGroups: consumableGroups ?? this.consumableGroups,
      consumableRecipes: consumableRecipes ?? this.consumableRecipes,
      linkageRules: linkageRules ?? this.linkageRules,
      linkageActionId: identical(linkageActionId, _unset) ? this.linkageActionId : linkageActionId as String?,
      linkageError: identical(linkageError, _unset) ? this.linkageError : linkageError as String?,
      entityStates: entityStates ?? this.entityStates,
      staleEntityIds: staleEntityIds ?? this.staleEntityIds,
      accessDeniedEntityIds: accessDeniedEntityIds ?? this.accessDeniedEntityIds,
      isLoading: isLoading ?? this.isLoading,
      isCommandLoading: isCommandLoading ?? this.isCommandLoading,
      commandDeviceId: identical(commandDeviceId, _unset)
          ? this.commandDeviceId
          : commandDeviceId as String?,
      message: identical(message, _unset) ? this.message : message as String?,
      commandError: identical(commandError, _unset) ? this.commandError : commandError as String?,
      lastRefreshedAt: identical(lastRefreshedAt, _unset)
          ? this.lastRefreshedAt
          : lastRefreshedAt as DateTime?,
    );
  }
}

class SmartHomeController extends StateNotifier<SmartHomeState> {
  SmartHomeController(
    this._repository, {
    required String nasAddress,
    String? role,
    String? userId,
    this.assertWritable,
  })  : _nasAddress = nasAddress,
        _role = role,
        _userId = userId,
        super(
          SmartHomeState(
            devices: const <SmartDevice>[],
            logs: const <ConsumableLinkageLog>[],
            haStatus: HaConnectionStatus.unconfigured,
            haAddress: '',
            nasAddress: nasAddress,
            nasOnline: false,
          ),
        ) {
    unawaited(refresh());
  }

  static const _staleAfter = Duration(minutes: 5);

  final NasSmartHomeRepository _repository;
  final String _nasAddress;
  final String? _role;
  final String? _userId;
  final void Function()? assertWritable;
  bool get _canManageIntegration => _role == 'owner' || _role == 'admin';
  Future<bool>? _refreshInFlight;
  (String, String)? _sharedConnection;
  bool _discoveryInFlight = false;
  bool _permissionNoticeDismissed = false;
  final Map<String, NasHaEntity> _entitiesByKey = <String, NasHaEntity>{};
  final Map<String, NasHaEntityState> _statesByKey = <String, NasHaEntityState>{};
  final Map<String, bool> _stateFetchDenied = <String, bool>{};
  List<NasHaLinkageSuggestion> _linkageSuggestions = const <NasHaLinkageSuggestion>[];
  final Uuid _uuid = const Uuid();

  String _key(String integrationId, String entityId) => '$integrationId::$entityId';

  void dismissPermissionNotice() {
    if (!mounted || !state.isPermissionNotice) return;
    _permissionNoticeDismissed = true;
    state = state.copyWith(
      message: _deviceAccessNotice(
        hasDenied: state.hasPermissionError,
        hasStale: state.staleEntityIds.isNotEmpty,
      ),
    );
  }

  String? _deviceAccessNotice({required bool hasDenied, required bool hasStale}) {
    if (hasDenied && !_permissionNoticeDismissed) return _permissionNotice;
    return hasStale ? _staleNotice : null;
  }

  @override
  void dispose() {
    _entitiesByKey.clear();
    _statesByKey.clear();
    _stateFetchDenied.clear();
    _linkageSuggestions = const <NasHaLinkageSuggestion>[];
    super.dispose();
  }

  Future<void> refresh() async {
    if (!_discoveryInFlight) await _refreshChecked();
  }

  Future<bool> _refreshChecked() {
    // Do not replace the entity/state maps while a command is in flight.
    if (state.isCommandLoading) return Future<bool>.value(false);
    final current = _refreshInFlight;
    if (current != null) return current;
    final next = _refreshInternal();
    _refreshInFlight = next;
    return next.whenComplete(() {
      if (identical(_refreshInFlight, next)) _refreshInFlight = null;
    });
  }

  Future<bool> _refreshInternal() async {
    if (!_repository.isConfigured) {
      _setUnconfigured('尚未配置 NAS 地址，无法读取 Home Assistant。');
      return false;
    }

    if (mounted) {
      state = state.copyWith(
        isLoading: true,
        haStatus: HaConnectionStatus.syncing,
        nasAddress: _nasAddress,
        message: null,
        commandError: null,
      );
    }

    try {
      final hasCredentials = await _repository.restoreCredentials();
      if (!hasCredentials) {
        _setUnconfigured('尚未登录 NAS，无法读取 Home Assistant 集成。');
        return false;
      }

      final integrations = await _repository.listIntegrations();
      if (!mounted) return false;
      if (integrations.isEmpty) {
        state = state.copyWith(
          isLoading: false,
          haStatus: HaConnectionStatus.unconfigured,
          haAddress: '',
          nasOnline: true,
          integrations: const <NasHaIntegration>[],
          entities: const <NasHaEntity>[],
          entityCatalog: const <NasHaEntity>[],
          fusion: null,
          catalogError: null,
          permissions: const <NasHaEntityPermission>[],
          entityStates: const <String, NasHaEntityState>{},
          staleEntityIds: const <String>{},
          accessDeniedEntityIds: const <String>{},
          devices: const <SmartDevice>[],
          message: 'NAS 已连接，但尚未配置 Home Assistant 集成。',
          lastRefreshedAt: DateTime.now().toUtc(),
        );
        return false;
      }

      final integration = _selectIntegration(integrations);
      // The connection-test endpoint is an integration-management operation
      // and is intentionally restricted to owner/admin on the NAS. Members
      // must be able to read their already-authorized entities without
      // borrowing that privilege. Except for explicitly disabled integrations,
      // their authorized state reads below determine current availability;
      // a persisted failed/unknown management test may already be out of date.
      if (_canManageIntegration) {
        final connection = await _repository.testIntegration(integration.id);
        if (!mounted) return false;
        if (!connection.connected) {
          _setOffline(
            'Home Assistant 当前不可用${connection.errorCode == null ? '' : '（${connection.errorCode}）'}。',
            integrations: integrations,
            integration: integration,
          );
          return false;
        }
      } else if (integration.status == NasHaIntegrationStatus.disabled) {
        _setOffline(
          'Home Assistant 集成已禁用。',
          integrations: integrations,
          integration: integration,
        );
        return false;
      }

      final results = await Future.wait<Object>(<Future<Object>>[
        _repository.listEntities(integrationId: integration.id),
        _repository.listPermissions(),
      ]);
      if (!mounted) return false;
      var entities = (results[0] as List<NasHaEntity>)
          .where((entity) => entity.isVisible)
          .toList(growable: false);
      final permissions = results[1] as List<NasHaEntityPermission>;
      var catalog = const <NasHaEntity>[];
      String? catalogError;
      if (_canManageIntegration) {
        try {
          catalog = await _repository.listEntityCatalog(integration.id);
        } catch (error) {
          catalogError = error is NasApiError && error.kind == NasApiErrorKind.notFound
              ? 'NAS 尚不支持实体授权目录，请更新 NAS 后端后刷新。'
              : '读取实体授权目录失败，请检查 NAS 连接后刷新。';
        }
      }
      if (!mounted) return false;

      FusionHome? fusion;
      final connection = (integration.id, integration.baseUrl.toString());
      try {
        final shared = await _repository.fusion(integration.id);
        if (!mounted) return false;
        final arranged = shared.apply(entities);
        catalog = shared.apply(catalog);
        // A missing row can mean a replacement or a newly hidden registry
        // entry. Keep it in the settings catalog only until HA confirms it.
        entities = arranged.where((row) => !row.usesFusionLayout || row.revision == shared.revision)
            .toList(growable: false);
        fusion = shared;
        _sharedConnection = connection;
      } catch (error) {
        if (!mounted) return false;
        if (error is NasApiError && (error.isUnauthorized || error.kind == NasApiErrorKind.forbidden)) {
          rethrow;
        }
        // Missing integration is normal. A failed shared read must not restore
        // hidden entities or allow editing an unrelated local layout.
        if (error is NasApiError && error.kind == NasApiErrorKind.notFound) {
          _sharedConnection = null;
        } else {
          catalogError ??= '暂时无法读取 Fusion 设备组合，请刷新后再编辑。';
          if (_sharedConnection == connection) {
            final previous = {
              for (final row in state.entities)
                if (row.integrationId == integration.id && row.revision.startsWith('fusion-'))
                  row.id: row,
            };
            entities = entities.where((row) {
              final old = previous[row.id];
              return !row.usesFusionLayout || old != null && old.target == row.target &&
                  old.deviceId == row.deviceId;
            }).map((row) {
              if (!row.usesFusionLayout) return row;
              final old = previous[row.id]!;
              return row.withFusion({
                'group': old.groupId,
                // A former group alias can describe a now revoked sibling.
                'name': _canManageIntegration ? old.groupName : row.name,
                'area': row.areaName,
                'hidden': old.hidden,
                'published': old.published,
              }, old.revision);
            }).toList(growable: false);
          }
        }
      }

      _entitiesByKey
        ..clear()
        ..addEntries(entities.map((entity) => MapEntry(
              _key(entity.integrationId, entity.entityId),
              entity,
            )));
      _statesByKey.clear();
      _stateFetchDenied.clear();

      // Keep the HA REST and registry calls bounded when granting a full card
      // or refreshing a large catalog.
      var nextEntity = 0;
      Future<void> readStates() async {
        while (mounted && nextEntity < entities.length) {
          await _fetchState(entities[nextEntity++]);
        }
      }
      await Future.wait<void>(List.generate(8, (_) => readStates()));
      if (!mounted) return false;

      final staleEntityIds = <String>{};
      for (final entity in entities) {
        final key = _key(entity.integrationId, entity.entityId);
        final fetched = _statesByKey[key];
        if (fetched == null || _isStale(fetched.fetchedAt)) {
          staleEntityIds.add(key);
        }
      }

      final accessDenied = <String>{
        ..._stateFetchDenied.keys,
        ...entities.where((entity) => entity.isControllable && entity.isDailyVisible &&
            NasHaEntityPermission.effective(permissions, entity, _role, _userId)?.canControl != true)
            .map((entity) => _key(entity.integrationId, entity.entityId)),
      };
      final nextStates = Map<String, NasHaEntityState>.unmodifiable(_statesByKey);
      await _refreshLinkageData(entities: entities);
      if (!mounted) return false;
      state = state.copyWith(
        isLoading: false,
        haStatus: staleEntityIds.isEmpty && (entities.isNotEmpty || _canManageIntegration)
            ? HaConnectionStatus.online
            : HaConnectionStatus.stale,
        haAddress: integration.baseUrl.toString(),
        nasOnline: true,
        integrations: List<NasHaIntegration>.unmodifiable(integrations),
        entities: List<NasHaEntity>.unmodifiable(entities),
        entityCatalog: List<NasHaEntity>.unmodifiable(catalog),
        catalogError: catalogError,
        permissions: List<NasHaEntityPermission>.unmodifiable(permissions),
        entityStates: nextStates,
        staleEntityIds: Set<String>.unmodifiable(staleEntityIds),
        accessDeniedEntityIds: Set<String>.unmodifiable(accessDenied),
        fusion: fusion,
        devices: _mapDevices(entities, staleEntityIds),
        message: entities.isEmpty && !_canManageIntegration
            ? '当前账号没有可查看的设备，无法确认 Home Assistant 实时状态。'
            : _deviceAccessNotice(
                hasDenied: accessDenied.isNotEmpty,
                hasStale: staleEntityIds.isNotEmpty,
              ),
        lastRefreshedAt: DateTime.now().toUtc(),
      );
      return catalogError == null && staleEntityIds.isEmpty && _stateFetchDenied.isEmpty;
    } catch (error) {
      if (!mounted) return false;
      _setFailure(error);
      return false;
    } finally {
      if (mounted && state.isLoading) {
        state = state.copyWith(isLoading: false);
      }
    }
  }

  Future<void> _refreshLinkageData({List<NasHaEntity>? entities}) async {
    try {
      final results = await Future.wait<Object>(<Future<Object>>[
        _repository.listConsumableGroups(),
        _repository.listConsumableRecipes(),
        if (_canManageIntegration)
          _repository.listLinkageRules()
        else
          Future.value(const <NasHaLinkageRule>[]),
        _repository.listLinkageSuggestions(),
      ]);
      _linkageSuggestions = (results[3] as List<NasHaLinkageSuggestion>);
      final groups = results[0] as List<NasHaConsumableGroup>;
      final recipes = results[1] as List<NasHaConsumableRecipe>;
      final rules = results[2] as List<NasHaLinkageRule>;
      if (!mounted) return;
      state = state.copyWith(
        consumableGroups: List<NasHaConsumableGroup>.unmodifiable(groups),
        consumableRecipes: List<NasHaConsumableRecipe>.unmodifiable(recipes),
        linkageRules: List<NasHaLinkageRule>.unmodifiable(rules),
        logs: _mapLinkageLogs(
          _linkageSuggestions,
          rules: rules,
          recipes: recipes,
          entities: entities ?? state.entities,
        ),
        linkageError: null,
      );
    } catch (error) {
      // Device state remains useful if the optional linkage routes have not
      // been deployed yet. Never create local suggestions or local deductions.
      if (!mounted) return;
      state = state.copyWith(
        logs: const <ConsumableLinkageLog>[],
        linkageError: error is NasApiError ? error.message : '读取耗材联动数据失败。',
      );
    }
  }

  List<ConsumableLinkageLog> _mapLinkageLogs(
    List<NasHaLinkageSuggestion> suggestions, {
    List<NasHaLinkageRule>? rules,
    List<NasHaConsumableRecipe>? recipes,
    List<NasHaEntity>? entities,
  }) {
    final resolvedRules = rules ?? state.linkageRules;
    final recipesById = {
      for (final recipe in recipes ?? state.consumableRecipes) recipe.id: recipe.name,
    };
    final resolvedEntities = entities ?? state.entities;
    return List<ConsumableLinkageLog>.unmodifiable(suggestions.map((suggestion) {
      final rule = resolvedRules.where((item) => item.id == suggestion.ruleId).firstOrNull;
      final entity = resolvedEntities.where((item) =>
          item.integrationId == (rule?.integrationId ?? '') &&
          item.entityId == (rule?.entityId ?? '')).firstOrNull;
      final name = suggestion.consumableName ??
          recipesById[suggestion.recipeId] ??
          '耗材配方';
      final program = suggestion.program;
      return ConsumableLinkageLog(
        id: suggestion.id,
        deviceName: suggestion.deviceName ?? entity?.name ?? 'Home Assistant 设备',
        eventSummary: suggestion.eventSummary ??
            (program == null ? '运行 ${suggestion.applianceRunId} 已完成' : '$program 已完成'),
        consumableName: name,
        quantity: suggestion.quantity,
        unit: suggestion.unit == null ? '' : _unitLabel(suggestion.unit!.name),
        status: _mapSuggestionStatus(suggestion.status),
        timestamp: suggestion.createdAt,
        purchaseSuggestions: suggestion.purchaseSuggestions
            .map((item) => ConsumablePurchaseSuggestion(
                  productId: item.productId,
                  productName: item.productName,
                  quantity: item.quantity,
                  unit: _unitLabel(item.unit.name),
                ))
            .toList(growable: false),
        ruleDescription: suggestion.ruleName ?? rule?.name ?? '设备事件触发耗材建议',
      );
    }));
  }

  ConsumableActionStatus _mapSuggestionStatus(NasHaLinkageSuggestionStatus status) {
    switch (status) {
      case NasHaLinkageSuggestionStatus.pending:
        return ConsumableActionStatus.pending;
      case NasHaLinkageSuggestionStatus.deducted:
        return ConsumableActionStatus.deducted;
      case NasHaLinkageSuggestionStatus.ignored:
        return ConsumableActionStatus.ignored;
      case NasHaLinkageSuggestionStatus.insufficientStock:
        return ConsumableActionStatus.insufficientStock;
      case NasHaLinkageSuggestionStatus.unknown:
        return ConsumableActionStatus.pending;
    }
  }

  String _unitLabel(String value) {
    const labels = <String, String>{
      'piece': '件',
      'capsule': '颗',
      'tablet': '片',
      'load': '次',
      'cycle': '次',
    };
    return labels[value] ?? value;
  }

  Future<void> _fetchState(NasHaEntity entity) async {
    final key = _key(entity.integrationId, entity.entityId);
    try {
      final remoteState = await _repository.fetchEntityState(
        integrationId: entity.integrationId,
        entityId: entity.entityId,
      );
      if (!mounted || remoteState.entityId != entity.entityId) return;
      _statesByKey[key] = remoteState;
    } on NasApiError catch (error) {
      if (!mounted) return;
      if (error.kind == NasApiErrorKind.forbidden ||
          error.kind == NasApiErrorKind.unauthorized) {
        _stateFetchDenied[key] = true;
      }
      // Keep no fabricated state. _mapDevices may use the server's cached
      // current_state and will mark it stale because no fresh fetch exists.
    } catch (_) {
      // A single broken entity must not hide all other real entities.
    }
  }

  bool _isStale(DateTime fetchedAt) =>
      DateTime.now().toUtc().difference(fetchedAt.toUtc()) > _staleAfter;

  List<SmartDevice> _mapDevices(
    List<NasHaEntity> entities,
    Set<String> staleEntityIds,
  ) {
    final grouped = <String, List<SmartDevice>>{};
    final sources = <String, NasHaEntity>{};
    for (final entity in entities) {
        if (!entity.isDailyVisible ||
            _stateFetchDenied[entity.target] == true ||
            !const {'light', 'switch', 'climate', 'media_player', 'washer',
              'fan', 'input_boolean', 'sensor', 'binary_sensor', 'number',
              'select', 'camera', 'cover', 'humidifier', 'water_heater',
              'vacuum', 'valve', 'lock', 'event', 'device_tracker',
            }.contains(entity.domain.toLowerCase())) {
          continue;
        }
        final key = _key(entity.integrationId, entity.entityId);
        final remoteState = _statesByKey[key];
        final rawState = remoteState?.state ?? entity.currentState;
        final attributes = remoteState?.attributes ?? const <String, dynamic>{};
        final numericState = rawState != null && num.tryParse(rawState) != null;
        final isUnavailable = rawState == null ||
            rawState == 'unknown' ||
            rawState == 'unavailable' || rawState == 'restored' || attributes['restored'] == true;
        final stale = staleEntityIds.contains(key) || remoteState == null;
        final type = _deviceType(entity.domain);
        final isOn = _isOn(entity.domain, rawState);
        final status = _statusText(
          attributes['restored'] == true ? 'restored' : rawState,
          stale: stale,
          denied: _stateFetchDenied[key] == true,
        );
        final unit = _stringAttribute(attributes, 'unit_of_measurement') ?? entity.unit;
        final power = _supportsCommand(entity, NasHaCommand.turnOn) ||
            _supportsCommand(entity, NasHaCommand.turnOff);
        final hasTarget = _numberAttribute(attributes, 'temperature') != null;
        final hasBrightnessReading = _numberAttribute(attributes, 'brightness_pct') != null ||
            _numberAttribute(attributes, 'brightness') != null;
        final colorModes = attributes['supported_color_modes'];
        final liveDimming = colorModes is List && colorModes.any(
          const {'brightness', 'color_temp', 'hs', 'xy', 'rgb', 'rgbw', 'rgbww', 'white'}.contains,
        );
        sources[key] = entity;
        grouped.putIfAbsent(entity.cardKey, () => []).add(SmartDevice(
          id: key,
          domain: entity.domain,
          deviceClass: entity.deviceClass,
          hasPower: power,
          hasBrightness: entity.domain == 'light' &&
              (hasBrightnessReading || liveDimming || _supportsCommand(entity, NasHaCommand.setBrightness)),
          hasBrightnessReading: hasBrightnessReading,
          hasTarget: entity.domain == 'climate' && hasTarget,
          modes: entity.hvacModes
              .map((mode) => _displayHvacMode(mode, const {})).toList(growable: false),
          name: entity.name,
          room: entity.areaName?.trim().isNotEmpty == true ? entity.areaName! : '未分区',
          type: type,
          isOn: isOn,
          brightness: _brightness(attributes),
          temperature: _temperature(attributes),
          mode: _displayHvacMode(rawState, attributes),
          windSpeed: _stringAttribute(attributes, 'fan_mode') ?? '未知',
          statusText: !stale && !isUnavailable && unit != null && numericState
              ? '$status $unit' : status,
          washerState: _washerState(rawState),
          isReachable: !isUnavailable && !stale,
        ));
    }
    return List.unmodifiable(grouped.entries.map((group) {
      final features = group.value;
      final powers = features.where((item) => item.hasPower).toList();
      final main = powers.length == 1 ? powers.single : features.firstWhere(
        (item) => item.domain == 'light' || item.domain == 'climate',
        orElse: () => features.first,
      );
      final source = sources[main.id]!;
      final rooms = features.map((item) => item.room).where((r) => r != '未分区').toSet();
      final summary = [main, ...features.where((item) => item.id != main.id)]
          .where((item) => item.isReachable).take(3).map((item) {
        if (features.length == 1) return item.statusText;
        final short = item.name.startsWith(source.cardName)
            ? item.name.substring(source.cardName.length).trim() : item.name;
        return short.isEmpty ? item.statusText : '$short ${item.statusText}';
      }).toList();
      final unavailable = features.where((item) => !item.isReachable &&
          (main.domain != 'light' || !main.isReachable || item.hasPower));
      if (unavailable.isNotEmpty) {
        summary.add(features.length == 1 ? main.statusText
            : unavailable.length == features.length ? '暂无可用状态' : '部分功能不可用');
      }
      final hardware = <String>{
        for (final item in features)
          [sources[item.id]?.manufacturer, sources[item.id]?.model].whereType<String>().join(' '),
      }..remove('');
      return main.copyWith(
        cardId: group.key,
        features: List.unmodifiable(features),
        name: source.cardName,
        room: rooms.length > 1 ? '多个房间' : rooms.firstOrNull ?? main.room,
        hardware: hardware.join(' · '),
        hasPower: powers.length == 1,
        isOn: powers.length == 1 && main.isOn,
        statusText: summary.join(' · '),
      );
    }));
  }

  DeviceType _deviceType(String domain) {
    switch (domain.toLowerCase()) {
      case 'light':
        return DeviceType.light;
      case 'media_player':
        return DeviceType.tv;
      case 'climate':
        return DeviceType.climate;
      case 'washer':
        return DeviceType.washer;
      case 'switch':
        return DeviceType.switchDevice;
      default:
        return DeviceType.switchDevice;
    }
  }

  bool _isOn(String domain, String? value) {
    if (value == null) return false;
    final normalized = value.toLowerCase();
    if (domain == 'climate' || domain == 'media_player') {
      return normalized != 'off' && normalized != 'unknown' && normalized != 'unavailable';
    }
    return normalized == 'on' || normalized == 'playing' || normalized == 'active' || normalized == 'running';
  }

  String _statusText(
    String? rawState, {
    required bool stale,
    required bool denied,
  }) {
    if (denied) return '无权限查看实时状态';
    if (rawState == null) return '未读到状态';
    if (stale && const {'unknown', 'unavailable', 'restored'}.contains(rawState)) return '实时状态未读到';
    if (rawState == 'unavailable') return '设备离线';
    if (rawState == 'unknown') return 'HA 未上报状态';
    if (rawState == 'restored') return '等待 HA 更新状态';
    if (stale) return '最近状态：${_localizedState(rawState)}（可能已过期）';
    return _localizedState(rawState);
  }

  String _localizedState(String value) {
    const values = <String, String>{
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
      'heat_cool': '冷热自动',
      'running': '运行中',
      'completed': '已完成',
    };
    return values[value.toLowerCase()] ?? value;
  }

  int _brightness(Map<String, dynamic> attributes) {
    final percentage = _numberAttribute(attributes, 'brightness_pct');
    if (percentage != null) return percentage.round().clamp(0, 100);
    final raw = _numberAttribute(attributes, 'brightness');
    if (raw == null) return 0;
    return (raw / 255 * 100).round().clamp(0, 100);
  }

  double _temperature(Map<String, dynamic> attributes) {
    final value = _numberAttribute(attributes, 'temperature') ??
        _numberAttribute(attributes, 'current_temperature');
    return (value ?? 0).clamp(-100, 200).toDouble();
  }

  String _displayHvacMode(String? state, Map<String, dynamic> attributes) {
    final raw = _stringAttribute(attributes, 'hvac_mode') ?? state;
    switch (raw) {
      case 'cool':
        return '制冷';
      case 'heat':
        return '制热';
      case 'fan_only':
        return '送风';
      case 'dry':
        return '除湿';
      case 'auto':
        return '自动';
      case 'heat_cool':
        return '冷热自动';
      case 'off':
        return '关闭';
      default:
        return raw ?? '未知';
    }
  }

  WasherState _washerState(String? value) {
    switch (value?.toLowerCase()) {
      case 'running':
        return WasherState.running;
      case 'completed':
        return WasherState.completed;
      default:
        return WasherState.idle;
    }
  }

  String? _stringAttribute(Map<String, dynamic> attributes, String key) {
    final value = attributes[key];
    return value is String && value.trim().isNotEmpty ? value : null;
  }

  num? _numberAttribute(Map<String, dynamic> attributes, String key) {
    final value = attributes[key];
    if (value is num && value.isFinite) return value;
    final parsed = value is String ? num.tryParse(value) : null;
    return parsed != null && parsed.isFinite ? parsed : null;
  }

  NasHaEntity? _entityFor(String id) => _entitiesByKey[id];

  /// Shared preflight for the home shortcuts and the remote command boundary.
  /// A role whitelist never implies HA connectivity or fresh device state.
  String? commandUnavailableReason(
    String id, {
    NasHaCommand command = NasHaCommand.toggle,
  }) {
    try {
      assertWritable?.call();
    } on StateError catch (error) {
      return error.message.toString();
    }
    if (state.isCommandLoading) return '控制请求进行中，请勿重复提交。';
    if (state.isLoading) return '正在读取 Home Assistant 状态，请稍后再试。';
    if (!state.nasOnline || state.haStatus == HaConnectionStatus.unconfigured) {
      return '请先连接 NAS 并配置 Home Assistant。';
    }
    if (state.haStatus == HaConnectionStatus.offline ||
        state.haStatus == HaConnectionStatus.syncing) {
      return 'Home Assistant 当前不可用，未发送控制请求。';
    }
    final entity = _entityFor(id);
    if (entity == null || !entity.isVisible) return '未找到对应的远程实体。';
    if (entity.hidden || entity.managementOnly || !entity.isControllable || state.accessDeniedEntityIds.contains(id)) {
      return '当前账号没有该设备的控制权限。';
    }
    final permission = _permissionFor(entity);
    if (permission == null || !permission.canView || !permission.canControl ||
        !permission.allowedCommands.contains(nasHaCommandValue(command))) {
      return '当前账号没有执行“${nasHaCommandValue(command)}”的权限。';
    }
    if (!_supportsCommand(entity, command)) {
      return '该设备不支持此快捷控制（unsupported capability），未发送请求。';
    }
    final remoteState = state.entityStates[id];
    if (remoteState == null || remoteState.entityId != entity.entityId ||
        state.staleEntityIds.contains(id) || _isStale(remoteState.fetchedAt)) {
      return '设备状态已过期，请进入家居页刷新后再试。';
    }
    if (command == NasHaCommand.volumeMute &&
        remoteState.attributes['is_volume_muted'] is! bool) {
      return '设备尚未报告静音状态。';
    }
    final value = remoteState.state.trim().toLowerCase();
    if ((value == 'unknown' && command != NasHaCommand.activateScene) ||
        value.isEmpty || value == 'unavailable' || value == 'restored' ||
        (remoteState.attributes.containsKey('restored') && remoteState.attributes['restored'] != false)) {
      return '设备当前离线或状态未知，未发送控制请求。';
    }
    return null;
  }

  bool _supportsCommand(NasHaEntity entity, NasHaCommand command) {
    if (_isRoutine(command)) {
      return _routineCommand(entity) == command;
    }
    if (!const {'light', 'switch', 'climate', 'media_player', 'fan', 'input_boolean'}.contains(entity.domain)) {
      return false;
    }
    final caps = entity.capabilities.map((value) => value.trim().toLowerCase()).toSet();
    bool has(List<String> values) => values.any(caps.contains);
    switch (command) {
      case NasHaCommand.turnOn:
      case NasHaCommand.turnOff:
      case NasHaCommand.toggle:
        return has([nasHaCommandValue(command), 'on_off', 'power', 'switch']);
      case NasHaCommand.setBrightness:
        return entity.domain == 'light' && has(['brightness']);
      case NasHaCommand.setTemperature:
        return entity.domain == 'climate' && has(['temperature', 'temperature_control', 'temperature_range']);
      case NasHaCommand.setHvacMode:
        return entity.domain == 'climate' && has(['hvac_mode', 'hvac_modes']) &&
            entity.hvacModes.isNotEmpty;
      case NasHaCommand.setFanMode:
        return entity.domain == 'climate' &&
            caps.contains('set_fan_mode') &&
            entity.fanModes.isNotEmpty;
      case NasHaCommand.setColorTemp:
      case NasHaCommand.setLightColor:
      case NasHaCommand.setLightEffect:
        return entity.domain == 'light' && caps.contains(nasHaCommandValue(command));
      case NasHaCommand.setSwingMode:
        return entity.domain == 'climate' && caps.contains(nasHaCommandValue(command));
      case NasHaCommand.volumeUp:
      case NasHaCommand.volumeDown:
      case NasHaCommand.volumeMute:
        return entity.domain == 'media_player' &&
            caps.contains(nasHaCommandValue(command));
      case NasHaCommand.play:
      case NasHaCommand.pause:
        return entity.domain == 'media_player' &&
            has([nasHaCommandValue(command), 'media_playback', 'play_pause']);
      case NasHaCommand.activateScene:
      case NasHaCommand.runScript:
        return false;
    }
  }

  bool _isRoutine(NasHaCommand command) =>
      command == NasHaCommand.activateScene || command == NasHaCommand.runScript;

  NasHaCommand? _routineCommand(NasHaEntity entity) => switch (entity.domain) {
    'scene' => NasHaCommand.activateScene,
    'script' => NasHaCommand.runScript,
    _ => null,
  };

  List<({String id, String target, bool isScene, String? unavailable})>
  get homeRoutines => [
    for (final entity in state.entities)
      if (_routineCommand(entity) case final command?)
        if (entity.isDailyVisible && entity.isControllable)
          if (_permissionFor(entity) case NasHaEntityPermission(
              canView: true, canControl: true, :final allowedCommands,
            ) when allowedCommands.contains(nasHaCommandValue(command)))
          (
            id: _key(entity.integrationId, entity.entityId),
            target: _assistantDeviceTarget(entity),
            isScene: command == NasHaCommand.activateScene,
            unavailable: commandUnavailableReason(
              _key(entity.integrationId, entity.entityId),
              command: command,
            ),
          ),
  ];

  String? powerUnavailableReason(String id, {required bool turnOn}) =>
      commandUnavailableReason(
        id,
        command: turnOn ? NasHaCommand.turnOn : NasHaCommand.turnOff,
      );

  Future<String> assistantContext() async {
    await refresh();
    return '【当前已授权设备；只能使用列出的命令】\n${jsonEncode([
      for (final card in state.devices)
        for (final device in card.functions)
        {
          'id': device.id, 'name': device.name, 'room': device.room,
          'state': device.statusText,
          'commands': [
            for (final command in NasHaCommand.values)
              if (AiInventoryAction.deviceCommands.contains(nasHaCommandValue(command)) &&
                  commandUnavailableReason(device.id, command: command) == null)
                nasHaCommandValue(command),
          ],
          'hvacModes': _entityFor(device.id)?.hvacModes,
          'temperatureMin': _entityFor(device.id)?.temperatureMin,
          'temperatureMax': _entityFor(device.id)?.temperatureMax,
        },
      for (final routine in homeRoutines)
        if (routine.unavailable == null)
          {
            'id': routine.id,
            'name': routine.target,
            'commands': [routine.isScene ? 'activate_scene' : 'run_script'],
          },
    ])}';
  }

  ({
    NasHaCommand command,
    NasHaCommandParameters? parameters,
    String description,
  })
  _assistantCommand(AiInventoryAction action) {
    final command = NasHaCommand.values.firstWhere(
      (value) =>
          nasHaCommandValue(value) == action.string('command') &&
          AiInventoryAction.deviceCommands.contains(nasHaCommandValue(value)),
      orElse: () => throw StateError('不支持该设备命令。'),
    );
    final unavailable = commandUnavailableReason(action.id, command: command);
    if (unavailable != null) throw StateError(unavailable);
    final entity = _entityFor(action.id)!;
    final value = action.arguments['value'];
    NasHaCommandParameters? parameters;
    switch (command) {
      case NasHaCommand.setBrightness:
        if (value is! int || value < 0 || value > 100) {
          throw StateError('亮度应为 0～100。');
        }
        parameters = NasHaBrightnessParameters(value);
      case NasHaCommand.setTemperature:
        if (value is! num ||
            !value.isFinite ||
            value < (entity.temperatureMin ?? 16) ||
            value > (entity.temperatureMax ?? 30)) {
          throw StateError('温度超出设备支持范围。');
        }
        parameters = NasHaTemperatureParameters(value.toDouble());
      case NasHaCommand.setHvacMode:
        if (value is! String || !entity.hvacModes.contains(value)) {
          throw StateError('设备不支持该模式。');
        }
        parameters = NasHaHvacModeParameters(value);
      case NasHaCommand.activateScene:
      case NasHaCommand.runScript:
        if (value != null) throw StateError('场景和脚本不接受参数。');
      default:
        break;
    }
    const labels = {
      'turn_on': '打开',
      'turn_off': '关闭',
      'set_brightness': '设置亮度',
      'set_temperature': '设置温度',
      'set_hvac_mode': '设置空调模式',
      'play': '播放',
      'pause': '暂停',
      'activate_scene': '激活场景',
      'run_script': '运行脚本',
    };
    final target = _assistantDeviceTarget(entity);
    final ambiguous =
        state.entities
            .where((other) => _assistantDeviceTarget(other) == target)
            .length >
        1;
    final detail = _isRoutine(command)
        ? 'Home Assistant 将执行其中配置的操作。'
        : '操作前状态：${_localizedState(state.entityStates[action.id]?.state ?? 'unknown')}。';
    return (
      command: command,
      parameters: parameters,
      description:
          '${labels[nasHaCommandValue(command)]}$target'
          '${value == null ? '' : '：$value'}。\n$detail'
          '${ambiguous ? '\n设备标识：${entity.entityId}' : ''}',
    );
  }

  String _assistantDeviceTarget(NasHaEntity entity) {
    var name = entity.name.trim().replaceAll(RegExp(r'\s+'), ' ');
    if (entity.domain == 'light') {
      name = name.replaceFirst(RegExp(r'灯 灯$'), '灯');
    }
    final room = entity.areaName?.trim();
    return room == null || room.isEmpty ? '「$name」' : '「$room · $name」';
  }

  Future<String> describeAssistantCommand(AiInventoryAction action) async =>
      _assistantCommand(action).description;

  Future<String> executeAssistantCommand(AiInventoryAction action) async {
    final prepared = _assistantCommand(action);
    await _sendCommandForDevice(
      action.id,
      prepared.command,
      parameters: prepared.parameters,
    );
    if (!mounted) throw StateError('设备连接已变化，请核实设备状态。');
    if (state.commandError != null) throw StateError(state.commandError!);
    if (_isRoutine(prepared.command)) return _routineReceipt;
    if (state.staleEntityIds.contains(action.id)) {
      throw StateError('命令已接受，设备状态仍待核实。');
    }
    final remote = state.entityStates[action.id];
    final value = action.arguments['value'];
    final reachedTarget = switch (prepared.command) {
      NasHaCommand.turnOn =>
        remote?.state == 'on' ||
            (!{'light', 'switch'}.contains(_entityFor(action.id)?.domain) &&
                remote != null &&
                !{'off', 'unknown', 'unavailable'}.contains(remote.state)),
      NasHaCommand.turnOff => remote?.state == 'off',
      NasHaCommand.play => remote?.state == 'playing',
      NasHaCommand.pause => remote?.state == 'paused',
      NasHaCommand.setHvacMode =>
        remote?.state == value || remote?.attributes['hvac_mode'] == value,
      NasHaCommand.setTemperature => remote?.attributes['temperature'] == value,
      NasHaCommand.setBrightness =>
        remote?.attributes['brightness_pct'] == value ||
            (remote?.attributes['brightness'] is num &&
                value is int &&
                (((remote!.attributes['brightness'] as num) * 100 / 255)
                                .round() -
                            value)
                        .abs() <=
                    1),
      _ => false,
    };
    if (!reachedTarget) {
      throw StateError('指令已接受，设备尚未确认目标状态。请在家居页查看后再操作，避免重复发送。');
    }
    final entity = _entityFor(action.id);
    if (entity == null || remote == null) throw StateError('设备连接已变化，请核实设备状态。');
    final target = _assistantDeviceTarget(entity);
    final summary = switch (prepared.command) {
      NasHaCommand.turnOn => '已打开$target。',
      NasHaCommand.turnOff => '已关闭$target。',
      NasHaCommand.setBrightness => '已将$target的亮度设为 $value%。',
      NasHaCommand.setTemperature => '已将$target的设定温度调为 $value°C。',
      NasHaCommand.setHvacMode =>
        '已将$target切换为${_localizedState(value as String)}模式。',
      NasHaCommand.play => '$target已开始播放。',
      NasHaCommand.pause => '$target已暂停播放。',
      _ => '设备操作已确认。',
    };
    final brightnessPercent =
        _numberAttribute(remote.attributes, 'brightness_pct') ??
        (_numberAttribute(remote.attributes, 'brightness') == null
            ? null
            : _numberAttribute(remote.attributes, 'brightness')! * 100 / 255);
    final brightness = entity.domain == 'light' && brightnessPercent != null
        ? '\n亮度：${brightnessPercent.round().clamp(0, 100)}%。'
        : '';
    return '$summary\n设备反馈：${_localizedState(remote.state)}（${remote.state}）。$brightness';
  }

  static const _routineReceipt = 'Home Assistant 已接受调用。请在 HA 中查看相关设备的实际状态。';

  Future<String> invokeRoutine(String id) async {
    final entity = _entityFor(id);
    final command = entity == null ? null : _routineCommand(entity);
    if (command == null) return '未找到可调用的场景或脚本。';
    final unavailable = commandUnavailableReason(id, command: command);
    if (unavailable != null) return unavailable;
    await _sendCommandForDevice(id, command);
    if (!mounted) return '连接已变化，请在 Home Assistant 核实调用结果。';
    return state.commandError ?? _routineReceipt;
  }

  /// Set an explicit target instead of assuming that every HA power entity
  /// supports toggle. A stale UI callback cannot invert the device twice.
  Future<void> setDevicePower(String id, bool turnOn) => _sendCommandForDevice(
        id,
        turnOn ? NasHaCommand.turnOn : NasHaCommand.turnOff,
      );

  Future<void> toggleDevice(String id) => _sendCommandForDevice(
        id,
        NasHaCommand.toggle,
      );

  Future<void> setClimateMode(String id, String mode) async {
    final entity = _entityFor(id);
    if (entity == null) {
      _commandFailure('未找到对应的远程实体。');
      return;
    }
    final remoteMode = _remoteHvacMode(entity, mode);
    if (entity.hvacModes.isNotEmpty && !entity.hvacModes.contains(remoteMode)) {
      _commandFailure('该空调不支持“$mode”模式，未发送控制请求。');
      return;
    }
    await _sendCommandForDevice(
      id,
      NasHaCommand.setHvacMode,
      parameters: NasHaHvacModeParameters(remoteMode),
    );
  }

  List<String> climateFanModes(String id) =>
      _entityFor(id)?.fanModes.toSet().toList(growable: false) ?? const [];

  Future<void> setClimateWindSpeed(String id, String speed) async {
    if (!climateFanModes(id).contains(speed)) {
      _commandFailure('该空调不支持所选风速。');
      return;
    }
    await _sendCommandForDevice(
      id,
      NasHaCommand.setFanMode,
      parameters: NasHaFanModeParameters(speed),
    );
  }

  Future<void> setLightColorTemperature(String id, int kelvin) =>
      _sendCommandForDevice(id, NasHaCommand.setColorTemp,
          parameters: NasHaColorTempParameters(kelvin));

  Future<void> setLightColor(String id, double hue, double saturation) =>
      _sendCommandForDevice(id, NasHaCommand.setLightColor,
          parameters: NasHaLightColorParameters(hue, saturation));

  Future<void> setLightEffect(String id, String effect) =>
      _sendCommandForDevice(id, NasHaCommand.setLightEffect,
          parameters: NasHaLightEffectParameters(effect));

  Future<void> setClimateSwingMode(String id, String mode) =>
      _sendCommandForDevice(id, NasHaCommand.setSwingMode,
          parameters: NasHaSwingModeParameters(mode));

  Future<void> stepMediaVolume(String id, {required bool increase}) =>
      _sendCommandForDevice(
        id,
        increase ? NasHaCommand.volumeUp : NasHaCommand.volumeDown,
      );

  Future<void> toggleMediaMute(String id) async {
    final muted = state.entityStates[id]?.attributes['is_volume_muted'];
    if (muted is! bool) {
      _commandFailure('设备尚未报告静音状态。');
      return;
    }
    await _sendCommandForDevice(
      id,
      NasHaCommand.volumeMute,
      parameters: NasHaVolumeMuteParameters(!muted),
    );
  }

  Future<void> updateClimateTemperature(String id, double delta) async {
    final entity = _entityFor(id);
    if (entity == null) {
      _commandFailure('未找到对应的远程实体。');
      return;
    }
    final device = state.devices.expand((card) => card.functions).where((item) => item.id == id).firstOrNull;
    if (device == null || !device.hasTarget) {
      _commandFailure('未找到对应的设备状态。');
      return;
    }
    final attrs = state.entityStates[id]?.attributes ?? const <String, dynamic>{};
    final min = _numberAttribute(attrs, 'min_temp') ?? entity.temperatureMin;
    final max = _numberAttribute(attrs, 'max_temp') ?? entity.temperatureMax;
    final step = _numberAttribute(attrs, 'target_temp_step');
    final target = _numberAttribute(attrs, 'temperature');
    if (min == null || max == null || target == null ||
        !min.isFinite || !max.isFinite || !target.isFinite || min >= max) {
      _commandFailure('空调尚未报告可用的设定温度范围。');
      return;
    }
    final adjustment = step != null && step.isFinite && step > 0
        ? step * delta
        : delta;
    final next = double.parse((target + adjustment).toStringAsFixed(3));
    final temperature = next.clamp(min, max).toDouble();
    if (temperature == target) return;
    await _sendCommandForDevice(
      id,
      NasHaCommand.setTemperature,
      parameters: NasHaTemperatureParameters(temperature),
    );
  }

  Future<void> updateClimateTemperatureRange(String id, double delta, {required bool lower}) async {
    final entity = _entityFor(id);
    final remote = state.entityStates[id];
    if (entity == null || remote == null || remote.state != 'heat_cool' ||
        !entity.capabilities.contains('temperature_range')) {
      _commandFailure('当前模式无法设置温度区间。');
      return;
    }
    final attrs = remote.attributes;
    final min = _numberAttribute(attrs, 'min_temp') ?? entity.temperatureMin;
    final max = _numberAttribute(attrs, 'max_temp') ?? entity.temperatureMax;
    final low = _numberAttribute(attrs, 'target_temp_low')?.toDouble();
    final high = _numberAttribute(attrs, 'target_temp_high')?.toDouble();
    final step = _numberAttribute(attrs, 'target_temp_step') ?? 1.0;
    if (min == null || max == null || low == null || high == null ||
        ![min, max, low, high, step].every((v) => v.isFinite) ||
        min > low || low > high || high > max || step <= 0 || min < -100 || max > 200) {
      _commandFailure('空调尚未报告可用的温度上下限。');
      return;
    }
    final next = double.parse(((lower ? low : high) + step * delta).toStringAsFixed(3));
    final nextLow = lower ? next.clamp(min, high).toDouble() : low;
    final nextHigh = lower ? high : next.clamp(low, max).toDouble();
    if (nextLow == low && nextHigh == high) return;
    await _sendCommandForDevice(id, NasHaCommand.setTemperature,
        parameters: NasHaTemperatureRangeParameters(nextLow, nextHigh));
  }

  Future<void> updateLightBrightness(String id, int brightness) =>
      _sendCommandForDevice(
        id,
        NasHaCommand.setBrightness,
        parameters: NasHaBrightnessParameters(brightness.clamp(0, 100)),
      );

  Future<void> _sendCommandForDevice(
    String id,
    NasHaCommand command, {
    NasHaCommandParameters? parameters,
  }) async {
    // A synchronous guard covers two taps before the next widget rebuild.
    if (state.isCommandLoading) return;
    final unavailable = commandUnavailableReason(id, command: command);
    if (unavailable != null) {
      _commandFailure(unavailable);
      return;
    }
    final entity = _entityFor(id)!;

    state = state.copyWith(
      isCommandLoading: true,
      commandDeviceId: id,
      commandError: null,
    );
    try {
      final result = await _repository.sendCommand(
        expectedEntityId: entity.id,
        integrationId: entity.integrationId,
        entityId: entity.entityId,
        command: command,
        requestId: _uuid.v4(),
        parameters: parameters,
      );
      if (!mounted) return;
      if (!result.accepted) {
        _commandFailure('NAS 未接受该控制请求。');
        return;
      }

      if (result.entityId != entity.entityId ||
          result.command != nasHaCommandValue(command)) {
        _commandFailure('NAS 返回的控制回执不匹配，未确认成功。');
        return;
      }
      if (_isRoutine(command)) {
        state = state.copyWith(message: _routineReceipt);
        return;
      }
      final remoteState = result.state ??
          await _repository.fetchEntityState(
            integrationId: entity.integrationId,
            entityId: entity.entityId,
          );
      if (!mounted) return;
      if (remoteState.entityId != entity.entityId) {
        _commandFailure('NAS 返回的设备状态不匹配，未确认成功。');
        return;
      }
      _statesByKey[id] = remoteState;
      _stateFetchDenied.remove(id);
      final stale = _isStale(remoteState.fetchedAt);
      final staleIds = {...state.staleEntityIds}
        ..remove(id);
      if (stale) staleIds.add(id);
      if (!mounted) return;
      state = state.copyWith(
        isCommandLoading: false,
        commandDeviceId: null,
        entityStates: Map<String, NasHaEntityState>.unmodifiable(_statesByKey),
        staleEntityIds: Set<String>.unmodifiable(staleIds),
        devices: _mapDevices(state.entities, staleIds),
        haStatus: staleIds.isEmpty ? HaConnectionStatus.online : HaConnectionStatus.stale,
        message: stale ? '命令已接受，但返回的设备状态仍可能已过期。' : null,
        commandError: null,
      );
    } on NasApiError catch (error) {
      if (!mounted) return;
      if (error.kind == NasApiErrorKind.forbidden || error.kind == NasApiErrorKind.unauthorized) {
        final denied = {...state.accessDeniedEntityIds, id};
        state = state.copyWith(accessDeniedEntityIds: Set<String>.unmodifiable(denied));
      }
      final unknown = error.code == 'HA_COMMAND_RESULT_UNKNOWN' ||
          error.kind == NasApiErrorKind.network ||
          error.kind == NasApiErrorKind.timeout ||
          (error.kind == NasApiErrorKind.server && error.code != 'HA_UNAVAILABLE');
      _commandFailure(_isRoutine(command) && unknown
          ? '场景或脚本调用结果未知。请先在 Home Assistant 核实，再决定是否重新调用。'
          : _friendlyCommandError(error));
    } catch (error) {
      if (mounted) {
        _commandFailure(_isRoutine(command)
            ? '场景或脚本调用结果未知，请在 Home Assistant 核实。'
            : '控制请求失败，设备状态未修改。');
      }
    } finally {
      if (mounted && state.isCommandLoading) {
        state = state.copyWith(
          isCommandLoading: false,
          commandDeviceId: null,
        );
      }
    }
  }

  NasHaEntityPermission? _permissionFor(NasHaEntity entity) =>
      NasHaEntityPermission.effective(state.permissions, entity, _role, _userId);

  String _remoteHvacMode(NasHaEntity entity, String displayMode) {
    const aliases = <String, String>{
      '制冷': 'cool',
      '制热': 'heat',
      '送风': 'fan_only',
      '除湿': 'dry',
      '自动': 'auto',
      '冷热自动': 'heat_cool',
      '关闭': 'off',
    };
    final candidate = aliases[displayMode] ?? displayMode;
    if (entity.hvacModes.contains(displayMode)) return displayMode;
    return candidate;
  }

  String _friendlyCommandError(NasApiError error) {
    if (error.kind == NasApiErrorKind.rateLimited) return error.message;
    if (error.code == 'HA_COMMAND_RESULT_UNKNOWN') {
      return '控制请求结果未知，请先核实设备状态再操作。';
    }
    if (error.code == 'HA_UNSUPPORTED_COMMAND' ||
        error.code == 'unsupported_command') {
      return 'NAS 拒绝了控制请求：设备不支持此命令，未确认成功。';
    }
    switch (error.kind) {
      case NasApiErrorKind.forbidden:
        return 'NAS 拒绝了控制请求：当前账号没有权限。';
      case NasApiErrorKind.unauthorized:
        return 'NAS 登录状态已失效，未执行控制请求。';
      case NasApiErrorKind.network:
      case NasApiErrorKind.timeout:
      case NasApiErrorKind.server:
        return 'Home Assistant 当前不可用，控制请求未确认成功。';
      case NasApiErrorKind.conflict:
        return '设备状态发生冲突，控制请求未确认成功。';
      default:
        return '控制请求失败，设备状态未修改。';
    }
  }

  void _commandFailure(String message) {
    if (!mounted) return;
    state = state.copyWith(commandError: message);
  }

  void _setUnconfigured(String message) {
    if (!mounted) return;
    state = state.copyWith(
      isLoading: false,
      isCommandLoading: false,
      commandDeviceId: null,
      fusion: null,
      haStatus: HaConnectionStatus.unconfigured,
      haAddress: '',
      nasAddress: _nasAddress,
      nasOnline: false,
      integrations: const <NasHaIntegration>[],
      entities: const <NasHaEntity>[],
      entityCatalog: const <NasHaEntity>[],
      catalogError: null,
      permissions: const <NasHaEntityPermission>[],
      entityStates: const <String, NasHaEntityState>{},
      staleEntityIds: const <String>{},
      accessDeniedEntityIds: const <String>{},
      devices: const <SmartDevice>[],
      message: message,
      commandError: null,
    );
    _entitiesByKey.clear();
    _statesByKey.clear();
    _stateFetchDenied.clear();
  }

  void _setOffline(
    String message, {
    required List<NasHaIntegration> integrations,
    required NasHaIntegration integration,
  }) {
    if (!mounted) return;
    state = state.copyWith(
      isLoading: false,
      fusion: null,
      haStatus: HaConnectionStatus.offline,
      haAddress: integration.baseUrl.toString(),
      nasOnline: true,
      integrations: List<NasHaIntegration>.unmodifiable(integrations),
      entities: const <NasHaEntity>[],
      entityCatalog: const <NasHaEntity>[],
      catalogError: null,
      permissions: const <NasHaEntityPermission>[],
      entityStates: const <String, NasHaEntityState>{},
      staleEntityIds: const <String>{},
      accessDeniedEntityIds: const <String>{},
      devices: const <SmartDevice>[],
      message: message,
    );
  }

  void _setFailure(Object error) {
    if (!mounted) return;
    if (error is NasApiError && (error.kind == NasApiErrorKind.forbidden ||
        error.kind == NasApiErrorKind.unauthorized)) {
      _setUnconfigured('NAS 拒绝读取 Home Assistant 数据：当前账号没有权限。');
      return;
    }
    state = state.copyWith(
      isLoading: false,
      fusion: null,
      haStatus: HaConnectionStatus.offline,
      nasOnline: false,
      message: error is NasApiError ? error.message : '读取 Home Assistant 状态失败。',
    );
  }

  Future<void> configureIntegration({
    required String name,
    required Uri baseUrl,
    required String accessToken,
  }) async {
    if (!_repository.isConfigured) {
      _commandFailure('请先配置并连接 NAS，再保存 Home Assistant 集成。');
      return;
    }
    state = state.copyWith(isLoading: true, message: null, commandError: null);
    try {
      final hasCredentials = await _repository.restoreCredentials();
      if (!hasCredentials) {
        _setUnconfigured('尚未登录 NAS，无法保存 Home Assistant 集成。');
        return;
      }
      final current = state.activeIntegration;
      final NasHaIntegration saved;
      if (current == null) {
        saved = await _repository.addIntegration(
          NasHaIntegrationInput(name: name, baseUrl: baseUrl, accessToken: accessToken),
        );
      } else {
        saved = await _repository.updateIntegration(
          current.id,
          NasHaIntegrationUpdate(
            name: name,
            baseUrl: baseUrl,
            accessToken: accessToken,
            enabled: true,
          ),
        );
      }
      if (!mounted) return;
      if (current == null) {
        state = state.copyWith(integrations: [saved], isLoading: false);
        await discoverEntities();
      } else {
        state = state.copyWith(integrations: [
          for (final item in state.integrations) item.id == current.id ? saved : item,
        ]);
        final refreshed = await _refreshChecked();
        if (!mounted) return;
        if (refreshed && state.activeIntegration?.id == saved.id) {
          state = state.copyWith(message: '连接已保存。如有需要，请在“核对 HA 目录”预览并确认变动。');
        } else {
          state = state.copyWith(commandError: '连接已保存，目录刷新失败，请重新核对 HA 目录。');
        }
      }
    } catch (error) {
      if (mounted) {
        state = state.copyWith(commandError: error is NasApiError
            ? error.message : '保存 Home Assistant 配置失败，请重试。');
      }
    } finally {
      if (mounted && state.isLoading) state = state.copyWith(isLoading: false);
    }
  }

  Future<void> setFloorAccess(String userId, bool view) async {
    final id = state.activeIntegration?.id;
    if (!_canManageIntegration || id == null || state.isLoading || state.isCommandLoading) {
      throw StateError('无法修改户型权限');
    }
    assertWritable?.call();
    state = state.copyWith(isLoading: true);
    try {
      await _repository.setFloorAccess(id, userId, view);
      if (mounted) await refresh();
      if (mounted && (state.fusion == null || state.fusion!.readers.contains(userId) != view)) {
        throw StateError('请刷新后核对户型权限。');
      }
    } finally {
      if (mounted) state = state.copyWith(isLoading: false);
    }
  }

  Future<void> changeLayout(String action, List<NasHaEntity> members, String name,
      {double? idle, double? active, bool approved = false, bool exclusive = false}) async {
    if (!_canManageIntegration || state.catalogError != null || state.isLoading || state.isCommandLoading || members.isEmpty) {
      throw StateError('请刷新设备目录后重试。');
    }
    assertWritable?.call();
    final integrationId = members.first.integrationId;
    if (members.any((e) => e.integrationId != integrationId || !state.entityCatalog.contains(e))) {
      throw StateError('设备目录已变化，请重新选择。');
    }
    final publish = action == 'publish' || action == 'publish_batch';
    final apple = publish || action == 'unpublish';
    if (apple && (!approved || !exclusive || state.fusion == null ||
        (publish && !state.fusion!.canPublish(members, batch: action == 'publish_batch')))) {
      throw StateError('请核对发布范围、设备分组和桥接状态。');
    }
    state = state.copyWith(isLoading: true, commandError: null);
    try {
      await _repository.changeLayout(integrationId, action, members, name.trim(), idle: idle, active: active,
          approved: approved, exclusive: exclusive);
      if (mounted) await refresh();
      if (mounted && (state.activeIntegration?.id != integrationId || state.catalogError != null ||
          (apple && state.fusion?.publicationMatches(members, published: publish,
              name: action == 'publish' ? name.trim() : null) != true) ||
          (members.first.revision.startsWith('fusion-') &&
            (state.fusion == null || state.fusion!.revision == members.first.revision)))) {
        throw StateError('请刷新后核对设备组合。');
      }
    } finally {
      if (mounted) state = state.copyWith(isLoading: false);
    }
  }

  Future<NasHaDiscoverResult> previewDiscovery() async {
    if (!_canManageIntegration || state.integrations.isEmpty || state.isLoading || state.isCommandLoading) {
      throw StateError('无法读取当前集成。');
    }
    final id = _selectIntegration(state.integrations).id;
    final plan = await _repository.discover(id, preview: true);
    if (!mounted || state.activeIntegration?.id != id ||
        plan.integrationId != id || !plan.hasValidRevision) {
      throw StateError('发现结果无效。');
    }
    return plan;
  }

  Future<bool> discoverEntities({NasHaDiscoverResult? plan}) async {
    final integration = state.activeIntegration;
    if (!_canManageIntegration || integration == null || state.isLoading ||
        state.isCommandLoading || _discoveryInFlight || _refreshInFlight != null) {
      return false;
    }
    if (plan != null && (plan.integrationId != integration.id ||
        !plan.hasValidRevision)) {
      state = state.copyWith(message: null, commandError: '预览无效，请重新核对 HA 目录。');
      return false;
    }
    _discoveryInFlight = true;
    state = state.copyWith(isLoading: true, message: null, commandError: null);
    try {
      final result = await _repository.discover(integration.id, revision: plan?.revision);
      if (!mounted) return false;
      if (result.integrationId != integration.id || result.revision != null) {
        state = state.copyWith(commandError: '无法确认目录更新结果，请重新核对 HA 目录。');
        return false;
      }
      final refreshed = await _refreshChecked();
      if (!mounted) return false;
      if (!refreshed || state.activeIntegration?.id != integration.id ||
          state.entityCatalog.length != result.entities ||
          state.entityCatalog.any((item) => item.integrationId != integration.id)) {
        state = state.copyWith(commandError: '目录已提交，但刷新失败，请重新刷新后核对。');
        return false;
      }
      state = state.copyWith(message: '目录已同步，共 ${result.entities} 个实体。可在下方选择授权对象并调整设备权限。');
      return true;
    } catch (error) {
      if (mounted) {
        state = state.copyWith(commandError: error is NasApiError
            ? '实体发现失败：${error.message}'
            : '实体发现失败。请检查 HA 连接后点击“核对 HA 目录”重试。');
      }
      return false;
    } finally {
      _discoveryInFlight = false;
      if (mounted) state = state.copyWith(isLoading: false);
    }
  }

  Future<HaGrantReview> previewAssistantGrants(String userId) async {
    if (!mounted || !_canManageIntegration || userId.trim().isEmpty) {
      throw StateError('仅家庭创建者或管理员可查看和分配设备权限。');
    }
    final integrations = await _repository.listIntegrations();
    if (!mounted || integrations.isEmpty) throw StateError('请先配置 Home Assistant 连接。');
    final integration = _selectIntegration(integrations);
    if (integration.status == NasHaIntegrationStatus.disabled) {
      throw StateError('当前 HA 连接已禁用。');
    }
    return _repository.previewGrants(integration.id, userId);
  }

  Future<bool> applyAssistantGrants(
    HaGrantPlan plan, {
    required Future<void> Function() checkPermission,
    required void Function() onSubmitting,
  }) async {
    // Wait for a foreground refresh that may have started while the dialog was open.
    final current = _refreshInFlight;
    if (current != null) await current;
    await checkPermission();
    if (!mounted || !_canManageIntegration || state.isCommandLoading ||
        state.isLoading || _discoveryInFlight ||
        state.activeIntegration?.id != plan.review.integrationId) {
      throw StateError('连接已变化或正在刷新，请重新查询设备权限。');
    }
    assertWritable?.call();
    onSubmitting();
    state = state.copyWith(isCommandLoading: true);
    try {
      await _repository.applyGrants(plan);
    } finally {
      if (mounted) state = state.copyWith(isCommandLoading: false);
    }
    if (!mounted) return false;
    return _refreshChecked();
  }

  /// Commands available for explicit grants; this does not grant execution.
  List<String> grantableCommands(NasHaEntity entity) => entity.isControllable
      ? NasHaCommand.values.where((command) => _supportsCommand(entity, command))
          .map(nasHaCommandValue).toList(growable: false)
      : const [];

  // Form feedback must not change the health or devices of the active home.
  Future<({bool connected, String message})> probeConnection({
    required Uri baseUrl,
    required String accessToken,
  }) async {
    if (!_canManageIntegration) {
      return (connected: false, message: '仅家庭创建者或管理员可测试连接。');
    }
    final saved = state.activeIntegration;
    final token = accessToken.trim();
    final NasHaConnectionProbe probe;
    if (token.isNotEmpty) {
      probe = NasHaConnectionProbe.draft(baseUrl, token);
    } else if (saved != null && saved.baseUrl == baseUrl) {
      probe = NasHaConnectionProbe.saved(saved);
    } else {
      return (connected: false, message: '请为当前地址输入长期访问令牌。');
    }
    try {
      if (!_repository.isConfigured || !await _repository.restoreCredentials() || !mounted) {
        return (connected: false, message: '请先连接并登录 NAS。');
      }
      final result = await _repository.probeConnection(probe);
      if (result.connected) {
        return (connected: true, message: token.isEmpty
            ? '已保存的 HA 连接可用。' : '连接成功，当前输入尚未保存。');
      }
      return (connected: false, message: result.errorCode == 'invalid_credentials'
          ? 'HA 拒绝了访问，请检查令牌和权限。' : 'HA 暂时不可用，请检查地址和服务状态。');
    } on NasApiError catch (error) {
      if (error.kind == NasApiErrorKind.rateLimited) {
        return (connected: false, message: error.message);
      }
      final message = switch (error.code) {
        'HA_UNAVAILABLE' => 'NAS 无法连接 HA，请检查地址和网络。',
        'HA_INVALID_URL' => '请核对 HA 地址，变更地址后需重新输入令牌。',
        'HA_INVALID_TOKEN' => '请检查长期访问令牌。',
        _ => switch (error.kind) {
          NasApiErrorKind.network || NasApiErrorKind.timeout => '无法连接 NAS 或请求超时，请检查网络。',
          NasApiErrorKind.unauthorized || NasApiErrorKind.forbidden => '请检查 NAS 登录状态和家庭管理权限。',
          NasApiErrorKind.notFound => '请确认 NAS 后端已更新，并刷新 HA 配置。',
          _ => '连接测试失败，请稍后重试。',
        },
      };
      return (connected: false, message: message);
    } catch (_) {
      return (connected: false, message: '连接测试失败，请检查地址和令牌。');
    }
  }

  Future<bool> updateDevicePermissions(List<NasHaEntityPermission> permissions) async {
    if (!_canManageIntegration || state.isLoading || state.isCommandLoading || permissions.isEmpty) {
      return false;
    }
    try {
      assertWritable?.call();
    } on StateError catch (error) {
      state = state.copyWith(message: null, commandError: error.message.toString());
      return false;
    }
    state = state.copyWith(isCommandLoading: true, message: null, commandError: null);
    try {
      await _repository.updateDevicePermissions(permissions);
    } catch (error) {
      if (mounted) {
        state = state.copyWith(commandError: error is NasApiError
            ? error.message : '无法确认设备授权是否保存，请刷新核对。');
      }
      return false;
    } finally {
      if (mounted) state = state.copyWith(isCommandLoading: false);
    }
    if (!mounted) return false;
    // Verify the permission reload independently of live device readings.
    final previousPermissions = state.permissions;
    await _refreshChecked();
    if (mounted && identical(previousPermissions, state.permissions)) {
      state = state.copyWith(commandError: '权限已保存，但刷新失败，请刷新后核对。');
    }
    return mounted;
  }

  Future<void> confirmConsumableLog(String id) => _resolveConsumableLog(
        id,
        NasHaSuggestionDecision.confirm,
      );

  Future<void> ignoreConsumableLog(String id) => _resolveConsumableLog(
        id,
        NasHaSuggestionDecision.ignore,
      );

  Future<void> _resolveConsumableLog(
    String id,
    NasHaSuggestionDecision decision,
  ) async {
    if (state.linkageActionId != null || id.trim().isEmpty) return;
    state = state.copyWith(
      linkageActionId: id,
      message: null,
      commandError: null,
      linkageError: null,
    );
    try {
      final resolved = await _repository.resolveLinkageSuggestion(
        suggestionId: id,
        decision: decision,
      );
      _linkageSuggestions = _linkageSuggestions
          .map((item) => item.id == resolved.id ? resolved : item)
          .toList(growable: false);
      if (!mounted) return;
      state = state.copyWith(
        logs: _mapLinkageLogs(_linkageSuggestions),
        linkageActionId: null,
        message: decision == NasHaSuggestionDecision.confirm
            ? '已由 NAS 服务端完成耗材确认与库存处理。'
            : '已由 NAS 服务端忽略该耗材建议。',
        commandError: null,
      );
    } catch (error) {
      if (!mounted) return;
      state = state.copyWith(
        linkageActionId: null,
        commandError: error is NasApiError ? error.message : '耗材联动操作失败，库存未在本地修改。',
      );
    }
  }

  void setHaConnectionStatus(HaConnectionStatus status) {
    if (status == HaConnectionStatus.online) return;
    state = state.copyWith(haStatus: status);
  }
}
