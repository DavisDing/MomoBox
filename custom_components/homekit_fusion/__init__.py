"""HomeKit Fusion — one private HA config entry."""

import asyncio

from homeassistant.components import frontend, panel_custom, zeroconf
from homeassistant.const import EVENT_HOMEASSISTANT_STOP
from homeassistant.exceptions import ConfigEntryError, ConfigEntryNotReady

from . import pairing
from .bridge import Runtime
from .const import DOMAIN, PANEL, TITLE
from .mapping import Invalid, check_conflicts


async def async_setup(hass, config):
    await pairing.register(hass)
    return True


async def async_setup_entry(hass, entry):
    if DOMAIN in hass.data or not entry.options.get("sources"):
        raise ConfigEntryError("Check the Fusion entry and its approved sources")
    try:
        check_conflicts(hass, entry.options)
    except Invalid:
        raise ConfigEntryError("Review Fusion sources and native HomeKit filters") from None

    runtime = Runtime(hass, entry.entry_id, entry.options)
    zc = await zeroconf.async_get_async_instance(hass)
    preparation = hass.async_add_executor_job(
        runtime.prepare, entry.data.get("initialized", False), zc
    )
    try:
        await asyncio.shield(preparation)
    except asyncio.CancelledError:
        try:
            await preparation
        finally:
            await runtime.stop()
        raise
    except Exception:
        raise ConfigEntryError(
            "Cannot prepare Fusion. Check private state, lock and Core compatibility. "
            "Restore the matching backup if needed. Do not reset pairing."
        ) from None

    try:
        if not entry.data.get("initialized"):
            hass.config_entries.async_update_entry(entry, data={**entry.data, "initialized": True})
        await runtime.start()
        await panel_custom.async_register_panel(
            hass, PANEL, PANEL, sidebar_title=TITLE, sidebar_icon="mdi:home-automation",
            module_url=pairing.MODULE, require_admin=True,
        )
    except OSError:
        await runtime.stop()
        raise ConfigEntryNotReady("Check Fusion LAN address, port and mDNS") from None
    except BaseException:
        await runtime.stop()
        raise
    entry.runtime_data = hass.data[DOMAIN] = runtime
    entry.async_on_unload(hass.bus.async_listen_once(EVENT_HOMEASSISTANT_STOP, runtime.stop))


async def async_unload_entry(hass, entry):
    hass.data.pop(DOMAIN, None)
    frontend.async_remove_panel(hass, PANEL)
    await entry.runtime_data.stop()
