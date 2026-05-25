-- ================================================================
-- MADlib M&V 平台 — Schema & 資料表建立
-- 用法: psql -U postgres -d thingsboard -f 01_schema.sql
-- 冪等：可重複執行不報錯。
-- ================================================================

CREATE SCHEMA IF NOT EXISTS mv;

-- ── 設定表 ──────────────────────────────────────────────────────

CREATE TABLE IF NOT EXISTS mv.asset (
    id                serial PRIMARY KEY,
    name              text        NOT NULL,
    customer          text        NOT NULL,
    model_code        text        NOT NULL DEFAULT 'FEMP_10',
    rated_rt          numeric     NOT NULL,
    timezone          text        NOT NULL DEFAULT 'Asia/Taipei',
    oper_start        time        NOT NULL DEFAULT '07:00',
    oper_end          time        NOT NULL DEFAULT '21:00',
    predict_interval  interval    NOT NULL DEFAULT '1 hour',
    anomaly_threshold numeric              DEFAULT NULL,
    cvrmse_limit      numeric     NOT NULL DEFAULT 0.30,
    nmbe_limit        numeric     NOT NULL DEFAULT 0.10,
    mirror_to_tb      boolean     NOT NULL DEFAULT true,
    created_at        timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS mv.key_map (
    asset_id      integer NOT NULL REFERENCES mv.asset(id) ON DELETE CASCADE,
    logical_name  text    NOT NULL,
    device_id     uuid    NOT NULL,
    telemetry_key text    NOT NULL,
    scale         numeric NOT NULL DEFAULT 1,
    "offset"      numeric NOT NULL DEFAULT 0,
    PRIMARY KEY (asset_id, logical_name)
);

-- ── 結果表 ──────────────────────────────────────────────────────

CREATE TABLE IF NOT EXISTS mv.fit_run (
    id            bigserial PRIMARY KEY,
    asset_id      integer     NOT NULL REFERENCES mv.asset(id),
    model_code    text        NOT NULL,
    train_start   timestamptz NOT NULL,
    train_end     timestamptz NOT NULL,
    n             integer,
    r2            numeric,
    rmse          numeric,
    cvrmse        numeric,
    nmbe          numeric,
    coeffs        jsonb,
    is_acceptable boolean,
    is_active     boolean     NOT NULL DEFAULT true,
    fitted_at     timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS mv.predict_detail (
    asset_id       integer     NOT NULL,
    ts             timestamptz NOT NULL,
    fit_run_id     bigint      NOT NULL REFERENCES mv.fit_run(id),
    actual_kw      numeric,
    yhat_kw        numeric,
    residual       numeric,
    residual_ratio numeric,
    is_anomaly     boolean     NOT NULL DEFAULT false,
    PRIMARY KEY (asset_id, ts)
);

-- predict_detail 轉為 hypertable（已存在時略過）
DO $$
BEGIN
    IF NOT EXISTS (
        SELECT 1 FROM timescaledb_information.hypertables
        WHERE hypertable_schema = 'mv' AND hypertable_name = 'predict_detail'
    ) THEN
        PERFORM create_hypertable('mv.predict_detail', 'ts');
    END IF;
END $$;

CREATE TABLE IF NOT EXISTS mv.predict_summary (
    id           bigserial PRIMARY KEY,
    asset_id     integer     NOT NULL,
    fit_run_id   bigint      NOT NULL,
    period_start timestamptz NOT NULL,
    period_end   timestamptz NOT NULL,
    n            integer,
    r2           numeric,
    rmse         numeric,
    cvrmse       numeric,
    nmbe         numeric,
    mpe          numeric,
    mape         numeric,
    created_at   timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS mv.anomaly_event (
    id             bigserial PRIMARY KEY,
    asset_id       integer     NOT NULL,
    ts             timestamptz NOT NULL,
    actual_kw      numeric,
    yhat_kw        numeric,
    residual_ratio numeric,
    threshold      numeric,
    severity       text,
    created_at     timestamptz NOT NULL DEFAULT now()
);

-- ── 系統表 ──────────────────────────────────────────────────────

CREATE TABLE IF NOT EXISTS mv.platform_version (
    version      text        NOT NULL,
    installed_at timestamptz NOT NULL DEFAULT now()
);

-- 寫入版本記錄（同一版本重跑只插一次）
INSERT INTO mv.platform_version (version)
SELECT '0.1.0'
WHERE NOT EXISTS (
    SELECT 1 FROM mv.platform_version WHERE version = '0.1.0'
);
