from fastapi import FastAPI
from fastapi.responses import PlainTextResponse

from app.config import load_settings

app = FastAPI(title="tglab-hola", docs_url=None, redoc_url=None, openapi_url=None)


@app.get("/health", response_class=PlainTextResponse)
def health() -> str:
    return "ok"


@app.get("/")
def root() -> dict:
    s = load_settings()
    return {
        "mensaje": f"¡Hola desde demo {s.market_label}!",
        "mercado": s.market,
        "mercado_label": s.market_label,
        "propina": s.tip_enabled,
        "region": s.region,
        "ambiente": s.env,
        "version": s.version,
    }
