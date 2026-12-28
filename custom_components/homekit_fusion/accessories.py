"""Build one accessory per approved device. Only HA state may confirm a value."""

from pyhap.accessory import Accessory, Bridge

from .const import TITLE
from .mapping import climate_profile, number, sensor_value


class PrivateBridge(Bridge):
    def setup_message(self):
        """Pairing material belongs only on the authenticated admin panel."""


def build_tree(driver, identity, coordinator):
    bridge = PrivateBridge(driver, TITLE, iid_manager=identity.manager(1))
    bridge.set_info_service(manufacturer=TITLE, model="Fusion Bridge",
                            serial_number=identity.entry_id, firmware_revision="0.1.0")
    for config in coordinator.config["devices"]:
        group, refs = config["template"], config["sources"]
        aid = identity.accessory(config)
        name = config["name"]
        acc = Accessory(driver, name, aid=aid, iid_manager=identity.manager(aid))
        acc.set_info_service(manufacturer=TITLE, model=group, firmware_revision="0.1.0",
                             serial_number=f"{identity.entry_id}-{aid}")
        for ref in refs:
            slot = ref["slot"]
            if slot in ("power", "energy"):
                continue
            kind = {"light": "Lightbulb", "channels": "Switch", "temperature": "TemperatureSensor",
                    "humidity": "HumiditySensor", "outlet": "Outlet",
                    "climate": "HeaterCooler"}[slot]
            extra = ["Name"]
            if slot in ("temperature", "humidity"):
                extra.append("StatusFault")
            if ref["dimmable"]:
                extra.append("Brightness")
            if group == "climate":
                profile = config["ac"]
                extra.append("CoolingThresholdTemperature")
                if profile["speeds"]:
                    extra.append("RotationSpeed")
                if profile["swing"]:
                    extra.append("SwingMode")
            service = acc.add_preload_service(kind, chars=extra, unique_id=ref["id"])
            service.configure_char("Name", value=ref["name"])
            if slot in ("temperature", "humidity"):
                key = "CurrentTemperature" if slot == "temperature" else "CurrentRelativeHumidity"
                coordinator.bind(service, key, ref, fault=service.get_characteristic("StatusFault"))
            elif slot in ("channels", "outlet", "light"):
                coordinator.bind(service, "On", ref, writable=True)
                if ref["dimmable"]:
                    coordinator.bind(service, "Brightness", ref, writable=True)
                if slot == "outlet":
                    power = next(r for r in refs if r["slot"] == "power")
                    coordinator.bind(service, "OutletInUse", power)
            else:
                service.get_characteristic("TargetHeaterCoolerState").override_properties(
                    valid_values={"Cool": 2}
                )
                service.get_characteristic("CoolingThresholdTemperature").override_properties({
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
    if key == "Brightness":
        raw = number(state.attributes.get("brightness"))
        if not 0 <= raw <= 255:
            raise ValueError
        return round(raw / 255 * 100)
    if key == "On":
        if state.state not in ("off", "on"):
            raise ValueError
        return state.state == "on"
    profile = config["ac"]
    if state.state not in ("off", "cool") or climate_profile(hass, state) != profile:
        raise ValueError
    attrs = state.attributes
    if key == "Active":
        return int(state.state == "cool")
    if key == "TargetHeaterCoolerState":
        return 2
    if key == "CurrentHeaterCoolerState":
        if state.state == "off":
            return 0
        return {"idle": 1, "cooling": 3}[attrs["hvac_action"]]
    if key == "CurrentTemperature":
        temp = number(attrs["current_temperature"])
        if not -273.1 <= temp <= 1000:
            raise ValueError
        return temp
    if key == "CoolingThresholdTemperature":
        return validate_target(profile, attrs["temperature"])
    if key == "RotationSpeed":
        speeds = profile["speeds"]
        return round(100 * (speeds.index(attrs["fan_mode"]) + 1) / len(speeds))
    if key == "SwingMode":
        return {"off": 0, "on": 1}[attrs["swing_mode"]]
    raise ValueError


def action(config, key, value):
    """Validate the raw write before pyhap converts or clamps it."""
    if key in ("On", "Active", "SwingMode") and value not in (0, 1):
        raise ValueError
    if key == "On":
        return ("turn_on" if value else "turn_off"), {}
    if key == "Brightness":
        if not number(value).is_integer() or not 1 <= value <= 100:
            raise ValueError
        return "turn_on", {"brightness_pct": int(value)}
    if key == "Active":
        return "set_hvac_mode", {"hvac_mode": "cool" if value else "off"}
    if key == "TargetHeaterCoolerState" and value == 2:
        # The sole mode is fixed. Power is controlled by Active.
        return None, {}
    if key == "CoolingThresholdTemperature":
        return "set_temperature", {"temperature": validate_target(config["ac"], value)}
    if key == "RotationSpeed":
        speeds = config["ac"]["speeds"]
        if not 0 < number(value) <= 100:
            raise ValueError
        index = max(0, round(value * len(speeds) / 100) - 1)
        return "set_fan_mode", {"fan_mode": speeds[index]}
    if key == "SwingMode":
        return "set_swing_mode", {"swing_mode": "on" if value else "off"}
    raise ValueError
