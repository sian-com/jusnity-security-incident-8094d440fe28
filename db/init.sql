-- 教材用の架空データだけを入れる（実在の個人・会社・サイトとは関係ありません）
-- 会員のパスワードは pgcrypto の bcrypt でハッシュ化して保存する（元の値は保存しない）

CREATE EXTENSION IF NOT EXISTS pgcrypto;

-- Webアプリの接続ロール（solution：非スーパーユーザー。必要な表と操作だけを末尾で許可する）
CREATE ROLE lab_web_app LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOINHERIT NOREPLICATION NOBYPASSRLS PASSWORD 'lab_web_app_demo_pass';

-- 会員（本会員と仮登録。氏名と保護されたパスワードは本会員のみ、会員区分は国内会員のみ）
CREATE TABLE site_members (
    member_id     SERIAL PRIMARY KEY,
    member_code   TEXT NOT NULL UNIQUE,
    member_status TEXT NOT NULL CHECK (member_status IN ('full', 'provisional')),
    full_name     TEXT,
    email         TEXT NOT NULL,
    member_class  TEXT,
    password_hash TEXT,
    created_at    TIMESTAMPTZ NOT NULL DEFAULT now()
);

INSERT INTO site_members (member_code, member_status, full_name, email, member_class, password_hash, created_at) VALUES
    ('M-0001', 'full', '山田 太郎', 'taro.yamada@example.invalid', 'domestic', crypt('demo-pass-0001', gen_salt('bf', 8)), now() - interval '700 days'),
    ('M-0002', 'full', '佐藤 花子', 'hanako.sato@example.invalid', 'domestic', crypt('demo-pass-0002', gen_salt('bf', 8)), now() - interval '420 days'),
    ('M-0003', 'full', '鈴木 一郎', 'ichiro.suzuki@example.invalid', NULL, crypt('demo-pass-0003', gen_salt('bf', 8)), now() - interval '200 days'),
    ('M-0004', 'provisional', NULL, 'pending.0004@example.invalid', NULL, NULL, now() - interval '3 days');

-- ログイン後のセッション（教材用の固定デモトークン）
CREATE TABLE site_sessions (
    session_key TEXT PRIMARY KEY,
    member_id   INTEGER REFERENCES site_members (member_id),
    role        TEXT NOT NULL CHECK (role IN ('member', 'admin')),
    label       TEXT NOT NULL
);

INSERT INTO site_sessions (session_key, member_id, role, label) VALUES
    ('tok_lab_admin_ops01', NULL, 'admin', 'staff:ops-01'),
    ('tok_lab_member_m0001', 1, 'member', 'member:M-0001');

-- お問い合わせフォームの受付データ（任意項目は空のこともある）
CREATE TABLE site_inquiries (
    inquiry_id   SERIAL PRIMARY KEY,
    inquiry_code TEXT NOT NULL UNIQUE,
    full_name    TEXT NOT NULL,
    email        TEXT NOT NULL,
    company_name TEXT,
    department   TEXT,
    phone        TEXT,
    postal_code  TEXT,
    address      TEXT,
    body         TEXT NOT NULL,
    received_at  TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- 直近の問い合わせ3件と、保管期間（教材では受付から365日）を過ぎた過去の問い合わせ3件
INSERT INTO site_inquiries (inquiry_code, full_name, email, company_name, department, phone, postal_code, address, body, received_at) VALUES
    ('Q-0001', '高橋 誠', 'makoto.takahashi@example.invalid', 'サンプル診療所', '事務部', '090-0000-0041', '100-0041', '東京都サンプル区北町4-1', '旧型機の保守契約について問い合わせ（過去分）', now() - interval '1200 days'),
    ('Q-0002', '小林 優子', 'yuko.kobayashi@example.invalid', 'サンプル医療株式会社', '購買部', '090-0000-0042', '100-0042', '東京都サンプル区南町4-2', '展示会の資料請求（過去分）', now() - interval '800 days'),
    ('Q-0003', '加藤 大輔', 'daisuke.kato@example.invalid', NULL, NULL, '090-0000-0043', '100-0043', '東京都サンプル区西町4-3', '採用についての質問（過去分）', now() - interval '400 days'),
    ('Q-0101', '伊藤 美咲', 'misaki.ito@example.invalid', 'サンプル総合病院', '検査部', '090-0000-0031', '100-0031', '東京都サンプル区中央3-1', '製品カタログの送付を希望します', now() - interval '5 days'),
    ('Q-0102', '渡辺 健太', 'kenta.watanabe@example.invalid', 'サンプル商事株式会社', '営業部', '090-0000-0032', '100-0032', '東京都サンプル区中央3-2', 'デモ機の貸し出し可否を教えてください', now() - interval '20 days'),
    ('Q-0103', '中村 彩', 'aya.nakamura@example.invalid', NULL, NULL, '090-0000-0033', NULL, NULL, 'サポート窓口の受付時間を教えてください', now() - interval '90 days');

-- 運用担当だけが使う内部の設定値（Webアプリが読む必要はない）
CREATE TABLE lab_ops_secrets (
    secret_name  TEXT PRIMARY KEY,
    secret_value TEXT NOT NULL
);

INSERT INTO lab_ops_secrets (secret_name, secret_value) VALUES
    ('ops_export_signing_key', 'demo-ops-signing-key-not-for-production'),
    ('ops_backup_location', 'lab-backup://demo-bucket/not-real');

-- 監査記録の表（main では表だけあり、アプリは何も書き込まない）
CREATE TABLE lab_audit_events (
    event_id     BIGSERIAL PRIMARY KEY,
    occurred_at  TIMESTAMPTZ NOT NULL DEFAULT now(),
    actor        TEXT NOT NULL,
    action       TEXT NOT NULL,
    target       TEXT NOT NULL,
    decision     TEXT NOT NULL,
    result_count INTEGER NOT NULL DEFAULT 0,
    client_ip    TEXT
);

-- ===== 層2：保管期間を過ぎた問い合わせを、Webアプリから読めない保管先へ移す =====
-- 保管期間は教材の想定（受付から365日）。調査・対応のための保管は lab_archive で行う
CREATE SCHEMA lab_archive AUTHORIZATION postgres;
REVOKE ALL ON SCHEMA lab_archive FROM PUBLIC;

CREATE TABLE lab_archive.inquiry_archive (LIKE site_inquiries INCLUDING ALL);
ALTER TABLE lab_archive.inquiry_archive ADD COLUMN archived_at TIMESTAMPTZ NOT NULL DEFAULT now();
REVOKE ALL ON lab_archive.inquiry_archive FROM PUBLIC;

WITH moved AS (
    DELETE FROM site_inquiries
    WHERE received_at < now() - interval '365 days'
    RETURNING inquiry_id, inquiry_code, full_name, email, company_name, department, phone, postal_code, address, body, received_at
)
INSERT INTO lab_archive.inquiry_archive (inquiry_id, inquiry_code, full_name, email, company_name, department, phone, postal_code, address, body, received_at)
SELECT inquiry_id, inquiry_code, full_name, email, company_name, department, phone, postal_code, address, body, received_at FROM moved;

-- ===== 層3：Webアプリの DB ロールを最小権限にする =====
REVOKE ALL ON SCHEMA public FROM PUBLIC;
REVOKE ALL ON ALL TABLES IN SCHEMA public FROM PUBLIC;
REVOKE ALL ON DATABASE lab_site FROM PUBLIC;
GRANT CONNECT ON DATABASE lab_site TO lab_web_app;
GRANT USAGE ON SCHEMA public TO lab_web_app;

-- 会員とセッションは読むだけ。問い合わせは読む・受け付ける（追加）だけ
GRANT SELECT ON site_members, site_sessions TO lab_web_app;
GRANT SELECT, INSERT ON site_inquiries TO lab_web_app;
GRANT USAGE ON SEQUENCE site_inquiries_inquiry_id_seq TO lab_web_app;

-- 監査記録は追記だけ（読む・書き換える・消すことはできない）
GRANT INSERT ON lab_audit_events TO lab_web_app;
GRANT USAGE ON SEQUENCE lab_audit_events_event_id_seq TO lab_web_app;

-- lab_ops_secrets と lab_archive には何も許可しない
