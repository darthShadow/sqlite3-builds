# Baked Pins Schema

`baked-pins.txt` is the complete runtime authority for LSIO mod selection,
artifact verification, target baselines, Plex ICU verification, Plex binary
patching, and source-id patching. The current format is version 4.

## Source Files

The renderer consumes checked-in curation from `pins/runtime-support.tsv`,
`pins/library-compat-groups.tsv`, `pins/runtime-baselines.tsv`,
`pins/plex-patch-pool-sites.tsv`, and `pins/plex-pool-patch-reviews.tsv`.
`tools/lsio-mod/render-lsio-mod-baked-pins.sh` validates those inputs and emits
the manifest. `tools/lsio-mod/stage-lsio-mod.sh` stages the manifest and the
selected artifacts. Runtime scripts read no source pin file.

Published version-3 manifests remain isolated in old image layers. The
current parser rejects them and does not translate them at runtime.

## Schema V4 Rows

The first non-comment row is the sole metadata row. Every value is a literal
pipe-delimited field; empty fields are invalid.

| Kind | Arity | Version | Added/Changed Contract |
|---|---:|---:|---|
| `meta` | 6 | 4 | Sole schema marker. |
| `detect` | 8 | 1 | Unchanged. |
| `artifact` | 10 | 2 | Field 10 is supported/shadow eligible. |
| `pre` | 10 | 2 | Unchanged; only field 8 may be `-`. |
| `pool-site` | 11 | 1 | Unchanged. |
| `source-id` | 7 | 1 | Plex server/arch OLD/NEW, exact 84 bytes. |
| `unsupported` | 7 | 1 | Unchanged local/offline row. |

```text
meta|4|release_tag|<tag>|generated_at|<iso8601-utc>
detect|1|<mod>|<server_id>|<arch>|<path_role>|<file_path>|<sha256>
artifact|2|<mod>|<server_id>|<arch>|<compat_group>|<artifact_relpath>|<target_path>|<artifact_sha256>|<support_status>
pre|2|<mod>|<server_id>|<arch>|<path_role>|<image_ref>|<image_digest>|<file_path>|<sha256>
pool-site|1|plex|<server_id>|<arch>|<binary_path>|<label>|<offset>|<write_seek>|<original_hex>|<patched_hex>
source-id|1|plex|<server_id>|<arch>|<old_source_id>|<new_source_id>
unsupported|1|<mod>|<server_id>|<arch>|<compat_group>|<reason>
```

The parser accepts `plex` and `emby`. Runtime architectures are
`linux-x86_64-v2`, `linux-x86_64-v3`, and `linux-arm64`. A compatibility group
matches `[A-Za-z0-9][A-Za-z0-9._-]*`; examples include `generic2`,
`future.group-3`, and `a_b`. Curation and build validation permit one group per
mod. A second group requires build-variant, artifact, workflow, and smoke-lane
work before it can enter production data.

## Validator Reject List

`manifest_parser_validate` rejects these conditions before selection or
mutation:

- missing, unreadable, empty, or oversized manifests; CR bytes; invalid UTF-8;
  blank data fields; leading or trailing whitespace; tabs; control bytes; and
  non-comment text outside the row grammar;
- no metadata row, duplicate metadata, metadata after data, a version other
  than 4, an invalid release tag, or an invalid UTC generation timestamp;
- an unknown row kind, wrong row version, wrong arity, invalid mod,
  architecture, role, status, path, SHA, hex, decimal, or compatibility group;
- duplicate row keys, duplicate detector roles, incomplete detector sets,
  detector path disagreement, missing target baselines, and unsupported rows
  that collide with artifacts;
- absolute or escaping artifact paths, artifact paths outside
  `artifacts/<arch>/<compat_group>/libsqlite3.so`, target-path mismatches, and
  artifact files that are missing, non-regular, symlinks, or SHA-mismatched;
- `-` outside `pre` field 8, or a non-`-` Emby image digest where the selected
  render has no digest evidence;
- Plex artifacts without exactly one `source-id` row, source-id rows for Emby
  or without a Plex artifact, malformed or equal OLD/NEW ids, duplicate tuples,
  or more than one NEW id across a manifest;
- missing Plex detector roles, pool-site rows without matching binaries,
  duplicate labels, offset/write-seek errors, unequal or malformed byte
  contexts, and incomplete pool-site coverage; and
- missing or mismatched active Plex ICU rows, wrong image/path/group/soname/SHA
  ownership, or a selected artifact that lacks detector, target, artifact, ICU,
  pool-site, review, source-id, or file closure.

Artifact version 1 and nine-field artifact rows are invalid. Artifact status is
closed to `supported` and `shadow_eligible`; `pending_pool_review`,
`unsupported`, `shadow`, and `shadowed` are invalid in an artifact row.

## Artifact and Compatibility Keying

Each active `(mod, server_id, arch)` tuple has one artifact row. Its path is
exactly `artifacts/<arch>/<compat_group>/libsqlite3.so`, its group equals the
server's curated group, and its SHA matches the staged regular file. All active
rows in one mod use that mod's sole curated group.

The renderer includes both `supported` and `shadow_eligible` rows. Both statuses
must pass the same detector, target, artifact-file, Plex ICU, pool-site, review,
source-id, and SHA closure. Status changes no integrity gate.

## Target Paths

Plex artifacts target only `/usr/lib/plexmediaserver/lib/libsqlite3.so`. Emby
artifacts use the version-owned `target_sqlite` path from the matching `pre`
row. Selection identifies a server before target verification; a target SHA
never chooses a server.

## Source-ID Ownership

Every Plex artifact has exactly one matching `source-id` row. OLD is the
selected server's bundled 84-byte SQLite source id. NEW is the one decoded
source id embedded in the replacement library. OLD and NEW differ, all rows
share one NEW value, and the PMS detector set binds pristine, pool-patched, and
source-id-patched whole-file states. Emby emits no source-id row.

Require exactly one `plex_pms:pristine`, `plex_pms:patched`, `plex_pms:source-id-patched`, `plex_scanner:pristine`, and `plex_scanner:patched` role.
Apply that detector set to each Plex server and architecture.

## Plex ICU Ownership

Each active Plex `(server_id, arch)` owns exactly one ICU runtime row for every
linked soname. The row's image, path, group, soname, and SHA equal the matching
version-owned `pre plex_icu_linked:<soname>` evidence. The basename and role
suffix equal the soname. Runtime code reads and verifies these files and never
replaces, renames, moves, deletes, or overwrites them.

## Pool-Site Review Binding

Every active Plex pool-site tuple has at least two independent approved review
rows. Renderer validation binds the server, architecture, binary, label,
offset, write seek, original bytes, and patched bytes to those reviews. A
`pending_pool_review` curation row is invalid once all required static data and
review evidence are complete.

## Selection and Shadow Activation

`support_window_rows` selects `supported` and `shadow_eligible` curation rows
for CI. Runtime detector selection then applies status:

- `supported` selects for every environment value. Literal
  `SQLITE3_DISABLE_SHADOW_MODE=0` is rewritten to `1` in the s6 container
  environment before services start. If that atomic override fails, the mod
  continues with replacement only when rewrites remain off.
- `shadow_eligible` selects and installs only when
  `SQLITE3_DISABLE_SHADOW_MODE=0`. Unset, empty, literal `1`, and every other
  value emit `shadow-not-enabled` and leave the runtime untouched.
- `pending_pool_review` means static pool or review evidence is incomplete and
  never enters the manifest support window. `unsupported` is an explicit local
  or offline result and never enables installation.

Shadow mode has no SHA bypass. A runtime SHA mismatch has no bypass environment
variable. Leaving shadow mode or demoting a server requires container
recreation so s6 rebuilds the environment and starts from the selected image.

## Moving Image Aliases and Digest Reproducibility

The workflow resolves each active image reference to a digest during the build,
records that digest in generated evidence, and builds the manifest and smoke
inputs from the same pulled image. A release records every active server,
image, group, and status. A changed alias fails detector or SHA closure until
curation is re-derived.

## Detector Selection

The selector compares complete detector role sets for one architecture. Zero
matches produce no server. More than one match fails as ambiguous. Only after a
unique server match does it read artifact status and decide whether the tuple
may install.

## Retired Scalar Pins

Runtime scripts do not read `pins/versions.env`, compatibility-group source-id
guards, scalar target SHAs, or environment-provided SHA overrides. The staged
manifest owns every runtime checksum and source-id value.
