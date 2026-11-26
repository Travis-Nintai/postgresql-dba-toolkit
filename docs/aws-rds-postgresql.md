# PostgreSQL on Amazon RDS

Moving a self-managed PostgreSQL database to Amazon RDS for PostgreSQL
changes who does which job. AWS takes the operating system, the
binaries, the backups, and the failover. Schema design, indexes, query
performance, vacuum health, connection management, and upgrade timing
stay with the DBA. This document covers what actually changes in the
DBA's week, and `sql/rds_readiness_check.sql` is the script that
measures a database against those changes before the move.

## What RDS takes away

The instance runs community PostgreSQL on an EC2 host you never see.
There is no shell access, no file system access, and no way to edit
`postgresql.conf` or `pg_hba.conf` directly. Network access is
controlled by security groups, and server settings are controlled by
parameter groups. Logs are reached through the console, the API, or
CloudWatch, not by reading files.

The practical consequences, in the order they usually bite:

- No true superuser. The master user holds `rds_superuser`, not
  `SUPERUSER`. Anything that needs to reach the operating system is
  off the table: server-side `COPY ... FROM PROGRAM`, reading files
  from the data directory, `ALTER SYSTEM`, installing custom C code.
- No physical replication out. You cannot attach your own streaming
  replica to an RDS instance or take a `pg_basebackup` of one.
  Leaving the service means `pg_dump` or logical replication.
- Extensions come from a fixed list per engine version. Anything
  outside it does not install, and anything needing a server library
  is enabled through the parameter group first.
- `pg_basebackup`, WAL archiving to your own storage, and manual
  checkpoint tuning are AWS's job now, done their way. Your backup
  and recovery work becomes retention, snapshot, and restore testing
  instead of running the backup commands yourself.

None of this is a reason to avoid RDS. It is the list to check before
promising a migration date.

## Parameter groups

A DB parameter group is the `postgresql.conf` of a managed database:
a named set of server settings that AWS applies to every attached
instance. Every instance is attached to exactly one DB parameter
group, and every group belongs to a family matching the major
version, such as `postgres16`.

The default group for a family is read-only. The first change always
starts with creating a custom group from the same family and
attaching it, and attaching a new group leaves the instance in
`pending-reboot` until it restarts, so plan the first switch for a
maintenance window.

Each parameter has an apply type. Dynamic parameters take effect
within seconds of saving. Static parameters, such as
`shared_preload_libraries`, only take effect after the instance
reboots, and the console shows the instance as `pending-reboot` in
the meantime.

Several values are formulas rather than numbers. `max_connections`
defaults to `LEAST({DBInstanceClassMemory/9531392},5000)`, so the same
group gives a different connection limit on each instance class, and
changing the instance class changes these settings too. `shared_buffers`
defaults to `{DBInstanceClassMemory/10922}`, about 25 percent of
instance memory. A connection is still a full OS process on RDS, so
raising `max_connections` on a small instance trades a connection
error for an out-of-memory crash under load. Size the pool in the
application first; use RDS Proxy when many short-lived processes,
such as Lambda functions, share one database.

Parameters worth knowing by name:

- `rds.force_ssl`: RDS for PostgreSQL 15 and later sets this to 1 in
  the default parameter group, so unencrypted connections are refused.
- `rds.logical_replication`: set to 1 to raise `wal_level` to
  `logical`. DMS change data capture and native logical replication
  both need it.
- `rds.allowed_extensions`: list the only extensions that may be
  installed on the instance. Useful when the application team should
  not be able to add extensions on their own.
- `shared_preload_libraries`: the default group typically loads only
  `pg_stat_statements`. Add `pg_cron` here for scheduling, or
  `auto_explain` for plan logging, then reboot before creating the
  extension.

## Roles and permissions

The `postgres` user created with the instance is the most highly
privileged database user on it, and it is not a superuser. Its
definition is effectively `CREATE ROLE postgres WITH LOGIN NOSUPERUSER
CREATEDB CREATEROLE`, with the `rds_superuser` role granted to it.
That role can create roles and databases, install most extensions,
and terminate other sessions with `pg_terminate_backend`. It cannot
do the things that would let it reach the operating system, alter
the `postgres` user itself, or modify the predefined roles.

Two other predefined roles matter in migration planning:

- `rds_replication`: grant this to a user that needs replication
  privilege for logical replication or DMS. A self-managed role with
  the `REPLICATION` attribute has no equivalent on RDS until this
  grant replaces it.
- `rds_password`: manages password policy for database users. The
  `rds_superuser` role holds it by default and can grant it.

For extension installation, RDS for PostgreSQL 13 and later lets a
role with `CREATE` on the database install any trusted extension.
Untrusted extensions still need `rds_superuser`, and on version 12
and earlier every extension install needs it.

## Extensions

RDS supports a fixed set of extensions per engine version. Check the
list for your exact version with `SHOW rds.extensions;` on the
instance, or in the RDS extension version tables for the major
version. Extensions are per database: enabling `pg_trgm` in one
database does nothing for another on the same instance.

Commonly used extensions that are supported include `pg_stat_statements`,
`PostGIS`, `pg_cron`, `pg_partman`, `pg_repack`, `pgvector`,
`pgaudit`, `pglogical`, `postgres_fdw`, `oracle_fdw`, `tds_fdw`,
`pgcrypto`, `pg_trgm`, `hstore`, and `citext`. Trusted Language
Extensions are available through the `pg_tle` extension.

Not supported, and the reason migrations stall on them: the
untrusted procedural languages `plpython3u`, `plpythonu`, and
`plperlu`, and `plv8`. The trusted variants `plperl` and `pltcl` are
supported. Anything that is a custom C extension outside the list
cannot be installed at all, which is usually the point where the
answer becomes EC2 instead of RDS.

## Backups, snapshots, and point-in-time recovery

Automated backups are a daily storage snapshot plus transaction logs
uploaded every five minutes. Retention is 0 to 35 days: 7 days when
the instance is created in the console, 1 day via the API or CLI.
Setting retention to 0 turns automated backups off, and switching
between 0 and a non-zero value causes an outage. A Multi-AZ DB
cluster requires retention of at least 1 day.

Point-in-time recovery restores to any second inside the retention
window, and every restore creates a new instance. There is no
in-place restore of an RDS instance. Manual snapshots persist until
deleted, can be copied across regions and accounts, and are the right
tool for the snapshot taken before a major upgrade or a big
migration.

Two operational notes: if the instance runs out of storage it goes
to a `storage-full` state and backups stop, so storage alarms are
part of the backup plan; and a restore test is a restore to a new
instance followed by a few verification queries, which is cheap
enough to schedule regularly.

## High availability

RDS offers three shapes, and they are not interchangeable. Multi-AZ
is for staying up. Read replicas are for spreading reads.

| | Multi-AZ DB instance | Multi-AZ DB cluster | Read replica |
|---|---|---|---|
| Layout | Primary plus one standby in another Availability Zone | Writer plus two readable standbys in three Availability Zones | Separate instance, up to 15 per source |
| Replication | Synchronous, at the storage level | Semisynchronous: a commit waits for at least one reader to acknowledge | Asynchronous, engine-native replication |
| Serves reads | No | Yes, through a reader endpoint | Yes, read-only |
| Failover | Automatic, typically 60 to 120 seconds | Automatic, typically under 35 seconds | Manual promotion |
| Engines | Any | PostgreSQL and MySQL, on "d" instance classes | Any |

The Multi-AZ DB instance keeps a synchronous standby that takes over
on failure but serves no traffic. The Multi-AZ DB cluster is the
newer shape: a writer and two readable standbys, with faster failover
because the standby that is furthest along is promoted. Failover
time there depends on replica lag, and against growing lag there is
flow control: a delay at the end of a transaction on the writer,
governed by `flow_control.target_standby_apply_lag` with a default
threshold of 2 minutes.

A read replica is not high availability. It is a separate instance
for read scaling, promoted manually if the source fails, and it can
live in the same Availability Zone, another one, or another Region.

## Storage

Storage is EBS under the hood. General Purpose SSD (`gp3`) is the
default, with a baseline of 3,000 IOPS and 125 MiB/s, provisionable
up to 64,000 IOPS and 4,000 MiB/s. Provisioned IOPS SSD (`io1` and
`io2`) goes up to 256,000 IOPS for workloads that need it. Maximum
allocated storage is 64 TiB for RDS for PostgreSQL.

Storage autoscaling increases allocated storage when free space is
at most 10 percent for at least 5 minutes. The increment is the
largest of 10 GiB, 10 percent, and a 7-hour growth forecast, with no
more than 4 modifications in 24 hours. Storage cannot be reduced,
so an oversized volume is a permanent cost until the instance is
rebuilt.

## Monitoring and logging

CloudWatch carries the instance metrics: `DatabaseConnections`,
`FreeStorageSpace`, read and write latency and throughput, CPU, and
replica lag. Performance Insights adds session-level wait analysis,
and Enhanced Monitoring adds OS-level metrics on a 1 to 60 second
interval. PostgreSQL logs, including slow query logging through
`log_min_duration_statement` in the parameter group, can be exported
to CloudWatch Logs.

`pg_stat_statements` is the practical query tuning source on RDS,
loaded by default in `shared_preload_libraries`. The tuning workflow
is the same as on a self-managed instance: find the slow queries,
read their plans, fix the indexing. The connection and logging check
in this repo (`sql/connection_and_logging_check.sql`) still applies
on RDS, with the parameter group as the place settings change.

## Security

An RDS instance normally sits in private subnets with a security
group allowing TCP 5432 from the security groups of the application
hosts. A connection timeout, as opposed to an authentication error,
almost always means the network path is closed, so check the security
group first.

Authentication options: the master password, optionally managed by
RDS in Secrets Manager with automatic rotation; IAM database
authentication, where a token is generated per connection and is
valid for 15 minutes; and Kerberos. Data is encrypted at rest with
KMS, and `rds.force_ssl` enforces TLS in transit on PostgreSQL 15
and later by default.

## Upgrades and Blue/Green deployments

Minor version upgrades are automatic during the maintenance window
when auto minor version upgrade is enabled. Major version upgrades
are never automatic. Under the hood a major upgrade is `pg_upgrade`,
read replicas are upgraded with the primary, most extensions must be
upgraded separately, and `ANALYZE` should run afterward. Take a
manual snapshot before a major upgrade: it is the rollback.

A major version past the end of standard support is enrolled in RDS
Extended Support, which is billed, for up to 3 years. After that RDS
upgrades the major version itself.

Blue/Green deployments are the safer path for major upgrades and
other risky changes. Blue is the current production instance. Green
is a copy of the topology that RDS keeps in sync with blue, where
the version, parameter group, or instance class changes. A
switchover promotes green and hands it blue's names and endpoints,
so no application change is needed. For PostgreSQL, blue to green
replication is physical for a minor upgrade or no upgrade, and
logical for a major upgrade. The logical path does not carry DDL or
large objects from blue to green, which is one more reason the
readiness check flags both.

## Migration methods, in order of preference

1. AWS Database Migration Service, full load then change data
   capture. The standard path for a live migration with a cutover
   window. Needs `rds.logical_replication` set to 1 on the target,
   which raises `wal_level` to logical, and every table that will
   take UPDATE or DELETE during capture needs a primary key.
2. `pg_dump` and `pg_restore`. The simple path for a database that
   can take downtime. Use the directory format with parallel jobs
   for large databases. Carries large objects, schema, and data,
   and needs no special target configuration.
3. Native logical replication or `pglogical`. Useful when the source
   stays self-managed and the target needs to follow it for a
   period, or when DMS is not available. Same primary key and
   `rds.logical_replication` requirements as DMS, and the same
   limits on large objects and DDL.
4. AWS Schema Conversion Tool for assessment. It reports what in
   the schema will not convert cleanly, which is worth running
   before committing to a method rather than after.

What does not move, by any of these methods: a physical replica or
`pg_basebackup` of the source, unlogged table contents, objects
owned by a superuser role, unsupported extensions, and `mysql_fdw`
foreign servers.

## The readiness check

`sql/rds_readiness_check.sql` runs against a self-managed database
and reports what needs attention before the move. It is read-only
and covers one database at a time for the database-level findings;
roles are instance-wide, so run it once per database you plan to
migrate.

```
psql -h db.example.local -U dba -d appdb -f sql/rds_readiness_check.sql
```

Flag large tables for load planning without editing the script:

```
psql -h db.example.local -U dba -d appdb -v warn_large_table_mb=100 -f sql/rds_readiness_check.sql
```

How to read the verdict: `NOT READY` means at least one blocker
exists and the migration should not be scheduled until each one is
resolved. `REVIEW NEEDED` means no blockers, but at least one
warning deserves a decision. `READY` means this check found nothing,
which is not a guarantee: it cannot see application code, connection
strings, or the parts of the schema that only show up under load.

Fixing each finding, in the order the check reports them:

- Superuser role: decide who owns what that role owns. On RDS the
  master user holds `rds_superuser`, and application roles should
  hold only the privileges they need. Drop or reassign the role
  after the objects it owns move to their new owner.
- Replication role: grant `rds_replication` to the migration or
  replication user on the target instead of relying on the
  `REPLICATION` attribute.
- Unsupported extension: find the replacement before migration day.
  An untrusted language usually means rewriting the function in
  `plpgsql` or moving that logic into the application.
- Extension needing `shared_preload_libraries`: add it to the
  custom parameter group and reboot the target before creating the
  extension. `pg_stat_statements` is already loaded by default.
- Table without a primary key: add one. Logical replication and DMS
  change data capture cannot replicate UPDATE or DELETE without it.
- Unlogged table: convert it with `ALTER TABLE ... SET LOGGED`, and
  accept that its contents will not survive a failover until then.
- Large objects: choose the method that carries them. `pg_dump`
  does. DMS needs full LOB mode, with its size and performance
  limits. A Blue/Green deployment using logical replication does
  not carry them at all.
- Foreign server: confirm the wrapper is supported for the target
  version. `mysql_fdw` is not supported on RDS and needs a
  replacement, usually an ETL job or a `postgres_fdw` server if the
  remote side can be reached that way.
- Publication or subscription: set `rds.logical_replication` to 1
  in the target parameter group, and keep the publisher reachable
  for as long as the subscription runs.
- Large tables: pick the load method per table. A small table can go
  through `pg_dump`. A large one may need DMS full load, parallel
  `pg_restore` jobs, or a partitioned load. The size flag is planning
  information and does not change the verdict.

## Lab results

Tested on PostgreSQL 16.15, Ubuntu 24.04. The lab database was
built with one of each finding: 2,000 rows in `lab_orders`, a table
without a primary key, an unlogged table, one large object, a
superuser role and a replication role, the `plpython3u` extension,
`pg_stat_statements`, a `postgres_fdw` foreign server, and a
publication on `lab_orders`.

First run, 2 blockers and 6 warnings, verdict `NOT READY`:

- Blockers: the `lab_super` role holding `SUPERUSER`, and
  `plpython3u` installed.
- Warnings: the `lab_repl` role holding `REPLICATION`, the table
  with no primary key, the unlogged table, the large object,
  `pg_stat_statements` needing `shared_preload_libraries`, and the
  publication.
- The `postgres_fdw` server and `plpgsql` were reported as
  supported on RDS. The settings section reflected the lab
  instance: `wal_level` replica, `max_connections` 100,
  `shared_buffers` 16,384 (8kB pages), `ssl` on.

Each finding was then fixed as this document recommends: both lab
roles dropped, both extensions dropped, a primary key added to the
table, the unlogged table converted with `ALTER TABLE ... SET
LOGGED`, the large object removed, the publication dropped, and the
foreign server and `postgres_fdw` extension dropped. The re-run
reported 0 blockers, 0 warnings, verdict `READY`.

The threshold override was verified with
`-v warn_large_table_mb=0`, which flagged all 3 lab tables in the
size section. One lab note: the table without a primary key showed
an estimated row count of -1 until `ANALYZE` ran, because
`reltuples` is -1 before statistics exist. Run `ANALYZE` first if
the row estimates look stale.

The `mysql_fdw` BLOCKER branch was logic-reviewed, not executed:
the `mysql_fdw` package is not installable in this lab because its
`libmysqlclient` dependency is missing from the local mirror, so no
`mysql_fdw` server could be built here. The foreign server section
itself was exercised with a `postgres_fdw` server.

## Troubleshooting

| Symptom | Likely cause | Where to look |
|---|---|---|
| Connection timeout, never a password error | Security group does not allow TCP 5432 from the client | VPC security groups, subnet routing |
| `FATAL: remaining connection slots are reserved` | `max_connections` exhausted, usually by an oversized pool | `DatabaseConnections` in CloudWatch, then the connection and logging check |
| `CREATE EXTENSION` fails with permission denied | Extension is untrusted and the role lacks `rds_superuser`, or it is outside the supported list | `SHOW rds.extensions;`, `rds.allowed_extensions` |
| `CREATE EXTENSION pg_cron` fails after install | `pg_cron` is not in `shared_preload_libraries` | Custom parameter group, then reboot |
| DMS CDC captures inserts but not updates | Table has no primary key, or `wal_level` is not logical | Add the primary key, set `rds.logical_replication` to 1 |
| Instance in `storage-full`, backups stopped | Storage exhausted | `FreeStorageSpace` alarm, storage autoscaling setting |
| Instance stuck in `pending-reboot` | A static parameter changed, or a parameter group was attached | Reboot in a maintenance window |
| Major upgrade fails on extensions | An extension version is not supported on the target major version | RDS extension version tables for the target version |
| Failover took longer than expected | Large transactions, long recovery, or replica lag on a Multi-AZ DB cluster | Flow control setting, replica lag metrics |

## References

- Common DBA tasks for RDS for PostgreSQL (roles, `rds_superuser`,
  parameter groups): https://docs.aws.amazon.com/AmazonRDS/latest/UserGuide/Appendix.PostgreSQL.CommonDBATasks.html
- Using PostgreSQL extensions with RDS for PostgreSQL:
  https://docs.aws.amazon.com/AmazonRDS/latest/UserGuide/Appendix.PostgreSQL.CommonDBATasks.Extensions.html
- Extension versions for RDS for PostgreSQL:
  https://docs.aws.amazon.com/AmazonRDS/latest/PostgreSQLReleaseNotes/postgresql-extensions.html
- Amazon RDS features (Multi-AZ, read replicas, storage, Blue/Green):
  https://aws.amazon.com/rds/features/?pg=ln&sec=be

## Background

Independent portfolio project. The readiness check was developed and
tested in a local lab environment with fictional data, not taken from
any production system or employer. RDS behavior described here was
verified against current AWS documentation in November 2026; confirm
the extension list and parameter defaults for the target engine
version before relying on them, because AWS changes both.
