"""One private bridge, with an explicit allowlist and a second approval step."""

import hashlib
import json
import re

import probatio as vol

from homeassistant import config_entries
from homeassistant.core import callback
from homeassistant.helpers import device_registry as dr, entity_registry as er, selector

from .const import DEFAULT_PORT, DOMAIN, SLOTS, TEMPLATES, TITLE
from .mapping import Invalid, assemble, compile_config, eligible, resolve


def form_schema(previous=None):
    fields = {
        vol.Optional("template", default="auto"): selector.SelectSelector(
            selector.SelectSelectorConfig(options=["auto", *TEMPLATES], translation_key="template")
        ),
        vol.Optional("name"): str,
        vol.Optional("device"): selector.DeviceSelector(),
        vol.Optional("import_json"): selector.TextSelector(
            selector.TextSelectorConfig(multiline=True)
        ),
        vol.Optional("exclude"): selector.EntitySelector(
            selector.EntitySelectorConfig(multiple=True)
        ),
        vol.Required("address"): str,
        vol.Required("port", default=DEFAULT_PORT): selector.NumberSelector(
            selector.NumberSelectorConfig(min=1024, max=65535, mode=selector.NumberSelectorMode.BOX)
        ),
    }
    if previous:
        choices = [{"value": "add", "label": "＋"}, {"value": "bridge", "label": "IP / Port / ⊘"}]
        for idx, item in enumerate(previous["devices"]):
            choices.append({"value": str(idx), "label": f'{idx+1} · {item["name"]}'})
        fields[vol.Required("target", default="add")] = selector.SelectSelector(
            selector.SelectSelectorConfig(options=choices)
        )
        fields[vol.Optional("remove", default=False)] = bool
    for slot, domain in SLOTS.items():
        filters = {"domain": domain}
        if domain == "sensor":
            filters["device_class"] = slot
        fields[vol.Optional(slot)] = selector.EntitySelector(
            selector.EntitySelectorConfig(filter=filters, multiple=slot == "channels")
        )
    for field in ("idle_w", "active_w"):
        fields[vol.Optional(field)] = selector.NumberSelector(
            selector.NumberSelectorConfig(min=0, step="any", mode=selector.NumberSelectorMode.BOX)
        )
    return vol.Schema(fields)


def form_values(hass, config):
    values = {k: config[k] for k in ("address", "port", "idle_w", "active_w") if k in config}
    for item in config.get("devices", []):
        values.update({k: item[k] for k in ("idle_w", "active_w") if k in item})
    for ref in config.get("sources", []):
        try:
            entity = resolve(hass, ref)
        except Invalid:
            continue
        if ref["slot"] == "channels":
            values.setdefault("channels", []).append(entity)
        else:
            values[ref["slot"]] = entity
    return values


def binding_proof(entry):
    fields = (entry.entity_id, entry.id, entry.device_id, entry.platform, entry.config_entry_id)
    return hashlib.sha256("\x00".join(x or "" for x in fields).encode()).hexdigest()


def propose(hass, entities, name, strict):
    """Only suggest unambiguous safe slots. No proposal is ever committed here."""
    draft = {"name": name[:48]}
    registry = er.async_get(hass)
    candidates = {}
    for entity in entities:
        if not isinstance(entity, str) or "." not in entity:
            raise Invalid("source_changed")
        entry = registry.async_get(entity)
        state = hass.states.get(entity)
        slot = None
        if entry and state:
            cls = state.attributes.get("device_class")
            if entry.domain == "switch":
                slot = "outlet" if cls == "outlet" else "channels"
            elif entry.domain == "sensor" and cls in ("temperature", "humidity", "power", "energy"):
                slot = cls
            elif entry.domain in ("climate", "light"):
                slot = entry.domain
        if not slot or not eligible(entry, slot):
            if strict:
                raise Invalid("unsupported")
            continue
        candidates.setdefault(slot, []).append(entity)
    for slot, items in candidates.items():
        if slot == "channels":
            draft[slot] = sorted(items)
        elif len(items) == 1:
            draft[slot] = items[0]
        elif strict:
            raise Invalid("duplicate")
    slots = set(draft) & SLOTS.keys()
    if not slots:
        raise Invalid("incomplete")
    for template, fields in TEMPLATES.items():
        if template == "outlet" and not {"outlet", "power"}.issubset(slots):
            continue
        if template == "environment" and slots != set(fields):
            continue
        if slots.issubset(fields) and not (template == "channels" and len(draft["channels"]) < 2):
            draft["template"] = template
            return draft
    raise Invalid("unsupported")


def exclusions(hass, config):
    registry = er.async_get(hass)
    return sorted(set(config["exclude"]) | {
        entry.entity_id for key in config["denied"] if (entry := registry.async_get(key))
    })


def backup(hass, config):
    # Explicit projection. No driver state, host, token, pairing or runtime objects.
    return {"version": 1, "exclude": exclusions(hass, config), "devices": [
        {**form_values(hass, device), "template": device["template"], "name": device["name"],
         "anchor": device["anchor"], "refs": device["sources"]}
        for device in config["devices"]
    ]}


def decode(text):
    if not isinstance(text, str) or len(text) > 512000:
        raise Invalid("unsupported")
    try:
        payload = json.loads(text)
    except (ValueError, RecursionError):
        raise Invalid("unsupported") from None
    if not isinstance(payload, dict) or payload.get("version") != 1:
        raise Invalid("unsupported")
    return payload


def restore(hass, form, data):
    try:
        if set(data) != {"version", "exclude", "devices"} or not 1 <= len(data["devices"]) <= 100:
            raise Invalid("incomplete")
        devices = []
        for item in data["devices"]:
            # Never believe imported entity addresses, profiles or permissions.
            # Resolve each original binding locally, including its device/platform.
            refs = item["refs"]
            if not 1 <= len(refs) <= 11 or any(r["slot"] not in SLOTS for r in refs):
                raise Invalid("unsupported")
            for ref in refs:
                resolve(hass, ref)
            fields = form_values(hass, {"sources": refs})
            fields.update({k: item[k] for k in ("name", "template", "idle_w", "active_w") if k in item})
            if fields["template"] not in TEMPLATES:
                raise Invalid("unsupported")
            device, = compile_config(hass, {**fields, "address": form["address"],
                                             "port": form["port"]})["devices"]
            if len(device["sources"]) != len(refs):
                raise Invalid("duplicate")
            retain_anchor(device, item["anchor"])
            devices.append(device)
        return assemble(hass, form, devices, data["exclude"])
    except Invalid:
        raise
    except (KeyError, TypeError, ValueError, AttributeError, OverflowError):
        raise Invalid("unsupported") from None


def retain_anchor(device, anchor):
    if any(ref["id"] == anchor and ref["slot"] not in ("power", "energy")
           for ref in device["sources"]):
        device["anchor"] = anchor


def preview(hass, config, previous):
    descriptions = {
        "light": "Lightbulb ↔ On",
        "temperature": "TemperatureSensor → °C",
        "humidity": "HumiditySensor → %",
        "channels": "Switch ↔ On",
        "outlet": "Outlet ↔ On",
        "power": "W → OutletInUse",
        "energy": "kWh → HA only",
        "climate": "HeaterCooler ↔ off/cool",
    }
    def keys(plan):
        return {(d["anchor"], r["slot"], r["id"])
                for d in plan.get("devices", []) for r in d["sources"]}

    old, new = keys(previous), keys(config)
    lines = [f'{config["address"]}:{config["port"]}']
    for device in config["devices"]:
        name = re.sub(r"[^\w .-]", " ", device["name"])
        lines.append(f'**{name}** · {device["template"]}')
        for ref in device["sources"]:
            slot = ref["slot"]
            mark = "=" if (device["anchor"], slot, ref["id"]) in old else "+"
            extra = " / Brightness" if ref["dimmable"] else ""
            lines.append(f"{mark} `{resolve(hass, ref)}` {descriptions[slot]}{extra}")
        if "ac" in device:
            ac = device["ac"]
            lines.append(f'{ac["min"]}–{ac["max"]} °C / {ac["step"]} °C '
                         f'fan={",".join(ac["speeds"]) or "—"} swing={ac["swing"]}')
        if "idle_w" in device:
            lines.append(f'≤ {device["idle_w"]} W → 0 · ≥ {device["active_w"]} W → 1')
    for device in previous.get("devices", []):
        for ref in device["sources"]:
            if (device["anchor"], ref["slot"], ref["id"]) not in new:
                try:
                    source = resolve(hass, ref)
                except Invalid:
                    source = "?"
                lines.append(f'− `{source}` ({ref["slot"]})')
    lines.extend(f"⊘ `{entity}`" for entity in config["exclude"])
    return "  \n".join(lines)


class MappingSteps:
    editing = False

    def _compile(self):
        form = self.form
        for entity, expected in self.draft_bindings.items():
            entry = er.async_get(self.hass).async_get(entity)
            if not entry or binding_proof(entry) != expected:
                raise Invalid("source_changed")
        if form.get("import_json"):
            return restore(self.hass, form, decode(form["import_json"]))
        devices = list(self.previous.get("devices", []))
        target = form.get("target", "add")
        if target == "add":
            devices.extend(compile_config(self.hass, form)["devices"])
        elif target != "bridge":
            index = int(target)
            if form.get("remove"):
                devices.pop(index)
            else:
                updated = compile_config(self.hass, form)["devices"]
                if len(updated) != 1:
                    raise Invalid("incomplete")
                retain_anchor(updated[0], devices[index]["anchor"])
                devices[index] = updated[0]
        return assemble(self.hass, form, devices, form.get("exclude", []))

    def _suggest(self):
        form = self.form
        target = form.get("target", "add")
        values = {k: form[k] for k in ("address", "port", "exclude", "target") if k in form}
        if form.get("remove") and not target.isdigit():
            raise Invalid("incomplete")
        if form.get("import_json"):
            if target != "add" or form.get("remove") or form.get("device"):
                raise Invalid("incomplete")
            payload = decode(form["import_json"])
            if "entities" not in payload:
                return False
            if (set(payload) != {"version", "entities", "name"}
                    or not isinstance(payload["name"], str)
                    or not isinstance(payload["entities"], dict)
                    or not 1 <= len(payload["entities"]) <= 11 or target != "add"):
                raise Invalid("unsupported")
            registry = er.async_get(self.hass)
            for entity, expected in payload["entities"].items():
                entry = registry.async_get(entity)
                if not entry or binding_proof(entry) != expected:
                    raise Invalid("source_changed")
            self.draft_bindings = payload["entities"]
            values.update(propose(self.hass, payload["entities"], payload["name"], True))
        elif form.get("device") and target == "add":
            device = dr.async_get(self.hass).async_get(form["device"])
            if not device or device.disabled_by:
                raise Invalid("source_changed")
            entities = er.async_entries_for_device(er.async_get(self.hass), device.id)
            values.update(propose(self.hass, [e.entity_id for e in entities],
                                  device.name_by_user or device.name or "", False))
        elif target.isdigit() and not form.get("remove") and self.loaded != target:
            item = self.previous["devices"][int(target)]
            values.update(form_values(self.hass, item))
            values.update(template=item["template"], name=item["name"])
        else:
            return False
        self.form, self.loaded = values, target
        return True

    async def _select(self, step, user_input=None, error=None):
        if user_input is None:
            self.previous = dict(self.config_entry.options) if self.editing else {}
            self.loaded = None
            self.draft_bindings = {}
            self.form = {}
            if self.previous:
                self.form = {k: self.previous[k] for k in ("address", "port")}
                self.form["exclude"] = exclusions(self.hass, self.previous)
        else:
            self.form = user_input
            if not error:
                try:
                    if not self._suggest():
                        self.pending = self._compile()
                        return await self.async_step_confirm()
                except Invalid as exc:
                    error = str(exc)
        return self.async_show_form(
            step_id=step,
            data_schema=self.add_suggested_values_to_schema(form_schema(self.previous), self.form),
            errors={"base": error} if error else {},
        )

    async def async_step_confirm(self, user_input=None):
        if self.editing and self.config_entry.options != self.previous:
            return self.async_abort(reason="changed")
        try:
            if self._compile() != self.pending:
                raise Invalid("source_changed")
        except Invalid as exc:
            return await self._select("init" if self.editing else "user", self.form, str(exc))
        if user_input and user_input.get("approved") and user_input.get("exclusive"):
            if self.editing:
                return self.async_create_entry(title="", data=self.pending)
            self._abort_if_unique_id_configured()
            return self.async_create_entry(title=TITLE, data={}, options=self.pending)
        return self.async_show_form(
            step_id="confirm",
            description_placeholders={"plan": preview(self.hass, self.pending, self.previous)},
            data_schema=vol.Schema({
                vol.Required("approved", default=False): bool,
                vol.Required("exclusive", default=False): bool,
            }),
            errors={"base": "approval"} if user_input else {},
        )


class FusionFlow(MappingSteps, config_entries.ConfigFlow, domain=DOMAIN):
    VERSION = 1

    async def async_step_user(self, user_input=None):
        await self.async_set_unique_id(DOMAIN)
        self._abort_if_unique_id_configured()
        return await self._select("user", user_input)

    @staticmethod
    @callback
    def async_get_options_flow(config_entry):
        return FusionOptions()


class FusionOptions(MappingSteps, config_entries.OptionsFlowWithReload):
    editing = True

    async def async_step_init(self, user_input=None):
        return await self._select("init", user_input)
