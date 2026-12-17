# upgrade-goutte.ps1 - run inside the devops-pro folder
# Turns the demo API into "Goutte": a water-leak detector (API + PostgreSQL + web UI)
$ErrorActionPreference = "Stop"
if (-not (Test-Path "app.py")) { throw "Run this script from inside the devops-pro folder." }
$root = (Get-Location).Path

function Write-File($path, $content) {
    $full = Join-Path $root $path
    New-Item -ItemType Directory -Force -Path (Split-Path $full) | Out-Null
    [IO.File]::WriteAllText($full, $content)   # UTF-8 without BOM
    Write-Host "updated $path"
}

Write-File "app.py" @'
import hashlib
import math
import os
import secrets
import time
from datetime import datetime, timezone

from flask import Flask, g, jsonify, request, send_from_directory
from flask_sqlalchemy import SQLAlchemy
from prometheus_client import CONTENT_TYPE_LATEST, Counter, Histogram, generate_latest
from sqlalchemy.exc import SQLAlchemyError

db = SQLAlchemy()
CHECKS = Counter("goutte_night_checks_total", "Night checks submitted", ["result"])
LATENCY = Histogram("goutte_request_seconds", "Request latency", ["endpoint"])
THRESHOLD = float(os.getenv("LEAK_THRESHOLD_L_PER_H", "1.0"))


def now():
    return datetime.now(timezone.utc)


class Household(db.Model):
    id = db.Column(db.Integer, primary_key=True)
    name = db.Column(db.String(80), nullable=False)
    key_hash = db.Column(db.String(64), unique=True, nullable=False)
    created_at = db.Column(db.DateTime(timezone=True), default=now)


class NightCheck(db.Model):
    id = db.Column(db.Integer, primary_key=True)
    household_id = db.Column(db.Integer, db.ForeignKey("household.id"), nullable=False, index=True)
    before_m3 = db.Column(db.Float, nullable=False)
    after_m3 = db.Column(db.Float, nullable=False)
    hours = db.Column(db.Float, nullable=False)
    flow_l_per_h = db.Column(db.Float, nullable=False)
    leak = db.Column(db.Boolean, nullable=False)
    created_at = db.Column(db.DateTime(timezone=True), default=now)

    def to_dict(self):
        return {
            "id": self.id,
            "before_m3": self.before_m3,
            "after_m3": self.after_m3,
            "hours": self.hours,
            "flow_l_per_h": round(self.flow_l_per_h, 2),
            "leak": self.leak,
            "estimated_loss_l_per_year": round(self.flow_l_per_h * 24 * 365) if self.leak else 0,
            "created_at": self.created_at.isoformat(),
        }


def hash_key(key):
    return hashlib.sha256(key.encode()).hexdigest()


def body():
    data = request.get_json(silent=True)
    return data if isinstance(data, dict) else {}


def number(data, key):
    try:
        value = float(data[key])
    except (KeyError, TypeError, ValueError):
        raise ValueError(f"{key} must be a number")
    if not math.isfinite(value):
        raise ValueError(f"{key} must be a finite number")
    return value


def error(message, code):
    return jsonify(error=message), code


def init_db(app):
    for _ in range(15):  # the database may still be starting
        try:
            with app.app_context():
                db.create_all()
            return
        except SQLAlchemyError:
            time.sleep(2)
    raise RuntimeError("database unreachable")


def create_app(db_uri=None):
    app = Flask(__name__)
    app.config["SQLALCHEMY_DATABASE_URI"] = db_uri or os.getenv("DATABASE_URL", "sqlite:///goutte.db")
    app.config["MAX_CONTENT_LENGTH"] = 10_000
    db.init_app(app)
    init_db(app)

    def authenticate():
        key = request.headers.get("X-API-Key", "")
        if not key:
            return None
        return Household.query.filter_by(key_hash=hash_key(key)).first()

    @app.before_request
    def start_timer():
        g.start = time.perf_counter()

    @app.after_request
    def finish(response):
        if request.url_rule is not None and hasattr(g, "start"):
            LATENCY.labels(request.url_rule.rule).observe(time.perf_counter() - g.start)
        response.headers["X-Content-Type-Options"] = "nosniff"
        response.headers["X-Frame-Options"] = "DENY"
        response.headers["Referrer-Policy"] = "no-referrer"
        return response

    @app.get("/")
    def index():
        return send_from_directory(app.static_folder, "index.html")

    @app.get("/health")
    def health():
        return jsonify(status="ok")

    @app.get("/metrics")
    def metrics():
        return generate_latest(), 200, {"Content-Type": CONTENT_TYPE_LATEST}

    @app.post("/api/households")
    def create_household():
        name = str(body().get("name", "")).strip()
        if not 1 <= len(name) <= 80:
            return error("name must be 1-80 characters", 400)
        api_key = secrets.token_urlsafe(32)
        household = Household(name=name, key_hash=hash_key(api_key))
        db.session.add(household)
        db.session.commit()
        return jsonify(id=household.id, name=household.name, api_key=api_key), 201

    @app.post("/api/night-checks")
    def create_check():
        household = authenticate()
        if household is None:
            return error("missing or invalid X-API-Key", 401)
        data = body()
        try:
            before = number(data, "before_m3")
            after = number(data, "after_m3")
            hours = number(data, "hours")
        except ValueError as exc:
            return error(str(exc), 400)
        if before < 0 or after < before:
            return error("after_m3 must be >= before_m3 >= 0", 400)
        if not 0.5 <= hours <= 24:
            return error("hours must be between 0.5 and 24", 400)
        flow = (after - before) * 1000 / hours
        check = NightCheck(household_id=household.id, before_m3=before, after_m3=after,
                           hours=hours, flow_l_per_h=flow, leak=flow > THRESHOLD)
        db.session.add(check)
        db.session.commit()
        CHECKS.labels("leak" if check.leak else "ok").inc()
        return jsonify(check.to_dict()), 201

    @app.get("/api/night-checks")
    def list_checks():
        household = authenticate()
        if household is None:
            return error("missing or invalid X-API-Key", 401)
        rows = (NightCheck.query.filter_by(household_id=household.id)
                .order_by(NightCheck.id.desc()).limit(30).all())
        return jsonify([row.to_dict() for row in rows])

    return app
'@

Write-File "static/index.html" @'
<!doctype html>
<html lang="fr">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Goutte - détecteur de fuites d'eau</title>
<style>
  :root { color-scheme: light dark; font-family: system-ui, sans-serif; }
  main { max-width: 520px; margin: 0 auto; padding: 1.5rem 1rem; }
  input, button { font: inherit; padding: .6rem; margin: .25rem 0; width: 100%; box-sizing: border-box; }
  button { cursor: pointer; }
  .card { border: 1px solid #8884; border-radius: 12px; padding: 1rem; margin: 1rem 0; }
  #result { font-weight: 600; }
  ul { padding-left: 1.2rem; }
</style>
</head>
<body>
<main>
  <h1>💧 Goutte</h1>
  <p>Notez le compteur d'eau avant de dormir et au réveil, sans utiliser d'eau entre les deux.</p>

  <section id="signup" class="card">
    <input id="name" placeholder="Nom du foyer" maxlength="80">
    <button id="create">Créer mon foyer</button>
  </section>

  <section id="check" class="card" hidden>
    <label>Compteur avant de dormir (m³)<input id="before" type="number" step="0.001" min="0"></label>
    <label>Compteur au réveil (m³)<input id="after" type="number" step="0.001" min="0"></label>
    <label>Heures entre les deux<input id="hours" type="number" step="0.5" min="0.5" max="24" value="7"></label>
    <button id="send">Vérifier</button>
    <p id="result"></p>
  </section>

  <section>
    <h2>Historique</h2>
    <ul id="history"></ul>
  </section>
  <p><small>Estimation indicative : elle détecte les fuites qui font tourner le compteur pendant la nuit.</small></p>
</main>
<script>
const $ = (id) => document.getElementById(id);
let key = localStorage.getItem("goutte_key");

async function api(path, body) {
  const options = { headers: { "X-API-Key": key || "", "Content-Type": "application/json" } };
  if (body) { options.method = "POST"; options.body = JSON.stringify(body); }
  const response = await fetch(path, options);
  const data = await response.json();
  if (!response.ok) throw new Error(data.error || "Erreur");
  return data;
}

async function load() {
  const rows = await api("/api/night-checks");
  $("history").replaceChildren(...rows.map((c) => {
    const li = document.createElement("li");
    li.textContent = c.created_at.slice(0, 10) + " : " + c.flow_l_per_h + " L/h " + (c.leak ? "⚠️ fuite probable" : "✅ OK");
    return li;
  }));
}

function render() {
  $("signup").hidden = !!key;
  $("check").hidden = !key;
  if (key) load().catch((e) => alert(e.message));
}

$("create").onclick = async () => {
  try {
    const household = await api("/api/households", { name: $("name").value });
    key = household.api_key;
    localStorage.setItem("goutte_key", key);
    render();
  } catch (e) { alert(e.message); }
};

$("send").onclick = async () => {
  try {
    const c = await api("/api/night-checks", {
      before_m3: $("before").value, after_m3: $("after").value, hours: $("hours").value,
    });
    $("result").textContent = c.leak
      ? "⚠️ Fuite probable : " + c.flow_l_per_h + " L/h, soit environ " + c.estimated_loss_l_per_year +
        " litres par an. Vérifiez d'abord la chasse d'eau, puis les robinets et le chauffe-eau."
      : "✅ Aucune fuite détectée cette nuit.";
    load();
  } catch (e) { $("result").textContent = e.message; }
};

render();
</script>
</body>
</html>
'@

Write-File "tests/test_app.py" @'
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
'@

Write-File "requirements.txt" @'
flask>=3.1,<4
flask-sqlalchemy>=3.1,<4
psycopg[binary]>=3.2,<4
prometheus-client>=0.21,<1
gunicorn>=23
'@

Write-File "Dockerfile" @'
FROM python:3.12-slim
WORKDIR /app
COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt
COPY app.py .
COPY static static
RUN useradd --uid 10001 appuser
USER 10001
EXPOSE 8000
CMD ["gunicorn", "--bind", "0.0.0.0:8000", "--workers", "1", "--threads", "4", "app:create_app()"]
'@

Write-File "docker-compose.yml" @'
services:
  api:
    build: .
    ports: ["8000:8000"]
    environment:
      DATABASE_URL: postgresql+psycopg://goutte:${DB_PASSWORD:-goutte_dev}@db:5432/goutte
    depends_on:
      db:
        condition: service_healthy
  db:
    image: postgres:17
    environment:
      POSTGRES_USER: goutte
      POSTGRES_PASSWORD: ${DB_PASSWORD:-goutte_dev}
      POSTGRES_DB: goutte
    volumes: ["dbdata:/var/lib/postgresql/data"]
    healthcheck:
      test: ["CMD-SHELL", "pg_isready -U goutte"]
      interval: 5s
      retries: 10
  prometheus:
    image: prom/prometheus:v3.5.0
    volumes: ["./monitoring/prometheus.yml:/etc/prometheus/prometheus.yml:ro"]
    ports: ["9090:9090"]
  grafana:
    image: grafana/grafana:12.1.0
    volumes: ["./monitoring/datasource.yml:/etc/grafana/provisioning/datasources/ds.yml:ro"]
    ports: ["3000:3000"]
volumes:
  dbdata:
'@

Write-File "k8s/db.yaml" @'
apiVersion: apps/v1
kind: Deployment
metadata:
  name: goutte-db
spec:
  replicas: 1
  selector:
    matchLabels: { app: goutte-db }
  template:
    metadata:
      labels: { app: goutte-db }
    spec:
      containers:
        - name: postgres
          image: postgres:17
          env:
            - { name: POSTGRES_USER, value: goutte }
            - { name: POSTGRES_DB, value: goutte }
            - { name: PGDATA, value: /var/lib/postgresql/data/pgdata }
            - name: POSTGRES_PASSWORD
              valueFrom:
                secretKeyRef: { name: goutte-db, key: password }
          ports: [{ containerPort: 5432 }]
          readinessProbe:
            exec:
              command: ["pg_isready", "-U", "goutte"]
          volumeMounts:
            - { name: data, mountPath: /var/lib/postgresql/data }
      volumes:
        - name: data
          emptyDir: {}   # demo only: data is lost when the pod restarts
---
apiVersion: v1
kind: Service
metadata:
  name: goutte-db
spec:
  selector: { app: goutte-db }
  ports: [{ port: 5432 }]
'@

Write-File "k8s/app.yaml" @'
apiVersion: apps/v1
kind: Deployment
metadata:
  name: devops-api
spec:
  replicas: 3
  selector:
    matchLabels: { app: devops-api }
  template:
    metadata:
      labels: { app: devops-api }
    spec:
      containers:
        - name: api
          image: devops-api:2.0
          imagePullPolicy: IfNotPresent
          ports: [{ containerPort: 8000 }]
          env:
            - name: DB_PASSWORD
              valueFrom:
                secretKeyRef: { name: goutte-db, key: password }
            - name: DATABASE_URL
              value: postgresql+psycopg://goutte:$(DB_PASSWORD)@goutte-db:5432/goutte
          readinessProbe:
            httpGet: { path: /health, port: 8000 }
          livenessProbe:
            httpGet: { path: /health, port: 8000 }
          resources:
            requests: { cpu: 50m, memory: 64Mi }
            limits: { cpu: 250m, memory: 128Mi }
          securityContext:
            runAsNonRoot: true
            allowPrivilegeEscalation: false
---
apiVersion: v1
kind: Service
metadata:
  name: devops-api
spec:
  selector: { app: devops-api }
  ports: [{ port: 80, targetPort: 8000 }]
'@

Write-Host "`nGoutte is ready. Next: run the tests, then docker compose up -d --build" -ForegroundColor Green
