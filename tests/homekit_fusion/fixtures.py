"""Only synthetic sources. No access to an existing HA configuration."""
from homeassistant import loader
from homeassistant.config_entries import ConfigEntries
from homeassistant.core import HomeAssistant
from homeassistant.helpers import device_registry as dr, entity_registry as er, frame

SOURCES = {
    "sensor.indoor": ("77", {"device_class": "temperature", "unit_of_measurement": "°F"}),
    "sensor.relative": ("48", {"device_class": "humidity", "unit_of_measurement": "%"}),
    "switch.east": ("off", {}),
    "switch.west": ("on", {}),
    "switch.plug": ("on", {"device_class": "outlet"}),
    "sensor.watts": ("4.5", {"device_class": "power", "unit_of_measurement": "W"}),
    "sensor.total": ("3.8", {"device_class": "energy", "unit_of_measurement": "kWh"}),
    "climate.study": ("cool", {
        "supported_features": 41, "hvac_modes": ["off", "cool"],
        "hvac_action": "cooling", "min_temp": 16, "max_temp": 30,
        "target_temp_step": 0.5, "temperature": 24, "current_temperature": 26,
        "fan_modes": ["low", "medium", "high"], "fan_mode": "medium",
        "swing_modes": ["off", "on"], "swing_mode": "off",
    }),
}


async def make_hass(directory):
    hass = HomeAssistant(directory)
    loader.async_setup(hass)
    frame.async_setup(hass)
    hass.config_entries = ConfigEntries(hass, {})
    await hass.config_entries.async_initialize()
    dr.async_setup(hass)
    await dr.async_load(hass, load_empty=True)
    await er.async_load(hass, load_empty=True)
    for entity, (value, attrs) in SOURCES.items():
        domain, key = entity.split(".")
        er.async_get(hass).async_get_or_create(domain, "fixture", key, suggested_object_id=key)
        hass.states.async_set(entity, value, {**attrs, "friendly_name": key.title()})
    return hass
