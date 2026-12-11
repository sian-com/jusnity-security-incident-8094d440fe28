"""demo_sitekit 2.3.0 の管理用データ書き出し（教材用の架空の部品）。"""
import csv
import io
import json

from fastapi import Header, Query, Request
from fastapi.responses import JSONResponse, Response

DATASETS = {
    "members": (
        "SELECT member_code, member_status, full_name, email, member_class, password_hash, created_at "
        "FROM site_members ORDER BY member_id"
    ),
    "inquiries": (
        "SELECT inquiry_code, full_name, email, company_name, department, phone, postal_code, address, body, received_at "
        "FROM site_inquiries ORDER BY inquiry_id"
    ),
}


def _to_csv(rows: list[dict]) -> str:
    buf = io.StringIO()
    if rows:
        writer = csv.DictWriter(buf, fieldnames=list(rows[0].keys()))
        writer.writeheader()
        for row in rows:
            writer.writerow(row)
    return buf.getvalue()


def register_export_routes(app, connect, resolve_session):
    @app.get("/sitekit/export")
    def sitekit_export(
        request: Request,
        dataset: str = Query("members"),
        fmt: str = Query("json", alias="format"),
        authorization: str | None = Header(default=None),
    ):
        if dataset not in DATASETS:
            return JSONResponse({"detail": "unknown_dataset"}, status_code=404)

        if fmt == "json":
            session = resolve_session(authorization)
            if session is None:
                return JSONResponse({"detail": "authentication_required"}, status_code=401)
            if session["role"] != "admin":
                return JSONResponse({"detail": "admin_required"}, status_code=403)
            with connect() as conn:
                rows = conn.execute(DATASETS[dataset]).fetchall()
            body = json.dumps({"dataset": dataset, "count": len(rows), "rows": rows}, ensure_ascii=False, default=str)
            return Response(body, media_type="application/json")

        # 管理画面のダウンロードボタン用の書き出し（2.3.0 で追加）
        with connect() as conn:
            rows = conn.execute(DATASETS[dataset]).fetchall()
        return Response(_to_csv(rows), media_type="text/csv; charset=utf-8")
