# Finding the queries that matter with pg_stat_statements

`EXPLAIN ANALYZE` tells you why one query is slow. It does not tell
you which query to look at first. On a real system that choice is
the whole game: there are thousands of query shapes, the one a user
complains about is rarely the one eating the database, and tuning
in the wrong order wastes the maintenance window.

`pg_stat_statements` answers the ordering question. It records every
query shape the server executes, with literals normalized away
(`WHERE order_id = $1`), and keeps running counters per shape:
calls, total and mean execution time, rows, blocks hit in cache,
blocks read from disk, temporary blocks, WAL generated. Rank those
counters three ways and you have a tuning queue:

- **Total time** is where the database spends its life. Halving the
  top entry here moves the whole system.
- **Mean time** is what one user feels on one click. A 30 ms mean
  at 10 calls a day is a curiosity; the same mean at 10,000 calls
  a minute is an outage.
- **Calls** is where a cheap query stops being cheap. A 0.01 ms
  lookup is nothing once and a design problem at a million calls,
  usually a missing join or a chatty application loop.

`sql/pg_stat_statements_analysis.sql` runs those rankings, plus
block I/O and temporary-file spill, filtered to the database you
connect to.

## Turning it on

Two steps, and both are required. Missing either one is the usual
reason the view "does not work":

1. Load the library at server start. Add `pg_stat_statements` to
   `shared_preload_libraries` and restart. A reload is not enough,
   because the library hooks into query execution at startup.
   Append to whatever is already listed; replacing the list would
   unload something else.

   ```sql
   ALTER SYSTEM SET shared_preload_libraries = 'pg_stat_statements';
   -- restart the server
   ```

   On Amazon RDS for PostgreSQL there is no `ALTER SYSTEM` for
   this: set `shared_preload_libraries` in the parameter group and
   reboot the instance.

2. Create the extension in each database you want to inspect. The
   counters are cluster-wide, but the view only exists where the
   extension was created:

   ```sql
   CREATE EXTENSION pg_stat_statements;
   ```

The script checks both conditions first. If the extension is not
created in the connected database it prints the setup steps and
exits cleanly instead of failing on a missing view, and its first
section shows which step is already done.

Who can read it: anyone can see the counters, but query text is
masked as `<insufficient privilege>` for queries run by other
roles unless the reader is a superuser or holds `pg_monitor` (or
`pg_read_all_stats`). Verified in the lab: a plain login role saw
the rows with masked text, and the same role saw full text after
`GRANT pg_monitor`. A dedicated monitoring role with `pg_monitor`
is the right production answer, the same as for the other scripts
in this toolkit.

## Reading the output

**Settings and window first.** `pg_stat_statements.max` (default
5000) caps how many distinct shapes are tracked; when the cap is
hit, the least-used entries are evicted, and the eviction count in
the statistics window section tells you whether that has happened.
A nonzero eviction count on a busy system means some shapes you
care about may have been pushed out, and raising `max` (restart
required) is worth considering. `track = top` records top-level
statements only, so SQL inside functions and procedures is folded
into the calling statement; `track = all` records nested
statements too, at more overhead. The reset timestamp matters
most: every counter is "since then", so a total-time ranking over
a three-month window and one over a lunch rush are different
instruments. Reset deliberately before a measurement window with
`pg_stat_statements_reset()` if you need a clean before and after,
and know that resetting is a write that other people may be
relying on. This script never resets anything.

**The summary is a sanity check, not a grade.** Cache hit
percentage near 100 on a warm lab box says little; the same number
dropping week over week on production says the working set outgrew
`shared_buffers` or a new query is scanning. Temporary blocks in
the summary mean some sort or hash outgrew `work_mem` somewhere;
section 9 names the queries.

**Total time ranking.** The share column is the point. In most
systems a handful of shapes own most of the time, and the fix
order writes itself. Note the standard deviation next to the mean:
a shape with mean 15 ms and stddev 1 ms is uniformly slow, while
mean 15 ms with stddev 60 ms is usually fast and occasionally
terrible, which points at parameter values, plan flips, or lock
waits rather than the plan itself.

**Mean time ranking, with a floor.** The script applies
`min_calls` (default 5) so a one-off report does not outrank a
query that is slow every time. Lower it when you are hunting a
specific rare-but-awful statement; raise it on a busy system to
keep noise out.

**Calls ranking.** Look for shapes whose call count is wildly out
of proportion to the business transactions behind them. That is
the N+1 pattern, a polling loop, or a health check with ambitions.
The fix is usually in the application, not the plan.

**Block I/O ranking.** `shared_blks_read` is blocks that were not
in `shared_buffers`. It is not the same as physical disk reads,
because the operating system cache sits underneath, but a shape
with heavy reads and a poor hit ratio is the one competing for
cache. `blk_read_ms` is only populated when `track_io_timing` is
on; it is off by default because timing every block costs
something, so expect zeros until you enable it deliberately.

**Temporary spill.** A query in this section sorted or hashed more
than `work_mem` allowed and wrote the overflow to disk. Options in
order of preference: an index that returns rows already ordered, a
smaller result set, then a session-level `work_mem` increase for
that workload. Raising `work_mem` globally because one report
spills is how a server with many connections runs out of memory,
since the setting is per sort or hash node, per session.

Two habits keep the numbers honest. First, the script's own
queries appear in the rankings on the next run; that is normal and
they are easy to recognize. Second, query text is truncated twice
over: the extension stores up to `track_activity_query_size` bytes
(default 1024) and this script displays the first 110 characters.
For the full text of one shape, select it directly from the view
by its position in the ranking.

## The lab run

Tested on PostgreSQL 16.16, Ubuntu 24.04, local lab database. The
script was run first with the extension not yet created: it
reported `shared_preload_libraries` empty and the extension
absent, printed the two setup steps, and exited 0. After adding
the library, restarting, creating the extension, and resetting
the counters, a manufactured workload ran against a 100,000 row
orders table with only its primary key indexed:

- 200 point lookups by primary key
- 20 sequential-scan counts filtering on an unindexed status
- 10 aggregations grouping all 100,000 rows by customer
- 3 sorts of the full table by a wide text column, with
  `work_mem` forced to 64 kB so the sort had to spill

The rankings separated the workload exactly the way they should:

| Shape | Calls | Mean | Total | Share |
|---|---|---|---|---|
| Sort by notes, spilling | 3 | 135.376 ms | 406.1 ms | 39.3% |
| Group by customer | 10 | 31.387 ms | 313.9 ms | 30.4% |
| Status count, seq scan | 20 | 14.686 ms | 293.7 ms | 28.5% |
| Point lookup by PK | 200 | 0.011 ms | 2.2 ms | 0.2% |

Three calls of the spilling sort owned more total time than 200
point lookups by two orders of magnitude, which is the total-time
ranking doing its job. The mean-time ranking at the default
`min_calls` of 5 deliberately excluded that sort (only 3 calls)
and put the aggregation first; re-running with `-v min_calls=1`
put the sort back on top at 135.376 ms, and `-v top_n=3` trimmed
every ranking to three rows. The spill section listed exactly the
one sorting query: 27,608 temporary blocks written, 216 MB, at
64 kB of `work_mem`. The block I/O section showed the status count
touching 62,320 shared blocks across its 20 calls with a 100
percent cache hit ratio, because the lab table was warm; the
aggregation touched 31,163. The summary reported 13 distinct
shapes and 247 calls at that point, including the script's own
earlier sections, which is why the counts are a little above the
233 workload statements.

Testing caught one defect before commit: the share and cache-hit
percentages called `round()` on a double precision value, which
PostgreSQL does not accept without a cast to numeric. The first
run against the live extension failed at that section, the casts
were added, and the re-run produced the numbers above.

## Where this fits

Run this script to choose the query, then use
`docs/explain-analyze-tuning.md` to fix it, then run this script
again over a comparable window to prove the fix moved the total,
not just the one execution you watched. That loop, choose by
evidence, fix one thing, measure again, is the difference between
tuning and guessing.
