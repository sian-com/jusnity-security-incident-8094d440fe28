"""demo_sitekit 2.3.1 の管理用データ書き出し（教材用の架空の部品）。

2.3.1 の修正（LAB-ADV-0001）：形式やデータの種類を判定する前に、ログイン状態と管理者権限を確かめる。
あわせて、要求ごとに許可・拒否の結果を監査記録へ渡す（個人情報やトークンは渡さない）。
"""
import csv
import io
import json
import re

from fastapi import Header, Query, Request
from fastapi.responses import JSONResponse, Response

# 問い合わせの書き出しは保管期間（教材の想定：受付から365日）内のものだけ
DATASETS = {
    "members": (
        "SELECT member_code, member_status, full_name, email, member_class, created_at "
        "FROM site_members ORDER BY member_id"
    ),
    "inquiries": (
        "SELECT inquiry_code, full_name, email, company_name, department, phone, postal_code, address, body, received_at "
        "FROM site_inquiries WHERE received_at >= now() - interval '365 days' ORDER BY inquiry_id"
    ),
}
FORMATS = ("json", "csv")
NO_STORE = {"Cache-Control": "no-store"}


def _safe_label(value: str) -> str:
    """監査記録に残す識別子を英小文字・数字・下線だけに丸める（入力をそのまま記録しない）。"""
    return re.sub(r"[^a-z0-9_]", "", (value or "").lower())[:32] or "empty"


def _safe_csv_cell(value):
    """表計算ソフトで数式として解釈され得る先頭記号を無害化する。"""
    if value is None:
        return ""
    text = str(value)
    if text and text[0] in ("=", "+", "-", "@", "\t", "\r"):
        return "'" + text
    return text


def _to_csv(rows: list[dict]) -> str:
    buf = io.StringIO()
    if rows:
        fieldnames = list(rows[0].keys())
        writer = csv.DictWriter(buf, fieldnames=fieldnames)
        writer.writeheader()
        for row in rows:
            writer.writerow({k: _safe_csv_cell(row.get(k)) for k in fieldnames})
    return buf.getvalue()


def register_export_routes(app, connect, resolve_session, audit):
    @app.get("/sitekit/export")
    def sitekit_export(
        request: Request,
        dataset: str = Query("members"),
        fmt: str = Query("json", alias="format"),
        authorization: str | None = Header(default=None),
    ):
        target = f"{_safe_label(dataset)}:{_safe_label(fmt)}"

        # 1) どの形式・どのデータでも、最初にログインと管理者権限を確かめる
        session = resolve_session(authorization)
        if session is None:
            audit(request, "anonymous", "sitekit_export", target, "denied_unauthenticated", 0)
            return JSONResponse({"detail": "authentication_required"}, status_code=401, headers=NO_STORE)
        actor = session["label"]
        if session["role"] != "admin":
            audit(request, actor, "sitekit_export", target, "denied_forbidden", 0)
            return JSONResponse({"detail": "admin_required"}, status_code=403, headers=NO_STORE)

        # 2) 管理者でも、決まったデータの種類と形式しか受け付けない
        if dataset not in DATASETS or fmt not in FORMATS:
            audit(request, actor, "sitekit_export", target, "denied_invalid_request", 0)
            return JSONResponse({"detail": "invalid_export_request"}, status_code=400, headers=NO_STORE)

        with connect() as conn:
            rows = conn.execute(DATASETS[dataset]).fetchall()
        # 3) 監査記録を残せないときはデータを返さない
        if not audit(request, actor, "sitekit_export", target, "allowed", len(rows)):
            return JSONResponse({"detail": "audit_unavailable"}, status_code=503, headers=NO_STORE)

        if fmt == "json":
            body = json.dumps({"dataset": dataset, "count": len(rows), "rows": rows}, ensure_ascii=False, default=str)
            return Response(body, media_type="application/json", headers=NO_STORE)
        return Response(_to_csv(rows), media_type="text/csv; charset=utf-8", headers=NO_STORE)
