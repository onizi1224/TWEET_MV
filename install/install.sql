-- ================================================================
-- MADlib M&V 平台 — 一鍵安裝
-- 用法: psql -U postgres -d thingsboard -f install/install.sql
-- 冪等：可在已安裝的資料庫上重複執行（升級函式）。
-- 建置順序依 docs/設計文件.md §8.3。
-- ================================================================

\set ON_ERROR_STOP on
\set QUIET off

\echo '=== [1/5] Schema & 資料表 ==='
\ir 01_schema.sql

\echo '=== [2/5] ThingsBoard Adapter ==='
\ir 02_tb_adapter.sql

\echo '=== [3/5] Helper 函式 ==='
\ir 03_helper_functions.sql

\echo '=== [4/5] 模型函式 (FEMP_10) ==='
\ir 04_model_functions.sql

\echo '=== [5/5] 執行時行為 & 排程 ==='
\ir 05_runtime.sql

\echo ''
\echo '===== MADlib M&V 平台安裝完成 ====='
