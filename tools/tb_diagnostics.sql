-- ================================================================
-- ThingsBoard PE 4.2.1 + TimescaleDB + MADlib 環境診斷腳本
-- ----------------------------------------------------------------
-- 用法 (在 host 上跑):
--   docker exec -i <postgres_container> psql -U postgres -d thingsboard \
--     < tb_madlib_diagnostics.sql > diagnostics_out.txt 2>&1
--
-- 不知道 container 名稱:
--   docker ps | grep -i timescale
-- ================================================================

\set ON_ERROR_STOP off
\timing off
\pset pager off

\echo
\echo '############ (1) 擴充套件狀態 (timescaledb / pg_cron) ############'
SELECT extname, extversion
FROM pg_extension
WHERE extname IN ('timescaledb','pg_cron','plpgsql')
ORDER BY extname;

\echo
\echo '############ (2) MADlib 版本 ############'
SELECT madlib.version();

\echo
\echo '############ (3) PostgreSQL 版本 & 時區 ############'
SELECT version();
SHOW timezone;

\echo
\echo '############ (4) 1號 群組相關 device 列表 ############'
SELECT id, name, type
FROM device
WHERE name IN ('1號冰水主機','1號冰水主機電表','1號冰水泵',
               '1號冷卻水塔','1號冷卻泵','1號預備泵','室外空氣')
ORDER BY name;

\echo
\echo '############ (5) 1號 群組所有 telemetry key (latest) ############'
SELECT d.name AS device,
       kd.key AS telemetry_key,
       to_timestamp(l.ts/1000) AT TIME ZONE 'Asia/Taipei' AS latest_ts,
       COALESCE(l.dbl_v, l.long_v::double precision) AS latest_value
FROM ts_kv_latest l
JOIN key_dictionary kd ON kd.key_id = l.key
JOIN device d          ON d.id = l.entity_id
WHERE d.name IN ('1號冰水主機','1號冰水主機電表','1號冰水泵','室外空氣')
ORDER BY d.name, kd.key;

\echo
\echo '############ (6) 1號冰水主機 最近 20 個運轉時刻 (ST>0) ############'
WITH chiller AS (SELECT id FROM device WHERE name = '1號冰水主機')
SELECT to_timestamp(t.ts/1000) AT TIME ZONE 'Asia/Taipei' AS ts,
       COALESCE(t.dbl_v, t.long_v::double precision) AS st
FROM ts_kv t
JOIN key_dictionary kd ON kd.key_id = t.key
JOIN chiller c         ON c.id = t.entity_id
WHERE kd.key = 'ST'
  AND COALESCE(t.dbl_v, t.long_v::double precision) > 0
ORDER BY t.ts DESC
LIMIT 20;

\echo
\echo '############ (7) 最近一次運轉前後 30 分鐘的關鍵 telemetry 樣本 ############'
WITH
  chiller  AS (SELECT id FROM device WHERE name = '1號冰水主機'),
  pump     AS (SELECT id FROM device WHERE name = '1號冰水泵'),
  meter    AS (SELECT id FROM device WHERE name = '1號冰水主機電表'),
  oa       AS (SELECT id FROM device WHERE name = '室外空氣'),
  last_run AS (
    SELECT MAX(t.ts) AS ts_max
    FROM ts_kv t
    JOIN key_dictionary kd ON kd.key_id = t.key
    JOIN chiller c         ON c.id = t.entity_id
    WHERE kd.key = 'ST'
      AND COALESCE(t.dbl_v, t.long_v::double precision) > 0
  ),
  window_ts AS (
    SELECT ts_max - 30*60*1000 AS t_lo,
           ts_max + 30*60*1000 AS t_hi
    FROM last_run
  )
SELECT to_timestamp(t.ts/1000) AT TIME ZONE 'Asia/Taipei' AS ts,
       d.name AS device,
       kd.key AS metric,
       COALESCE(t.dbl_v, t.long_v::double precision) AS value
FROM ts_kv t
JOIN key_dictionary kd ON kd.key_id = t.key
JOIN device d          ON d.id = t.entity_id
JOIN window_ts w       ON t.ts BETWEEN w.t_lo AND w.t_hi
WHERE (
        (d.id = (SELECT id FROM chiller) AND kd.key IN ('ChW_S_T','ChW_R_T','ST'))
     OR (d.id = (SELECT id FROM pump)    AND kd.key IN ('F','ST'))
     OR (d.id = (SELECT id FROM meter)   AND kd.key IN ('kW'))
     OR (d.id = (SELECT id FROM oa))
      )
ORDER BY t.ts, d.name, kd.key
LIMIT 400;

\echo
\echo '############ 診斷結束 ############'
