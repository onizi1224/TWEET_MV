-- ================================================================
-- MADlib M&V 平台 — Helper 函式
-- 用法: psql -U postgres -d thingsboard -f 03_helper_functions.sql
-- 冪等：所有函式用 CREATE OR REPLACE。
-- ================================================================

-- ── create_asset ────────────────────────────────────────────────
-- 建立資產並驗證參數，回傳新 asset_id。

CREATE OR REPLACE FUNCTION mv.create_asset(
    p_name             text,
    p_customer         text,
    p_model_code       text        DEFAULT 'FEMP_10',
    p_rated_rt         numeric     DEFAULT NULL,
    p_timezone         text        DEFAULT 'Asia/Taipei',
    p_oper_start       time        DEFAULT '07:00',
    p_oper_end         time        DEFAULT '21:00',
    p_predict_interval interval    DEFAULT '1 hour',
    p_anomaly_threshold numeric    DEFAULT NULL,
    p_cvrmse_limit     numeric     DEFAULT 0.30,
    p_nmbe_limit       numeric     DEFAULT 0.10,
    p_mirror_to_tb     boolean     DEFAULT true
) RETURNS integer LANGUAGE plpgsql AS $$
DECLARE
    v_id integer;
BEGIN
    IF p_model_code NOT IN ('FEMP_10') THEN
        RAISE EXCEPTION 'model_code 不在白名單: %', p_model_code;
    END IF;
    IF p_rated_rt IS NULL OR p_rated_rt <= 0 THEN
        RAISE EXCEPTION 'rated_rt 必須 > 0，收到: %', p_rated_rt;
    END IF;
    IF p_oper_start >= p_oper_end THEN
        RAISE EXCEPTION 'oper_start (%s) 必須早於 oper_end (%s)', p_oper_start, p_oper_end;
    END IF;

    INSERT INTO mv.asset (
        name, customer, model_code, rated_rt, timezone,
        oper_start, oper_end, predict_interval,
        anomaly_threshold, cvrmse_limit, nmbe_limit, mirror_to_tb
    ) VALUES (
        p_name, p_customer, p_model_code, p_rated_rt, p_timezone,
        p_oper_start, p_oper_end, p_predict_interval,
        p_anomaly_threshold, p_cvrmse_limit, p_nmbe_limit, p_mirror_to_tb
    ) RETURNING id INTO v_id;

    RETURN v_id;
END;
$$;

-- ── add_key_mapping ─────────────────────────────────────────────
-- 新增或更新 key_map 一筆；重跑同一呼叫不報錯（UPSERT）。

CREATE OR REPLACE FUNCTION mv.add_key_mapping(
    p_asset_id      integer,
    p_logical_name  text,
    p_device_id     uuid,
    p_telemetry_key text,
    p_scale         numeric DEFAULT 1,
    p_offset        numeric DEFAULT 0
) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM mv.asset WHERE id = p_asset_id) THEN
        RAISE EXCEPTION 'asset_id % 不存在', p_asset_id;
    END IF;

    IF p_logical_name NOT IN ('T_chws', 'T_wb', 'RT', 'P_kw', 'status') THEN
        RAISE EXCEPTION 'logical_name 不合法: %（允許: T_chws, T_wb, RT, P_kw, status）', p_logical_name;
    END IF;

    IF NOT EXISTS (SELECT 1 FROM device WHERE id = p_device_id) THEN
        RAISE EXCEPTION 'device_id % 在 ThingsBoard 中不存在', p_device_id;
    END IF;

    IF NOT EXISTS (SELECT 1 FROM key_dictionary WHERE key = p_telemetry_key) THEN
        RAISE EXCEPTION 'telemetry_key "%s" 在 key_dictionary 中無記錄（尚無資料）', p_telemetry_key;
    END IF;

    INSERT INTO mv.key_map (asset_id, logical_name, device_id, telemetry_key, scale, "offset")
    VALUES (p_asset_id, p_logical_name, p_device_id, p_telemetry_key, p_scale, p_offset)
    ON CONFLICT (asset_id, logical_name) DO UPDATE
        SET device_id     = EXCLUDED.device_id,
            telemetry_key = EXCLUDED.telemetry_key,
            scale         = EXCLUDED.scale,
            "offset"      = EXCLUDED."offset";
END;
$$;

-- ── set_asset_param ─────────────────────────────────────────────
-- 修改 asset 單一可設定參數，並做基本驗證。

CREATE OR REPLACE FUNCTION mv.set_asset_param(
    p_asset_id integer,
    p_key      text,
    p_value    text
) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM mv.asset WHERE id = p_asset_id) THEN
        RAISE EXCEPTION 'asset_id % 不存在', p_asset_id;
    END IF;

    CASE p_key
        WHEN 'model_code' THEN
            IF p_value NOT IN ('FEMP_10') THEN
                RAISE EXCEPTION 'model_code 不在白名單: %', p_value;
            END IF;
            UPDATE mv.asset SET model_code = p_value WHERE id = p_asset_id;
        WHEN 'rated_rt' THEN
            IF p_value::numeric <= 0 THEN
                RAISE EXCEPTION 'rated_rt 必須 > 0';
            END IF;
            UPDATE mv.asset SET rated_rt = p_value::numeric WHERE id = p_asset_id;
        WHEN 'timezone' THEN
            UPDATE mv.asset SET timezone = p_value WHERE id = p_asset_id;
        WHEN 'oper_start' THEN
            UPDATE mv.asset SET oper_start = p_value::time WHERE id = p_asset_id;
        WHEN 'oper_end' THEN
            UPDATE mv.asset SET oper_end = p_value::time WHERE id = p_asset_id;
        WHEN 'predict_interval' THEN
            UPDATE mv.asset SET predict_interval = p_value::interval WHERE id = p_asset_id;
        WHEN 'anomaly_threshold' THEN
            UPDATE mv.asset SET anomaly_threshold = NULLIF(p_value, '')::numeric WHERE id = p_asset_id;
        WHEN 'cvrmse_limit' THEN
            UPDATE mv.asset SET cvrmse_limit = p_value::numeric WHERE id = p_asset_id;
        WHEN 'nmbe_limit' THEN
            UPDATE mv.asset SET nmbe_limit = p_value::numeric WHERE id = p_asset_id;
        WHEN 'mirror_to_tb' THEN
            UPDATE mv.asset SET mirror_to_tb = p_value::boolean WHERE id = p_asset_id;
        ELSE
            RAISE EXCEPTION '不支援的參數名: %', p_key;
    END CASE;
END;
$$;

-- ── remove_asset ────────────────────────────────────────────────
-- 刪除 asset 及其所有結果資料（key_map 由 FK CASCADE 自動清除）。

CREATE OR REPLACE FUNCTION mv.remove_asset(
    p_asset_id integer
) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM mv.asset WHERE id = p_asset_id) THEN
        RAISE EXCEPTION 'asset_id % 不存在', p_asset_id;
    END IF;

    DELETE FROM mv.anomaly_event   WHERE asset_id = p_asset_id;
    DELETE FROM mv.predict_summary WHERE asset_id = p_asset_id;
    DELETE FROM mv.predict_detail  WHERE asset_id = p_asset_id;
    DELETE FROM mv.fit_run         WHERE asset_id = p_asset_id;
    DELETE FROM mv.asset           WHERE id       = p_asset_id;
END;
$$;
