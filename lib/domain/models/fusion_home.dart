import 'dart:math' as math;

import 'nas_homeassistant_models.dart';

class FusionHome {
  FusionHome.fromJson(this.integrationId, Map<String, dynamic> json)
    : revision = json['revision'] as String,
      paired = json['paired'] == true,
      blocked = json['blocked'] == true,
      readers = Set<String>.from(json['readers'] as List? ?? const []),
      layout = Map<String, dynamic>.from(json['layout'] as Map),
      plan = OrbitPlan.tryParse(integrationId, json['plan']) {
    if (!RegExp(r'^fusion-[a-f0-9]{64}$').hasMatch(revision)) {
      throw const FormatException('Invalid Fusion revision');
    }
  }
  final String integrationId;
  final String revision;
  final bool paired;
  final bool blocked;
  final Set<String> readers;
  final Map<String, dynamic> layout;
  final OrbitPlan? plan;

  bool canPublish(List<NasHaEntity> members, {required bool batch}) {
    if (blocked || members.isEmpty || members.length > 150) return false;
    final occupied = {
      for (final row in layout.values)
        if (row is Map && row['published'] == true) row['group'],
    };
    final counts = <String, int>{};
    for (final item in members) {
      final row = layout[item.id];
      final group = item.groupId;
      if (item.integrationId != integrationId || item.revision != revision ||
          row is! Map || group == null || row['group'] != group ||
          row['hidden'] == true || occupied.contains(group)) {
        return false;
      }
      counts[group] = (counts[group] ?? 0) + 1;
      if (counts[group]! > 11) return false;
    }
    return batch || counts.length == 1;
  }

  bool publicationMatches(List<NasHaEntity> members, {required bool published, String? name}) {
    return members.every((item) {
      final row = layout[item.id];
      return item.integrationId == integrationId && row is Map &&
          (row['published'] == true) == published &&
          (!published || !blocked && row['hidden'] != true &&
              row['group'] == item.groupId && row['name'] == (name ?? item.cardName));
    });
  }

  List<NasHaEntity> apply(List<NasHaEntity> items, {bool includeRelatedMetadata = false}) {
    final arranged = [
      for (final item in items)
        if (item.integrationId == integrationId && layout[item.id] is Map<String, dynamic>)
          item.withFusion(layout[item.id] as Map<String, dynamic>, revision)
        else if (item.integrationId == integrationId && item.usesFusionLayout)
          item.withFusion(null, revision)
        else
          item,
    ];
    if (!includeRelatedMetadata) return arranged;

    final byDevice = <String, Map<String, NasHaEntity>>{};
    for (final row in arranged) {
      final device = row.deviceId;
      final group = row.groupId;
      if (row.integrationId == integrationId && device != null && group != null &&
          row.revision == revision) {
        byDevice.putIfAbsent(device, () => {})[group] = row;
      }
    }
    return arranged.map((row) {
      final groups = byDevice[row.deviceId];
      if (row.integrationId != integrationId || !row.managementOnly ||
          row.groupId != null || groups?.length != 1) {
        return row;
      }
      // Unmapped configuration/diagnostic rows follow a single known device
      // group in settings only. An explicit split stays ambiguous.
      final peer = groups!.values.single;
      return row.withFusion({
        'group': peer.groupId, 'name': peer.cardName, 'area': row.areaName,
        'hidden': row.hidden, 'published': row.published,
      }, revision);
    }).toList(growable: false);
  }
}

typedef Point3 = ({double x, double y, double z});
typedef OrbitPin = ({String key, Point3 point, String? lampId});
typedef Solid =
    ({List<Point3> vertices, double height, int color, double opacity});

class OrbitPlan {
  OrbitPlan._(
    this.revision,
    this.outline,
    this.solids,
    this.pins,
    this.angle,
    this.tilt,
    this.lighting,
  );
  final String revision;
  final List<Point3> outline;
  final List<Solid> solids;
  final List<OrbitPin> pins;
  final double angle;
  final double tilt;
  final List<double> lighting;

  static OrbitPlan? tryParse(String integration, Object? value) {
    if (value is! Map) return null;
    try {
      final model = value['model'] as Map;
      final solids = <Solid>[];
      double n(Object? v) {
        if (v is! num || !v.isFinite || v.abs() > 100000) {
          throw const FormatException();
        }
        return v.toDouble();
      }

      int color(dynamic s) {
        if (s is! String || !RegExp(r'^[0-9a-fA-F]{6}$').hasMatch(s)) {
          throw const FormatException();
        }
        return int.parse(s, radix: 16);
      }

      Point3 point(dynamic p, [double z = 0]) => (x: n(p[0]), y: n(p[1]), z: z);
      List rows(String key) => (model[key] as List?) ?? const [];
      void box(
        double x,
        double y,
        double z,
        double width,
        double depth,
        double height,
        int tint, [
        double opacity = 1,
      ]) {
        if (width < 0 || depth < 0 || height < 0) throw const FormatException();
        solids.add((
          vertices: [
            (x: x, y: y, z: z),
            (x: x + width, y: y, z: z),
            (x: x + width, y: y + depth, z: z),
            (x: x, y: y + depth, z: z),
          ],
          height: height,
          color: tint,
          opacity: opacity,
        ));
      }

      void beam(
        dynamic r,
        double w,
        double z,
        double h,
        int c, [
        double alpha = 1,
      ]) {
        final a = point(r);
        final b = point([r[2], r[3]]);
        final dx = b.x - a.x, dy = b.y - a.y;
        final length = math.sqrt(dx * dx + dy * dy);
        if (length == 0) return;
        final nx = -dy * w / (2 * length), ny = dx * w / (2 * length);
        solids.add((
          vertices: [
            (x: a.x - nx, y: a.y - ny, z: z),
            (x: b.x - nx, y: b.y - ny, z: z),
            (x: b.x + nx, y: b.y + ny, z: z),
            (x: a.x + nx, y: a.y + ny, z: z),
          ],
          height: h,
          color: c,
          opacity: alpha,
        ));
      }

      final outline = [for (final p in rows('outline')) point(p)];
      if (outline.length < 3 ||
          (model.values.whereType<List>().fold<int>(
                0,
                (sum, v) => sum + v.length,
              ) >
              4096)) {
        return null;
      }
      if (rows('slabs').isEmpty) {
        solids.add((
          vertices: [for (final p in outline) (x: p.x, y: p.y, z: -6.0)],
          height: 6.0,
          color: 0xecd6b7,
          opacity: 1.0,
        ));
      }
      for (final r in rows('slabs')) {
        box(
          n(r[0]),
          n(r[1]),
          -6,
          n(r[2]),
          n(r[3]),
          6,
          r[4] == 0
              ? 0xecd6b7
              : r[4] == 1
              ? 0xe2e7e6
              : 0xc7d3d6,
        );
      }
      for (final r in rows('walls')) {
        beam(r, 4.5, 0, 23, 0xfffaf0);
      }
      for (final r in rows('doors')) {
        beam(r, 1.6, 0, 20, 0xb8895e);
      }
      for (final type in ['windows', 'panes', 'glass']) {
        for (final r in rows(type)) {
          final h = type == 'windows' ? 22.0 : 48.0;
          beam(r, 1, 0, h, 0x86cedb, .38);
          beam(r, 1.3, h, 1, 0x506f75);
          for (final i in [0, 2]) {
            box(n(r[i]) - 1, n(r[i + 1]) - 1, 0, 2, 2, h, 0x58747c);
          }
        }
      }
      for (final r in rows('polygons')) {
        final points = r[0] as List;
        if (points.length < 3 || points.length > 64) return null;
        solids.add((
          vertices: [for (final p in points) point(p, n(r[1]))],
          height: n(r[2]),
          color: color(r[3]),
          opacity: n(r[4]).clamp(0, 1).toDouble(),
        ));
      }
      for (final r in rows('items')) {
        final x = n(r[1]),
            y = n(r[2]),
            z = n(r[3]),
            w = n(r[4]),
            d = n(r[5]),
            h = n(r[6]);
        if (r[0] == 'b') {
          box(x, y, z + .17, w, d, h, color(r[7]));
        } else if (r[0] == 'c') {
          solids.add((
            vertices: [
              for (final a in _circle)
                (x: x + w * a.$1, y: y + w * a.$2, z: z + .17),
            ],
            height: h,
            color: color(r[7]),
            opacity: 1.0,
          ));
        } else {
          return null;
        }
      }
      final pins = <OrbitPin>[];
      for (final pin in value['pins'] as List) {
        final pos = pin['point'] as List;
        final group = pin['group'] as String;
        if (group.isEmpty || ![2, 3].contains(pos.length)) continue;
        pins.add((
          key: '$integration/group/$group',
          point: point(pos, pos.length == 3 ? n(pos[2]) : 22),
          lampId: pin['lamp_id'] as String?,
        ));
      }
      if (pins.length > 256) return null;
      return OrbitPlan._(
        value['revision'] as String,
        outline,
        solids,
        pins,
        n(model['view'][0]),
        n(model['view'][1]).clamp(0, 1.39).toDouble(),
        rows('lighting').map(n).toList(),
      );
    } catch (_) {
      // Invalid geometry never takes down the independent device list.
      return null;
    }
  }

  static const _circle = [
    (1.0, 0.0),
    (.707, .707),
    (0.0, 1.0),
    (-.707, .707),
    (-1.0, 0.0),
    (-.707, -.707),
    (0.0, -1.0),
    (.707, -.707),
  ];
}
