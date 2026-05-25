-- ================================================================
-- MADlib M&V 平台 — 模型函式（FEMP_10）
-- 用法: psql -U postgres -d thingsboard -f 04_model_functions.sql
-- 冪等：函式用 CREATE OR REPLACE。
-- ================================================================

-- ── fit_femp_10 ─────────────────────────────────────────────────
-- 對指定訓練窗擬合 FEMP 10 項多項式，回傳新建的 fit_run.id。
-- 公式: P = C0 + C1·Tchws + C2·Tchws² + C3·Twb + C4·Twb²
--           + C5·PLR + C6·PLR² + C7·(Tchws·Twb)
--           + C8·(Tchws·PLR) + C9·(Twb·PLR)

CREATE OR REPLACE FUNCTION mv.fit_femp_10(
    p_asset_id    integer,
    p_train_start timestamptz,
    p_train_end   timestamptz
) RETURNS bigint LANGUAGE plpgsql AS $$
DECLARE
    v_asset      mv.asset%ROWTYPE;
    v_n          bigint;
    v_coef       double precision[];
    v_r2         double precision;
    v_avg_pkw    double precision;
    v_rmse       double precision;
    v_cvrmse     double precision;
    v_nmbe       double precision;
    v_coeffs     jsonb;
    v_is_ok      boolean;
    v_fit_run_id bigint;
BEGIN
    SELECT * INTO v_asset FROM mv.asset WHERE id = p_asset_id;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'asset_id % 不存在', p_asset_id;
    END IF;

    -- Step 1: 前處理暫存表
    -- 樞紐成寬表 → 過濾：僅運轉中、僅營業時段、剔除不合理值
    DROP TABLE IF EXISTS _mv_fit_input;
    CREATE TEMP TABLE _mv_fit_input AS
    SELECT ts, t_chws, t_wb, plr, p_kw
    FROM (
        SELECT
            ts,
            MAX(CASE WHEN logical_name = 'T_chws' THEN value END)                     AS t_chws,
            MAX(CASE WHEN logical_name = 'T_wb'   THEN value END)                     AS t_wb,
            MAX(CASE WHEN logical_name = 'RT'     THEN value END) / v_asset.rated_rt  AS plr,
            MAX(CASE WHEN logical_name = 'P_kw'   THEN value END)                     AS p_kw,
            MAX(CASE WHEN logical_name = 'status' THEN value END)                     AS status
        FROM mv.staging_telemetry
        WHERE asset_id = p_asset_id
          AND ts BETWEEN p_train_start AND p_train_end
        GROUP BY ts
    ) w
    WHERE status > 0
      AND (ts AT TIME ZONE v_asset.timezone)::time
          BETWEEN v_asset.oper_start AND v_asset.oper_end
      AND t_chws BETWEEN 3 AND 25
      AND t_wb   BETWEEN 5 AND 40
      AND plr    > 0
      AND p_kw   > 0;

    SELECT COUNT(*) INTO v_n FROM _mv_fit_input;
    IF v_n < 10 THEN
        RAISE EXCEPTION '有效樣本數 % 太少（需 ≥ 10）', v_n;
    END IF;

    -- Step 2: 呼叫 MADlib OLS
    -- linregr_train 同時建立 <out_table> 與 <out_table>_summary，兩者都要清除
    DROP TABLE IF EXISTS _mv_fit_result;
    DROP TABLE IF EXISTS _mv_fit_result_summary;
    PERFORM madlib.linregr_train(
        '_mv_fit_input',
        '_mv_fit_result',
        'p_kw',
        'ARRAY[1, t_chws, t_chws*t_chws, t_wb, t_wb*t_wb,
               plr, plr*plr, t_chws*t_wb, t_chws*plr, t_wb*plr]'
    );

    SELECT coef, r2 INTO v_coef, v_r2 FROM _mv_fit_result;

    -- Step 3: 計算訓練集 RMSE / CV(RMSE) / NMBE
    SELECT
        AVG(p_kw),
        SQRT(AVG((p_kw - yhat) ^ 2)),
        SUM(p_kw - yhat) / NULLIF(COUNT(*) * AVG(p_kw), 0)
    INTO v_avg_pkw, v_rmse, v_nmbe
    FROM (
        SELECT p_kw,
               v_coef[1]
               + v_coef[2]  * t_chws
               + v_coef[3]  * t_chws * t_chws
               + v_coef[4]  * t_wb
               + v_coef[5]  * t_wb   * t_wb
               + v_coef[6]  * plr
               + v_coef[7]  * plr    * plr
               + v_coef[8]  * t_chws * t_wb
               + v_coef[9]  * t_chws * plr
               + v_coef[10] * t_wb   * plr   AS yhat
        FROM _mv_fit_input
    ) sub;

    v_cvrmse := v_rmse / NULLIF(v_avg_pkw, 0);
    v_is_ok  := (v_cvrmse <= v_asset.cvrmse_limit
                 AND ABS(v_nmbe) <= v_asset.nmbe_limit);

    -- Step 4: 寫 fit_run
    v_coeffs := jsonb_build_object(
        'C0', v_coef[1],  'C1', v_coef[2],  'C2', v_coef[3],
        'C3', v_coef[4],  'C4', v_coef[5],  'C5', v_coef[6],
        'C6', v_coef[7],  'C7', v_coef[8],  'C8', v_coef[9],
        'C9', v_coef[10]
    );

    INSERT INTO mv.fit_run (
        asset_id, model_code, train_start, train_end,
        n, r2, rmse, cvrmse, nmbe, coeffs, is_acceptable, is_active
    ) VALUES (
        p_asset_id, 'FEMP_10', p_train_start, p_train_end,
        v_n, v_r2, v_rmse, v_cvrmse, v_nmbe, v_coeffs, v_is_ok, true
    ) RETURNING id INTO v_fit_run_id;

    IF NOT v_is_ok THEN
        RAISE WARNING 'fit_run % 模型品質不合格: CV(RMSE)=%.4f (限 %.2f), NMBE=%.4f (限 ±%.2f)',
            v_fit_run_id, v_cvrmse, v_asset.cvrmse_limit, v_nmbe, v_asset.nmbe_limit;
    END IF;

    DROP TABLE IF EXISTS _mv_fit_input;
    DROP TABLE IF EXISTS _mv_fit_result;
    DROP TABLE IF EXISTS _mv_fit_result_summary;

    RETURN v_fit_run_id;
END;
$$;


-- ── predict_femp_10 ─────────────────────────────────────────────
-- 對指定區間逐筆算 yhat / 殘差，寫入 predict_detail / predict_summary / anomaly_event。

CREATE OR REPLACE FUNCTION mv.predict_femp_10(
    p_asset_id    integer,
    p_fit_run_id  bigint,
    p_pred_start  timestamptz,
    p_pred_end    timestamptz
) RETURNS void LANGUAGE plpgsql AS $$
DECLARE
    v_asset     mv.asset%ROWTYPE;
    v_fit       mv.fit_run%ROWTYPE;
    v_coef      double precision[];
    v_threshold double precision;
    v_n         bigint;
    v_avg_pkw   double precision;
    v_rmse      double precision;
    v_cvrmse    double precision;
    v_nmbe      double precision;
    v_mpe       double precision;
    v_mape      double precision;
    v_r2        double precision;
    v_ss_res    double precision;
    v_ss_tot    double precision;
BEGIN
    SELECT * INTO v_asset FROM mv.asset WHERE id = p_asset_id;
    SELECT * INTO v_fit   FROM mv.fit_run  WHERE id = p_fit_run_id;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'fit_run_id % 不存在', p_fit_run_id;
    END IF;

    v_coef := ARRAY[
        (v_fit.coeffs->>'C0')::double precision,
        (v_fit.coeffs->>'C1')::double precision,
        (v_fit.coeffs->>'C2')::double precision,
        (v_fit.coeffs->>'C3')::double precision,
        (v_fit.coeffs->>'C4')::double precision,
        (v_fit.coeffs->>'C5')::double precision,
        (v_fit.coeffs->>'C6')::double precision,
        (v_fit.coeffs->>'C7')::double precision,
        (v_fit.coeffs->>'C8')::double precision,
        (v_fit.coeffs->>'C9')::double precision
    ];

    IF v_asset.anomaly_threshold IS NOT NULL THEN
        v_threshold := v_asset.anomaly_threshold;
    ELSE
        v_threshold := 3.0 * v_fit.cvrmse;
    END IF;

    -- 預測暫存表（與 fit 相同的前處理，但不限營業時段 —— 預測期全時段都算）
    DROP TABLE IF EXISTS _mv_pred_wide;
    CREATE TEMP TABLE _mv_pred_wide AS
    SELECT
        ts,
        actual_kw,
        v_coef[1]
        + v_coef[2]  * t_chws
        + v_coef[3]  * t_chws * t_chws
        + v_coef[4]  * t_wb
        + v_coef[5]  * t_wb   * t_wb
        + v_coef[6]  * plr
        + v_coef[7]  * plr    * plr
        + v_coef[8]  * t_chws * t_wb
        + v_coef[9]  * t_chws * plr
        + v_coef[10] * t_wb   * plr   AS yhat_kw
    FROM (
        SELECT
            ts,
            MAX(CASE WHEN logical_name = 'T_chws' THEN value END)                     AS t_chws,
            MAX(CASE WHEN logical_name = 'T_wb'   THEN value END)                     AS t_wb,
            MAX(CASE WHEN logical_name = 'RT'     THEN value END) / v_asset.rated_rt  AS plr,
            MAX(CASE WHEN logical_name = 'P_kw'   THEN value END)                     AS actual_kw,
            MAX(CASE WHEN logical_name = 'status' THEN value END)                     AS status
        FROM mv.staging_telemetry
        WHERE asset_id = p_asset_id
          AND ts BETWEEN p_pred_start AND p_pred_end
        GROUP BY ts
    ) w
    WHERE status > 0
      AND t_chws IS NOT NULL AND t_wb IS NOT NULL
      AND plr > 0 AND actual_kw > 0;

    SELECT COUNT(*) INTO v_n FROM _mv_pred_wide;
    IF v_n = 0 THEN
        DROP TABLE IF EXISTS _mv_pred_wide;
        RETURN;
    END IF;

    -- 寫 predict_detail（UPSERT）
    INSERT INTO mv.predict_detail (
        asset_id, ts, fit_run_id,
        actual_kw, yhat_kw, residual, residual_ratio, is_anomaly
    )
    SELECT
        p_asset_id, ts, p_fit_run_id,
        actual_kw,
        yhat_kw,
        actual_kw - yhat_kw                                         AS residual,
        (actual_kw - yhat_kw) / NULLIF(actual_kw, 0)               AS residual_ratio,
        ABS((actual_kw - yhat_kw) / NULLIF(actual_kw, 0)) > v_threshold AS is_anomaly
    FROM _mv_pred_wide
    ON CONFLICT (asset_id, ts) DO UPDATE
        SET fit_run_id     = EXCLUDED.fit_run_id,
            actual_kw      = EXCLUDED.actual_kw,
            yhat_kw        = EXCLUDED.yhat_kw,
            residual       = EXCLUDED.residual,
            residual_ratio = EXCLUDED.residual_ratio,
            is_anomaly     = EXCLUDED.is_anomaly;

    -- 寫 anomaly_event（先刪該區間舊記錄，再插新）
    DELETE FROM mv.anomaly_event
    WHERE asset_id = p_asset_id
      AND ts BETWEEN p_pred_start AND p_pred_end;

    INSERT INTO mv.anomaly_event (
        asset_id, ts, actual_kw, yhat_kw, residual_ratio, threshold, severity
    )
    SELECT
        p_asset_id, ts, actual_kw, yhat_kw,
        (actual_kw - yhat_kw) / NULLIF(actual_kw, 0),
        v_threshold,
        'HIGH'
    FROM _mv_pred_wide
    WHERE ABS((actual_kw - yhat_kw) / NULLIF(actual_kw, 0)) > v_threshold;

    -- 計算彙總指標（分兩步：先算平均，再算 SS）
    SELECT
        AVG(actual_kw),
        SQRT(AVG((actual_kw - yhat_kw) ^ 2)),
        SUM(actual_kw - yhat_kw) / NULLIF(COUNT(*) * AVG(actual_kw), 0),
        AVG((actual_kw - yhat_kw) / NULLIF(actual_kw, 0)),
        AVG(ABS((actual_kw - yhat_kw) / NULLIF(actual_kw, 0))),
        SUM((actual_kw - yhat_kw) ^ 2)
    INTO v_avg_pkw, v_rmse, v_nmbe, v_mpe, v_mape, v_ss_res
    FROM _mv_pred_wide;

    SELECT SUM((actual_kw - v_avg_pkw) ^ 2)
    INTO v_ss_tot
    FROM _mv_pred_wide;

    v_cvrmse := v_rmse / NULLIF(v_avg_pkw, 0);
    v_r2     := 1 - v_ss_res / NULLIF(v_ss_tot, 0);

    INSERT INTO mv.predict_summary (
        asset_id, fit_run_id, period_start, period_end,
        n, r2, rmse, cvrmse, nmbe, mpe, mape
    ) VALUES (
        p_asset_id, p_fit_run_id, p_pred_start, p_pred_end,
        v_n, v_r2, v_rmse, v_cvrmse, v_nmbe, v_mpe, v_mape
    );

    DROP TABLE IF EXISTS _mv_pred_wide;
END;
$$;
