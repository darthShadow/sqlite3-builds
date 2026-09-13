#!/usr/bin/env bash
set -euo pipefail

repo_root="$(cd -- "$(dirname -- "$0")/.." && pwd -P)"
tmp_root="$(mktemp -d "${TMPDIR:-/tmp}/check-multi-version-negative.XXXXXX")"
trap 'rm -rf "$tmp_root"' EXIT

fail() {
  printf 'FATAL: %s\n' "$*" >&2
  exit 1
}

stage_scratch() {
  local scratch="$1"
  mkdir -p "$scratch/tests" "$scratch/pins" "$scratch/.github/workflows" "$scratch/tools/ci"
  cp "$repo_root/tests/check_multi_version_pin_alignment.sh" "$scratch/tests/"
  cp "$repo_root/pins/runtime-support.tsv" "$scratch/pins/"
  cp "$repo_root/pins/library-compat-groups.tsv" "$scratch/pins/"
  cp "$repo_root/pins/runtime-baselines.tsv" "$scratch/pins/"
  cp "$repo_root/pins/emby-detector-evidence.tsv" "$scratch/pins/"
  cp "$repo_root/pins/plex-patch-pool-sites.tsv" "$scratch/pins/"
  cp "$repo_root/pins/plex-pool-patch-reviews.tsv" "$scratch/pins/"
  cp "$repo_root/.github/workflows/sqlite-build.yml" "$scratch/.github/workflows/"
  cp "$repo_root/tools/ci/mod-bake-smoke.sh" "$scratch/tools/ci/"
}

mutate_emby_493_to_lscr() {
  local scratch="$1" status="$2"
  python3 - "$scratch" "$status" <<'PY'
from pathlib import Path
import sys

root = Path(sys.argv[1])
status = sys.argv[2]

support = root / "pins/runtime-support.tsv"
rows = []
for raw in support.read_text().splitlines():
    cols = raw.split("\t")
    if len(cols) == 8 and cols[1] == "emby-4.9.3":
        cols[2] = cols[2].replace("ghcr.io/", "lscr.io/", 1)
        cols[4] = status
    rows.append("\t".join(cols))
support.write_text("\n".join(rows) + "\n")

baselines = root / "pins/runtime-baselines.tsv"
rows = []
for raw in baselines.read_text().splitlines():
    cols = raw.split("\t")
    if len(cols) == 12 and cols[0] == "pre" and cols[2] == "emby-4.9.3":
        cols[5] = cols[5].replace("ghcr.io/", "lscr.io/", 1)
    rows.append("\t".join(cols))
baselines.write_text("\n".join(rows) + "\n")
PY
}

mutate_emby_evidence_to_lscr() {
  local scratch="$1"
  python3 - "$scratch/pins/emby-detector-evidence.tsv" <<'PY'
from pathlib import Path
import sys

path = Path(sys.argv[1])
text = path.read_text()
text = text.replace(
    "ghcr.io/linuxserver/emby:version-4.9.3.0",
    "lscr.io/linuxserver/emby:version-4.9.3.0",
)
path.write_text(text)
PY
}

assert_rejected() {
  local name="$1" status="$2" expected="$3" scratch output rc
  scratch="$tmp_root/$name"
  stage_scratch "$scratch"
  mutate_emby_493_to_lscr "$scratch" "$status"
  set +e
  output="$(cd "$scratch" && bash tests/check_multi_version_pin_alignment.sh 2>&1)"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "$name: synchronized lscr.io regression was accepted"
  printf '%s\n' "$output" | grep -Fq "$expected" || {
    printf '%s\n' "$output" >&2
    fail "$name: missing expected failure: $expected"
  }
}

assert_evidence_rejected() {
  local name="$1" scratch output rc
  scratch="$tmp_root/$name"
  stage_scratch "$scratch"
  mutate_emby_evidence_to_lscr "$scratch"
  set +e
  output="$(cd "$scratch" && bash tests/check_multi_version_pin_alignment.sh 2>&1)"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "$name: Emby evidence registry regression was accepted"
  printf '%s\n' "$output" | grep -Fq 'Emby detector evidence image_ref mismatch' || {
    printf '%s\n' "$output" >&2
    fail "$name: missing expected evidence image-ref failure"
  }
}

assert_curated_source_id_role_rejected() {
  local scratch output rc
  scratch="$tmp_root/curated-source-id-role"
  stage_scratch "$scratch"
  awk 'BEGIN { FS=OFS="\t" }
    { print }
    !added && $1 == "detect" && $2 == "plex" && $5 == "plex_pms:patched" {
      $5 = "plex_pms:source-id-patched"
      $12 = "ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff"
      print
      added = 1
    }
  ' "$scratch/pins/runtime-baselines.tsv" > "$scratch/pins/runtime-baselines.tsv.tmp"
  mv "$scratch/pins/runtime-baselines.tsv.tmp" "$scratch/pins/runtime-baselines.tsv"
  set +e
  output="$(cd "$scratch" && bash tests/check_multi_version_pin_alignment.sh 2>&1)"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "curated-source-id-role: derived detector curation was accepted"
  printf '%s\n' "$output" | grep -Fq 'derived Plex source-id-patched detector must not be curated' || {
    printf '%s\n' "$output" >&2
    fail "curated-source-id-role: missing derived-role curation failure"
  }
}

assert_contract_rejected() {
  local name="$1" expected="$2" scratch output rc
  scratch="$tmp_root/$name"
  stage_scratch "$scratch"
  python3 - "$scratch" "$name" <<'PY'
from pathlib import Path
import sys

root = Path(sys.argv[1])
name = sys.argv[2]
support = root / "pins/runtime-support.tsv"
compat = root / "pins/library-compat-groups.tsv"
baseline = root / "pins/runtime-baselines.tsv"

if name == "support-seven-column":
    rows = ["\t".join(row.split("\t")[:7]) for row in support.read_text().splitlines()]
    support.write_text("\n".join(rows) + "\n")
elif name == "compat-nine-column":
    rows = []
    for row in compat.read_text().splitlines():
        cols = row.split("\t")
        cols.insert(4, "reintroduced-source-id")
        rows.append("\t".join(cols))
    compat.write_text("\n".join(rows) + "\n")
elif name == "invalid-compat-group-token":
    rows = compat.read_text().splitlines()
    for i, row in enumerate(rows):
        cols = row.split("\t")
        if cols[0] == "generic":
            cols[0] = "invalid/group"
            rows[i] = "\t".join(cols)
            break
    compat.write_text("\n".join(rows) + "\n")
elif name == "plex-source-id-malformed":
    support.write_text(support.read_text().replace("2022-09-29 15:55:41 a29f9949895322123f7c38fbe94c649a9d6e6c9cd0c3b41c96d694552f26b309", "bad", 1))
elif name == "plex-source-id-missing":
    rows = []
    for row in support.read_text().splitlines():
        cols = row.split("\t")
        if len(cols) == 8 and cols[1] == "plex-1.43.2":
            cols[7] = ""
        rows.append("\t".join(cols))
    support.write_text("\n".join(rows) + "\n")
elif name == "emby-source-id":
    support.write_text(support.read_text().replace("\t-\n", "\t2022-09-29 15:55:41 a29f9949895322123f7c38fbe94c649a9d6e6c9cd0c3b41c96d694552f26b309\n", 1))
elif name == "unknown-status":
    support.write_text(support.read_text().replace("\tsupported\t", "\tshadow\t", 1))
elif name == "complete-pending":
    rows = []
    for row in support.read_text().splitlines():
        cols = row.split("\t")
        if len(cols) == 8 and cols[1] == "plex-1.43.4":
            cols[4] = "pending_pool_review"
        rows.append("\t".join(cols))
    support.write_text("\n".join(rows) + "\n")
    rows = [row for row in baseline.read_text().splitlines() if not row.startswith("icu-runtime\tplex\tplex-1.43.4\t")]
    baseline.write_text("\n".join(rows) + "\n")
elif name == "inactive-plex-source-id":
    rows = []
    for row in support.read_text().splitlines():
        cols = row.split("\t")
        if len(cols) == 8 and cols[1] == "plex-1.43.4":
            cols[4] = "unsupported"
            cols[7] = "bad"
        rows.append("\t".join(cols))
    support.write_text("\n".join(rows) + "\n")
elif name == "icu-missing":
    rows = baseline.read_text().splitlines()
    baseline.write_text("\n".join([row for i, row in enumerate(rows) if not (i and row.startswith("icu-runtime\tplex\tplex-1.43.4\tlinux-arm64\t") and "libicuucplex" in row)]) + "\n")
elif name == "icu-duplicate":
    rows = baseline.read_text().splitlines()
    row = next(row for row in rows if row.startswith("icu-runtime\tplex\tplex-1.43.4\tlinux-arm64\t"))
    baseline.write_text("\n".join(rows + [row]) + "\n")
elif name == "icu-sha-mismatch":
    rows = baseline.read_text().splitlines()
    for i, row in enumerate(rows):
        if row.startswith("icu-runtime\tplex\tplex-1.43.4\tlinux-arm64\t"):
            cols = row.split("\t"); cols[11] = "f" * 64; rows[i] = "\t".join(cols); break
    baseline.write_text("\n".join(rows) + "\n")
elif name in {"icu-image-mismatch", "icu-path-mismatch", "icu-group-mismatch", "icu-soname-mismatch", "icu-cross-version"}:
    rows = baseline.read_text().splitlines()
    for i, row in enumerate(rows):
        if row.startswith("icu-runtime\tplex\tplex-1.43.4\tlinux-arm64\t"):
            cols = row.split("\t")
            if name == "icu-image-mismatch": cols[5] = "ghcr.io/linuxserver/plex:1.43.2"
            elif name == "icu-path-mismatch": cols[7] += ".bad"
            elif name == "icu-group-mismatch": cols[8] = "generic"
            elif name == "icu-soname-mismatch": cols[10] = "libicuunknownplex.so.69"
            else: cols[11] = "59be39a2fcdcf4d957ac3b253a883aae5f27904b46c4627ddce7a200ce8f818b"
            rows[i] = "\t".join(cols)
            break
    baseline.write_text("\n".join(rows) + "\n")
elif name == "second-mod-group":
    rows = compat.read_text().splitlines()
    cols = rows[-1].split("\t"); cols[0] = "generic2"; cols[3] = "generic2"; rows.append("\t".join(cols))
    compat.write_text("\n".join(rows) + "\n")
else:
    raise SystemExit(f"unknown mutation: {name}")
PY
  set +e
  output="$(cd "$scratch" && bash tests/check_multi_version_pin_alignment.sh 2>&1)"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "$name: planted mutation was accepted"
  printf '%s\n' "$output" | grep -Fq "$expected" || {
    printf '%s\n' "$output" >&2
    fail "$name: missing expected failure: $expected"
  }
}

positive="$tmp_root/positive"
stage_scratch "$positive"
(cd "$positive" && bash tests/check_multi_version_pin_alignment.sh >/dev/null)

assert_rejected support-registry-regression supported \
  'active runtime image_ref must use canonical GHCR repository'
assert_rejected baseline-registry-regression unsupported \
  'runtime baseline image_ref must use canonical GHCR repository'
assert_evidence_rejected emby-evidence-registry-regression
assert_curated_source_id_role_rejected
assert_contract_rejected support-seven-column 'malformed runtime support row'
assert_contract_rejected compat-nine-column 'malformed compat group row'
assert_contract_rejected invalid-compat-group-token 'invalid compat_group token'
assert_contract_rejected plex-source-id-malformed 'active Plex runtime support row needs an 84-byte bundled SQLite source id'
assert_contract_rejected plex-source-id-missing 'runtime support field 8 at line'
assert_contract_rejected emby-source-id 'Emby runtime support row must use - bundled SQLite source id'
assert_contract_rejected unknown-status 'invalid runtime support status'
assert_contract_rejected complete-pending 'pending_pool_review has complete evidence'
assert_contract_rejected inactive-plex-source-id 'inactive Plex runtime support row has invalid bundled SQLite source id'
assert_contract_rejected icu-missing 'active Plex icu-runtime tuple count drift'
assert_contract_rejected icu-duplicate 'duplicate icu-runtime tuple'
assert_contract_rejected icu-sha-mismatch 'version ICU runtime baseline mismatch'
assert_contract_rejected icu-image-mismatch 'version ICU runtime baseline mismatch'
assert_contract_rejected icu-path-mismatch 'version ICU runtime baseline mismatch'
assert_contract_rejected icu-group-mismatch 'icu-runtime compat_group is not Plex'
assert_contract_rejected icu-soname-mismatch 'icu-runtime has no matching Plex pre row'
assert_contract_rejected icu-cross-version 'version ICU runtime baseline mismatch'
assert_contract_rejected second-mod-group 'duplicate compat group for mod'

printf 'multi-version negative checks passed\n'
