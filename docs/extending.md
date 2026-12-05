# Extending Runtime Support

This is the cold-start runbook for extending the implemented Plex and Emby
support window. Runtime code and CI are authoritative; this document names the
current edit surfaces and points to the reference docs that own field contracts
and SHA derivation.

Use:

- `docs/baked-pins-schema.md` for schema v4 row fields, validator reject rules,
  target-path rules, detector matching, curation status, moving image aliases,
  and digest provenance.
- `docs/runtime-baseline-derivation.md` for OCI extraction and SHA-256
  derivation.
- `docs/plex-pool-patch-derivation.md` for Plex ConnectionPool pool-site
  derivation and runtime patch semantics.

## Bump SQLite

Update the SQLite tuple in `pins/versions.env`: version, dotted version,
amalgamation URL and SHA3-256, full-source URL and SHA3-256, and
`SQLITE_SOURCE_ID`. Store the 84-byte `sqlite_source_id()` result in
`SQLITE_SOURCE_ID` with each space encoded as `%20`. The maintenance script
carries the NEW id, with spaces, as the baked `expected_source_id` literal in
`scripts/optimize_media_servers.sh`, which `tests/check_pin_alignment.sh`
requires to match the pin. The Plex phase reads the `source-id` row of the
rendered manifest, whose NEW value `tools/lsio-mod/render-lsio-mod-baked-pins.sh`
derives from this pin.

Add each new `SQLITE_API` symbol in the pinned `sqlite3.h` to the global
section of `build/libsqlite3-version-script.ld`. The library build fails before
compiling when the pinned `sqlite3.h` declares an `SQLITE_API` symbol the
script does not export.

Then refresh the amalgamation patch and config-count pins when the new source
requires it. Run `bash tests/check_pin_alignment.sh` before CI. The generic and
Plex library builds decode the pin and execute `SELECT sqlite_source_id()`
through each freshly built shared library, so CI rejects a stale or incorrect
source-id pin.

## Add A Version

Add a Plex or Emby server version in this order.

1. Add the eight-column `pins/runtime-support.tsv` row. Use
   `pending_pool_review` only while pool-site or review evidence is incomplete.
   Use `shadow_eligible` only after every static detector, target, artifact,
   ICU, pool-site, review, source-id, and SHA gate passes. Promote to
   `supported` only after the shadow census and live RAW-prepare matcher check
   pass.
   Gate: `tests/check_multi_version_pin_alignment.sh` validates the row shape,
   status, image, group, review reference, and source-id field.
2. Derive version-owned detector rows and `pre target_sqlite` rows with
   `docs/runtime-baseline-derivation.md`. Emby uses `-` in support column 8.
   A changed Emby target path must pass the existing versioned path regex and
   the smoke mount/load checks.
   Gate: `tests/check_multi_version_pin_alignment.sh` validates detector and
   pre-row completeness, while the first-init smoke validates the selected
   target mount and loaded library.
3. For Plex, derive one bundled source id per server. Prove exactly one
   occurrence in PMS and bundled `libsqlite3.so` on every architecture and
   equality across architectures. Write that 84-byte value in support column
   8.
   Gate: `tests/render_lsio_mod_baked_pins_test.sh` rejects a non-singleton PMS
   source-id match, and `tests/check_multi_version_pin_alignment.sh` validates
   the 84-byte source-id shape.
4. If Plex ICU bytes change, run linked-soname, data-symbol, and export-fit
   checks. Add exact version-owned `icu-runtime` rows whose image, path, group,
   soname, and SHA equal their matching `pre plex_icu_linked:<soname>` rows.
   Gate: `tests/check_multi_version_pin_alignment.sh` rejects any ICU and pre-row
   disagreement.
5. Derive each Plex pool site and record two independent approved reviews for
   the exact tuple.
   Gate: `tests/check_multi_version_pin_alignment.sh` validates site coverage
   and the two-reviewer evidence for each active tuple.
6. Render and stage the mod, then run the local gates. Run the shadow census
   and live RAW matcher check before promotion. Record promotion evidence in
   the commit that changes status to `supported`.
   Gate: the verifier block below validates rendering, staging inputs, manifest
   parsing, and selection. CI runs no shadow census or RAW matcher check; the
   operator runs them under "Shadow promotion procedure" in
   `docs/runbooks/slow-query-investigation.md`.
7. To leave shadow mode or demote a server, remove the setting or change the
   status and recreate the container. There is no in-place rollback.
   Gate: `tests/lsio_mod_shadow_phase_test.sh` validates the disabled and
   demoted paths, and the first-init smoke validates the recreated container.

Run the local verifier set before treating the version as eligible for CI:

```bash
PATH=/opt/homebrew/bin:$PATH /opt/homebrew/bin/bash tests/check_multi_version_pin_alignment.sh
PATH=/opt/homebrew/bin:$PATH /opt/homebrew/bin/bash tests/check_multi_version_pin_alignment_negative_test.sh
PATH=/opt/homebrew/bin:$PATH /opt/homebrew/bin/bash tests/render_lsio_mod_baked_pins_test.sh
PATH=/opt/homebrew/bin:$PATH /opt/homebrew/bin/bash tests/manifest_parser_test.sh
PATH=/opt/homebrew/bin:$PATH /opt/homebrew/bin/bash tests/selector_test.sh
PATH=/opt/homebrew/bin:$PATH /opt/homebrew/bin/bash tests/selector_accessors_test.sh
```

## Render And Stage A Local Mod

Use the host-runnable helpers directly when validating a local mod context from
already built library artifacts. The renderer consumes `pins/*.tsv` by default,
validates the artifact SHA against the supplied `SHA256SUMS`, and writes
`baked-pins.txt`; the stager copies the mod root, shared fragments, manifest,
and matching `libsqlite3.so` artifacts into a Docker context.

Example Emby render and stage flow:

```bash
tmpdir="$(mktemp -d)"
tag="2026.05.28-r1"
generated_at="2026-05-28T00:00:00Z"
arch="linux-x86_64-v3"
compat_group="generic"
artifact_path="release/library/libsqlite3.so"
artifact_name="sqlite-${tag}-library-generic-${arch}.so"
target_path="/app/emby/lib/libsqlite3.so.3.49.2"
sha256sums="${tmpdir}/SHA256SUMS"
pre_fragment="path/to/pre-fragment.txt"
baked_pins="${tmpdir}/baked-pins.txt"
staged="${tmpdir}/emby-mod"

artifact_sha="$(sha256sum "$artifact_path" | awk '{print $1}')"
printf '%s  %s\n' "$artifact_sha" "$artifact_name" > "$sha256sums"

tools/lsio-mod/render-lsio-mod-baked-pins.sh \
  --mod emby \
  --release-tag "$tag" \
  --generated-at "$generated_at" \
  --sha256sums "$sha256sums" \
  --pre-fragment "$pre_fragment" \
  --output "$baked_pins" \
  --artifact "${arch}:${compat_group}:${artifact_name}:${artifact_path}:${target_path}"

tools/lsio-mod/stage-lsio-mod.sh \
  --mod emby \
  --output-dir "$staged" \
  --baked-pins "$baked_pins" \
  --artifact "${arch}:${compat_group}:${artifact_path}"
```

The render helper accepts one or more `--artifact` values shaped as
`ARCH:COMPAT_GROUP:NAME:PATH:TARGET_PATH`; the stage helper accepts matching
`--artifact` values shaped as `ARCH:COMPAT_GROUP:SOURCE_PATH`. Set these
environment variables before rendering to use non-default pin sources or local
fixtures:

| Variable | Default |
|---|---|
| `RENDER_LSIO_MOD_RUNTIME_SUPPORT` | `pins/runtime-support.tsv` |
| `RENDER_LSIO_MOD_COMPAT_GROUPS` | `pins/library-compat-groups.tsv` |
| `RENDER_LSIO_MOD_RUNTIME_BASELINES` | `pins/runtime-baselines.tsv` |
| `RENDER_LSIO_MOD_POOL_SITES` | `pins/plex-patch-pool-sites.tsv` |
| `RENDER_LSIO_MOD_POOL_REVIEWS` | `pins/plex-pool-patch-reviews.tsv` |

Plex rendering additionally requires one
`--plex-pms-pristine SERVER_ID:ARCH:PATH` value for every rendered server/arch
tuple. `PATH` must contain the exact pristine PMS bytes from the supported full
Plex image. The renderer rejects a missing file or a whole-file SHA mismatch
before deriving or emitting the final PMS detector SHA.

## Add A Compat Group

Adding a compatibility group is a code and CI change in the current
implementation, not a data-only edit.

Current touch points:

- `tools/lsio-mod/render-lsio-mod-baked-pins.sh`: Plex-flavor groups require
  updating the Plex ICU soname and `plex_icu_linked:*` role allowlists when the
  linked closure changes.
- `tests/check_multi_version_pin_alignment.sh`: required artifact-stem checks
  are hardcoded for the current groups.
- `.github/workflows/sqlite-build.yml`: CI currently resolves
  `first_compat_group_for_mod` and builds an arch-only library matrix. A second
  production group for the same mod is not built until the matrix becomes
  arch-by-group.
- `pins/library-compat-groups.tsv`: add the group row with an artifact stem and
  a `smoke_server_id` that resolves to a supported row in the group.
- `pins/runtime-baselines.tsv`: Plex-flavor groups require linked
  `icu-runtime` rows for each arch and linked ICU soname.

No-op for the current support window: there is only one production compat group
per mod.

## Add Or Re-Derive A Pool Site

Use `docs/plex-pool-patch-derivation.md` for the site derivation method and
`docs/runtime-baseline-derivation.md` for pristine, patched, and A/B SHA checks.

Each `pins/plex-patch-pool-sites.tsv` row requires at least two distinct
approved reviewer rows in `pins/plex-pool-patch-reviews.tsv` for the exact site
tuple. The implemented review control is count-only: `.github/CODEOWNERS` is
single-owner, so the repository does not currently enforce two independent
humans through ownership or branch protection.

## Cut A Release

Release tags use CalVer with an explicit revision suffix:
`YYYY.MM.DD-rN`.

Current CI gates:

1. `preflight` loads pins and compatibility-group outputs, then runs the pin and
   Build.sh guards once.
2. `build-cli`, `build-generic`, and `build-plex` compile and upload their
   producer-owned artifacts for `linux-x86_64-v2`, `linux-x86_64-v3`, and
   `linux-arm64`; the library jobs also wait for `base`.
3. `release` waits for all three artifact jobs and `mod-static-tests`, then
   runs only for matching tags.
   It selects the greatest reachable prior CalVer tag, appends oldest-first
   non-merge commit subjects to the existing compatibility body, and publishes
   `sqlite-<tag>-*.tar.gz` plus `SHA256SUMS`; `SHA256SUMS` includes tarball SHAs
   and extracted `.so` SHAs for library archives.
4. `mod-build` consumes same-run generic and Plex library artifacts, records
   support image digests, renders `baked-pins.txt`, stages and smokes the Plex
   and Emby mod roots, and uploads mod image artifacts only. It pushes nothing.
5. `mod-publish` is tag-gated and waits for both `release` and `mod-build`. It
   pushes per-arch GHCR tags plus final multi-arch manifests for Plex and Emby.
   It does not publish `latest`.

Resolved support image digests are recorded by the workflow step named
`Record support image digests` and uploaded as
`support-image-digests-<mod>-<arch_suffix>` artifacts.
