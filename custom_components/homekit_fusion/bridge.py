"""Run HAP in HA's event loop without touching the built-in bridge."""

import asyncio
from io import StringIO
import logging

from pyhap.accessory_driver import AccessoryDriver
from pyhap.const import HAP_SERVER_STATUS
from pyhap.util import callback as hap_callback

from .accessories import COLOR_KEYS, TEMPERATURE_KEYS, build_tree
from .coordinator import Coordinator, INVALID
from .identity import Identity, atomic_write

_LOGGER = logging.getLogger(__name__)


class SharedAdvertiser:
    """pyhap owns its advertisement. HA owns the shared zeroconf transport."""

    def __init__(self, instance):
        self.async_register_service = instance.async_register_service
        self.async_unregister_service = instance.async_unregister_service
        self.async_update_service = instance.async_update_service

    async def async_close(self):
        """Only HA may close the shared instance."""


class FusionDriver(AccessoryDriver):
    """Persist the protocol state and the corresponding identifiers together."""

    def __init__(self, coordinator, identity, zc):
        config = coordinator.config
        super().__init__(
            loop=coordinator.hass.loop, address=config["address"], port=config["port"],
            persist_file=str(identity.path), async_zeroconf_instance=SharedAdvertiser(zc) if zc is not None else None,
            advertise=zc is not None, zeroconf_server=f"fusion-{identity.entry_id.lower()}.local.",
        )
        self.coordinator = coordinator
        self.identity = identity
        self.saves = set()
        self.save_lock = asyncio.Lock()
        self.failed = False
        if identity.hap:
            self.encoder.load_into(StringIO(identity.hap), self.state)
        # The standard add_accessory() creates a new file whenever it is missing.
        # Our locked envelope must be loaded and validated before building the tree.
        self.accessory = build_tree(self, identity, coordinator)
        if identity.hap:
            self.accessory.restore_accessory_state()

    def snapshot(self):
        stream = StringIO()
        self.encoder.persist(stream, self.state)
        return self.identity.snapshot(stream.getvalue())

    def persist(self):
        """Synchronous pyhap hook, used only before the listener opens."""
        atomic_write(self.identity.path, self.snapshot())

    @hap_callback
    def async_persist(self):
        task = self.coordinator.hass.async_create_task(self._save(self.snapshot()))
        self.saves.add(task)
        task.add_done_callback(self.saves.discard)

    async def _save(self, snapshot):
        async with self.save_lock:
            try:
                await self.coordinator.hass.async_add_executor_job(
                    atomic_write, self.identity.path, snapshot
                )
            except OSError:
                self.failed = True
                self.coordinator.storage_failed = True
                self.coordinator.refresh_all()
                _LOGGER.error("Fusion storage unavailable. Disable the bridge and restore state")

    def get_accessories(self, include_value=True):
        result = super().get_accessories(include_value)
        if include_value:
            # Replace cached pyhap defaults for unavailable characteristics only.
            for acc in result["accessories"]:
                for service in acc["services"]:
                    chars = service["characteristics"]
                    for index, char in enumerate(chars):
                        binding = self.coordinator.bindings.get((acc["aid"], char["iid"]))
                        if binding and (self.failed or binding.confirmed is None):
                            chars[index] = {**char, "value": None}
        return result

    def get_characteristics(self, char_ids):
        response = super().get_characteristics(char_ids)
        for item in response["characteristics"]:
            binding = self.coordinator.bindings.get((item["aid"], item["iid"]))
            if binding and (self.failed or binding.confirmed is None):
                item.pop("value", None)
                item["status"] = HAP_SERVER_STATUS.SERVICE_COMMUNICATION_FAILURE
        return response

    def set_characteristics(self, chars_query, client_addr):
        # Reject the whole batch before pyhap mutates any value or clamps a target.
        queries = chars_query["characteristics"]
        try:
            seen = set()
            colors = {}
            active_on = set()
            active_off = set()
            targets = {}
            powered_modes = {}
            temperatures = {}
            temperature_batch = {}
            temperature_keys = {}
            light_off = {}
            light_temp = set()
            light_details = set()
            for query in queries:
                if "value" not in query:
                    continue
                path = (query["aid"], query["iid"])
                if self.failed or path in seen:
                    raise ValueError
                seen.add(path)
                binding = self.coordinator.bindings.get(path)
                if binding is None:
                    char = self.accessory.get_characteristic(*path)
                    if getattr(char, "display_name", None) != "Identify":
                        raise ValueError
                else:
                    key, source = binding.key, binding.ref["id"]
                    if key in TEMPERATURE_KEYS:
                        _, values = temperatures.setdefault(source, (binding, {}))
                        values[key] = query["value"]
                        continue
                    _, args = self.coordinator.validate(binding, query["value"])
                    if key in COLOR_KEYS:
                        _, requested = colors.setdefault(source, (binding, {}))
                        requested[key] = query["value"]
                    if binding.ref["slot"] == "light":
                        if key in COLOR_KEYS | {"Brightness", "ColorTemperature"}:
                            light_details.add(source)
                        if key in ("On", "Brightness") and query["value"] == 0:
                            if source not in light_off or key == "On":
                                light_off[source] = key
                        if key == "ColorTemperature":
                            light_temp.add(source)
                    if key == "Active" and query["value"] == 1:
                        active_on.add(source)
                        powered_modes[source] = args["hvac_mode"]
                    if key == "Active" and query["value"] == 0:
                        active_off.add(source)
                    if key == "TargetHeaterCoolerState":
                        targets[source] = args["hvac_mode"]
            for source, (binding, values) in temperatures.items():
                if source in active_off:
                    raise ValueError
                mode = targets.get(source, powered_modes.get(source))
                self.coordinator.temperature_command(binding, mode, values)
                temperature_batch[source] = mode, values
                temperature_keys[source] = binding.key
            color_batch = {}
            for source, (binding, requested) in colors.items():
                if source in light_off or source in light_temp:
                    continue
                # Validate every write now, but only freeze an explicit pair.
                # Single coordinates need the latest readback under the source lock.
                target = self.coordinator.color_target(binding, requested)
                if COLOR_KEYS.issubset(requested):
                    color_batch[source] = binding.key, target
        except INVALID:
            return {"characteristics": [
                {"aid": q["aid"], "iid": q["iid"],
                 "status": HAP_SERVER_STATUS.SERVICE_COMMUNICATION_FAILURE}
                for q in queries
            ]}
        # Mode and temperature already travel in one HA service call.
        # Keep event subscriptions even when dropping a duplicate write.
        combined = active_on & (targets.keys() | temperature_batch.keys())
        updates = []
        for query in queries:
            binding = self.coordinator.bindings.get((query["aid"], query["iid"]))
            skip = False
            if binding and "value" in query:
                key, source = binding.key, binding.ref["id"]
                if binding.ref["slot"] == "light":
                    # Match the native bridge when power and styling arrive
                    # together. Off must never be followed by a turn_on.
                    if source in light_off:
                        skip = key != light_off[source]
                    else:
                        skip = ((key == "On" and source in light_details)
                                or (key in COLOR_KEYS and source in light_temp))
                elif binding.ref["slot"] == "climate":
                    skip = ((key == "Active" and source in combined)
                            or (key != "Active" and source in active_off)
                            or (source in temperature_batch and (
                                key == "TargetHeaterCoolerState"
                                or key in TEMPERATURE_KEYS and key != temperature_keys[source])))
            if skip:
                if "ev" in query:
                    updates.append({k: v for k, v in query.items() if k != "value"})
            else:
                updates.append(query)

        def climate_order(query):
            binding = self.coordinator.bindings.get((query["aid"], query["iid"]))
            return int(not ("value" in query and binding
                            and binding.ref["slot"] == "climate"
                            and binding.key in TEMPERATURE_KEYS.keys() | {"Active", "TargetHeaterCoolerState"}))

        updates.sort(key=climate_order)
        self.coordinator.color_batch = color_batch
        self.coordinator.temperature_batch = temperature_batch
        try:
            return super().set_characteristics({**chars_query, "characteristics": updates}, client_addr)
        finally:
            self.coordinator.color_batch = {}
            self.coordinator.temperature_batch = {}


class Runtime:
    def __init__(self, hass, entry_id, config):
        self.hass = hass
        self.identity = Identity(hass.config.path(".storage"), entry_id)
        self.coordinator = Coordinator(hass, config)
        self.driver = None
        self.started = False
        self.stop_lock = asyncio.Lock()

    def prepare(self, initialized, zc):
        self.identity.acquire(initialized)
        try:
            driver = FusionDriver(self.coordinator, self.identity, zc)
            driver.persist()
            self.driver = driver
        except BaseException:
            self.identity.close()
            raise

    async def start(self):
        self.coordinator.attach()
        await self.driver.async_start()
        if self.driver.saves:
            await asyncio.gather(*self.driver.saves)
        if self.driver.failed:
            raise OSError("Fusion state write failed")
        self.started = True

    async def stop(self, event=None):
        async with self.stop_lock:
            self.started = False
            await self.coordinator.close()
            driver = self.driver
            if driver is None:
                return
            try:
                if driver.aio_stop_event is not None and driver.http_server.server is not None:
                    if driver.mdns_service_info is None:
                        driver.advertise = False
                    try:
                        await driver.async_stop()
                    finally:
                        if not driver.aio_stop_event.is_set():
                            driver.http_server.async_stop()
            finally:
                if driver.saves:
                    await asyncio.gather(*driver.saves)
                self.driver = None
                await self.hass.async_add_executor_job(self.identity.close)
