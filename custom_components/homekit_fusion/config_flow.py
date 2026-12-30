"""One private bridge, with an explicit allowlist and a second approval step."""

import hashlib
import json
import re

import probatio as vol

from homeassistant import config_entries
from homeassistant.core import callback
from homeassistant.helpers import device_registry as dr, entity_registry as er, selector

from .const import DEFAULT_PORT, DOMAIN, SLOTS, TEMPLATES, TITLE
from .mapping import Invalid, assemble, compile_config, device_allowed, eligible, resolve


def form_schema(previous=None):
    fields = {
        vol.Optional("template", default="auto"): selector.SelectSelector(
            selector.SelectSelectorConfig(options=["auto", *TEMPLATES], translation_key="template")
        ),
        vol.Optional("name"): str,
        vol.Optional("device"): selector.DeviceSelector(),
        vol.Optional("batch_devices"): selector.DeviceSelector(
            selector.DeviceSelectorConfig(multiple=True)
        ),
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


def propose(hass, entities, name, strict, *, reject_ambiguity=False):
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
        if entry:
            cls = ((state and state.attributes.get("device_class")) or entry.device_class
                   or entry.original_device_class)
            if entry.domain == "switch":
                slot = "outlet" if cls == "outlet" else "channels"
            elif entry.domain == "sensor" and cls in ("temperature", "humidity", "power", "energy"):
                slot = cls
            elif entry.domain in ("climate", "light"):
                slot = entry.domain
        if not slot or not eligible(entry, slot) or not device_allowed(hass, entry):
            if strict:
                raise Invalid("unsupported")
            continue
        candidates.setdefault(slot, []).append(entity)
    for slot, items in candidates.items():
        if slot == "channels":
            draft[slot] = sorted(items)
        elif len(items) == 1:
            draft[slot] = items[0]
        elif strict or reject_ambiguity:
            raise Invalid("duplicate")
    slots = set(draft) & SLOTS.keys()
    if not slots:
        raise Invalid("incomplete")
    for template, fields in TEMPLATES.items():
        if template == "outlet" and "outlet" not in slots:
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


def batch_accessories(hass, form, existing, rows=None, *, skipped=None):
    """Compile a single reviewed update from whole registered devices."""
    ids = form["batch_devices"]
    if (not isinstance(ids, list) or not 1 <= len(ids) <= 100
            or any(not isinstance(key, str) for key in ids) or len(set(ids)) != len(ids)
            or form.get("target", "add") != "add" or form.get("template", "auto") != "auto"
            or any(form.get(k) for k in ("name", "remove", "device", "import_json", *SLOTS))
            or any(form.get(k) is not None for k in ("idle_w", "active_w"))):
        raise Invalid("incomplete")
    devices = dr.async_get(hass)
    registry = er.async_get(hass)
    used = {ref["device"] for item in existing for ref in item["sources"] if ref["device"]}
    excluded = set(form.get("exclude", []))
    connection = {key: form[key] for key in ("address", "port")}
    result = list(existing)
    for key in ids:
        device = devices.async_get(key)
        if not device or device.disabled_by:
            raise Invalid("source_changed")
        if key in used:
            continue
        entries = er.async_entries_for_device(registry, key)
        name = device.name_by_user or device.name or ""
        # Multiple entities competing for the same slot require a named,
        # manual selection. Never publish a partial guess in a batch.
        sources = [e.entity_id for e in entries if e.entity_id not in excluded
                   and (rows is None or e.entity_id in rows and not rows[e.entity_id]["hidden"])]
        try:
            draft = propose(hass, sources, name, False, reject_ambiguity=True)
        except Invalid as exc:
            if str(exc) in ("incomplete", "unsupported"):
                if skipped is not None:
                    skipped.append((key, name))
                continue
            raise
        if rows is not None:
            selected = [draft[slot] for slot in SLOTS if slot != "channels" and slot in draft]
            selected.extend(draft.get("channels", []))
            registry_rows = [rows[source] for source in selected]
            groups = {row["group"] for row in registry_rows}
            if len(groups) != 1:
                raise Invalid("card_split")
            group, = groups
            if any(row["published"] and row["group"] == group for row in rows.values()):
                raise Invalid("duplicate")
            if any(device.get("card_group") == group for device in result):
                raise Invalid("duplicate")
            card_name = registry_rows[0]["name"]
            if not card_name.strip() or not card_name.isprintable() or len(card_name) > 48:
                raise Invalid("incomplete")
            draft["name"] = card_name
        item, = compile_config(hass, {**connection, **draft})["devices"]
        if rows is not None:
            item["card_group"] = group
        result.append(item)
    if len(result) == len(existing):
        raise Invalid("incomplete")
    return result


def backup(hass, config):
    # Explicit projection. No driver state, host, token, pairing or runtime objects.
    return {"version": 1, "exclude": exclusions(hass, config), "devices": [
        {**form_values(hass, device), "template": device["template"], "name": device["name"],
         "anchor": device["anchor"], "refs": device["sources"],
         **({"card_group": device["card_group"]} if "card_group" in device else {})}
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


def restore(hass, form, data, rows=None):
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
            if "card_group" in item:
                from .floorplan import digest

                group = item["card_group"]
                if not isinstance(group, str) or not re.fullmatch(r"[0-9a-f]{32}(?:[0-9a-f]{32})?", group):
                    raise Invalid("source_changed")
                if any((rows.get(resolve(hass, ref), {}).get("group") if rows is not None else
                        digest(["auto", ref["device"] or ref["id"]])) != group
                       for ref in device["sources"]):
                    raise Invalid("source_changed")
                device["card_group"] = group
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


def preview(hass, config, previous, skipped=()):
    descriptions = {
        "light": "Lightbulb ↔ On",
        "temperature": "TemperatureSensor → °C",
        "humidity": "HumiditySensor → %",
        "channels": "Switch ↔ On",
        "outlet": "Outlet ↔ On",
        "power": "W → OutletInUse",
        "energy": "kWh → HA only",
        "climate": "HeaterCooler",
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
            if ref.get("light", {}).get("color"):
                extra += " / Hue / Saturation"
            if "kelvin" in ref.get("light", {}):
                extra += " / ColorTemperature"
            label = descriptions[slot]
            if "idle_w" not in device:
                label = {"outlet": "Switch ↔ On", "power": "W → HA only"}.get(slot, label)
            lines.append(f"{mark} `{resolve(hass, ref)}` {label}{extra}")
        if "ac" in device:
            ac = device["ac"]
            lines.append(f'HeaterCooler ↔ off/{"/".join(ac.get("modes", ["cool"]))} · '
                         f'{ac["min"]}–{ac["max"]} °C / {ac["step"]} °C '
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
    for key, name in skipped:
        name = re.sub(r"[^\w .-]", " ", name or key)
        lines.append(f"⊘ **{name}**")
    return "  \n".join(lines)


class MappingSteps:
    editing = False

    def _shared_rows(self):
        if not self.editing:
            return None
        from .shared import catalog

        rows, self.layout_revision = catalog(self.hass, self.config_entry)
        return rows

    def _check_cards(self, devices, rows, *, replacing=()):
        """Manual options and imports must also respect reviewed splits."""
        if rows is None:
            return
        overrides = self.config_entry.data.get("layout", {})
        released = {ref["id"] for old in replacing for ref in old["sources"]}
        occupied = {rows[entity]["group"] for ref in self.previous["sources"]
                    if ref["id"] not in released and (entity := resolve(self.hass, ref)) in rows}
        for device in devices:
            members = [rows.get(resolve(self.hass, ref)) for ref in device["sources"]]
            if any(not row or row["hidden"] and not row["published"] for row in members):
                raise Invalid("source_changed")
            groups = {row["group"] for row in members}
            if groups & occupied:
                raise Invalid("duplicate")
            occupied.update(groups)
            fixed = any(overrides.get(row["proof"], {}).get("group") for row in members)
            if "card_group" in device:
                if groups != {device["card_group"]}:
                    raise Invalid("card_split")
            elif fixed:
                if len(groups) != 1:
                    raise Invalid("card_split")
                device["card_group"], = groups
            elif len(groups) == 1 and not any(row["published"] for row in members):
                device["card_group"], = groups

    def _compile(self):
        self.layout_revision = None
        self.skipped = []
        form = self.form
        for entity, expected in self.draft_bindings.items():
            entry = er.async_get(self.hass).async_get(entity)
            if not entry or binding_proof(entry) != expected:
                raise Invalid("source_changed")
        if form.get("import_json"):
            if form.get("batch_devices"):
                raise Invalid("incomplete")
            data = decode(form["import_json"])
            rows = self._shared_rows()
            restored = restore(self.hass, form, data, rows)
            self._check_cards(restored["devices"], rows, replacing=self.previous.get("devices", ()))
            # Restoring a mapping must not undo a later local denial.
            excluded = set(restored["exclude"]) | set(form.get("exclude", ()))
            if self.previous:
                excluded.update(exclusions(self.hass, self.previous))
            return assemble(self.hass, form, restored["devices"], sorted(excluded),
                            denied_ids=self.previous.get("denied", ()))
        devices = list(self.previous.get("devices", []))
        target = form.get("target", "add")
        excluded = form.get("exclude", [])
        preserve_denials = form.get("batch_devices") or (target != "bridge" and "exclude" not in form)
        if self.previous and preserve_denials:
            excluded = sorted(set(excluded) | set(exclusions(self.hass, self.previous)))
        if form.get("batch_devices"):
            devices = batch_accessories(self.hass, {**form, "exclude": excluded},
                                        devices, self._shared_rows(), skipped=self.skipped)
        elif target == "add":
            additions = compile_config(self.hass, form)["devices"]
            self._check_cards(additions, self._shared_rows())
            devices.extend(additions)
        elif target != "bridge":
            index = int(target)
            if form.get("remove"):
                devices.pop(index)
            else:
                updated = compile_config(self.hass, form)["devices"]
                if len(updated) != 1:
                    raise Invalid("incomplete")
                retain_anchor(updated[0], devices[index]["anchor"])
                if "card_group" in devices[index]:
                    updated[0]["card_group"] = devices[index]["card_group"]
                self._check_cards(updated, self._shared_rows(), replacing=[devices[index]])
                devices[index] = updated[0]
        denied = self.previous.get("denied", ()) if preserve_denials else ()
        return assemble(self.hass, form, devices, excluded, denied_ids=denied)

    def _suggest(self):
        form = self.form
        target = form.get("target", "add")
        values = {k: form[k] for k in ("address", "port", "exclude", "target") if k in form}
        if form.get("remove") and not target.isdigit():
            raise Invalid("incomplete")
        if form.get("batch_devices"):
            return False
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
            self.layout_revision = None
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
                        self.reviewed_layout_revision = self.layout_revision
                        self.reviewed_skipped = self.skipped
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
            if (self._compile() != self.pending or self.layout_revision != self.reviewed_layout_revision
                    or self.skipped != self.reviewed_skipped):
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
            description_placeholders={"plan": preview(
                self.hass, self.pending, self.previous, self.skipped
            )},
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
