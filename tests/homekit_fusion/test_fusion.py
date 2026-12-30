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
from homeassistant.config_entries import ConfigEntry
from homeassistant.helpers import device_registry as dr
from homeassistant.helpers import entity_registry as er

from custom_components import homekit_fusion as integration
from custom_components.homekit_fusion.bridge import Runtime
from custom_components.homekit_fusion.floorplan import read_plan
from custom_components.homekit_fusion.shared import CardsView, catalog, selected_rows, update
from homeassistant.components.lovelace.const import LOVELACE_DATA
from homeassistant.helpers import area_registry as ar
from custom_components.homekit_fusion.config_flow import (
    FusionFlow, FusionOptions, backup, binding_proof, form_schema, form_values, preview, propose,
    restore, retain_anchor,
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
                                           {"action": "unpublish", "approval": approval})
        rows, changed = catalog(self.hass, entry)
        self.assertNotEqual(revision, changed)
        self.assertFalse(rows[keys[0]]["published"])
        self.assertEqual(rows[keys[0]]["group"], rows[keys[1]]["group"])
        selected = {k: rows[k] for k in keys}
        approval["commands"] = {key: [] for key in keys}
        entry.data, entry.options = update(self.hass, entry, rows, selected,
                                           {"action": "publish", "name": "Climate", "approval": approval})
        rows, _ = catalog(self.hass, entry)
        self.assertTrue(all(rows[k]["published"] and rows[k]["name"] == "Climate" for k in keys))

    async def test_batch_publish_preserves_manual_cards_and_offline_meters(self):
        await ar.async_load(self.hass, load_empty=True)
        existing = assemble(self.hass, FORM, [
            d for d in self.config["devices"] if d["template"] == "environment"
        ], [])
        entry = SimpleNamespace(entry_id="shared", options=existing, data={})
        registry = er.async_get(self.hass)
        registry.async_update_entity("sensor.watts", device_class="power")
        self.hass.states.async_remove("sensor.watts")
        self.hass.states.async_set("sensor.total", "unavailable", SOURCES["sensor.total"][1])
        groups = [
            ("Plug", ["switch.plug", "sensor.watts", "sensor.total"]),
            ("AC", ["climate.study"]),
        ]
        for name, members in groups:
            rows, _ = catalog(self.hass, entry)
            entry.data, entry.options = update(self.hass, entry, rows, {k: rows[k] for k in members},
                                               {"action": "group", "name": name})
        before, _ = catalog(self.hass, entry)
        selected = {k: before[k] for _, members in groups for k in members}
        commands = {"switch.plug": ["turn_on", "turn_off"], "sensor.watts": [], "sensor.total": [],
                    "climate.study": ["set_hvac_mode", "set_temperature", "set_fan_mode", "set_swing_mode"]}
        approval = {"approved": True, "exclusive": True, "commands": commands}
        approve = {"action": "publish_batch", "approval": approval}
        limited = {**commands, "climate.study": commands["climate.study"][:-1]}
        with self.assertRaisesRegex(Invalid, "approval"):
            update(self.hass, entry, before, selected, {
                **approve, "approval": {**approval, "commands": limited}
            })
        self.assertEqual(entry.options, existing)
        with self.assertRaises(Invalid):
            update(self.hass, entry, before, selected, {**approve, "approval": {**approval, "exclusive": False}})
        with self.assertRaises(Invalid):
            update(self.hass, entry, before, selected, {**approve, "idle_w": 1})
        self.hass.states.async_set("climate.study", "unavailable")
        with self.assertRaises(Invalid):
            update(self.hass, entry, before, selected, approve)
        self.assertEqual(entry.options, existing)
        self.hass.states.async_set("climate.study", *SOURCES["climate.study"])
        entry.data, entry.options = update(self.hass, entry, before, selected, approve)
        self.assertEqual(entry.options["devices"][0], existing["devices"][0])
        after, _ = catalog(self.hass, entry)
        for key in selected:
            self.assertEqual(after[key]["group"], before[key]["group"])
            self.assertEqual(after[key]["name"], before[key]["name"])
        self.assertEqual(restore(self.hass, FORM, backup(self.hass, entry.options), after), entry.options)
        self.config = entry.options
        await self.prepare()
        self.coord.attach()
        self.assertTrue(self.read("switch.plug")["value"])
        self.assertFalse(any(b.key == "OutletInUse" for b in self.coord.bindings.values()))
        members = {key: after[key] for key in groups[0][1]}
        entry.data, entry.options = update(self.hass, entry, after, members,
                                           {**approve, "action": "unpublish"})
        restored, _ = catalog(self.hass, entry)
        self.assertTrue(all(restored[key]["group"] == before[key]["group"] for key in members))

    async def test_publish_rechecks_card_visibility_and_live_light_features(self):
        await ar.async_load(self.hass, load_empty=True)
        registry = er.async_get(self.hass)
        registry.async_get_or_create("light", "fixture", "desk", suggested_object_id="desk")
        self.hass.states.async_set("light.desk", "on", {"supported_color_modes": ["brightness"]})
        existing = assemble(self.hass, FORM, [
            d for d in self.config["devices"] if d["template"] == "environment"
        ], [])
        entry = SimpleNamespace(entry_id="single", options=existing, data={})
        rows, _ = catalog(self.hass, entry)
        selected = {"light.desk": rows["light.desk"]}
        approval = {"action": "publish", "name": "Desk", "approval": {"approved": True, "exclusive": True}}
        with self.assertRaisesRegex(Invalid, "approval"):
            update(self.hass, entry, rows, selected, approval)
        commands = {"light.desk": ["turn_on", "turn_off", "set_brightness"]}
        approval["approval"]["commands"] = commands
        with self.assertRaisesRegex(Invalid, "card_split"):
            update(self.hass, entry, rows, {**selected, "switch.east": rows["switch.east"]},
                   {**approval, "approval": {**approval["approval"],
                                            "commands": {**commands, "switch.east": ["turn_on", "turn_off"]}}})
        entry.data, _ = update(self.hass, entry, rows, selected, {"action": "hide"})
        rows, _ = catalog(self.hass, entry)
        with self.assertRaisesRegex(Invalid, "source_changed"):
            update(self.hass, entry, rows, {"light.desk": rows["light.desk"]}, approval)
        entry.data = {}
        rows, _ = catalog(self.hass, entry)
        self.hass.states.async_set("light.desk", "on", {"supported_color_modes": ["hs"]})
        with self.assertRaisesRegex(Invalid, "approval"):
            update(self.hass, entry, rows, selected, approval)
        commands["light.desk"].append("set_light_color")
        _, saved = update(self.hass, entry, rows, selected, approval)
        self.assertEqual(saved["devices"][-1]["card_group"], rows["light.desk"]["group"])
        self.assertNotIn("commands", saved)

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
        for name in ("desk", "bedside"):
            er.async_get(self.hass).async_get_or_create("light", "fixture", name, suggested_object_id=name)
        rows, _ = catalog(self.hass, entry)
        card["lamp"] = "light.desk"
        card["fusion_targets"] = {"one": "light.desk", "two": "light.bedside"}
        self.assertEqual([p["lamp_ref"] for p in (await read_plan(self.hass, rows))["pins"]],
                         ["light.desk", "light.bedside"])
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
        self.assertNotEqual(payload["entities"]["sensor.indoor"]["name"], "Indoor Climate")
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
        return self.write_batch(entity, {key: value})

    def write_batch(self, entity, values):
        query = {"characteristics": [
            {"aid": aid, "iid": iid, "value": value}
            for key, value in values.items() for aid, iid in (self.path(entity, key),)
        ]}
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

    async def test_options_add_lamp_ac_and_plug_in_one_preview(self):
        await ar.async_load(self.hass, load_empty=True)
        registry = er.async_get(self.hass)
        devices = dr.async_get(self.hass)
        fixture_devices = {}
        registry.async_get_or_create("light", "fixture", "bedside", suggested_object_id="bedside")
        self.hass.states.async_set("light.bedside", "on", {
            "supported_color_modes": ["hs", "color_temp"],
            "min_color_temp_kelvin": 2700, "max_color_temp_kelvin": 6500,
        })
        # Supply a registered config entry for the test device registry.
        entry = ConfigEntry(
            version=1, minor_version=1, domain="fixture", title="Fixture", data={}, options={},
            source="user", unique_id=None, discovery_keys={}, subentries_data=None,
        )
        with patch.object(type(self.hass.config_entries), "async_setup", new_callable=AsyncMock):
            await self.hass.config_entries.async_add(entry)
        for name, sources in {
            "Bedside": ["light.bedside"], "AC": ["climate.study"],
            "Router": [], "Plug": ["switch.plug", "sensor.watts", "sensor.total"],
        }.items():
            device = devices.async_get_or_create(
                config_entry_id=entry.entry_id, identifiers={("fixture", name)}, name=name
            )
            fixture_devices[name] = device.id
            for source in sources:
                registry.async_update_entity(source, device_id=device.id)

        existing = assemble(self.hass, FORM, [
            d for d in self.config["devices"] if d["template"] == "environment"
        ], [])
        self.hass.config_entries.async_update_entry(entry, options=existing)
        rows, _ = catalog(self.hass, entry)
        plug = ["switch.plug", "sensor.watts", "sensor.total"]
        layout, _ = update(self.hass, entry, rows, {k: rows[k] for k in plug},
                           {"action": "group", "name": "Desk"})
        self.hass.config_entries.async_update_entry(entry, data=layout)
        rows, _ = catalog(self.hass, entry)
        self.hass.states.async_set("sensor.watts", "unknown", SOURCES["sensor.watts"][1])
        flow = FusionOptions()
        flow.hass = self.hass
        flow.handler = entry.entry_id
        flow.flow_id = "batch"
        flow.context = {"source": "user"}
        initial = await flow.async_step_init()
        fields = {key: FORM[key] for key in ("address", "port")}
        result = await flow.async_step_init(initial["data_schema"]({
            **fields, "batch_devices": list(fixture_devices.values()),
        }))
        self.assertEqual(result["step_id"], "confirm")
        self.assertEqual(len(flow.pending["devices"]), 4)
        self.assertEqual(flow.pending["devices"][0], existing["devices"][0])
        self.assertIn("ColorTemperature", result["description_placeholders"]["plan"])
        self.assertIn("Switch ↔ On", result["description_placeholders"]["plan"])
        self.assertIn("⊘ **Router**", result["description_placeholders"]["plan"])
        self.assertNotIn("idle_w", flow.pending["devices"][-1])
        self.assertEqual(flow.pending["devices"][-1]["card_group"], rows["switch.plug"]["group"])
        self.assertEqual(flow.pending["devices"][-1]["name"], "Desk")
        pending = flow.pending
        denied = await flow.async_step_confirm({"approved": True, "exclusive": False})
        self.assertEqual(denied["errors"]["base"], "approval")
        self.assertEqual(flow.config_entry.options, existing)
        self.assertEqual(pending, flow.pending)
        approved = await flow.async_step_confirm({"approved": True, "exclusive": True})
        self.assertEqual(approved["data"], pending)
        self.hass.states.async_set("climate.study", "unavailable")
        stale = await flow.async_step_confirm({"approved": True, "exclusive": True})
        self.assertEqual(stale["step_id"], "init")
        self.assertTrue(stale["errors"])
        await flow.async_step_init()
        manual = await flow.async_step_init({**fields, "outlet": "switch.plug"})
        self.assertEqual(manual["step_id"], "confirm")
        self.assertEqual(flow.pending["devices"][-1]["card_group"], rows["switch.plug"]["group"])
        split, _ = update(self.hass, entry, rows, {"sensor.watts": rows["sensor.watts"]},
                          {"action": "split"})
        self.hass.config_entries.async_update_entry(entry, data=split)
        stale = await flow.async_step_confirm({"approved": True, "exclusive": True})
        self.assertEqual(stale["errors"]["base"], "source_changed")
        manual = await flow.async_step_init({**fields, "outlet": "switch.plug", "power": "sensor.watts"})
        self.assertEqual(manual["errors"]["base"], "card_split")
        self.hass.config_entries.async_update_entry(entry, data=layout)
        restricted = assemble(self.hass, fields, existing["devices"], ["light.bedside"])
        self.hass.config_entries.async_update_entry(entry, options=restricted)
        await flow.async_step_init()
        manual = await flow.async_step_init({**fields, "light": "light.bedside"})
        self.assertEqual(manual["errors"]["base"], "excluded")
        restored = await flow.async_step_init({**fields, "import_json": json.dumps(backup(self.hass, existing))})
        self.assertEqual(restored["step_id"], "confirm")
        self.assertEqual(flow.pending["denied"], restricted["denied"])

    async def test_combined_mode_setpoint_and_real_heat_cool_range(self):
        entity = "climate.study"
        attrs = {**SOURCES[entity][1], "supported_features": 43,
                 "hvac_modes": ["off", "cool", "heat", "heat_cool", "auto"]}
        self.hass.states.async_set(entity, "off", attrs)
        self.config = compile_config(self.hass, FORM)
        self.assertIn("heat_cool", self.config["devices"][-1]["ac"]["modes"])
        self.assertNotIn("auto", self.config["devices"][-1]["ac"]["modes"])

        async def apply(call):
            state = self.hass.states.get(entity)
            data = {key: value for key, value in call.data.items() if key != "entity_id"}
            self.calls.append((call.service, data))
            self.hass.states.async_set(entity, data.get("hvac_mode", state.state),
                                       {**state.attributes, **data})

        self.hass.services.async_register("climate", "set_temperature", apply)
        await self.prepare()
        self.coord.attach()
        self.assertIsNone(self.write_batch(entity, {"HeatingThresholdTemperature": 21,
                                                     "TargetHeaterCoolerState": 1, "Active": 1}))
        await self.settle()
        self.assertEqual(self.calls, [("set_temperature", {"hvac_mode": "heat", "temperature": 21})])
        self.assertEqual(self.read(entity, "HeatingThresholdTemperature")["value"], 21)
        for invalid in (
            {"TargetHeaterCoolerState": 2, "HeatingThresholdTemperature": 21},
            {"TargetHeaterCoolerState": 0, "HeatingThresholdTemperature": 25,
             "CoolingThresholdTemperature": 22},
            {"TargetHeaterCoolerState": 0, "HeatingThresholdTemperature": 20},
            {"Active": 0, "HeatingThresholdTemperature": 20},
        ):
            self.assertIsNotNone(self.write_batch(entity, invalid))
        self.assertEqual(len(self.calls), 1)
        self.assertIsNone(self.write_batch(entity, {"CoolingThresholdTemperature": 26,
                            "TargetHeaterCoolerState": 0, "HeatingThresholdTemperature": 20}))
        await self.settle()
        self.assertEqual(self.calls[-1], ("set_temperature", {
            "hvac_mode": "heat_cool", "target_temp_high": 26, "target_temp_low": 20,
        }))
        self.assertIsNone(self.write(entity, 27, "CoolingThresholdTemperature"))
        await self.settle()
        self.assertEqual(self.calls[-1], ("set_temperature", {"target_temp_high": 27, "target_temp_low": 20}))
        self.assertEqual(len(self.calls), 3)
        self.assertEqual(self.read(entity, "CoolingThresholdTemperature")["value"], 27)
        self.assertIsNone(self.write_batch(entity, {"CoolingThresholdTemperature": 23,
                                                     "TargetHeaterCoolerState": 2}))
        await self.settle()
        self.assertEqual(self.calls[-1], ("set_temperature", {"hvac_mode": "cool", "temperature": 23}))
        self.assertEqual(self.read(entity, "CoolingThresholdTemperature")["value"], 23)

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

    async def test_light_color_and_temperature_readback(self):
        entity = "light.color_lamp"
        er.async_get(self.hass).async_get_or_create("light", "fixture", "color_lamp",
                                                  suggested_object_id="color_lamp")
        attrs = {"brightness": 128, "supported_color_modes": ["hs", "color_temp"],
                 "min_color_temp_kelvin": 2700, "max_color_temp_kelvin": 6500,
                 "color_mode": "color_temp", "color_temp_kelvin": 4000}
        self.hass.states.async_set(entity, "on", attrs)
        self.config = compile_config(self.hass, {"address": FORM["address"], "port": 21284,
                                                 "light": entity})

        async def turn_on(call):
            self.calls.append(dict(call.data))
            new = {**attrs, **call.data}
            if "brightness_pct" in call.data:
                new["brightness"] = round(call.data["brightness_pct"] * 255 / 100)
            if "hs_color" in call.data:
                new.pop("color_temp_kelvin", None)
                new["color_mode"] = "hs"
            self.hass.states.async_set(entity, "on", new)

        async def turn_off(call):
            self.calls.append({"power": False})
            self.hass.states.async_set(entity, "off", attrs)

        self.hass.services.async_register("light", "turn_on", turn_on)
        self.hass.services.async_register("light", "turn_off", turn_off)
        await self.prepare()
        self.coord.attach()
        self.assertEqual(self.read(entity, "ColorTemperature")["value"], 250)
        self.assertNotIn("value", self.read(entity, "Hue"))
        self.assertIsNotNone(self.write(entity, 120, "Hue"))
        self.assertIsNotNone(self.write(entity, 0, "ColorTemperature"))
        self.assertFalse(self.calls)
        self.assertIsNone(self.write(entity, 200, "ColorTemperature"))
        await self.settle()
        self.assertEqual(self.calls.pop()["color_temp_kelvin"], 5000)
        self.assertEqual(self.read(entity, "ColorTemperature")["value"], 200)
        self.assertIsNone(self.write_batch(entity, {"Hue": 120, "Saturation": 80}))
        await self.settle()
        self.assertEqual(len(self.calls), 1)
        self.assertEqual(self.calls[0]["hs_color"], (120, 80))
        self.assertEqual(self.read(entity, "Hue")["value"], 120)
        self.assertEqual(self.read(entity, "Saturation")["value"], 80)
        self.assertIsNone(self.write(entity, 140, "Hue"))
        self.assertIsNone(self.write(entity, 45, "Saturation"))
        await self.settle()
        self.assertEqual([call["hs_color"] for call in self.calls[-2:]], [(140, 80), (140, 45)])
        self.calls.clear()
        self.assertIsNone(self.write(entity, 60, "Saturation"))
        self.assertIsNone(self.write(entity, 180, "Hue"))
        self.assertIsNone(self.write_batch(entity, {"Hue": 180, "Saturation": 45}))
        await self.settle()
        self.assertEqual([call["hs_color"] for call in self.calls],
                         [(140, 60), (180, 60), (180, 45)])
        self.assertEqual(self.read(entity, "Hue")["value"], 180)
        self.assertEqual(self.read(entity, "Saturation")["value"], 45)
        self.calls.clear()
        self.assertIsNone(self.write_batch(entity, {"Brightness": 0, "Hue": 215, "On": False}))
        await self.settle()
        self.assertEqual(self.calls, [{"power": False}])
        self.assertFalse(self.read(entity, "On")["value"])
        self.calls.clear()
        combined = {"On": True, "Brightness": 40, "Hue": 140, "Saturation": 75}
        self.assertIsNone(self.write_batch(entity, combined))
        self.assertIsNone(self.write_batch(entity, combined))
        await self.settle()
        self.assertEqual(self.calls, [{"entity_id": entity, "brightness_pct": 40, "hs_color": (140, 75)}])
        self.assertEqual(self.read(entity, "Brightness")["value"], 40)
        self.assertEqual(self.read(entity, "Hue")["value"], 140)
        self.calls.clear()
        self.assertIsNone(self.write_batch(entity, {"ColorTemperature": 200, "Brightness": 60}))
        self.assertIsNone(self.write(entity, False))
        await self.settle()
        self.assertEqual(self.calls, [{"entity_id": entity, "brightness_pct": 60, "color_temp_kelvin": 5000},
                                      {"power": False}])
        self.assertFalse(self.read(entity)["value"])
        self.hass.states.async_set(entity, "on", {"supported_color_modes": ["onoff"]})
        self.assertIsNotNone(self.write_batch(entity, {"On": True, "Brightness": 70}))
        self.assertFalse(self.coord.tasks)

    async def test_outlet_switch_without_guessed_power_calibration(self):
        for entities in (["sensor.watts"], ["sensor.total"], ["sensor.watts", "sensor.total"]):
            with self.subTest(entities=entities), self.assertRaises(Invalid):
                propose(self.hass, entities, "Plug", True)
        for entities in (["switch.plug"], ["switch.plug", "sensor.watts", "sensor.total"]):
            draft = propose(self.hass, entities, "Plug", True)
            self.assertEqual(draft["template"], "outlet")
            self.config = compile_config(self.hass, {**draft, "address": FORM["address"], "port": 21284})
            self.assertIn("Switch ↔ On", preview(self.hass, self.config, {}))
        await self.prepare()
        self.coord.attach()
        self.register_switches()
        self.assertFalse(any(b.key == "OutletInUse" for b in self.coord.bindings.values()))
        self.assertTrue(self.read("switch.plug")["value"])
        self.assertIsNone(self.write("switch.plug", False))
        await self.settle()
        self.assertFalse(self.read("switch.plug")["value"])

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

    async def test_generic_temperature_on_kettle_is_not_ambient(self):
        entry = ConfigEntry(
            version=1, minor_version=1, domain="fixture", title="Fixture", data={}, options={},
            source="user", unique_id=None, discovery_keys={}, subentries_data=None,
        )
        with patch.object(type(self.hass.config_entries), "async_setup", new_callable=AsyncMock):
            await self.hass.config_entries.async_add(entry)
        device = dr.async_get(self.hass).async_get_or_create(
            config_entry_id=entry.entry_id, identifiers={("fixture", "water")}, name="恒温水壶"
        )
        er.async_get(self.hass).async_update_entity("sensor.indoor", device_id=device.id)
        with self.assertRaisesRegex(Invalid, "source_changed"):
            compile_config(self.hass, FORM)
        with self.assertRaisesRegex(Invalid, "unsupported"):
            propose(self.hass, ["sensor.indoor"], "Indoor", True)
        with self.assertRaisesRegex(Invalid, "incomplete"):
            propose(self.hass, ["sensor.indoor"], "Indoor", False)

    async def test_unsafe_hidden_restored_and_device_replacement(self):
        await ar.async_load(self.hass, load_empty=True)
        registry = er.async_get(self.hass)
        registry.async_update_entity("switch.east", name="恢复出厂设置")
        rows, _ = catalog(self.hass, SimpleNamespace(entry_id="maintenance", options=self.config, data={}))
        self.assertNotIn("switch.east", rows)
        self.assertIn("switch.west", rows)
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

    async def test_heater_cooler_exposes_confirmed_modes_in_one_accessory(self):
        entity = "climate.study"
        attrs = {**SOURCES[entity][1],
                 "hvac_modes": ["off", "cool", "heat", "auto", "dry", "fan_only"],
                 "hvac_action": "heating", "swing_modes": ["off", "vertical"]}
        self.hass.states.async_set(entity, "heat", attrs)
        self.config = compile_config(self.hass, FORM)

        async def climate(call):
            self.calls.append((call.service, dict(call.data)))
            state = self.hass.states.get(entity)
            mode = call.data.get("hvac_mode", state.state)
            current_action = {"heat": "heating", "cool": "cooling", "dry": "drying"}
            self.hass.states.async_set(entity, mode, {**state.attributes, **call.data,
                "hvac_action": current_action.get(mode, "idle")})

        for service in ("set_temperature", "set_hvac_mode", "set_swing_mode"):
            self.hass.services.async_register("climate", service, climate)
        await self.prepare()
        self.coord.attach()
        self.assertEqual(self.read(entity, "CurrentHeaterCoolerState")["value"], 2)
        self.assertEqual(self.read(entity, "TargetHeaterCoolerState")["value"], 1)
        self.assertEqual(self.read(entity, "HeatingThresholdTemperature")["value"], 24)
        self.assertIsNone(self.write(entity, 21.5, "HeatingThresholdTemperature"))
        await self.settle()
        self.assertEqual(self.calls.pop()[1]["temperature"], 21.5)
        self.assertIsNone(self.write(entity, 1, "SwingMode"))
        await self.settle()
        self.assertEqual(self.calls.pop()[1]["swing_mode"], "vertical")
        self.assertIsNone(self.write(entity, 0, "Active"))
        await self.settle()
        self.assertEqual(self.calls.pop()[1]["hvac_mode"], "off")
        self.assertEqual(self.read(entity, "TargetHeaterCoolerState")["value"], 1)
        self.assertIsNone(self.write(entity, 1, "Active"))
        await self.settle()
        self.assertEqual(self.calls.pop()[1]["hvac_mode"], "heat")
        self.hass.states.async_set(entity, "off", attrs)
        await self.settle()
        self.assertIsNone(self.write_batch(entity, {"Active": 1, "TargetHeaterCoolerState": 0}))
        await self.settle()
        self.assertEqual(len(self.calls), 1)
        self.assertEqual(self.calls.pop()[1]["hvac_mode"], "auto")
        self.assertNotIn("value", self.read(entity, "CoolingThresholdTemperature"))
        self.assertIsNotNone(self.write(entity, 22, "CoolingThresholdTemperature"))
        self.hass.states.async_set(entity, "dry", attrs)
        await self.settle()
        self.assertNotIn("value", self.read(entity, "TargetHeaterCoolerState"))
        self.assertEqual(self.read(entity, "Active")["value"], 1)
        self.assertIsNone(self.write(entity, 2, "TargetHeaterCoolerState"))
        await self.settle()
        self.assertEqual(self.calls.pop()[1]["hvac_mode"], "cool")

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
        self.coord.blocked = True
        with self.assertRaises(web.HTTPServiceUnavailable):
            await view.post(request)
        self.coord.blocked = False

        async def revoke_while_rendering(*args):
            user.is_admin = False
            return "discard"

        with patch.object(type(self.hass), "async_add_executor_job", side_effect=revoke_while_rendering):
            with self.assertRaises(web.HTTPForbidden):
                await view.post(request)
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
