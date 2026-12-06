# sqlite3-builds

This repository builds tuned SQLite artifacts for media-server containers: a
static CLI, a generic shared library, a Plex shared library, LSIO Docker mod
images for Plex and Emby SQLite replacement, and planned-downtime maintenance
scripts.

Read docs/architecture.md first.

Project-specific guidance:

- The global kernel still applies; read `~/.claude/CLAUDE.md`.
- Treat `docs/architecture.md` as the current repository map for build, LSIO
  mod, smoke-test, and maintenance behavior.
- `docs/architecture.md` is a slim index linking to focused docs under `docs/architecture/` for build, rewrite-engine, observability, smoke-tests, lsio-mods, and maintenance.
- JF deployment is unsupported until a current binding design and validation
  plan land.
- Plex uses renamed ICU 69 runtime files. LSIO mod code MUST NOT replace,
  rename, move, delete, or overwrite `libicu*plex.so.69`; it may only read and
  verify them.
- Plex library replacement targets only
  `/usr/lib/plexmediaserver/lib/libsqlite3.so`.
- LSIO mods perform no runtime archive download or extraction. Common runtime
  command surface: `awk`, `chmod`, `chown`, `cp`, `grep`, `mkdir`, `mktemp`,
  `mv`, `rm`, `sed`, `sha256sum`, `stat`, `tr`, and `uname`; Plex patch additionally uses
  `dd`, `od`, and `printf`.
- Keep `LIBRARY_VARIANT=plex` limited to the Plex ICU build path.
- Keep SQLite pins aligned across wrapper, workflow, Dockerfiles, and
  `build/Build.sh`; keep the baked patched source-id literal in
  `scripts/optimize_media_servers.sh` aligned with `pins/versions.env`
  `SQLITE_SOURCE_ID`, enforced by `tests/check_pin_alignment.sh`; keep the
  SORTERREF and PMASZ compile defaults
  (`-DSQLITE_DEFAULT_SORTERREF_SIZE`, `-DSQLITE_SORTER_PMASZ` in
  `build/Build.sh`) aligned with their runtime `sqlite3_config` values in
  `src/auto_extension.c`, enforced by `tests/check_pin_alignment.sh`; keep ICU
  pins aligned across `.github/workflows/sqlite-build.yml` and
  `docker-library/Dockerfile`; keep `BASEIMAGE_UBUNTU`, `CMAKE_*`, and
  `UBUNTU_TOOLCHAIN_R_TEST_KEY_FINGERPRINT` aligned across
  `pins/versions.env`, `docker-build-base/Dockerfile`,
  `.github/workflows/base.yml`, `build/base_image_ref.sh`, and
  `tests/check_pin_alignment.sh`; keep `docker-library/Dockerfile`,
  `.github/workflows/sqlite-build.yml`, and `build/build_static_sqlite.sh`
  consuming `BASE_IMAGE` dynamically with no static generic base digest pin;
  keep `BASEIMAGE_ALPINE` = `ghcr.io/linuxserver/baseimage-alpine:3.24` and
  `GENERIC_GLIBC_MAX=2.27` aligned across `pins/versions.env`,
  `docker-cli/Dockerfile`, `docker-library/Dockerfile`, and
  `tests/check_pin_alignment.sh`; keep the `docker-library/Dockerfile` ICU and
  mimalloc dependency layers above all 19 project `COPY` lines; keep the
  `.github/workflows/sqlite-build.yml` GHCR `type=registry` cache contract
  (import the event ref and then the baseline ref; export the event ref only,
  gated on `CACHE_EXPORT_ENABLED` and `continue-on-error: true`; forbid
  `type=gha`) aligned with the hardcoded counts in
  `tests/check_pin_alignment.sh` (19 project `COPY` lines, 6 `Load version pins`
  steps, each of 3 cache scopes appearing twice, 3 baseline refs, and 6 event
  refs); keep the literal semantics for
  `SQLITE3_DISABLE_REWRITE_APPLIED_SQL` and
  `SQLITE3_DISABLE_STMT_TRACE_SAMPLING` aligned across their `src/*.c` owners,
  `docs/env-vars.md`, this file, and `tests/check_pin_alignment.sh`.
- Keep `src/rewrite_modes.h` as the only rewrite-mode catalogue. Producers pass
  exact signed `OBS_MODE_*` ids. Each catalogue row owns target, wire mode,
  positional logger label, and index-missing eligibility metadata; all mode
  counter extents use `OBS_MODE_COUNT`. Applied counters remain per connection;
  miss and index-missing counters remain process-global. Only Plex taggings,
  Plex On-Deck, Emby Episodes Latest, Emby movies Latest, and Emby mixed-Latest
  are index-missing eligible. Invalid ids suppress the requested record and can emit at most one
  process-wide `obs_mode_unregistered` diagnostic while observability is
  enabled.
- Keep runtime optimize opt-in: literal `SQLITE3_DISABLE_RUNTIME_OPTIMIZE=0`
  enables; unset, literal `1`, and every other value disable. Keep maintenance
  defaults exact: `PLEX_OPTIMIZE_API=0`. For configured Plex instances,
  `main()` derives internal STAT4 capability state from `GENERIC_SQLITE_BINARY`
  preflight; the Plex main-DB STAT4 pass runs only when that state is `1`.
- Keep Plex FTS rewrite opt-out (default-on in the Plex/ICU build): literal
  `SQLITE3_DISABLE_PLEX_FTS_REWRITE=1` disables; unset, literal `0`, and every
  other value enable -- matching the `SQLITE3_DISABLE_OBSERVABILITY`,
  `SQLITE3_DISABLE_SLOW_QUERY`, and `SQLITE3_DISABLE_AUTOPRAGMA` kill-switches.
  Keep Plex GUID-LIKE and On-Deck rewrites opt-in.
  `SQLITE3_DISABLE_PLEX_GUID_LIKE_REWRITE` (GUID LIKE NULL guard) enables on
  literal `0`; unset, literal `1`, and every other value disable. It fails open
  and is independent of `SQLITE3_DISABLE_AUTOPRAGMA` and
  `SQLITE3_DISABLE_PLEX_FTS_REWRITE`.
  Keep Plex taggings rewrite opt-out (default-on in the Plex/ICU build): literal
  `SQLITE3_DISABLE_PLEX_TAGGINGS_REWRITE=1` disables; unset, literal `0`, and
  every other value enable. It fails open and is independent of
  `SQLITE3_DISABLE_AUTOPRAGMA` and `SQLITE3_DISABLE_PLEX_FTS_REWRITE`.
  Keep Plex On-Deck rewrite semantics exact:
  `SQLITE3_DISABLE_PLEX_ONDECK_REWRITE` (On-Deck) enables on literal `0`;
  unset, literal `1`, and every other value disable. It fails open and is
  independent of `SQLITE3_DISABLE_AUTOPRAGMA` and
  `SQLITE3_DISABLE_PLEX_FTS_REWRITE`. The Plex On-Deck `viewed_at > <literal>`
  arm runs whenever `SQLITE3_DISABLE_PLEX_ONDECK_REWRITE=0` enables the base
  On-Deck rewrite.
  Keep Plex app-ANALYZE rewrite opt-in:
  `SQLITE3_DISABLE_PLEX_APP_ANALYZE_REWRITE` (bare `ANALYZE` or `ANALYZE main`
  on the Plex library DB to `ANALYZE main.sqlite_stat4`) enables on literal
  `0`; unset, literal `1`, and every other value disable. It fails open at
  prepare, is independent of `SQLITE3_DISABLE_AUTOPRAGMA` and
  `SQLITE3_DISABLE_PLEX_FTS_REWRITE`, never rewrites runtime optimize's own
  statements, and leaves bare `ANALYZE` native on a connection with an
  attached database at prepare.
  Keep rewrite-applied SQL text enabled by default: literal
  `SQLITE3_DISABLE_REWRITE_APPLIED_SQL=1` omits source and rewritten SQL text;
  unset, literal `0`, and every other value retain the text fields on every
  emitted `sample=first`, `sample=periodic`, and `sample=new` record. Applied
  rewrites use a per-connection/per-mode first-and-every-1024th sampler plus a
  bounded per-connection first-seen-`corr` set; enabled STMT trace uses the same
  hybrid shape with a per-connection callback count. Literal
  `SQLITE3_DISABLE_STMT_TRACE_SAMPLING=1` logs every enabled STMT callback;
  unset, literal `0`, and every other value retain hybrid sampling. A full or
  unavailable correlation set falls back to the 1024th sampler. If
  per-connection sampler state cannot be allocated or registered, known-mode
  `rewrite_applied` and STMT diagnostics are skipped; sampler failure never
  increases output. This sampling knob never enables STMT trace by itself.
  Keep `SQLITE3_DISABLE_SHADOW_MODE` opt-in: literal `0` enables shadow mode; unset, empty,
  literal `1`, and every other value disable it. An enabled rewrite family
  still matches and verifies its candidate, then emits sampled
  `rewrite_shadowed`, finalizes the candidate, and prepares original SQL at the
  shared Plex commit point or either Emby commit point. Shadow records use the
  applied sampler and SQL-text privacy control. Family controls, PRAGMA
  injection, runtime optimize, slow-query tracking, and STMT trace retain their
  own semantics. A `shadow_eligible` mod tuple installs only with literal `0`.
  A `supported` tuple overrides literal `0` to `1` in the s6 container
  environment before services; override failure leaves rewrites off. Disabled
  observability produces no census and cannot support promotion. Shadow mode
  bypasses no detector, target, artifact, ICU, pool-site, review, source-id, or
  SHA gate. Leaving shadow mode or demoting a tuple requires container
  recreation.
  Keep Emby FTS rewrite (`SQLITE3_DISABLE_EMBY_FTS_REWRITE`) opt-out (default-on
  in the Emby build): literal `1` disables; unset, literal `0`, and every other
  value enable. Keep Emby fan-out rewrite
  (`SQLITE3_DISABLE_EMBY_FANOUT_REWRITE`) opt-out (default-on in the Emby build):
  literal `1` disables; unset, literal `0`, and every other value enable. Keep
  the Emby dashboard knob opt-in:
  `SQLITE3_DISABLE_EMBY_DASHBOARD_REWRITE` (Episodes-Latest, movies-Latest, and
  mixed-Latest) enables on literal `0`; unset, literal `1`, and every other value disable.
  All three are fail-open and independent of `SQLITE3_DISABLE_AUTOPRAGMA`.
  Keep the Emby person-list rewrite opt-out (default-on in the Emby build):
  literal SQLITE3_DISABLE_EMBY_PERSON_LIST_REWRITE=1 disables; unset, literal 0,
  and every other value enable. It fails open and is independent of
  SQLITE3_DISABLE_AUTOPRAGMA and the other Emby knobs.
  Knob naming:
  `SQLITE3_DISABLE_<ENGINE>_<PURPOSE>_REWRITE`.
- Do not create or modify `AGENTS.md` here unless explicitly asked; the root
  convention is a symlink to this file.
