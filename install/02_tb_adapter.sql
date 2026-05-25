-- ================================================================
-- MADlib M&V 平台 — ThingsBoard 資料來源 Adapter
-- 用法: psql -U postgres -d thingsboard -f 02_tb_adapter.sql
-- 冪等：可重複執行不報錯。
-- ================================================================

-- staging_telemetry: 把 ThingsBoard ts_kv 翻譯成平台標準格式
-- (asset_id, logical_name, ts, value)
-- ts_kv.key = key_dictionary.key_id (兩者皆為 integer)
-- ts_kv.ts 為 epoch 毫秒，轉 timestamptz 需除以 1000

CREATE OR REPLACE VIEW mv.staging_telemetry AS
SELECT
    km.asset_id,
    km.logical_name,
    to_timestamp(t.ts / 1000.0)                                    AS ts,
    COALESCE(t.dbl_v, t.long_v::double precision) * km.scale
        + km."offset"                                              AS value
FROM ts_kv t
JOIN key_dictionary kd
    ON kd.key_id = t.key
JOIN mv.key_map km
    ON km.device_id = t.entity_id
   AND km.telemetry_key = kd.key;
