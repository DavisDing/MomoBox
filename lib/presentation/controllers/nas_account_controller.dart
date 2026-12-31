import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:uuid/uuid.dart';

import '../../application/nas_auth_service.dart';
import '../../application/nas_connection_service.dart';
import '../../application/nas_family_service.dart';
import '../../data/nas/nas_api_client.dart';
import '../../data/nas/nas_sync_api.dart';
import '../../data/nas/nas_api_error.dart';
import '../../data/nas/nas_family_device_api.dart';
import '../../data/repositories/nas_smart_home_repository.dart';
import '../../data/repositories/sync_workspace_repository.dart';
import '../../domain/inventory/calendar_date.dart';
import '../../domain/models/nas_family_device_models.dart';
import '../../domain/models/nas_models.dart';
import '../../application/settings_service.dart';
import '../../services/nas_credentials_service.dart';

const nasDeviceIdKey = 'nas_device_id';

enum NasAccountStatus {
  unconfigured,
  restoring,
  signedOut,
  signingIn,
  signingOut,
  authenticated,
  error,
}

enum NasFamilyStatus {
  idle,
  loading,
  available,
  missing,
  inviteRequired,
  joinPending,
  joinRejected,
  error,
}

enum NasDeviceStatus {
  idle,
  loading,
  ready,
  needsRegistration,
  error,
}

class NasFamilyState {
  const NasFamilyState({
    this.status = NasFamilyStatus.idle,
    this.current,
    this.members = const <NasFamilyMemberDto>[],
    this.joinRequest,
    this.joinRequests = const <NasJoinRequestDto>[],
    this.managementBusy = false,
    this.managementErrorMessage,
    this.errorMessage,
    this.membersErrorMessage,
  });

  final NasFamilyStatus status;
  final NasFamilyResponseDto? current;
  final List<NasFamilyMemberDto> members;
  final NasJoinRequestDto? joinRequest;
  final List<NasJoinRequestDto> joinRequests;
  final bool managementBusy;
  final String? managementErrorMessage;
  final String? errorMessage;
  final String? membersErrorMessage;

  bool get hasFamily => current != null && status == NasFamilyStatus.available;
  bool get awaitingMembership =>
      status == NasFamilyStatus.joinPending || status == NasFamilyStatus.joinRejected;
  String? get familyId => current?.family.id;
  bool get isOwner => hasFamily && current!.membership.role == 'owner';
  bool get canManage => isOwner || (hasFamily && current!.membership.role == 'admin');

  NasFamilyState copyWith({
    NasFamilyStatus? status,
    NasFamilyResponseDto? current,
    bool clearCurrent = false,
    List<NasFamilyMemberDto>? members,
    List<NasJoinRequestDto>? joinRequests,
    bool? managementBusy,
    String? managementErrorMessage,
    bool clearManagementError = false,
    String? errorMessage,
    bool clearError = false,
    String? membersErrorMessage,
    bool clearMembersError = false,
  }) {
    return NasFamilyState(
      status: status ?? this.status,
      current: clearCurrent ? null : current ?? this.current,
      members: members ?? this.members,
      joinRequest: joinRequest,
      joinRequests: joinRequests ?? this.joinRequests,
      managementBusy: managementBusy ?? this.managementBusy,
      managementErrorMessage: clearManagementError
          ? null
          : managementErrorMessage ?? this.managementErrorMessage,
      errorMessage: clearError ? null : errorMessage ?? this.errorMessage,
      membersErrorMessage: clearMembersError
          ? null
          : membersErrorMessage ?? this.membersErrorMessage,
    );
  }
}

class NasDeviceState {
  const NasDeviceState({
    this.status = NasDeviceStatus.idle,
    this.devices = const <NasDeviceDto>[],
    this.currentDeviceId,
    this.errorMessage,
  });

  final NasDeviceStatus status;
  final List<NasDeviceDto> devices;
  final String? currentDeviceId;
  final String? errorMessage;

  NasDeviceDto? get currentDevice {
    final id = currentDeviceId;
    if (id == null) return null;
    for (final device in devices) {
      if (device.id == id) return device;
    }
    return null;
  }

  NasDeviceState copyWith({
    NasDeviceStatus? status,
    List<NasDeviceDto>? devices,
    String? currentDeviceId,
    bool clearCurrentDevice = false,
    String? errorMessage,
    bool clearError = false,
  }) {
    return NasDeviceState(
      status: status ?? this.status,
      devices: devices ?? this.devices,
      currentDeviceId: clearCurrentDevice
          ? null
          : currentDeviceId ?? this.currentDeviceId,
      errorMessage: clearError ? null : errorMessage ?? this.errorMessage,
    );
  }
}

class NasAccountState {
  const NasAccountState({
    required this.status,
    required this.auth,
    this.family = const NasFamilyState(),
    this.devices = const NasDeviceState(),
    this.errorMessage,
  });

  const NasAccountState.initial()
      : status = NasAccountStatus.unconfigured,
        auth = const NasAuthSnapshot.signedOut(),
        family = const NasFamilyState(),
        devices = const NasDeviceState(),
        errorMessage = null;

  final NasAccountStatus status;
  final NasAuthSnapshot auth;
  final NasFamilyState family;
  final NasDeviceState devices;
  final String? errorMessage;

  bool get isLoading => status == NasAccountStatus.restoring ||
      status == NasAccountStatus.signingIn ||
      status == NasAccountStatus.signingOut ||
      family.status == NasFamilyStatus.loading ||
      devices.status == NasDeviceStatus.loading;

  bool get isAuthenticated => auth.isAuthenticated;

  bool get hasBoundDevice {
    final device = devices.currentDevice;
    return devices.status == NasDeviceStatus.ready &&
        device != null &&
        device.revokedAt == null;
  }

  NasAccountState copyWith({
    NasAccountStatus? status,
    NasAuthSnapshot? auth,
    NasFamilyState? family,
    NasDeviceState? devices,
    String? errorMessage,
    bool clearError = false,
  }) {
    return NasAccountState(
      status: status ?? this.status,
      auth: auth ?? this.auth,
      family: family ?? this.family,
      devices: devices ?? this.devices,
      errorMessage: clearError ? null : errorMessage ?? this.errorMessage,
    );
  }
}

/// Coordinates the NAS session, current family and this device's membership.
///
/// This is deliberately a presentation-facing state layer around the existing
/// application/data services. It does not perform synchronization or expose
/// Home Assistant state. A missing family is represented as a normal state so
/// the UI can offer create/join actions without treating it as a network error.
class NasAccountController extends StateNotifier<NasAccountState> {
  NasAccountController({
    required SettingsService settings,
    required NasConnectionService connection,
    required NasCredentialsService credentials,
    NasApiClient Function(String)? apiClientFactory,
  })  : _settings = settings,
        _connection = connection,
        _credentials = credentials,
        _apiClientFactory = apiClientFactory ?? ((url) => NasApiClient(url)),
        super(const NasAccountState.initial());

  final SettingsService _settings;
  final NasConnectionService _connection;
  final NasCredentialsService _credentials;
  final NasApiClient Function(String) _apiClientFactory;

  NasApiClient? _apiClient;
  NasAuthService? _authService;
  NasFamilyService? _familyService;
  String? _configuredServerUrl;
  int _sessionRevision = 0;
  bool _needsFamilyRefresh = false;

  String? get serverIdentity => state.isAuthenticated ? _apiClient?.serverIdentity : null;
  NasAccountState get snapshot => state;

  bool _isCurrentSession(int revision) => mounted && revision == _sessionRevision;

  // Every explicit restore rereads the endpoint. Reusing an old in-flight
  // restore could hide a server URL change; revisions discard stale results.
  Future<void> restore() => _restoreInternal();

  Future<void> _restoreInternal() async {
    // A foreground reconnect must not invalidate an in-flight revocation.
    if (state.status == NasAccountStatus.signingOut) return;
    final revision = ++_sessionRevision;
    _authService?.cancelPending();
    state = state.copyWith(
      status: NasAccountStatus.restoring,
      auth: const NasAuthSnapshot(status: NasAuthStatus.restoring),
      family: const NasFamilyState(),
      devices: const NasDeviceState(),
      clearError: true,
    );

    try {
      final connectionState = await _connection.loadState();
      if (!_isCurrentSession(revision)) return;
      final serverUrl = connectionState.serverUrl.trim();
      if (serverUrl.isEmpty) {
        _clearRuntime();
        if (mounted) {
          state = const NasAccountState.initial();
        }
        return;
      }

      _configure(serverUrl);
      final tokenRevision = _authService!.tokenRevision;
      final auth = await _authService!.restore();
      if (!_isCurrentSession(revision)) return;
      // Approval may have happened while this installation was closed.
      // A still-valid saved token can lack the newly assigned family scope.
      _needsFamilyRefresh = tokenRevision == _authService!.tokenRevision;
      if (!auth.isAuthenticated) {
        state = state.copyWith(
          status: _accountStatusFor(auth),
          auth: auth,
          family: const NasFamilyState(),
          devices: const NasDeviceState(),
          errorMessage: auth.error?.message,
          clearError: auth.error == null,
        );
        return;
      }

      state = state.copyWith(
        status: NasAccountStatus.authenticated,
        auth: auth,
        clearError: true,
      );
      await refreshFamilyAndDevices();
    } catch (error) {
      if (_isCurrentSession(revision)) await _handleFailure(error);
    }
  }

  Future<void> login(NasLoginRequest request) async {
    await _runAuthOperation(() => _authService!.login(request));
  }

  Future<void> register(NasRegisterRequest request) async {
    await _runAuthOperation(() => _authService!.register(request));
  }

  /// Shares the auth-owned transport without giving the feature ownership of
  /// credentials, refresh rotation or the account client's lifetime.
  NasSmartHomeRepository createHomeAssistantRepository() {
    final client = _apiClient;
    final auth = _authService;
    final revision = _sessionRevision;
    final family = state.family.current;
    final deviceId = state.devices.currentDeviceId;
    return NasSmartHomeRepository.withSession(
      client,
      isSessionCurrent: () => _isCurrentSession(revision) &&
          state.isAuthenticated && auth?.isAuthenticated == true &&
          client?.hasAccessToken == true &&
          state.family.hasFamily && state.hasBoundDevice &&
          state.devices.currentDeviceId == deviceId &&
          identical(state.family.current, family),
    );
  }

  /// Creates a sync transport sharing this controller's authenticated NAS
  /// session. The returned client owns its HTTP connection and must be closed
  /// by the caller. It is null until the server, login and session are ready.
  NasSyncApi? createSyncApi({bool Function()? isWorkspaceCurrent}) {
    final baseUrl = _configuredServerUrl;
    final authService = _authService;
    final apiClient = _apiClient;
    final revision = _sessionRevision;
    bool current() => _isCurrentSession(revision) && !state.family.awaitingMembership &&
        (isWorkspaceCurrent?.call() ?? true);
    if (baseUrl == null || authService == null || !state.isAuthenticated ||
        state.family.awaitingMembership) {
      return null;
    }
    final api = NasSyncApi(
      baseUrl,
      accessTokenProvider: () => current() ? apiClient?.accessToken : null,
      isSessionCurrent: current,
    );
    api.setRefreshHandler(() async {
      if (!current()) return null;
      final refreshed = await authService.refresh();
      if (!current()) return null;
      if (!refreshed.isAuthenticated) {
        if (mounted) {
          _setSignedOut(refreshed.error?.message);
        }
        return null;
      }
      if (mounted) {
        state = state.copyWith(
          status: NasAccountStatus.authenticated,
          auth: refreshed,
          clearError: true,
        );
      }
      return apiClient?.accessToken;
    });
    return api;
  }

  Future<void> refreshSession() async {
    if (state.isLoading || state.family.managementBusy) return;
    if (state.family.awaitingMembership) return refreshJoinStatus();
    final authService = _authService;
    if (authService == null) {
      await restore();
      return;
    }
    final revision = _sessionRevision;
    try {
      final auth = await authService.refresh();
      if (!_isCurrentSession(revision)) return;
      if (!auth.isAuthenticated) {
        _setSignedOut(auth.error?.message);
        return;
      }
      _needsFamilyRefresh = false;
      state = state.copyWith(
        status: NasAccountStatus.authenticated,
        auth: auth,
        clearError: true,
      );
      await refreshFamilyAndDevices();
    } catch (error) {
      if (_isCurrentSession(revision)) await _handleFailure(error);
    }
  }

  Future<void> logout({bool allDevices = false}) async {
    if (state.status == NasAccountStatus.signingOut) return;
    final revision = ++_sessionRevision;
    final authService = _authService;
    state = state.copyWith(
      status: NasAccountStatus.signingOut,
      auth: const NasAuthSnapshot(status: NasAuthStatus.signingOut),
      clearError: true,
    );
    if (authService == null) {
      _setSignedOut();
      return;
    }

    try {
      await authService.logout(allDevices: allDevices);
      if (_isCurrentSession(revision)) _setSignedOut();
    } catch (error) {
      if (!_isCurrentSession(revision)) return;
      if (error is NasCredentialsException) {
        _setSignedOut('无法确认本机凭据已清除，请检查安全存储并重新登录后退出所有设备。');
        return;
      }
      final scope = allDevices ? '所有设备' : '本次登录';
      final delay = error is NasApiError && error.kind == NasApiErrorKind.rateLimited
          ? error.message : '';
      _setSignedOut('本机已退出，未能确认 NAS 已注销$scope。$delay请联网后重新登录并选择“退出所有设备”。');
    }
  }

  Future<void> refreshFamilyAndDevices() async {
    final familyService = _familyService;
    if (!state.isAuthenticated || familyService == null ||
        state.family.status == NasFamilyStatus.loading || state.family.managementBusy) {
      return;
    }
    if (state.family.awaitingMembership) return refreshJoinStatus();

    final revision = _sessionRevision;
    state = state.copyWith(
      family: state.family.copyWith(
        status: NasFamilyStatus.loading,
        clearError: true,
        clearMembersError: true,
      ),
      devices: const NasDeviceState(status: NasDeviceStatus.idle),
      clearError: true,
    );

    try {
      final tokenRevision = _authService!.tokenRevision;
      final NasFamilyResponseDto family;
      try {
        family = await familyService.currentFamily();
      } on NasApiError catch (error) {
        if (!_isCurrentSession(revision)) return;
        if (error.reason != NasApiErrorReason.currentFamilyMissing) rethrow;
        await _loadMissingFamily(familyService, revision);
        return;
      }
      if (!_isCurrentSession(revision)) return;
      if (_needsFamilyRefresh &&
          !await _refreshFamilyToken(revision, tokenRevision: tokenRevision)) {
        return;
      }
      await _publishFamily(family, familyService, revision);
    } on NasApiError catch (error) {
      if (!_isCurrentSession(revision)) return;
      if (error.isUnauthorized) {
        await _expireSession(error.message);
        return;
      }
      final message = _familyConnectionMessage(error);
      state = state.copyWith(
        family: NasFamilyState(
          status: NasFamilyStatus.error,
          errorMessage: message,
        ),
        devices: const NasDeviceState(),
        errorMessage: message,
      );
    } catch (error) {
      if (_isCurrentSession(revision)) await _handleFailure(error);
    }
  }

  Future<void> _loadMissingFamily(NasFamilyService service, int revision) async {
    _needsFamilyRefresh = true;
    // Losing membership invalidates offline access for this account only.
    // Business data, binding, cursors and outbox remain intact.
    final complete = await _settings.getValue('nas_setup_complete');
    if (!_isCurrentSession(revision)) return;
    if (complete != null && complete.isNotEmpty) {
      final owner = SyncWorkspaceIdentity.decode(complete);
      if (owner.endpoint == serverIdentity && owner.userId == state.auth.user?.id) {
        await _settings.setValue('nas_setup_complete', '');
      }
    }
    if (!_isCurrentSession(revision)) return;
    final tokenRevision = _authService!.tokenRevision;
    final request = await service.myJoinRequest();
    if (!_isCurrentSession(revision)) return;
    await _applyJoinStatus(service, request, revision, tokenRevision);
  }

  Future<bool> _refreshFamilyToken(int revision, {int? tokenRevision}) async {
    final userId = state.auth.user?.id;
    final service = _authService!;
    final auth = tokenRevision != null && tokenRevision != service.tokenRevision
        ? service.snapshot
        : await service.refresh();
    if (!_isCurrentSession(revision)) return false;
    if (!auth.isAuthenticated || userId == null || auth.user?.id != userId) {
      await _expireSession('无法确认家庭身份，请重新登录 NAS。');
      return false;
    }
    _needsFamilyRefresh = false;
    state = state.copyWith(auth: auth);
    return true;
  }

  void _checkMembership(NasFamilyResponseDto family) {
    final membership = family.membership;
    if (family.family.id != membership.familyId ||
        !const {'owner', 'admin', 'member'}.contains(membership.role) ||
        membership.userId == null || membership.userId != state.auth.user?.id) {
      throw NasApiError.invalidResponse();
    }
  }

  Future<void> _publishFamily(
    NasFamilyResponseDto family,
    NasFamilyService service,
    int revision,
  ) async {
    if (!_isCurrentSession(revision)) return;
    _checkMembership(family);
    state = state.copyWith(
      family: NasFamilyState(status: NasFamilyStatus.available, current: family),
      devices: const NasDeviceState(status: NasDeviceStatus.loading),
      clearError: true,
    );
    await _persistFamilyTimeZone(family, revision);
    bool current() => _isCurrentSession(revision) && state.family.hasFamily &&
        state.family.familyId == family.family.id;
    if (!current()) return;
    await _loadMembers(service);
    if (!current()) return;
    await _loadDevices(service);
  }

  Future<void> _loadMembers(NasFamilyService familyService) async {
    final revision = _sessionRevision;
    final family = state.family;
    bool current() => _isCurrentSession(revision) && state.isAuthenticated &&
        identical(state.family, family);
    try {
      final members = await familyService.listMembers();
      if (!current()) return;
      state = state.copyWith(
        family: state.family.copyWith(
          members: members,
          clearMembersError: true,
        ),
      );
    } catch (error) {
      if (!current()) return;
      state = state.copyWith(
        family: state.family.copyWith(membersErrorMessage: _messageFor(error)),
      );
      if (error is NasApiError && error.isUnauthorized) {
        await _expireSession(error.message);
      }
    }
  }

  Future<void> _loadDevices(NasFamilyService familyService) async {
    final revision = _sessionRevision;
    if (!_isCurrentSession(revision)) return;
    state = state.copyWith(
      devices: state.devices.copyWith(
        status: NasDeviceStatus.loading,
        clearError: true,
      ),
    );
    try {
      final devices = await familyService.listDevices();
      if (!_isCurrentSession(revision) || !state.family.hasFamily) return;
      final currentDeviceId = await _readDeviceId();
      if (!_isCurrentSession(revision) || !state.isAuthenticated) return;
      if (devices.any((device) => device.id == currentDeviceId && device.revokedAt != null)) {
        state = state.copyWith(devices: NasDeviceState(
          status: NasDeviceStatus.error,
          devices: List<NasDeviceDto>.unmodifiable(devices),
          errorMessage: '此设备已被撤销，自动连接已暂停；请联系家庭创建者核实。',
        ));
        return;
      }
      final matched = _currentDeviceId(devices, currentDeviceId);
      if (matched != null && !await _authorizeSyncDevice(matched, revision)) return;
      if (!_isCurrentSession(revision)) return;
      if (matched != null && matched != currentDeviceId) {
        await _storeDeviceId(matched, revision);
        if (!_isCurrentSession(revision)) return;
      }
      state = state.copyWith(
        devices: NasDeviceState(
          status: matched == null
              ? NasDeviceStatus.needsRegistration
              : NasDeviceStatus.ready,
          devices: List<NasDeviceDto>.unmodifiable(devices),
          currentDeviceId: matched,
        ),
      );
    } catch (error) {
      if (!_isCurrentSession(revision)) return;
      state = state.copyWith(
        devices: NasDeviceState(
          status: NasDeviceStatus.error,
          devices: state.devices.devices,
          currentDeviceId: state.devices.currentDeviceId,
          errorMessage: _messageFor(error),
        ),
      );
      if (error is NasApiError && error.isUnauthorized) {
        await _expireSession(error.message);
      }
    }
  }

  Future<void> createFamily(String name) async {
    if (state.family.status != NasFamilyStatus.missing || state.family.managementBusy) return;
    final familyService = _familyService;
    if (familyService == null) {
      _setFamilyError('请先配置并登录 NAS。');
      return;
    }
    final normalized = name.trim();
    if (normalized.isEmpty) {
      _setFamilyError('家庭名称不能为空。');
      return;
    }
    await _changeFamily(() => familyService.createFamily(normalized));
  }

  Future<void> initializeFamily() async {
    final service = _familyService;
    if (service == null ||
        !state.isAuthenticated ||
        state.family.managementBusy ||
        state.family.status != NasFamilyStatus.missing) {
      return;
    }
    await _changeFamily(service.initializeFamily, initializing: true);
  }

  Future<void> joinFamily(String code) async {
    final normalized = code.trim();
    if (state.family.hasFamily || state.family.status == NasFamilyStatus.joinPending) return;
    if (normalized.isEmpty) {
      state = state.copyWith(family: state.family.copyWith(errorMessage: '邀请码不能为空。'));
      return;
    }
    await _requestJoinStatus(code: normalized);
  }

  Future<void> refreshJoinStatus() => _requestJoinStatus();

  Future<void> _requestJoinStatus({String? code}) async {
    final service = _familyService;
    final previous = state.family;
    if (service == null || !state.isAuthenticated || state.isLoading ||
        previous.hasFamily || previous.managementBusy) {
      return;
    }
    final revision = _sessionRevision;
    state = state.copyWith(
      family: previous.copyWith(managementBusy: true, clearError: true),
      devices: const NasDeviceState(),
      clearError: true,
    );
    try {
      final tokenRevision = _authService!.tokenRevision;
      final request = code == null
          ? await service.myJoinRequest()
          : await service.joinFamily(code);
      if (!_isCurrentSession(revision)) return;
      await _applyJoinStatus(service, request, revision, tokenRevision);
    } catch (error) {
      if (!_isCurrentSession(revision)) return;
      if (error is NasApiError && error.isUnauthorized) {
        await _expireSession(error.message);
        return;
      }
      final message = _messageFor(error);
      state = state.copyWith(
        family: previous.copyWith(errorMessage: message),
        errorMessage: message,
      );
    }
  }

  Future<void> _applyJoinStatus(
    NasFamilyService service,
    NasJoinRequestDto? request,
    int revision,
    int tokenRevision,
  ) async {
    if (request != null && request.applicant.id != state.auth.user?.id) {
      throw NasApiError.invalidResponse();
    }
    if (request != null && request.status == 'approved') {
      if (!await _refreshFamilyToken(revision, tokenRevision: tokenRevision)) return;
      final family = await service.currentFamily();
      if (!_isCurrentSession(revision)) return;
      if (family.family.id != request.familyId) throw NasApiError.invalidResponse();
      await _publishFamily(family, service, revision);
      return;
    }
    state = state.copyWith(
      family: NasFamilyState(
        status: switch (request?.status) {
          'pending' => NasFamilyStatus.joinPending,
          'rejected' => NasFamilyStatus.joinRejected,
          null => NasFamilyStatus.missing,
          _ => throw NasApiError.invalidResponse(),
        },
        joinRequest: request,
      ),
      devices: const NasDeviceState(),
      clearError: true,
    );
  }

  Future<NasFamilyInviteDto?> createInvite({
    int expiresInHours = 72,
    int maxUses = 1,
  }) async {
    if (!state.family.canManage) return null;
    NasFamilyInviteDto? invite;
    final accepted = await _manageFamily(reload: false, write: (service) async {
      invite = await service.createInvite(
        expiresInHours: expiresInHours,
        maxUses: maxUses,
      );
    });
    return accepted ? invite : null;
  }

  // A health check alone cannot detect a revoked session or a changed role.
  // Leave a healthy session untouched so periodic checks do not restart sync.
  Future<void> recheckMembership() async {
    final service = _familyService;
    final revision = _sessionRevision;
    final previous = state.family;
    if (service == null || !state.isAuthenticated || state.isLoading ||
        !previous.hasFamily || previous.managementBusy) {
      return;
    }
    bool current() => _isCurrentSession(revision) && state.isAuthenticated &&
        identical(state.family, previous) && !state.isLoading;
    try {
      final latest = await service.currentFamily();
      if (!current()) return;
      _checkMembership(latest);
      if (latest.family.id != previous.familyId) {
        await _expireSession('家庭归属已改变，请重新登录 NAS。');
        return;
      }
      if (latest.membership.role != previous.current!.membership.role) {
        _applyRoleChange(latest);
        await _loadMembers(service);
      }
    } on NasApiError catch (error) {
      if (!current()) return;
      if (error.isUnauthorized || error.reason == NasApiErrorReason.currentFamilyMissing ||
          error.kind == NasApiErrorKind.forbidden) {
        await _expireSession('家庭访问权限已失效，请重新登录 NAS。');
      }
      // A transient failure is not evidence that a membership was removed.
    } on NasCredentialsException {
      if (current()) await _expireSession('无法核验本机凭据，请重新登录 NAS。');
    }
  }

  void _applyRoleChange(NasFamilyResponseDto latest) {
    // An administrator may have seen devices belonging to other accounts.
    // Keep only this device until the next authorized device listing.
    final device = state.devices.currentDevice;
    state = state.copyWith(
      family: NasFamilyState(
        status: NasFamilyStatus.available,
        current: latest,
        managementBusy: state.family.managementBusy,
      ),
      devices: state.devices.copyWith(devices: [if (device != null) device]),
    );
  }

  Future<void> refreshFamilyManagement() async {
    await _manageFamily();
  }

  Future<bool> reviewJoinRequest(String requestId, {required bool approve}) async {
    final family = state.family;
    final request = family.joinRequests.where((item) => item.id == requestId).firstOrNull;
    if (!family.canManage || request == null || request.status != 'pending' ||
        request.familyId != family.familyId || request.applicant.id == state.auth.user?.id) {
      return false;
    }
    return _manageFamily(write: (service) async {
      final result = await service.reviewJoinRequest(requestId, approve: approve);
      if (result.id != request.id || result.familyId != request.familyId ||
          result.applicant.id != request.applicant.id ||
          result.status != (approve ? 'approved' : 'rejected')) {
        throw NasApiError.invalidResponse();
      }
    });
  }

  Future<bool> changeMemberRole(String userId, String role) async {
    final family = state.family;
    final member = family.members.where((item) => item.id == userId).firstOrNull;
    if (!family.isOwner || member == null || userId == state.auth.user?.id ||
        !((member.role == 'member' && role == 'admin') ||
            (member.role == 'admin' && role == 'member'))) {
      return false;
    }
    return _manageFamily(write: (service) => service.changeMemberRole(userId, role));
  }

  Future<bool> removeMember(String userId) async {
    final family = state.family;
    final member = family.members.where((item) => item.id == userId).firstOrNull;
    if (!family.canManage || member == null || userId == state.auth.user?.id ||
        !(member.role == 'member' || (family.isOwner && member.role == 'admin'))) {
      return false;
    }
    return _manageFamily(write: (service) => service.removeMember(userId));
  }

  // Keep management refreshes independent from device registration. Recheck
  // membership before fetching private requests, including after a demotion.
  Future<bool> _manageFamily({
    Future<void> Function(NasFamilyService service)? write,
    bool reload = true,
  }) async {
    final service = _familyService;
    final family = state.family;
    final revision = _sessionRevision;
    if (service == null || !state.isAuthenticated || !family.hasFamily ||
        family.managementBusy) {
      return false;
    }
    bool current() => _isCurrentSession(revision) && state.isAuthenticated &&
        state.family.hasFamily && state.family.familyId == family.familyId;
    state = state.copyWith(family: family.copyWith(
      managementBusy: true, clearManagementError: true,
    ));
    var accepted = false;
    try {
      if (write != null) {
        await write(service);
        if (!current()) return false;
        accepted = true;
      }
      if (reload) {
        final latest = await service.currentFamily();
        if (!current()) return false;
        _checkMembership(latest);
        if (latest.family.id != family.familyId) throw NasApiError.invalidResponse();
        if (latest.membership.role != family.current!.membership.role) {
          _applyRoleChange(latest);
        } else {
          state = state.copyWith(family: state.family.copyWith(joinRequests: const []));
        }
        final members = await service.listMembers();
        if (!current()) return false;
        state = state.copyWith(family: state.family.copyWith(
          members: members, clearMembersError: true,
        ));
        if (state.family.canManage) {
          final requests = await service.listJoinRequests();
          if (!current()) return false;
          final ids = <String>{};
          if (requests.any((item) => item.familyId != family.familyId ||
              item.status != 'pending' || !ids.add(item.id))) {
            throw NasApiError.invalidResponse();
          }
          state = state.copyWith(family: state.family.copyWith(joinRequests: requests));
        }
      }
      return true;
    } catch (error) {
      if (!current()) return false;
      if (error is NasApiError && error.isUnauthorized) {
        await _expireSession(error.message);
      } else if (error is NasApiError && error.reason == NasApiErrorReason.currentFamilyMissing) {
        state = state.copyWith(
          family: const NasFamilyState(status: NasFamilyStatus.idle),
          devices: const NasDeviceState(),
        );
        await refreshFamilyAndDevices();
      } else {
        final message = error is NasApiError && error.kind == NasApiErrorKind.conflict
            ? '家庭申请或成员状态已变化，请刷新后再确认。'
            : _messageFor(error);
        state = state.copyWith(family: state.family.copyWith(
          joinRequests: const [],
          managementErrorMessage: accepted ? '操作已完成，刷新失败：$message' : message,
        ));
      }
      return accepted;
    } finally {
      if (current()) {
        state = state.copyWith(family: state.family.copyWith(managementBusy: false));
      }
    }
  }

  /// Connection setup prepares this installation without a device-name dialog.
  /// Retry transient discovery failures; never reactivate a revoked device.
  Future<void> prepareCurrentDevice() async {
    if (!state.isAuthenticated || !state.family.hasFamily) return;
    final revision = _sessionRevision;
    final familyId = state.family.familyId;
    final service = _familyService;
    if (service != null &&
        (state.devices.status == NasDeviceStatus.error || state.devices.status == NasDeviceStatus.idle)) {
      await _loadDevices(service);
      if (!_isCurrentSession(revision) || state.family.familyId != familyId) return;
    }
    if (state.devices.status == NasDeviceStatus.needsRegistration) {
      await registerCurrentDevice(deviceName: 'MomoBox ${_platformName()}');
    }
  }

  Future<void> registerCurrentDevice({
    required String deviceName,
    String? platform,
    String? appVersion,
  }) async {
    final revision = _sessionRevision;
    final familyService = _familyService;
    if (familyService == null) {
      _setDeviceError('请先配置并登录 NAS。');
      return;
    }
    if (!state.isAuthenticated || !state.family.hasFamily) {
      _setDeviceError('请先加入或创建家庭。');
      return;
    }
    if (state.devices.status != NasDeviceStatus.needsRegistration) return;
    final familyId = state.family.familyId;
    bool current() => _isCurrentSession(revision) && state.family.hasFamily &&
        state.family.familyId == familyId;
    final normalizedName = deviceName.trim();
    if (normalizedName.isEmpty) {
      _setDeviceError('设备名称不能为空。');
      return;
    }

    state = state.copyWith(
      devices: state.devices.copyWith(
        status: NasDeviceStatus.loading,
        clearError: true,
      ),
      clearError: true,
    );
    try {
      // Registration is reached only after a complete list. Retired devices
      // from a removed membership are absent; explicit revocations are not.
      final deviceId = const Uuid().v4();
      await _storeDeviceId(deviceId, revision);
      if (!current()) return;
      final device = await familyService.registerDevice(
        deviceId: deviceId,
        deviceName: normalizedName,
        platform: platform ?? _platformName(),
        appVersion: appVersion,
      );
      if (!current()) return;
      if (device.id != deviceId || device.revokedAt != null) {
        throw NasApiError.invalidResponse();
      }
      if (!await _authorizeSyncDevice(device.id, revision)) return;
      if (!current()) return;
      final devices = <NasDeviceDto>[
        ...state.devices.devices.where((item) => item.id != device.id),
        device,
      ];
      state = state.copyWith(
        devices: NasDeviceState(
          status: NasDeviceStatus.ready,
          devices: List<NasDeviceDto>.unmodifiable(devices),
          currentDeviceId: device.id,
        ),
        clearError: true,
      );
    } catch (error) {
      if (_isCurrentSession(revision)) await _handleDeviceFailure(error);
    }
  }

  Future<bool> _authorizeSyncDevice(String deviceId, int revision) async {
    final NasAuthSnapshot auth;
    try {
      auth = await _authService!.refresh(deviceId: deviceId);
    } on NasApiError catch (error) {
      if (error.kind == NasApiErrorKind.validation) {
        throw NasApiError(kind: error.kind, code: error.code, statusCode: error.statusCode,
          message: 'NAS 未接受设备身份绑定，请更新 NAS 后端，再重新登录并重试连接。');
      }
      rethrow;
    }
    if (!_isCurrentSession(revision)) return false;
    if (!auth.isAuthenticated) {
      _setSignedOut('设备身份核验失败，请重新登录 NAS 并重试连接。');
      return false;
    }
    state = state.copyWith(auth: auth);
    return true;
  }

  Future<void> revokeDevice(String deviceId) async {
    final revision = _sessionRevision;
    final familyService = _familyService;
    if (familyService == null) {
      _setDeviceError('请先配置并登录 NAS。');
      return;
    }
    final normalized = deviceId.trim();
    if (normalized.isEmpty) {
      _setDeviceError('设备标识不能为空。');
      return;
    }
    state = state.copyWith(
      devices: state.devices.copyWith(
        status: NasDeviceStatus.loading,
        clearError: true,
      ),
      clearError: true,
    );
    try {
      await familyService.revokeDevice(normalized);
      if (!_isCurrentSession(revision)) return;
      final remaining = state.devices.devices
          .where((device) => device.id != normalized)
          .toList(growable: false);
      final currentId = state.devices.currentDeviceId == normalized
          ? null
          : state.devices.currentDeviceId;
      state = state.copyWith(
        devices: NasDeviceState(
          status: currentId == null
              ? NasDeviceStatus.error
              : NasDeviceStatus.ready,
          errorMessage: currentId == null ? '此设备已被撤销，自动连接已暂停。' : null,
          devices: List<NasDeviceDto>.unmodifiable(remaining),
          currentDeviceId: currentId,
        ),
        clearError: true,
      );
    } catch (error) {
      if (_isCurrentSession(revision)) await _handleDeviceFailure(error);
    }
  }

  Future<void> _runAuthOperation(
    Future<NasAuthSnapshot> Function() operation,
  ) async {
    final revision = ++_sessionRevision;
    _authService?.cancelPending();
    // Hide the old account before the first await, including same-endpoint
    // re-login where _configure reuses the existing auth/client objects.
    state = state.copyWith(
      status: NasAccountStatus.signingIn,
      auth: const NasAuthSnapshot(status: NasAuthStatus.signingIn),
      family: const NasFamilyState(),
      devices: const NasDeviceState(),
      clearError: true,
    );
    try {
      await _ensureConfigured(revision);
      if (!_isCurrentSession(revision)) return;
      final auth = await operation();
      if (!_isCurrentSession(revision)) return;
      _needsFamilyRefresh = false;
      if (!auth.isAuthenticated) {
        state = state.copyWith(
          status: _accountStatusFor(auth),
          auth: auth,
          family: const NasFamilyState(),
          devices: const NasDeviceState(),
          errorMessage: auth.error?.message,
          clearError: auth.error == null,
        );
        return;
      }
      state = state.copyWith(
        status: NasAccountStatus.authenticated,
        auth: auth,
        family: const NasFamilyState(),
        devices: const NasDeviceState(),
        clearError: true,
      );
      await refreshFamilyAndDevices();
    } catch (error) {
      if (_isCurrentSession(revision)) await _handleFailure(error);
    }
  }

  Future<void> _changeFamily(
    Future<NasFamilyResponseDto> Function() operation, {
    bool initializing = false,
  }) async {
    if (!state.isAuthenticated) {
      _setFamilyError('请先登录 NAS 账号。');
      return;
    }
    final revision = _sessionRevision;
    final familyService = _familyService;
    if (familyService == null) {
      _setFamilyError('请先配置并登录 NAS。');
      return;
    }
    state = state.copyWith(
      family: state.family.copyWith(
        status: NasFamilyStatus.loading,
        clearError: true,
        clearMembersError: true,
      ),
      devices: const NasDeviceState(),
      clearError: true,
    );
    try {
      final family = await operation();
      if (!_isCurrentSession(revision)) return;
      if (!await _refreshFamilyToken(revision)) return;
      await _publishFamily(family, familyService, revision);
    } catch (error) {
      if (!_isCurrentSession(revision)) return;
      if (error is NasApiError && error.isUnauthorized) {
        await _expireSession(error.message);
      } else if (initializing && error is NasApiError) {
        if (error.reason == NasApiErrorReason.familyInviteRequired) {
          state = state.copyWith(
            family: NasFamilyState(
              status: NasFamilyStatus.inviteRequired,
              errorMessage: error.message,
            ),
          );
        } else {
          _setFamilyError(_familyConnectionMessage(error));
        }
      } else {
        _setFamilyError(_messageFor(error));
      }
    }
  }

  String _familyConnectionMessage(NasApiError error) =>
      error.kind == NasApiErrorKind.notFound
          ? 'NAS 家庭接口未找到（HTTP 404）。请核对 NAS 地址、反向代理及 App 与后端版本。'
          : error.message;

  Future<void> _ensureConfigured(int revision) async {
    final connectionState = await _connection.loadState();
    if (!_isCurrentSession(revision)) return;
    final serverUrl = connectionState.serverUrl.trim();
    if (serverUrl.isEmpty) {
      throw const _NasAccountException('请先在 NAS 设置中保存服务器地址。');
    }
    _configure(serverUrl);
  }

  Future<void> _persistFamilyTimeZone(NasFamilyResponseDto response, int revision) async {
    final rawOwner = await _settings.getValue(syncWorkspaceBindingKey);
    if (!_isCurrentSession(revision) || rawOwner == null) return;
    final SyncWorkspaceIdentity owner;
    try {
      owner = SyncWorkspaceIdentity.decode(rawOwner);
    } on FormatException {
      // A corrupt local sync binding is handled by workspace access. It must
      // not make an otherwise valid family response fail to load.
      return;
    }
    if (owner.endpoint != serverIdentity || owner.userId != state.auth.user?.id ||
        owner.familyId != response.family.id || !identical(state.family.current, response)) {
      return;
    }
    CalendarDate.validateTimeZone(response.family.timeZone);
    if (!_isCurrentSession(revision)) return;
    await _settings.setValue('sync_family_time_zone:${owner.familyId}', response.family.timeZone);
  }

  void _configure(String serverUrl) {
    final normalized = NasConnectionService.normalizeServerUrl(serverUrl);
    if (normalized == null) {
      throw const _NasAccountException('NAS 地址无效，请先检查连接配置。');
    }
    if (_configuredServerUrl == normalized && _authService != null) return;

    _authService?.abandon();
    _apiClient?.close();
    final apiClient = _apiClientFactory(normalized);
    _apiClient = apiClient;
    _authService = NasAuthService(
      apiClient: apiClient,
      credentials: _credentials,
    );
    _familyService = NasFamilyService(NasFamilyDeviceApi(apiClient: apiClient));
    _configuredServerUrl = normalized;
  }

  String get _deviceOwner => SyncWorkspaceIdentity(
    endpoint: serverIdentity!,
    userId: state.auth.user!.id,
    familyId: state.family.familyId!,
  ).encode();

  Future<Map<String, String>> _deviceIds() async {
    final raw = await _settings.getValue(nasDeviceIdKey);
    if (raw == null) return {};
    final map = jsonDecode(raw);
    if (map is! Map<String, dynamic> ||
        map.values.any((value) => value is! String || value.trim().isEmpty)) {
      throw const FormatException('无效的本机设备绑定');
    }
    return Map<String, String>.from(map);
  }

  Future<String?> _readDeviceId() async {
    final owner = _deviceOwner;
    return (await _deviceIds())[owner];
  }

  Future<void> _storeDeviceId(String deviceId, int revision) async {
    final owner = _deviceOwner;
    final ids = await _deviceIds();
    if (!_isCurrentSession(revision) || !state.family.hasFamily || owner != _deviceOwner) return;
    ids[owner] = deviceId;
    await _settings.setValue(nasDeviceIdKey, jsonEncode(ids));
  }

  String? _currentDeviceId(List<NasDeviceDto> devices, String? persistedId) {
    for (final device in devices) {
      if (device.isCurrent == true && device.revokedAt == null) return device.id;
    }
    if (persistedId != null) {
      for (final device in devices) {
        if (device.id == persistedId && device.revokedAt == null) return device.id;
      }
    }
    return null;
  }

  void _setFamilyError(String message) {
    if (!mounted) return;
    state = state.copyWith(
      family: state.family.copyWith(
        status: NasFamilyStatus.error,
        errorMessage: message,
      ),
      errorMessage: message,
    );
  }

  void _setDeviceError(String message) {
    if (!mounted) return;
    state = state.copyWith(
      devices: state.devices.copyWith(
        status: NasDeviceStatus.error,
        errorMessage: message,
      ),
      errorMessage: message,
    );
  }

  Future<void> _handleDeviceFailure(Object error) async {
    if (!mounted) return;
    final message = _messageFor(error);
    state = state.copyWith(
      devices: state.devices.copyWith(
        status: NasDeviceStatus.error,
        errorMessage: message,
      ),
      errorMessage: message,
    );
    if (error is NasApiError && error.isUnauthorized) {
      await _expireSession(error.message);
    }
  }

  Future<void> _handleFailure(Object error) async {
    if (!mounted) return;
    if (error is NasApiError && error.isUnauthorized) {
      await _expireSession(error.message);
      return;
    }
    final message = _messageFor(error);
    state = state.copyWith(
      status: NasAccountStatus.error,
      auth: NasAuthSnapshot(
        status: NasAuthStatus.error,
        user: state.auth.user,
        expiresAt: state.auth.expiresAt,
        error: error is NasApiError ? error : null,
      ),
      errorMessage: message,
    );
  }

  Future<void> _expireSession(String message) async {
    final revision = ++_sessionRevision;
    final authService = _authService;
    if (authService != null) {
      try {
        await authService.invalidateSession();
      } catch (_) {
        // The visible state still becomes signed out; the credential service
        // will report a storage failure on the next explicit restore.
      }
    }
    if (_isCurrentSession(revision)) _setSignedOut(message);
  }

  void _setSignedOut([String? message]) {
    state = NasAccountState(
      status: NasAccountStatus.signedOut,
      auth: const NasAuthSnapshot.signedOut(),
      errorMessage: message,
    );
  }

  void _clearRuntime() {
    _sessionRevision++;
    _authService?.abandon();
    _apiClient?.close();
    _apiClient = null;
    _authService = null;
    _familyService = null;
    _configuredServerUrl = null;
  }

  @override
  void dispose() {
    _clearRuntime();
    super.dispose();
  }

  NasAccountStatus _accountStatusFor(NasAuthSnapshot auth) {
    return switch (auth.status) {
      NasAuthStatus.signedOut => NasAccountStatus.signedOut,
      NasAuthStatus.restoring => NasAccountStatus.restoring,
      NasAuthStatus.signingIn => NasAccountStatus.signingIn,
      NasAuthStatus.signingOut => NasAccountStatus.signingOut,
      NasAuthStatus.authenticated => NasAccountStatus.authenticated,
      NasAuthStatus.error => NasAccountStatus.error,
    };
  }

  String _platformName() {
    return switch (defaultTargetPlatform) {
      TargetPlatform.android => 'android',
      TargetPlatform.iOS => 'ios',
      TargetPlatform.macOS => 'macos',
      TargetPlatform.windows => 'windows',
      TargetPlatform.linux => 'linux',
      TargetPlatform.fuchsia => 'fuchsia',
    };
  }

  String _messageFor(Object error) {
    if (error is NasApiError) return error.message;
    if (error is NasCredentialsException) return error.message;
    if (error is _NasAccountException) return error.message;
    return 'NAS 操作失败，请稍后重试。';
  }
}

class _NasAccountException implements Exception {
  const _NasAccountException(this.message);

  final String message;
}
