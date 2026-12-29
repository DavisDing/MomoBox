part of 'smart_home_screen.dart';

List<String> _deviceOptions(Object? value) => value is List
    ? value.whereType<String>().where((s) => s.trim().isNotEmpty).toSet().toList()
    : const [];

double? _finiteAttribute(Object? value) =>
    value is num && value.isFinite ? value.toDouble() : null;

(int, int)? _deviceColorTemp(Map<String, dynamic> attrs) {
  if (!_deviceOptions(attrs['supported_color_modes']).contains('color_temp')) {
    return null;
  }
  final low = _finiteAttribute(attrs['min_color_temp_kelvin'])?.ceil();
  final high = _finiteAttribute(attrs['max_color_temp_kelvin'])?.floor();
  return low != null && high != null && low >= 1000 && low < high && high <= 40000
      ? (low, high)
      : null;
}

(double, double)? _reportedLightColor(Object? value) {
  if (value is! List || value.length != 2) return null;
  final hue = _finiteAttribute(value[0]);
  final sat = _finiteAttribute(value[1]);
  return hue != null && sat != null && hue >= 0 && hue <= 360 && sat >= 0 && sat <= 100
      ? (hue, sat)
      : null;
}

class _DeviceOptionChips extends StatelessWidget {
  const _DeviceOptionChips({
    required this.label,
    required this.options,
    required this.selected,
    required this.onSelect,
    this.labels = const {},
  });

  final String label;
  final List<String> options;
  final Object? selected;
  final ValueChanged<String>? onSelect;
  final Map<String, String> labels;

  @override
  Widget build(BuildContext context) {
    if (options.isEmpty) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.only(top: 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(label, style: const TextStyle(fontSize: MomoTextSize.body, fontWeight: FontWeight.bold)),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 4,
            children: [
              for (final option in options)
                ChoiceChip(
                  label: Text(labels[option] ?? option),
                  selected: selected == option,
                  onSelected: onSelect == null
                      ? null
                      : (selected) {
                          if (selected) onSelect!(option);
                        },
                ),
            ],
          ),
        ],
      ),
    );
  }
}

class _LightTemperatureControl extends StatefulWidget {
  const _LightTemperatureControl({
    super.key,
    required this.low,
    required this.high,
    required this.value,
    required this.onSubmit,
  });

  final int low;
  final int high;
  final int? value;
  final ValueChanged<int>? onSubmit;

  @override
  State<_LightTemperatureControl> createState() => _LightTemperatureControlState();
}

class _LightTemperatureControlState extends State<_LightTemperatureControl> {
  double? _draft;

  @override
  Widget build(BuildContext context) {
    final value = widget.value;
    final reported = value != null && value >= widget.low && value <= widget.high
        ? value
        : null;
    return Padding(
      padding: const EdgeInsets.only(top: 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            _draft != null ? '色温 · ${_draft!.round()} K'
                : reported != null ? '色温 · $reported K' : '色温 · 未上报',
            style: const TextStyle(fontWeight: FontWeight.bold),
          ),
          if (widget.onSubmit != null)
            Slider(
              value: (_draft ?? reported ?? (widget.low + widget.high) / 2)
                  .clamp(widget.low, widget.high).toDouble(),
              min: widget.low.toDouble(),
              max: widget.high.toDouble(),
              semanticFormatterCallback: (value) => '色温 ${value.round()} K',
              onChanged: (value) => setState(() => _draft = value),
              onChangeEnd: (value) {
                setState(() => _draft = null);
                widget.onSubmit?.call(value.round());
              },
            ),
        ],
      ),
    );
  }
}

class _LightColorControl extends StatefulWidget {
  const _LightColorControl({super.key, required this.color, required this.onSubmit});

  final (double, double)? color;
  final void Function(double hue, double saturation)? onSubmit;

  @override
  State<_LightColorControl> createState() => _LightColorControlState();
}

class _LightColorControlState extends State<_LightColorControl> {
  double? _hue;
  double? _saturation;

  @override
  Widget build(BuildContext context) {
    final actual = widget.color;
    final hue = _hue ?? actual?.$1 ?? 0;
    final saturation = _saturation ?? actual?.$2 ?? 100;
    final draft = _hue != null || _saturation != null;
    final swatch = HSVColor.fromAHSV(1, hue, saturation / 100, 1).toColor();
    return Padding(
      padding: const EdgeInsets.only(top: 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            draft ? '颜色 · 待应用'
                : actual == null ? '颜色 · 未上报'
                : '颜色 · ${actual.$1.round()}° / ${actual.$2.round()}%',
            style: const TextStyle(fontWeight: FontWeight.bold),
          ),
          if (widget.onSubmit != null) ...[
            Text('色相 ${hue.round()}°'),
            Slider(
              value: hue, max: 360, activeColor: swatch,
              semanticFormatterCallback: (value) => '色相 ${value.round()} 度',
              onChanged: (value) => setState(() => _hue = value),
            ),
            Text('饱和度 ${saturation.round()}%'),
            Slider(
              value: saturation, max: 100, activeColor: swatch,
              semanticFormatterCallback: (value) => '饱和度 ${value.round()}%',
              onChanged: (value) => setState(() => _saturation = value),
            ),
            TextButton(
              onPressed: !draft ? null : () {
                setState(() { _hue = null; _saturation = null; });
                widget.onSubmit?.call(hue, saturation);
              },
              child: const Text('应用颜色'),
            ),
          ],
        ],
      ),
    );
  }
}
