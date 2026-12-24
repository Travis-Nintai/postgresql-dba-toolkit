-- index_health_check.sql
--
-- Purpose: Index health review for the current database. Reports
--          the statistics window the usage counters cover, index
--          inventory and size, invalid or not-ready indexes,
--          indexes with no recorded scans, redundant indexes
--          (exact duplicates and left-prefix indexes covered by a
--          longer index), foreign keys with no supporting index,
--          the largest indexes with their scan counts, and a
--          summary verdict. Read-only; it drops nothing and
--          creates nothing.
--
-- Usage:   psql -h <host> -p 5432 -U <user> -d <database> \
--                 -v min_unused_index_mb=1 \
--                 -v top_n=20 \
--                 -f sql/index_health_check.sql
--
--          All -v variables are optional. The defaults are set
--          below. min_unused_index_mb keeps tiny unused indexes
--          out of section 4; set it to 0 to see every one.
--
--          Read the statistics window in section 1 before
--          believing any "unused" finding. idx_scan counters
--          accumulate since the last statistics reset (or since
--          the index was created, if that is later), and they
--          say nothing about a monthly report, a failover, or a
--          query that only runs at quarter end. An index with
--          zero scans over a short window is a question, not a
--          drop candidate. Primary key and unique indexes are
--          excluded from the unused list because they enforce
--          constraints whether or not anything scans them.
--
--          The redundant-index section is deliberately
--          conservative. It only pairs indexes on the same table
--          with the same access method, the same predicate, no
--          expressions, and matching operator classes,
--          collations, and sort options on the shared columns,
--          where the candidate's key columns are a left prefix
--          of the keeper's key columns and any included columns
--          of the candidate also appear in the keeper. A
--          candidate that is primary key, unique, or backed by
--          a constraint is never listed as redundant. Even so,
--          review the pair before dropping: the longer index
--          answers the same lookups, but it is larger, and on a
--          write-heavy table the smaller index may be the one
--          worth keeping instead.
--
--          A foreign key needs an index on the referencing
--          columns, or every delete or key update on the parent
--          table scans the child table to check for references,
--          and joins from parent to child scan as well.
--          PostgreSQL does not create that index automatically.
--          Section 6 lists foreign keys where no index has the
--          referencing columns as its leading key columns.
--
--          How to act on each section, including the safe way to
--          drop an index (DROP INDEX CONCURRENTLY, one at a
--          time, watching for regressions), is in
--          docs/index-health.md.
--
-- Tested:  PostgreSQL 16 on Ubuntu 24.04, against a local lab
--          database built with one of each finding: an unused
--          index, an exact duplicate, a left-prefix redundant
--          index, a unique index left invalid by a failed
--          CREATE UNIQUE INDEX CONCURRENTLY, and a foreign key
--          with no supporting index, plus primary key, unique,
--          partial, and expression indexes that must not be
--          flagged.

\pset border 2
\pset null '(null)'

-- Configurable thresholds. A default applies only when the variable was
-- not passed on the command line (psql -v), so -v always wins.
\if :{?min_unused_index_mb}
\else
\set min_unused_index_mb 1
\endif
\if :{?top_n}
\else
\set top_n 20
\endif

\echo ''
\echo '=== 1. Statistics window and index inventory ==='
\echo '(idx_scan counters mean nothing without the window they cover)'
SELECT current_database() AS database,
       (SELECT stats_reset FROM pg_stat_database
        WHERE datname = current_database()) AS stats_reset,
       clock_timestamp()
         - (SELECT stats_reset FROM pg_stat_database
            WHERE datname = current_database()) AS window_length,
       (SELECT count(*) FROM pg_stat_user_indexes) AS user_indexes,
       (SELECT pg_size_pretty(sum(pg_relation_size(indexrelid)))
        FROM pg_stat_user_indexes) AS total_index_size,
       (SELECT pg_size_pretty(sum(pg_relation_size(relid)))
        FROM pg_stat_user_tables) AS total_table_size;

\echo ''
\echo '=== 2. Indexes by access method ==='
SELECT am.amname AS access_method,
       count(*) AS indexes,
       pg_size_pretty(sum(pg_relation_size(c.oid))) AS total_size,
       count(*) FILTER (WHERE NOT i.indisvalid) AS invalid
FROM pg_index i
JOIN pg_class c ON c.oid = i.indexrelid
JOIN pg_class t ON t.oid = i.indrelid
JOIN pg_am am ON am.oid = c.relam
JOIN pg_namespace n ON n.oid = t.relnamespace
WHERE left(n.nspname, 3) <> 'pg_'
  AND n.nspname <> 'information_schema'
GROUP BY am.amname
ORDER BY indexes DESC;

\echo ''
\echo '=== 3. Invalid or not-ready indexes ==='
\echo '(left behind by a failed CREATE INDEX CONCURRENTLY; the planner'
\echo ' ignores them, but writes still maintain them. Empty is good.)'
SELECT n.nspname AS schema,
       t.relname AS table_name,
       c.relname AS index_name,
       i.indisvalid AS is_valid,
       i.indisready AS is_ready,
       pg_size_pretty(pg_relation_size(c.oid)) AS index_size,
       pg_get_indexdef(c.oid) AS definition
FROM pg_index i
JOIN pg_class c ON c.oid = i.indexrelid
JOIN pg_class t ON t.oid = i.indrelid
JOIN pg_namespace n ON n.oid = t.relnamespace
WHERE left(n.nspname, 3) <> 'pg_'
  AND n.nspname <> 'information_schema'
  AND (NOT i.indisvalid OR NOT i.indisready)
ORDER BY n.nspname, t.relname, c.relname;

\echo ''
\echo '=== 4. Indexes with no recorded scans ==='
\echo '(primary key and unique indexes excluded; they enforce'
\echo ' constraints. Check the window in section 1 first.)'
SELECT s.schemaname AS schema,
       s.relname AS table_name,
       s.indexrelname AS index_name,
       pg_size_pretty(pg_relation_size(s.indexrelid)) AS index_size,
       s.idx_scan,
       t.n_tup_ins + t.n_tup_upd + t.n_tup_del AS table_writes,
       pg_get_indexdef(s.indexrelid) AS definition
FROM pg_stat_user_indexes s
JOIN pg_index i ON i.indexrelid = s.indexrelid
JOIN pg_stat_user_tables t ON t.relid = s.relid
WHERE s.idx_scan = 0
  AND NOT i.indisprimary
  AND NOT i.indisunique
  AND i.indisvalid
  AND pg_relation_size(s.indexrelid)
        >= :min_unused_index_mb * 1024 * 1024
ORDER BY pg_relation_size(s.indexrelid) DESC
LIMIT :top_n;

\echo ''
\echo '=== 5. Redundant indexes ==='
\echo '(candidate is covered by keeper; review the pair before'
\echo ' dropping either one. Expression indexes are not paired.'
\echo ' A prefix index covered by two duplicates appears twice,'
\echo ' once per keeper; dropping one duplicate leaves one row.)'
WITH idx AS (
    SELECT i.indexrelid,
           i.indrelid,
           i.indnatts,
           i.indnkeyatts,
           i.indisunique,
           i.indisprimary,
           string_to_array(i.indkey::text, ' ')::int[] AS cols,
           string_to_array(i.indclass::text, ' ')::oid[] AS classes,
           string_to_array(i.indcollation::text, ' ')::oid[]
             AS collations,
           string_to_array(i.indoption::text, ' ')::int[] AS options,
           pg_get_expr(i.indpred, i.indrelid) AS predicate,
           i.indexprs IS NOT NULL AS is_expression,
           c.relname AS index_name,
           c.relam,
           EXISTS (SELECT 1 FROM pg_constraint con
                   WHERE con.conindid = i.indexrelid)
             AS constraint_backed
    FROM pg_index i
    JOIN pg_class c ON c.oid = i.indexrelid
    JOIN pg_class t ON t.oid = i.indrelid
    JOIN pg_namespace n ON n.oid = t.relnamespace
    WHERE left(n.nspname, 3) <> 'pg_'
  AND n.nspname <> 'information_schema'
      AND i.indisvalid
      AND i.indisready
)
SELECT tn.nspname AS schema,
       t.relname AS table_name,
       cand.index_name AS redundant_candidate,
       pg_size_pretty(pg_relation_size(cand.indexrelid))
         AS candidate_size,
       keep.index_name AS covered_by,
       pg_size_pretty(pg_relation_size(keep.indexrelid))
         AS keeper_size,
       CASE WHEN cand.indnkeyatts = keep.indnkeyatts
              AND cand.indnatts = keep.indnatts
            THEN 'exact duplicate'
            ELSE 'left prefix' END AS kind,
       pg_get_indexdef(cand.indexrelid) AS candidate_definition
FROM idx cand
JOIN idx keep
  ON keep.indrelid = cand.indrelid
 AND keep.indexrelid <> cand.indexrelid
 AND keep.relam = cand.relam
 AND keep.predicate IS NOT DISTINCT FROM cand.predicate
 AND NOT cand.is_expression
 AND NOT keep.is_expression
 -- Candidate key columns are a left prefix of the keeper key
 -- columns, with matching operator class, collation, and options.
 AND cand.cols[1:cand.indnkeyatts]
       = keep.cols[1:cand.indnkeyatts]
 AND cand.classes[1:cand.indnkeyatts]
       = keep.classes[1:cand.indnkeyatts]
 AND cand.collations[1:cand.indnkeyatts]
       = keep.collations[1:cand.indnkeyatts]
 AND cand.options[1:cand.indnkeyatts]
       = keep.options[1:cand.indnkeyatts]
 -- Any included columns of the candidate must also be in the
 -- keeper, or the candidate still serves covering scans the
 -- keeper cannot.
 AND (cand.indnatts = cand.indnkeyatts
      OR cand.cols[cand.indnkeyatts + 1:cand.indnatts]
           <@ keep.cols)
 -- The keeper must be at least as wide, and for an exact-width
 -- pair only one direction is reported (the later index name is
 -- the candidate), so a duplicate pair appears once.
 AND (keep.indnkeyatts > cand.indnkeyatts
      OR (keep.indnkeyatts = cand.indnkeyatts
          AND keep.indnatts >= cand.indnatts
          AND keep.index_name < cand.index_name))
JOIN pg_class t ON t.oid = cand.indrelid
JOIN pg_namespace tn ON tn.oid = t.relnamespace
WHERE NOT cand.indisprimary
  AND NOT cand.indisunique
  AND NOT cand.constraint_backed
ORDER BY pg_relation_size(cand.indexrelid) DESC,
         cand.index_name, keep.index_name
LIMIT :top_n;

\echo ''
\echo '=== 6. Foreign keys with no supporting index ==='
\echo '(parent deletes and key updates scan the child table;'
\echo ' PostgreSQL does not index foreign keys automatically)'
SELECT con.conname AS constraint_name,
       cn.nspname AS child_schema,
       child.relname AS child_table,
       (SELECT string_agg(a.attname, ', ' ORDER BY k.ord)
        FROM unnest(con.conkey) WITH ORDINALITY AS k(attnum, ord)
        JOIN pg_attribute a
          ON a.attrelid = con.conrelid AND a.attnum = k.attnum)
         AS child_columns,
       pn.nspname AS parent_schema,
       parent.relname AS parent_table,
       CASE con.confdeltype
         WHEN 'a' THEN 'NO ACTION'
         WHEN 'r' THEN 'RESTRICT'
         WHEN 'c' THEN 'CASCADE'
         WHEN 'n' THEN 'SET NULL'
         WHEN 'd' THEN 'SET DEFAULT'
       END AS on_delete,
       pg_size_pretty(pg_relation_size(child.oid)) AS child_size,
       (SELECT n_live_tup FROM pg_stat_user_tables
        WHERE relid = child.oid) AS child_live_rows
FROM pg_constraint con
JOIN pg_class child ON child.oid = con.conrelid
JOIN pg_namespace cn ON cn.oid = child.relnamespace
JOIN pg_class parent ON parent.oid = con.confrelid
JOIN pg_namespace pn ON pn.oid = parent.relnamespace
WHERE con.contype = 'f'
  AND left(cn.nspname, 3) <> 'pg_'
  AND cn.nspname <> 'information_schema'
  AND NOT EXISTS (
      SELECT 1
      FROM pg_index i
      WHERE i.indrelid = con.conrelid
        AND i.indisvalid
        AND i.indisready
        AND i.indpred IS NULL
        AND i.indexprs IS NULL
        AND i.indnkeyatts >= array_length(con.conkey, 1)
        -- The foreign key columns are the leading key columns of
        -- the index, in any order: an equality lookup on all of
        -- them can use the index either way.
        AND (string_to_array(i.indkey::text, ' ')::int[])
              [1:array_length(con.conkey, 1)]
              @> string_to_array(trim(both '{}' from con.conkey::text), ',')::int[]
        AND string_to_array(trim(both '{}' from con.conkey::text), ',')::int[] @>
              (string_to_array(i.indkey::text, ' ')::int[])
                [1:array_length(con.conkey, 1)]
  )
ORDER BY pg_relation_size(child.oid) DESC, con.conname
LIMIT :top_n;

\echo ''
\echo '=== 7. Largest indexes and their use ==='
SELECT s.schemaname AS schema,
       s.relname AS table_name,
       s.indexrelname AS index_name,
       pg_size_pretty(pg_relation_size(s.indexrelid)) AS index_size,
       pg_size_pretty(pg_relation_size(s.relid)) AS table_size,
       round(100.0 * pg_relation_size(s.indexrelid)
             / nullif(pg_relation_size(s.relid), 0), 1)
         AS index_to_table_pct,
       s.idx_scan,
       s.idx_tup_read,
       s.idx_tup_fetch
FROM pg_stat_user_indexes s
ORDER BY pg_relation_size(s.indexrelid) DESC
LIMIT :top_n;

\echo ''
\echo '=== 8. Summary ==='
SELECT
  (SELECT count(*) FROM pg_index i
   JOIN pg_class t ON t.oid = i.indrelid
   JOIN pg_namespace n ON n.oid = t.relnamespace
   WHERE left(n.nspname, 3) <> 'pg_'
  AND n.nspname <> 'information_schema'
     AND (NOT i.indisvalid OR NOT i.indisready))
    AS invalid_or_not_ready,
  (SELECT count(*) FROM pg_stat_user_indexes s
   JOIN pg_index i ON i.indexrelid = s.indexrelid
   WHERE s.idx_scan = 0
     AND NOT i.indisprimary
     AND NOT i.indisunique
     AND i.indisvalid
     AND pg_relation_size(s.indexrelid)
           >= :min_unused_index_mb * 1024 * 1024)
    AS unused_at_threshold,
  (SELECT pg_size_pretty(coalesce(
             sum(pg_relation_size(s.indexrelid)), 0))
   FROM pg_stat_user_indexes s
   JOIN pg_index i ON i.indexrelid = s.indexrelid
   WHERE s.idx_scan = 0
     AND NOT i.indisprimary
     AND NOT i.indisunique
     AND i.indisvalid
     AND pg_relation_size(s.indexrelid)
           >= :min_unused_index_mb * 1024 * 1024)
    AS unused_size_at_threshold,
  (SELECT count(*) FROM pg_constraint con
   JOIN pg_class child ON child.oid = con.conrelid
   JOIN pg_namespace cn ON cn.oid = child.relnamespace
   WHERE con.contype = 'f'
     AND left(cn.nspname, 3) <> 'pg_'
  AND cn.nspname <> 'information_schema'
     AND NOT EXISTS (
         SELECT 1 FROM pg_index i
         WHERE i.indrelid = con.conrelid
           AND i.indisvalid AND i.indisready
           AND i.indpred IS NULL AND i.indexprs IS NULL
           AND i.indnkeyatts >= array_length(con.conkey, 1)
           AND (string_to_array(i.indkey::text, ' ')::int[])
                 [1:array_length(con.conkey, 1)]
              @> string_to_array(trim(both '{}' from con.conkey::text), ',')::int[]
           AND string_to_array(trim(both '{}' from con.conkey::text), ',')::int[] @>
                 (string_to_array(i.indkey::text, ' ')::int[])
                   [1:array_length(con.conkey, 1)]))
    AS foreign_keys_without_index,
  CASE
    WHEN (SELECT count(*) FROM pg_index i
          JOIN pg_class t ON t.oid = i.indrelid
          JOIN pg_namespace n ON n.oid = t.relnamespace
          WHERE left(n.nspname, 3) <> 'pg_'
  AND n.nspname <> 'information_schema'
            AND (NOT i.indisvalid OR NOT i.indisready)) > 0
      THEN 'ACTION: invalid indexes present; drop or rebuild them'
    WHEN (SELECT count(*) FROM pg_constraint con
          JOIN pg_class child ON child.oid = con.conrelid
          JOIN pg_namespace cn ON cn.oid = child.relnamespace
          WHERE con.contype = 'f'
            AND left(cn.nspname, 3) <> 'pg_'
  AND cn.nspname <> 'information_schema'
            AND NOT EXISTS (
                SELECT 1 FROM pg_index i
                WHERE i.indrelid = con.conrelid
                  AND i.indisvalid AND i.indisready
                  AND i.indpred IS NULL AND i.indexprs IS NULL
                  AND i.indnkeyatts >= array_length(con.conkey, 1)
                  AND (string_to_array(i.indkey::text, ' ')::int[])
                        [1:array_length(con.conkey, 1)]
              @> string_to_array(trim(both '{}' from con.conkey::text), ',')::int[]
                  AND string_to_array(trim(both '{}' from con.conkey::text), ',')::int[] @>
                        (string_to_array(i.indkey::text, ' ')::int[])
                          [1:array_length(con.conkey, 1)])) > 0
      THEN 'REVIEW: foreign keys without a supporting index'
    ELSE 'OK: no invalid indexes, every foreign key indexed'
  END AS verdict;
