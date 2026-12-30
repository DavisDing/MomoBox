"""An explicit admin action reveals the current code. No URL or log carries it."""

from base64 import b64encode
from io import BytesIO
from pathlib import Path

from aiohttp import web
import pyqrcode

from homeassistant.components.http import (
    HomeAssistantView, KEY_HASS, KEY_HASS_USER, StaticPathConfig,
)

from .const import DOMAIN
from .shared import CardsView, PlanView, SharedView
from homeassistant.components import frontend
from .config_flow import backup
from .mapping import Invalid, check_conflicts, resolve

MODULE = "/api/homekit_fusion/panel.js"


def render_qr(uri):
    output = BytesIO()
    pyqrcode.create(uri).svg(output, scale=6, module_color="#000", background="#FFF")
    return b64encode(output.getvalue()).decode("ascii")


class PairingView(HomeAssistantView):
    url = "/api/homekit_fusion/pairing"
    name = "api:homekit_fusion:pairing"
    requires_auth = True

    @staticmethod
    def _runtime(request):
        user = request.get(KEY_HASS_USER)
        if not user or not user.is_admin or not user.is_active:
            raise web.HTTPForbidden()
        hass = request.app[KEY_HASS]
        runtime = hass.data.get(DOMAIN)
        if (not runtime or not runtime.started or runtime.driver.failed or runtime.coordinator.closed
                or runtime.coordinator.blocked or runtime.coordinator.storage_failed):
            raise web.HTTPServiceUnavailable()
        try:
            check_conflicts(hass, runtime.coordinator.config)
        except Invalid:
            raise web.HTTPServiceUnavailable() from None
        return runtime

    async def post(self, request):
        runtime = self._runtime(request)
        data = await request.json()
        if not isinstance(data, dict):
            raise web.HTTPBadRequest()
        if self._runtime(request) is not runtime:
            raise web.HTTPServiceUnavailable()
        hass = request.app[KEY_HASS]
        driver = runtime.driver
        body = {"paired": driver.state.paired}
        if not driver.state.paired and data.get("reveal") is True:
            qr = await hass.async_add_executor_job(render_qr, driver.accessory.xhm_uri())
            if self._runtime(request) is not runtime:
                raise web.HTTPServiceUnavailable()
            if driver.state.paired:
                body["paired"] = True
            else:
                body.update(qr=qr, pin=driver.state.pincode.decode("ascii"))
        return web.json_response(body, headers={"Cache-Control": "no-store, private"})


class StatusView(HomeAssistantView):
    url = "/api/homekit_fusion/status"
    name = "api:homekit_fusion:status"
    requires_auth = True

    async def get(self, request):
        user = request.get(KEY_HASS_USER)
        if not user or not user.is_admin or not user.is_active:
            raise web.HTTPForbidden()
        hass = request.app[KEY_HASS]
        runtime = hass.data.get(DOMAIN)
        if not runtime or not runtime.started:
            raise web.HTTPServiceUnavailable()
        coordinator = runtime.coordinator
        bindings = {b.ref["id"] for b in coordinator.bindings.values()}
        confirmed = {b.ref["id"] for b in coordinator.bindings.values() if b.confirmed is not None}
        devices = []
        for device in coordinator.config["devices"]:
            sources = []
            for ref in device["sources"]:
                try:
                    entity = resolve(hass, ref)
                except Invalid:
                    entity = None
                sources.append({"slot": ref["slot"], "entity": entity,
                                "bridged": ref["id"] in bindings,
                                "available": bool(entity and ref["id"] in confirmed)})
            devices.append({"name": device["name"], "sources": sources})
        return web.json_response({
            "paired": runtime.driver.state.paired,
            "blocked": coordinator.blocked or coordinator.storage_failed or runtime.driver.failed,
            "devices": devices, "backup": backup(hass, coordinator.config),
        }, headers={"Cache-Control": "no-store, private"})


async def register(hass):
    await hass.http.async_register_static_paths([
        StaticPathConfig(MODULE, str(Path(__file__).with_name("panel.js")), False)
    ])
    cards = "/api/homekit_fusion/cards.js"
    await hass.http.async_register_static_paths([
        StaticPathConfig(cards, str(Path(__file__).with_name("cards.js")), False)
    ])
    frontend.add_extra_js_url(hass, cards)
    hass.http.register_view(SharedView())
    hass.http.register_view(PlanView())
    hass.http.register_view(CardsView())
    hass.http.register_view(PairingView())
    hass.http.register_view(StatusView())
