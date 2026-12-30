"""Build one accessory per approved device. Only HA state may confirm a value."""

from pyhap.accessory import Accessory, Bridge

from .const import TITLE, VERSION
from .mapping import CLIMATE_SWING_ENABLED, CLIMATE_TARGETS, climate_profile, light_profile, number, sensor_value

COLOR_KEYS = frozenset({"Hue", "Saturation"})
TEMPERATURE_KEYS = {
    "CoolingThresholdTemperature": ("cool", "target_temp_high"),
    "HeatingThresholdTemperature": ("heat", "target_temp_low"),
}


def mired_range(light):
    low, high = light["kelvin"]
    return round(1_000_000 / high), round(1_000_000 / low)


def color_values(values):
    hue, saturation = map(number, values)
    if not 0 <= hue <= 360 or not 0 <= saturation <= 100:
        raise ValueError
    return hue, saturation


class PrivateBridge(Bridge):
    def setup_message(self):
        """Pairing material belongs only on the authenticated admin panel."""


def build_tree(driver, identity, coordinator):
    bridge = PrivateBridge(driver, TITLE, iid_manager=identity.manager(1))
    bridge.set_info_service(manufacturer=TITLE, model="Fusion Bridge",
                            serial_number=identity.entry_id, firmware_revision=VERSION)
    for config in coordinator.config["devices"]:
        group, refs = config["template"], config["sources"]
        aid = identity.accessory(config)
        name = config["name"]
        acc = Accessory(driver, name, aid=aid, iid_manager=identity.manager(aid))
        acc.set_info_service(manufacturer=TITLE, model=group, firmware_revision=VERSION,
                             serial_number=f"{identity.entry_id}-{aid}")
        for ref in refs:
            slot = ref["slot"]
            if slot in ("power", "energy"):
                continue
            kind = {"light": "Lightbulb", "channels": "Switch", "temperature": "TemperatureSensor",
                    "humidity": "HumiditySensor", "outlet": "Outlet",
                    "climate": "HeaterCooler"}[slot]
            if slot == "outlet" and "idle_w" not in config:
                kind = "Switch"
            extra = ["Name"]
            if slot in ("temperature", "humidity"):
                extra.append("StatusFault")
            if ref["dimmable"]:
                extra.append("Brightness")
            light = ref.get("light", {})
            if light.get("color"):
                extra.extend(["Hue", "Saturation"])
            if "kelvin" in light:
                extra.append("ColorTemperature")
            targets = {}
            if group == "climate":
                profile = config["ac"]
                modes = profile.get("modes", ["cool"])
                targets = {("Auto" if mode == "heat_cool" else mode.title()): CLIMATE_TARGETS[mode]
                           for mode in modes}
                if "Cool" in targets or "heat_cool" in modes:
                    extra.append("CoolingThresholdTemperature")
                if "Heat" in targets or "heat_cool" in modes:
                    extra.append("HeatingThresholdTemperature")
                if profile["speeds"]:
                    extra.append("RotationSpeed")
                if profile["swing"]:
                    extra.append("SwingMode")
            service = acc.add_preload_service(kind, chars=extra, unique_id=ref["id"])
            service.configure_char("Name", value=ref["name"])
            if "kelvin" in light:
                low, high = mired_range(light)
                char = service.get_characteristic("ColorTemperature")
                char.override_properties({"minValue": low, "maxValue": high})
            if slot in ("temperature", "humidity"):
                key = "CurrentTemperature" if slot == "temperature" else "CurrentRelativeHumidity"
                coordinator.bind(service, key, ref, fault=service.get_characteristic("StatusFault"))
            elif slot in ("channels", "outlet", "light"):
                coordinator.bind(service, "On", ref, writable=True)
                if slot == "light":
                    for key in extra[1:]:
                        coordinator.bind(service, key, ref, writable=True)
                if kind == "Outlet":
                    power = next(r for r in refs if r["slot"] == "power")
                    coordinator.bind(service, "OutletInUse", power)
            else:
                service.get_characteristic("TargetHeaterCoolerState").override_properties(
                    valid_values=targets
                )
                for key in ("CoolingThresholdTemperature", "HeatingThresholdTemperature"):
                    if key in extra:
                        service.get_characteristic(key).override_properties({
                            "minValue": profile["min"], "maxValue": profile["max"],
                            "minStep": profile["step"],
                        })
                for key in ("CurrentTemperature", "CurrentHeaterCoolerState"):
                    coordinator.bind(service, key, ref)
                for key in ["Active", "TargetHeaterCoolerState", *extra[1:]]:
                    coordinator.bind(service, key, ref, writable=True)
        bridge.add_accessory(acc)
    return bridge


def validate_target(profile, value):
    value = number(value)
    if (not profile["min"] <= value <= profile["max"]
            or not round(value / profile["step"], 6).is_integer()):
        raise ValueError
    return value


def read_value(hass, config, slot, key, state, previous):
    if slot in ("temperature", "humidity"):
        return sensor_value(slot, state)
    if slot == "power":
        watts = sensor_value(slot, state)
        if watts >= config["active_w"]:
            return True
        if watts <= config["idle_w"]:
            return False
        if previous is None:
            raise ValueError
        return previous
    if key == "ColorTemperature":
        value = number(state.attributes["color_temp_kelvin"])
        low, high = light_profile(state)["kelvin"]
        if not low <= value <= high:
            raise ValueError
        return round(1_000_000 / value)
    if key in COLOR_KEYS:
        if not light_profile(state).get("color"):
            raise ValueError
        hue, saturation = color_values(state.attributes["hs_color"])
        return saturation if key == "Saturation" else hue
    if key == "Brightness":
        raw = number(state.attributes.get("brightness"))
        if not 0 <= raw <= 255:
            raise ValueError
        return max(1, round(raw / 255 * 100)) if raw else 0
    if key == "On":
        if state.state not in ("off", "on"):
            raise ValueError
        return state.state == "on"
    profile = {"modes": ["cool"], **config["ac"]}
    live = climate_profile(hass, state)
    if (state.state not in state.attributes.get("hvac_modes", [])
            or not set(profile["modes"]).issubset(live["modes"])
            or any(profile[k] != live[k] for k in profile if k != "modes")):
        raise ValueError
    attrs = state.attributes
    if key == "Active":
        return int(state.state != "off")
    if key == "TargetHeaterCoolerState":
        if state.state == "off":
            return CLIMATE_TARGETS["cool" if "cool" in profile["modes"] else profile["modes"][0]]
        if state.state not in profile["modes"]:
            raise ValueError
        return CLIMATE_TARGETS[state.state]
    if key == "CurrentHeaterCoolerState":
        if state.state == "off":
            return 0
        return {"off": 0, "idle": 1, "heating": 2, "cooling": 3}[attrs["hvac_action"]]
    if key == "CurrentTemperature":
        temp = number(attrs["current_temperature"])
        if not -273.1 <= temp <= 1000:
            raise ValueError
        return temp
    if key in TEMPERATURE_KEYS:
        mode, field = TEMPERATURE_KEYS[key]
        if state.state == "heat_cool":
            return validate_target(profile, attrs[field])
        if state.state != mode:
            raise ValueError
        return validate_target(profile, attrs["temperature"])
    if key == "RotationSpeed":
        speeds = profile["speeds"]
        return round(100 * (speeds.index(attrs["fan_mode"]) + 1) / len(speeds))
    if key == "SwingMode":
        mode = attrs["swing_mode"]
        if mode not in attrs["swing_modes"]:
            raise ValueError
        if mode == "off":
            return 0
        if mode in CLIMATE_SWING_ENABLED:
            return 1
    raise ValueError


def action(config, key, value, *, ref=None):
    """Validate the raw write before pyhap converts or clamps it."""
    if key in ("On", "Active", "SwingMode") and value not in (0, 1):
        raise ValueError
    if key == "On":
        return ("turn_on" if value else "turn_off"), {}
    if key == "Brightness":
        value = number(value)
        if not value.is_integer() or not 0 <= value <= 100:
            raise ValueError
        if value == 0:
            return "turn_off", {}
        return "turn_on", {"brightness_pct": int(value)}
    if key == "ColorTemperature":
        value = number(value)
        light = ref["light"]
        minimum, maximum = mired_range(light)
        if not value.is_integer() or not minimum <= value <= maximum:
            raise ValueError
        low, high = light["kelvin"]
        return "turn_on", {"color_temp_kelvin": max(low, min(high, round(1_000_000 / value)))}
    if key in COLOR_KEYS:
        if isinstance(value, tuple):
            return "turn_on", {"hs_color": color_values(value)}
        limit = 360 if key == "Hue" else 100
        if not 0 <= number(value) <= limit:
            raise ValueError
        return None, {}
    if key == "Active":
        modes = config["ac"].get("modes", ["cool"])
        return "set_hvac_mode", {"hvac_mode": ("cool" if "cool" in modes else modes[0]) if value else "off"}
    if key == "TargetHeaterCoolerState":
        if isinstance(value, bool) or not isinstance(value, (int, float)):
            raise ValueError
        modes = config["ac"].get("modes", ["cool"])
        mode = next((m for m in modes if CLIMATE_TARGETS[m] == value), None)
        if mode is None:
            raise ValueError
        return "set_hvac_mode", {"hvac_mode": mode}
    if key in TEMPERATURE_KEYS:
        return "set_temperature", {"temperature": validate_target(config["ac"], value)}
    if key == "RotationSpeed":
        speeds = config["ac"]["speeds"]
        if not 0 < number(value) <= 100:
            raise ValueError
        index = max(0, round(value * len(speeds) / 100) - 1)
        return "set_fan_mode", {"fan_mode": speeds[index]}
    if key == "SwingMode":
        return "set_swing_mode", {"swing_mode": config["ac"].get("swing_on", "on") if value else "off"}
    raise ValueError
