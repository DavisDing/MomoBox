"""Private HomeKit Fusion bridge."""

DOMAIN = "homekit_fusion"
TITLE = "HomeKit Fusion"
VERSION = "0.4.0"
PANEL = "homekit-fusion"
DEFAULT_PORT = 21284
SLOTS = {
    "light": "light",
    "temperature": "sensor",
    "humidity": "sensor",
    "channels": "switch",
    "outlet": "switch",
    "power": "sensor",
    "energy": "sensor",
    "climate": "climate",
}
GROUPS = {
    "light": ("light",),
    "environment": ("temperature", "humidity"),
    "channels": ("channels",),
    "outlet": ("outlet", "power", "energy"),
    "climate": ("climate",),
}
TEMPLATES = {**GROUPS, "mixed": ("light", "channels", "temperature", "humidity")}
