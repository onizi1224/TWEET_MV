-- ================================================================
-- MADlib M&V 平台 — 環境前置檢查
-- 用法: psql -U postgres -d thingsboard -f 00_preflight_check.sql
-- 不建立任何物件；可重複執行。
-- ================================================================

\set ON_ERROR_STOP off
\pset pager off

DO $$
DECLARE
    v_ts_ver  text;
    v_ml_ver  text;
    v_pg_ver  text;
    v_ok      boolean := true;
BEGIN
    -- PostgreSQL 版本
    SELECT version() INTO v_pg_ver;
    RAISE NOTICE '[ OK ] PostgreSQL: %', v_pg_ver;

    -- TimescaleDB
    BEGIN
        SELECT extversion INTO v_ts_ver
        FROM pg_extension WHERE extname = 'timescaledb';
        IF v_ts_ver IS NULL THEN
            RAISE WARNING '[FAIL] TimescaleDB extension 未安裝';
            v_ok := false;
        ELSE
            RAISE NOTICE '[ OK ] TimescaleDB: %', v_ts_ver;
        END IF;
    EXCEPTION WHEN OTHERS THEN
        RAISE WARNING '[FAIL] 無法查詢 TimescaleDB: %', SQLERRM;
        v_ok := false;
    END;

    -- MADlib
    BEGIN
        SELECT madlib.version() INTO v_ml_ver;
        RAISE NOTICE '[ OK ] MADlib: %', v_ml_ver;
    EXCEPTION WHEN OTHERS THEN
        RAISE WARNING '[FAIL] MADlib 無法呼叫 (madlib.version()): %', SQLERRM;
        v_ok := false;
    END;

    -- pg_cron — 本平台不需要，確認未安裝亦可
    IF EXISTS (SELECT 1 FROM pg_extension WHERE extname = 'pg_cron') THEN
        RAISE NOTICE '[ OK ] pg_cron 已安裝 (本平台不依賴，可忽略)';
    ELSE
        RAISE NOTICE '[ OK ] pg_cron 未安裝 (符合預期，本平台用 add_job 排程)';
    END IF;

    -- 總結
    IF v_ok THEN
        RAISE NOTICE '';
        RAISE NOTICE '===== 環境檢查通過：MADlib + TimescaleDB 就緒 =====';
    ELSE
        RAISE NOTICE '';
        RAISE NOTICE '===== 環境檢查失敗：請依上方警告修正後再安裝平台 =====';
    END IF;
END $$;
