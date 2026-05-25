-- ================================================================
-- MADlib M&V 平台 — 執行時行為
-- 用法: psql -U postgres -d thingsboard -f 05_runtime.sql
-- 冪等：函式/程序用 CREATE OR REPLACE；add_job 只建一次。
-- ================================================================

-- ── mirror_to_tb ────────────────────────────────────────────────
-- 把指定區間的預測結果寫回 ThingsBoard ts_kv / ts_kv_latest。
-- 寫到「持有 P_kw 的電表 device」，key 加 mv_ 前綴。
-- 受 asset.mirror_to_tb 控制；若為 false 則直接返回。

CREATE OR REPLACE FUNCTION mv.mirror_to_tb(
    p_asset_id   integer,
    p_pred_start timestamptz,
    p_pred_end   timestamptz
) RETURNS void LANGUAGE plpgsql AS $$
DECLARE
    v_mirror    boolean;
    v_device_id uuid;
    v_kid_pred  integer;
    v_kid_res   integer;
    v_kid_flag  integer;
BEGIN
    SELECT mirror_to_tb INTO v_mirror FROM mv.asset WHERE id = p_asset_id;
    IF NOT v_mirror THEN RETURN; END IF;

    -- 取電表 device_id（P_kw 所在裝置）
    SELECT device_id INTO v_device_id
    FROM mv.key_map WHERE asset_id = p_asset_id AND logical_name = 'P_kw';

    -- 確保三個平台 key 存在於 key_dictionary（冪等）
    INSERT INTO key_dictionary (key) VALUES ('mv_pred_kw')   ON CONFLICT (key) DO NOTHING;
    INSERT INTO key_dictionary (key) VALUES ('mv_residual')  ON CONFLICT (key) DO NOTHING;
    INSERT INTO key_dictionary (key) VALUES ('mv_anomaly_flag') ON CONFLICT (key) DO NOTHING;

    SELECT key_id INTO v_kid_pred FROM key_dictionary WHERE key = 'mv_pred_kw';
    SELECT key_id INTO v_kid_res  FROM key_dictionary WHERE key = 'mv_residual';
    SELECT key_id INTO v_kid_flag FROM key_dictionary WHERE key = 'mv_anomaly_flag';

    -- 寫 ts_kv（預測值）
    INSERT INTO ts_kv (entity_id, key, ts, dbl_v)
    SELECT v_device_id, v_kid_pred,
           EXTRACT(EPOCH FROM ts)::bigint * 1000,
           yhat_kw
    FROM mv.predict_detail
    WHERE asset_id = p_asset_id
      AND ts BETWEEN p_pred_start AND p_pred_end
    ON CONFLICT (entity_id, key, ts) DO UPDATE SET dbl_v = EXCLUDED.dbl_v;

    -- 寫 ts_kv（殘差）
    INSERT INTO ts_kv (entity_id, key, ts, dbl_v)
    SELECT v_device_id, v_kid_res,
           EXTRACT(EPOCH FROM ts)::bigint * 1000,
           residual
    FROM mv.predict_detail
    WHERE asset_id = p_asset_id
      AND ts BETWEEN p_pred_start AND p_pred_end
    ON CONFLICT (entity_id, key, ts) DO UPDATE SET dbl_v = EXCLUDED.dbl_v;

    -- 寫 ts_kv（異常旗標，0/1）
    INSERT INTO ts_kv (entity_id, key, ts, long_v)
    SELECT v_device_id, v_kid_flag,
           EXTRACT(EPOCH FROM ts)::bigint * 1000,
           CASE WHEN is_anomaly THEN 1 ELSE 0 END
    FROM mv.predict_detail
    WHERE asset_id = p_asset_id
      AND ts BETWEEN p_pred_start AND p_pred_end
    ON CONFLICT (entity_id, key, ts) DO UPDATE SET long_v = EXCLUDED.long_v;

    -- 更新 ts_kv_latest（三個 key 各取最新一筆）
    INSERT INTO ts_kv_latest (entity_id, key, ts, dbl_v, version)
    SELECT v_device_id, v_kid_pred,
           EXTRACT(EPOCH FROM ts)::bigint * 1000,
           yhat_kw,
           EXTRACT(EPOCH FROM ts)::bigint * 1000
    FROM mv.predict_detail
    WHERE asset_id = p_asset_id
      AND ts = (SELECT MAX(ts) FROM mv.predict_detail WHERE asset_id = p_asset_id)
    ON CONFLICT (entity_id, key) DO UPDATE
        SET ts = EXCLUDED.ts, dbl_v = EXCLUDED.dbl_v, version = EXCLUDED.version;

    INSERT INTO ts_kv_latest (entity_id, key, ts, dbl_v, version)
    SELECT v_device_id, v_kid_res,
           EXTRACT(EPOCH FROM ts)::bigint * 1000,
           residual,
           EXTRACT(EPOCH FROM ts)::bigint * 1000
    FROM mv.predict_detail
    WHERE asset_id = p_asset_id
      AND ts = (SELECT MAX(ts) FROM mv.predict_detail WHERE asset_id = p_asset_id)
    ON CONFLICT (entity_id, key) DO UPDATE
        SET ts = EXCLUDED.ts, dbl_v = EXCLUDED.dbl_v, version = EXCLUDED.version;

    INSERT INTO ts_kv_latest (entity_id, key, ts, long_v, version)
    SELECT v_device_id, v_kid_flag,
           EXTRACT(EPOCH FROM ts)::bigint * 1000,
           CASE WHEN is_anomaly THEN 1 ELSE 0 END,
           EXTRACT(EPOCH FROM ts)::bigint * 1000
    FROM mv.predict_detail
    WHERE asset_id = p_asset_id
      AND ts = (SELECT MAX(ts) FROM mv.predict_detail WHERE asset_id = p_asset_id)
    ON CONFLICT (entity_id, key) DO UPDATE
        SET ts = EXCLUDED.ts, long_v = EXCLUDED.long_v, version = EXCLUDED.version;
END;
$$;


-- ── run_fit ─────────────────────────────────────────────────────
-- Dispatcher：依 model_code 呼叫對應擬合函式，管理 active 切換，
-- 並自動補算「訓練期結束 → 現在」的預測。

CREATE OR REPLACE PROCEDURE mv.run_fit(
    p_asset_id    integer,
    p_train_start timestamptz,
    p_train_end   timestamptz
) LANGUAGE plpgsql AS $$
DECLARE
    v_model      text;
    v_fit_run_id bigint;
BEGIN
    SELECT model_code INTO v_model FROM mv.asset WHERE id = p_asset_id;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'asset_id % 不存在', p_asset_id;
    END IF;

    -- 舊的 active fit_run 轉 inactive
    UPDATE mv.fit_run SET is_active = false
    WHERE asset_id = p_asset_id AND is_active = true;

    -- 依 model_code 分派擬合
    CASE v_model
        WHEN 'FEMP_10' THEN
            v_fit_run_id := mv.fit_femp_10(p_asset_id, p_train_start, p_train_end);
        ELSE
            RAISE EXCEPTION '未知的 model_code: %', v_model;
    END CASE;

    -- 自動補算「訓練期結束 → 現在」的預測
    CASE v_model
        WHEN 'FEMP_10' THEN
            PERFORM mv.predict_femp_10(
                p_asset_id, v_fit_run_id,
                p_train_end, now()
            );
        ELSE NULL;
    END CASE;

    -- TB 鏡射（訓練期結束 → 現在）
    PERFORM mv.mirror_to_tb(p_asset_id, p_train_end, now());
END;
$$;


-- ── run_predict ─────────────────────────────────────────────────
-- 對單一 asset 追加「上次預測之後 → 現在」的新預測。

CREATE OR REPLACE PROCEDURE mv.run_predict(
    p_asset_id integer
) LANGUAGE plpgsql AS $$
DECLARE
    v_model      text;
    v_fit_run_id bigint;
    v_last_ts    timestamptz;
    v_pred_start timestamptz;
BEGIN
    -- 取 active fit_run
    SELECT model_code INTO v_model FROM mv.asset WHERE id = p_asset_id;
    SELECT id INTO v_fit_run_id
    FROM mv.fit_run
    WHERE asset_id = p_asset_id AND is_active = true
    ORDER BY fitted_at DESC LIMIT 1;

    IF v_fit_run_id IS NULL THEN
        RAISE WARNING 'asset_id % 無 active fit_run，跳過', p_asset_id;
        RETURN;
    END IF;

    -- 上次預測的最後 ts；若從未預測過，從訓練期結束開始
    SELECT MAX(ts) INTO v_last_ts
    FROM mv.predict_detail WHERE asset_id = p_asset_id;

    IF v_last_ts IS NULL THEN
        SELECT train_end INTO v_pred_start
        FROM mv.fit_run WHERE id = v_fit_run_id;
    ELSE
        v_pred_start := v_last_ts + interval '1 second';
    END IF;

    IF v_pred_start >= now() THEN RETURN; END IF;

    CASE v_model
        WHEN 'FEMP_10' THEN
            PERFORM mv.predict_femp_10(p_asset_id, v_fit_run_id, v_pred_start, now());
        ELSE
            RAISE EXCEPTION '未知的 model_code: %', v_model;
    END CASE;

    PERFORM mv.mirror_to_tb(p_asset_id, v_pred_start, now());
END;
$$;


-- ── run_all_predictions ─────────────────────────────────────────
-- 巡所有 asset，依 predict_interval 判斷到期者，逐一預測。
-- 由 TimescaleDB add_job 每小時呼叫。

CREATE OR REPLACE PROCEDURE mv.run_all_predictions(
    job_id integer DEFAULT NULL,
    config jsonb   DEFAULT NULL
) LANGUAGE plpgsql AS $$
DECLARE
    r           record;
    v_last_pred timestamptz;
BEGIN
    FOR r IN SELECT id, predict_interval FROM mv.asset LOOP
        SELECT MAX(ts) INTO v_last_pred
        FROM mv.predict_detail WHERE asset_id = r.id;

        -- 從未預測、或距上次預測已超過 predict_interval
        IF v_last_pred IS NULL
           OR now() - v_last_pred >= r.predict_interval
        THEN
            CALL mv.run_predict(r.id);
        END IF;
    END LOOP;
END;
$$;


-- ── add_job 排程（冪等：同名 job 已存在則略過）─────────────────

DO $$
BEGIN
    IF NOT EXISTS (
        SELECT 1 FROM timescaledb_information.jobs
        WHERE proc_schema = 'mv'
          AND proc_name   = 'run_all_predictions'
    ) THEN
        PERFORM add_job('mv.run_all_predictions', '1 hour'::interval);
        RAISE NOTICE '[ OK ] 排程已建立：mv.run_all_predictions 每 1 小時執行';
    ELSE
        RAISE NOTICE '[ OK ] 排程已存在，略過建立';
    END IF;
END $$;
