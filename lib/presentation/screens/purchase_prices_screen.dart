import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../application/ai_fallback_executor.dart';
import '../../application/household_ai_service.dart';
import '../../data/nas/nas_api_error.dart';
import '../../domain/models/currency_amount.dart';
import '../../domain/models/inventory_models.dart';
import '../controllers/providers.dart';
import '../widgets/household_ai_fields.dart';
import '../widgets/receipt_intake_flow.dart';

class PurchasePricesScreen extends ConsumerStatefulWidget {
  const PurchasePricesScreen(this.service, {this.initialQuery = '', super.key});
  final String initialQuery;
  final HouseholdAiService service;

  @override
  ConsumerState<PurchasePricesScreen> createState() =>
      _PurchasePricesScreenState();
}

class _PurchasePricesScreenState extends ConsumerState<PurchasePricesScreen> {
  late final _query = TextEditingController(text: widget.initialQuery);
  late Future<List<HouseholdRow>> _prices = widget.service.prices(
    widget.initialQuery,
  );
  String? _answer;
  bool _busy = false;

  @override
  void dispose() {
    _query.dispose();
    super.dispose();
  }

  void _search() => setState(() {
    _answer = null;
    _prices = widget.service.prices(_query.text.trim());
  });

  Future<void> _newReceipt({required bool scan}) async {
    await Navigator.of(context).push<bool>(
      MaterialPageRoute(
        builder:
            (_) => _PriceReceiptEditor(widget.service, startWithPhoto: scan),
      ),
    );
    if (mounted) _search();
  }

  Future<void> _compare() async {
    final query = _query.text.trim();
    if (query.isEmpty) {
      householdNotice(context, '请先输入商品名称或规格。');
      return;
    }
    setState(() => _busy = true);
    try {
      final prices = (await widget.service.prices(query)).take(30).toList();
      if (!mounted) return;
      if (prices.isEmpty) {
        setState(() => _answer = '没有找到匹配的采购记录。');
        return;
      }
      final confirmed = await confirmHousehold(
        context,
        title: '使用 AI 比较价格',
        body: '把匹配商品最近 ${prices.length} 条采购记录的日期、门店、规格和价格发送给 NAS 配置的 AI，包括可能使用的备用服务。',
        action: '发送并比较',
      );
      if (!confirmed || !mounted) return;
      final answer = await widget.service.answer(
        task:
            '依据购买记录列出上次购买时间、门店和价格变化。只比较明确为同一商品、同规格、'
            '同币种且有每件实付价的记录。实付价已由应用计算，引用日期、门店和价格，说明样本不足。',
        question: '「$query」上次在哪里买的？同规格的每件价格怎么变？',
        sources: [
          for (final row in prices)
            {
              for (final field in [
                'product_id',
                'product_name',
                'specification',
                'currency',
                'store',
                'purchase_date',
                'quantity',
              ])
                field: row[field],
              'line_paid': moneyText(row['net_minor'], row['currency']),
              'unit_paid': _unitPrice(row),
            },
        ],
      );
      if (mounted) setState(() => _answer = answer);
    } catch (error) {
      if (mounted) householdNotice(context, aiFailureMessage(error));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  static String? _unitPrice(HouseholdRow price) {
    final quantity = price['quantity'];
    final net = price['net_minor'];
    if (quantity is! int || quantity < 1 || net is! int) return null;
    final text = moneyText((net + quantity ~/ 2) ~/ quantity, price['currency']);
    return text.isEmpty ? null : text;
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('采购价格')),
    body: ListView(
      padding: const EdgeInsets.all(16),
      children: [
        householdField(_query, '商品、规格或门店'),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            OutlinedButton(
              onPressed: _busy ? null : _search,
              child: const Text('查价格'),
            ),
            FilledButton(
              onPressed: _busy ? null : _compare,
              child: const Text('AI 比较'),
            ),
            TextButton.icon(
              onPressed: _busy ? null : () => _newReceipt(scan: true),
              icon: const Icon(Icons.receipt_long_outlined),
              label: const Text('识别小票'),
            ),
            TextButton(
              onPressed: _busy ? null : () => _newReceipt(scan: false),
              child: const Text('手动记价格'),
            ),
          ],
        ),
        if (_busy) const LinearProgressIndicator(),
        if (_answer != null)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 16),
            child: SelectableText(_answer!),
          ),
        FutureBuilder(
          future: _prices,
          builder: (context, snapshot) {
            if (snapshot.connectionState != ConnectionState.done) {
              return const LinearProgressIndicator();
            }
            if (snapshot.hasError) {
              return TextButton(
                onPressed: _search,
                child: const Text('价格读取失败，重试'),
              );
            }
            final rows = snapshot.data ?? [];
            if (rows.isEmpty) {
              return const Padding(
                padding: EdgeInsets.symmetric(vertical: 24),
                child: Text('暂无匹配的采购价格。'),
              );
            }
            return Column(
              children: [
                for (final row in rows)
                  ListTile(
                    contentPadding: EdgeInsets.zero,
                    title: Text(
                      [
                        row['product_name'] as String,
                        if (rowText(row, 'specification').isNotEmpty)
                          row['specification'] as String,
                      ].join(' · '),
                    ),
                    subtitle: Text(
                      [
                        '${row['purchase_date']} · ${row['store']}',
                        '实付 ${row['currency']} ${moneyText(row['net_minor'], row['currency'])}'
                            '${_unitPrice(row) == null ? '' : ' · ${_unitPrice(row)} / 件'}',
                        if (row['discount_minor'] is int &&
                            row['discount_minor'] > 0)
                          '优惠 ${moneyText(row['discount_minor'], row['currency'])}',
                        if (row['label'] != row['product_name'])
                          '小票名称  ${row['label']}',
                      ].join('\n'),
                    ),
                  ),
              ],
            );
          },
        ),
      ],
    ),
  );
}

class _PriceReceiptEditor extends ConsumerStatefulWidget {
  const _PriceReceiptEditor(this.service, {required this.startWithPhoto});
  final HouseholdAiService service;
  final bool startWithPhoto;

  @override
  ConsumerState<_PriceReceiptEditor> createState() =>
      _PriceReceiptEditorState();
}

class _PriceReceiptEditorState extends ConsumerState<_PriceReceiptEditor> {
  final _id = HouseholdAiService.requestId();
  final _form = GlobalKey<FormState>();
  final _store = TextEditingController();
  final _date = TextEditingController();
  final _currency = TextEditingController(text: 'CNY');
  final _total = TextEditingController();
  List<_PriceLineEditor> _lines = [_PriceLineEditor({})];
  List<InventoryItem> _products = [];
  bool _busy = false;
  HouseholdRow? _submission;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      if (!mounted) return;
      setState(() => _busy = true);
      try {
        _products = await ref.read(inventoryServiceProvider).loadInventory();
        await widget.service.assertCurrent();
        if (!mounted) return;
        if (widget.startWithPhoto) await _scan();
      } catch (_) {
        if (mounted) householdNotice(context, '家庭库存读取失败，请重新打开小票。');
        _products = [];
      } finally {
        if (mounted) setState(() => _busy = false);
      }
    });
  }

  @override
  void dispose() {
    for (final controller in [_store, _date, _currency, _total]) {
      controller.dispose();
    }
    for (final line in _lines) {
      line.dispose();
    }
    super.dispose();
  }

  Future<void> _scan() async {
    String? asset;
    try {
      final image = await pickReceiptImage(context);
      if (!mounted || image == null) return;
      if (await confirmReceiptImage(context, image) != true || !mounted) return;
      final draftId = HouseholdAiService.requestId();
      asset = HouseholdAiService.requestId();
      await widget.service.uploadDraft(image, record: draftId, asset: asset);
      final text = await widget.service.readDraftText(asset);
      if (!mounted) return;
      if (text.trim().isEmpty) throw const FormatException('小票没有识别到文字。');
      final confirmed = await confirmHousehold(
        context,
        title: '识别小票价格并匹配商品',
        body:
            '会把 OCR 文字和部分家庭商品的名称、规格及已确认的小票简称发送给 NAS 配置的 AI，包括可能使用的备用服务。'
            '请在保存前核对折后金额和商品匹配。',
        action: '确认发送',
      );
      if (!confirmed || !mounted) return;
      final prior = await widget.service.prices('');
      final productIds = _products.map((product) => product.id).toSet();
      final candidates = [
        for (final product in _products)
          {
            'id': product.id,
            'name': product.name,
            'specification': product.specification,
            'aliases':
                prior
                    .where((row) => row['product_id'] == product.id)
                    .map((row) => rowText(row, 'label'))
                    .where((label) => label.isNotEmpty)
                    .toSet()
                    .take(6)
                    .toList(),
          },
      ];
      final source = text.toLowerCase();
      int relevance(HouseholdRow row) {
        final names = [
          row['name'] as String,
          ...(row['aliases'] as List<String>),
        ];
        return names
            .where(
              (name) =>
                  name.trim().isNotEmpty && source.contains(name.toLowerCase()),
            )
            .length;
      }

      candidates.sort((a, b) => relevance(b).compareTo(relevance(a)));
      final draft = await widget.service.extractReceipt(text, candidates);
      if (!mounted) return;
      final currency = rowText(draft, 'currency').toUpperCase();
      final lines = [
        for (final row in HouseholdAiService.rows(draft, 'lines'))
          _PriceLineEditor(
            row,
            currency: currency,
            suggested:
                productIds.contains(row['product_id'])
                    ? row['product_id'] as String
                    : null,
          ),
      ];
      final oldLines = _lines;
      setState(() {
        _store.text = rowText(draft, 'store');
        _date.text = rowText(draft, 'purchase_date', limit: 10);
        _currency.text = currencyMinorDigits(currency) == null ? '' : currency;
        _total.text = moneyText(draft['total_minor'], currency);
        _lines = lines;
      });
      WidgetsBinding.instance.addPostFrameCallback((_) {
        for (final line in oldLines) {
          line.dispose();
        }
      });
    } on ReceiptRecognitionException catch (error) {
      if (mounted) householdNotice(context, error.message);
    } on FormatException catch (error) {
      if (mounted) householdNotice(context, error.message);
    } catch (error) {
      if (mounted) householdNotice(context, aiFailureMessage(error));
    } finally {
      if (asset != null) {
        try {
          await widget.service.discardDraft(asset);
        } catch (_) {
          if (mounted) householdNotice(context, receiptCleanupWarning);
        }
      }
    }
  }

  Future<void> _match(_PriceLineEditor line) async {
    final selected = await showSearch<String>(
      context: context,
      delegate: _ProductSearch(_products),
      query: '',
    );
    if (selected != null && mounted) {
      setState(() => line.productId = selected.isEmpty ? null : selected);
    }
  }

  Future<void> _save() async {
    if (_submission == null) {
      if (!_form.currentState!.validate()) return;
      final currency = _currency.text.trim().toUpperCase();
      final total = parseMoney(_total.text, currency)!;
      final sum = _lines.fold(
        0,
        (sum, line) => sum + parseMoney(line.net.text, currency)!,
      );
      if (sum != total) {
        final lineTotal = moneyText(sum, currency);
        householdNotice(
          context,
          lineTotal.isEmpty
              ? '商品折后实付合计超出金额上限。'
              : '商品折后实付合计 $lineTotal，与小票实付 ${moneyText(total, currency)} 不一致。',
        );
        return;
      }
      final confirmed = await confirmHousehold(
        context,
        title: '保存采购价格',
        body:
            '将记录 ${_store.text.trim()} 的 ${_lines.length} 项商品，'
            '合计 $currency ${moneyText(total, currency)}。'
            '如需补充库存，可使用小票批量入库。',
        action: '保存价格',
      );
      if (!confirmed || !mounted) return;
      _submission = {
        'id': _id,
        'store': _store.text.trim(),
        'purchase_date': _date.text.trim(),
        'currency': currency,
        'total_minor': total,
        'lines': [
          for (final line in _lines)
            {
              'label': line.label.text.trim(),
              'specification': line.specification.text.trim(),
              'quantity': int.tryParse(line.quantity.text.trim()),
              'net_minor': parseMoney(line.net.text, currency),
              'discount_minor': parseMoney(line.discount.text, currency) ?? 0,
              'product_id': line.productId,
            },
        ],
      };
    }
    setState(() => _busy = true);
    try {
      await widget.service.saveReceipt(_submission!);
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
      if (mounted) householdNotice(context, '保存结果未确认，可重试同一张小票。');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    String? requiredText(String? text) =>
        text?.trim().isNotEmpty == true ? null : '请输入内容';
    String? amount(String? text) =>
        parseMoney(text ?? '', _currency.text) == null
            ? '请输入符合币种精度的金额'
            : null;
    const numeric = TextInputType.numberWithOptions(decimal: true);
    return PopScope(
      canPop: !_busy,
      child: Scaffold(
        appBar: AppBar(title: const Text('核对采购价格')),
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
                      if (!widget.startWithPhoto)
                        TextButton.icon(
                          onPressed: () async {
                            setState(() => _busy = true);
                            try {
                              await _scan();
                            } finally {
                              if (mounted) setState(() => _busy = false);
                            }
                          },
                          icon: const Icon(Icons.receipt_long_outlined),
                          label: const Text('从小票提取价格'),
                        ),
                      householdField(_store, '门店', validator: requiredText),
                      householdField(
                        _date,
                        '采购日期（YYYY-MM-DD）',
                        maxLength: 10,
                        validator:
                            (value) =>
                                validateHouseholdDate(value, required: true),
                      ),
                      householdField(
                        _currency,
                        '币种（如 CNY）',
                        maxLength: 3,
                        validator:
                            (value) =>
                                currencyMinorDigits(value ?? '') != null
                                    ? null
                                    : '请输入有效的币种代码',
                      ),
                      householdField(
                        _total,
                        '小票实付合计',
                        maxLength: 10,
                        keyboardType: numeric,
                        validator: amount,
                      ),
                      for (final line in _lines)
                        Column(
                          key: ObjectKey(line),
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            const Divider(),
                            Align(
                              alignment: Alignment.centerRight,
                              child: IconButton(
                                tooltip: '移除商品',
                                onPressed:
                                    _lines.length < 2
                                        ? null
                                        : () => setState(() {
                                          _lines.remove(line);
                                          WidgetsBinding.instance
                                              .addPostFrameCallback(
                                                (_) => line.dispose(),
                                              );
                                        }),
                                icon: const Icon(Icons.remove_circle_outline),
                              ),
                            ),
                            householdField(
                              line.label,
                              '小票商品名',
                              validator: requiredText,
                            ),
                            if (line.suggested != null &&
                                line.productId == null)
                              TextButton(
                                onPressed:
                                    () => setState(
                                      () => line.productId = line.suggested,
                                    ),
                                child: Text(
                                  '采用建议 · ${_productLabel(line.suggested!)}',
                                ),
                              ),
                            TextButton(
                              onPressed:
                                  _products.isEmpty ? null : () => _match(line),
                              child: Text(
                                line.productId == null
                                    ? '关联家庭商品（可选）'
                                    : _productLabel(line.productId!),
                              ),
                            ),
                            householdField(line.specification, '规格（可选）'),
                            householdField(
                              line.quantity,
                              '数量（件，称重可留空）',
                              maxLength: 4,
                              keyboardType: TextInputType.number,
                              validator: (value) {
                                final text = value!.trim();
                                if (text.isEmpty) return null;
                                final n = int.tryParse(text);
                                return n != null && n >= 1 && n <= 9999
                                    ? null
                                    : '请输入 1–9999 的整数';
                              },
                            ),
                            householdField(
                              line.net,
                              '该行折后实付',
                              maxLength: 10,
                              keyboardType: numeric,
                              validator: amount,
                            ),
                            householdField(
                              line.discount,
                              '该行优惠金额（可选）',
                              maxLength: 10,
                              keyboardType: numeric,
                              validator:
                                  (value) =>
                                      value!.trim().isEmpty
                                          ? null
                                          : amount(value),
                            ),
                          ],
                        ),
                      TextButton.icon(
                        onPressed:
                            _lines.length >= 30
                                ? null
                                : () => setState(
                                  () => _lines.add(_PriceLineEditor({})),
                                ),
                        icon: const Icon(Icons.add),
                        label: const Text('添加商品'),
                      ),
                    ],
                  ),
                ),
              FilledButton(
                onPressed: _busy ? null : _save,
                child: Text(_submission == null ? '核对并保存' : '重试保存'),
              ),
            ],
          ),
        ),
      ),
    );
  }

  String _productLabel(String id) {
    final product = _products.where((product) => product.id == id).firstOrNull;
    if (product == null) return '家庭商品不可用';
    return [
      product.name,
      product.brand,
      product.specification,
    ].whereType<String>().where((text) => text.trim().isNotEmpty).join(' · ');
  }
}

class _PriceLineEditor {
  _PriceLineEditor(HouseholdRow data, {this.suggested, String? currency})
    : label = TextEditingController(text: rowText(data, 'label')),
      specification = TextEditingController(
        text: rowText(data, 'specification'),
      ),
      quantity = TextEditingController(
        text: data['quantity'] is int ? '${data['quantity']}' : '',
      ),
      net = TextEditingController(text: moneyText(data['net_minor'], currency)),
      discount = TextEditingController(
        text: moneyText(data['discount_minor'], currency),
      );

  final TextEditingController label, specification, quantity, net, discount;
  final String? suggested;
  String? productId;

  void dispose() {
    for (final field in [label, specification, quantity, net, discount]) {
      field.dispose();
    }
  }
}

class _ProductSearch extends SearchDelegate<String> {
  _ProductSearch(this.products) : super(searchFieldLabel: '搜索家庭商品');
  final List<InventoryItem> products;

  @override
  List<Widget> buildActions(BuildContext context) => [
    IconButton(
      tooltip: '清空搜索',
      icon: const Icon(Icons.clear),
      onPressed: () => query = '',
    ),
  ];
  @override
  Widget buildLeading(BuildContext context) =>
      BackButton(onPressed: () => Navigator.of(context).pop());
  @override
  Widget buildResults(BuildContext context) => _results(context);
  @override
  Widget buildSuggestions(BuildContext context) => _results(context);

  Widget _results(BuildContext context) {
    final visible = products.where(
      (product) =>
          '${product.name} ${product.brand ?? ''} ${product.specification ?? ''}'
              .toLowerCase()
              .contains(query.trim().toLowerCase()),
    );
    return ListView(
      children: [
        ListTile(title: const Text('不关联商品'), onTap: () => close(context, '')),
        for (final product in visible.take(100))
          ListTile(
            title: Text(product.name),
            subtitle: Text(
              [
                product.brand,
                product.specification,
              ].whereType<String>().join(' · '),
            ),
            onTap: () => close(context, product.id),
          ),
      ],
    );
  }
}
