import '../../domain/models/ha_grant_review.dart';
import '../../domain/models/fusion_home.dart';
import '../../domain/models/nas_homeassistant_models.dart';
import 'nas_api_client.dart';

class NasHomeAssistantApi {
  NasHomeAssistantApi(this._client, {bool Function()? isSessionCurrent})
      : _isSessionCurrent = isSessionCurrent;

  final NasApiClient _client;
  final bool Function()? _isSessionCurrent;

  Future<Map<String, dynamic>> _requestJson({
    required String method,
    required String path,
    Map<String, dynamic>? body,
    Map<String, String>? queryParameters,
    bool expectBody = true,
  }) => _client.requestJson(
    method: method,
    path: path,
    body: body,
    queryParameters: queryParameters,
    expectBody: expectBody,
    isSessionCurrent: _isSessionCurrent,
  );

  Future<List<NasHaIntegration>> listIntegrations() async {
    final json = await _requestJson(
      method: 'GET',
      path: '/home-assistant/integrations',
    );
    return _parseList(json['integrations'], NasHaIntegration.fromJson);
  }

  Future<NasHaIntegration> addIntegration(NasHaIntegrationInput input) async {
    final json = await _requestJson(
      method: 'POST',
      path: '/home-assistant/integrations',
      body: input.toJson(),
    );
    return NasHaIntegration.fromJson(json);
  }

  Future<NasHaIntegration> updateIntegration(
    String integrationId,
    NasHaIntegrationUpdate update,
  ) async {
    final json = await _requestJson(
      method: 'PATCH',
      path: '/home-assistant/integrations/${_pathSegment(integrationId)}',
      body: update.toJson(),
    );
    return NasHaIntegration.fromJson(json);
  }

  Future<void> deleteIntegration(String integrationId) async {
    await _requestJson(
      method: 'DELETE',
      path: '/home-assistant/integrations/${_pathSegment(integrationId)}',
      expectBody: false,
    );
  }

  Future<NasHaConnectionTestResult> probeConnection(NasHaConnectionProbe probe) async {
    final json = await _requestJson(
      method: 'POST',
      path: '/home-assistant/connection-test',
      body: probe.toJson(),
    );
    return NasHaConnectionTestResult.fromJson(json);
  }

  Future<NasHaConnectionTestResult> testIntegration(String integrationId) async {
    final json = await _requestJson(
      method: 'POST',
      path: '/home-assistant/integrations/${_pathSegment(integrationId)}/test',
    );
    return NasHaConnectionTestResult.fromJson(json);
  }

  Future<NasHaDiscoverResult> discover(String integrationId, {bool preview = false, String? revision}) async {
    if (revision != null && (preview || revision.isEmpty || revision.trim() != revision)) {
      throw ArgumentError('发现预览和有效的确认版本只能选择一项。');
    }
    final json = await _requestJson(
      method: 'POST',
      path: '/home-assistant/integrations/${_pathSegment(integrationId)}/discover',
      queryParameters: preview ? {'preview': 'true'} : revision == null ? null : {'revision': revision},
    );
    return NasHaDiscoverResult.fromJson(json);
  }

  Future<FusionHome> fusion(String id) async => FusionHome.fromJson(id, await _requestJson(
    method: 'GET', path: '/home-assistant/integrations/${_pathSegment(id)}/fusion',
  ));

  Future<void> setFloorAccess(String id, String userId, bool view) async {
    await _requestJson(method: 'PUT', expectBody: false,
      path: '/home-assistant/integrations/${_pathSegment(id)}/floor-access',
      body: {'user_id': userId, 'view': view});
  }

  Future<void> changeLayout(String integrationId, String action,
      List<NasHaEntity> members, String name, {double? idle, double? active, bool approved = false, bool exclusive = false}) async {
    await _requestJson(
      method: 'PUT',
      path: '/home-assistant/integrations/${_pathSegment(integrationId)}/layout',
      expectBody: false,
      body: {
        'action': action,
        if (const {'publish', 'publish_batch', 'unpublish'}.contains(action))
          ...{'approved': approved, 'exclusive': exclusive},
        if (idle != null) 'idle_w': idle,
        if (active != null) 'active_w': active,
        'name': name,
        'members': [
          for (final member in members) {'id': member.id, 'revision': member.revision},
        ],
      },
    );
  }

  Future<List<NasHaEntity>> listEntityCatalog(String integrationId) async {
    final json = await _requestJson(
      method: 'GET',
      path: '/home-assistant/integrations/${_pathSegment(integrationId)}/catalog',
    );
    return _parseList(json['entities'], NasHaEntity.fromJson);
  }

  Future<List<NasHaEntity>> listEntities({
    String? integrationId,
    bool controllableOnly = false,
  }) async {
    final query = <String, String>{
      if (integrationId != null) 'integration_id': integrationId,
      'controllable_only': '$controllableOnly',
    };
    final json = await _requestJson(
      method: 'GET',
      path: '/home-assistant/entities',
      queryParameters: query,
    );
    return _parseList(json['entities'], NasHaEntity.fromJson);
  }

  Future<NasHaEntityState> fetchEntityState({
    required String integrationId,
    required String entityId,
  }) async {
    final json = await _requestJson(
      method: 'GET',
      path: '/home-assistant/entities/${_pathSegment(entityId)}/state',
      queryParameters: {'integration_id': integrationId},
    );
    return NasHaEntityState.fromJson(json);
  }

  Future<NasHaCommandResult> sendCommand({
    required String integrationId,
    required String entityId,
    required NasHaCommand command,
    required String requestId,
    String? expectedEntityId,
    NasHaCommandParameters? parameters,
  }) async {
    final json = await _requestJson(
      method: 'POST',
      path: '/home-assistant/entities/${_pathSegment(entityId)}/commands',
      queryParameters: {'integration_id': integrationId},
      body: {
        if (expectedEntityId != null) 'expected_entity_id': expectedEntityId,
        'command': nasHaCommandValue(command),
        if (parameters != null) 'parameters': parameters.toJson(),
        'request_id': requestId,
      },
    );
    return NasHaCommandResult.fromJson(json);
  }



  Future<List<NasHaConsumableGroup>> listConsumableGroups() async {
    final json = await _requestJson(
      method: 'GET',
      path: '/home-assistant/consumable-groups',
    );
    return _parseEnvelopeList(json, 'groups', NasHaConsumableGroup.fromJson);
  }

  Future<NasHaConsumableGroup> saveConsumableGroup(
    NasHaConsumableGroup group,
  ) async {
    final json = await _requestJson(
      method: group.id.isEmpty ? 'POST' : 'PUT',
      path: group.id.isEmpty
          ? '/home-assistant/consumable-groups'
          : '/home-assistant/consumable-groups/${_pathSegment(group.id)}',
      body: group.toJson(),
    );
    return NasHaConsumableGroup.fromJson(json['group'] ?? json);
  }

  Future<List<NasHaConsumableRecipe>> listConsumableRecipes() async {
    final json = await _requestJson(
      method: 'GET',
      path: '/home-assistant/consumable-recipes',
    );
    return _parseEnvelopeList(json, 'recipes', NasHaConsumableRecipe.fromJson);
  }

  Future<NasHaConsumableRecipe> saveConsumableRecipe(
    NasHaConsumableRecipe recipe,
  ) async {
    final json = await _requestJson(
      method: recipe.id.isEmpty ? 'POST' : 'PUT',
      path: recipe.id.isEmpty
          ? '/home-assistant/consumable-recipes'
          : '/home-assistant/consumable-recipes/${_pathSegment(recipe.id)}',
      body: recipe.toJson(),
    );
    return NasHaConsumableRecipe.fromJson(json['recipe'] ?? json);
  }

  Future<List<NasHaLinkageRule>> listLinkageRules() async {
    final json = await _requestJson(
      method: 'GET',
      path: '/home-assistant/linkage-rules',
    );
    return _parseEnvelopeList(json, 'rules', NasHaLinkageRule.fromJson);
  }

  Future<NasHaLinkageRule> saveLinkageRule(NasHaLinkageRule rule) async {
    final json = await _requestJson(
      method: rule.id.isEmpty ? 'POST' : 'PUT',
      path: rule.id.isEmpty
          ? '/home-assistant/linkage-rules'
          : '/home-assistant/linkage-rules/${_pathSegment(rule.id)}',
      body: rule.toJson(),
    );
    return NasHaLinkageRule.fromJson(json['rule'] ?? json);
  }

  Future<List<NasHaLinkageSuggestion>> listLinkageSuggestions({
    NasHaLinkageSuggestionStatus? status,
  }) async {
    final json = await _requestJson(
      method: 'GET',
      path: '/home-assistant/linkage-suggestions',
      queryParameters: {
        if (status != null) 'status': _linkageSuggestionStatusValue(status),
      },
    );
    return _parseEnvelopeList(
      json,
      'suggestions',
      NasHaLinkageSuggestion.fromJson,
    );
  }

  Future<NasHaLinkageSuggestion> resolveLinkageSuggestion({
    required String suggestionId,
    required NasHaSuggestionDecision decision,
  }) async {
    final json = await _requestJson(
      method: 'POST',
      path: '/home-assistant/linkage-suggestions/${_pathSegment(suggestionId)}/resolve',
      body: {'decision': nasHaSuggestionDecisionValue(decision)},
    );
    return NasHaLinkageSuggestion.fromJson(json['suggestion'] ?? json);
  }

  Future<HaGrantReview> previewGrants(String integrationId, String userId) async {
    final json = await _requestJson(
      method: 'POST',
      path: '/home-assistant/permission-grants',
      body: {'operation': 'preview', 'integration_id': integrationId, 'user_id': userId},
    );
    return HaGrantReview.fromJson(integrationId, userId, json);
  }

  Future<void> applyGrants(HaGrantPlan plan) async {
    final json = await _requestJson(
      method: 'POST',
      path: '/home-assistant/permission-grants',
      body: plan.toJson(),
    );
    if (json['applied'] != plan.changes.length) {
      throw const FormatException('授权结果未确认。');
    }
  }

  Future<List<NasHaEntityPermission>> listPermissions() async {
    final json = await _requestJson(
      method: 'GET',
      path: '/home-assistant/permissions',
    );
    return _parseList(json['permissions'], NasHaEntityPermission.fromJson);
  }

  Future<void> updateDevicePermissions(List<NasHaEntityPermission> permissions) async {
    await _requestJson(
      method: 'POST',
      path: '/home-assistant/permissions',
      body: {'permissions': permissions.map((permission) => permission.toJson()).toList()},
      expectBody: false,
    );
  }

  Future<NasHaEntityPermission> updatePermission(
    NasHaEntityPermission permission,
  ) async {
    final json = await _requestJson(
      method: 'PUT',
      path: '/home-assistant/permissions',
      body: permission.toJson(),
    );
    return NasHaEntityPermission.fromJson(json);
  }
}

List<T> _parseList<T>(Object? value, T Function(Object?) parser) {
  if (value is! List) throw const FormatException('Expected a JSON array');
  return List<T>.unmodifiable(value.map(parser));
}

List<T> _parseEnvelopeList<T>(
  Map<String, dynamic> json,
  String key,
  T Function(Object?) parser,
) {
  final nested = json['data'];
  final value = json[key] ?? (nested is Map ? nested[key] : null);
  return _parseList(value, parser);
}

String _linkageSuggestionStatusValue(NasHaLinkageSuggestionStatus value) {
  switch (value) {
    case NasHaLinkageSuggestionStatus.pending:
      return 'pending';
    case NasHaLinkageSuggestionStatus.deducted:
      return 'deducted';
    case NasHaLinkageSuggestionStatus.ignored:
      return 'ignored';
    case NasHaLinkageSuggestionStatus.insufficientStock:
      return 'insufficient_stock';
    case NasHaLinkageSuggestionStatus.unknown:
      return 'unknown';
  }
}

String _pathSegment(String value) => Uri.encodeComponent(value);
