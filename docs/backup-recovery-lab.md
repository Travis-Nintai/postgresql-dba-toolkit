# Backup and recovery lab (PostgreSQL)

PostgreSQL gives you two different backup tools, and they solve different
problems. Logical backups (`pg_dump`) export one database as SQL or as an
archive you can restore selectively. Physical backups (`pg_basebackup`) copy
the whole cluster at the file level and are the foundation for point-in-time
recovery (PITR). A DBA who only knows one of them has half a recovery plan.

This lab walks through both on a local instance, then restores and verifies.
Everything was run in a local test environment with fictional data. Host
`db.example.local` appears in examples as a placeholder; the actual lab ran
on a local socket.

## What you need

- PostgreSQL 10 or later (tested on PostgreSQL 16, Ubuntu 24.04)
- A scratch database you are allowed to destroy (`labdb` below)
- Enough disk for two copies of the test data

## Part 1: logical backup and restore

### Create test data

```sql
CREATE DATABASE labdb;
\c labdb
CREATE TABLE lab_orders (
    order_id   integer PRIMARY KEY,
    customer   text NOT NULL,
    total      numeric(10,2) NOT NULL,
    created_at timestamptz NOT NULL DEFAULT now()
);
INSERT INTO lab_orders (order_id, customer, total)
SELECT g, 'customer_' || g, (g % 500) + 9.99
FROM generate_series(1, 10000) AS g;
```

### Back up

Use the script in this repo, which wraps `pg_dump` with a connectivity probe
and verifies the archive by reading it back with `pg_restore --list`:

```
bash/backup_database.sh -d labdb -o ./backups
```

The manual equivalent, for when the script is not handy:

```
pg_dump -d labdb --format=custom --file=backups/labdb.dump
pg_restore --list backups/labdb.dump > /dev/null && echo "archive readable"
```

Formats, briefly: custom (`c`) is compressed and restorable in parallel or
selectively, and is the right default. Directory (`d`) allows parallel dump
and restore. Plain (`p`) is a SQL text file, useful for inspection and for
moving a small database by hand. Tar (`t`) exists mostly for compatibility.

### Restore into a second database

Never rehearse a restore over the original. Restore beside it and compare.

```
createdb labdb_restore
pg_restore -d labdb_restore backups/labdb.dump
```

### Verify

Row counts are necessary but not sufficient; compare an aggregate that
would catch changed values too:

```sql
SELECT count(*), sum(total), min(order_id), max(order_id) FROM lab_orders;
```

Run it in both databases. Count, sum, min, and max must match exactly. For a
stronger check on real (but non-sensitive) data, compare a hash aggregate
over ordered rows, or restore one known table and diff a full export.

## Part 2: physical base backup

`pg_basebackup` copies the entire cluster, all databases, while it runs.
The connecting role needs the REPLICATION attribute (or superuser), and
`pg_hba.conf` needs a replication entry for it.

```
pg_basebackup -D backups/base_20261022 -Ft -z -P -X stream -c fast
```

- `-Ft -z`: tar format, compressed. Plain format (`-Fp`) is what you want
  when the copy itself is the standby's starting point.
- `-X stream`: stream the WAL generated during the backup so the copy is
  self-consistent without waiting for archived segments.
- `-c fast`: take the start checkpoint immediately. The default, spread,
  waits for the next scheduled checkpoint, which on an idle system can
  mean minutes of doing nothing for no benefit. In production, spread is
  the gentler choice on a busy cluster; know which one you picked.
- `-P`: progress reporting. Base backups of real clusters take real time.

A base backup alone restores the cluster to the moment the backup
*finished*. To restore to an arbitrary moment, you also need the WAL
generated after the backup, which is Part 3.

## Part 3: WAL archiving and point-in-time recovery

PITR = base backup + replay of archived WAL up to a chosen target time,
transaction, or restore point. The configuration that makes it possible has
to be in place *before* the incident:

```ini
# postgresql.conf
wal_level = replica
archive_mode = on
archive_command = 'test ! -f /var/lib/postgresql/pitr-archive/%f && cp %p /var/lib/postgresql/pitr-archive/%f'
```

`archive_command` must return success only when the segment is safely
stored. If it reports success and the file is not really there, the gap
will be discovered during recovery, which is the worst possible time.

### Recovery, executed end to end

The incident in this run: after the post-target batch, the table was
dropped (`DROP TABLE lab_orders;`), simulating an accidental drop after
a bad batch. The target was the named restore point `before_disaster`,
created after the good batch and before the bad one, so recovery should
bring back the 10,100 rows and leave the 100 post-target rows behind.

1. Stop the cluster. Preserve the current `PGDATA` and any unarchived WAL
   before touching anything; the broken state is evidence and sometimes
   recoverable data. The preserved copy was kept aside for the duration
   of the lab.

2. Restore the base backup into a fresh data directory. The base backup
   was copied into place with `cp -a`; the copy kept the mode of the
   directory `pg_basebackup` had written into, which was 0755, and
   PostgreSQL refused to start ("data directory has invalid permissions")
   until the directory was set to 0700. Create the backup target as the
   postgres user, or chmod the restored directory before starting.

3. Configure recovery in `postgresql.conf` (PostgreSQL 12 and later):

   ```ini
   restore_command = 'cp /var/lib/postgresql/pitr-archive/%f %p'
   recovery_target_name = 'before_disaster'
   recovery_target_action = 'promote'
   ```

   A named restore point is a better target than a timestamp here: the
   point was created deliberately between the two batches, so there is
   no guessing about clock skew or which second the batch committed in.
   Remove these settings after the promotion, or the next start will
   carry recovery configuration it no longer needs.

4. Signal recovery by creating the `recovery.signal` file in the data
   directory, then start the server. It replays WAL from the archive up
   to the target and then promotes itself. The log confirms it:

   ```
   LOG:  starting point-in-time recovery to "before_disaster"
   LOG:  restored log file "000000010000000000000002" from archive
   LOG:  restored log file "000000010000000000000003" from archive
   LOG:  recovery stopping at restore point "before_disaster", time 2026-12-03 01:01:53.838558+00
   LOG:  selected new timeline ID: 2
   LOG:  archive recovery complete
   LOG:  database system is ready to accept connections
   ```

   The `cp: cannot stat '.../00000002.history'` lines from the restore
   command are normal: PostgreSQL probes for timeline history files that
   do not exist yet, and the command failing for a missing history file
   is expected, not an archiving problem.

5. Verify the recovered state (the same count and aggregate comparisons
   as Part 1, plus application-level spot checks), then take a fresh base
   backup of the recovered cluster before calling it done. The recovered
   cluster held 10,100 rows with sum 2,600,949.00, min 1, max 10100,
   zero rows above 10100, and spot-checked rows identical to the
   pre-disaster state, including their timestamps. `pg_is_in_recovery()`
   returned false and the checkpoint timeline was 2, confirming the
   promotion. A fresh base backup (31,577 kB) was taken immediately
   after verification.

Differences worth knowing: `recovery_target_action` can pause at the
target instead of promoting, so you can connect read-only (hot standby
during recovery requires `hot_standby = on`) and confirm you stopped at the
right moment before committing to it. Named restore points
(`pg_create_restore_point`) give you targets you can choose in advance,
before a risky migration or batch job, instead of reconstructing a
timestamp afterward.

## Lab verification record

This lab was executed on PostgreSQL 16 (Ubuntu 24.04) in October 2026 with
the exact steps above. Results:

- Test database `labdb` created; `lab_orders` loaded with 10,000 rows.
- `bash/backup_database.sh -d labdb` exited 0 and produced a custom-format
  archive (about 60 KB); the script's `pg_restore --list` verification
  passed with 18 archived objects.
- Archive restored into a second database, `labdb_restore`.
- Verification query results matched exactly between source and restore:
  count 10,000, sum 2594900.00, min order_id 1, max order_id 10000, and a
  spot-checked row was identical, including its timestamp.
- Exit-code checks: usage error (no `-d`) exits 1; unreachable host
  exits 2.
- The base backup (Part 2) was taken with `pg_basebackup -X stream -c fast`
  and completed: `base.tar.gz`, `pg_wal.tar.gz`, and `backup_manifest`
  were produced.

The point-in-time recovery replay in Part 3 was executed end to end on
December 2, 2026 (PostgreSQL 16.15, Ubuntu 24.04), closing the
walkthrough-only gap from the October run:

- WAL archiving configured before the incident (`wal_level = replica`,
  `archive_mode = on`, `archive_command` copying to a local archive
  directory). The archiver recorded 4 archived segments and 0 failures
  across the whole run.
- Base backup taken with `pg_basebackup -Fp -X stream -c fast`
  (31,560 kB) over the 10,000 row baseline (sum 2,594,900.00).
- 100 post-backup rows inserted (10,100 rows, sum 2,600,949.00), then a
  named restore point `before_disaster` created at LSN 0/300AC78,
  then 100 post-target rows inserted (10,200 rows, sum 2,616,998.00).
- Disaster simulated with `DROP TABLE lab_orders`; the cluster was
  stopped, the broken data directory preserved aside, and the base
  backup restored into a fresh data directory. The restore hit one real
  snag: the copied directory kept mode 0755 and PostgreSQL refused to
  start until it was set to 0700.
- Recovery ran to the named restore point and promoted to timeline 2;
  the log shows the stop at `before_disaster` (2026-12-03 01:01:53 UTC)
  and the promotion.
- Verification after recovery: 10,100 rows, sum 2,600,949.00, min 1,
  max 10100, zero rows above 10100, and spot-checked rows identical to
  the pre-disaster state including their timestamps. A fresh base
  backup of the recovered cluster (31,577 kB) was taken before calling
  the lab done, and the recovery settings were removed from the
  configuration afterward.

## Failure modes worth rehearsing

- **Restoring into the wrong database.** `pg_restore -d` does not ask
  twice. Named targets and a second pair of eyes on the command line.
- **A gap in archived WAL.** Recovery stops at the end of the available
  segments, before your target. Nothing fixes a segment that was never
  archived; monitor archiving (`pg_stat_archiver`) before you need it.
- **Backups nobody has restored.** The archive listing check catches
  truncation and corruption early, but only a real restore proves the
  backup. Schedule restore drills, not just backups.

## Related material

- `bash/run_sql_check.sh`: the repo's runner conventions (logging, stable
  exit codes) that `backup_database.sh` follows.
- `docs/script-conventions.md`: the conventions both scripts follow.
- `docs/blocking-session-runbook.md`: a different kind of bad day.
