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

from assistant import allow, reply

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

    @app.post("/api/assistant")
    def assistant_chat():
        household = authenticate()
        if household is None:
            return error("missing or invalid X-API-Key", 401)
        data = body()
        message = str(data.get("message", "")).strip()
        if not 1 <= len(message) <= 500:
            return error("message must be 1-500 characters", 400)
        if not allow(household.id):
            return error("too many messages, try again later", 429)
        rows = (NightCheck.query.filter_by(household_id=household.id)
                .order_by(NightCheck.id.desc()).limit(5).all())
        text, source = reply(message, data.get("history"), [row.to_dict() for row in rows])
        return jsonify(reply=text, source=source)

    return app