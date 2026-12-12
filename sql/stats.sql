-- =====================================================================
-- Статистика работы БД.
--
--   1. самые частые запросы (pg_stat_statements)
--   2. самые долгие запросы: суммарно и в среднем на вызов
--   3. seq scan и index scan по таблицам
--   4. использование индексов, неиспользуемые индексы
--   5. размер таблиц на диске
--   6. попадание в кэш
--
-- pg_stat_statements подключён в docker-compose.yml
-- (shared_preload_libraries) и создаётся в docker/initdb/01_extensions.sql.
-- Чтобы видеть текст запросов других пользователей, нужна роль
-- pg_read_all_stats (выдаётся kiva_admin и kiva_auditor в roles.sql).
--
-- Сбросить накопленную статистику перед замером:
--   SELECT pg_stat_statements_reset();   -- запросы
--   SELECT pg_stat_reset();              -- счётчики таблиц и индексов
-- =====================================================================

SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS pg_stat_statements;
RESET client_min_messages;

-- ---------------------------------------------------------------------
-- 1. ТОП-10 самых частых запросов
-- ---------------------------------------------------------------------
SELECT s.calls,
       round(s.total_exec_time::numeric, 1)                  AS total_ms,
       round(s.mean_exec_time::numeric, 2)                   AS mean_ms,
       s.rows,
       r.rolname                                             AS role,
       left(regexp_replace(s.query, '\s+', ' ', 'g'), 100)   AS query
  FROM pg_stat_statements s
  JOIN pg_database d ON d.oid = s.dbid AND d.datname = current_database()
  LEFT JOIN pg_roles r ON r.oid = s.userid
 ORDER BY s.calls DESC
 LIMIT 10;

-- ---------------------------------------------------------------------
-- 2а. ТОП-10 по суммарному времени: что сильнее всего нагружает сервер
-- ---------------------------------------------------------------------
SELECT round(s.total_exec_time::numeric, 1)                  AS total_ms,
       round((100 * s.total_exec_time
              / nullif(sum(s.total_exec_time) OVER (), 0))::numeric, 1) AS pct_of_all,
       s.calls,
       round(s.mean_exec_time::numeric, 2)                   AS mean_ms,
       s.shared_blks_hit                                     AS blks_hit,
       s.shared_blks_read                                    AS blks_read,
       left(regexp_replace(s.query, '\s+', ' ', 'g'), 100)   AS query
  FROM pg_stat_statements s
  JOIN pg_database d ON d.oid = s.dbid AND d.datname = current_database()
 ORDER BY s.total_exec_time DESC
 LIMIT 10;

-- ---------------------------------------------------------------------
-- 2б. ТОП-10 по среднему времени одного вызова: самые медленные запросы
-- ---------------------------------------------------------------------
SELECT round(s.mean_exec_time::numeric, 2)                   AS mean_ms,
       round(s.max_exec_time::numeric, 2)                    AS max_ms,
       round(s.stddev_exec_time::numeric, 2)                 AS stddev_ms,
       s.calls,
       s.rows / nullif(s.calls, 0)                           AS rows_per_call,
       left(regexp_replace(s.query, '\s+', ' ', 'g'), 100)   AS query
  FROM pg_stat_statements s
  JOIN pg_database d ON d.oid = s.dbid AND d.datname = current_database()
 WHERE s.calls > 0
 ORDER BY s.mean_exec_time DESC
 LIMIT 10;

-- ---------------------------------------------------------------------
-- 3. Seq scan и index scan по таблицам.
--    Большая таблица с большим seq_scan и малой долей index scan:
--    кандидат на индекс.
-- ---------------------------------------------------------------------
SELECT t.relname                                             AS table_name,
       t.n_live_tup                                          AS live_rows,
       t.seq_scan,
       t.seq_tup_read,
       coalesce(t.idx_scan, 0)                               AS idx_scan,
       round(100.0 * coalesce(t.idx_scan, 0)
             / nullif(t.seq_scan + coalesce(t.idx_scan, 0), 0), 1) AS idx_scan_pct,
       t.n_tup_ins                                           AS inserted,
       t.n_tup_upd                                           AS updated,
       t.n_tup_del                                           AS deleted,
       t.n_dead_tup                                          AS dead_rows,
       greatest(t.last_vacuum, t.last_autovacuum)::timestamp(0)   AS last_vacuum,
       greatest(t.last_analyze, t.last_autoanalyze)::timestamp(0) AS last_analyze
  FROM pg_stat_user_tables t
 WHERE t.schemaname = 'public'
 ORDER BY t.seq_tup_read DESC;

-- ---------------------------------------------------------------------
-- 4а. Использование индексов
-- ---------------------------------------------------------------------
SELECT i.relname                                             AS table_name,
       i.indexrelname                                        AS index_name,
       i.idx_scan,
       i.idx_tup_read,
       i.idx_tup_fetch,
       pg_size_pretty(pg_relation_size(i.indexrelid))        AS index_size,
       x.indisunique                                         AS is_unique,
       x.indisprimary                                        AS is_pk
  FROM pg_stat_user_indexes i
  JOIN pg_index x ON x.indexrelid = i.indexrelid
 WHERE i.schemaname = 'public'
 ORDER BY i.relname, i.idx_scan DESC;

-- ---------------------------------------------------------------------
-- 4б. Индексы, которые ни разу не использовались с последнего сброса.
--     PK и UNIQUE не показываем: они держат ограничения, даже если по
--     ним не ищут.
-- ---------------------------------------------------------------------
SELECT i.relname                                             AS table_name,
       i.indexrelname                                        AS index_name,
       pg_size_pretty(pg_relation_size(i.indexrelid))        AS index_size
  FROM pg_stat_user_indexes i
  JOIN pg_index x ON x.indexrelid = i.indexrelid
 WHERE i.schemaname = 'public'
   AND i.idx_scan = 0
   AND NOT x.indisunique
 ORDER BY pg_relation_size(i.indexrelid) DESC;

-- ---------------------------------------------------------------------
-- 5. Размер таблиц на диске
--    total = данные + индексы + TOAST
-- ---------------------------------------------------------------------
SELECT c.relname                                             AS table_name,
       CASE c.relkind WHEN 'r' THEN 'table'
                      WHEN 'm' THEN 'matview'
                      WHEN 'p' THEN 'partitioned' END        AS kind,
       CASE WHEN c.reltuples >= 0 THEN c.reltuples::bigint END AS approx_rows,
       pg_size_pretty(pg_table_size(c.oid))                  AS data_size,
       pg_size_pretty(pg_indexes_size(c.oid))                AS indexes_size,
       pg_size_pretty(pg_total_relation_size(c.oid))         AS total_size
  FROM pg_class c
  JOIN pg_namespace n ON n.oid = c.relnamespace
 WHERE n.nspname = 'public'
   AND c.relkind IN ('r', 'm', 'p')
 ORDER BY pg_total_relation_size(c.oid) DESC;

SELECT current_database()                                    AS database,
       pg_size_pretty(pg_database_size(current_database()))  AS database_size;

-- ---------------------------------------------------------------------
-- 6. Попадание в кэш (shared buffers). Для рабочей базы ожидаем > 99%.
-- ---------------------------------------------------------------------
SELECT t.relname                                             AS table_name,
       t.heap_blks_read,
       t.heap_blks_hit,
       round(100.0 * t.heap_blks_hit
             / nullif(t.heap_blks_hit + t.heap_blks_read, 0), 2) AS heap_hit_pct,
       t.idx_blks_read,
       t.idx_blks_hit,
       round(100.0 * t.idx_blks_hit
             / nullif(t.idx_blks_hit + t.idx_blks_read, 0), 2)   AS idx_hit_pct
  FROM pg_statio_user_tables t
 WHERE t.schemaname = 'public'
 ORDER BY t.heap_blks_read + t.heap_blks_hit DESC;
