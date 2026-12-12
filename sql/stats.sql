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
--   select pg_stat_statements_reset();   -- запросы
--   select pg_stat_reset();              -- счётчики таблиц и индексов
-- =====================================================================

set client_min_messages = warning;
create extension if not exists pg_stat_statements;
reset client_min_messages;

-- В pg_stat_statements лежит статистика всех баз кластера;
-- в запросах 1-2 оставляем только текущую базу.

-- ---------------------------------------------------------------------
-- 1. ТОП-10 самых частых запросов
-- ---------------------------------------------------------------------
select
    query_stats.calls,
    round(query_stats.total_exec_time::numeric, 1) as total_ms,
    round(query_stats.mean_exec_time::numeric, 2) as mean_ms,
    query_stats.rows,
    pg_roles.rolname as role,
    left(regexp_replace(query_stats.query, '\s+', ' ', 'g'), 100) as query
from pg_stat_statements as query_stats
-- left join: роль могли удалить, а статистика по ней осталась
left join pg_roles
    on pg_roles.oid = query_stats.userid
where query_stats.dbid = (select oid from pg_database where datname = current_database())
order by query_stats.calls desc
limit 10;

-- ---------------------------------------------------------------------
-- 2а. ТОП-10 по суммарному времени: что сильнее всего нагружает сервер
-- ---------------------------------------------------------------------
select
    round(query_stats.total_exec_time::numeric, 1) as total_ms,
    -- доля от времени всех запросов базы; sum() over () считается до limit
    round(
        (100 * query_stats.total_exec_time
         / nullif(sum(query_stats.total_exec_time) over (), 0))::numeric,
        1
    ) as pct_of_all,
    query_stats.calls,
    round(query_stats.mean_exec_time::numeric, 2) as mean_ms,
    query_stats.shared_blks_hit as blks_hit,
    query_stats.shared_blks_read as blks_read,
    left(regexp_replace(query_stats.query, '\s+', ' ', 'g'), 100) as query
from pg_stat_statements as query_stats
where query_stats.dbid = (select oid from pg_database where datname = current_database())
order by query_stats.total_exec_time desc
limit 10;

-- ---------------------------------------------------------------------
-- 2б. ТОП-10 по среднему времени одного вызова: самые медленные запросы
-- ---------------------------------------------------------------------
select
    round(query_stats.mean_exec_time::numeric, 2) as mean_ms,
    round(query_stats.max_exec_time::numeric, 2) as max_ms,
    round(query_stats.stddev_exec_time::numeric, 2) as stddev_ms,
    query_stats.calls,
    query_stats.rows / nullif(query_stats.calls, 0) as rows_per_call,
    left(regexp_replace(query_stats.query, '\s+', ' ', 'g'), 100) as query
from pg_stat_statements as query_stats
where query_stats.dbid = (select oid from pg_database where datname = current_database())
  and query_stats.calls > 0
order by query_stats.mean_exec_time desc
limit 10;

-- ---------------------------------------------------------------------
-- 3. Seq scan и index scan по таблицам.
--    Большая таблица с большим seq_scan и малой долей index scan:
--    кандидат на индекс.
-- ---------------------------------------------------------------------
select
    pg_stat_user_tables.relname as table_name,
    pg_stat_user_tables.n_live_tup as live_rows,
    pg_stat_user_tables.seq_scan,
    pg_stat_user_tables.seq_tup_read,
    -- idx_scan равен null у таблиц без индексов
    coalesce(pg_stat_user_tables.idx_scan, 0) as idx_scan,
    round(
        100.0 * coalesce(pg_stat_user_tables.idx_scan, 0)
        / nullif(pg_stat_user_tables.seq_scan + coalesce(pg_stat_user_tables.idx_scan, 0), 0),
        1
    ) as idx_scan_pct,
    pg_stat_user_tables.n_tup_ins as inserted,
    pg_stat_user_tables.n_tup_upd as updated,
    pg_stat_user_tables.n_tup_del as deleted,
    pg_stat_user_tables.n_dead_tup as dead_rows,
    greatest(pg_stat_user_tables.last_vacuum, pg_stat_user_tables.last_autovacuum)::timestamp(0) as last_vacuum,
    greatest(pg_stat_user_tables.last_analyze, pg_stat_user_tables.last_autoanalyze)::timestamp(0) as last_analyze
from pg_stat_user_tables
where pg_stat_user_tables.schemaname = 'public'
order by pg_stat_user_tables.seq_tup_read desc;

-- ---------------------------------------------------------------------
-- 4а. Использование индексов
-- ---------------------------------------------------------------------
select
    index_stats.relname as table_name,
    index_stats.indexrelname as index_name,
    index_stats.idx_scan,
    index_stats.idx_tup_read,
    index_stats.idx_tup_fetch,
    pg_size_pretty(pg_relation_size(index_stats.indexrelid)) as index_size,
    pg_index.indisunique as is_unique,
    pg_index.indisprimary as is_pk
from pg_stat_user_indexes as index_stats
join pg_index
    on pg_index.indexrelid = index_stats.indexrelid
where index_stats.schemaname = 'public'
order by
    table_name,
    index_stats.idx_scan desc;

-- ---------------------------------------------------------------------
-- 4б. Индексы, которые ни разу не использовались с последнего сброса.
--     PK и UNIQUE не показываем: они держат ограничения, даже если по
--     ним не ищут.
-- ---------------------------------------------------------------------
select
    index_stats.relname as table_name,
    index_stats.indexrelname as index_name,
    pg_size_pretty(pg_relation_size(index_stats.indexrelid)) as index_size
from pg_stat_user_indexes as index_stats
join pg_index
    on pg_index.indexrelid = index_stats.indexrelid
where index_stats.schemaname = 'public'
  and index_stats.idx_scan = 0
  and not pg_index.indisunique
order by pg_relation_size(index_stats.indexrelid) desc;

-- ---------------------------------------------------------------------
-- 5. Размер таблиц на диске
--    total = данные + индексы + TOAST
-- ---------------------------------------------------------------------
select
    pg_class.relname as table_name,
    case pg_class.relkind
        when 'r' then 'table'
        when 'm' then 'matview'
        when 'p' then 'partitioned'
    end as kind,
    -- reltuples = -1, пока таблицу ни разу не анализировали
    case when pg_class.reltuples >= 0 then pg_class.reltuples::bigint end as approx_rows,
    pg_size_pretty(pg_table_size(pg_class.oid)) as data_size,
    pg_size_pretty(pg_indexes_size(pg_class.oid)) as indexes_size,
    pg_size_pretty(pg_total_relation_size(pg_class.oid)) as total_size
from pg_class
join pg_namespace
    on pg_namespace.oid = pg_class.relnamespace
where pg_namespace.nspname = 'public'
  and pg_class.relkind in ('r', 'm', 'p')
order by pg_total_relation_size(pg_class.oid) desc;

select
    current_database() as database,
    pg_size_pretty(pg_database_size(current_database())) as database_size;

-- ---------------------------------------------------------------------
-- 6. Попадание в кэш (shared buffers). Для рабочей базы ожидаем > 99%.
-- ---------------------------------------------------------------------
select
    io_stats.relname as table_name,
    io_stats.heap_blks_read,
    io_stats.heap_blks_hit,
    round(
        100.0 * io_stats.heap_blks_hit
        / nullif(io_stats.heap_blks_hit + io_stats.heap_blks_read, 0),
        2
    ) as heap_hit_pct,
    io_stats.idx_blks_read,
    io_stats.idx_blks_hit,
    round(
        100.0 * io_stats.idx_blks_hit
        / nullif(io_stats.idx_blks_hit + io_stats.idx_blks_read, 0),
        2
    ) as idx_hit_pct
from pg_statio_user_tables as io_stats
where io_stats.schemaname = 'public'
order by io_stats.heap_blks_read + io_stats.heap_blks_hit desc;
