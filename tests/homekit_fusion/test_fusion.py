"""Real HA registries, event bus, services and isolated loopback HAP driver."""

from contextlib import redirect_stdout
from io import StringIO
import json
import os
from pathlib import Path
import socket
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import AsyncMock, patch
from uuid import uuid4

from aiohttp import web
from homeassistant.components.http import KEY_HASS, KEY_HASS_USER
from homeassistant.helpers import entity_registry as er

from custom_components import homekit_fusion as integration
from custom_components.homekit_fusion.bridge import Runtime
from custom_components.homekit_fusion.floorplan import read_plan
from custom_components.homekit_fusion.shared import CardsView, catalog, selected_rows, update
from homeassistant.components.lovelace.const import LOVELACE_DATA
from homeassistant.helpers import area_registry as ar
from custom_components.homekit_fusion.config_flow import (
    FusionFlow, backup, binding_proof, form_schema, form_values, preview, propose, restore, retain_anchor,
)
from custom_components.homekit_fusion.const import DOMAIN
from custom_components.homekit_fusion.identity import Identity, IdentityError
from custom_components.homekit_fusion.mapping import assemble, compile_config, Invalid, sensor_value
from custom_components.homekit_fusion.pairing import PairingView, StatusView
from fixtures import make_hass, SOURCES

FORM = {
    "address": "192.168.1.120", "port": 21284,
    "temperature": "sensor.indoor", "humidity": "sensor.relative",
    "channels": ["switch.east", "switch.west"],
    "outlet": "switch.plug", "power": "sensor.watts", "energy": "sensor.total",
    "idle_w": 1.0, "active_w": 3.0, "climate": "climate.study",
}


class FusionTest(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.hass = await make_hass(temp.name)
        self.addAsyncCleanup(self.hass.async_stop, force=True)
        self.config = compile_config(self.hass, form_schema()(dict(FORM)))
        self.calls = []

    async def test_shared_layout_and_publication(self):
        await ar.async_load(self.hass, load_empty=True)
        entry = SimpleNamespace(entry_id="shared", options=self.config, data={})
        rows, revision = catalog(self.hass, entry)
        keys = ["sensor.indoor", "sensor.relative"]
        self.assertEqual(rows[keys[0]]["group"], rows[keys[1]]["group"])
        payload = {"revision": revision, "entities": {k: rows[k]["proof"] for k in keys}}
        with self.assertRaises(Invalid):
            selected_rows(rows, revision, {**payload, "revision": "stale"})
        with self.assertRaises(Invalid):
            selected_rows(rows, revision, {**payload, "entities": {keys[0]: "reused"}})
        selected = selected_rows(rows, revision, payload)
        with self.assertRaises(Invalid):
            update(self.hass, entry, rows, selected, {"action": "unpublish"})
        with self.assertRaises(Invalid):
            update(self.hass, entry, rows, selected, {"action": "split"})
        approval = {"approved": True, "exclusive": True}
        entry.data, entry.options = update(self.hass, entry, rows, selected,
                                           {"action": "unpublish", **approval})
        rows, changed = catalog(self.hass, entry)
        self.assertNotEqual(revision, changed)
        self.assertFalse(rows[keys[0]]["published"])
        self.assertEqual(rows[keys[0]]["group"], rows[keys[1]]["group"])
        selected = {k: rows[k] for k in keys}
        entry.data, entry.options = update(self.hass, entry, rows, selected,
                                           {"action": "publish", "name": "Climate", **approval})
        rows, _ = catalog(self.hass, entry)
        self.assertTrue(all(rows[k]["published"] and rows[k]["name"] == "Climate" for k in keys))

    async def test_floor_reads_current_lovelace_and_ignores_ambiguous_targets(self):
        await ar.async_load(self.hass, load_empty=True)
        entry = SimpleNamespace(entry_id="layout", options=self.config, data={})
        rows, _ = catalog(self.hass, entry)
        card = {"type": "custom:home-orbit-3d",
                "plan": {"outline": [[0, 0], [20, 0], [20, 30]],
                         "slabs": [[0, 0, 20, 30, 0]],
                         "devices": [["one", 1, 2], ["two", 4, 5], ["bad", "x", 1]],
                         "script": "untrusted"},
                "targets": {"one": "/demo/room", "two": "/demo/mixed", "bad": "sensor.indoor"}}
        views = [{"sections": [{"cards": [card]}]},
                 {"path": "room", "cards": [{"entities": ["sensor.indoor", "sensor.relative"]}]},
                 {"path": "mixed", "cards": [{"entities": ["sensor.indoor", "switch.east"]}]}]
        dashboard = SimpleNamespace(async_load=AsyncMock(return_value={"views": views}))
        self.hass.data[LOVELACE_DATA] = SimpleNamespace(dashboards={"demo": dashboard})
        plan = await read_plan(self.hass, rows)
        self.assertEqual(len(plan["pins"]), 1)
        self.assertEqual(plan["pins"][0]["point"], [1, 2])
        self.assertNotIn("untrusted", json.dumps(plan))
        self.assertNotIn("/demo/", json.dumps(plan))
        card["plan"]["devices"][0][1] = 9
        self.assertNotEqual(plan["revision"], (await read_plan(self.hass, rows))["revision"])
        views.append({"cards": [dict(card)]})
        self.assertIsNone(await read_plan(self.hass, rows))
        card["fusion_source"] = True
        card["fusion_targets"] = {"two": "switch.east"}
        self.assertEqual(len((await read_plan(self.hass, rows))["pins"]), 2)
        dashboard.async_load.assert_called_with(False)

    async def test_read_only_card_limits_entity_metadata(self):
        await ar.async_load(self.hass, load_empty=True)
        entry = SimpleNamespace(entry_id="cards", options=self.config, data={})
        permissions = SimpleNamespace(check_entity=lambda key, action:
                                      key == "sensor.indoor" and action == "read")
        user = SimpleNamespace(is_active=True, is_admin=False, permissions=permissions)
        runtime = SimpleNamespace(started=True, identity=SimpleNamespace(entry_id=entry.entry_id),
                                  coordinator=SimpleNamespace(config=self.config))
        self.hass.data[DOMAIN] = runtime
        class Request(dict):
            app = {KEY_HASS: self.hass}

        with patch.object(type(self.hass.config_entries), "async_get_entry", return_value=entry):
            response = await CardsView().get(Request({KEY_HASS_USER: user}))
        payload = json.loads(response.text)
        self.assertEqual(set(payload["entities"]), {"sensor.indoor"})
        self.assertEqual(set(payload["entities"]["sensor.indoor"]), {"name", "area", "group"})
        self.assertIn("no-store", response.headers["Cache-Control"])

    async def prepare(self, initialized=False):
        # Only the fixture overrides the LAN address after successful validation.
        with socket.socket() as port:
            port.bind(("127.0.0.1", 0))
            config = {**self.config, "port": port.getsockname()[1], "address": "127.0.0.1"}
        runtime = Runtime(self.hass, "sample", config)
        self.addAsyncCleanup(runtime.stop)
        await self.hass.async_add_executor_job(runtime.prepare, initialized, None)
        self.runtime = runtime
        self.driver = runtime.driver
        self.coord = runtime.coordinator
        return runtime

    def path(self, entity, key="On"):
        entry = er.async_get(self.hass).async_get(entity)
        return next(path for path, b in self.coord.bindings.items()
                    if b.key == key and b.ref["id"] == entry.id)

    def read(self, entity, key="On"):
        aid, iid = self.path(entity, key)
        return self.driver.get_characteristics([f"{aid}.{iid}"])["characteristics"][0]

    def write(self, entity, value, key="On"):
        aid, iid = self.path(entity, key)
        query = {"characteristics": [{"aid": aid, "iid": iid, "value": value}]}
        return self.driver.set_characteristics(query, ("127.0.0.1", 12345))

    async def settle(self):
        await self.hass.async_block_till_done()

    async def apply_switch(self, call):
        self.calls.append((call.service, call.data["entity_id"]))
        self.hass.states.async_set(call.data["entity_id"], call.service.removeprefix("turn_"))

    def register_switches(self):
        for name in ("turn_on", "turn_off"):
            self.hass.services.async_register("switch", name, self.apply_switch)

    async def test_flow_requires_explicit_approval_and_rechecks_sources(self):
        flow = FusionFlow()
        flow.hass = self.hass
        flow.handler = DOMAIN
        flow.flow_id = "sample"
        flow.context = {"source": "user"}
        initial = await flow.async_step_user()
        self.assertEqual(initial["step_id"], "user")
        result = await flow.async_step_user(initial["data_schema"](dict(FORM)))
        self.assertEqual(result["step_id"], "confirm")
        denied = await flow.async_step_confirm({"approved": True, "exclusive": False})
        self.assertEqual(denied["errors"]["base"], "approval")
        approve = {"approved": True, "exclusive": True}
        allowed = await flow.async_step_confirm(approve)
        self.assertEqual(allowed["options"], self.config)
        self.hass.states.async_set("switch.east", "unavailable")
        invalid = await flow.async_step_confirm(approve)
        self.assertEqual(invalid["step_id"], "user")
        self.assertTrue(invalid["errors"])

    async def test_draft_mixed_accessory_and_repeated_template(self):
        conn = {k: FORM[k] for k in ("address", "port")}
        entries = ["switch.east", "sensor.indoor", "sensor.relative"]
        flow = FusionFlow()
        flow.hass = self.hass
        flow.handler = DOMAIN
        flow.flow_id = "draft"
        flow.context = {"source": "user"}
        await flow.async_step_user()
        draft = {"version": 1, "name": "Bathroom", "entities": {
            entity: binding_proof(er.async_get(self.hass).async_get(entity)) for entity in entries
        }}
        suggestion = await flow.async_step_user({**conn, "import_json": json.dumps(draft)})
        self.assertEqual(suggestion["step_id"], "user")
        self.assertEqual(flow.form["template"], "mixed")
        self.assertNotIn("import_json", flow.form)
        reviewed = await flow.async_step_user(flow.form)
        self.assertEqual(reviewed["step_id"], "confirm")
        west = compile_config(self.hass, {**conn, "template": "mixed",
                                           "name": "West", "channels": ["switch.west"]})
        devices = flow.pending["devices"] + west["devices"]
        self.config = assemble(self.hass, conn, devices, ["switch.plug"])
        with self.assertRaisesRegex(Invalid, "excluded"):
            assemble(self.hass, conn, devices, ["switch.west"])
        with self.assertRaisesRegex(Invalid, "duplicate"):
            assemble(self.hass, conn, devices + west["devices"], [])
        await self.prepare()
        self.coord.attach()
        self.assertEqual(self.path("switch.east")[0], self.path("sensor.indoor", "CurrentTemperature")[0])
        self.assertNotEqual(self.path("switch.east")[0], self.path("switch.west")[0])
        self.assertEqual(len(self.driver.accessory.accessories), 2)

    async def test_backup_restore_revalidates_registry_and_never_exports_pairing(self):
        data = json.loads(json.dumps(backup(self.hass, self.config)))
        self.assertEqual(set(data), {"version", "devices", "exclude"})
        self.assertEqual(restore(self.hass, FORM, data), self.config)
        data["pin"] = "no"
        with self.assertRaises(Invalid):
            restore(self.hass, FORM, data)
        del data["pin"]
        registry = er.async_get(self.hass)
        registry.async_remove("switch.east")
        registry.async_get_or_create("switch", "fixture", "replacement", suggested_object_id="east")
        with self.assertRaises(Invalid):
            restore(self.hass, FORM, data)

    async def test_light_and_anchor_after_adding_sensor(self):
        registry = er.async_get(self.hass)
        registry.async_get_or_create("light", "fixture", "lamp", suggested_object_id="lamp")
        self.hass.states.async_set("light.lamp", "on", {
            "brightness": 128, "supported_color_modes": ["brightness"],
        })
        conn = {k: FORM[k] for k in ("address", "port")}
        first = compile_config(self.hass, {**conn, "light": "light.lamp"})
        second = compile_config(self.hass, {**conn, **propose(
            self.hass, ["light.lamp", "sensor.indoor"], "Vanity", True
        )})
        identity = Identity(self.hass.config.path(".storage"), "stable")
        previous = identity.accessory(first["devices"][0])
        retain_anchor(second["devices"][0], first["devices"][0]["anchor"])
        self.assertEqual(identity.accessory(second["devices"][0]), previous)
        self.config = second
        await self.prepare()
        self.coord.attach()
        self.assertEqual(self.read("light.lamp", "Brightness")["value"], 50)
        self.assertIsNotNone(self.write("light.lamp", 101, "Brightness"))
        self.assertFalse(self.coord.tasks)

        async def turn_on(call):
            self.calls.append((call.service, call.data["brightness_pct"]))
            self.hass.states.async_set("light.lamp", "on", {
                "brightness": 128, "supported_color_modes": ["brightness"],
            })

        self.hass.services.async_register("light", "turn_on", turn_on)
        self.hass.states.async_set("light.lamp", "off", {
            "brightness": None, "supported_color_modes": ["brightness"],
        })
        await self.settle()
        self.assertNotIn("value", self.read("light.lamp", "Brightness"))
        self.assertIsNone(self.write("light.lamp", 50, "Brightness"))
        await self.settle()
        self.assertEqual(self.calls, [("turn_on", 50)])
        self.assertEqual(self.read("light.lamp", "Brightness")["value"], 50)
        self.hass.states.async_set("light.lamp", "unavailable")
        self.assertIsNotNone(self.write("light.lamp", 30, "Brightness"))

    async def test_outlet_suggestions_require_a_switch_and_power(self):
        for entities in (["switch.plug"], ["sensor.watts"], ["sensor.total"],
                         ["switch.plug", "sensor.total"], ["sensor.watts", "sensor.total"]):
            with self.subTest(entities=entities), self.assertRaises(Invalid):
                propose(self.hass, entities, "Plug", True)
        draft = propose(self.hass, ["switch.plug", "sensor.watts"], "Plug", True)
        self.assertEqual(draft["template"], "outlet")
        conn = {k: FORM[k] for k in ("address", "port", "idle_w", "active_w")}
        compile_config(self.hass, {**conn, **draft})

    async def test_household_template_suggestions(self):
        groups = json.loads(Path(__file__).with_name("household.json").read_text())
        self.assertEqual(sum(len(group["entities"]) for group in groups), 29)
        for group, expected in zip(groups[2:4], ("outlet", "environment"), strict=True):
            proposed = propose(self.hass, group["entities"], group["name"], True)
            self.assertEqual(proposed["template"], expected)
        with self.assertRaises(Invalid):
            propose(self.hass, groups[-1]["entities"], groups[-1]["name"], True)

    async def test_config_and_conflicts(self):
        self.assertEqual(form_values(self.hass, self.config), FORM)
        self.assertIn("OutletInUse", preview(self.hass, self.config, {}))
        for changes in [
            {"address": "8.8.8.8"}, {"port": 80}, {"channels": ["switch.east"]},
            {"channels": ["switch.east", "switch.plug"]}, {"humidity": None},
            {"idle_w": 3}, {"active_w": float("nan")}, {"power": "sensor.total"},
            {"temperature": "sensor.missing"}, {"outlet": None},
        ]:
            with self.subTest(changes=changes), self.assertRaises(Invalid):
                compile_config(self.hass, FORM | changes)
        native = SimpleNamespace(disabled_by=None, data={"port": 29999}, options={})
        with patch.object(type(self.hass.config_entries), "async_entries", return_value=[native]):
            with self.assertRaisesRegex(Invalid, "conflict"):
                compile_config(self.hass, FORM)
            native.options["filter"] = {"include_entities": ["light.sample"]}
            compile_config(self.hass, FORM)
            native.options["entity_config"] = {
                "light.sample": {"linked_temperature_sensor": "sensor.indoor"}
            }
            with self.assertRaisesRegex(Invalid, "conflict"):
                compile_config(self.hass, FORM)

    async def test_unsafe_hidden_restored_and_device_replacement(self):
        registry = er.async_get(self.hass)
        registry.async_update_entity("switch.east", name="恢复出厂设置")
        with self.assertRaises(Invalid):
            compile_config(self.hass, FORM)
        registry.async_update_entity("switch.east", name="Safe", hidden_by=er.RegistryEntryHider.USER)
        with self.assertRaises(Invalid):
            compile_config(self.hass, FORM)
        registry.async_update_entity("switch.east", hidden_by=None)
        self.hass.states.async_set("switch.east", "on", {"restored": True})
        with self.assertRaises(Invalid):
            compile_config(self.hass, FORM)
        self.hass.states.async_set("switch.east", "off")
        await self.prepare()
        self.coord.attach()
        registry.async_remove("switch.east")
        registry.async_get_or_create("switch", "fixture", "another", suggested_object_id="east")
        self.hass.states.async_set("switch.east", "off")
        await self.settle()
        self.assertTrue(self.coord.blocked)
        self.assertFalse(self.coord.tasks)

    async def test_tree_and_partial_availability(self):
        await self.prepare()
        self.coord.attach()
        tree = self.driver.get_accessories()["accessories"]
        self.assertEqual(len(tree), 5)
        self.assertEqual(
            [[s.display_name for s in a.services[1:]]
             for a in self.driver.accessory.accessories.values()],
            [["TemperatureSensor", "HumiditySensor"], ["Switch", "Switch"],
             ["Outlet"], ["HeaterCooler"]],
        )
        for acc in tree:
            ids = [s["iid"] for s in acc["services"]]
            ids += [c["iid"] for s in acc["services"] for c in s["characteristics"]]
            self.assertEqual(len(ids), len(set(ids)))
        self.assertEqual(self.read("sensor.indoor", "CurrentTemperature")["value"], 25)
        self.assertEqual(self.read("sensor.relative", "CurrentRelativeHumidity")["value"], 48)
        self.assertEqual(self.path("switch.east")[0], self.path("switch.west")[0])
        self.assertNotEqual(self.path("switch.east"), self.path("switch.west"))
        self.hass.states.async_set("switch.east", "unavailable")
        self.hass.states.async_set("sensor.indoor", "unknown")
        await self.settle()
        self.assertNotIn("value", self.read("switch.east"))
        self.assertNotEqual(self.read("sensor.indoor", "CurrentTemperature")["status"], 0)
        self.assertTrue(self.read("switch.west")["value"])
        self.assertNotEqual(self.write("switch.east", True)["characteristics"][0]["status"], 0)
        aid, iid = self.path("switch.east")
        offline = next(c for a in self.driver.get_accessories()["accessories"] if a["aid"] == aid
                       for s in a["services"] for c in s["characteristics"] if c["iid"] == iid)
        self.assertIsNone(offline["value"])
        self.hass.states.async_set("switch.east", "on")
        await self.settle()
        self.assertTrue(self.read("switch.east")["value"])
        self.assertFalse(self.coord.tasks)

    async def test_switch_feedback_no_replay_and_reverse(self):
        self.register_switches()
        await self.prepare()
        self.coord.attach()
        self.assertIsNone(self.write("switch.east", True))
        self.write("switch.east", True)
        self.write("switch.east", False)
        await self.settle()
        self.assertEqual(self.calls, [("turn_on", "switch.east"), ("turn_off", "switch.east")])
        self.assertFalse(self.read("switch.east")["value"])
        self.assertTrue(self.read("switch.west")["value"])
        self.hass.states.async_set("switch.west", "off")
        await self.settle()
        self.assertFalse(self.read("switch.west")["value"])
        self.assertEqual(len(self.calls), 2)

    async def test_failed_command_and_missing_confirmation(self):
        async def reject(call):
            self.calls.append(call.service)
            if len(self.calls) == 1:
                raise ValueError
        self.hass.services.async_register("switch", "turn_on", reject)
        await self.prepare()
        self.coord.attach()
        with patch("custom_components.homekit_fusion.coordinator.TIMEOUT", 0.1):
            for message in ("rejected", "timed out"):
                with self.assertLogs("custom_components.homekit_fusion.coordinator") as logs:
                    self.write("switch.east", True)
                    await self.settle()
                self.assertIn(message, " ".join(logs.output))
                self.assertFalse(self.read("switch.east")["value"])
        self.assertEqual(self.calls, ["turn_on", "turn_on"])

    async def test_power_hysteresis_and_energy_units(self):
        await self.prepare()
        self.coord.attach()
        for value, expected in [("4.5", True), ("2", True), ("1", False), ("2", False),
                                ("unknown", None), ("2", None), ("3", True)]:
            self.hass.states.async_set("sensor.watts", value, SOURCES["sensor.watts"][1])
            await self.settle()
            self.assertIs(self.read("sensor.watts", "OutletInUse").get("value"), expected)
        self.assertTrue(self.read("switch.plug")["value"])
        self.hass.states.async_set("sensor.total", "3800", {
            "device_class": "energy", "unit_of_measurement": "Wh"
        })
        self.assertEqual(sensor_value("energy", self.hass.states.get("sensor.total")), 3.8)
        self.assertNotIn("energy", [b.ref["slot"] for b in self.coord.bindings.values()])

    async def test_ac_capabilities_and_write_bounds(self):
        entity = "climate.study"
        async def climate(call):
            self.calls.append((call.service, dict(call.data)))
            attrs = dict(self.hass.states.get(entity).attributes)
            attrs.update(call.data)
            self.hass.states.async_set(entity, call.data.get("hvac_mode", "cool"), attrs)
        for service in ("set_temperature", "set_hvac_mode", "set_fan_mode", "set_swing_mode"):
            self.hass.services.async_register("climate", service, climate)
        await self.prepare()
        self.coord.attach()
        self.assertEqual(self.read(entity, "CurrentHeaterCoolerState")["value"], 3)
        self.assertEqual(self.read(entity, "CurrentTemperature")["value"], 26)
        for key, value in [("TargetHeaterCoolerState", 1), ("CoolingThresholdTemperature", 32),
                           ("CoolingThresholdTemperature", 22.2), ("RotationSpeed", 0)]:
            self.assertIsNotNone(self.write(entity, value, key))
        self.assertFalse(self.coord.tasks)
        for key, value in [("CoolingThresholdTemperature", 23.5), ("RotationSpeed", 100),
                           ("SwingMode", 1), ("Active", 0)]:
            self.assertIsNone(self.write(entity, value, key))
            await self.settle()
            self.assertEqual(self.read(entity, key)["value"], value)
        self.assertEqual([s for s, _ in self.calls],
                         ["set_temperature", "set_fan_mode", "set_swing_mode", "set_hvac_mode"])
        self.assertEqual(self.calls[1][1]["fan_mode"], "high")
        self.assertEqual(self.calls[3][1]["hvac_mode"], "off")

    async def test_loopback_restart_storage_reorder_and_rename(self):
        runtime = await self.prepare()
        output = StringIO()
        with redirect_stdout(output):
            await runtime.start()
        self.assertFalse(output.getvalue())
        self.assertTrue(self.driver.http_server.server.is_serving())
        original = self.path("switch.east")
        mac = self.driver.state.mac
        client = uuid4()
        self.driver.pair(str(client).encode(), os.urandom(32), bytes([1]))
        await runtime.stop()
        self.assertEqual(runtime.identity.path.stat().st_mode & 0o777, 0o600)
        self.config = compile_config(self.hass, FORM | {"channels": list(reversed(FORM["channels"]))})
        er.async_get(self.hass).async_update_entity("switch.east", new_entity_id="switch.renamed")
        self.hass.states.async_set("switch.renamed", "off")
        await self.prepare(initialized=True)
        await self.runtime.start()
        self.assertTrue(self.driver.state.paired)
        self.assertTrue(client in self.driver.state.paired_clients)
        self.assertTrue(self.driver.state.mac == mac)
        self.assertEqual(self.path("switch.renamed"), original)
        self.register_switches()
        self.write("switch.renamed", True)
        await self.settle()
        self.assertEqual(self.calls, [("turn_on", "switch.renamed")])

    async def test_entry_lifecycle_without_advertising(self):
        with socket.socket() as port:
            port.bind(("127.0.0.1", 0))
            options = {**self.config, "address": "127.0.0.1", "port": port.getsockname()[1]}
        unload = []
        entry = SimpleNamespace(entry_id="lifecycle", options=options, data={},
                                async_on_unload=unload.append)
        with (patch.object(integration.zeroconf, "async_get_async_instance", return_value=None),
              patch.object(type(self.hass.config_entries), "async_update_entry") as update,
              patch.object(integration.panel_custom, "async_register_panel") as register,
              patch.object(integration.frontend, "async_remove_panel") as remove):
            await integration.async_setup_entry(self.hass, entry)
            self.addAsyncCleanup(entry.runtime_data.stop)
            update.assert_called_once_with(entry, data={"initialized": True})
            self.assertTrue(register.call_args.kwargs["require_admin"])
            self.assertTrue(entry.runtime_data.started)
            with self.assertRaises(integration.ConfigEntryError):
                await integration.async_setup_entry(self.hass, entry)
            await integration.async_unload_entry(self.hass, entry)
            for cancel in unload:
                cancel()
            remove.assert_called_once()
            self.assertNotIn(DOMAIN, self.hass.data)
            self.assertIsNone(entry.runtime_data.identity.fd)
            self.assertFalse(entry.runtime_data.coordinator.subscriptions)

    async def test_port_in_use_releases_private_lock(self):
        with socket.socket() as port:
            port.bind(("127.0.0.1", 0))
            port.listen()
            config = {**self.config, "address": "127.0.0.1", "port": port.getsockname()[1]}
            runtime = Runtime(self.hass, "occupied", config)
            self.addAsyncCleanup(runtime.stop)
            await self.hass.async_add_executor_job(runtime.prepare, False, None)
            with self.assertRaises(OSError):
                await runtime.start()
            await runtime.stop()
            self.assertIsNone(runtime.identity.fd)
            self.assertFalse(runtime.coordinator.subscriptions)

    async def test_lock_corruption_permissions_and_missing_state(self):
        runtime = await self.prepare()
        path = runtime.identity.path
        other = Identity(self.hass.config.path(".storage"), "sample")
        with self.assertRaises(BlockingIOError):
            other.acquire(True)
        await runtime.stop()
        path.chmod(0o644)
        with self.assertRaises(IdentityError):
            other.acquire(True)
        path.chmod(0o600)
        path.write_text("{}")
        with self.assertRaises((IdentityError, KeyError)):
            other.acquire(True)
        self.assertEqual(path.read_text(), "{}")
        path.unlink()
        with self.assertRaises(FileNotFoundError):
            other.acquire(True)

    async def test_admin_only_no_cache_and_hidden_after_pairing(self):
        runtime = await self.prepare()
        await runtime.start()
        self.hass.data[DOMAIN] = runtime
        class Request(dict):
            app = {KEY_HASS: self.hass}
            json = AsyncMock(return_value={"reveal": True})
        user = SimpleNamespace(is_admin=False, is_active=True)
        request = Request({KEY_HASS_USER: user})
        view = PairingView()
        with self.assertRaises(web.HTTPForbidden):
            await view.post(request)
        with self.assertRaises(web.HTTPForbidden):
            await StatusView().get(request)
        user.is_admin = True
        status = await StatusView().get(request)
        self.assertIn("no-store", status.headers["Cache-Control"])
        self.assertEqual(set(json.loads(status.body)), {"blocked", "paired", "devices", "backup"})
        response = await view.post(request)
        self.assertIn("no-store", response.headers["Cache-Control"])
        self.assertEqual(set(json.loads(response.body)), {"qr", "pin", "paired"})
        self.driver.pair(str(uuid4()).encode(), os.urandom(32), bytes([1]))
        response = await view.post(request)
        self.assertEqual(set(json.loads(response.body)), {"paired"})
        self.assertTrue(json.loads(response.body)["paired"])
