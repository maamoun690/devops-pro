import pytest

from app import create_app


@pytest.fixture
def client():
    return create_app("sqlite:///:memory:").test_client()


def register(client):
    return client.post("/api/households", json={"name": "Maison"}).json["api_key"]


def check(client, key, before, after, hours=7):
    return client.post("/api/night-checks", headers={"X-API-Key": key},
                       json={"before_m3": before, "after_m3": after, "hours": hours})


def test_health(client):
    assert client.get("/health").json["status"] == "ok"


def test_requires_api_key(client):
    assert client.post("/api/night-checks", json={}).status_code == 401
    assert client.get("/api/night-checks").status_code == 401


def test_household_needs_name(client):
    assert client.post("/api/households", json={"name": " "}).status_code == 400


def test_no_leak(client):
    response = check(client, register(client), 100.000, 100.000)
    assert response.status_code == 201
    assert response.json["leak"] is False
    assert response.json["estimated_loss_l_per_year"] == 0


def test_leak_detected(client):
    response = check(client, register(client), 100.000, 100.050)
    assert response.json["leak"] is True
    assert response.json["flow_l_per_h"] == pytest.approx(50 / 7, rel=1e-2)
    assert response.json["estimated_loss_l_per_year"] > 0


@pytest.mark.parametrize("before,after,hours", [(5, 4, 7), (-1, 1, 7), (1, 2, 0), (1, 2, 30)])
def test_invalid_values(client, before, after, hours):
    assert check(client, register(client), before, after, hours).status_code == 400


def test_history_is_private(client):
    key_a, key_b = register(client), register(client)
    check(client, key_a, 10, 10)
    assert len(client.get("/api/night-checks", headers={"X-API-Key": key_a}).json) == 1
    assert client.get("/api/night-checks", headers={"X-API-Key": key_b}).json == []


import assistant


def ask(client, key, message):
    return client.post("/api/assistant", headers={"X-API-Key": key}, json={"message": message})


def test_assistant_requires_key(client):
    assert client.post("/api/assistant", json={"message": "hi"}).status_code == 401


def test_assistant_basic_mode(client, monkeypatch):
    monkeypatch.delenv("ANTHROPIC_API_KEY", raising=False)
    response = ask(client, register(client), "ma chasse d'eau fuit")
    assert response.status_code == 200
    assert response.json["source"] == "basic"
    assert response.json["reply"]


@pytest.mark.parametrize("message", ["", "x" * 501])
def test_assistant_rejects_bad_message(client, message):
    assert ask(client, register(client), message).status_code == 400


def test_assistant_uses_ai_when_configured(client, monkeypatch):
    monkeypatch.setenv("ANTHROPIC_API_KEY", "test")
    monkeypatch.setattr(assistant, "call_claude", lambda message, history, checks: "answer")
    response = ask(client, register(client), "bonjour")
    assert response.json == {"reply": "answer", "source": "ai"}


def test_assistant_falls_back_on_error(client, monkeypatch):
    def boom(*args):
        raise RuntimeError("down")

    monkeypatch.setenv("ANTHROPIC_API_KEY", "test")
    monkeypatch.setattr(assistant, "call_claude", boom)
    assert ask(client, register(client), "bonjour").json["source"] == "basic"