"""Exercise the installed Core's actual native HomeKit accessory factory offline."""
import tempfile
import unittest

from homeassistant.components.homekit.accessories import (
    HomeDriver, async_resolve_accessory_type, get_accessory,
)
from homeassistant.components.homekit.aidmanager import AccessoryAidStorage
from homeassistant.components.homekit.iidmanager import AccessoryIIDStorage

from fixtures import SOURCES, make_hass


class NativeTest(unittest.IsolatedAsyncioTestCase):
    async def test_native_accessory_tree(self):
        with tempfile.TemporaryDirectory() as tmp:
            hass = await make_hass(tmp)
            try:
                iids = AccessoryIIDStorage(hass, "fixture")
                aids = AccessoryAidStorage(hass, "fixture")
                await iids.async_initialize()
                await aids.async_initialize()
                driver = HomeDriver(hass, "fixture", "Sample", "Sample", iids,
                                    loop=hass.loop, address="127.0.0.1", advertise=False)
                seen = set()
                tree = {}
                for entity in SOURCES:
                    state = hass.states.get(entity)
                    config = {}
                    async_resolve_accessory_type(aids, state, config, allow_auto=True)
                    aid = aids.get_or_allocate_aid_for_entity_id(entity)
                    acc = get_accessory(hass, driver, state, aid, config)
                    if acc:
                        self.assertNotIn(acc.aid, seen)
                        seen.add(acc.aid)
                        tree[entity] = [s.display_name for s in acc.services[1:]]
                self.assertEqual(tree, {
                    "sensor.indoor": ["TemperatureSensor"],
                    "sensor.relative": ["HumiditySensor"],
                    "switch.east": ["Switch"], "switch.west": ["Switch"],
                    "switch.plug": ["Outlet"], "climate.study": ["HeaterCooler"],
                })
            finally:
                await hass.async_stop(force=True)
