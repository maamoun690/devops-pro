from app import app

def test_home():
    r = app.test_client().get("/")
    assert r.status_code == 200
    assert r.json["message"] == "Hello DevOps"

def test_health():
    assert app.test_client().get("/health").json["status"] == "ok"