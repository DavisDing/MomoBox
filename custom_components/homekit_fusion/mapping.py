"""Compile a small, explicitly approved set of registry references."""

from ipaddress import IPv4Address, IPv4Network
import math
import re

from homeassistant.components.climate import ClimateEntityFeature
from homeassistant.helpers import device_registry as dr, entity_registry as er
from homeassistant.helpers.entityfilter import FILTER_SCHEMA

from .const import GROUPS, SLOTS, TEMPLATES, TITLE

PRIVATE = tuple(IPv4Network(cidr) for cidr in ("10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16"))
UNSAFE = re.compile(
    r"reset|restore|factory|reboot|restart|firmware|format|update|lock|camera|"
    r"alarm|heater|heat_|kettle|gas_|(?<![a-z])door|garage|pump|valve|cooking|"
    r"重置|恢复|复位|重启|升级|门锁|摄像|监控|侦测|追踪|加热|保温|烧水|暖风|养生壶|电水壶|燃气|报警|车库|阀门",
    re.I,
)
UNITS = {"temperature": ("°C", "°F"), "humidity": ("%",),
         "power": ("W", "kW"), "energy": ("Wh", "kWh")}


class Invalid(ValueError):
    """Safe key for the translated configuration error."""


def number(value):
    if isinstance(value, bool):
        raise ValueError
    result = float(value)
    if not math.isfinite(result):
        raise ValueError
    return result


def sensor_value(slot, state):
    attrs = state.attributes
    unit = attrs.get("unit_of_measurement")
    if attrs.get("device_class") != slot or unit not in UNITS[slot]:
        raise ValueError
    value = number(state.state)
    if slot == "temperature":
        if unit == "°F":
            value = (value - 32) / 1.8
        if not -273.1 <= value <= 1000:
            raise ValueError
    elif slot == "humidity":
        if not 0 <= value <= 100:
            raise ValueError
    elif value < 0:
        raise ValueError
    elif unit == "kW":
        value *= 1000
    elif unit == "Wh":
        value /= 1000
    return number(value)


def climate_profile(hass, state):
    """Only a Celsius single-setpoint AC. Never expose heating or auto mode."""
    attrs = state.attributes
    features = int(attrs.get("supported_features", 0))
    modes = attrs.get("hvac_modes", [])
    lo, hi = number(attrs.get("min_temp")), number(attrs.get("max_temp"))
    step = number(attrs.get("target_temp_step"))
    if (hass.config.units.temperature_unit != "°C"
            or not {"cool", "off"}.issubset(modes)
            or not features & ClimateEntityFeature.TARGET_TEMPERATURE
            or features & (ClimateEntityFeature.TARGET_HUMIDITY
                           | ClimateEntityFeature.TARGET_TEMPERATURE_RANGE)
            or not 10 <= lo < hi <= 35 or step not in (0.1, 0.5, 1)
            or not round(lo / step, 6).is_integer()
            or not round(hi / step, 6).is_integer()):
        raise Invalid("unsupported")
    speeds = []
    if features & ClimateEntityFeature.FAN_MODE:
        speeds = [v for v in ("low", "medium", "high") if v in attrs.get("fan_modes", [])]
    swing = bool(features & ClimateEntityFeature.SWING_MODE
                 and {"on", "off"}.issubset(attrs.get("swing_modes", [])))
    return {"min": lo, "max": hi, "step": step,
            "speeds": speeds if len(speeds) > 1 else [], "swing": swing}


def eligible(entry, slot):
    if (not entry or entry.domain != SLOTS[slot] or entry.hidden_by
            or entry.disabled_by or entry.entity_category):
        return False
    labels = (entry.entity_id, entry.name, entry.original_name, entry.translation_key)
    return not UNSAFE.search(" ".join(str(x) for x in labels if x))


def device_allowed(hass, entry):
    if not entry.device_id:
        return True
    device = dr.async_get(hass).async_get(entry.device_id)
    if not device or device.disabled_by:
        return False
    if entry.domain not in ("light", "switch"):
        return True
    labels = [getattr(device, key, None) for key in ("name", "name_by_user", "model")]
    return not UNSAFE.search(" ".join(str(x) for x in labels if x))


def resolve(hass, ref):
    """A reused entity_id must not inherit a grant. Renames keep their registry ID."""
    entry = er.async_get(hass).async_get(ref["id"])
    if (not eligible(entry, ref["slot"]) or not device_allowed(hass, entry) or entry.id != ref["id"]
            or entry.device_id != ref["device"] or entry.config_entry_id != ref["config"]
            or entry.platform != ref["platform"]):
        raise Invalid("source_changed")
    return entry.entity_id


def check_conflicts(hass, config):
    sources = {resolve(hass, ref) for ref in config["sources"]}
    if (sources.intersection(config.get("exclude", ()))
            or any(r["id"] in config.get("denied", ()) for r in config["sources"])):
        raise Invalid("excluded")
    if len(sources) != len(config["sources"]):
        raise Invalid("duplicate")
    for bridge in hass.config_entries.async_entries("homekit"):
        if bridge.disabled_by or getattr(bridge, "source", None) == "ignore":
            continue
        options = {**bridge.data, **bridge.options}
        if options.get("port") == config["port"] or options.get("name") == TITLE:
            raise Invalid("conflict")
        try:
            includes = FILTER_SCHEMA(options.get("filter", {}))
            linked = {v for values in options.get("entity_config", {}).values()
                      for k, v in values.items() if k.startswith("linked_") and isinstance(v, str)}
            if any(includes(src) or src in linked for src in sources):
                raise Invalid("conflict")
            # Native fans and humidifiers can link same-device sensors even
            # when the sensor itself is absent from the inclusion filter.
            for ref in config["sources"]:
                if ref["slot"] not in ("temperature", "humidity") or not ref["device"]:
                    continue
                for sibling in er.async_entries_for_device(er.async_get(hass), ref["device"]):
                    if (sibling.domain == "fan" or
                            (sibling.domain == "humidifier" and ref["slot"] == "humidity")):
                        if includes(sibling.entity_id):
                            raise Invalid("conflict")
        except Invalid:
            raise
        except Exception:
            raise Invalid("conflict") from None


def network(form):
    try:
        ip = IPv4Address(form["address"])
        raw_port = number(form["port"])
        if not raw_port.is_integer():
            raise Invalid("network")
        port = int(raw_port)
        if not any(ip in subnet for subnet in PRIVATE) or not 1024 <= port <= 65535:
            raise Invalid("network")
    except (KeyError, TypeError, ValueError, OverflowError):
        raise Invalid("network") from None
    return {"address": str(ip), "port": port}


def compile_config(hass, form):
    result = network(form)
    result["sources"] = []
    template = form.get("template", "auto")
    mixed = template == "mixed"
    if template != "auto" and template not in TEMPLATES:
        raise Invalid("unsupported")
    registry = er.async_get(hass)
    for slot in SLOTS:
        selected = form.get(slot)
        if not selected:
            continue
        ids = selected if slot == "channels" else [selected]
        if slot == "channels" and (not isinstance(ids, list) or not (1 if mixed else 2) <= len(ids) <= 8):
            raise Invalid("channels")
        for entity_id in ids:
            if not isinstance(entity_id, str) or "." not in entity_id:
                raise Invalid("source_changed")
            entry = registry.async_get(entity_id)
            state = hass.states.get(entity_id)
            if (not eligible(entry, slot) or not device_allowed(hass, entry)
                    or not state or state.attributes.get("restored")
                    or UNSAFE.search(state.name)):
                raise Invalid("source_changed")
            try:
                if slot in UNITS:
                    sensor_value(slot, state)
                elif slot == "climate":
                    result["ac"] = climate_profile(hass, state)
                    if state.state not in ("off", "cool"):
                        raise Invalid("unsupported")
                    current = number(state.attributes.get("current_temperature"))
                    target = number(state.attributes.get("temperature"))
                    ac = result["ac"]
                    if (not -273.1 <= current <= 1000
                            or not ac["min"] <= target <= ac["max"]
                            or not round(target / ac["step"], 6).is_integer()):
                        raise Invalid("unsupported")
                elif state.state not in ("off", "on"):
                    raise Invalid("unsupported")
            except (TypeError, ValueError, OverflowError):
                raise Invalid("unsupported") from None
            result["sources"].append({
                "slot": slot, "id": entry.id, "device": entry.device_id,
                "platform": entry.platform, "config": entry.config_entry_id,
                "name": state.name[:48],
                "dimmable": slot == "light" and bool(
                    set(state.attributes.get("supported_color_modes") or ())
                    - {"onoff", "unknown"}
                ),
            })
    slots = {ref["slot"] for ref in result["sources"]}
    if (not slots or (not mixed and ("temperature" in slots) != ("humidity" in slots))
            or ("power" in slots) != ("outlet" in slots)
            or ("energy" in slots and "outlet" not in slots)):
        raise Invalid("incomplete")
    if template != "auto" and not slots.issubset(TEMPLATES[template]):
        raise Invalid("incomplete")
    for group in ("environment", "outlet"):
        devices = {r["device"] for r in result["sources"]
                   if r["slot"] in GROUPS[group] and r["device"]}
        if len(devices) > 1:
            raise Invalid("mismatch")
    if "outlet" in slots:
        try:
            low, high = number(form.get("idle_w")), number(form.get("active_w"))
            if not 0 <= low < high:
                raise ValueError
            result.update(idle_w=low, active_w=high)
        except (ValueError, TypeError, OverflowError):
            raise Invalid("threshold") from None
    devices = []
    groups = GROUPS if template == "auto" else {template: TEMPLATES[template]}
    for kind, fields in groups.items():
        refs = [ref for ref in result["sources"] if ref["slot"] in fields]
        if not refs:
            continue
        name = form.get("name") or {"environment": "Indoor Climate",
                                    "channels": "Switches"}.get(kind, refs[0]["name"])
        if not isinstance(name, str) or not name.strip() or len(name) > 48 or not name.isprintable():
            raise Invalid("incomplete")
        device = {"template": kind, "name": name.strip(), "sources": refs}
        if kind == "outlet":
            device.update(idle_w=result["idle_w"], active_w=result["active_w"])
        if kind == "climate":
            device["ac"] = result["ac"]
        device["anchor"] = min(ref["id"] for ref in refs if ref["slot"] not in ("power", "energy"))
        devices.append(device)
    if len(devices) > 1 and form.get("name"):
        raise Invalid("incomplete")
    return assemble(hass, result, devices, form.get("exclude", []))


def assemble(hass, connection, devices, exclude):
    if not 1 <= len(devices) <= 100 or not isinstance(exclude, list):
        raise Invalid("incomplete")
    if any(not isinstance(item, str) or not re.fullmatch(r"[a-z0-9_]+\.[a-z0-9_]+", item)
           for item in exclude):
        raise Invalid("source_changed")
    registry = er.async_get(hass)
    denied = sorted({entry.id for item in exclude if (entry := registry.async_get(item))})
    result = {**network(connection), "devices": devices, "exclude": sorted(set(exclude)),
              "denied": denied, "sources": [ref for item in devices for ref in item["sources"]]}
    check_conflicts(hass, result)
    return result
