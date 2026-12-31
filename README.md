# PostgreSQL DBA Toolkit

Operational scripts for PostgreSQL database administration: instance health
checks, blocking-session diagnosis, and the runbooks that go with them. Built
the way on-call work actually happens: check what is wrong, find the sessions
responsible, fix it safely, verify the fix.

## Who it is for

DBAs who administer PostgreSQL and want a small set of dependable diagnostic
scripts with honest documentation. Every script here was executed against a real
PostgreSQL instance during development, not just reviewed.

## Layout

```
postgresql-dba-toolkit/
├── sql/    -- psql diagnostic scripts (health check, blocking sessions, replication status, logical replication health, vacuum and bloat, connection and logging, pg_stat_statements analysis, index health, RDS readiness) and the query tuning lab setup
├── bash/   -- runner and backup scripts with logging and exit codes
├── docs/   -- script conventions, runbooks, the backup and recovery lab, replication setup, the logical replication guide, the vacuum and bloat guide, the connection and logging guide, the EXPLAIN ANALYZE tuning guide, the pg_stat_statements guide, the index health guide, and the AWS RDS PostgreSQL notes
└── logs/   -- timestamped output from each run (gitignored)
```

## Scripts

| Script | What it does |
|---|---|
| `sql/db_health_check.sql` | Instance overview: version and uptime, connection utilization vs `max_connections`, database sizes, long-running transactions, replication state, autovacuum activity |
| `sql/blocking_sessions.sql` | Current blocking chains: blocked and blocking sessions, wait events, lock detail |
| `bash/run_sql_check.sh` | Runs any SQL script with a connectivity probe, timestamped logging, and stable exit codes |
| `bash/backup_database.sh` | Verified logical backup of one database: `pg_dump` with connectivity probe, then reads the archive back with `pg_restore --list` before calling it done |
| `sql/replication_status.sql` | Streaming replication health: connected standbys with send, write, flush, and replay lag on a primary; WAL receiver state on a replica; replication slots and retained WAL, with a configurable lag threshold |
| `sql/vacuum_bloat_check.sql` | Vacuum health and bloat review: autovacuum settings, vacuums running now, tables by dead tuple load with a configurable flag threshold, never-vacuumed tables, transaction ID wraparound risk, transactions holding back the vacuum horizon, and large unused indexes |
| `sql/connection_and_logging_check.sql` | Connection management and logging review: utilization against `max_connections`, connections by database, user, application, state, and backend type, idle-in-transaction and long idle sessions, long-running active queries, per-database connection limits, and the connection and logging settings in effect |
| `sql/query_tuning_lab_setup.sql` | Builds the lab data for the query tuning guide: two fictional tables with only primary keys indexed, so the guide's queries run slowly first and fast after the indexes it adds |
| `sql/pg_stat_statements_analysis.sql` | Workload-wide query performance review: whether pg_stat_statements is preloaded and created here, settings and statistics window, workload summary, and rankings by total time, mean time, calls, block I/O, and temporary-file spill, with clean setup guidance when the extension is missing |
| `sql/index_health_check.sql` | Index health review: statistics window, invalid or not-ready indexes from failed concurrent builds, indexes with no recorded scans, redundant exact-duplicate and left-prefix indexes, foreign keys with no supporting index, and largest indexes with their use |
| `sql/logical_replication_health_check.sql` | Logical replication review for the current database: settings, publications with a replica identity risk flag per published table, subscriptions and whether their apply workers are running, cumulative apply and sync error counts, per-table initial sync state, and logical slots with retained WAL, with a summary verdict. The subscription connection string is never printed |
| `sql/rds_readiness_check.sql` | Readiness check for migrating a database to Amazon RDS for PostgreSQL: superuser and replication roles, unsupported or preload-dependent extensions, tables without a primary key, unlogged tables, large objects, foreign data wrappers, logical replication objects, RDS settings, and large tables, with a READY / REVIEW NEEDED / NOT READY verdict |

Health check with defaults:

```
psql -h db.example.local -U dba -d postgres -f sql/db_health_check.sql
```

Tune the thresholds without editing the script:

```
psql -h db.example.local -U dba -d postgres -v warn_conn_pct=90 -v long_txn_min=10 -f sql/db_health_check.sql
```

Blocking sessions blocked longer than 60 seconds, through the runner:

```
bash/run_sql_check.sh -f sql/blocking_sessions.sql -h db.example.local -U dba -d appdb -v min_wait_secs=60
```

When a blocking chain shows up, work it with `docs/blocking-session-runbook.md`
before terminating anything.

Backup of one database, with the archive read back and verified before the
script reports success:

```
bash/backup_database.sh -d appdb -o ./backups
```

`docs/backup-recovery-lab.md` walks through the full backup picture:
logical backups and selective restore, `pg_basebackup`, WAL archiving, and
the point-in-time recovery sequence, with a restore-and-compare
verification at the end of each part.

Replication status on either side of a pair, flagging replay lag over 16 MB:

```
psql -h db.example.local -U dba -d postgres -v max_replay_lag_mb=16 -f sql/replication_status.sql
```

`docs/replication-setup.md` covers building a standby with
`pg_basebackup`, monitoring it with this script, synchronous replication
tradeoffs, promotion steps, and troubleshooting for lag and disconnected
standbys.

Vacuum and bloat review, flagging tables over 20 percent dead tuples
with at least 1,000 dead rows:

```
psql -h db.example.local -U dba -d appdb -f sql/vacuum_bloat_check.sql
```

`docs/vacuum-bloat-guide.md` explains why dead tuples accumulate, how
to read each section of the output, when a plain VACUUM is enough, and
when shrinking a table or rebuilding an index is a planned maintenance
action instead.

Connection and logging review, flagging idle-in-transaction sessions
older than 10 minutes and idle sessions older than 60 minutes:

```
psql -h db.example.local -U dba -d appdb -f sql/connection_and_logging_check.sql
```

`docs/connection-and-logging.md` explains how to read each section,
what the connection and logging settings mean, when a pooler is the
answer instead of a larger `max_connections`, and what to check when a
logging change seems to have no effect.

Build the query tuning lab data (100,000 orders, 300,000 line items,
fictional and reproducible):

```
psql -h db.example.local -U dba -d labdb -f sql/query_tuning_lab_setup.sql
```

`docs/explain-analyze-tuning.md` walks through two slow queries with
their real before and after plans: a recent-orders query fixed by one
composite index, and a customer line-item join fixed by indexing the
foreign key, plus the trap of a function on an indexed column that
makes the planner ignore the index.

Workload-wide query rankings from pg_stat_statements, to choose which
query to tune first:

```
psql -h db.example.local -U dba -d appdb -f sql/pg_stat_statements_analysis.sql
```

`docs/pg-stat-statements.md` explains the two setup steps (preload
library plus restart, then create the extension per database), how to
read the total-time, mean-time, and calls rankings, and the lab run
behind them.

Index health review, listing unused indexes of any size:

```
psql -h db.example.local -U dba -d appdb -v min_unused_index_mb=0 \
  -f sql/index_health_check.sql
```

`docs/index-health.md` explains how to read the statistics window
before believing an unused finding, why an invalid index from a
failed concurrent build still costs writes, how to choose between
a redundant pair, why foreign keys need an index PostgreSQL does
not create for you, and the lab run behind the script.

Logical replication review, run in the publisher or subscriber
database, flagging an inactive slot once it retains over 256 MB
of WAL:

```
psql -h db.example.local -U dba -d appdb -v warn_retained_wal_mb=256 \
  -f sql/logical_replication_health_check.sql
```

`docs/logical-replication.md` explains when logical replication is
the right tool instead of streaming, how to build a publication
and subscription pair, why replica identity has to be decided
before the first update, how to add a table and refresh, what an
apply error retry loop looks like, and how an inactive slot fills
a disk, with the full lab run behind the script.

RDS readiness check for a database being considered for migration:

```
psql -h db.example.local -U dba -d appdb -f sql/rds_readiness_check.sql
```

`docs/aws-rds-postgresql.md` explains what changes when PostgreSQL
becomes managed: parameter groups, the `rds_superuser` role, the
supported extension list, automated backups and point-in-time
recovery, Multi-AZ instance versus Multi-AZ DB cluster versus read
replicas, storage, monitoring, security, upgrades and Blue/Green
deployments, and the migration methods in order of preference, with
the full lab run of the readiness check behind it.

## Assumptions

- PostgreSQL 10 or later for most scripts. `pg_blocking_pids()` and the
  statistics views used here exist in every supported version, and the
  conditional `\set` defaults need psql 10 or later. The logical
  replication health check needs PostgreSQL 15 or later, for
  `pg_stat_subscription_stats` and publication row filters.
- Run as a user that can read `pg_stat_activity`, `pg_locks`, and
  `pg_stat_replication`. A superuser works; a dedicated monitoring role with
  `pg_monitor` granted is the better production answer.
- Connection details come from libpq environment variables (`PGHOST`,
  `PGPORT`, `PGUSER`, `PGDATABASE`) or command-line flags. No credentials in
  scripts, logs, or the repository.
- Hostnames and values in examples are fictional.

## Testing

The SQL scripts were executed against PostgreSQL 16 on Ubuntu 24.04, including
a manufactured blocking scenario (one session holding a row lock while a second
session waited on it) to verify `blocking_sessions.sql` reports the chain
correctly. The bash runner was tested for its success path, a bad hostname
(exit 2), and a failing SQL script (exit 3).

The backup workflow was tested end to end on the same PostgreSQL 16
instance: a 10,000 row test table was dumped with `backup_database.sh`
(exit 0, archive listing verified), restored into a second database, and
confirmed identical by row count and value aggregates. A `pg_basebackup`
base backup with WAL streaming also completed. The point-in-time
recovery replay was executed end to end on December 2, 2026: WAL
archiving on, base backup over a 10,000 row table, 100 rows written after
the backup, a named restore point created, 100 more rows written, the
table dropped, and the cluster recovered to the restore point from the
base backup plus archived WAL. The recovered table held exactly the
10,100 pre-target rows (sum 2,600,949.00) with zero post-target rows,
and the cluster promoted to timeline 2. A fresh base backup was taken
of the recovered cluster before the lab was torn down.

The replication check was tested end to end on the same PostgreSQL 16
instance with a local standby built by `pg_basebackup`: the standalone
path reported no standbys correctly, the streaming pair showed zero lag
on both sides with a 200 row table matching exactly, and a paused-replay
test pushed replay lag to 31 kB and tripped the WARNING flag at a zero
threshold before both sides matched again at 400 rows after replay
resumed.

The vacuum and bloat check was tested on the same PostgreSQL 16
instance with a lab table carrying 2,000 dead tuples against 3,000
live rows (40 percent dead): it flagged the table VACUUM RECOMMENDED
at the default thresholds, reported OK with a 90 percent threshold
override, listed the never-scanned index with a zero size threshold
override, showed a held transaction in the vacuum horizon section,
and reported zero dead tuples and a smaller table (472 kB to 384 kB)
after a manual VACUUM.

The connection and logging check was tested on the same PostgreSQL 16
instance with manufactured sessions: one idle, one idle in transaction,
and one active session running `pg_sleep(240)`. With all thresholds set
to zero it reported 9 backends against `max_connections` 100 (9.0
percent, WARNING at a zero threshold), flagged the idle-in-transaction
session WARNING and the idle session as idle over threshold, and listed
the sleeping session with wait event type Timeout and wait event
PgSleep. The same sessions at the default thresholds, 37 seconds old,
reported OK. The logging section was verified to reflect a real change:
after `ALTER DATABASE labdb SET log_min_duration_statement = 500` it
showed 500 for that database while the others kept the -1 default.

The query tuning lab was tested on the same PostgreSQL 16 instance
with 100,000 orders and 300,000 line items: the recent shipped orders
query fell from 8.6 ms to 0.11 ms after one composite index (878
buffer hits to 23, sequential scan and sort replaced by an index
scan), and the customer line-item join fell from 42.6 ms to 6.8 ms
after indexing the foreign key, with a follow-up customer index
taking it to 0.27 ms. A query filtering on `lower(status)` ignored
the index and ran a sequential scan at 12.4 ms, which the guide
documents as a trap rather than a tuning win. Each query was run
twice with matching results.

The RDS readiness check was tested on the same PostgreSQL 16
instance with a lab database built with one of each finding: a
superuser role and a replication role, the `plpython3u` extension,
`pg_stat_statements`, a `postgres_fdw` foreign server, a table
without a primary key, an unlogged table, one large object, and a
publication. The first run reported 2 blockers and 6 warnings with
a NOT READY verdict; after each finding was fixed as the RDS notes
doc recommends, the re-run reported 0 blockers, 0 warnings, and a
READY verdict. The large-table threshold override was verified with
`-v warn_large_table_mb=0`, which flagged all 3 lab tables. The
`mysql_fdw` BLOCKER branch was logic-reviewed, not executed, because
the `mysql_fdw` package is not installable in this lab; the foreign
server section itself was exercised with a `postgres_fdw` server.

The pg_stat_statements analysis was tested on the same PostgreSQL 16
instance in both states. With the extension not yet created it
reported the missing preload and extension, printed the setup steps,
and exited 0. After enabling the library, restarting, creating the
extension, and resetting the counters, a manufactured workload ran
against a 100,000 row table: 200 primary-key point lookups at
0.011 ms mean, 20 sequential-scan status counts at 14.686 ms, 10
full-table aggregations at 31.387 ms, and 3 sorts forced to spill
with `work_mem` at 64 kB at 135.376 ms. The total-time ranking put
the 3 spilling sorts first at 39.3 percent of execution time, the
mean-time ranking excluded them at the default minimum of 5 calls
and included them with `-v min_calls=1`, and the spill section
listed exactly that one query at 27,608 temporary blocks written
(216 MB). A plain login role saw masked query text until granted
`pg_monitor`. Testing caught one defect before commit: `round()` on
a double precision percentage needed a cast to numeric.

The index health check was tested on the same PostgreSQL 16
instance with a lab database built with one of each finding:
20,000 customers, 100,000 orders, and 200,000 line items, with an
unused index, an exact duplicate, a left-prefix redundant index, a
unique index left invalid by a failed `CREATE UNIQUE INDEX
CONCURRENTLY`, and a foreign key with no supporting index, plus
primary key, unique, partial, and expression indexes that must not
be flagged. The first run reported 1 invalid index, 4 unused
indexes totaling 4,632 kB at a zero size threshold (1 at the
default 1 MB threshold), 3 redundant rows, and 1 of 2 foreign keys
without an index, with an ACTION verdict. The planner had scanned
the duplicate and left the original index at zero scans. After
each finding was fixed as the guide recommends, the re-run
reported zero in every category and an OK verdict. Testing caught
three defects before commit: TOAST indexes counted in the
inventory, and two cast errors on the foreign key column list.

The logical replication health check was tested on the same
PostgreSQL 16 instance with a publication database and a
subscription database on one cluster. Initial sync copied 1,000
orders and 100 events exactly, and the publisher run flagged the
events table, which has no primary key, for replica identity
risk; an update to that table then errored on the publisher
exactly as flagged, while inserts replicated. Change replication
was verified with 100 inserts, 10 updates, and 10 deletes
arriving exactly. A disabled subscription was flagged ACTION
while 50 orders waited on the publisher, then caught up on
re-enable. A conflicting local row on the subscriber produced
apply errors and a worker caught between restarts, and deleting
the local row let replication recover. An orphaned logical slot
retained 11 MB of WAL and flagged REVIEW at the default
threshold and ACTION at a zero threshold. Two 200,000 row tables
were added to the publication and refreshed into the
subscription, with the check catching one table in data-copy
state during its initial sync. After cleanup both sides
reported OK, and a database with no logical replication
reported NOT CONFIGURED. Testing caught two defects before
commit: subscription error statistics leaking across databases,
and replica identity full not counted in the summary verdict.

## Safety notes

- Everything in `sql/` is read-only except `query_tuning_lab_setup.sql`,
  which builds lab tables and loads fictional data into the database
  you point it at, and drops those tables first if they exist. The
  diagnostic scripts query statistics and catalog views; they change
  nothing. The backup script writes backup files to a directory you
  choose, and nothing else.
- Terminating sessions is a deliberate manual action covered by the runbook,
  never something these scripts do on their own.
- Never commit credentials, hostnames, or environment-specific details
  alongside these scripts.

## What this demonstrates

PostgreSQL-native operational diagnostics: `pg_stat_activity` and `pg_locks`
for session and lock analysis, `pg_stat_replication` and
`pg_stat_wal_receiver` for standby lag on both sides of a pair, replication
slot and retained WAL awareness, autovacuum awareness, connection
utilization and idle-in-transaction diagnosis with the logging settings
that explain them, workload-wide query ranking with
`pg_stat_statements` to choose what to tune first, index lifecycle
judgment (unused, redundant, invalid, and missing foreign key
indexes, with the statistics window read before any drop), logical
replication operations (publications, subscriptions, replica
identity, apply errors, initial sync state, and slot retained WAL), `EXPLAIN ANALYZE`
plan reading with before and after evidence for index tuning, and the judgment to
cancel before terminating. It also covers backup and recovery properly:
verified logical dumps, `pg_basebackup` physical backups, WAL archiving,
and point-in-time recovery to a named restore point with the recovered
state checked row by row. It also covers the managed-database side:
what RDS for PostgreSQL takes away, what the parameter group and the
`rds_superuser` role replace, and how to measure a database for
migration readiness before promising a date. The same disciplines as the Oracle toolkit,
implemented the PostgreSQL way.

## Background

Independent portfolio project. Scripts were developed and tested in a local
lab environment with fictional data, not taken from any production system or
employer.
