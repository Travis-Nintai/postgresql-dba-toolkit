-- rds_readiness_check.sql
--
-- Purpose: Readiness check for migrating a self-managed PostgreSQL
--          database to Amazon RDS for PostgreSQL. Reports the things
--          that do not move unchanged to RDS: roles holding SUPERUSER
--          (no role can hold it on RDS), roles holding REPLICATION,
--          installed extensions that RDS does not support or that need
--          shared_preload_libraries, tables without a primary key,
--          unlogged tables, large objects, foreign data wrappers, and
--          logical replication objects, plus the settings that behave
--          differently on RDS and the largest tables in the database.
--          Read-only; issues no writes.
--
--          The check covers one database at a time for the
--          database-level findings (extensions, tables, large objects,
--          publications). Roles are instance-wide. Run it once per
--          database you plan to migrate.
--
--          The role running the check is treated as the operator and
--          is listed as a note rather than counted as a blocker: the
--          lab instance's own superuser stands in for the DBA role,
--          and on RDS that role becomes the master user holding
--          rds_superuser instead. Any OTHER superuser role is a
--          blocker, because its privileges have no equivalent on RDS
--          and whatever it owns needs a plan before migration.
--
-- Usage:   psql -h <host> -p 5432 -U <user> -d <database> \
--                 -v warn_large_table_mb=1024 \
--                 -f sql/rds_readiness_check.sql
--
--          The -v variable is optional. Tables at or above
--          warn_large_table_mb are flagged in section 9 so the load
--          method for each large table gets planned deliberately
--          instead of discovered mid-migration.
--
--          The mysql_fdw BLOCKER branch in section 6 was
--          logic-reviewed, not executed: the mysql_fdw package is
--          not installable in this lab (its libmysqlclient
--          dependency is missing from the local mirror), so no
--          mysql_fdw server could be built here. The foreign server
--          section itself was exercised with a postgres_fdw server.
--
-- Tested:  PostgreSQL 16 on Ubuntu 24.04, against a local lab
--          database built with one of each finding.

\pset border 2
\pset null '(null)'

-- Configurable threshold. A default applies only when the variable was
-- not passed on the command line (psql -v), so -v always wins.
\if :{?warn_large_table_mb}
\else
\set warn_large_table_mb 1024
\endif

\echo ''
\echo '=== 1. Instance and database summary ==='
SELECT version() AS server_version,
       current_database() AS database,
       pg_size_pretty(pg_database_size(current_database()))
         AS database_size,
       pg_encoding_to_char(d.encoding) AS encoding,
       d.datcollate AS collation,
       d.datctype AS ctype
FROM pg_database d
WHERE d.datname = current_database();

\echo ''
\echo '=== 2. Superuser and replication roles ==='
\echo 'RDS grants no true SUPERUSER. The master user holds'
\echo 'rds_superuser instead, and replication privilege comes from'
\echo 'the rds_replication role. Any other superuser role is a'
\echo 'blocker: what it owns needs a plan before migration.'
SELECT rolname,
       rolsuper AS superuser,
       rolreplication AS replication,
       rolcanlogin AS can_login,
       CASE WHEN rolsuper AND rolname <> current_user
            THEN 'BLOCKER: holds SUPERUSER, which no role can hold on RDS'
            WHEN rolsuper
            THEN 'NOTE: the role running this check; on RDS the master user holds rds_superuser instead'
            WHEN rolreplication AND rolname <> current_user
            THEN 'WARNING: holds REPLICATION; on RDS grant rds_replication instead'
            WHEN rolreplication
            THEN 'NOTE: the role running this check holds REPLICATION'
            ELSE 'OK' END AS status
FROM pg_roles
ORDER BY rolsuper DESC, rolreplication DESC, rolname;

\echo ''
\echo '=== 3. Installed extensions ==='
\echo 'Extensions are per database; this lists only the current'
\echo 'database. Compare anything unexpected against SHOW'
\echo 'rds.extensions on the target instance, or the RDS extension'
\echo 'tables for the target major version.'
SELECT e.extname AS extension,
       e.extversion AS version,
       n.nspname AS schema,
       CASE WHEN e.extname IN ('plpythonu', 'plpython3u', 'plperlu',
                               'plv8', 'pljava', 'plr')
            THEN 'BLOCKER: not supported on RDS for PostgreSQL'
            WHEN e.extname IN ('pg_stat_statements', 'auto_explain',
                               'pg_cron', 'pgaudit', 'pg_hint_plan',
                               'pglogical')
            THEN 'WARNING: needs shared_preload_libraries in the parameter group, then a reboot'
            WHEN e.extname IN ('postgis', 'postgres_fdw', 'pgcrypto',
                               'pg_trgm', 'hstore', 'citext',
                               'uuid-ossp', 'pg_partman', 'pg_repack',
                               'pgvector', 'plpgsql', 'plperl', 'pltcl')
            THEN 'Supported on RDS for PostgreSQL; confirm the version in the RDS extension tables'
            ELSE 'Check against SHOW rds.extensions on the target' END
         AS status
FROM pg_extension e
JOIN pg_namespace n ON n.oid = e.extnamespace
ORDER BY e.extname;

\echo ''
\echo '=== 4. Tables without a primary key ==='
\echo 'Logical replication and DMS change data capture cannot'
\echo 'replicate UPDATE or DELETE on a table with no primary key,'
\echo 'and pglogical has the same requirement.'
SELECT n.nspname AS schema,
       c.relname AS table_name,
       c.reltuples::bigint AS estimated_rows,
       'WARNING: no primary key; add one before relying on logical replication or CDC'
         AS status
FROM pg_class c
JOIN pg_namespace n ON n.oid = c.relnamespace
WHERE c.relkind = 'r'
  AND n.nspname NOT IN ('pg_catalog', 'information_schema')
  AND n.nspname NOT LIKE 'pg_temp%'
  AND NOT EXISTS (SELECT 1 FROM pg_index i
                  WHERE i.indrelid = c.oid AND i.indisprimary)
ORDER BY n.nspname, c.relname;

\echo ''
\echo '=== 5. Unlogged tables ==='
\echo 'An unlogged table loses its contents on a crash or a'
\echo 'failover, and logical replication skips it entirely.'
SELECT n.nspname AS schema,
       c.relname AS table_name,
       pg_size_pretty(pg_total_relation_size(c.oid)) AS total_size,
       'WARNING: unlogged; contents do not survive a crash or failover and are not replicated'
         AS status
FROM pg_class c
JOIN pg_namespace n ON n.oid = c.relnamespace
WHERE c.relkind = 'r'
  AND c.relpersistence = 'u'
  AND n.nspname NOT IN ('pg_catalog', 'information_schema')
  AND n.nspname NOT LIKE 'pg_temp%'
ORDER BY n.nspname, c.relname;

\echo ''
\echo '=== 6. Large objects ==='
\echo 'pg_dump carries large objects. DMS needs full LOB mode for'
\echo 'them, with its size and performance limits, and a Blue/Green'
\echo 'deployment using logical replication does not carry them.'
SELECT count(DISTINCT m.oid) AS large_objects,
       pg_size_pretty(coalesce(sum(octet_length(l.data)), 0)::bigint)
         AS total_size,
       CASE WHEN count(DISTINCT m.oid) > 0
            THEN 'WARNING: large objects need a migration plan; see the RDS notes doc'
            ELSE 'OK: no large objects' END AS status
FROM pg_largeobject_metadata m
LEFT JOIN pg_largeobject l ON l.loid = m.oid;

\echo ''
\echo '=== 7. Foreign data wrappers and servers ==='
SELECT w.fdwname AS wrapper,
       s.srvname AS server,
       CASE WHEN w.fdwname = 'mysql_fdw'
            THEN 'BLOCKER: mysql_fdw is not supported on RDS for PostgreSQL'
            WHEN w.fdwname IN ('postgres_fdw', 'oracle_fdw', 'tds_fdw')
            THEN 'Supported on RDS for PostgreSQL; confirm the version in the RDS extension tables'
            ELSE 'NOTE: confirm this wrapper is in the supported list for the target version'
            END AS status
FROM pg_foreign_server s
JOIN pg_foreign_data_wrapper w ON w.oid = s.srvfdw
ORDER BY w.fdwname, s.srvname;

\echo ''
\echo '=== 8. Logical replication objects ==='
\echo 'Publications and subscriptions need rds.logical_replication'
\echo 'set to 1 in the parameter group on the RDS target, which'
\echo 'raises wal_level to logical.'
SELECT 'publication' AS object_type,
       pubname AS name,
       'WARNING: publication; the target needs rds.logical_replication = 1'
         AS status
FROM pg_publication
UNION ALL
SELECT 'subscription' AS object_type,
       subname AS name,
       'NOTE: subscription; the target needs rds.logical_replication = 1 and the publisher must stay reachable'
         AS status
FROM pg_subscription
ORDER BY object_type, name;

\echo ''
\echo '=== 9. Settings that behave differently on RDS ==='
SELECT name,
       setting,
       unit,
       context,
       CASE name
         WHEN 'wal_level'
         THEN 'RDS sets this from rds.logical_replication; set that parameter to 1 for DMS CDC or logical replication'
         WHEN 'max_connections'
         THEN 'RDS default is a formula over instance memory: LEAST({DBInstanceClassMemory/9531392},5000); set it in a custom parameter group'
         WHEN 'shared_buffers'
         THEN 'RDS default is about 25 percent of instance memory ({DBInstanceClassMemory/10922})'
         WHEN 'ssl'
         THEN 'RDS for PostgreSQL 15 and later sets rds.force_ssl to 1 by default, so unencrypted connections are refused'
         WHEN 'autovacuum'
         THEN 'On unless the parameter group turns it off; leave it on'
         WHEN 'log_min_duration_statement'
         THEN 'Set in the parameter group; logs reach CloudWatch when log exports are enabled'
         WHEN 'max_wal_senders'
         THEN 'RDS manages this for its own replication; read replicas and Multi-AZ use it internally'
         ELSE '' END AS rds_note
FROM pg_settings
WHERE name IN ('wal_level',
               'max_connections',
               'shared_buffers',
               'ssl',
               'autovacuum',
               'log_min_duration_statement',
               'max_wal_senders')
ORDER BY name;

\echo ''
\echo '=== 10. Data size and large tables ==='
SELECT n.nspname AS schema,
       c.relname AS table_name,
       pg_size_pretty(pg_total_relation_size(c.oid)) AS total_size,
       CASE WHEN pg_total_relation_size(c.oid)
                 >= (:warn_large_table_mb::bigint * 1024 * 1024)
            THEN 'WARNING: over the large table threshold; plan the load method for this table'
            ELSE 'OK' END AS status
FROM pg_class c
JOIN pg_namespace n ON n.oid = c.relnamespace
WHERE c.relkind IN ('r', 'm')
  AND n.nspname NOT IN ('pg_catalog', 'information_schema')
  AND n.nspname NOT LIKE 'pg_temp%'
ORDER BY pg_total_relation_size(c.oid) DESC;

\echo ''
\echo '=== 11. Summary verdict ==='
SELECT
  (SELECT count(*) FROM pg_roles
    WHERE rolsuper AND rolname <> current_user)
  + (SELECT count(*) FROM pg_extension
    WHERE extname IN ('plpythonu', 'plpython3u', 'plperlu',
                      'plv8', 'pljava', 'plr'))
  + (SELECT count(*) FROM pg_foreign_server s
    JOIN pg_foreign_data_wrapper w ON w.oid = s.srvfdw
    WHERE w.fdwname = 'mysql_fdw')
  AS blockers,
  (SELECT count(*) FROM pg_roles
    WHERE rolreplication AND NOT rolsuper
      AND rolname <> current_user)
  + (SELECT count(*) FROM pg_class c
    JOIN pg_namespace n ON n.oid = c.relnamespace
    WHERE c.relkind = 'r'
      AND n.nspname NOT IN ('pg_catalog', 'information_schema')
      AND n.nspname NOT LIKE 'pg_temp%'
      AND NOT EXISTS (SELECT 1 FROM pg_index i
                      WHERE i.indrelid = c.oid AND i.indisprimary))
  + (SELECT count(*) FROM pg_class c
    JOIN pg_namespace n ON n.oid = c.relnamespace
    WHERE c.relkind = 'r' AND c.relpersistence = 'u'
      AND n.nspname NOT IN ('pg_catalog', 'information_schema')
      AND n.nspname NOT LIKE 'pg_temp%')
  + (CASE WHEN (SELECT count(*) FROM pg_largeobject_metadata) > 0
          THEN 1 ELSE 0 END)
  + (SELECT count(*) FROM pg_extension
    WHERE extname IN ('pg_stat_statements', 'auto_explain',
                      'pg_cron', 'pgaudit', 'pg_hint_plan',
                      'pglogical'))
  + (SELECT count(*) FROM pg_publication)
  AS warnings
\gset

SELECT :blockers AS blockers,
       :warnings AS warnings,
       CASE WHEN :blockers > 0
            THEN 'NOT READY: resolve every BLOCKER before migrating'
            WHEN :warnings > 0
            THEN 'REVIEW NEEDED: no blockers, but review every WARNING'
            ELSE 'READY: no blockers or warnings found by this check'
            END AS verdict;

\echo ''
\echo 'RDS readiness check complete.'
\echo 'This check covers one database. Run it once per database you'
\echo 'plan to migrate, and read docs/aws-rds-postgresql.md for what'
\echo 'each finding means on RDS.'
