# Smoke Tests

Part of the [Repository Architecture index](../architecture.md).

## Smoke Tests

### `auto_extension_smoke`

`tests/auto_extension_smoke.c` links against the just-built library inside the
library Docker image.

It proves:

- Plex, Emby, and legacy JF-style database filenames hit the filter.
- A non-target filename misses the filter.
- Literal kill-switch value `1` disables tuning.
- A non-`1` kill-switch value does not disable tuning.
- Read-only opens skip tuning.
- Overlong paths that truncate inside the filter buffer miss the filter instead
  of receiving PRAGMA tuning.
- Constructor-only `SQLITE_CONFIG_SORTERREF_SIZE` and `SQLITE_CONFIG_PMASZ`
  both report `SQLITE_OK` before first SQLite initialization.
- Observable PRAGMA values match the active and disabled profiles.
- Setup and SQLite API failures print concrete diagnostics.

The smoke checks `busy_timeout`, `cache_size`, `mmap_size`,
`wal_autocheckpoint`, `journal_size_limit`, `threads`, and `temp_store` where
SQLite exposes useful runtime state.

Execution points:

- Generic library Docker build.
- Plex library Docker build with Plex ICU paths in the loader environment.

### `runtime_optimize_smoke`

`tests/runtime_optimize_smoke.c` links against the just-built library inside the
library Docker image.

It proves:

- Eligible target close and inline boundaries run bounded runtime optimize.
- FULL writes STAT1 and STAT4 rows; LIMITED writes STAT1 and STAT4 rows when
  optimize analyzes stale or missing tables.
- Inline optimize fires from `sqlite3_step` DONE and `sqlite3_reset` OK before
  connection close when the trigger is a fast plain read; directly finalized
  statements pass NULL identity and are close-backstop only.
- `analysis_limit`, `busy_timeout`, the application progress handler, and the
  caller-visible error state are restored after inline optimize success and
  failure.
- Caller-visible connection error state is preserved after a swallowed inline
  optimize failure.
- Runtime optimize re-entrancy is blocked.
- A busy peer cursor suppresses inline optimize for that attempt, emits one
  throttled `event=optimize_skipped reason=busy_peer`, and re-arms the connection-local
  hot skip so repeated blocked attempts re-scan no more than once per re-arm interval.
- Missing ICU collation failures are swallowed, back off briefly, and do not
  cadence-stamp success.
- Non-target paths do not run runtime optimize.
- `SQLITE3_DISABLE_RUNTIME_OPTIMIZE=0` enables runtime optimize.
- Unset `SQLITE3_DISABLE_RUNTIME_OPTIMIZE`, literal `1`, and every other value
  disable runtime optimize.
- `SQLITE3_DISABLE_AUTOPRAGMA=1` also disables runtime optimize.
- Readonly/immutable target opens skip runtime optimize.
- Non-autocommit target closes skip runtime optimize.
- `sqlite3_close` with an open statement still returns `SQLITE_BUSY` and skips
  runtime optimize.
- `sqlite3_close_v2` with an open statement still enters the native zombie path
  and skips runtime optimize.
- Inline runtime optimize defers to close when the triggering statement is not a
  provably fast plain read, including telemetry-off, write, transaction-control,
  and unclassifiable finalized-statement paths.
- Runtime optimize's own statements are suppressed from STMT trace and
  slow-query logs.
- Runtime optimize FULL's `ANALYZE main;` is never rewritten by the opt-in Plex
  app ANALYZE rewrite (`app-analyze-full-exemption`, ICU build only; the generic
  build prints an explicit `ENABLE_ICU=0` skip). On a stale-statistics fixture
  at the Plex library basename, the app's bare `ANALYZE` first runs as the
  rewritten reload and keeps the stale statistics, then FULL at close refreshes
  them: a fresh connection reads the grown row count and a changed STAT4 digest.
- The per-path cadence suppresses immediate repeated successful target attempts.
- Runtime optimize still works after `sqlite3_shutdown()` and a later reopen.

Execution points:

- Generic library Docker build.
- Plex library Docker build with Plex ICU paths in the loader environment.

### `stmt_trace_smoke`

`tests/stmt_trace_smoke.c` links against the just-built library inside both
library Docker images.

It proves:

- STMT trace remains default-off and requires literal
  `SQLITE3_DISABLE_STMT_TRACE=0`.
- Enabled STMT trace logs the first callback, every 1024th callback, and each
  first-seen `corr` shape on other counts within a bounded per-connection set,
  using `sample=first`, `sample=periodic`, and `sample=new` with `count`,
  `sql_len`, and `corr` fields.
- Literal `SQLITE3_DISABLE_STMT_TRACE_SAMPLING=1` logs every enabled STMT
  callback and never enables STMT trace by itself.
- Capture-miss logging includes full uncapped source SQL on the allocated
  low-volume path and emits a bounded `...[TRUNC]` fallback when allocation
  fails.
- Rewrite-miss sampling observes the first shape before scheduling, emits
  first/new/every-1024th records, collapses GUID literals and same-type literal
  list cardinality, preserves exact parameter-token forms, and degrades to
  fewer records on lexer/set failure and the master gate.
- Catalogue-derived, delimited
  `event=rewrite_applied target=<target> mode=<mode> db=` matching covers all
  15 registered modes. The A/A/B/B sequence proves count-1 correlation is
  observed before schedule selection, and two fake connections prove applied
  counters reset per connection.
- Signed invalid ids suppress requested records without allocation,
  clientdata, counter, or correlation work. The negative-first child keeps
  allocator/clientdata failures armed through all invalid probes, calls
  `reset_fault_state()` exactly once before valid probes, and asserts the sole
  diagnostic needle
  ` observability event=obs_mode_unregistered mode_id=-1 site=rewrite_applied`.
  Separate children prove invalid-reason-first miss validation, master-disable
  silence, and registered ineligible index suppression.

### Shared rewrite-smoke harness

`tests/rewrite_smoke_harness.h` is the header-only runner shared by
`plex_fts_rewrite_smoke`, `emby_fts_rewrite_smoke`, and
`emby_fts_rewrite_direct_test`. Each suite supplies its open, base-seed,
setup-profile, failure, and raw prepare callbacks. The raw prepare seam maps
legacy, v2, and v3 prepare kinds to public SQLite calls in linked builds and to
the guarded Emby engine seam in the direct build.

Each suite has one ordered `rsh_run_spec` registry for parent iteration and
`--child` lookup. Run rows select the Plex-linked, Emby-linked, or Emby-direct
build, fork or exec processing, complete pre-load environment assignments,
optional exceptional post-load assignments, scalar and bounded matrix phases,
stderr capture, post-close assertions, and PASS/SKIP text. The runner validates
the registry, applies environment only in children, creates and cleans
PID-scoped roots, opens/seeds/closes declared database roles and sidecars, and
owns per-cell setup and `ANALYZE`. The suite files and shared header contain
only the native registry execution path: every row uses complete pre-load
validation, and all legacy suite dispatch and prepare scaffolding is revoked.

Custom assertion adapters receive immutable case data plus already-open
handles. They may prepare, bind, step, finalize, manage connection-local fault
state, and assert; environment, paths, open/close, process creation, seed/setup,
capture, and cleanup remain runner-owned. `tests/check_custom_adapter_guard.sh`
scans test C/header sources, requires every `.assert_custom` assignment to use
the `rsh_custom_adapter_` prefix, and rejects lifecycle API references in those
adapter bodies. Its planted-`setenv` negative demonstration must fail before the
clean-tree check can pass. CI runs the guard in `preflight`, and
`tests/check_pin_alignment.sh` pins that workflow invocation.

Contract-parity cases require candidate SQL to differ from source SQL by
default. Setting `shadow_expects_original_sql` requires exact source-SQL
identity instead, while retaining expected-SQL, tail, statement-step, row,
and minimum-row assertions. The Plex and Emby shadow phases use this arm to
compare original result rows between separate vendor and candidate databases.

### `plex_fts_rewrite_smoke`

`tests/plex_fts_rewrite_smoke.c` supplies the Plex-linked suite and native run,
phase, matrix, and case registry used in generic/Plex library Docker builds.

It proves:

- ICU-only FTS rewrite enablement.
- FTS opt-out env behavior: default-enabled, literal `1` disabled, non-`1`
  enabled, and exact-path negatives.
- GUID-LIKE opt-in env behavior: literal `0` enabled, unset, literal `1`, and
  non-`0` disabled. The fixed skeleton rewrites canonical `:1`/`:2`, production
  `:C1`/`:C2`, numbered `?1`/`?2`, `@pattern`/`@limit`, and
  `$pattern`/`$limit` forms by reusing the pattern token; a bare anonymous `?`
  at either slot prepares the original SQL, and accepted forms retain the
  two-bind/one-column contract.
- On-Deck opt-in env behavior: literal `0` enabled, unset, literal `1`, and
  non-`0` disabled.
- App-ANALYZE opt-in env behavior (`app-analyze-env-unset`,
  `-env-one-disabled`, `-env-garbage-disabled`, `-env-zero-enabled`): literal
  `0` enables, unset, literal `1`, and every other value disable. Phases check
  the statements run and the stored STAT1 and STAT4 rows after each.
- App-ANALYZE grammar (`app-analyze-grammar`): 67 input rows over all
  three UTF-8 prepare entries and the `nByte` modes -1, length, and length plus
  one. Each row compares `sqlite3_sql` and the tail offset against native
  prepare of the same bytes on a non-target connection; a 263-byte padded
  `ANALYZE` under `SQLITE_LIMIT_SQL_LENGTH=128` stays native
  (`SQLITE_TOOBIG`) while the 7-byte form is rewritten.
- App-ANALYZE fallback and attached-database behavior (`app-analyze-fallback`,
  `app-analyze-attached`): a fresh database and a STAT1-only database fall back
  to native `ANALYZE` and get statistics; bare `ANALYZE` with an attached
  database prepares natively, while `ANALYZE main` with one is rewritten.
- App-ANALYZE shadow mode (`app-analyze-shadow-log`, ICU only): the statement
  runs natively, refreshes the statistics, and logs a
  `rewrite_shadowed` record with `mode=analyze+stats_reload`.
- taggings opt-out env behavior: unset, literal `0`, and non-`1` enabled;
  literal `1` disabled.
- On-Deck Variant B threshold rewriting with the common On-Deck opt-in enabled.
- three UTF-8 prepare entries with `nByte`/NUL and `pzTail == NULL`.
- quoted-string/`?` RHS.
- FTS scope/clause/RHS-continuation negatives.
- taggings membership same-SELECT-block guards, FTS-shape exclusion, index gate,
  and duplicate/bound/string tag-id negatives.
- On-Deck Variant A id-list and Variant B literal-threshold exact-shape guards,
  section/account bind combinations, cross-product and invalid-threshold
  negatives, g2 index gate, duplicate ID preservation, fail-open paths, and
  deterministic ranked-subquery output. The Variant A production form with
  bare `library_section_id=?` has a raw/expected byte-exact emitted-SQL fixture
  pair under `tests/fixtures/plex-fts-rewrite/`.
- Full capture-miss source SQL, `sub_reason`, length/correlation fields,
  early-miss silence, the verbatim 1075-byte per-GUID `out_of_scope` fixture,
  near-miss fallback to `capture_miss`, distinct parameter-form shapes, hybrid
  `sample=first|periodic|new` applied records with full SQL fields, applied-SQL
  suppression, and process-global taggings `index_missing` sampling.
- The Plex ICU image runs a real GUID-LIKE applied-sampling exec child against
  two separately seeded target connections. Each performs 1025 prepares and
  must return the rewritten SQL; the combined log has exactly two first and two
  periodic `mode=guid+like-null` records, with no new or unscheduled counts.
  The generic image prints an explicit `ENABLE_ICU=0` skip.
- prepare-denial fail-open.
- grouped-digest row identity.
- `plex-fts-contract` full vendor/candidate membership and cardinality parity,
  accepting only the exact `{10,11}` row-order permutation left unspecified by
  the SQL's tied `count(*)` ordering.

### `emby_fts_rewrite_smoke`

`tests/emby_fts_rewrite_smoke.c` supplies separate linked and direct prepare
seams plus one native registry whose build masks select the applicable rows. It
runs in generic/Plex library Docker builds.
The Dockerfile also builds `emby_fts_rewrite_direct_test` by linking the smoke
directly with `src/emby_fts_rewrite.c`, `src/fts_lex.c`, and the pristine
amalgamation. Its isolated direct-test block provides typed no-op miss,
index-missing, applied, and skipped observability seams; `obs_logf` remains for
the L1/L2 mismatch path.

It proves:

- FTS rewrite default-on behavior: unset, literal `0`, and garbage values
  enable; literal `1` disables.
- FANOUT default-on behavior, literal-`1` opt-out, and enabled Browse-by-name,
  Favorites-first, the complex-resume ancestor-EXISTS splice and
  complex-resume watched/progress conjunct, resume-simple, Similar-items,
  People, Studios, Type-29, and links-search rewrites. Links-search covers both
  the one-level and exact two-level ItemLinks forms, malformed type slots,
  duplicate membership, duplicate-link/NULL/no-hit fixtures, and ordered
  type-tagged row parity.
- DASHBOARD default-off behavior and literal-0 Episodes-Latest, movies-Latest,
  and mixed-Latest three-step count, walk/aggregate, and seek behavior. The
  suite covers literal LIMIT `1..32`, bound `1`, `32`, `33`, `0`, `-1`, and
  NULL, same-statement vendor fallback, canonical JSON-decimal canaries, and
  literal versus bound ranked caps. Mixed coverage includes the exact
  19-column list form, all literal/bare-`?` user and LIMIT combinations,
  anonymous parameter order,
  Type/guard/grammar/projection negatives, zero disabled/clean-miss probes,
  forced-index and 19-column acceptance, and tie-free full typed-byte identity
  before and after `ANALYZE`. One mixed Type negative (`A.Type=8`) is asserted
  as an exact Episodes-Latest rewrite, never the mixed one. In the bind matrix,
  the two bare-`?` LIMIT cells (Episodes and movies) are asserted as exact
  bound rewrites; every other bind cell stays a negative. The `AncestorIds2`
  fixture has the production shape (a `STRICT, without rowid` table keyed on
  `(ItemId, AncestorId)`), and the mixed-identity profile adds
  `idxAncestorIds2_1(AncestorId,ItemId)` and
  `idxAncestorIds2_2(ItemId,AncestorId)`.
  Structured EQP checks require `idxAncestorIds2_1`,
  family date-first walk, family group-first seek, final rowid lookup, DISTINCT
  sorter, no automatic index, and the movies-only last-term seek sorter. Its
  fixture separately exercises cross-type group
  collisions, equal-date lower-`Id`, NULL group keys, all-NULL dates,
  played/NULL/absent state, ancestor-invisible rows, and deterministic `gk`
  ordering across a LIMIT-boundary tie. Existing single-type coverage retains list and one-parenthesis
  nonnegative/exact-`-1`
  scalar ancestor forms, structural wide/compact projection preservation,
  movies `over` and `LastWatchedEpisodes` guards, LIMIT variation,
  bind/grammar/projection negatives, date-window/OFFSET and correlated
  random-image negatives, family Type clean misses, and zero cross-family
  capture misses.
- exact `library.db` target basename and non-target negatives.
- three UTF-8 prepare entries with `nByte`/NUL and tail handling.
- MATCH scalar insertion plus membership `EXISTS` rewrite for type and
  presentation shapes.
- scalar OR-to-AND behavior and unchanged fallback for unsupported expressions,
  NULL, integer, and blob values, in both builds.
- same-name scalar collision, authorizer-denied probe, and ownership replacement
  fail open.
- structural misses for fast-form input, duplicate MATCH sites, literal RHS
  outside direct-test mode, over-cap slots, ambiguous anchors, semicolon tails,
  and embedded NUL inputs.
- Episodes outer-missing, inner-missing, both-missing, malformed same-name
  outer/inner definitions, and probe-error fail-open; movies outer-missing,
  inner-missing, malformed same-name outer/inner definitions, and probe-error
  fail-open; canonical definitions apply and log `rewrite_applied`; native
  movies-index absence; capture-on-miss with full source SQL, `sub_reason`, and
  correlation; `out_of_scope` coverage for parsed unsupported limits and
  detected binds; hybrid first/periodic/new applied-record sampling; aggregate,
  window, bare-star, parenthesized-projection, series-browse, XB, UB, and direct
  candidate-error/partial-statement/wrong-tail coverage. Missing-index and
  definition-mismatch logs are sampled process-wide per mode while probe errors
  remain unsuppressed. Direct acceptance faults cover bind count, named binds,
  result-column count, and each forced index for all three Latest modes.
  No-guard is
  matcher-non-applying: Type=5 passes, guarded-tail miss logs capture_miss, and
  original SQL prepares.
- fixture canaries under `tests/fixtures/emby-fts-rewrite/`. With the FTS knob
  on, the `fast-exists`, `string-anchor-passthrough`,
  `comment-anchor-passthrough`, `fanout-people`, and `fanout-links-search`
  fixtures expect their `.wrapped.expected.sql` text (the source, or the family
  edit, with the one match parameter wrapped). The `fixture-canary-fts-off` run
  holds their twins with the FTS knob off: the pre-wrap bytes and zero wrappers.
- Emby 4.10.3 rows, each run in the linked and direct builds unless noted:
  Latest alternatives and the `LIMIT 1` seek (`latest-410-*-sql`,
  `latest-410-limits`, `latest-410-fix-b-c`, `latest-410-mixed-identity`,
  `latest-410-semantics`, `latest-limit-1-probes`, the VM-step ceilings
  `latest-410-vm-steps-*`, and the walk-order rows `latest-410-walk-order-*`);
  People and links-search forms
  (`fanout-410-sql`, `fanout-410-identity`); and the person list
  (`person-list-sql`, `person-list-identity`, `person-list-all-on`, and the
  knob rows `person-list-default`, `-zero`, `-one`, `-garbage`). The 4.10.3
  observability record row `latest-410-observability-logs` is linked-only; its
  twins are the `latest-410-*-sql` rows. The VM-step ceilings are 2x the shipped
  form's step count on a sparse-ancestor fixture (12 of 6000 episodes and of 6000
  movies sit under the ancestor) that carries the two production `AncestorIds2`
  indexes and runs no `ANALYZE`; they keep the date-first walk off for a sparse
  ancestor, and `latest-limit-1-probes` asserts the `LIMIT 1` text. The
  walk-order rows seed 20000 ancestor rows so the walk runs, with 30 groups whose
  key order differs from their date order, and require the groups the rewritten
  statement returns to equal an explicit `GROUP BY ... ORDER BY max(dc) DESC,
  gk LIMIT N`. The linked-only correlated-probe plan check
  (`latest_eqp_probes_correlated`) does not run in the direct build.
- the all-words wrap: scalar rows for ASCII, accented, Cyrillic, and CJK words,
  an emoji word and a punctuation-only word that are dropped, a single word
  that passes through, and invalid UTF-8 that passes through; `all-words-only`
  (FTS on, fan-out, dashboard, and person-list off) for a wrap-only search and a
  CTE-led search, and for a bound `DELETE` and a `WITH ... DELETE` that prepare
  their original SQL because the combined statement is not read-only. The
  linked-only `bound-delete-readonly` and `with-delete-readonly` rows have the
  direct twin `direct-all-words`, which also asserts the `not_readonly`,
  `rewritten_prepare_failed`, `tail_mismatch`, and `scalar_unavailable` skip
  reasons with mode `fts+all_words`, the fallback order (a failed wrap keeps the
  family edit, then the original), candidate and original prepare counts, an
  all-uppercase bound search that the wrap still takes, and the tokenizer
  failure paths on a connection of their own per row (a forced missing FTS5 API
  passes the input through and is cached for the connection; a forced
  `xTokenize` error or a transient creation failure passes that one call
  through, and a later call on the connection swaps). The scalar-collision row
  runs as `direct-all-words-collision` with fan-out, dashboard, and person-list
  off. `direct-shadow` adds a wrap-only and a composed statement. The linked
  `all-words-applied-logs` run requires two `rewrite_applied ... mode=fts+all_words`
  records (the wrap-only and the composed statement) and one
  `fanout+links_search` record. The linked shadow log row requires at least one
  `rewrite_shadowed ... mode=fts+all_words` record and two
  `reason=not_readonly mode=fts+all_words` skip records (the bound `DELETE` and
  the `WITH ... DELETE`); the observability rows (FTS off) require none.
- exact tracked-fixture Episodes SQL across literal LIMIT `1..32` plus an Episodes semantic
  fixture before and after full `ANALYZE`: singleton, distinct-date duplicate,
  equal-date lower-`Id` tie, mixed NULL/non-NULL dates, all-NULL dates, NULL
  group key, missing UserDatas, played zero/one, ancestor-invisible newer, and
  played newer cells. It checks one row per group, deterministic candidate ID
  order, full projected-row provenance, and vendor group/max-date grain.
- ordered all-column type-tagged byte identity between separate non-target
  vendor and indexed `library.db` candidate databases for the guarded
  movies-Latest three-step candidate 36/36
  literal cells, plus separate 36/36 no-guard
  original-SQL/tail passthrough. For guarded movies-Latest date-ordered
  three-step expanded regimes in both stat
  states, the vendor query executes and must return 20 rows; the candidate must
  return the exact ID sequence `9001,9002,9003,9004,9005,9006,9007,9008,9009,9010,9119,9101,9104,9107,9111,9112,9113,9118,9116,9108`,
  and every projected candidate cell must match that ID's fixture row.

### `config_after_dlopen_smoke`

`tests/config_after_dlopen_smoke.c` links against the just-built library inside
the library Docker image.

It proves:

- `SQLITE_CONFIG_MULTITHREAD` and `SQLITE_CONFIG_MEMSTATUS` still return
  `SQLITE_OK` after library load and before first intentional open.
- A target-matched first open still receives the active PRAGMA profile.
- Three fresh-process concurrent first opens, one per public open wrapper
  (`sqlite3_open`, `sqlite3_open_v2`, `sqlite3_open16`), all succeed and
  receive the active PRAGMA profile.

### `shutdown_reinit_smoke`

`tests/shutdown_reinit_smoke.c` links against the just-built library inside the
library Docker image.

It proves:

- A target-matched first open receives the active PRAGMA profile.
- After `sqlite3_shutdown()`, a later public open path re-registers the lazy
  auto-extension and receives the active PRAGMA profile again.

### Active Support-Window Lanes

`tools/ci/lib/support-window.sh` is the sole CI selector for active runtime
rows. It validates the eight-column curation file and returns both `supported`
and `shadow_eligible` rows with their status. Release output and support-image
digest recording consume the same helper output.

Direct Plex and Emby first-init lanes run for every active row. Supported rows
require no shadow announcement. Shadow-eligible rows set literal shadow `0`
and require one announcement. Their paired kill-switch lanes also set
`SQLITE3_DISABLE_OBSERVABILITY=1` and require no observability output. Plex ICU
smoke runs for every active Plex row.

Mod bake smoke records an expected and observed `(server_id, configuration)`
ledger and requires exact set equality. Supported rows run initial install and
two restart checks. One amd64-only group-owner lane also proves that an operator shadow
value of `0` becomes `1` before services. Shadow-eligible rows run a no-opt-in
untouched check, shadow install, and two shadow restarts. Each Plex shadow
process runs a real rewrite candidate, requires `rewrite_shadowed` plus original
STMT SQL, and rejects `rewrite_applied`. A same-database shadow-off control must
expose rewritten SQL before the shadow result counts toward coverage. The Emby
image has no SQL client that loads the mod's library, so each Emby shadow run
instead requires the `shadow-active` marker and a `rewrite_shadow_mode state=on`
record in its log slice, and rejects `rewrite_applied`.

### `icu_smoke`

`tests/icu_smoke.c` exists for the Plex variant.

It proves:

- `icu_load_collation()` is available.
- A root numeric ICU collation can be registered as `icu_root`.
- A query using `COLLATE icu_root` prepares and executes.
- The comparator path returns the expected row order for a small mixed-case
  dataset.

Execution points:

- In `docker-library/Dockerfile` against the ICU built inside the Docker image.
- In CI after Plex artifact extraction, mounted into the pinned Plex container
  and run under Plex's bundled runtime loader.

The bind-mount smoke exercises the same runtime closure as deployment: Plex's
bundled `ld-musl-*.so.1` loader resolves the produced library against Plex's
renamed ICU.

The CI stage also verifies that the smoke binary resolves `libsqlite3.so` to
the just-built artifact mounted at Plex's deployed library path rather than a
system library.

The CI runtime smoke derives the expected ICU major from the Plex compatibility
group and runs against the group's smoke server image from the support window.
The stage-2 step bind-mounts the extracted Plex artifacts into that container,
replacing `/usr/lib/plexmediaserver/lib/libsqlite3.so` for the smoke process and
mounting the extracted `icu_smoke` binary read-only. The smoke is invoked
through Plex's bundled `ld-musl-*.so.1` loader with Plex's library directory as
the loader path, so `libsqlite3.so` and Plex-renamed ICU resolution use the same
runtime closure as deployment.

### PMS first-init smoke

The CI PMS first-init smoke runs after Plex artifact extraction.

It proves the extracted Plex `libsqlite3.so` can replace PMS's runtime library
at `/usr/lib/plexmediaserver/lib/libsqlite3.so` and survive PMS first
initialization against a fresh `/config`.

The smoke runs for each active Plex server row. It starts PMS with the
extracted Plex library bind-mounted read-only over the deployed library path and
waits for readiness by probing TCP port 32400 for up to 90 seconds.

After readiness, the smoke copies
`com.plexapp.plugins.library.db` from PMS's config tree and verifies the runner
`sqlite3` can see at least 20 tables. The workflow prints full PMS logs and
fails when logs contain any of: `SQLITE_`, `database disk image is malformed`,
`Cannot create table`, `no such function`, `no such collation`, or
`Failed to open`.

The smoke sets `SQLITE3_DISABLE_STMT_TRACE=0` and requires observability marker
lines for an open wrapper and `SQLITE_TRACE_STMT`. Positive-mode logs must not
contain startup `sqlite3_config` operations returning `rc=21` (CI pattern:
`[sqlite3-builds-obs] .* sqlite3_config op=SQLITE_CONFIG_[A-Z0-9_]+ rc=21`).
A duplicate disabled-mode smoke starts PMS with
`SQLITE3_DISABLE_OBSERVABILITY=1` and fails if any
`[sqlite3-builds-obs]` line is emitted.


### Emby first-init smoke

The CI Emby first-init smoke runs after generic library artifact extraction.

It proves the extracted generic `libsqlite3.so` can replace Emby's bundled
runtime library at the per-server-id `target_sqlite` path derived from
`pins/runtime-baselines.tsv` and survive Emby first initialization against a
fresh `/config`.

The smoke runs for each active Emby server row. It starts Emby with the
extracted generic library bind-mounted read-only over the deployed library path
and waits for readiness by polling startup logs for the prefix-agnostic
`Sqlite version:` message for up to 90 seconds.

Before startup, the smoke fails if the pinned target path does not exist in the
selected image. After readiness, it verifies that the mounted target has the
same SHA-256 as the extracted artifact and that an `EmbyServer` process maps
that target. These checks prevent Docker from creating an unused bind-mount
destination while Emby continues with another bundled library.

After readiness, the smoke verifies the logged SQLite version equals the
workflow `SQLITE_VERSION_DOTTED`. It also prints Emby's logged SQLite compiler
options and verifies the
16 curated `compile_options` used by the tuned library are present, including
`SORTER_PMASZ=8192`. The workflow prints full Emby logs and fails when logs
contain the same bad-signal set as §PMS first-init smoke.

The smoke sets `SQLITE3_DISABLE_STMT_TRACE=0` and requires observability marker
lines for an open wrapper and `SQLITE_TRACE_STMT`. Positive-mode logs must not
contain startup `sqlite3_config` operations returning `rc=21` (CI pattern:
`[sqlite3-builds-obs] .* sqlite3_config op=SQLITE_CONFIG_[A-Z0-9_]+ rc=21`).
A duplicate disabled-mode smoke starts Emby with
`SQLITE3_DISABLE_OBSERVABILITY=1` and fails if any
`[sqlite3-builds-obs]` line is emitted.
