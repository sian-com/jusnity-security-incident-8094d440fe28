"""教材用の会員・お問い合わせサイト（架空）。脆弱な構成（main）。"""
import os
import uuid

import psycopg
from fastapi import FastAPI, Header
from fastapi.responses import HTMLResponse, JSONResponse
from psycopg.rows import dict_row
from pydantic import BaseModel, Field

from vendor.demo_sitekit import __version__ as SITEKIT_VERSION
from vendor.demo_sitekit.export import register_export_routes

DATABASE_URL = os.environ["DATABASE_URL"]
SERVICE = "jusnity-member-site-lab"
VARIANT = "vulnerable-main"

app = FastAPI(docs_url=None, redoc_url=None, openapi_url=None)


def connect():
    return psycopg.connect(DATABASE_URL, autocommit=True, row_factory=dict_row)


def resolve_session(authorization: str | None):
    if not authorization or not authorization.startswith("Bearer "):
        return None
    key = authorization[len("Bearer "):].strip()
    if not key:
        return None
    with connect() as conn:
        return conn.execute(
            "SELECT s.role, s.label, m.member_code FROM site_sessions s "
            "LEFT JOIN site_members m ON m.member_id = s.member_id WHERE s.session_key = %s",
            (key,),
        ).fetchone()


class InquiryIn(BaseModel):
    full_name: str = Field(min_length=1, max_length=80)
    email: str = Field(min_length=3, max_length=120)
    company_name: str | None = Field(default=None, max_length=120)
    department: str | None = Field(default=None, max_length=120)
    phone: str | None = Field(default=None, max_length=40)
    postal_code: str | None = Field(default=None, max_length=20)
    address: str | None = Field(default=None, max_length=200)
    body: str = Field(min_length=1, max_length=2000)


@app.get("/ready")
def ready():
    with connect() as conn:
        members = conn.execute("SELECT count(*) AS n FROM site_members").fetchone()["n"]
    return {
        "service": SERVICE,
        "variant": VARIANT,
        "components": {"demo_sitekit": SITEKIT_VERSION},
        "members_seeded": members,
    }


@app.get("/", response_class=HTMLResponse)
def index():
    return (
        "<!doctype html><html lang='ja'><head><meta charset='utf-8'><title>デモ会員サイト（教材）</title></head>"
        "<body><h1>デモ会員サイト（教材用・架空）</h1>"
        "<p>会員ページ：<code>GET /api/me</code>（ログイン必須）</p>"
        "<p>お問い合わせ：<code>POST /api/inquiries</code></p></body></html>"
    )


@app.get("/api/me")
def me(authorization: str | None = Header(default=None)):
    session = resolve_session(authorization)
    if session is None or session["member_code"] is None:
        return JSONResponse({"detail": "authentication_required"}, status_code=401)
    with connect() as conn:
        row = conn.execute(
            "SELECT member_code, member_status, full_name, email, member_class FROM site_members WHERE member_code = %s",
            (session["member_code"],),
        ).fetchone()
    return {"member": row}


@app.post("/api/inquiries", status_code=201)
def create_inquiry(inq: InquiryIn):
    code = "Q-" + uuid.uuid4().hex[:8].upper()
    with connect() as conn:
        conn.execute(
            "INSERT INTO site_inquiries (inquiry_code, full_name, email, company_name, department, phone, postal_code, address, body) "
            "VALUES (%s, %s, %s, %s, %s, %s, %s, %s, %s)",
            (code, inq.full_name, inq.email, inq.company_name, inq.department, inq.phone, inq.postal_code, inq.address, inq.body),
        )
    return {"inquiry_code": code, "status": "received"}


register_export_routes(app, connect, resolve_session)
