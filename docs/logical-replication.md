# Logical replication: setup, monitoring, and failure modes

Streaming replication copies a whole cluster, byte for byte, and the
standby is read-only. Logical replication copies selected tables,
row by row, from a publication in one database to a subscription in
another, and the subscriber is a normal writable database. That
difference is the whole point, and it is also where the operational
surprises live: the subscriber can diverge, a table without a
primary key can refuse updates on the publisher, and a subscription
nobody remembers can quietly retain WAL until the publisher's disk
fills.

Use logical replication when you need some of these:

- A subset of tables on another instance, for reporting, search
  indexing, or a downstream system that only needs part of the data.
- Replication across major versions, which is how a logical
  replication upgrade works: replicate to the new version, then cut
  the application over.
- A writable target, for example consolidating tables from several
  publishers into one database.

Use streaming replication instead when the goal is a standby for
failover. The two are not substitutes, and this repository covers
streaming separately in `docs/replication-setup.md` and
`sql/replication_status.sql`.

## Prerequisites

On the publisher:

- `wal_level = logical`. This needs a restart. A subscriber-only
  instance does not need it unless it also publishes onward.
- Enough `max_replication_slots` and `max_wal_senders` for every
  subscription plus headroom. Each subscription consumes one slot
  and one WAL sender connection on the publisher.
- A role with the `REPLICATION` attribute and `SELECT` on the
  published tables, allowed in `pg_hba.conf` from the subscriber.
  Give it a password or a certificate like any other remote login,
  and store the secret in the subscriber's `.pgpass` file or an
  equivalent secret store, never in a script in source control.

On the subscriber:

- Enough `max_logical_replication_workers` for the subscriptions
  plus their initial sync workers, and
  `max_sync_workers_per_subscription` for parallel table copy.
- The tables must already exist with matching column names and
  compatible types. Logical replication does not create tables and
  does not replicate DDL.
- In PostgreSQL 16, creating a subscription and running its apply
  worker are privileged operations, so plan for a superuser owner
  on the subscriber and check what your version allows before
  promising a least-privilege design.

## Building a pair

On the publisher, create the publication. Publish only the tables
and operations the subscriber needs. The default publishes insert,
update, delete, and truncate.

```sql
CREATE PUBLICATION app_orders_pub
  FOR TABLE public.lab_orders, public.lab_shipments;
```

On the subscriber, with matching tables already in place, create
the subscription. The connection string points at the publisher;
keep any password out of the command history by using `.pgpass`
on the subscriber host.

```sql
CREATE SUBSCRIPTION app_orders_sub
  CONNECTION 'host=db.example.local dbname=appdb user=repl'
  PUBLICATION app_orders_pub;
```

That creates a replication slot on the publisher, copies the
current contents of each table (initial sync), and then applies
changes as they commit on the publisher. Watch it with the health
check in this repository, run in the subscriber database:

```
psql -h db.example.local -U dba -d appdb \
  -f sql/logical_replication_health_check.sql
```

Run the same script in the publisher database to see the
publication side. Publications and subscriptions belong to one
database, so neither side sees the other's objects. Slots are the
exception: they are cluster-wide, and the script reports them from
either side because retained WAL is a cluster problem.

## Replica identity: decide before the first update

To apply an update or delete, the subscriber has to find the row.
Replica identity is how the publisher identifies that row in the
WAL stream:

- `default`: use the primary key. This is the right answer for
  almost every table, which is one more reason every replicated
  table should have a primary key. On a table with no primary
  key, default means no identity at all.
- `index`: use a named unique index. Useful when there is no
  primary key but a unique index exists.
- `full`: send the whole old row. It works on any table, but the
  WAL record is larger and the subscriber has to search for the
  row, which is a sequential scan per update or delete unless a
  suitable index exists on the subscriber.
- `nothing`: send nothing. Only inserts can replicate.

The failure mode is not subtle, and it happens on the publisher,
in the application's transaction. If a publication publishes
updates for a table with no usable replica identity, the update
itself errors:

```
ERROR:  cannot update table "lab_events" because it does not have
        a replica identity and publishes updates
HINT:  To enable updating the table, set REPLICA IDENTITY using
        ALTER TABLE.
```

Inserts still work, so a table can replicate happily for weeks and
then break the first time the application updates a row. Section 3
of the health check flags exactly this state as ACTION, and flags
replica identity full as REVIEW so the cost is a decision, not an
accident. The subscriber side matters too: give the subscriber an
index that matches the replica identity, normally the same primary
key, or every applied update and delete scans the table.

If a table genuinely has no key and cannot get one, the honest
options are replica identity full with a subscriber index to
support it, or an insert-only publication
(`WITH (publish = 'insert')`) if the subscriber truly never needs
updates or deletes. Do not leave the default in place and hope.

## Reading the health check

Section 1 is the settings the feature depends on. `wal_level` must
be `logical` on a publisher. If publications exist and it is not,
nothing is replicating, whatever the rest of the output says.

Sections 2 and 3 are the publisher side: publications, what they
publish, and the replica identity risk per table. A publication
with no tables is flagged in the summary as REVIEW; it usually
means a table was dropped from the publication and the
subscription was never refreshed, or the publication is a leftover.

Section 4 is the subscriber side: each subscription, whether it
is enabled, and whether an apply worker is actually running right
now, with the last received and applied LSNs. The connection
string is deliberately not printed, because
`pg_subscription.subconninfo` can contain a password. A disabled
subscription is ACTION. So is an enabled subscription with no
apply worker, with one caution: after an apply error the worker
exits and is restarted after a delay, so a single run can catch
the gap between restarts. Run it again and read the server log
before concluding the worker is gone for good.

Section 5 is cumulative apply and sync error counts since the
statistics were last reset. Nonzero does not mean broken now. It
means an error happened at some point, and the log has the
details. Once the cause is fixed and replication is current,
reset the counters with
`pg_stat_reset_subscription_stats(oid)` (it takes the
subscription OID, not its name) so the next error stands out
instead of hiding in an old count.

Section 6 is per-table initial sync state: `i` initialize, `d`
data copy, `f` finished copy, `s` synchronized, `r` ready.
Anything but `r` means that table is not yet replicating changes
in the normal way. During a large initial copy that is expected;
stuck in `d` or `f` with sync errors in section 5 is not.

Section 7 is the disk-filling section: logical slots and the WAL
each one retains, measured from `restart_lsn` to the current WAL
position. An active slot with retained WAL is normal, because
`restart_lsn` is the oldest point the consumer might still need.
An inactive slot is a consumer that stopped asking, and every
segment from `restart_lsn` onward is kept. That is how a disabled
subscription, a decommissioned subscriber, or an orphaned slot
fills the publisher's disk days later. The script flags an
inactive slot as REVIEW, and as ACTION once retained WAL passes
`-v warn_retained_wal_mb` (default 1024). A slot with
`wal_status = 'lost'` has already been invalidated, usually by
`max_slot_wal_keep_size`; its consumer cannot resume and must be
rebuilt with a fresh initial sync.

The summary verdict is ACTION if anything needs fixing now
(disabled or workerless subscription, table not ready, replica
identity risk, slot over threshold or lost), REVIEW if something
deserves a look (recorded errors, inactive slot, replica identity
full, empty publication), OK if neither, and NOT CONFIGURED if
the database has no publications or subscriptions and the cluster
has no logical slots.

## Day to day operations

Adding a table is a two-sided change. Create the table on the
subscriber, add it to the publication on the publisher, then
refresh the subscription so it learns about the new table and
starts its initial sync:

```sql
-- publisher
ALTER PUBLICATION app_orders_pub ADD TABLE public.lab_returns;
-- subscriber
ALTER SUBSCRIPTION app_orders_sub REFRESH PUBLICATION;
```

Removing a table is the same shape in reverse. The data stays on
the subscriber; only replication stops. Refresh cannot run inside
a transaction block, so do not wrap it in one, and do not batch it
with other statements in a single multi-statement command.

Disabling a subscription stops its worker and leaves its slot
inactive on the publisher, retaining WAL. That is the right tool
for a short maintenance window and the wrong tool for
decommissioning. To retire a subscriber, drop the subscription,
which drops the slot on the publisher when it can reach it. If the
subscriber is already gone, drop the orphaned slot on the
publisher with `pg_drop_replication_slot` after confirming nothing
will ever consume it again. Dropping a slot is irreversible for
that consumer: it will need a fresh initial sync.

An apply error, most often a duplicate key because someone wrote
to the subscriber table directly, stops replication at that
transaction. The worker exits, restarts, hits the same transaction,
and errors again, so the subscriber falls further behind while the
publisher keeps retaining WAL. The error count in section 5
climbs, and the server log names the table, the key, and the
constraint. Fix the cause on the subscriber, normally by removing
or correcting the conflicting local row, and the worker applies
the transaction on its next retry and catches up. The
`disable_on_error` subscription option (PostgreSQL 15 and later)
disables the subscription on the first apply error instead of
retrying; that trades a retry loop for a subscription that stays
down until a person re-enables it, which is the better failure
mode when nobody is watching the log.

Two things logical replication does not do, both of which bite
during a version-upgrade cutover:

- DDL is not replicated. Schema changes must be applied to both
  sides by your deployment process, in an order both sides can
  tolerate while replication is running.
- Sequence values are not replicated. Before cutover, copy the
  current values across and set them on the subscriber, or the
  first inserts after cutover collide with existing keys.

Large objects are not replicated either. If the application uses
them, that data needs another path.

## Troubleshooting

| Symptom | Likely cause | First check |
|---|---|---|
| Update errors on the publisher naming replica identity | Published table has no primary key and default or nothing identity | Health check section 3 on the publisher |
| Subscriber behind, error count climbing | Apply error retry loop, usually a local write conflicting with a replicated row | Server log on the subscriber, then section 5 |
| Enabled subscription, no apply worker | Worker between restarts after an error, or connection to the publisher failing | Re-run section 4, then the subscriber log |
| Publisher disk filling with WAL | Inactive slot from a disabled or forgotten subscription | Section 7, ordered by retained WAL |
| New table not replicating | Table added to the publication but subscription never refreshed | Section 6; refresh the subscription |
| Table stuck in state `d` or `f` | Initial copy failing or very large, sync worker errors | Section 5 sync error count and the log |
| Slot `wal_status = 'lost'` | Retained WAL exceeded `max_slot_wal_keep_size` and the slot was invalidated | Rebuild the subscription with a fresh sync |
| Duplicate keys after cutover | Sequence values never copied to the subscriber | Compare sequence values on both sides |

## Lab run

Tested on PostgreSQL 16.16, Ubuntu 24.04, with a publication
database and a subscription database on one cluster and fictional
data. `wal_level` was set to `logical` and the cluster restarted
for the lab, then restored afterwards.

One same-cluster gotcha is worth recording. Creating the
subscription in the usual way hung: slot creation on the publisher
side waits for transactions older than its snapshot to end, and
the `CREATE SUBSCRIPTION` transaction itself, in the other
database on the same cluster, is one of those transactions. The
workaround in a one-cluster lab is to create the slot first in
the publisher database with `pg_create_logical_replication_slot`,
then create the subscription with `create_slot = false` and that
slot name. Between two real instances this does not arise. The
lab connection also used peer authentication over the local
socket, so the subscription was created with
`password_required = false`; a real subscription should require a
password or a certificate.

The lab then verified, in order:

- Initial sync: 1,000 orders (sum 750,750.00) and 100 events
  copied exactly, both tables in state `r`. The health check on
  the publisher flagged the events table, which has no primary
  key, as ACTION for replica identity, and the subscriber side
  reported OK.
- Change replication: 100 inserts, 10 updates, and 10 deletes on
  the publisher arrived exactly (1,090 orders, sum 736,817.50, 10
  delivered). An update to the no-primary-key table errored on the
  publisher with the replica identity message above, while an
  insert into the same table replicated fine. Setting replica
  identity full let the update through and moved the finding to
  REVIEW, as designed.
- Disabled subscription: with the subscription disabled, 50 new
  orders stayed on the publisher (subscriber still at 1,090), the
  health check reported ACTION for the disabled subscription and
  REVIEW for the now inactive slot, and re-enabling caught up
  exactly (1,140 orders, sum 737,067.50 on both sides).
- Apply error: a locally inserted row on the subscriber with
  order 9999 collided with the same key from the publisher. The
  apply error count reached 2, the worker was caught between
  restarts with no pid, and the log named the primary key
  constraint. Deleting the local row let the publisher's row
  apply, and the counts matched again at 1,141 orders.
- Orphaned slot: a manually created logical slot with no consumer
  retained 11 MB after a 20,000 row filler table was written. It
  reported REVIEW at the default threshold and ACTION with
  `-v warn_retained_wal_mb=0`, then was dropped.
- Adding tables: a 200,000 row shipments table and then a 200,000
  row returns table were added to the publication and refreshed
  into the subscription. The health check caught the returns
  table in state `d` during its copy, and both tables finished in
  state `r` with exact counts.
- Clean finish: the events table was removed from the publication
  and the subscription refreshed, the error counters were reset,
  and both sides reported OK. Dropping the subscription dropped
  its slot on the publisher, and a run in a database with no
  logical replication reported NOT CONFIGURED.

Testing caught two defects in the script before commit.
`pg_stat_subscription_stats` is not limited to the current
database, so the first version showed the subscriber's error
counts on the publisher side as well; section 5 and the summary
now join through `pg_subscription` for the current database.
Replica identity full was flagged in section 3 but not counted in
the summary verdict, so a REVIEW finding could sit under an OK
verdict; it is counted now.
