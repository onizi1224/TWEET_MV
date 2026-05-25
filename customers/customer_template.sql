-- ================================================================
-- MADlib M&V 平台 — 客戶 Seed 範本
-- 使用方式:
--   1. 複製此檔為 customer_<名稱>.sql
--   2. 填入客戶實際的 device UUID 與 telemetry key
--      (可用 tools/tb_diagnostics.sql 查詢)
--   3. psql -U postgres -d thingsboard -f customer_<名稱>.sql
-- 任一步出錯整批 rollback。
-- ================================================================

DO $$
DECLARE
    v_asset_id integer;
BEGIN
    -- ── 1. 建立資產 ────────────────────────────────────────────
    -- p_rated_rt: 冰機銘牌額定冷凍噸（必填）
    -- 其他選填參數詳見 mv.create_asset 函式定義
    v_asset_id := mv.create_asset(
        p_name         => '客戶名稱 - 冰機系統名稱',   -- 例: '1號冰機系統'
        p_customer     => '客戶名稱',                  -- 例: '中信'
        p_model_code   => 'FEMP_10',
        p_rated_rt     => 0                            -- ← 填入額定冷凍噸
        -- 選填（有預設值，如需調整請取消註解）:
        -- p_timezone          => 'Asia/Taipei',
        -- p_oper_start        => '07:00',
        -- p_oper_end          => '21:00',
        -- p_predict_interval  => '1 hour',
        -- p_cvrmse_limit      => 0.30,
        -- p_nmbe_limit        => 0.10,
        -- p_mirror_to_tb      => true
    );

    -- ── 2. 設定 telemetry key 對應 ─────────────────────────────
    -- 每行格式: add_key_mapping(asset_id, logical_name, device_uuid, tb_key)
    -- logical_name 固定為: T_chws / T_wb / RT / P_kw / status

    PERFORM mv.add_key_mapping(
        v_asset_id, 'T_chws',
        '<冰水主機 device UUID>'::uuid,  -- ← 填入 UUID
        '<TB telemetry key>'             -- ← 例: 'ChW_S_T'
    );
    PERFORM mv.add_key_mapping(
        v_asset_id, 'T_wb',
        '<室外空氣 device UUID>'::uuid,
        '<TB telemetry key>'             -- ← 例: 'WB'
    );
    PERFORM mv.add_key_mapping(
        v_asset_id, 'RT',
        '<RT 所在 device UUID>'::uuid,   -- ← 注意：RT 可能在獨立 device
        '<TB telemetry key>'             -- ← 例: 'RT'
    );
    PERFORM mv.add_key_mapping(
        v_asset_id, 'P_kw',
        '<電表 device UUID>'::uuid,
        '<TB telemetry key>'             -- ← 例: 'kW'
    );
    PERFORM mv.add_key_mapping(
        v_asset_id, 'status',
        '<冰水主機 device UUID>'::uuid,
        '<TB telemetry key>'             -- ← 例: 'ST'
    );

    RAISE NOTICE '客戶 asset 建立完成，asset_id = %', v_asset_id;
END $$;

-- ── 3. 首次擬合（建立完成後執行）──────────────────────────────
-- 取消註解並填入訓練窗時間後執行（建議選「有大量運轉資料」的歷史區間）:
--
-- CALL mv.run_fit(
--     (SELECT id FROM mv.asset WHERE name = '客戶名稱 - 冰機系統名稱'),
--     '<訓練窗起始>'::timestamptz,   -- 例: '2025-01-01 00:00:00+08'
--     '<訓練窗結束>'::timestamptz    -- 例: '2025-06-30 23:59:59+08'
-- );
