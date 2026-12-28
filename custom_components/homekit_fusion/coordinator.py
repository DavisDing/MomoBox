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

from .accessories import action, read_value
from .mapping import UNSAFE, check_conflicts, resolve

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

    def read(self, binding, *, for_write=False):
        if self.closed or self.blocked or self.storage_failed:
            raise ValueError
        entity = resolve(self.hass, binding.ref)
        state = self.hass.states.get(entity)
        if (not state or state.state in ("unknown", "unavailable")
                or state.attributes.get("restored") or UNSAFE.search(state.name)):
            raise ValueError
        # Off lights can omit brightness or retain the last level. Neither
        # confirms a turn_on request. Normal reads still require a real value.
        if for_write and binding.key == "Brightness":
            if state.state == "off" and binding.ref["dimmable"]:
                return None
            if state.state != "on":
                raise ValueError
        return read_value(self.hass, binding.device, binding.ref["slot"], binding.key,
                          state, binding.confirmed)

    def refresh(self, binding, *, notify=True):
        previous = binding.confirmed
        before = binding.char.value
        try:
            value = self.read(binding)
            binding.char.set_value(value, should_notify=notify)
            binding.confirmed = binding.char.value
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
        return action(binding.device, binding.key, value)

    def request(self, binding, value):
        # pyhap writes the optimistic value before invoking this callback.
        try:
            if len(self.tasks) >= 32:
                raise ValueError
            service, args = self.validate(binding, value)
        finally:
            self.refresh(binding, notify=False)
        if not service:
            return
        key = (binding.ref["id"], binding.key)
        existing = self.pending.get(key)
        if existing and existing[0] == args and existing[1] == service:
            return
        if not existing and self.read(binding, for_write=True) == value:
            return
        task = self.hass.async_create_task(self._execute(binding, value), eager_start=False)
        self.tasks.add(task)
        self.pending[key] = (args, service, task)

        def done(finished):
            self.tasks.discard(finished)
            if self.pending.get(key, (None, None, None))[2] is finished:
                self.pending.pop(key, None)

        task.add_done_callback(done)

    async def _execute(self, binding, value):
        try:
            async with asyncio.timeout(TIMEOUT):
                async with self.locks[binding.ref["id"]]:
                    service, args = self.validate(binding, value)
                    entity = resolve(self.hass, binding.ref)
                    if self.read(binding, for_write=True) == value:
                        return
                    await self.hass.services.async_call(
                        entity.partition(".")[0], service, {"entity_id": entity, **args},
                        blocking=True, context=Context(),
                    )
                    while True:
                        self.changed.clear()
                        actual = self.read(binding, for_write=True)
                        if actual == value or (
                            binding.key == "RotationSpeed"
                            and action(binding.device, binding.key, actual)[1] == args
                        ):
                            break
                        await self.changed.wait()
        except TimeoutError:
            _LOGGER.warning("Fusion command timed out awaiting source confirmation")
        except Exception:
            _LOGGER.warning("Fusion command rejected or unavailable")
        finally:
            if not self.closed:
                previous = binding.confirmed
                self.refresh(binding)
                if (binding.confirmed is not None and binding.confirmed == previous
                        and binding.confirmed != value):
                    binding.char.notify()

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
