"""HA event subscription, per-source write serialization and readback."""

import asyncio
from dataclasses import dataclass
from datetime import timedelta
import logging

from homeassistant.config_entries import SIGNAL_CONFIG_ENTRY_CHANGED
from homeassistant.core import Context, callback
from homeassistant.helpers.dispatcher import async_dispatcher_connect
from homeassistant.helpers.entity_registry import EVENT_ENTITY_REGISTRY_UPDATED
from homeassistant.helpers.event import async_track_state_change_event, async_track_time_interval

from .accessories import COLOR_KEYS, TEMPERATURE_KEYS, action, color_values, read_value, validate_target
from .mapping import CLIMATE_TARGETS, UNSAFE, check_conflicts, dimmable, light_profile, resolve

_LOGGER = logging.getLogger(__name__)
TIMEOUT = 8
INVALID = (ValueError, KeyError, TypeError, OverflowError)


@dataclass
class Binding:
    char: object
    key: str
    ref: dict
    writable: bool
    fault: object
    device: dict
    confirmed: object = None


class Coordinator:
    def __init__(self, hass, config):
        self.hass = hass
        self.config = config
        self.devices = {r['id']: d for d in config['devices'] for r in d['sources']}
        self.bindings = {}
        self.locks = {}
        self.tasks = set()
        self.subscriptions = []
        self.closed = False
        self.blocked = False
        self.storage_failed = False
        self.by_entity = {}
        self.cancel_states = None
        self.pending = {}
        self.changed = asyncio.Event()
        self.light_batch = {}
        self.temperature_batch = {}
        self.last_climate_mode = {}

    def bind(self, service, key, ref, writable=False, fault=None):
        char = service.get_characteristic(key)
        acc = char.broker
        path = (acc.aid, acc.iid_manager.get_iid(char))
        binding = Binding(char, key, ref, writable, fault, self.devices[ref['id']])
        self.bindings[path] = binding
        self.locks.setdefault(ref["id"], asyncio.Lock())
        if writable:
            char.setter_callback = lambda value: self.request(binding, value)

    def attach(self):
        check_conflicts(self.hass, self.config)
        self._subscribe()
        self.subscriptions.extend([
            self.hass.bus.async_listen(EVENT_ENTITY_REGISTRY_UPDATED, self._registry_changed),
            async_dispatcher_connect(self.hass, SIGNAL_CONFIG_ENTRY_CHANGED, self._entry_changed),
            async_track_time_interval(self.hass, self.refresh_all, timedelta(seconds=30)),
        ])
        self.refresh_all()

    def _subscribe(self):
        if self.cancel_states:
            self.cancel_states()
        self.by_entity.clear()
        for binding in self.bindings.values():
            try:
                entity = resolve(self.hass, binding.ref)
            except ValueError:
                continue
            self.by_entity.setdefault(entity, []).append(binding)
        self.cancel_states = async_track_state_change_event(
            self.hass, list(self.by_entity), self._state_changed
        ) if self.by_entity else None

    @callback
    def _registry_changed(self, event):
        if self.closed:
            return
        if (self.blocked or event.data.get("entity_id") in self.by_entity
                or event.data.get("old_entity_id") in self.by_entity):
            self._subscribe()
            self.refresh_all()

    @callback
    def _entry_changed(self, change, entry):
        if entry.domain == "homekit":
            self.refresh_all()

    @callback
    def _state_changed(self, event):
        if self.closed:
            return
        for binding in self.by_entity.get(event.data["entity_id"], ()):
            self.refresh(binding)
        self.changed.set()

    @callback
    def refresh_all(self, now=None):
        if self.closed:
            return
        try:
            check_conflicts(self.hass, self.config)
            self.blocked = False
        except ValueError:
            if not self.blocked:
                _LOGGER.warning("Fusion paused. Check source identities and HomeKit filters")
            self.blocked = True
        for binding in self.bindings.values():
            self.refresh(binding)

    def _live_state(self, binding):
        if self.closed or self.blocked or self.storage_failed:
            raise ValueError
        entity = resolve(self.hass, binding.ref)
        state = self.hass.states.get(entity)
        if (not state or state.state in ("unknown", "unavailable")
                or state.attributes.get("restored") or UNSAFE.search(state.name)):
            raise ValueError
        return state

    def read(self, binding, *, for_write=False):
        state = self._live_state(binding)
        if for_write and binding.key == "TargetHeaterCoolerState":
            if state.state not in binding.device["ac"].get("modes", ["cool"]):
                # Validate live capabilities through Active even when the mode
                # has no HomeKit representation or the device is off.
                read_value(self.hass, binding.device, binding.ref["slot"], "Active",
                           state, binding.confirmed)
                return None
        if for_write and binding.key in ("RotationSpeed", "SwingMode"):
            read_value(self.hass, binding.device, binding.ref["slot"], "Active", state, None)
            try:
                return read_value(self.hass, binding.device, binding.ref["slot"],
                                  binding.key, state, binding.confirmed)
            except INVALID:
                return None
        if binding.key == "TargetHeaterCoolerState" and state.state == "off":
            value = read_value(self.hass, binding.device, binding.ref["slot"], binding.key,
                               state, binding.confirmed)
            return CLIMATE_TARGETS.get(self.last_climate_mode.get(binding.ref["id"]), value)
        return read_value(self.hass, binding.device, binding.ref["slot"], binding.key,
                          state, binding.confirmed)

    def refresh(self, binding, *, notify=True):
        previous = binding.confirmed
        before = binding.char.value
        try:
            value = self.read(binding)
            binding.char.set_value(value, should_notify=notify)
            binding.confirmed = binding.char.value
            if binding.key == "TargetHeaterCoolerState":
                entity = resolve(self.hass, binding.ref)
                mode = self.hass.states.get(entity).state
                if mode != "off":
                    self.last_climate_mode[binding.ref["id"]] = mode
        except INVALID:
            binding.confirmed = None
        if binding.fault:
            binding.fault.set_value(int(binding.confirmed is None))
        if notify and previous is None and binding.confirmed is not None and before == binding.confirmed:
            # Recovery may have the same value as the last event before loss.
            binding.char.notify()

    def validate(self, binding, value):
        if not binding.writable or self.closed:
            raise ValueError
        check_conflicts(self.hass, self.config)
        self.read(binding, for_write=True)
        if binding.key == "Active" and value == 1:
            known = self.last_climate_mode.get(binding.ref["id"])
            if known in binding.device["ac"].get("modes", ["cool"]):
                return "set_hvac_mode", {"hvac_mode": known}
        return action(binding.device, binding.key, value, ref=binding.ref)

    def light_command(self, requested):
        """Validate all fields before combining power and styling into one HA call."""
        check_conflicts(self.hass, self.config)
        first, _ = next(iter(requested.values()))
        state = self._live_state(first)
        if state.state not in ("on", "off"):
            raise ValueError
        off = False
        args = {}
        color = {}
        for key, (binding, value) in requested.items():
            if not binding.writable or binding.ref != first.ref or key != binding.key:
                raise ValueError
            if key == "Brightness" and not dimmable(state):
                raise ValueError
            if key in COLOR_KEYS | {"ColorTemperature"} and light_profile(state) != binding.ref["light"]:
                raise ValueError
            service, params = action(binding.device, key, value, ref=binding.ref)
            if service == "turn_off":
                off = True
            if key in COLOR_KEYS:
                color[key] = value
            args.update(params)
        if off:
            return "turn_off", {}
        if color and "color_temp_kelvin" not in args:
            # Re-read the other coordinate under the source lock. Earlier
            # queued commands can change it after the initial validation.
            if not COLOR_KEYS.issubset(color):
                hue, saturation = color_values(state.attributes["hs_color"])
                color.setdefault("Hue", hue)
                color.setdefault("Saturation", saturation)
            args["hs_color"] = color_values((color["Hue"], color["Saturation"]))
        return "turn_on", args

    def light_confirmed(self, binding, service, args):
        state = self._live_state(binding)
        if state.state != service.removeprefix("turn_"):
            return False
        try:
            if "brightness_pct" in args:
                percent = read_value(self.hass, binding.device, "light", "Brightness", state, None)
                if percent != args["brightness_pct"]:
                    return False
            if "color_temp_kelvin" in args:
                mired = read_value(self.hass, binding.device, "light", "ColorTemperature", state, None)
                return mired == round(1_000_000 / args["color_temp_kelvin"])
            if "hs_color" in args:
                hue, saturation = color_values(state.attributes["hs_color"])
                target_hue, target_saturation = args["hs_color"]
                return (abs((hue - target_hue + 180) % 360 - 180) <= 1
                        and abs(saturation - target_saturation) <= 1)
            return True
        except INVALID:
            # A light may report power first and its new attributes later.
            return False

    def temperature_command(self, binding, requested_mode, values, *, expected_mode=None):
        if not binding.writable or self.closed:
            raise ValueError
        check_conflicts(self.hass, self.config)
        state = self._live_state(binding)
        # Active validates the registered profile without requiring a setpoint
        # from the mode the device is leaving.
        read_value(self.hass, binding.device, "climate", "Active", state, None)
        mode = requested_mode if requested_mode is not None else state.state
        if (expected_mode is not None and mode != expected_mode
                or mode not in binding.device["ac"].get("modes", ["cool"])):
            raise ValueError
        data = {}
        for key, value in values.items():
            single, field = TEMPERATURE_KEYS[key]
            _, args = action(binding.device, key, value)
            if mode != "heat_cool" and mode != single:
                raise ValueError
            data[field if mode == "heat_cool" else "temperature"] = args["temperature"]
        if mode == "heat_cool":
            for _, field in TEMPERATURE_KEYS.values():
                if field not in data:
                    data[field] = validate_target(binding.device["ac"], state.attributes[field])
            if data["target_temp_low"] > data["target_temp_high"]:
                raise ValueError
        return mode, data

    def temperature_confirmed(self, binding, mode, data):
        state = self._live_state(binding)
        return state.state == mode and all(state.attributes.get(k) == v for k, v in data.items())

    def has_pending_source(self, binding):
        return any(source == binding.ref["id"] for source, _ in self.pending)

    def request(self, binding, value):
        # pyhap writes the optimistic value before invoking this callback.
        source = binding.ref["id"]
        light = None
        if binding.ref["slot"] == "light":
            light = self.light_batch.get(source, {binding.key: (binding, value)})
        temperature = self.temperature_batch.get(source) if binding.key in TEMPERATURE_KEYS else None
        try:
            if len(self.tasks) >= 32:
                raise ValueError
            if light is not None:
                service, args = self.light_command(light)
            elif temperature is None:
                service, args = self.validate(binding, value)
            else:
                mode, data = self.temperature_command(binding, *temperature)
                service, args = "set_temperature", data
                if temperature[0] is not None:
                    args = {**data, "hvac_mode": mode}
        finally:
            self.refresh(binding, notify=False)
        if not service:
            return
        key = (source, "light" if light is not None else "temperature" if temperature is not None else binding.key)
        existing = self.pending.get(key)
        # A partial color and an explicit pair may currently look identical.
        intent = {k: v for k, (_, v) in light.items()} if light is not None else args
        if existing and existing[0] == intent and existing[1] == service:
            return
        if not self.has_pending_source(binding):
            if light is not None:
                if self.light_confirmed(binding, service, args):
                    return
            elif temperature is not None:
                if self.temperature_confirmed(binding, mode, data):
                    return
            elif self.read(binding, for_write=True) == value:
                return
        task = self.hass.async_create_task(
            self._execute(binding, value, light, temperature,
                          mode if temperature is not None else None), eager_start=False
        )
        self.tasks.add(task)
        self.pending[key] = (intent, service, task)

        def done(finished):
            self.tasks.discard(finished)
            if self.pending.get(key, (None, None, None))[2] is finished:
                self.pending.pop(key, None)

        task.add_done_callback(done)

    async def _execute(self, binding, value, light=None, temperature=None,
                       expected_mode=None):
        succeeded = False
        try:
            async with asyncio.timeout(TIMEOUT):
                async with self.locks[binding.ref["id"]]:
                    if light is not None:
                        service, args = self.light_command(light)
                        confirmed = lambda: self.light_confirmed(binding, service, args)
                    elif temperature is None:
                        service, args = self.validate(binding, value)
                        confirmed = lambda: self._value_confirmed(binding, value, args)
                    else:
                        mode, data = self.temperature_command(
                            binding, *temperature, expected_mode=expected_mode
                        )
                        service, args = "set_temperature", data
                        if temperature[0] is not None:
                            args = {**data, "hvac_mode": mode}
                        confirmed = lambda: self.temperature_confirmed(binding, mode, data)
                    entity = resolve(self.hass, binding.ref)
                    if confirmed():
                        succeeded = True
                        return
                    await self.hass.services.async_call(
                        entity.partition(".")[0], service, {"entity_id": entity, **args},
                        blocking=True, context=Context(),
                    )
                    while True:
                        self.changed.clear()
                        if confirmed():
                            succeeded = True
                            break
                        await self.changed.wait()
        except TimeoutError:
            _LOGGER.warning("Fusion command timed out awaiting source confirmation")
        except Exception:
            _LOGGER.warning("Fusion command rejected or unavailable")
        finally:
            if not self.closed:
                affected = [binding]
                if light is not None or temperature is not None:
                    affected = [item for item in self.bindings.values()
                                if item.ref["id"] == binding.ref["id"]]
                for item in affected:
                    previous = item.confirmed
                    self.refresh(item)
                    if (not succeeded and item.confirmed is not None and item.confirmed == previous
                            and (light is None or item.key in light)):
                        item.char.notify()

    def _value_confirmed(self, binding, value, args):
        actual = self.read(binding, for_write=True)
        return actual == value or (
            binding.key == "RotationSpeed" and actual is not None
            and action(binding.device, binding.key, actual)[1] == args
        )

    async def close(self):
        self.closed = True
        if self.cancel_states:
            self.cancel_states()
            self.cancel_states = None
        for unsubscribe in self.subscriptions:
            unsubscribe()
        self.subscriptions.clear()
        for task in self.tasks:
            task.cancel()
        await asyncio.gather(*self.tasks, return_exceptions=True)
