import logging
import os
from dataclasses import dataclass

logger = logging.getLogger("hola")

MARKETS = {
    "MX": {"label": "México", "tip": True},
    "ES": {"label": "España", "tip": False},
}
DEFAULT_MARKET = "MX"
DEFAULT_PORT = 8080


@dataclass(frozen=True)
class Settings:
    market: str
    market_label: str
    tip_enabled: bool
    region: str
    env: str
    port: int
    version: str


def _env(name: str) -> str:
    return os.environ.get(name, "").strip()


def _parse_bool(raw: str, default: bool) -> bool:
    value = raw.lower()
    if value == "true":
        return True
    if value == "false":
        return False
    if value:
        logger.warning("TIP_ENABLED=%r no es válido; se usa %s", raw, default)
    return default


def _parse_port(raw: str) -> int:
    if not raw:
        return DEFAULT_PORT
    try:
        port = int(raw)
    except ValueError:
        port = 0
    if not 1 <= port <= 65535:
        logger.warning("PORT=%r no es válido; se usa %d", raw, DEFAULT_PORT)
        return DEFAULT_PORT
    return port


def load_settings() -> Settings:
    raw_market = _env("APP_MARKET")
    market = raw_market.upper()
    if market not in MARKETS:
        if raw_market:
            logger.warning(
                "APP_MARKET=%r no es válido; se usa %s", raw_market, DEFAULT_MARKET
            )
        market = DEFAULT_MARKET
    defaults = MARKETS[market]

    return Settings(
        market=market,
        market_label=_env("APP_MARKET_LABEL") or defaults["label"],
        tip_enabled=_parse_bool(_env("TIP_ENABLED"), defaults["tip"]),
        region=_env("AWS_REGION") or "local",
        env=_env("APP_ENV") or "local",
        port=_parse_port(_env("PORT")),
        version=_env("APP_VERSION") or "dev",
    )
