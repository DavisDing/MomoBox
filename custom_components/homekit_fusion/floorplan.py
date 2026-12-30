"""Read geometry only. Never ship Lovelace templates, links or actions."""
import math
import re
from collections import Counter
from hashlib import sha256
import json


def digest(value):
    return sha256(json.dumps(value, sort_keys=True, allow_nan=False,
                             separators=(",", ":")).encode()).hexdigest()


def numeric(row, length):
    if not isinstance(row, list) or len(row) != length or not all(
        type(n) in (int, float) and abs(n) <= 100000 and math.isfinite(n) for n in row
    ):
        raise ValueError
    return row


def color(value):
    if not isinstance(value, str) or not re.fullmatch("#?[0-9a-fA-F]{6}", value):
        raise ValueError
    return value.removeprefix("#")


def geometry(plan, card):
    model = {}
    for key, size in (("outline", 2), ("slabs", 5), ("walls", 4), ("windows", 4),
                      ("doors", 4), ("glass", 4), ("panes", 4)):
        model[key] = [numeric(row, size) for row in plan.get(key, [])]
    if len(model["outline"]) < 3:
        raise ValueError
    model["items"] = []
    for row in plan.get("items", []):
        if row[0] not in ("b", "c"):
            raise ValueError
        model["items"].append([row[0], *numeric(row[1:-1], 6), color(row[-1])])
    model["polygons"] = []
    for points, z, height, tint, *opacity in plan.get("polygons", []):
        alpha = numeric(opacity or [1], 1)[0]
        if not 0 <= alpha <= 1:
            raise ValueError
        if not 3 <= len(points) <= 64:
            raise ValueError
        model["polygons"].append([[numeric(p, 2) for p in points],
                                  *numeric([z, height], 2), color(tint), alpha])
    angles = plan.get("presets", card.get("presets", {})).get("all", ["", -.34, .66])
    model["view"] = numeric(angles[1:3], 2)
    lighting = plan.get("lighting", card.get("lighting"))
    if isinstance(lighting, list) and len(lighting) == 7:
        model["lighting"] = numeric(lighting, 7)
    if sum(len(v) for v in model.values()) > 4096 or len(json.dumps(model)) > 262144:
        raise ValueError
    return model


def walk(node, depth=0):
    if depth > 12:
        return
    if isinstance(node, dict):
        yield node
        for key in ("cards", "sections", "card", "entities", "elements"):
            yield from walk(node.get(key), depth + 1)
    elif isinstance(node, list):
        for child in node:
            yield from walk(child, depth + 1)


def targets(path, views, target):
    if not isinstance(target, str):
        return set()
    if re.fullmatch(r"[a-z_]+\.[a-z0-9_]+", target):
        return {target}
    matches = [v for v in views if v.get("path") and target == f'/{path}/{v["path"]}']
    if len(matches) != 1:
        return set()
    result = set()
    for card in walk(matches[0]):
        if isinstance(card.get("entity"), str):
            result.add(card["entity"])
        for item in card.get("entities", []):
            if isinstance(item, str):
                result.add(item)
    return result


def project(path, views, card, rows, diagnostic_refs):
    plan = card["plan"]
    model = geometry(plan, card)
    links = card.get("targets", plan.get("targets", {}))
    devices = [row for row in plan.get("devices", [])
               if isinstance(row, list) and len(row) in (3, 4) and isinstance(row[0], str)]
    names = Counter(row[0] for row in devices)
    pins = []
    for row in devices:
        key = row[0]
        if names[key] != 1:
            continue
        try:
            point = numeric(row[1:], len(row) - 1)
            target = card.get("fusion_targets", {}).get(key, links.get(key))
            refs = targets(path, views, target or key)
        except (TypeError, ValueError, AttributeError):
            continue
        # Device detail views often include their registered maintenance controls.
        refs.difference_update(diagnostic_refs)
        if not refs or not refs.issubset(rows):
            continue
        groups = {rows[k]["group"] for k in refs}
        visible = sorted(k for k in refs if not rows[k]["hidden"])
        if len(groups) != 1 or not visible:
            continue
        lamp = card.get("lamp", plan.get("lamp"))
        if len(refs) == 1 and visible[0].startswith("light."):
            lamp = visible[0]
        pins.append({"group": groups.pop(), "refs": visible, "point": point,
                     "lamp_ref": lamp if lamp in visible and lamp.startswith("light.") else ""})
    if len(pins) > 256:
        return None
    return {"model": model, "pins": pins, "revision": digest([model, pins])}


async def read_plan(hass, rows):
    from homeassistant.components.lovelace.const import LOVELACE_DATA
    from homeassistant.exceptions import HomeAssistantError
    from homeassistant.helpers import entity_registry

    data = hass.data.get(LOVELACE_DATA)
    if data is None:
        return None
    found = []
    for key, dashboard in list(data.dashboards.items()):
        try:
            config = await dashboard.async_load(False)
            views = config.get("views", [])
            for view in views:
                for card in walk(view):
                    if card.get("type") == "custom:home-orbit-3d":
                        found.append((key or "lovelace", views, card))
        except (HomeAssistantError, OSError, ValueError, TypeError, AttributeError, LookupError):
            continue
    # Never guess between two homes. Explicitly pin a source if necessary.
    chosen = [item for item in found if item[2].get("fusion_source") is True] or found
    if len(chosen) != 1:
        return None
    diagnostics = {
        row.entity_id for row in entity_registry.async_get(hass).entities.values()
        if row.entity_category is not None
    }
    return project(*chosen[0], rows, diagnostics)
