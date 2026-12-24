# Index health: unused, redundant, invalid, and missing

Indexes are the easiest thing in a database to add and the hardest
thing to remove. Every index speeds up some reads and slows down
every write to its table, and over years a busy table collects
indexes nobody remembers creating: one for a report that no longer
runs, a duplicate from two teams solving the same slow query, a
left-prefix index made redundant by a longer one added later, and
the remains of a failed concurrent build. At the same time the
index that is missing, usually on a foreign key, costs more than
all of them.

`sql/index_health_check.sql` reviews all four problems in one
read-only pass. This guide explains how to read each section, what
the counters can and cannot prove, and how to act on a finding
without creating an incident.

## Run it

```
psql -h db.example.local -U dba -d appdb -f sql/index_health_check.sql
psql -h db.example.local -U dba -d appdb -v min_unused_index_mb=0 \
  -f sql/index_health_check.sql
```

`min_unused_index_mb` defaults to 1, so section 4 lists only unused
indexes at least that large. Set it to 0 to see every one.
`top_n` defaults to 20 rows per section. A monitoring role with
`pg_monitor` granted can run the whole script; the catalog sections
need no special privilege, but the usage counters are only complete
for a role that can see other sessions' statistics.

## Section 1: the statistics window comes first

`idx_scan` counters accumulate since the last statistics reset, or
since the index was created if that is later. Section 1 prints
`stats_reset` and the window length next to the inventory (index
count, total index size, total table size) because every "unused"
finding below is only as good as that window.

A window of a few days proves almost nothing. The index behind a
month-end report, a quarterly job, or a failover-only code path
will show zero scans for most of the year and still be the index
that keeps that job inside its window. Before dropping anything
for disuse, want a window that covers the full business cycle of
the database, and check who owns the table. On a replica the
counters reflect replica queries only, which is its own useful
signal and a different one.

Statistics resets also happen quietly: a restore, a major version
upgrade, or a well-meaning `pg_stat_reset()` all restart the
clock. If `stats_reset` is recent and nobody can say why, treat
the unused list as unproven and come back later.

## Section 3: invalid indexes

`CREATE INDEX CONCURRENTLY` does not take a long write lock, which
is why it is the right way to build an index on a live table. The
tradeoff is failure handling: if the build fails, for example a
unique index over data that turns out to contain duplicates, it
leaves an invalid index behind instead of rolling back cleanly.

An invalid index is worse than no index. The planner ignores it
for queries, so it helps nothing, but writes still maintain it, so
it costs insert and update time and disk. Section 3 lists indexes
where `indisvalid` or `indisready` is false, with the full
definition so you can see what was intended.

The fix is to drop it and, if the index is still wanted, rebuild
it after fixing the cause:

```
DROP INDEX CONCURRENTLY idx_orders_customer;
-- fix the duplicate data or the failing condition first
CREATE INDEX CONCURRENTLY idx_orders_customer ON orders (customer_id);
```

`REINDEX INDEX CONCURRENTLY` also repairs an invalid index in
place on PostgreSQL 12 and later. Either way, verify with section
3 afterwards: empty is the goal. Check this section after every
concurrent build, including the ones that reported success in a
deployment log nobody read to the end.

## Section 4: indexes with no recorded scans

Section 4 lists non-unique, non-primary-key indexes with
`idx_scan = 0` at or above the size threshold, largest first, with
the table's write count over the same window. That write count is
the cost side of the argument: an unused index on a table with
millions of writes in the window is pure overhead, while an
unused index on a table nobody writes to is mostly a disk
question.

Primary key and unique indexes are excluded on purpose. They
enforce constraints whether or not any query scans them, and
dropping one to save space trades a correctness guarantee for
disk. If a unique index is genuinely unwanted, that is a schema
decision about the constraint, not index cleanup.

Before dropping a candidate:

1. Confirm the window covers the business cycle (section 1).
2. Check the index is not supporting a foreign key (section 6
   covers the reverse problem; an index with zero scans can still
   be the one that makes parent deletes cheap, because referential
   integrity checks do count as scans, so a truly zero count over
   a full cycle is meaningful here).
3. Search application code and scheduled jobs for the query shape
   it was built for. A rare admin query may be fine with a
   sequential scan; a rare customer-facing one may not.
4. Drop concurrently, one index at a time, and watch query
   performance afterwards. `DROP INDEX CONCURRENTLY` avoids a
   long lock but cannot run inside a transaction block, so
   migration tools that wrap everything in a transaction need
   their non-transactional mode for it.
5. Keep the definition. Section 4 prints it; save it with the
   change record so recreating the index is a paste, not an
   archaeology project. Recreating is also concurrent, so a wrong
   drop is recoverable in minutes on most tables, which is exactly
   why dropping one at a time with monitoring beats a bulk cleanup.

One more caution: `idx_scan` counts index scans started, not rows
returned or time saved. An index scanned twice that each time
avoided a ten-minute sequential scan earns its keep. Pair this
section with the workload rankings in
`docs/pg-stat-statements.md` before deciding a low-scan index is
worthless.

## Section 5: redundant indexes

Two shapes show up here:

- **Exact duplicate:** same table, same columns in the same
  order, same operator classes, collations, and sort options. One
  of the pair does all the work; the planner picks one, and the
  other only costs writes. In the lab below the planner used the
  duplicate and left the original at zero scans, which is a good
  reminder that usage attaches to whichever copy the planner
  prefers, not to the one with the better name. Dropping either
  copy is equivalent; keep the name that reads better.
- **Left prefix:** an index on `(status)` next to an index on
  `(status, order_date)`. The longer index answers every lookup
  the shorter one does, because a B-tree can be searched on a left
  prefix of its key. The shorter index is not automatically the
  one to drop, though: it is smaller, cheaper to maintain, and
  may fit in cache where the longer one does not. If the
  two-column queries are rare and the one-column queries are
  constant, dropping the longer index can be the right call. The
  script reports the pair; the decision needs the workload.

The pairing logic is conservative. It requires the same access
method, the same predicate, matching operator class, collation,
and sort options on the shared columns, and any included columns
of the candidate must also be present in the keeper, or the
candidate still serves covering scans the keeper cannot. A
candidate that is a primary key, unique, or backed by a constraint
is never listed. Expression indexes are not paired at all, because
proving two expressions equivalent from the catalog is not
something to fake; review those by hand.

What the script does not judge: partial indexes with different
predicates that overlap in practice, indexes that differ only in
column order where both orders serve real queries, and
deduplication settings. Those need the query workload, not the
catalog.

## Section 6: foreign keys with no supporting index

PostgreSQL indexes the referenced side of a foreign key
automatically, because the parent key must be unique. It does not
index the referencing columns in the child table. Without that
index:

- Deleting a parent row, or updating its key, scans the whole
  child table to check for references. On a large child table
  that turns a single-row delete into a sequential scan, and it
  holds locks while it runs.
- Joins from parent to child scan the child table.
- The child table's own deletes and updates that touch the
  referencing columns cannot use an index to find rows either.

Section 6 lists each foreign key where no valid, non-partial index
has the referencing columns as its leading key columns. Order
among those leading columns does not matter for an equality lookup
on all of them, so `(customer_id, order_date)` and
`(order_date, customer_id)` both support a foreign key on
`customer_id` alone only in the first case: the referencing
columns must lead. A composite index that starts with the foreign
key columns and adds a column the application filters on is often
the best single index for the table, serving the constraint and
the query together.

The fix is one concurrent build:

```
CREATE INDEX CONCURRENTLY idx_orders_customer
  ON orders (customer_id);
```

Not every foreign key needs one. A small, static lookup table as
the child, or a child table that is only ever scanned whole,
gains nothing. The section prints child size and live row estimate
so the judgment starts from the table's actual weight. Where
`ON DELETE CASCADE` is in play, the case for the index is
stronger, because the cascade has to find the child rows on every
parent delete.

## Section 7: largest indexes and their use

The largest indexes with scan counts and the index-to-table size
ratio. Two readings matter:

- An index larger than its table is not automatically wrong
  (wide keys, included columns, and low fillfactor all do it
  legitimately), but it is worth a look, especially next to a low
  scan count.
- `idx_tup_read` against `idx_tup_fetch` shows how selective the
  scans are. Reads far above fetches mean the index is returning
  many entries that do not survive visibility checks, which points
  at bloat and vacuum pressure; `docs/vacuum-bloat-guide.md`
  covers that side.

This script does not estimate index bloat directly. The honest
tools for that are `pgstattuple` (which scans the index) or
comparing size before and after a `REINDEX CONCURRENTLY` on a
suspect index. Size alone does not prove bloat, and this guide
does not pretend otherwise.

## Section 8: summary verdict

Counts for invalid indexes, unused indexes at the threshold with
their total size, and foreign keys without an index, plus a
verdict line: `ACTION` when invalid indexes exist, `REVIEW` when
foreign keys lack indexes, otherwise `OK`. Unused and redundant
indexes do not change the verdict, because both need the workload
judgment described above; the counts are there so the review
happens, not so a script makes the call.

## Lab results

Tested on PostgreSQL 16.16, Ubuntu 24.04, against a lab database
with 20,000 customers, 100,000 orders, and 200,000 line items,
built with one of each finding. Statistics were reset, then a
small workload ran: a shipped-orders query, a pending-orders
query, a region count, a line-item lookup by order, and an email
lookup, with sequential scans disabled so index choice was
observable.

First run, `-v min_unused_index_mb=0`, exit 0:

- Inventory: 13 user indexes, 18 MB of indexes against 19 MB of
  tables, all B-tree, 1 invalid.
- Invalid: `uq_customers_legacy_email`, left behind by a
  `CREATE UNIQUE INDEX CONCURRENTLY` that failed on duplicated
  values, reported with `is_valid` and `is_ready` both false.
- Unused: 4 indexes totaling 4,632 kB. The largest was
  `idx_orders_amount` at 2,224 kB. The exact-duplicate pair split
  the usage exactly as described above: the planner scanned
  `idx_orders_status_date_dup` and left
  `idx_orders_status_date` at zero. Primary keys and the unique
  email index were not listed. At the default 1 MB threshold only
  `idx_orders_amount` was listed, which verified the threshold.
- Redundant: 3 rows. The duplicate pair once, and
  `idx_orders_status` as a left prefix covered by each of the two
  `(status, order_date)` indexes. The partial index on shipped
  orders and the `lower(email)` expression index were not paired.
- Foreign keys: 1 of 2 flagged. `lab_orders.customer_id` had no
  supporting index (child table 5,888 kB, 100,000 live rows);
  `lab_line_items.order_id` had one and was not flagged.
- Verdict: `ACTION: invalid indexes present; drop or rebuild
  them`, with counts 1 invalid, 4 unused, 1 foreign key without
  an index.

Then each finding was fixed as this guide recommends: the invalid
index dropped concurrently, `idx_orders_customer` created
concurrently on the foreign key, and the duplicate, the
left-prefix index, and the two remaining unused indexes dropped
concurrently. The pending-orders and customer lookups ran again,
this time using `idx_orders_status_date` and the new foreign key
index. Re-run at `-v min_unused_index_mb=0`: 9 indexes, 14 MB,
zero invalid, zero unused, zero redundant, zero foreign keys
without an index, verdict `OK`. Exit 0.

Two guide claims were also verified directly in the lab.
Deleting a parent customer with no orders incremented
`idx_scan` on the foreign key index from 1 to 2, confirming that
referential integrity checks count as index scans. And after the
invalid unique index was recreated and the duplicate values
fixed, `REINDEX INDEX CONCURRENTLY` repaired it in place
(`indisvalid` and `indisready` both true afterwards) before it
was dropped to leave the lab as the re-run found it.

Testing caught three defects before commit, all in the first
draft: section 2 counted TOAST indexes because the schema filter
excluded `pg_catalog` but not `pg_toast` (56 indexes reported
instead of 13); the foreign key section compared an `integer[]`
against `conkey`, which is an `int2vector`, and errored; and the
first fix for that cast `conkey::text` as if it were a
space-separated list when it renders as an array literal (`{2}`).
All three are fixed in the committed script, and the lab numbers
above are from the fixed version.

## Troubleshooting

| Symptom | Likely cause | What to do |
|---|---|---|
| Everything shows as unused | Statistics were reset recently, or the database was restored or upgraded | Check `stats_reset` in section 1; wait for a full business cycle before dropping |
| An index you know is used shows zero scans | The query runs on a replica, or through a different index than you think | Run the script on the replica too; check the plan with `EXPLAIN` |
| Invalid index keeps coming back | The concurrent build keeps failing, usually duplicate data under a unique index | Fix the data or the definition, drop the invalid index, rebuild, verify section 3 is empty |
| Parent delete is slow and locks pile up | No index on the referencing columns | Section 6; create the index concurrently |
| Redundant pair where both look used | Planner splits scans between duplicates, or each serves a different query shape | For exact duplicates drop either; for left-prefix pairs compare the workload before choosing |
| `DROP INDEX CONCURRENTLY` fails in a migration | It cannot run inside a transaction block | Use the migration tool's non-transactional mode, or run it manually |
