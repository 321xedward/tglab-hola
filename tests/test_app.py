import pytest
from fastapi.testclient import TestClient

from app.config import load_settings
from app.main import app

ENV_VARS = ["APP_MARKET", "APP_MARKET_LABEL", "TIP_ENABLED", "AWS_REGION", "APP_ENV", "PORT", "APP_VERSION"]


@pytest.fixture(autouse=True)
def clean_env(monkeypatch):
    for name in ENV_VARS:
        monkeypatch.delenv(name, raising=False)


@pytest.fixture
def client():
    return TestClient(app)


def test_health(client):
    r = client.get("/health")
    assert r.status_code == 200
    assert r.text == "ok"
    assert r.headers["content-type"].startswith("text/plain")


def test_root_defaults(client):
    r = client.get("/")
    assert r.status_code == 200
    assert r.json() == {
        "mensaje": "¡Hola desde México!",
        "mercado": "MX",
        "mercado_label": "México",
        "propina": True,
        "region": "local",
        "ambiente": "local",
        "version": "dev",
    }


def test_root_mx(client, monkeypatch):
    monkeypatch.setenv("APP_MARKET", "MX")
    monkeypatch.setenv("AWS_REGION", "us-east-1")
    monkeypatch.setenv("APP_ENV", "dev")
    body = client.get("/").json()
    assert body["mercado"] == "MX"
    assert body["propina"] is True
    assert body["region"] == "us-east-1"
    assert body["ambiente"] == "dev"


def test_root_es(client, monkeypatch):
    monkeypatch.setenv("APP_MARKET", "es")
    monkeypatch.setenv("AWS_REGION", "us-west-2")
    body = client.get("/").json()
    assert body["mercado"] == "ES"
    assert body["mercado_label"] == "España"
    assert body["mensaje"] == "¡Hola desde España!"
    assert body["propina"] is False
    assert body["region"] == "us-west-2"


def test_explicit_label(client, monkeypatch):
    monkeypatch.setenv("APP_MARKET", "ES")
    monkeypatch.setenv("APP_MARKET_LABEL", "Madrid")
    body = client.get("/").json()
    assert body["mercado_label"] == "Madrid"
    assert body["mensaje"] == "¡Hola desde Madrid!"


@pytest.mark.parametrize(
    "market,raw,expected",
    [
        ("MX", "false", False),
        ("MX", "FALSE", False),
        ("ES", "true", True),
        ("ES", "True", True),
        ("MX", "yes", True),
        ("ES", "1", False),
    ],
)
def test_tip_enabled(client, monkeypatch, market, raw, expected):
    monkeypatch.setenv("APP_MARKET", market)
    monkeypatch.setenv("TIP_ENABLED", raw)
    assert client.get("/").json()["propina"] is expected


def test_invalid_market_falls_back_to_mx(client, monkeypatch):
    monkeypatch.setenv("APP_MARKET", "AR")
    body = client.get("/").json()
    assert body["mercado"] == "MX"
    assert body["mercado_label"] == "México"


def test_version_from_env(client, monkeypatch):
    monkeypatch.setenv("APP_VERSION", "6960d74")
    assert client.get("/").json()["version"] == "6960d74"


def test_version_blank_falls_back_to_dev(client, monkeypatch):
    monkeypatch.setenv("APP_VERSION", "  ")
    assert client.get("/").json()["version"] == "dev"


@pytest.mark.parametrize(
    "raw,expected", [(None, 8080), ("9090", 9090), ("abc", 8080), ("0", 8080), ("70000", 8080)]
)
def test_port(monkeypatch, raw, expected):
    if raw is not None:
        monkeypatch.setenv("PORT", raw)
    assert load_settings().port == expected
