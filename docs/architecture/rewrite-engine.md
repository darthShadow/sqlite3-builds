# Rewrite Engine

Part of the [Repository Architecture index](../architecture.md).

## Per-Connection PRAGMA Injection

`src/auto_extension.c` and `src/runtime_optimize.c` are compiled into both
library variants; `src/auto_extension_internal.h` is the shared internal seam
header. `src/auto_extension.c` owns open-time registration, trace-mask setup,
target filtering, and the TLS seam, and reaches runtime optimize through
`runtime_optimize_seed_path`; `src/runtime_optimize.c` owns runtime optimize
logic.

The priority-102 constructor first registers `SQLITE_CONFIG_LOG` with
`sqlite_log_to_observability`. `build/Build.sh` sets
`-DSQLITE_DEFAULT_SORTERREF_SIZE=512`, so the sorter-reference threshold is
active for code paths that do not run this constructor. The constructor
re-asserts `sqlite3_config(SQLITE_CONFIG_SORTERREF_SIZE, 512)` before
effective SQLite initialization for visibility and drift protection.
Auto-extension registration is lazy: the observability `sqlite3_open`,
`sqlite3_open_v2`, and `sqlite3_open16` wrappers call
`auto_extension_register_for_open()` immediately before the hidden real open
function. That helper calls
`sqlite3_auto_extension(autopragma_init)`, which performs the first effective
`sqlite3_initialize()` when needed; `openDatabase` then reaches
`sqlite3AutoLoadExtensions(db)` and runs the callback for the new connection.
Embedders may call startup-only `sqlite3_config()` verbs after `dlopen` and
before their first public open.

The same constructor also re-asserts `sqlite3_config(SQLITE_CONFIG_PMASZ, 8192)`
and stores the rc in `auto_extension_pmasz_cfg_rc()`, mirroring
`auto_extension_sorterref_cfg_rc()` for smoke verification and keeping the
runtime PMA target aligned with the compile default.

The callback is best-effort:

- It never makes `sqlite3_open*` fail on tuning failure.
- It logs failed PRAGMA execution with the database filename.
- It returns `SQLITE_OK` in all application-facing cases.

The callback applies tuning only when the main database filename matches one of
the supported media-server database suffixes:

| Suffix | Target |
|---|---|
| `com.plexapp.plugins.library.db` | Plex |
| `/library.db` | Emby and any same-name current target |
| `/jellyfin.db` | Legacy JF-style filename filter; deployment unsupported |

Filter details:

- Empty filenames are ignored.
- In-memory, temporary, and attached-only cases are ignored.
- A `?` query suffix is stripped defensively before matching.
- Matching is case-sensitive.
- Very long paths that truncate inside the fixed buffer fail closed as filter
  misses.

The kill switch is:

```text
SQLITE3_DISABLE_AUTOPRAGMA=1
```

Only literal `1` disables the callback. Unset values and other strings leave
the callback active.

Read-only opens are skipped before mutating PRAGMAs are run:

```text
sqlite3_db_readonly(db, "main") == 1
```

The emitted PRAGMA block is:

```sql
PRAGMA cache_size=-1048576;
PRAGMA mmap_size=34359738368;
PRAGMA temp_store=2;
PRAGMA threads=8;
PRAGMA wal_autocheckpoint=16000;
PRAGMA journal_size_limit=67108864;
PRAGMA busy_timeout=10000;
PRAGMA analysis_limit=0;
```

Per-connection injection sets `analysis_limit=0`.
`scripts/optimize_media_servers.sh` exports `SQLITE3_DISABLE_AUTOPRAGMA=1` and
re-sets `analysis_limit=0` during planned-downtime runs so maintenance
`optimize()` calls execute without the per-connection ceiling.
PMS app-side `ANALYZE` inherits this accurate-stats setting on enrolled
connections.

The same callback recognizes Plex, Emby, and the legacy JF-style filename.
JF deployment is unsupported; the filter remains a library behavior, not a
current deployment promise. PMS issues its own per-connect PRAGMAs after 2-arg
`sqlite3_open` returns with implicit `SQLITE_OPEN_READWRITE|SQLITE_OPEN_CREATE`,
so the injected settings are best-effort for Plex and sticky for Emby
connections that do not run an app-side PRAGMA pass. Open-time analysis remains
absent; runtime incremental optimization runs later on eligible close and inline
safe-idle paths, and planned-downtime maintenance remains the explicit full
database rebuild lifecycle.

`synchronous` is not set by the callback. The compile profile already gives WAL
databases the desired synchronous mode, and a connection-level PRAGMA would
also affect rollback-journal databases.

`optimize` is not set by the open callback. Runtime optimize is gated to later
safe-idle boundaries so Plex's per-connection ICU/collation/tokenizer
registration can already be present on the app-owned connection.

## Runtime Optimize

`src/runtime_optimize.c` exports hidden
`auto_extension_optimize_before_close(sqlite3 *db)` and
`auto_extension_optimize_after_stmt(sqlite3 *db, sqlite3_stmt *self_stmt)` for
the library-only amalgamation patch. `src/auto_extension.c` reaches runtime
optimize through the single hidden `runtime_optimize_seed_path(sqlite3 *db,
const char *raw_fn)` seam declared in `src/auto_extension_internal.h`, while
keeping open-time registration, trace-mask setup, target filtering, and the
TLS seam on its side. The mechanism is internal, variant-agnostic C. Plex adds
no runtime branch here; `LIBRARY_VARIANT=plex` remains limited to build-time
ICU linkage.

Runtime optimize runs on safe idle boundaries only:

- Internal immediate-close path, before SQLite converts the handle to zombie.
- Public `sqlite3_step()` when it returns `SQLITE_DONE`, after a provably fast
  plain read statement.
- Public `sqlite3_reset()` when it returns `SQLITE_OK`, after a provably fast
  plain read statement.
- Public `sqlite3_finalize()` hook exists, but it passes NULL statement
  identity; directly finalized statements are close-backstop only.

The helpers never change public SQLite return codes and swallow optimize
failures after logging. NULL close, already-busy `sqlite3_close`, and busy
`sqlite3_close_v2` zombie paths retain native SQLite behavior.

Eligibility gates:

- `SQLITE3_DISABLE_AUTOPRAGMA=1` disables open-time autopragmas and all runtime
  optimize hooks.
- `SQLITE3_DISABLE_RUNTIME_OPTIMIZE=0` enables close and inline runtime
  optimize. Unset, literal `1`, and every other value disable runtime optimize.
- The main database filename must pass `auto_extension_path_is_target`.
- `sqlite3_db_readonly(db, "main") == 1` skips readonly and immutable opens.
- `sqlite3_get_autocommit(db) == 0` skips open transactions.
- Close requires `sqlite3_next_stmt(db, NULL) == NULL`.
- Inline allows prepared idle cached statements but skips when another
  statement is busy.
- Inline runs only when the triggering statement is an ordinary read-only query
  and its fresh PROFILE elapsed time is below
  `SQLITE3_SLOW_QUERY_THRESHOLD_MS` (default 500 ms). Transaction-control,
  connection-control, read-only `PRAGMA`, write, missing-statement,
  telemetry-off, and unobserved inline triggers defer to a later inline attempt
  or the close backstop.
- Operator note: `SQLITE3_SLOW_QUERY_THRESHOLD_MS=0` disables inline optimize;
  every observed elapsed time is `>= 0`, so due work runs only at close.

A process-local per-path registry stores separate successful LIMITED and FULL
cadence stamps plus inflight and failure-backoff state. LIMITED runs at most
once per target path per `SQLITE3_RUNTIME_OPTIMIZE_LIMITED_SECONDS` successful
cadence, default `1800`. FULL runs at most once per target path per
`SQLITE3_RUNTIME_OPTIMIZE_FULL_SECONDS` successful cadence, default `86400`.
A successful FULL pass also satisfies the LIMITED cadence. Failures set only a
short backoff and never stamp either cadence, so an early missing-collation
failure can retry later on a connection that has registered the required
collation or tokenizer. A due LIMITED no-op can still spend work at a safe idle
boundary; SQLite's `PRAGMA optimize` remains the LIMITED table-staleness gate.
With runtime optimize enabled, the first qualifying fast read after a path's
FULL cadence is due can synchronously pay the FULL `ANALYZE main;` cost on the
caller connection up to `RUNTIME_OPTIMIZE_FULL_DEADLINE_NS` (15 s), bounded by
the progress-deadline interrupt. This is opt-in and defaults to about once per
target path per day.

Each enrolled target connection also carries a clientdata next-due cache for
its own path. Inline hot exits check that per-connection atomic value before
filename copy, readonly/autocommit checks, and the busy-peer scan, so a due
different target path does not force unrelated not-due target connections onto
the slower reserve path. When an enrolled connection is plausibly due but a
pre-reserve guard blocks it before shared path reservation, the hook pushes only
that connection's atomic next-due value out by 30 seconds. This re-arms the
cheap inline hot skip without touching shared per-path success cadence or
failure backoff state and bounds repeated O(statement-cache) blocked scans and
skip logs while the connection stays blocked; if per-connection state is
absent, the block keeps the old behavior and does not create re-arm state.

Execution tiers:

```sql
-- LIMITED
PRAGMA main.analysis_limit=0;
PRAGMA main.optimize=0x10002;

-- FULL
PRAGMA main.analysis_limit=0;
ANALYZE main;
```

Both tiers save and restore the prior `analysis_limit` and the caller-visible
connection error state. Inline optimize also saves and restores the
application's progress handler and uses it as a deadline guard, then suspends
that guard before restoring connection state. Inline optimize snapshots the full
busy-handler state, installs a 1 ms built-in busy timeout while the tier
statement runs, and restores the exact prior handler and timeout afterward. The
close trigger keeps the close-only 1 ms busy-timeout behavior. LIMITED runs
conditional `PRAGMA main.optimize=0x10002`; FULL runs unconditional
`ANALYZE main;` with no trailing optimize. Neither tier optimizes attached
schemas or starts a background thread or separate connection. It uses the
application's own connection, so Plex ICU/collation/tokenizer registrations are
in scope when they exist. The opt-in Plex app ANALYZE rewrite never rewrites
FULL's `ANALYZE main;`.
Runtime optimize snapshots and restores the caller-visible
`sqlite3_changes()` and `sqlite3_total_changes64()` counters across its
internal statements after computing telemetry.

On the optimize execution path, observability emits `runtime_optimize`
`event=optimize_start` before the tier statement, then
`event=optimize_done` on success or `event=optimize_failed` on failure. These
lines are gated by `SQLITE3_DISABLE_OBSERVABILITY=1` through the shared
observability sink and include `tier`, monotonic `elapsed_ms`, `stat_rows` from
the `sqlite3_total_changes64()` delta, and `since_last_ms` (`-1` when that tier
has no prior success). A due pre-reserve block on an enrolled connection emits
`event=optimize_skipped reason=readonly|open_txn|busy_peer|not_idle_read` at
the same point it re-arms the connection-local next-due value, so repeated
inline statements log at most once per 30-second re-arm interval. Not-due hot
skips emit no optimize log.

Runtime optimize's own `PRAGMA main.analysis_limit=0`,
`PRAGMA main.optimize=0x10002`, and `ANALYZE main` statements are suppressed
from `trace_stmt`, `slow_query`, and `slow_query_expanded` output. The
`runtime_optimize` start/done/failed lines remain visible through the
observability sink.

Worst-case per-connection stall budget at a safe idle boundary is approximately:

- LIMITED: 3 s.
- FULL: 15 s.

Both tiers refresh STAT1 and STAT4 at `analysis_limit=0` when their tier
statement analyzes a table. LIMITED lets SQLite's optimize staleness gate choose
the tables. FULL recomputes whole-main-schema stats every cycle, including
present-but-wrong `sqlite_stat1` rows that optimize leaves unchanged.

RCA: sampled `sqlite_stat1` created by `analysis_limit=1024` can record a
limit+1 fan-out artifact such as `1025` and mis-drive the Plex user prefix
tag-search into a tight `fts4_tag_titles_icu_segdir` per-row loop. The spin was
observed on SQLite 3.53.2; testing recorded on 2026-07-06 found that SQLite
3.53.3 did not fix it. Later pins are untested for this case. Accurate
`analysis_limit=0` stats flip the plan to the FTS-driver shape.

## Shadow Mode

Literal `SQLITE3_DISABLE_SHADOW_MODE=0` changes the common commit step after a
rewrite candidate has matched, prepared, and passed every family-specific
verification. The Plex path has one common commit point in
`plex_fts_rewrite_prepare`. Emby has one commit point for slow/dashboard and
fan-out candidates and one for the FTS candidate in `emby_fts_rewrite_prepare`.

At either commit point, shadow mode logs sampled `rewrite_shadowed`, finalizes
the verified candidate, and calls the existing retry helper to prepare original
SQL once. It never executes the rewritten statement. Family enable controls,
target checks, index checks, result metadata checks, bind checks, and tail
checks remain unchanged. PRAGMA injection and runtime optimize keep their own
controls and behavior.

## Plex FTS Prefix Rewrite

`src/plex_fts_rewrite.c` is compiled into both shared-library variants and is
active only in the Plex-capable build where `SQLITE_ENABLE_ICU` is set. It is
default-on. Literal `SQLITE3_DISABLE_PLEX_FTS_REWRITE=1` disables the rewrite;
unset, literal `0`, and every other value enable it. The env result is cached
once per process.

The rewrite runs from the public UTF-8 prepare wrappers:

- `sqlite3_prepare`
- `sqlite3_prepare_v2`
- `sqlite3_prepare_v3`

`sqlite3_prepare16`, `sqlite3_prepare16_v2`, and `sqlite3_prepare16_v3` are a
documented non-goal because the observed PMS query is ASCII/UTF-8.

Runtime eligibility requires the main database filename to pass
`auto_extension_path_is_target()` and have exact basename
`com.plexapp.plugins.library.db`. This excludes generic `/tmp/library.db`,
`/tmp/jellyfin.db`, in-memory, temporary, and non-target database handles even
when the env gate is enabled.

The matcher is structural, not byte-exact. It token-scans outside
strings/comments, tolerates whitespace variation, and matches a minimal
anchor set for the current Plex target: a `fts4_tag_titles_icu` reference with
a `MATCH` on that table, plus exactly one actual unqualified
`tag_type=<value>` equality in the same syntactic `SELECT` block. The
`tag_type` equality must be in predicate context reached through `WHERE` or
`ON`, including `AND`/`OR` continuations and parenthesized predicate
expressions. Non-predicate `tag_type` mentions in projections or ordering do not
count as anchors and do not permit a rewrite. The `tag_type` value token may be
a bare integer, a quoted string, or a bare `?` bind, and the next significant
token must be EOF, `)`, `AND`, `OR`, or a clause boundary keyword. RHS
continuations such as `tag_type=6+1`, `tag_type=?+1`, and partial literals such
as `tag_type=0x1f` are misses. It does not require `DISTINCT`, the
`metadata_items.library_section_id` or `metadata_items.metadata_type`
predicates, `GROUP BY tags.id`, `ORDER BY count(*)`, or `LIMIT 100`.
Unparseable values, duplicate or ambiguous `tag_type=<value>` equality anchors,
semicolons, embedded NULs, missing anchors, or any scan ambiguity are misses.

`src/plex_fts_rewrite.c` keeps the Plex-specific FTS table name, target
predicate column, and database basename together as Plex identifier isolation.
`src/emby_fts_rewrite.c` owns the separate Emby rewrite path, and both rewrite
paths consume the shared `src/fts_lex.c` scanner.

`src/rewrite_modes.h` owns every rewrite-mode identity and wire label. Plex and
Emby producers pass exact signed `OBS_MODE_*` ids through candidates and helper
calls; no engine-owned free-form mode string remains. The central observability
skip helper derives target, mode, and positional logger label from the same
catalogue row. Producer selection, matcher gates, SQL construction, index
probes, fail-open fallback, and applied-after-success ordering remain
engine-owned and unchanged.

Rationale: `unlikely(tag_type=X)` preserves affinity by wrapping the boolean result; `+tag_type`
strips it (`unlikely(tag_type='6')` matched 614279 rows, `+tag_type='6'` matched 0). PMS inlines
varying literals, so minimal anchors wrap any accepted value instead of a brittle byte-exact/full skeleton.
MATCH and `tag_type=` share one SELECT block, with `tag_type=` in predicate context, to exclude CTE/subquery/projection/ORDER BY mentions.
Drift, NOMEM, or prepare denial falls back to original SQL; the rewrite is performance-only.

On a match, the helper inserts only `unlikely(` immediately before `tag_type`
and `)` immediately after the value token, preserving every other SQL byte.
The wrapper prepares the rewritten SQL with the matching hidden `_real`
prepare function and accepts only the end-of-input SQL surface: a successful
rewrite must prepare through the rewritten statement end. If `pzTail` is
requested, the helper returns the corresponding end pointer in the caller's
original SQL buffer and never returns a tail pointer into the temporary rewrite
buffer. Semicolon and multi-statement tail remapping are unsupported misses. On
any rewrite-path error, it finalizes any partial statement, resets `*ppStmt`,
and retries the original SQL once. Misses and disabled paths call the original
SQL directly.

Enablement gates that query the real Plex FTS table require a Plex-equivalent
binary/context with STAT4, the PMS `icu_root` collation, and the PMS
`collating` FTS tokenizer registered. The generic static CLI cannot satisfy
those Plex-table gates. The committed `tests/plex_fts_stat4_eqp_repro_test.sh`
is a synthetic version-bump signal against the workflow-produced `cli/sqlite3`
STAT4/FTS path. It requires `ENABLE_STAT4` and FTS3/FTS4 and asserts the
original `tag_type`-first plan flips to an FTS-first `unlikely()` plan.

## Plex GUID LIKE NULL Guard Rewrite

The Plex GUID LIKE rewrite is opt-in:
`SQLITE3_DISABLE_PLEX_GUID_LIKE_REWRITE=0` enables it; unset, literal `1`, and
every other value disable it. It is independent of
`SQLITE3_DISABLE_PLEX_FTS_REWRITE` and `SQLITE3_DISABLE_AUTOPRAGMA`.

The matcher reads raw `zSql` and requires this fixed statement skeleton, with
one variable token at each placeholder:

```sql
SELECT mt.`id` FROM metadata_items mt WHERE (mt.`guid` LIKE <pattern-token>) LIMIT <limit-token>
```

Each placeholder accepts any non-anonymous SQLite variable token: `:name`,
`:N`, `?N`, `@name`, or `$name`. A bare anonymous `?` is rejected at either
slot. Case, whitespace, quoting, aliases, parentheses, projection, clauses,
semicolons, embedded NULs, and multi-statement tails remain byte-exact; every
other shape prepares the original SQL.

On a match, the helper duplicates the actual pattern token into the NULL guard
and preserves both original tokens:

```sql
SELECT mt.`id` FROM metadata_items mt WHERE <pattern-token> IS NOT NULL AND (mt.`guid` LIKE <pattern-token>) LIMIT <limit-token>
```

Reusing a non-anonymous token preserves its SQLite parameter slot. The
prepared rewrite must expose exactly two binds and one result column. A count
mismatch, allocation failure, rewritten-prepare failure, or tail mismatch
finalizes any rewritten statement and prepares the original SQL. Successful
preparation maps `pzTail` to the end of the caller's original SQL buffer.

For a NULL pattern, `LIKE` is NULL and cannot satisfy `WHERE`; the added guard
allows SQLite to stop before scanning. For a non-NULL pattern, the guard is
true and the original ICU `LIKE` expression determines every match with its
existing Unicode case folding, BLOB handling, and collation behavior. The
non-NULL plan remains a covering-index scan because the ICU-overloaded
`like()` disqualifies SQLite's LIKE range optimization. This family does not
add a range predicate or an index seek.

## Plex Taggings Membership Rewrite

The Plex taggings rewrite is opt-out and default-on:
`SQLITE3_DISABLE_PLEX_TAGGINGS_REWRITE=1` disables it; unset, literal `0`, and
every other value enable it. It is independent of
`SQLITE3_DISABLE_PLEX_FTS_REWRITE` and `SQLITE3_DISABLE_AUTOPRAGMA`.

The matcher accepts one `tags.id=<integer>` predicate in the same syntactic
SELECT block as canonical `taggings.metadata_item_id=metadata_items.id` and
`taggings.tag_id=tags.id` joins. It rejects bound, named, string, duplicate, or
ambiguous tag ids, existing taggings-membership conjuncts, semicolon tails,
non-Plex basenames, and FTS shape 09 containing `fts4_metadata_titles_icu`.
Every matched prepare probes `sqlite_master` for
`idx_dshadow_taggings_tag_id_metadata_item_id`; absence fails open with
`reason=index_missing`, sampled process-wide for this mode on the first and
every 1024th occurrence.

On a match, the helper appends
`AND metadata_items.id IN (SELECT metadata_item_id FROM taggings WHERE tag_id=<N>)`
after the validated `tags.id=<N>` predicate and preserves all other SQL bytes.
Build failure, rewritten-prepare failure, tail mismatch, or index-probe failure
prepares the original SQL.

## Plex On-Deck Rewrite

The Plex On-Deck rewrite is opt-in:
`SQLITE3_DISABLE_PLEX_ONDECK_REWRITE=0` enables it; unset, literal `1`, and
every other value disable it. It is independent of
`SQLITE3_DISABLE_PLEX_FTS_REWRITE` and `SQLITE3_DISABLE_AUTOPRAGMA`.
Both Variant A id-list matching and Variant B threshold matching run whenever
the base On-Deck rewrite is enabled.

The matcher consumes raw `zSql` and is exact-shape for the Plex On-Deck
statement and accepts exactly one selector after `library_section_id`. Variant
A accepts a nonempty `grandparents.id IN (...)` list of inlined decimal
integers. Variant B accepts one unsigned decimal literal after `viewed_at >`;
binds, signs, decimals, expressions, overflow beyond signed 64-bit range, and
an id-list-plus-threshold cross-product fail open. `library_section_id` and
`account_id` accept an inlined decimal integer or a positional `?`/canonical
`?N` in both variants. Each of those two scalar slots is parsed sequentially
with SQLite numbering: bare `?` takes the next maximum index, explicit `?N` may
create holes or be reused, and the rewrite copies each captured token verbatim,
so bare `?` remains anonymous and explicit `?N` retains its name. Only those two
scalar slots can hold a variable. Named variables,
id-list variables, and noncanonical or out-of-limit indices fail open. The
prepared rewrite's bind count is the two-slot maximum, verified against
`sqlite3_bind_parameter_count` after prepare (`bind_count_mismatch` fails open).
The matcher also rejects slot drift, missing required settings joins, left
joins, projection drift, semicolon tails, and non-Plex basenames. Every matched
prepare probes `sqlite_master` for
`idx_dshadow_metadata_item_views_account_grandparent_guid`; absence fails open
with `reason=index_missing`, sampled process-wide for this mode on the first and
every 1024th occurrence.

An exact-head miss is silent. After the exact head matches, parse drift emits
`reason=capture_miss mode=ondeck` with first-failure `sub_reason` from
`section`, `selector`, `id_list`, `threshold`, `post_id`, `account`, `tail`, or
`trailing`. The recognized `true` plus per-GUID selector form instead
emits `reason=out_of_scope sub_reason=ondeck_per_guid`; any recognizer mismatch
falls back to `capture_miss sub_reason=selector`. Both supported selector arms
use the capture diagnostic path whenever the base On-Deck rewrite is enabled.
Capture and out-of-scope records use process-global first/new/every-1024th
sampling keyed by lexer-normalized structural shape while retaining full,
uncapped source SQL on emitted records.

On a match, the helper emits a ranked subquery with planner-selectable inner
join order, strips the vendor `INDEXED BY` hints by replacing the whole
statement, and copies either
the Variant A `grandparents.id IN (...)` predicate or the Variant B
`metadata_item_views.viewed_at > <literal>` predicate into the inner `WHERE`.
It returns one row per `grandparents.id` with a deterministic `row_number()`
tie-breaker ordered by `metadata_item_views.viewed_at`,
`metadata_item_views.id`, `grandparentsSettings.id`, and
`metadata_item_settings.id` descending. Result column 4 uses the unary-plus
expression `+viewed_at AS "max(viewed_at)"`, so its name remains
`max(viewed_at)` while declared type, table, and origin metadata remain NULL
like the vendor aggregate. The prepared rewrite must expose
the template's seven result columns. Build failure, rewritten-prepare failure,
tail mismatch, bind-count mismatch, column-count mismatch, or index-probe failure
finalizes any rewritten statement and prepares the original SQL.

The deterministic tie-break resolves SQLite's undefined bare-column
representative for `max()`/`GROUP BY` ties; it does not introduce the potential
divergence. A tied Plex group can expose different row values, including NULL
`originally_available_at`, and an Emby group can expose different nullable
dashboard values than the vendor statement happens to choose. The rewrites
deliberately add no NULL hardening because consumers must already tolerate any
representative the vendor query can return. Measured ties are rare: one real
library had 11 tied On-Deck groups, 6 with a divergent representative.

## Plex App ANALYZE Stats-Reload Rewrite

The Plex app ANALYZE rewrite is opt-in:
`SQLITE3_DISABLE_PLEX_APP_ANALYZE_REWRITE=0` enables it; unset, literal `1`,
and every other value disable it. The result is cached once per process. It is
independent of `SQLITE3_DISABLE_PLEX_FTS_REWRITE` and
`SQLITE3_DISABLE_AUTOPRAGMA`, exists only in the Plex/ICU build, and acts only
on the Plex library database (`com.plexapp.plugins.library.db` under a target
path).

### Replacement

Plex Media Server sends a bare `analyze` on its library connection. With the
gate on and the input eligible, the prepare wrapper returns a statement
compiled from `ANALYZE main.sqlite_stat4`: zero columns, zero binds,
`SQLITE_DONE` on success, `SQLITE_BUSY` behind another writer. Stepping it
keeps the stored statistics rows, reloads the planner's statistics, and expires
the connection's prepared statements as native `ANALYZE` does, but it scans no
user table. SQLite resolves `main.sqlite_stat4` as a table in `main`, so an
attached schema of that name is never taken as a schema name. The statement
deletes no rows (no stored `tbl` equals `sqlite_stat4`) and analyzes nothing,
because SQLite skips statistics for system tables. The replacement needs a
`sqlite_stat4` table in `main`. On a fresh database or one without STAT4 the
candidate prepare fails (`rewrite_skipped reason=rewritten_prepare_failed`),
the original SQL prepares, and the first native `ANALYZE` seeds the tables.

The replacement trades a full statistics refresh for speed. A library that
grows after its statistics were taken plans on the old statistics until
runtime optimize FULL, a targeted `ANALYZE`, maintenance, or another native
pass runs. A database that has STAT4 rows but lost its STAT1 rows keeps an
empty STAT1 until maintenance. The rewrite writes in a short transaction that
can return `SQLITE_BUSY`.

The cost it removes: on a 6.6 GB Plex library, our STAT4 build's own bare
`ANALYZE` took 15.980 s against vendor 8.278 s and 8.409 s, and with STAT4
sampling off 8.290 s and 7.286 s (measured on a SQLite 3.53.3 build). The
opt-in rewrite removes this cost for operators who enable it. Alternatives that
lost: `PRAGMA optimize` re-analyzes any table that moved tenfold, so the stall
returns at unpredictable times; turning STAT4 sampling off for the app's
`ANALYZE` erases maintenance's stored STAT4 rows, because a bare `ANALYZE`
clears every stat table first; `ANALYZE sqlite_stat1` (the fork's form) is
unqualified, so an attached schema named `sqlite_stat1` gets a real analysis,
and a STAT1-only database reloads without ever seeding STAT4.

### Eligibility

The matcher recognizes one closed grammar over the bytes before the scanned
length, with ASCII case-insensitive keywords:

```
stmt := WS* "ANALYZE" ( WS+ "main" )? WS* ( ";" WS* )? END
WS   := ' ' | '\t' | '\n' | '\f' | '\r'
```

The statement end is the offset just after `;` when present, else the scanned
length; it becomes the source length passed to the shared commit helper, so the
tail pointer equals the native tail. Anything else falls to native prepare:
`ANALYZE; <more SQL>`, comments, quoted or bracketed `main`, any other target,
`EXPLAIN`, `\v`, NUL or any other byte before the end.

After a grammar match, in this order and each before any allocation:

1. The input length (`strlen` for a negative `nByte`, else `nByte`) is at most
   `sqlite3_limit(db, SQLITE_LIMIT_SQL_LENGTH, -1)`. Native rejects an
   over-limit input with `SQLITE_TOOBIG` while the 25-byte replacement would
   prepare, so over-limit input stays native.
2. The prepare is not inside runtime optimize (`runtime_optimize_in_progress()`
   is 0). Runtime optimize FULL execs `ANALYZE main;` on the application's own
   connection; that statement is never rewritten.
3. For the bare form, no database is attached (`sqlite3_db_name(db, 2)` is
   NULL). A bare `ANALYZE` with an attached database stays native, because
   native analyzes every attached schema. `ANALYZE main` is eligible either
   way.

### Prepare-Time Contract

The attached-database rule and every other check run at prepare. SQLite's
automatic reprepare recompiles the stored statement text, which is the
replacement. Two orders change the outcome after a successful prepare:

- Bare `analyze` prepared with `main` alone, then `ATTACH` plus a schema
  change before the step: the statement still returns `SQLITE_DONE`, but the
  attached database receives no statistics, where native would create them.
- `DROP TABLE main.sqlite_stat4` between prepare and step: native returns
  `SQLITE_DONE`; the replacement returns an error, "no such table:
  main.sqlite_stat4".

"Fails open" for this family means at prepare, as for the other families whose
candidates name objects that can be dropped. PMS runs its statement as a SOCI
once-statement, prepared and stepped together, so either order needs another
thread on the same connection.

### Shadow Mode and Census

The shared commit point applies shadow mode: with
`SQLITE3_DISABLE_SHADOW_MODE=0` the candidate is verified, a sampled
`rewrite_shadowed` record with `mode=analyze+stats_reload` is logged, the
candidate is finalized, and the original SQL prepares. The mode is not
index-missing eligible.

The rewrite ships off. Before anyone enables it, run this census on a copy of
the library under the exact name `com.plexapp.plugins.library.db` in a target
path, on a tuple whose artifact status is `shadow_eligible`:

0. Find the trigger first. Read the vendor log lines before a `Database
   analyze: starting analyze (all tables)` line for the task that issued it.
1. Start PMS on the copy with `SQLITE3_DISABLE_SHADOW_MODE=0` and
   `SQLITE3_DISABLE_PLEX_APP_ANALYZE_REWRITE=0`, slow-query tracking on (the
   default), and PMS's `EnableDatabaseTrace` preference off. PMS registers its
   own `sqlite3_trace_v2` callback when that preference is set, which replaces
   the library callback that drives both `slow_query` and STMT trace. Confirm
   coverage by seeing any `slow_query` or STMT record from the library
   connection. A `shadow_eligible` tuple installs the mod only with literal
   `SQLITE3_DISABLE_SHADOW_MODE=0`; on a `supported` tuple the mod writes `1`
   into the s6 container environment before services start, the replacement
   would run for real, and no shadow record would appear. Before reading any
   census output, confirm the mod installed (an `event=installed` or
   `event=skip-already-current` line from the mod's swap phase in the mod log)
   and that the s6 container environment value of
   `SQLITE3_DISABLE_SHADOW_MODE` that PMS starts with is literal `0`; on any
   other value, a missing install, or a different status, stop.
2. Collect positive evidence only:
   - The rewrite matches PMS's statement: at least one `rewrite_shadowed`
     record with `mode=analyze+stats_reload` on the library database.
   - Frequency and native cost: `slow_query` records on the library database
     whose `sql=` matches `^\s*analyze` case-insensitively (shadow runs the
     original natively; the threshold is 500 ms).
   - A missing STAT4 table shows as `rewrite_skipped
     reason=rewritten_prepare_failed` for the mode.
   - Any other native `analyze` with no shadow record has an unknown cause
     (attached database, sampling, or coverage). Shadow records are sampled per
     connection (first, every 1024th, first-seen correlation key), so their
     absence proves nothing.
3. Time the candidate. Stop PMS and record the SHA-256 of
   `/usr/lib/plexmediaserver/lib/libsqlite3.so`. Time the literal
   `ANALYZE main.sqlite_stat4` through the `Plex SQLite` binary inside the
   census container, which loads that library, the only Plex replacement
   target. Before timing, confirm the binary loads the shipped library:
   `PRAGMA compile_options` through it lists `ENABLE_STAT4` (the vendor library
   has no STAT4), and the SHA-256 equals the installed artifact's. The release
   static CLI is a different artifact and is not used for this timing. The
   literal needs no gate and cannot time a native statement by mistake.

The operator decides activation from these numbers; no numeric threshold for
"significantly faster" exists.

## Emby FTS Search Rewrite

`src/emby_fts_rewrite.c` is compiled into both shared-library variants. The
FTS search rewrite is opt-out and default-on: literal
`SQLITE3_DISABLE_EMBY_FTS_REWRITE=1` disables the rewrite; unset, literal `0`,
and every other value enable it. The env result is cached once per process.

Runtime eligibility requires the main database filename to have exact basename
`library.db`. This excludes Plex, Jellyfin, in-memory, temporary, and
non-target database handles even when the env gate is enabled.

The matcher validates a single statement, exactly one `fts_search9 MATCH`
parameter site, no embedded NUL in the scanned SQL, and the current Emby
membership-materialization byte shape with numeric list slots. It rejects
duplicate anchors, semicolons, multi-statement inputs, over-cap slots,
non-numeric slots, and SQL drift.

On a match, the helper performs one atomic rewrite:

- Wrap the MATCH right-hand side with `dshadow_emby_fts_rewrite(...)`.
- Replace the inline membership `IN` branches with correlated `EXISTS` arms.

The scalar function registers per connection when no same-name function already
exists. It is deterministic, direct-only, and guarded by an ownership canary.
The scalar rewrites only flat uppercase `OR` chains of quoted trailing-prefix
atoms into `AND`; unsupported values, NULL, non-text values, and parser doubt
return the original value unchanged. An atom is `("word"*)`; the word holds no
space, parenthesis, star, or quote, and its bytes at `0x80` and above must form
valid UTF-8 (invalid UTF-8 keeps the whole input as Emby sent it). The scalar
then asks FTS5's `unicode61` tokenizer, created with Emby's own arguments
(`remove_diacritics 2`), how many tokens each atom yields, and drops the atoms
with none (an emoji or a punctuation-only word). If fewer than two atoms
remain, the input passes through unchanged; otherwise the remaining atoms are
joined with `AND`. One tokenizer per connection lives in its own clientdata
key; its destructor deletes the tokenizer and frees the holder when the
connection closes. A failure that cannot change (no FTS5 API, an old API
version, a tokenizer that cannot be created) passes the input through unchanged
and is cached on the connection, so it is not retried per call. A call that is
cancelled or runs out of memory, whether while creating the tokenizer or inside
`xTokenize`, passes only that one search through unchanged; the next search on
the connection tries again.

### All-Words Wrap

The wrap applies the scalar to any Emby statement with one bare
`fts_search9 match <param>` site, not only the membership shape above. It lives
in the slow-path commit point of `emby_slow_rewrite_prepare`, governed by the
same FTS knob; the fan-out, dashboard, and person-list knobs still govern their
own edits. The base is the family candidate when one was built (People,
links-search, and person-list candidates copy the match site verbatim), else
the original text. If the base holds exactly one bare site, the combined text
wraps that parameter as `dshadow_emby_fts_rewrite(<param>)`. A base with no
site, two sites, or an already wrapped site commits without the wrap. The site
check, including its first-pass byte scan, compares `fts_search9` and `match`
without regard to ASCII case. A Latest candidate carries no match site.

The wrap is kept only if the combined statement prepares, its tail maps back to
the original, and `sqlite3_stmt_readonly` returns 1 on it. A bound `DELETE` or
a `WITH ... DELETE` that carries a match site therefore prepares its original
SQL, because the AND form would change which rows it deletes. A `WITH ...
SELECT` that carries one site is wrapped.

Fallback order, each step only after the one before fails: the combined
candidate; the family candidate alone, with its own fallback to the original;
the original SQL. A valid People, links, or person-list edit survives a failed
wrap. Each failed wrap step logs `event=rewrite_skipped target=emby
reason=<reason> mode=fts+all_words` with `scalar_unavailable`, `build_failed`,
`rewritten_prepare_failed`, `tail_mismatch`, or `not_readonly`; a base that
fails the one-site re-check logs nothing.

With shadow mode on, both records are `rewrite_shadowed` (the family record,
then `fts+all_words`) and the original SQL is prepared. Applied records follow
the same order. Exactly two commit points stay: this one and the
`fts+membership` path in `emby_fts_rewrite_prepare`, which already wraps and is
unchanged.

Misses and disabled paths call the downstream Plex rewrite helper unchanged.
Scalar collision, authorizer denial, ownership mismatch, allocation failure,
rewrite-build failure, rewritten-prepare failure, and tail mismatch all fail
open to the original SQL. Effective rewrites log the shared hybrid
first/every-1024th/new `rewrite_applied` schema with
`target=emby mode=fts+membership`; `reason=scalar_unavailable`,
`reason=build_failed`, `reason=rewritten_prepare_failed`, and
`reason=tail_mismatch` paths log
`event=rewrite_skipped target=emby reason=... mode=fts+membership`. L1/L2 list
mismatches log `event=slot_mismatch target=emby slot=L1_L2` while still
applying the validated rewrite.

## Emby Fan-Out Membership Rewrites

The Emby fan-out rewrite family is opt-out and default-on:
`SQLITE3_DISABLE_EMBY_FANOUT_REWRITE=1` disables it; unset, literal `0`, and
every other value enable it. It covers the complex-resume ancestor-EXISTS
splice and complex-resume watched/progress conjunct,
resume-simple, Similar-items, Browse-by-name, Favorites-first, People, Studios,
Type-29, and links-search fan-out statements. It is independent of
`SQLITE3_DISABLE_EMBY_FTS_REWRITE` and
`SQLITE3_DISABLE_AUTOPRAGMA`.

The dispatcher first requires a `WithAncestors` byte pre-gate, then validates a
single statement before trying the family matchers. The rewrites are
projection-agnostic membership replacements: `A.Id IN <membership CTE>` becomes
production-style correlated `EXISTS` arms, while projection, grouping,
ordering, collation text, `RANDOM()`, and LIMIT stay unchanged. Browse keeps
`ORDER BY A.SortName collate NATURALSORT ASC` byte-exact.
Complex resume emits the complex-resume ancestor-EXISTS splice and the
complex-resume watched/progress conjunct in one candidate. Resume-simple and
Similar-items emit the ancestor `EXISTS` splice.

Links-search accepts the one-level ItemLinks CTE and the exact two-level UNION
shape. The one-level form replaces the membership with one correlated
ItemLinks `EXISTS`. The two-level form requires numeric direct and indirect
type lists plus exactly one membership reference after the CTE, then replaces
that reference with a parenthesized OR of the one-level and two-level
correlated `EXISTS` arms. Slot, tail, or membership drift fails open through
the links-search capture-miss path.

Emby 4.10.3 changes two forms. People carries the type list between its
membership pre- and post-anchors; the rewrite emits one correlated `EXISTS`
over `ItemPeople2` joined to `MediaItems` that keeps the type list and probes
the ancestors per item. Links-search carries one inner `MediaItems` join,
byte-equal in both CTE levels; the rewrite copies that join into the one-level
and two-level `EXISTS` arms. The 4.9.x forms keep their existing rewrites.
Scalar-ancestor People and links forms and the simple `Type=2` links CTE keep
logging `capture_miss`.

All fan-out families fail open. Applied logs use the shared
first/every-1024th/new schema with `target=emby mode=fanout+<family>`.
Capture-gated fan-out structural drift logs the shared full raw-source record with
`event=rewrite_skipped target=emby reason=capture_miss mode=fanout+...`, a
first-failure `sub_reason`, length, and correlation, then prepares the original
SQL.

## Emby Person-List Rewrite

The 4.10.3 person list (person-items) names one person in both CTE copies and in
the outer join, and filters on the membership arm
`(A.Id in WithAncestors OR A.Id in WithItemLinkItemIds)` as a top-level `WHERE`
conjunct. SQLite prices an `IN (subquery)` at a fixed 25 rows, and with the
library's `sqlite_stat4` statistics the planner takes that guess, so the
unrewritten page is about five times slower than plain Emby. The rewrite turns the two membership terms into
correlated `EXISTS` probes over the CTEs, the fan-out family's form. Projection,
grouping, ordering, and LIMIT stay unchanged. See
`docs/adr/0002-person-list-rewrite-not-planner-patch.md`.

The family is opt-out and default-on: literal
`SQLITE3_DISABLE_EMBY_PERSON_LIST_REWRITE=1` disables it; unset, literal `0`,
and every other value enable it. It is independent of the FTS, fan-out, and
dashboard knobs and of `SQLITE3_DISABLE_AUTOPRAGMA`. It runs after the fan-out
matchers and before the dashboard matchers, under the same `WithAncestors`
pre-gate and single-statement check. The matcher stays silent unless the
statement carries the `ItemPeopleFilters` token, then requires matching
numeric type lists in both CTE copies, equal person ids at the three sites, and
the membership arm exactly once as a depth-0 `WHERE` conjunct: right after an
`AND`, and followed by an `AND`, `GROUP`, `HAVING`, `WINDOW`, `ORDER`, `LIMIT`,
`UNION`, `INTERSECT`, `EXCEPT`, `;`, or the end of the statement. Any other
following text (`IS NOT TRUE`, `IS FALSE`, `IS NULL`) declines, because those
operators tell NULL from false, which `IN` and `EXISTS` do not share. A capture miss
logs `reason=capture_miss mode=fanout+person_list` with `sub_reason` `links_cte`,
`links_shape`, `links_slot`, `outer_join`, `outer_person`, or `membership`.
Applied and shadow records use `target=emby mode=fanout+person_list`.

## Emby Dashboard Latest Rewrites

The dashboard rewrites are opt-in: literal
`SQLITE3_DISABLE_EMBY_DASHBOARD_REWRITE=0` enables all three; unset, literal `1`, and
every other value disable all three dashboard families. They are independent of
FTS, FANOUT, and AUTOPRAGMA. Episodes-Latest and movies-Latest require a literal
user id and accept either a canonical literal LIMIT from `1` through `32` or
one bare anonymous `?` in the LIMIT slot. Mixed-Latest accepts a literal or one
bare `?` at both its user-id and LIMIT slots. Every family rejects numbered or
named parameters and parameters outside the admitted slots.

The matchers accept exactly one ancestor CTE grammar: the list form
`AncestorId in (<integers>) )select` or the scalar form with either a
nonnegative decimal integer or exact `-1` in
`AncestorId=<integer> )select`. The scalar form has one closing parenthesis;
the list form retains its list-closing plus CTE-closing pair. Mixed, duplicate,
bound, other signed, expression, whitespace-split, nonnumeric, or mismatched
anchor pairs fail open. Captured ancestor bytes must also use canonical JSON
decimal spelling: `0` and scalar `-1` remain valid, while a multi-digit value
with a leading zero fails open before candidate construction. A positively
detected unsupported bind emits `reason=out_of_scope sub_reason=bind`; a parsed
literal limit outside `1..32` emits
`reason=out_of_scope sub_reason=limit_unsupported`. Limit parse failure remains
`reason=capture_miss sub_reason=limit`. Generated SQL renders either validated
source form as `AncestorId IN (<captured slot>)`.

Each Latest matcher accepts the 4.9.x tail and the Emby 4.10.3 tail, each
whole. The 4.10.3 played filter is
`(UserDatas.Played=0 or UserDatas.Played is null)`, which selects the same rows
as `Coalesce(UserDatas.played, 0)=0`, and the movies groups order by
`MAX(A.DateCreated)`. The generated statements keep the group key and output
contract; the existence probes against `AncestorIds2` carry `LIMIT 1`, so each
probe stops at the first matching ancestor row. A group key the vendor does not
use (for example `Type IN (8,5)` grouped by `PresentationUniqueKey`) keeps
declining.

The mixed matcher is list-only and requires the exact discriminator
`where A.Type in (8,5) `, the captured 19-column projection, the shared Latest
FROM anchor, and the exact played/group/MAX/LIMIT tail. Literal user ids are
unsigned decimals, and literal LIMIT follows the shared `1..32` contract.
Either slot can instead be one bare `?`. The generated args carriers preserve
anonymous parameter count and source order without duplicating parameters.

`emby_match_episodes_latest` first requires exact Type=8. It emits mode
`dashboard+episodes_latest` and the three-step count, walk/aggregate, and seek
statement. The walk uses `idx_dshadow_emby_latest_episodes_dcn_gk`; the seek
uses `idx_dshadow_emby_latest_gk_dc`. The paired readiness gate requires both
named `MediaItems` indexes to have the exact `sqlite_master.sql` definitions
published by maintenance. The count switches at `20000` matching ancestor
rows. The date-first walk examines at most `20000` rows; if it cannot produce
the requested groups, the aggregate path completes the group list. The seek
chooses the newest non-NULL `DateCreated` and then the lower `Id`. A missing or
same-name definition-mismatched index fails open before candidate preparation
and prepares the original SQL through the sampled `reason=index_missing` path.
It rejects `over`, `LastWatchedEpisodes`, series-browse ordering/collation, and
unsafe projections before copying the validated projection verbatim into the
owned outer SELECT.

`emby_match_movies_latest` first requires exact Type=5 and the guarded played
tail. Before the capture boundary it silently rejects `over` and
`LastWatchedEpisodes`, matching the Episodes guard posture. It captures the
outer projection structurally instead of requiring one fixed column list:
empty or over-cap spans, `WithAncestors`, parentheses, aggregate/window
identifiers, and bare `*` fail open; accepted projection bytes are copied
verbatim into the owned outer SELECT. It emits mode
`dashboard+movies_latest` and the same three-step statement with
`PresentationUniqueKey` as its group key. The walk uses
`idx_dshadow_emby_latest_movies_dcn_puk`; the seek uses
`idx_dshadow_emby_latest_movies_puk_dc_cover`. The seek keeps the measured
partial sorter for the final `Id` tie-break. It chooses the newest non-NULL
`DateCreated`, then lower `Id`, while preserving the vendor query's grouped row
contract. A
no-guard statement is matcher-non-applying: Type=5 passes, the
guarded tail misses, `capture_miss` logs when observability is enabled, and the
original statement prepares.

`emby_match_mixed_latest` runs after Episodes-Latest and movies-Latest under the
same cached DASHBOARD gate. It emits `dashboard+mixed_latest` and uses the
mixed-Latest date-first/group-first index pair:
outer `idx_dshadow_emby_latest_mixed_dcn_gk` and inner
`idx_dshadow_emby_latest_mixed_gk_dc`, both exact partial indexes with
`WHERE Type IN (8,5)`. Its count, walk/aggregate, and seek stages group on
`coalesce(SeriesPresentationUniqueKey, PresentationUniqueKey)` across both
types. They rank non-NULL dates first, choose lower `Id` within a date tie, and
use `gk` as the final group ordering key. It silently rejects sibling `over`,
`LastWatchedEpisodes`, favorite, premiere-date, NATURALSORT, RANDOM, and OFFSET
shapes before capture. After rewritten prepare, every Latest family requires
an end-mapped tail, its exact anonymous bind count and names, its captured
result-column count, and exactly one occurrence of each forced index name.
Every failure finalizes the partial candidate and prepares the original once.

Each walk's `head2` CTE forces its family-specific date-first index, orders by
`(DateCreated IS NULL) ASC`, `DateCreated DESC`, group key ASC, then `Id ASC`,
and caps input at `20000` rows. The walk-group arm currently obtains group order
by consuming that stream through `SELECT DISTINCT H.gk` without a separate
`ORDER BY`. The observed `USE TEMP B-TREE FOR DISTINCT` plan node is an
implementation detail, not an SQL ordering guarantee.

Literal candidates place the requested LIMIT in the walk-group, decision,
aggregate, ranked, and final positions. Bound-LIMIT candidates carry one
`BETWEEN 1 AND 32` predicate, use constant `LIMIT 32` only for the ranked seek,
and wrap the reconstructed vendor statement as the second `UNION ALL` arm.
For values outside `1..32`, including NULL, the bare aggregate in `s1` yields
exactly one row with `c = 0`, while `s2`, `dec`, and `ranked` yield no rows.
`head2` has a zero cap, `ids` receives `[]`, and only the vendor arm reads
application tables in the same prepared statement.

Sibling Type traffic is an unlogged clean miss, so none of the three families produces a
cross-family capture miss. Missing indexes, same-name definition mismatches,
probe errors, build/allocation failure, candidate prepare failure, and tail
mismatch fail open to original SQL. Missing-index and definition-mismatch
records use `reason=index_missing` with process-global first/every-1024th
counters per dashboard mode; `db=` identifies the emitted exemplar rather than
every handle. Probe errors remain unsuppressed. Episodes requires its exact
Type=8 index pair, movies requires its exact Type=5 index pair, and mixed
requires its exact mixed-Latest date-first/group-first index pair definitions
to prepare the corresponding three-step candidate.
DateCreated storage class is not an enablement
condition because the templates use only native comparison and ordering with no
cast, arithmetic, or coercion.
