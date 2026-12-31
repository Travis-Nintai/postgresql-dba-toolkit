-- logical_replication_health_check.sql
--
-- Purpose: Logical replication health review for the current
--          database. Reports the settings logical replication
--          depends on, publications and the tables they publish
--          (with a replica identity risk flag), subscriptions
--          and whether their apply workers are actually
--          running, cumulative apply and sync error counts,
--          per-table initial sync state, logical replication
--          slots and the WAL they retain, and a summary
--          verdict. Read-only; it creates, alters, and drops
--          nothing.
--
-- Usage:   psql -h <host> -p 5432 -U <user> -d <database> \
--                 -v warn_retained_wal_mb=1024 \
--                 -f sql/logical_replication_health_check.sql
--
--          Run it in the database that holds the publications
--          or subscriptions you want to review. Publications
--          and subscriptions belong to one database, so a run
--          in a different database will not see them. Logical
--          replication slots are cluster-wide and are reported
--          for every database, because retained WAL from a
--          slot in another database still fills this cluster's
--          disk. The -v variable is optional; the default is
--          set below.
--
--          The subscription connection string is deliberately
--          never printed. pg_subscription.subconninfo can
--          contain a password, and a health check that pastes
--          credentials into a log file is a finding, not a
--          tool. Check the connection string separately, in a
--          session you control, if you need it.
--
--          Replica identity decides whether UPDATE and DELETE
--          can be replicated at all. Section 3 flags published
--          tables where updates or deletes are published but
--          the table has no usable replica identity: replica
--          identity NOTHING, or the default identity on a
--          table with no primary key. On the publisher, an
--          UPDATE or DELETE on such a table raises an error
--          instead of replicating, so the application finds
--          out before the DBA does. Replica identity FULL
--          works, but it sends the whole old row and forces
--          a sequential scan on the subscriber for every
--          update and delete unless the subscriber has a
--          suitable index, so it is flagged for review.
--
--          Apply and sync error counts in section 5 are
--          cumulative since the statistics were last reset,
--          not a statement about right now. A nonzero count
--          with a running worker and every table ready usually
--          means an error that was already fixed. Read the
--          count together with the worker state in section 4
--          and the table state in section 6, and check the
--          server log for the error itself.
--
--          How to act on each section, including building a
--          publication and subscription pair, refreshing a
--          subscription after adding a table, and clearing a
--          stuck slot safely, is in
--          docs/logical-replication.md.
--
-- Requires: PostgreSQL 15 or later (pg_stat_subscription_stats,
--          publication row filters and column lists, and the
--          disable_on_error subscription option). Earlier
--          versions have publications and subscriptions but
--          not all of the views this script reads.
--
-- Tested:  PostgreSQL 16 on Ubuntu 24.04, against a local lab
--          with a publication database and a subscription
--          database on one cluster, including a table with no
--          primary key, a disabled subscription, an apply
--          error from a conflicting primary key on the
--          subscriber, and an orphaned logical slot retaining
--          WAL. See docs/logical-replication.md for the run.

\pset border 2
\pset null '(null)'

-- Configurable threshold. The default applies only when the variable was
-- not passed on the command line (psql -v), so -v always wins.
\if :{?warn_retained_wal_mb}
\else
\set warn_retained_wal_mb 1024
\endif

\echo ''
\echo '=== 1. Instance settings logical replication depends on ==='
\echo '(wal_level must be logical on a publisher; a subscriber-only'
\echo ' instance does not need it unless it also publishes)'
SELECT current_database() AS database,
       current_setting('server_version') AS server_version,
       current_setting('wal_level') AS wal_level,
       current_setting('max_replication_slots')::int AS max_replication_slots,
       current_setting('max_wal_senders')::int AS max_wal_senders,
       current_setting('max_logical_replication_workers')::int
         AS max_logical_replication_workers,
       current_setting('max_sync_workers_per_subscription')::int
         AS max_sync_workers_per_subscription,
       pg_is_in_recovery() AS in_recovery;

\echo ''
\echo '=== 2. Publications in this database ==='
SELECT p.pubname AS publication,
       pg_get_userbyid(p.pubowner) AS owner,
       p.puballtables AS all_tables,
       p.pubinsert AS publishes_insert,
       p.pubupdate AS publishes_update,
       p.pubdelete AS publishes_delete,
       p.pubtruncate AS publishes_truncate,
       p.pubviaroot AS via_partition_root,
       (SELECT count(*) FROM pg_publication_tables pt
        WHERE pt.pubname = p.pubname) AS tables_published
FROM pg_publication p
ORDER BY p.pubname;

\echo ''
\echo '=== 3. Published tables and replica identity risk ==='
\echo '(UPDATE or DELETE published with no usable replica identity'
\echo ' errors on the publisher; FULL works but is expensive)'
SELECT pt.pubname AS publication,
       pt.schemaname AS schema,
       pt.tablename AS table_name,
       CASE c.relreplident
         WHEN 'd' THEN 'default'
         WHEN 'n' THEN 'nothing'
         WHEN 'f' THEN 'full'
         WHEN 'i' THEN 'index'
       END AS replica_identity,
       EXISTS (SELECT 1 FROM pg_index i
               WHERE i.indrelid = c.oid AND i.indisprimary) AS has_primary_key,
       pt.rowfilter IS NOT NULL AS has_row_filter,
       CASE
         WHEN (p.pubupdate OR p.pubdelete)
              AND (c.relreplident = 'n'
                   OR (c.relreplident = 'd'
                       AND NOT EXISTS (SELECT 1 FROM pg_index i
                                       WHERE i.indrelid = c.oid
                                         AND i.indisprimary)))
           THEN 'ACTION: update/delete published, no replica identity'
         WHEN c.relreplident = 'f'
           THEN 'REVIEW: replica identity full'
         ELSE 'OK'
       END AS status
FROM pg_publication_tables pt
JOIN pg_publication p ON p.pubname = pt.pubname
JOIN pg_namespace n ON n.nspname = pt.schemaname
JOIN pg_class c ON c.relnamespace = n.oid AND c.relname = pt.tablename
ORDER BY pt.pubname, pt.schemaname, pt.tablename;

\echo ''
\echo '=== 4. Subscriptions in this database and apply worker state ==='
\echo '(connection string deliberately not shown; it can hold a password)'
SELECT s.subname AS subscription,
       pg_get_userbyid(s.subowner) AS owner,
       s.subenabled AS enabled,
       s.subslotname AS slot_name,
       s.subpublications AS publications,
       s.subsynccommit AS sync_commit,
       s.subdisableonerr AS disable_on_error,
       st.pid AS apply_worker_pid,
       st.received_lsn,
       st.latest_end_lsn,
       st.latest_end_time,
       CASE
         WHEN NOT s.subenabled THEN 'ACTION: subscription disabled'
         WHEN st.pid IS NULL THEN 'ACTION: enabled, no apply worker running'
         ELSE 'OK'
       END AS status
FROM pg_subscription s
LEFT JOIN pg_stat_subscription st
  ON st.subid = s.oid AND st.relid IS NULL
WHERE s.subdbid = (SELECT oid FROM pg_database
                   WHERE datname = current_database())
ORDER BY s.subname;

\echo ''
\echo '=== 5. Cumulative apply and sync errors by subscription ==='
\echo '(counts since stats_reset, not a live state; read with sections 4 and 6)'
SELECT st.subname AS subscription,
       st.apply_error_count,
       st.sync_error_count,
       st.stats_reset,
       CASE WHEN st.apply_error_count > 0 OR st.sync_error_count > 0
            THEN 'REVIEW: errors recorded since stats reset'
            ELSE 'OK' END AS status
FROM pg_stat_subscription_stats st
JOIN pg_subscription s ON s.oid = st.subid
WHERE s.subdbid = (SELECT oid FROM pg_database
                   WHERE datname = current_database())
ORDER BY st.subname;

\echo ''
\echo '=== 6. Table sync state by subscription ==='
\echo '(i initialize, d data copy, f finished copy, s synchronized,'
\echo ' r ready; anything but r means initial sync is not done)'
SELECT s.subname AS subscription,
       sr.srsubstate AS sync_state,
       count(*) AS tables
FROM pg_subscription_rel sr
JOIN pg_subscription s ON s.oid = sr.srsubid
WHERE s.subdbid = (SELECT oid FROM pg_database
                   WHERE datname = current_database())
GROUP BY s.subname, sr.srsubstate
ORDER BY s.subname, sr.srsubstate;

\echo ''
\echo '--- Tables not ready (empty is good) ---'
SELECT s.subname AS subscription,
       n.nspname AS schema,
       c.relname AS table_name,
       sr.srsubstate AS sync_state,
       sr.srsublsn AS sync_lsn
FROM pg_subscription_rel sr
JOIN pg_subscription s ON s.oid = sr.srsubid
JOIN pg_class c ON c.oid = sr.srrelid
JOIN pg_namespace n ON n.oid = c.relnamespace
WHERE s.subdbid = (SELECT oid FROM pg_database
                   WHERE datname = current_database())
  AND sr.srsubstate <> 'r'
ORDER BY s.subname, n.nspname, c.relname;

\echo ''
\echo '=== 7. Logical replication slots, cluster-wide, and retained WAL ==='
\echo '(an inactive slot keeps every WAL segment from restart_lsn;'
\echo ' that is how a forgotten subscription fills a disk)'
SELECT slot_name,
       database,
       plugin,
       active,
       active_pid,
       wal_status,
       restart_lsn,
       confirmed_flush_lsn,
       pg_size_pretty(
         pg_wal_lsn_diff(pg_current_wal_lsn(), restart_lsn)::bigint)
         AS retained_wal,
       pg_size_pretty(safe_wal_size) AS safe_wal_size,
       CASE
         WHEN wal_status = 'lost'
           THEN 'ACTION: slot lost, consumer must be rebuilt'
         WHEN NOT active
              AND pg_wal_lsn_diff(pg_current_wal_lsn(), restart_lsn)
                    > (:warn_retained_wal_mb * 1048576)
           THEN 'ACTION: inactive slot retaining WAL over threshold'
         WHEN NOT active
           THEN 'REVIEW: inactive slot'
         ELSE 'OK'
       END AS status
FROM pg_replication_slots
WHERE slot_type = 'logical'
ORDER BY slot_name;

\echo ''
\echo '=== 8. Summary ==='
WITH counts AS (
  SELECT
    (SELECT count(*) FROM pg_publication) AS publications,
    (SELECT count(*) FROM pg_subscription
     WHERE subdbid = (SELECT oid FROM pg_database
                      WHERE datname = current_database()))
      AS subscriptions,
    (SELECT count(*) FROM pg_replication_slots
     WHERE slot_type = 'logical') AS logical_slots,
    (SELECT count(*) FROM pg_subscription s
     WHERE s.subdbid = (SELECT oid FROM pg_database
                        WHERE datname = current_database())
       AND NOT s.subenabled) AS disabled_subscriptions,
    (SELECT count(*) FROM pg_subscription s
     LEFT JOIN pg_stat_subscription st
       ON st.subid = s.oid AND st.relid IS NULL
     WHERE s.subdbid = (SELECT oid FROM pg_database
                        WHERE datname = current_database())
       AND s.subenabled AND st.pid IS NULL)
      AS enabled_without_worker,
    (SELECT count(*) FROM pg_subscription_rel sr
     JOIN pg_subscription s ON s.oid = sr.srsubid
     WHERE s.subdbid = (SELECT oid FROM pg_database
                        WHERE datname = current_database())
       AND sr.srsubstate <> 'r') AS tables_not_ready,
    (SELECT count(*)
     FROM pg_publication_tables pt
     JOIN pg_publication p ON p.pubname = pt.pubname
     JOIN pg_namespace n ON n.nspname = pt.schemaname
     JOIN pg_class c ON c.relnamespace = n.oid
                    AND c.relname = pt.tablename
     WHERE (p.pubupdate OR p.pubdelete)
       AND (c.relreplident = 'n'
            OR (c.relreplident = 'd'
                AND NOT EXISTS (SELECT 1 FROM pg_index i
                                WHERE i.indrelid = c.oid
                                  AND i.indisprimary))))
      AS replica_identity_risks,
    (SELECT count(*) FROM pg_replication_slots
     WHERE slot_type = 'logical'
       AND (wal_status = 'lost'
            OR (NOT active
                AND pg_wal_lsn_diff(pg_current_wal_lsn(), restart_lsn)
                      > (:warn_retained_wal_mb * 1048576))))
      AS slot_actions,
    (SELECT count(*) FROM pg_stat_subscription_stats st
     JOIN pg_subscription s ON s.oid = st.subid
     WHERE s.subdbid = (SELECT oid FROM pg_database
                        WHERE datname = current_database())
       AND (st.apply_error_count > 0 OR st.sync_error_count > 0))
      AS subscriptions_with_errors,
    (SELECT count(*) FROM pg_replication_slots
     WHERE slot_type = 'logical' AND NOT active)
      AS inactive_slots,
    (SELECT count(*)
     FROM pg_publication_tables pt
     JOIN pg_namespace n ON n.nspname = pt.schemaname
     JOIN pg_class c ON c.relnamespace = n.oid
                    AND c.relname = pt.tablename
     WHERE c.relreplident = 'f') AS replica_identity_full,
    (SELECT count(*) FROM pg_publication p
     WHERE NOT EXISTS (SELECT 1 FROM pg_publication_tables pt
                       WHERE pt.pubname = p.pubname))
      AS empty_publications
)
SELECT publications,
       subscriptions,
       logical_slots,
       disabled_subscriptions,
       enabled_without_worker,
       tables_not_ready,
       replica_identity_risks,
       slot_actions,
       subscriptions_with_errors,
       CASE
         WHEN publications = 0 AND subscriptions = 0
              AND logical_slots = 0
           THEN 'NOT CONFIGURED: no publications, subscriptions, or logical slots'
         WHEN disabled_subscriptions > 0
              OR enabled_without_worker > 0
              OR tables_not_ready > 0
              OR replica_identity_risks > 0
              OR slot_actions > 0
           THEN 'ACTION: see sections flagged ACTION above'
         WHEN subscriptions_with_errors > 0
              OR inactive_slots > 0
              OR replica_identity_full > 0
              OR empty_publications > 0
           THEN 'REVIEW: see sections flagged REVIEW above'
         ELSE 'OK'
       END AS verdict
FROM counts;
