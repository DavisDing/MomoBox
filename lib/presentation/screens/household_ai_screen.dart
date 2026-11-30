import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../application/ai_fallback_executor.dart';
import '../../application/household_ai_service.dart';
import '../controllers/providers.dart';
import 'ha_observation_screen.dart';
import 'household_records_screen.dart';
import 'purchase_prices_screen.dart';

enum HouseholdAiPage {
  records('家庭资料'),
  prices('采购价格'),
  observations('家居事件与保养');

  const HouseholdAiPage(this.title);
  final String title;
}

class HouseholdAiScreen extends ConsumerStatefulWidget {
  const HouseholdAiScreen(this.page, {this.initialQuery = '', super.key});

  final HouseholdAiPage page;
  final String initialQuery;

  @override
  ConsumerState<HouseholdAiScreen> createState() => _HouseholdAiScreenState();
}

class _HouseholdAiScreenState extends ConsumerState<HouseholdAiScreen> {
  late final _workspace = ref.read(syncWorkspaceIdentityProvider)?.encode();
  late final _user = ref.read(nasAuthStateProvider).user?.id;
  late Future<HouseholdAiService> _service = _connect();

  Future<HouseholdAiService> _connect() async {
    final resolve = ref.read(backendResolverProvider);
    final identity = ref.read(syncWorkspaceIdentityProvider);
    final settings = ref.read(settingsRepositoryProvider);
    final api = await resolve();
    if (api == null) throw StateError('请先连接家庭 NAS。');
    await api.assertProcessingSession();
    return HouseholdAiService(
      api,
      AiFallbackExecutor(
        backendResolver: () async => api,
        modelReader:
            identity == null
                ? null
                : () => settings.getValue(nasAiSelectionKey(identity)),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final originalWorkspace = _workspace;
    final originalUser = _user;
    final workspace = ref.watch(syncWorkspaceIdentityProvider)?.encode();
    final user = ref.watch(nasAuthStateProvider).user?.id;
    if (workspace != originalWorkspace || user != originalUser) {
      return Scaffold(
        appBar: AppBar(title: Text(widget.page.title)),
        body: const Center(child: Text('家庭会话已变化，请返回后重新打开。')),
      );
    }
    return FutureBuilder(
      future: _service,
      builder: (context, snapshot) {
        final service = snapshot.data;
        if (service == null || workspace == null) {
          return Scaffold(
            appBar: AppBar(title: Text(widget.page.title)),
            body: Center(
              child:
                  snapshot.hasError || workspace == null
                      ? TextButton(
                        onPressed: () => setState(() => _service = _connect()),
                        child: const Text('连接家庭 NAS 后重试'),
                      )
                      : const CircularProgressIndicator(),
            ),
          );
        }
        return switch (widget.page) {
          HouseholdAiPage.records => HouseholdRecordsScreen(
            service,
            initialQuery: widget.initialQuery,
          ),
          HouseholdAiPage.prices => PurchasePricesScreen(
            service,
            initialQuery: widget.initialQuery,
          ),
          HouseholdAiPage.observations => HaObservationScreen(service),
        };
      },
    );
  }
}
