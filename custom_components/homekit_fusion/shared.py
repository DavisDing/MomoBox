"""Fusion owns shared layout. New Apple exposure always requires approval."""
import asyncio
import logging
from copy import deepcopy
from uuid import uuid4

from aiohttp import web
from homeassistant.auth.permissions.const import POLICY_READ
from homeassistant.exceptions import HomeAssistantError
from homeassistant.components.http import HomeAssistantView, KEY_HASS, KEY_HASS_USER
from homeassistant.helpers import device_registry as dr, entity_registry as er, area_registry as ar

from .config_flow import binding_proof, exclusions, propose
from .const import DOMAIN
from .floorplan import digest, read_plan
from .mapping import assemble, compile_config, Invalid, resolve

_LOGGER = logging.getLogger(__name__)

DOMAINS = frozenset("light switch climate media_player washer fan input_boolean sensor "
                    "binary_sensor number select camera cover humidifier water_heater "
                    "vacuum valve lock event device_tracker".split())


def published_group(device):
    return device.get("card_group") or digest(["published", device["anchor"]])


def catalog(hass, entry):
    registry = er.async_get(hass)
    devices = dr.async_get(hass)
    areas = ar.async_get(hass)
    overrides = entry.data.get("layout", {})
    approved = {}
    names = {}
    for device in entry.options["devices"]:
        for ref in device["sources"]:
            try:
                entity = resolve(hass, ref)
            except Invalid:
                continue
            approved[entity] = device["anchor"]
            if ref["device"] and "card_group" not in device:
                names.setdefault(ref["device"], set()).add(device["anchor"])
    result = {}
    by_anchor = {d["anchor"]: d for d in entry.options["devices"]}
    published_names = {published_group(device): device["name"] for device in by_anchor.values()}
    for src in registry.entities.values():
        if src.domain not in DOMAINS or src.disabled_by or src.hidden_by or src.entity_category:
            continue
        device = devices.async_get(src.device_id) if src.device_id else None
        if src.device_id and (not device or device.disabled_by):
            continue
        area_id = src.area_id or (device and device.area_id)
        area = areas.async_get_area(area_id) if area_id else None
        proof = binding_proof(src)
        custom = overrides.get(proof, {})
        anchors = names.get(src.device_id, set())
        anchor = approved.get(src.entity_id)
        if not anchor and len(anchors) == 1 and not custom.get("group"):
            anchor = next(iter(anchors))
        name = ((device and (device.name_by_user or device.name)) or src.name
                or src.original_name or src.entity_id)
        group = custom.get("group") or digest(["auto", src.device_id or src.id])
        if anchor:
            accessory = by_anchor[anchor]
            group = published_group(accessory)
            name = accessory["name"]
        elif group in published_names:
            name = published_names[group]
        elif custom.get("name"):
            name = custom["name"]
        result[src.entity_id] = {
            "group": group, "name": name[:64], "area": area.name if area else "",
            "hidden": bool(custom.get("hidden")), "proof": proof,
            "published": src.entity_id in approved,
        }
    return result, "fusion-" + digest([entry.entry_id, result, entry.options["devices"],
                                       entry.options.get("exclude", []), entry.data.get("edition")])


def selected_rows(rows, revision, data):
    selected = data.get("entities")
    if data.get("revision") != revision or not isinstance(selected, dict) or not 1 <= len(selected) <= 150:
        raise Invalid("source_changed")
    if any(key not in rows or rows[key]["proof"] != proof for key, proof in selected.items()):
        raise Invalid("source_changed")
    return {key: rows[key] for key in selected}


def update(hass, entry, rows, selected, body):
    action = body["action"]
    name = body.get("name", "")
    if (not isinstance(name, str) or len(name) > 48 or not name.isprintable() and name
            or (action in ("group", "publish")) != bool(name.strip())):
        raise Invalid("incomplete")
    name = name.strip()
    config = entry.options
    devices = deepcopy(config["devices"])
    layout = dict(entry.data.get("layout", {}))
    published = {row["group"] for row in selected.values() if row["published"]}
    if action in ("publish", "publish_batch", "unpublish"):
        if body.get("approved") is not True or body.get("exclusive") is not True:
            raise Invalid("approval")
        if action == "publish_batch":
            if published or any(key in body for key in ("idle_w", "active_w")):
                raise Invalid("incomplete")
            by_group = {}
            for key, row in selected.items():
                if row["hidden"]:
                    raise Invalid("source_changed")
                by_group.setdefault(row["group"], []).append(key)
            for group, keys in by_group.items():
                if len(keys) > 11:
                    raise Invalid("incomplete")
                if any(published_group(device) == group for device in devices):
                    raise Invalid("duplicate")
                card_name = rows[keys[0]]["name"]
                if len(card_name) > 48:
                    raise Invalid("incomplete")
                form = propose(hass, keys, card_name, True)
                device, = compile_config(hass, {**form, "address": config["address"],
                                              "port": config["port"]})["devices"]
                devices.append({**device, "card_group": group})
        elif action == "publish":
            if published or len(selected) > 11:
                raise Invalid("duplicate")
            form = propose(hass, selected, name, True)
            for key in ("idle_w", "active_w"):
                if key in body:
                    form[key] = body[key]
            new = compile_config(hass, {**form, "address": config["address"],
                                        "port": config["port"]})
            if len(new["devices"]) != 1:
                raise Invalid("incomplete")
            previous = {row["group"] for row in selected.values()}
            if any(published_group(device) in previous for device in devices):
                raise Invalid("duplicate")
            device = new["devices"][0]
            if len(previous) == 1:
                device["card_group"], = previous
            devices.append(device)
            group = published_group(device)
            # A narrower Apple selection does not detach other card functions.
            for key, row in rows.items():
                if key in selected or (len(previous) == 1 and row["group"] in previous):
                    proof = row["proof"]
                    layout[proof] = {**layout.get(proof, {}), "group": group, "name": name}
        else:
            if len(published) != 1 or not all(r["published"] for r in selected.values()):
                raise Invalid("incomplete")
            members = {k for k, r in rows.items() if r["group"] in published and r["published"]}
            if set(selected) != members:
                raise Invalid("incomplete")
            legacy = {published_group(d) for d in devices if "card_group" not in d}
            if published & legacy:
                group = uuid4().hex
                for row in rows.values():
                    if row["group"] in published:
                        proof = row["proof"]
                        layout[proof] = {**layout.get(proof, {}), "group": group, "name": row["name"]}
            devices = [d for d in devices if published_group(d) not in published]
            if not devices:
                raise Invalid("incomplete")
    elif action in ("group", "split", "reset", "hide", "show"):
        if published and action in ("group", "split", "reset"):
            required = {k for k, r in rows.items() if r["group"] in published and r["published"]}
            if action != "group" or len(published) != 1 or not required.issubset(selected):
                raise Invalid("conflict")
            for item in devices:
                if published_group(item) in published:
                    item["name"] = name
        group = next(iter(published), uuid4().hex)
        for key, row in rows.items():
            if key not in selected and not (action == "group" and row["group"] in published):
                continue
            proof = row["proof"]
            custom = dict(layout.get(proof, {}))
            if action == "reset":
                layout.pop(proof, None)
                continue
            if action in ("show", "hide"):
                custom["hidden"] = action == "hide"
            else:
                custom.update(group=group if action == "group" else uuid4().hex,
                              name=name or getattr(hass.states.get(key), "name", key))
            layout[proof] = custom
    else:
        raise Invalid("unsupported")
    options = config
    if devices != config["devices"]:
        options = assemble(hass, config, devices, exclusions(hass, config))
    return {**entry.data, "layout": layout, "edition": uuid4().hex}, options


class SharedView(HomeAssistantView):
    url = "/api/homekit_fusion/shared"
    name = "api:homekit_fusion:shared"
    requires_auth = True

    def __init__(self):
        self.lock = asyncio.Lock()

    def context(self, request, *, admin=True):
        user = request.get(KEY_HASS_USER)
        if not user or not user.is_active or (admin and not user.is_admin):
            raise web.HTTPForbidden()
        hass = request.app[KEY_HASS]
        runtime = hass.data.get(DOMAIN)
        if not runtime or not runtime.started:
            raise web.HTTPServiceUnavailable()
        entry = hass.config_entries.async_get_entry(runtime.identity.entry_id)
        if not entry or entry.options != runtime.coordinator.config:
            raise web.HTTPServiceUnavailable()
        return hass, entry, runtime

    async def get(self, request):
        hass, entry, runtime = self.context(request)
        rows, revision = catalog(hass, entry)
        plan = None
        if request.path.endswith("/plan"):
            try:
                async with asyncio.timeout(5):
                    plan = await read_plan(hass, rows)
            except (ImportError, AttributeError, LookupError, TypeError, ValueError, OverflowError,
                    TimeoutError, HomeAssistantError, OSError):
                _LOGGER.debug("Unable to project the configured floor plan")
            if self.context(request)[2] is not runtime or revision != catalog(hass, entry)[1]:
                raise web.HTTPConflict()
        return web.json_response({"revision": revision, "entities": rows, "plan": plan,
                                  "paired": runtime.driver.state.paired,
                                  "blocked": runtime.coordinator.blocked or runtime.driver.failed
                                  or runtime.coordinator.storage_failed},
                                 headers={"Cache-Control": "private, no-store"})

    async def post(self, request):
        self.context(request)
        data = await request.json()
        if not isinstance(data, dict):
            raise web.HTTPBadRequest()
        async with self.lock:
            hass, entry, runtime = self.context(request)
            rows, revision = catalog(hass, entry)
            try:
                selected = selected_rows(rows, revision, data)
                saved, options = update(hass, entry, rows, selected, data)
            except (KeyError, ValueError, TypeError, AttributeError, OverflowError) as exc:
                reason = str(exc) if isinstance(exc, Invalid) else "incomplete"
                return web.json_response({"error": reason}, status=409)
            previous_data, previous_options = dict(entry.data), dict(entry.options)
            reload_needed = options != previous_options
            hass.config_entries.async_update_entry(entry, data=saved, options=options)
            if reload_needed:
                try:
                    reloaded = await hass.config_entries.async_reload(entry.entry_id)
                    if not reloaded:
                        raise web.HTTPServiceUnavailable()
                    self.context(request)
                except (HomeAssistantError, web.HTTPServiceUnavailable):
                    # An options flow can run while a reload awaits. Preserve its later changes.
                    if entry.options == options and entry.data == saved:
                        hass.config_entries.async_update_entry(
                            entry, data=previous_data, options=previous_options
                        )
                        try:
                            await hass.config_entries.async_reload(entry.entry_id)
                        except HomeAssistantError:
                            _LOGGER.error("Unable to reload the previous Fusion settings")
                    raise web.HTTPServiceUnavailable() from None
            return web.json_response({"saved": True}, headers={"Cache-Control": "no-store"})


class PlanView(SharedView):
    url = "/api/homekit_fusion/shared/plan"
    name = "api:homekit_fusion:plan"

    async def post(self, request):
        raise web.HTTPMethodNotAllowed("POST", ["GET"])


class CardsView(SharedView):
    url = "/api/homekit_fusion/shared/cards"
    name = "api:homekit_fusion:cards"

    async def get(self, request):
        hass, entry, _ = self.context(request, admin=False)
        user = request[KEY_HASS_USER]
        rows, _ = catalog(hass, entry)
        visible = {
            key: {field: row[field] for field in ("group", "name", "area")}
            for key, row in rows.items()
            if not row["hidden"] and (user.is_admin or user.permissions.check_entity(key, POLICY_READ))
        }
        return web.json_response({"revision": digest(visible), "entities": visible},
                                 headers={"Cache-Control": "private, no-store"})

    async def post(self, request):
        raise web.HTTPMethodNotAllowed("POST", ["GET"])
