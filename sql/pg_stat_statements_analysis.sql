-- pg_stat_statements_analysis.sql
--
-- Purpose: Workload-wide query performance review from
--          pg_stat_statements. Reports whether the extension is
--          actually usable (preloaded and created in this database),
--          the settings in effect, a workload summary for the
--          current database, and the queries that matter most:
--          highest total execution time, highest mean execution
--          time, most calls, heaviest block I/O, and queries that
--          spill to temporary files. Read-only; it never resets
--          statistics and never changes a setting.
--
-- Usage:   psql -h <host> -p 5432 -U <user> -d <database> \
--                 -v top_n=10 \
--                 -v min_calls=5 \
--                 -f sql/pg_stat_statements_analysis.sql
--
--          All -v variables are optional. The defaults are set
--          below. min_calls applies only to the mean-time ranking,
--          so a query that ran once and happened to be slow does
--          not outrank a query that is slow every time.
--
--          pg_stat_statements only records anything when two
--          things are both true: the library is in
--          shared_preload_libraries (which needs a restart to
--          change) and CREATE EXTENSION pg_stat_statements has
--          been run in the database you connect to. Section 1
--          checks both and the script stops cleanly with setup
--          guidance if either is missing, instead of failing on
--          a view that does not exist.
--
--          Statistics are cluster-wide, but every ranking here is
--          filtered to the current database. Run the script once
--          per database you care about. Query text is truncated
--          for display; literals are already normalized to $1,
--          $2, and so on by the extension, which is what makes
--          grouping by query shape possible. Counters accumulate
--          since the last reset or restart (section 2 shows the
--          reset time when the server exposes it), so compare
--          runs over a known window, not against a number you
--          remember from last month.
--
--          How to read the rankings is in
--          docs/pg-stat-statements.md. In short: total time is
--          where the database spends its life, mean time is what
--          one user feels, and calls is where a cheap query stops
--          being cheap.
--
-- Tested:  PostgreSQL 16 on Ubuntu 24.04, against a local lab
--          database, in both states: extension not yet created
--          (clean guidance, no error) and after a manufactured
--          workload of point lookups, sequential scans, an
--          aggregation, and a sort forced to spill to disk.

\pset border 2
\pset null '(null)'

-- Configurable thresholds. A default applies only when the variable was
-- not passed on the command line (psql -v), so -v always wins.
\if :{?top_n}
\else
\set top_n 10
\endif
\if :{?min_calls}
\else
\set min_calls 5
\endif

\echo ''
\echo '=== 1. Is pg_stat_statements usable in this database? ==='
SELECT current_database() AS database,
       (SELECT setting FROM pg_settings
        WHERE name = 'shared_preload_libraries')
         AS shared_preload_libraries,
       EXISTS (SELECT 1 FROM pg_extension
               WHERE extname = 'pg_stat_statements')
         AS extension_created_here,
       (SELECT extversion FROM pg_extension
        WHERE extname = 'pg_stat_statements') AS extension_version;

-- The rankings below reference the pg_stat_statements view, which
-- exists only where the extension was created. Ask first, then let
-- psql decide whether those sections run at all.
SELECT CASE WHEN EXISTS (SELECT 1 FROM pg_extension
                         WHERE extname = 'pg_stat_statements')
            THEN 'true' ELSE 'false' END AS pss_ready \gset

\if :pss_ready

\echo ''
\echo '=== 2. Settings in effect ==='
SELECT name, setting, unit, source
FROM pg_settings
WHERE name IN ('pg_stat_statements.max',
               'pg_stat_statements.track',
               'pg_stat_statements.track_utility',
               'pg_stat_statements.save',
               'track_io_timing',
               'track_activity_query_size')
ORDER BY name;

-- pg_stat_statements_info exists on PostgreSQL 14 and later. On
-- older servers there is no reset timestamp to show, so skip the
-- section rather than error.
SELECT CASE WHEN to_regclass('pg_stat_statements_info') IS NOT NULL
            THEN 'true' ELSE 'false' END AS pss_info_ready \gset

\if :pss_info_ready
\echo ''
\echo '=== 3. Statistics window ==='
SELECT stats_reset,
       clock_timestamp() - stats_reset AS window_length,
       dealloc AS entries_evicted_at_max
FROM pg_stat_statements_info;
\endif

\echo ''
\echo '=== 4. Workload summary, current database ==='
SELECT count(*) AS distinct_query_shapes,
       sum(calls) AS total_calls,
       round(sum(total_exec_time)::numeric, 1) AS total_exec_ms,
       round((sum(total_exec_time)
              / nullif(sum(calls), 0))::numeric, 3)
         AS mean_exec_ms_per_call,
       sum(rows) AS total_rows,
       sum(shared_blks_hit) AS shared_blks_hit,
       sum(shared_blks_read) AS shared_blks_read,
       round(100.0 * sum(shared_blks_hit)
             / nullif(sum(shared_blks_hit)
                      + sum(shared_blks_read), 0), 2)
         AS shared_cache_hit_pct,
       sum(temp_blks_read + temp_blks_written) AS temp_blks,
       pg_size_pretty(sum(wal_bytes)) AS wal_generated
FROM pg_stat_statements
WHERE dbid = (SELECT oid FROM pg_database
              WHERE datname = current_database());

\echo ''
\echo '=== 5. Top queries by total execution time ==='
SELECT round((100.0 * total_exec_time
             / nullif(sum(total_exec_time) OVER (), 0))::numeric, 1)
         AS share_pct,
       calls,
       round(total_exec_time::numeric, 1) AS total_ms,
       round(mean_exec_time::numeric, 3) AS mean_ms,
       round(stddev_exec_time::numeric, 3) AS stddev_ms,
       rows,
       left(regexp_replace(query, '\s+', ' ', 'g'), 110) AS query
FROM pg_stat_statements
WHERE dbid = (SELECT oid FROM pg_database
              WHERE datname = current_database())
ORDER BY total_exec_time DESC
LIMIT :top_n;

\echo ''
\echo '=== 6. Slowest queries by mean execution time ==='
\echo '(minimum calls applied, so one-off outliers do not rank)'
SELECT calls,
       round(mean_exec_time::numeric, 3) AS mean_ms,
       round(max_exec_time::numeric, 1) AS max_ms,
       round(total_exec_time::numeric, 1) AS total_ms,
       round((rows::numeric / calls), 1) AS rows_per_call,
       left(regexp_replace(query, '\s+', ' ', 'g'), 110) AS query
FROM pg_stat_statements
WHERE dbid = (SELECT oid FROM pg_database
              WHERE datname = current_database())
  AND calls >= :min_calls
ORDER BY mean_exec_time DESC
LIMIT :top_n;

\echo ''
\echo '=== 7. Most frequently called queries ==='
SELECT calls,
       round(mean_exec_time::numeric, 3) AS mean_ms,
       round(total_exec_time::numeric, 1) AS total_ms,
       round((rows::numeric / calls), 1) AS rows_per_call,
       left(regexp_replace(query, '\s+', ' ', 'g'), 110) AS query
FROM pg_stat_statements
WHERE dbid = (SELECT oid FROM pg_database
              WHERE datname = current_database())
ORDER BY calls DESC
LIMIT :top_n;

\echo ''
\echo '=== 8. Heaviest block I/O ==='
SELECT calls,
       shared_blks_read,
       shared_blks_hit,
       round((100.0 * shared_blks_hit
             / nullif(shared_blks_hit + shared_blks_read, 0))::numeric, 1)
         AS cache_hit_pct,
       round(blk_read_time::numeric, 1) AS blk_read_ms,
       pg_size_pretty(wal_bytes) AS wal_generated,
       left(regexp_replace(query, '\s+', ' ', 'g'), 110) AS query
FROM pg_stat_statements
WHERE dbid = (SELECT oid FROM pg_database
              WHERE datname = current_database())
  AND shared_blks_read + shared_blks_hit > 0
ORDER BY shared_blks_read DESC, shared_blks_hit DESC
LIMIT :top_n;

\echo ''
\echo '=== 9. Queries spilling to temporary files ==='
\echo '(sorts and hashes that outgrew work_mem; empty is good)'
SELECT calls,
       temp_blks_written,
       temp_blks_read,
       pg_size_pretty(temp_blks_written
                      * current_setting('block_size')::bigint)
         AS temp_written,
       round(mean_exec_time::numeric, 3) AS mean_ms,
       left(regexp_replace(query, '\s+', ' ', 'g'), 110) AS query
FROM pg_stat_statements
WHERE dbid = (SELECT oid FROM pg_database
              WHERE datname = current_database())
  AND temp_blks_written > 0
ORDER BY temp_blks_written DESC
LIMIT :top_n;

\else

\echo ''
\echo 'pg_stat_statements is not created in this database, so there'
\echo 'is nothing to rank yet. Two steps make it usable:'
\echo ''
\echo '  1. Add pg_stat_statements to shared_preload_libraries and'
\echo '     restart the server (a reload is not enough):'
\echo '       ALTER SYSTEM SET shared_preload_libraries ='
\echo '         ''pg_stat_statements'';'
\echo '     Append to any libraries already listed there instead of'
\echo '     replacing them. On Amazon RDS, set it in the parameter'
\echo '     group and reboot the instance.'
\echo '  2. Create the extension in each database you want to'
\echo '     inspect:'
\echo '       CREATE EXTENSION pg_stat_statements;'
\echo ''
\echo 'Then let real workload run for a while and re-run this'
\echo 'script. Section 1 above shows which of the two steps is'
\echo 'already done.'

\endif
