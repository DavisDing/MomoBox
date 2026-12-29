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
from .mapping import CLIMATE_TARGETS, UNSAFE, check_conflicts, light_profile, resolve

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
        self.color_batch = {}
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
        if for_write and binding.key in COLOR_KEYS | {"ColorTemperature"}:
            if light_profile(state) != binding.ref.get("light"):
                raise ValueError
            try:
                if state.state == "on":
                    if binding.key in COLOR_KEYS:
                        return color_values(state.attributes["hs_color"])
                    return read_value(self.hass, binding.device, binding.ref["slot"],
                                      binding.key, state, binding.confirmed)
            except INVALID:
                pass
            return None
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
        # Only use zero to confirm an explicit off write. Normal reads still
        # show a reported brightness independently of the power state.
        if for_write and binding.key == "Brightness":
            if state.state == "off" and binding.ref["dimmable"]:
                return 0
            if state.state != "on":
                raise ValueError
            return max(1, read_value(self.hass, binding.device, binding.ref["slot"],
                                     binding.key, state, binding.confirmed))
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

    def color_target(self, binding, requested):
        actual = self.read(binding, for_write=True)
        if actual is None and not COLOR_KEYS.issubset(requested):
            # An off light may retain its last real color. Never invent the
            # missing coordinate or treat a retained value as write readback.
            entity = resolve(self.hass, binding.ref)
            actual = color_values(self.hass.states.get(entity).attributes["hs_color"])
        return color_values((requested.get("Hue", actual and actual[0]),
                             requested.get("Saturation", actual and actual[1])))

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
        requested_color = None
        temperature = self.temperature_batch.get(binding.ref["id"]) if binding.key in TEMPERATURE_KEYS else None
        try:
            if binding.key in COLOR_KEYS:
                if batch := self.color_batch.get(binding.ref["id"]):
                    key, requested = batch
                    if key != binding.key:
                        return
                    value = requested
                else:
                    requested_color = {binding.key: value}
                    value = self.color_target(binding, requested_color)
            if len(self.tasks) >= 32:
                raise ValueError
            if temperature is None:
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
        key = (binding.ref["id"], "color" if binding.key in COLOR_KEYS
               else "temperature" if temperature is not None else binding.key)
        existing = self.pending.get(key)
        # A partial color and an explicit pair can have the same preview
        # while an earlier write is still waiting for confirmation.
        intent = requested_color if requested_color is not None else args
        if existing and existing[0] == intent and existing[1] == service:
            return
        pending_mode_change = binding.ref["slot"] == "climate" and self.has_pending_source(binding)
        if not existing and not pending_mode_change and (
                self.temperature_confirmed(binding, mode, data) if temperature is not None
                else self.read(binding, for_write=True) == value):
            return
        task = self.hass.async_create_task(
            self._execute(binding, value, requested_color, temperature,
                          mode if temperature is not None else None), eager_start=False
        )
        self.tasks.add(task)
        self.pending[key] = (intent, service, task)

        def done(finished):
            self.tasks.discard(finished)
            if self.pending.get(key, (None, None, None))[2] is finished:
                self.pending.pop(key, None)

        task.add_done_callback(done)

    async def _execute(self, binding, value, requested_color=None, temperature=None,
                       expected_mode=None):
        try:
            async with asyncio.timeout(TIMEOUT):
                async with self.locks[binding.ref["id"]]:
                    if requested_color is not None:
                        value = self.color_target(binding, requested_color)
                    if temperature is None:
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
                        return
                    await self.hass.services.async_call(
                        entity.partition(".")[0], service, {"entity_id": entity, **args},
                        blocking=True, context=Context(),
                    )
                    while True:
                        self.changed.clear()
                        if confirmed():
                            break
                        await self.changed.wait()
        except TimeoutError:
            _LOGGER.warning("Fusion command timed out awaiting source confirmation")
        except Exception:
            _LOGGER.warning("Fusion command rejected or unavailable")
        finally:
            if not self.closed:
                affected = [binding] if temperature is None else [
                    item for item in self.bindings.values()
                    if item.ref["id"] == binding.ref["id"]
                    and item.key in TEMPERATURE_KEYS.keys() | {"Active", "TargetHeaterCoolerState"}
                ]
                for item in affected:
                    previous = item.confirmed
                    self.refresh(item)
                    if (item.confirmed is not None and item.confirmed == previous
                            and (temperature is not None or item.confirmed != value)):
                        item.char.notify()

    def _value_confirmed(self, binding, value, args):
        actual = self.read(binding, for_write=True)
        return actual == value or (
            binding.key == "RotationSpeed" and actual is not None
            and action(binding.device, binding.key, actual)[1] == args
        ) or (
            binding.key in COLOR_KEYS and actual is not None
            and abs((actual[0] - value[0] + 180) % 360 - 180) <= 1
            and abs(actual[1] - value[1]) <= 1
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
