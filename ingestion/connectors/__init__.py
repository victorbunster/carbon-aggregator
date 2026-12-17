"""Connectors, one per source. Each is registered here by its command-line name."""
from .auslci import AusLCI
from .custom import Custom
from .epd_australasia import EPDAustralasia
from .nabers import Nabers
from .rebuilt_pcf import RebuiltPCF

CONNECTORS = {c.name: c for c in (Nabers, AusLCI, EPDAustralasia, RebuiltPCF, Custom)}
