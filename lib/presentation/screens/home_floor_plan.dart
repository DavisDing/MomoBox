part of 'smart_home_screen.dart';

class _FloorPreview extends StatelessWidget {
  const _FloorPreview({required this.plan, required this.onOpen});
  final OrbitPlan plan;
  final VoidCallback onOpen;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return MomoCard(
      onTap: onOpen,
      color: theme.colorScheme.surfaceContainer,
      margin: EdgeInsets.zero,
      borderRadius: 20,
      child: Row(
        children: [
          Flexible(
            flex: 2,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('3D 户型图', style: theme.textTheme.titleMedium),
                const SizedBox(height: 60),
                Wrap(
                  spacing: 6,
                  children: [
                    Text(
                      plan.pins.isEmpty ? '查看全屋' : '全屋控制',
                      style: theme.textTheme.labelLarge,
                    ),
                    const Icon(Icons.open_in_full_rounded, size: 18),
                  ],
                ),
              ],
            ),
          ),
          const SizedBox(width: 6),
          Expanded(
            flex: 3,
            child: SizedBox(
              height: 154,
              child: LayoutBuilder(
                builder:
                    (_, b) => RepaintBoundary(
                      child: CustomPaint(
                        painter: _OrbitPainter(
                          _Camera(
                            plan,
                            b.biggest,
                            plan.angle,
                            plan.tilt,
                            1,
                            Offset.zero,
                          ),
                        ),
                      ),
                    ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// This route shares the home tab's refresh timer and never owns device state.
class HomeFloorPlanScreen extends ConsumerWidget {
  const HomeFloorPlanScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final home = ref.watch(smartHomeControllerProvider);
    final plan = home.fusion?.plan;
    final keys = plan?.pins.map((p) => p.key).toSet() ?? <String>{};
    final cards = {
      for (final d in home.devices)
        if (keys.contains(d.cardKey)) d.cardKey: d,
    };
    return Scaffold(
      appBar: AppBar(
        title: const Text('3D 户型图'),
        centerTitle: true,
        actions: [
          IconButton(
            tooltip: '刷新户型',
            onPressed:
                home.isLoading || home.isCommandLoading
                    ? null
                    : ref.read(smartHomeControllerProvider.notifier).refresh,
            icon: const Icon(Icons.refresh),
          ),
        ],
      ),
      body: SafeArea(
        child:
            plan == null
                ? const Center(child: Text('当前没有可查看的户型图'))
                : _OrbitViewer(
                  key: ValueKey((home.haAddress, home.fusion!.integrationId, plan.revision)),
                  plan: plan,
                  cards: cards,
                  home: home,
                ),
      ),
    );
  }
}

class _OrbitViewer extends ConsumerStatefulWidget {
  const _OrbitViewer({
    super.key,
    required this.plan,
    required this.cards,
    required this.home,
  });
  final OrbitPlan plan;
  final Map<String, SmartDevice> cards;
  final SmartHomeState home;
  @override
  ConsumerState<_OrbitViewer> createState() => _OrbitViewerState();
}

class _OrbitViewerState extends ConsumerState<_OrbitViewer> {
  late double angle = widget.plan.angle, tilt = widget.plan.tilt;
  double zoom = 1, initialZoom = 1, initialAngle = 0;
  Offset pan = Offset.zero;
  String? selected;
  Set<String>? choices;
  bool rotate = false;

  @override
  void didUpdateWidget(_OrbitViewer oldWidget) {
    super.didUpdateWidget(oldWidget);
    Set<(String, String, bool)> bindings(_OrbitViewer view, String key) {
      final targets = view.cards[key]?.functions.map((f) => f.id).toSet();
      return {
        for (final row in view.home.entities)
          if (row.cardKey == key && targets?.contains(row.target) == true)
            (row.id, row.target, view.home.accessDeniedEntityIds.contains(row.target)),
      };
    }
    bool changed(String key) {
      final before = bindings(oldWidget, key);
      final after = bindings(widget, key);
      return after.isEmpty || before.length != after.length || !before.containsAll(after);
    }
    if (selected != null && changed(selected!)) selected = null;
    if (choices?.any(changed) == true) choices = null;
  }

  void reset() => setState(() {
    angle = widget.plan.angle;
    tilt = widget.plan.tilt;
    pan = Offset.zero;
    zoom = 1;
    rotate = false;
    choices = null;
  });

  void select(String? key) => setState(() {
    selected = key;
    choices = null;
  });

  @override
  Widget build(BuildContext context) {
    final card = widget.cards[selected];
    final lit = widget.home.litFloorPins;
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    return PopScope(
      canPop: card == null && choices == null,
      onPopInvokedWithResult: (popped, _) {
        if (!popped && mounted) select(null);
      },
      child: LayoutBuilder(
        builder: (context, box) {
          final wide = box.maxWidth > box.maxHeight && box.maxWidth >= 600;
          final map = Column(
            children: [
              Expanded(
                child: LayoutBuilder(
                  builder: (context, b) {
                    final camera = _Camera(
                      widget.plan,
                      b.biggest,
                      angle,
                      tilt,
                      zoom,
                      pan,
                    );
                    final clusters = <Offset, List<SmartDevice>>{};
                    final activePins = <Offset>{};
                    for (final pin in widget.plan.pins) {
                      final item = widget.cards[pin.key];
                      if (item == null) continue;
                      final p = camera.screen(pin.point);
                      final near =
                          clusters.keys
                              .where((k) => (k - p).distance < 46)
                              .firstOrNull;
                      final center = near ?? p;
                      final group = clusters.putIfAbsent(center, () => []);
                      if (pin.lampId != null ? lit.contains(pin) : item.isOn && item.isReachable) {
                        activePins.add(center);
                      }
                      if (!group.contains(item)) group.add(item);
                    }
                    return ClipRect(
                      child: Stack(
                        fit: StackFit.expand,
                        children: [
                          GestureDetector(
                            behavior: HitTestBehavior.opaque,
                            onScaleStart: (_) {
                              initialZoom = zoom;
                              initialAngle = angle;
                            },
                            onScaleUpdate:
                                (d) => setState(() {
                                  zoom = (initialZoom * d.scale).clamp(
                                    .65,
                                    5.0,
                                  );
                                  if (rotate && d.pointerCount == 1) {
                                    angle += d.focalPointDelta.dx * .012;
                                    tilt = (tilt - d.focalPointDelta.dy * .01)
                                        .clamp(.18, 1.39);
                                  } else {
                                    if (d.pointerCount > 1) {
                                      angle = initialAngle + d.rotation;
                                    }
                                    final next = pan + d.focalPointDelta;
                                    pan = Offset(
                                      next.dx.clamp(
                                        -b.maxWidth * zoom / 2,
                                        b.maxWidth * zoom / 2,
                                      ),
                                      next.dy.clamp(
                                        -b.maxHeight * zoom / 2,
                                        b.maxHeight * zoom / 2,
                                      ),
                                    );
                                  }
                                }),
                            child: RepaintBoundary(
                              child: CustomPaint(
                                painter: _OrbitPainter(
                                  camera,
                                  lit: lit,
                                ),
                              ),
                            ),
                          ),
                          for (final entry in clusters.entries)
                            Positioned(
                              left: entry.key.dx - 23,
                              top: entry.key.dy - 23,
                              child: _pin(entry.value, colors, activePins.contains(entry.key)),
                            ),
                        ],
                      ),
                    );
                  },
                ),
              ),
              Row(
                children: [
                  IconButton(
                    tooltip: '复位',
                    onPressed: reset,
                    icon: const Icon(Icons.center_focus_strong),
                  ),
                  IconButton(
                    tooltip: rotate ? '切换平移' : '切换旋转',
                    isSelected: rotate,
                    onPressed: () => setState(() => rotate = !rotate),
                    icon: Icon(
                      rotate ? Icons.open_with : Icons.threed_rotation,
                    ),
                  ),
                  const Spacer(),
                  IconButton(
                    tooltip: '缩小',
                    onPressed:
                        () => setState(() => zoom = math.max(.65, zoom / 1.25)),
                    icon: const Icon(Icons.remove),
                  ),
                  IconButton(
                    tooltip: '放大',
                    onPressed:
                        () => setState(() => zoom = math.min(5, zoom * 1.25)),
                    icon: const Icon(Icons.add),
                  ),
                ],
              ),
              SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                padding: const EdgeInsets.symmetric(horizontal: 12),
                child: Row(
                  children: [
                    for (final item in widget.cards.values)
                      Padding(
                        padding: const EdgeInsets.only(right: 8),
                        child: ChoiceChip(
                          selected: item == card,
                          showCheckmark: false,
                          label: Text(item.name, semanticsLabel: _description(item)),
                          onSelected: (v) => select(v ? item.cardKey : null),
                        ),
                      ),
                  ],
                ),
              ),
              const SizedBox(height: 8),
            ],
          );
          return Flex(
            direction: wide ? Axis.horizontal : Axis.vertical,
            children: [
              Expanded(flex: 3, child: map),
              if (choices != null)
                Expanded(
                  flex: 2,
                  child: Material(
                    color: colors.surfaceContainerLow,
                    borderRadius: BorderRadius.circular(22),
                    child: ListView(
                      children: [
                        ListTile(
                          title: const Text('选择设备'),
                          trailing: IconButton(
                            tooltip: '关闭',
                            icon: const Icon(Icons.close),
                            onPressed: () => select(null),
                          ),
                        ),
                        for (final item in widget.cards.values)
                          if (choices!.contains(item.cardKey))
                            ListTile(
                              leading: Icon(_deviceIcon(item)),
                              title: Text(item.name),
                              subtitle: Text(item.statusText),
                              onTap: () => select(item.cardKey),
                            ),
                      ],
                    ),
                  ),
                )
              else if (card != null)
                Expanded(
                  flex: 2,
                  child: Material(
                    color: colors.surfaceContainerLow,
                    borderRadius: BorderRadius.circular(22),
                    child: _devicePanel(
                      context,
                      ref,
                      widget.home,
                      card,
                      () => select(null),
                      embedded: true,
                    ),
                  ),
                ),
            ],
          );
        },
      ),
    );
  }

  String _description(SmartDevice item) {
    final writable = item.functions.any((f) => f.isReachable &&
        !widget.home.accessDeniedEntityIds.contains(f.id) &&
        widget.home.entities.any((e) => e.target == f.id && e.isControllable));
    return '${item.room}，${item.name}，${item.statusText}，${writable ? "可控制" : "只读"}';
  }

  Widget _pin(List<SmartDevice> items, ColorScheme colors, bool on) {
    final active = items.any((d) => d.cardKey == selected);
    final label = items.map(_description).join('；');
    return Tooltip(
      message: label,
      child: Material(
        shape: CircleBorder(
          side: BorderSide(
            color: active ? colors.primary : colors.surface,
            width: active ? 3 : 1,
          ),
        ),
        elevation: 3,
        color: on ? const Color(0xffffe4a1) : colors.surface,
        child: InkWell(
          customBorder: const CircleBorder(),
          onTap: () {
            if (items.length == 1) {
              select(items.single.cardKey);
              return;
            }
            setState(() {
              selected = null;
              choices = items.map((d) => d.cardKey).toSet();
            });
          },
          child: SizedBox.square(
            dimension: 46,
            child: Center(
              child:
                  items.length > 1
                      ? Text(
                        '${items.length}',
                        style: TextStyle(
                          color: on ? Colors.black87 : colors.onSurface,
                        ),
                      )
                      : Icon(
                        items.first.functions.any((f) => f.isReachable)
                            ? _deviceIcon(items.first)
                            : Icons.cloud_off,
                        color: on ? Colors.black87 : colors.primary,
                        size: 22,
                      ),
            ),
          ),
        ),
      ),
    );
  }
}

// Project both mesh vertices and pins through exactly the same transform.
class _Camera {
  _Camera(this.plan, this.size, this.yaw, this.pitch, this.zoom, this.pan) {
    final corners = plan.outline.map(raw);
    final bounds = corners
        .map((p) => Rect.fromPoints(p, p))
        .reduce((a, b) => a.expandToInclude(b));
    final elevation = plan.solids.fold<double>(
      0,
      (h, s) => math.max(h, s.height + s.vertices.first.z),
    );
    final top = elevation * math.cos(pitch);
    origin = bounds.center - Offset(0, top / 2);
    scale =
        math.min(
          size.width / math.max(1, bounds.width),
          size.height / math.max(1, bounds.height + top + 6),
        ) *
        .89 *
        zoom;
  }
  final OrbitPlan plan;
  final Size size;
  final double yaw, pitch, zoom;
  final Offset pan;
  late final double scale;
  late final Offset origin;
  late final double c = math.cos(yaw),
      s = math.sin(yaw),
      up = math.cos(pitch),
      down = math.sin(pitch);
  double depth(Point3 p) => p.x * s + p.y * c;
  Offset raw(Point3 p) => Offset(p.x * c - p.y * s, depth(p) * down - p.z * up);
  Offset screen(Point3 p) => size.center(pan) + (raw(p) - origin) * scale;
}

class _OrbitPainter extends CustomPainter {
  _OrbitPainter(this.cam, {this.lit = const {}});
  final Set<OrbitPin> lit;
  final _Camera cam;
  @override
  bool shouldRepaint(_OrbitPainter old) =>
      lit.length != old.lit.length || !lit.containsAll(old.lit) ||
      cam.plan.revision != old.cam.plan.revision ||
      cam.yaw != old.cam.yaw ||
      cam.pitch != old.cam.pitch ||
      cam.zoom != old.cam.zoom ||
      cam.pan != old.cam.pan;

  @override
  void paint(Canvas canvas, Size size) {
    final brush = Paint()..isAntiAlias = true;
    final shadow =
        Path()..addPolygon(cam.plan.outline.map(cam.screen).toList(), true);
    canvas.drawShadow(shadow, const Color(0x66423626), 8, false);
    final faces = <({double z, Path path, Color color})>[];
    for (final solid in cam.plan.solids) {
      final base = solid.vertices;
      final color = Color(
        0xff000000 | solid.color,
      ).withValues(alpha: solid.opacity);
      final upper = [
        for (final p in base) (x: p.x, y: p.y, z: p.z + solid.height),
      ];
      final top = upper.map(cam.screen).toList();
      final floor = base.map(cam.screen).toList();
      final depth = base.map(cam.depth).reduce((a, b) => a + b) / base.length;
      final height = upper.first.z;
      // Draw floor slabs below furniture even when the slab spans a whole room.
      final layer = height <= 0 ? -1e9 : depth * cam.up + height * cam.down;
      for (var i = 0; i < base.length; i++) {
        final j = (i + 1) % base.length;
        final dx = top[j].dx - top[i].dx;
        final dy = top[j].dy - top[i].dy;
        if (dx >= 0) continue;
        final tint =
            Color.lerp(
              color,
              Colors.black.withValues(alpha: solid.opacity),
              dy > 0 ? 0.21 : 0.12,
            )!;
        faces.add((
          z: layer - .001,
          path: Path()..addPolygon([floor[i], floor[j], top[j], top[i]], true),
          color: tint,
        ));
      }
      faces.add((z: layer, path: Path()..addPolygon(top, true), color: color));
    }
    faces.sort((a, b) => a.z.compareTo(b.z));
    for (final face in faces) {
      canvas.drawPath(face.path, brush..color = face.color);
    }
    if (lit.isNotEmpty) {
      for (final pin in lit) {
        final center = cam.screen(pin.point);
        final radius = math.min(size.shortestSide * .4, 40.0 * cam.scale);
        if (radius <= 0) continue;
        final glow =
            Paint()
              ..shader = const RadialGradient(
                colors: [Color(0x66ffcf61), Color(0x00ffcf61)],
              ).createShader(Rect.fromCircle(center: center, radius: radius));
        canvas.drawCircle(center, radius, glow);
      }
    }
  }
}
