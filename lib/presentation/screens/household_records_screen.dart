import 'dart:typed_data';

import 'package:flutter/material.dart';

import '../../application/ai_fallback_executor.dart';
import '../../application/household_ai_service.dart';
import '../../data/nas/nas_api_error.dart';
import '../../domain/models/currency_amount.dart';
import '../widgets/household_ai_fields.dart';

const _recordKinds = {
  'repair': '维修记录',
  'warranty': '保修单',
  'manual': '设备说明书',
  'rule': '家庭规则',
};

class HouseholdRecordsScreen extends StatefulWidget {
  const HouseholdRecordsScreen(
    this.service, {
    this.initialQuery = '',
    super.key,
  });
  final String initialQuery;
  final HouseholdAiService service;

  @override
  State<HouseholdRecordsScreen> createState() => _HouseholdRecordsScreenState();
}

class _HouseholdRecordsScreenState extends State<HouseholdRecordsScreen> {
  late final _query = TextEditingController(text: widget.initialQuery);
  late Future<List<HouseholdRow>> _records = widget.service.records(
    query: widget.initialQuery,
  );
  List<HouseholdRow> _sources = [];
  String? _answer;
  bool _asking = false;

  @override
  void dispose() {
    _query.dispose();
    super.dispose();
  }

  void _search() => setState(() {
    _answer = null;
    _sources = [];
    _records = widget.service.records(query: _query.text.trim());
  });

  Future<void> _ask() async {
    final question = _query.text.trim();
    if (question.isEmpty) {
      householdNotice(context, '请输入家庭资料问题。');
      return;
    }
    setState(() => _asking = true);
    try {
      final sources = await widget.service.records(query: question);
      if (!mounted) return;
      if (sources.isEmpty) {
        setState(() {
          _answer = '没有找到相关资料。可换用设备名、维修项目或商家名查找。';
          _sources = [];
        });
        return;
      }
      final allowed = await confirmHousehold(
        context,
        title: '使用 AI 回答资料问题',
        body:
            '会把问题和找到的 ${sources.length} 份资料的文字片段发送给 NAS 配置的 AI，包括可能使用的备用服务。'
            '片段可能包含费用、商家和保修信息。原始图片保留在 NAS。',
        action: '发送并回答',
      );
      if (!allowed || !mounted) return;
      final answer = await widget.service.answer(
        task: '依据家庭资料回答问题。引用时标注实际资料编号，例如 [1]，找不到明确记录时请说明。',
        question: question,
        sources: [
          for (final (index, source) in sources.indexed)
            {
              'source': index + 1,
              for (final key in [
                'title',
                'kind',
                'body',
                'snippet',
                'service_date',
                'warranty_until',
                'provider',
                'cost_minor',
                'currency',
              ])
                key: source[key],
            },
        ],
      );
      if (!mounted) return;
      setState(() {
        _answer = answer.isEmpty ? 'AI 未返回可用回答。' : answer;
        _sources = sources;
      });
    } catch (error) {
      if (mounted) householdNotice(context, aiFailureMessage(error));
    } finally {
      if (mounted) setState(() => _asking = false);
    }
  }

  void _open(HouseholdRow row) => Navigator.of(context).push(
    MaterialPageRoute<void>(
      builder:
          (_) => _HouseholdRecordDetail(widget.service, row['id'] as String),
    ),
  );

  Future<void> _newRecord() async {
    final saved = await Navigator.of(context).push<bool>(
      MaterialPageRoute(builder: (_) => _HouseholdRecordEditor(widget.service)),
    );
    if (saved == true && mounted) {
      _query.clear();
      _search();
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('家庭资料')),
    body: ListView(
      padding: const EdgeInsets.all(16),
      children: [
        householdField(_query, '搜索资料或输入问题', maxLength: 500),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            OutlinedButton(
              onPressed: _asking ? null : _search,
              child: const Text('查资料'),
            ),
            FilledButton(
              onPressed: _asking ? null : _ask,
              child: const Text('问 AI'),
            ),
            TextButton.icon(
              onPressed: _asking ? null : _newRecord,
              icon: const Icon(Icons.add),
              label: const Text('新增记录'),
            ),
          ],
        ),
        if (_asking) const LinearProgressIndicator(),
        if (_answer != null) ...[
          const SizedBox(height: 16),
          SelectableText(_answer!),
          for (final (index, source) in _sources.indexed)
            ListTile(
              contentPadding: EdgeInsets.zero,
              title: Text('[${index + 1}] ${source['title']}'),
              trailing: const Icon(Icons.chevron_right),
              onTap: () => _open(source),
            ),
          const Divider(),
        ],
        FutureBuilder(
          future: _records,
          builder: (context, snapshot) {
            if (snapshot.connectionState != ConnectionState.done) {
              return const LinearProgressIndicator();
            }
            if (snapshot.hasError) {
              return TextButton(
                onPressed: _search,
                child: const Text('资料读取失败，重试'),
              );
            }
            final rows = snapshot.data ?? [];
            if (rows.isEmpty) {
              return const Padding(
                padding: EdgeInsets.symmetric(vertical: 24),
                child: Text('暂无匹配的家庭资料。'),
              );
            }
            return Column(
              children: [
                for (final row in rows)
                  ListTile(
                    contentPadding: EdgeInsets.zero,
                    title: Text(row['title'] as String),
                    subtitle: Text(
                      [
                        _recordKinds[row['kind']] ?? '',
                        if (row['service_date'] != null)
                          row['service_date'] as String,
                      ].join(' · '),
                    ),
                    trailing: const Icon(Icons.chevron_right),
                    onTap: () => _open(row),
                  ),
              ],
            );
          },
        ),
      ],
    ),
  );
}

class _HouseholdRecordDetail extends StatefulWidget {
  const _HouseholdRecordDetail(this.service, this.id);
  final HouseholdAiService service;
  final String id;

  @override
  State<_HouseholdRecordDetail> createState() => _HouseholdRecordDetailState();
}

class _HouseholdRecordDetailState extends State<_HouseholdRecordDetail> {
  late final _record = widget.service.records(id: widget.id);
  Future<Uint8List>? _original;

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('资料原记录')),
    body: FutureBuilder(
      future: _record,
      builder: (context, snapshot) {
        if (snapshot.connectionState != ConnectionState.done) {
          return const Center(child: CircularProgressIndicator());
        }
        final row = snapshot.data?.firstOrNull;
        if (row == null) return const Center(child: Text('资料暂不可用。'));
        final asset = row['asset_id'];
        return ListView(
          padding: const EdgeInsets.all(16),
          children: [
            Text(
              row['title'] as String,
              style: Theme.of(context).textTheme.titleLarge,
            ),
            for (final (key, label) in [
              ('service_date', '记录日期'),
              ('provider', '服务方'),
              ('warranty_until', '保修截至'),
            ])
              if (rowText(row, key).isNotEmpty) Text('$label  ${row[key]}'),
            if (row['cost_minor'] != null)
              Text(
                '费用  ${row['currency']} '
                '${moneyText(row['cost_minor'], row['currency'])}',
              ),
            if (rowText(row, 'body').isNotEmpty) ...[
              const SizedBox(height: 12),
              SelectableText(row['body'] as String),
            ],
            if (rowText(row, 'snippet').isNotEmpty) ...[
              const SizedBox(height: 12),
              SelectableText(row['snippet'] as String),
            ],
            if (asset is String && _original == null)
              TextButton(
                onPressed:
                    () =>
                        setState(() => _original = widget.service.image(asset)),
                child: const Text('查看原图'),
              ),
            if (_original != null)
              FutureBuilder(
                future: _original,
                builder: (context, snapshot) {
                  if (snapshot.hasError) {
                    return TextButton(
                      onPressed: () => setState(() => _original = null),
                      child: const Text('原图加载失败，重试'),
                    );
                  }
                  return snapshot.hasData
                      ? InteractiveViewer(child: Image.memory(snapshot.data!))
                      : const LinearProgressIndicator();
                },
              ),
          ],
        );
      },
    ),
  );
}

class _HouseholdRecordEditor extends StatefulWidget {
  const _HouseholdRecordEditor(this.service);
  final HouseholdAiService service;

  @override
  State<_HouseholdRecordEditor> createState() => _HouseholdRecordEditorState();
}

class _HouseholdRecordEditorState extends State<_HouseholdRecordEditor> {
  final _id = HouseholdAiService.requestId();
  final _form = GlobalKey<FormState>();
  final _fields = {
    for (final key in [
      'title',
      'body',
      'provider',
      'service_date',
      'warranty_until',
      'cost_minor',
      'currency',
    ])
      key: TextEditingController(),
  };
  String _kind = 'repair';
  String? _asset;
  String _ocrText = '';
  HouseholdRow? _submission;
  bool _busy = false;

  String _text(String key) => _fields[key]!.text.trim();

  @override
  void dispose() {
    for (final field in _fields.values) {
      field.dispose();
    }
    final asset = _asset;
    if (asset != null && _submission == null) {
      widget.service.discardDraft(asset).ignore();
    }
    super.dispose();
  }

  Future<void> _photo() async {
    setState(() => _busy = true);
    String? stagedAsset;
    try {
      final image = await pickHouseholdPhoto(context);
      if (!mounted || image == null) return;
      final allowed = await confirmHousehold(
        context,
        title: '上传资料照片',
        body: '照片会上传到家庭 NAS。保存记录后可以从资料打开原图。',
        action: '上传',
      );
      if (!allowed || !mounted) return;
      stagedAsset = HouseholdAiService.requestId();
      await widget.service.uploadDraft(image, record: _id, asset: stagedAsset);
      _asset = stagedAsset;
      _ocrText = await widget.service.readDraftText(stagedAsset);
      if (mounted && _ocrText.trim().isEmpty) {
        householdNotice(context, '照片没有识别到文字，可手动填写。');
      }
    } catch (_) {
      if (stagedAsset != null && _asset == null) {
        widget.service.discardDraft(stagedAsset).ignore();
      }
      if (mounted) {
        householdNotice(
          context,
          _asset == null ? '原图上传失败，可以重试或手动填写。' : '原图已上传，文字识别失败，可以手动填写。',
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _extract() async {
    setState(() => _busy = true);
    try {
      final allowed = await confirmHousehold(
        context,
        title: '提取资料字段',
        body: '把照片识别出的文字发送给 NAS 配置的 AI（可能使用备用服务），用来填写草稿。',
        action: '确认发送',
      );
      if (!allowed || !mounted) return;
      final draft = await widget.service.extractDocument(_ocrText);
      if (!mounted) return;
      final currency = rowText(draft, 'currency').toUpperCase();
      final currentCurrency = _text('currency').toUpperCase();
      final cost = moneyText(draft['cost_minor'], currency);
      if (_text('cost_minor').isEmpty &&
          cost.isNotEmpty &&
          (currentCurrency.isEmpty || currentCurrency == currency)) {
        _fields['cost_minor']!.text = cost;
        _fields['currency']!.text = currency;
      }
      for (final entry in _fields.entries) {
        if (entry.value.text.isNotEmpty ||
            entry.key == 'cost_minor' ||
            entry.key == 'currency') {
          continue;
        }
        entry.value.text = rowText(
          draft,
          entry.key,
          limit: entry.key == 'body' ? 24000 : 255,
        );
      }
    } catch (error) {
      if (mounted) householdNotice(context, aiFailureMessage(error));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _save() async {
    if (_submission == null && !_form.currentState!.validate()) return;
    final currency = _text('currency').toUpperCase();
    final cost = parseMoney(_text('cost_minor'), currency);
    setState(() {
      _busy = true;
      _submission ??= {
        'id': _id,
        'kind': _kind,
        'title': _text('title'),
        'body': _text('body'),
        'provider': _text('provider'),
        'asset_id': _asset,
        'service_date':
            _text('service_date').isEmpty ? null : _text('service_date'),
        'warranty_until':
            _text('warranty_until').isEmpty ? null : _text('warranty_until'),
        'cost_minor': cost,
        'currency': cost == null ? '' : currency,
      };
    });
    try {
      await widget.service.saveRecord(_submission!);
      if (mounted) Navigator.pop(context, true);
    } on NasApiError catch (error) {
      if (mounted &&
          (error.kind == NasApiErrorKind.validation ||
              error.kind == NasApiErrorKind.forbidden)) {
        setState(() => _submission = null);
        householdNotice(context, 'NAS 拒绝了这条记录，请核对字段和权限。');
      } else if (mounted) {
        householdNotice(context, '保存结果未确认，可重试原记录。');
      }
    } catch (_) {
      if (mounted) householdNotice(context, '保存结果未确认，可重试同一条记录。');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !_busy,
    child: Scaffold(
      appBar: AppBar(title: const Text('新增家庭记录')),
      body: Form(
        key: _form,
        child: ListView(
          padding: const EdgeInsets.all(16),
          children: [
            if (_busy) const LinearProgressIndicator(),
            if (_submission == null)
              AbsorbPointer(
                absorbing: _busy,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    DropdownButtonFormField(
                      initialValue: _kind,
                      decoration: const InputDecoration(labelText: '资料类型'),
                      items: [
                        for (final kind in _recordKinds.entries)
                          DropdownMenuItem(
                            value: kind.key,
                            child: Text(kind.value),
                          ),
                      ],
                      onChanged: (value) => setState(() => _kind = value!),
                    ),
                    Wrap(
                      spacing: 8,
                      children: [
                        if (_asset == null)
                          TextButton.icon(
                            onPressed: _photo,
                            icon: const Icon(
                              Icons.add_photo_alternate_outlined,
                            ),
                            label: const Text('附上原图'),
                          ),
                        if (_asset != null) const Chip(label: Text('已附原图')),
                        if (_ocrText.isNotEmpty)
                          TextButton(
                            onPressed: _extract,
                            child: const Text('AI 提取字段'),
                          ),
                      ],
                    ),
                    householdField(
                      _fields['title']!,
                      '标题',
                      validator:
                          (value) =>
                              value?.trim().isNotEmpty == true ? null : '请输入标题',
                    ),
                    householdField(
                      _fields['body']!,
                      '记录内容',
                      maxLength: 24000,
                      lines: 3,
                    ),
                    householdField(_fields['provider']!, '维修人员或商家（可选）'),
                    householdField(
                      _fields['service_date']!,
                      '记录日期（可选，YYYY-MM-DD）',
                      maxLength: 10,
                      validator: validateHouseholdDate,
                    ),
                    householdField(
                      _fields['warranty_until']!,
                      '保修截至（可选，YYYY-MM-DD）',
                      maxLength: 10,
                      validator: validateHouseholdDate,
                    ),
                    householdField(
                      _fields['cost_minor']!,
                      '费用（可选）',
                      maxLength: 10,
                      keyboardType: const TextInputType.numberWithOptions(
                        decimal: true,
                      ),
                      validator:
                          (value) =>
                              value!.trim().isEmpty ||
                                      parseMoney(value, _text('currency')) != null
                                  ? null
                                  : '请输入符合币种精度的金额',
                    ),
                    householdField(
                      _fields['currency']!,
                      '币种（如 CNY）',
                      maxLength: 3,
                      validator:
                          (value) =>
                              _text('cost_minor').isEmpty ||
                                      currencyMinorDigits(value ?? '') != null
                                  ? null
                                  : '请输入有效的币种代码',
                    ),
                  ],
                ),
              ),
            FilledButton(
              onPressed: _busy ? null : _save,
              child: Text(_submission == null ? '确认保存' : '重试保存'),
            ),
          ],
        ),
      ),
    ),
  );
}
