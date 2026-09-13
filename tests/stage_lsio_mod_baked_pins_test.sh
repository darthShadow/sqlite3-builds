#!/usr/bin/env bash
set -euo pipefail

# shellcheck disable=SC1091
# shellcheck source=lsio-mods/shared/cont-init-fragments/logging.sh
. ./lsio-mods/shared/cont-init-fragments/logging.sh
# shellcheck disable=SC1091
# shellcheck source=lsio-mods/shared/cont-init-fragments/sha.sh
. ./lsio-mods/shared/cont-init-fragments/sha.sh
# shellcheck disable=SC1091
# shellcheck source=lsio-mods/shared/cont-init-fragments/manifest-parser.sh
. ./lsio-mods/shared/cont-init-fragments/manifest-parser.sh

tmp_parent="${TMPDIR:-/tmp}"
tmp="$(mktemp -d "${tmp_parent%/}/sqlite3-stage.XXXXXX" 2>/dev/null || mktemp -d /tmp/sqlite3-stage.XXXXXX)"

fixture_inputs="tests/fixtures/render-lsio-mod-baked-pins-inputs"
export RENDER_LSIO_MOD_RUNTIME_SUPPORT="${fixture_inputs}/runtime-support.tsv"
export RENDER_LSIO_MOD_COMPAT_GROUPS="${fixture_inputs}/library-compat-groups.tsv"
export RENDER_LSIO_MOD_RUNTIME_BASELINES="${fixture_inputs}/runtime-baselines.tsv"
export RENDER_LSIO_MOD_POOL_SITES="${fixture_inputs}/plex-patch-pool-sites.tsv"
export RENDER_LSIO_MOD_POOL_REVIEWS="${fixture_inputs}/plex-pool-patch-reviews.tsv"
export RENDER_LSIO_MOD_VERSIONS_ENV="${fixture_inputs}/versions.env"

fail() {
  echo "FATAL: $*" >&2
  exit 1
}

write_artifact() {
  local path content
  path="$1"
  content="$2"
  mkdir -p "$(dirname "$path")"
  printf '%s\n' "$content" > "$path"
  sha256_of "$path"
}

write_plex_pms_fixture() {
  local path prefix pool_context source_id
  path="$1"
  prefix="$2"
  pool_context="$3"
  source_id="$4"
  mkdir -p "$(dirname "$path")"
  {
    printf '%s' "$prefix"
    printf '%b' "$pool_context"
    printf '%s' "$source_id"
    printf '%s\n' 'fixture-tail'
  } > "$path"
}

assert_valid_staged_manifest() {
  local staged name stdout stderr rc
  staged="$1"
  name="$2"
  stdout="$tmp/${name}.validator.stdout"
  stderr="$tmp/${name}.validator.stderr"
  export baked_pins="$staged/root-fs/opt/sqlite3-lsio-mod/baked-pins.txt"
  export sqlite3_mod_root="$staged/root-fs/opt/sqlite3-lsio-mod"
  export sqlite3_mod_artifact_root=""

  set +e
  validate_baked_pins_schema >"$stdout" 2>"$stderr"
  rc=$?
  set -e
  if [ "$rc" -ne 0 ]; then
    fail "$name validator rejection: rc=[$rc] stdout=[$(cat "$stdout")] stderr=[$(cat "$stderr")]"
  fi
}

assert_staged_artifact() {
  local staged arch compat source expected actual relpath legacy_path
  staged="$1"
  arch="$2"
  compat="$3"
  source="$4"
  relpath="root-fs/opt/sqlite3-lsio-mod/artifacts/${arch}/${compat}/libsqlite3.so"
  legacy_path="$staged/root-fs/opt/sqlite3-lsio-mod/artifacts/${arch}/libsqlite3.so"

  [ -f "$staged/$relpath" ] || fail "missing staged artifact: $relpath"
  expected="$(sha256_of "$source")"
  actual="$(sha256_of "$staged/$relpath")"
  [ "$actual" = "$expected" ] || fail "staged artifact SHA mismatch for $relpath: expected [$expected], actual [$actual]"
  [ ! -e "$legacy_path" ] || fail "unexpected schema-v2 staged artifact path: $legacy_path"
}

expect_stage_failure() {
  local name expected manifest output rc
  name="$1"
  expected="$2"
  manifest="$3"
  shift 3
  set +e
  output="$(bash tools/lsio-mod/stage-lsio-mod.sh \
    --mod emby \
    --output-dir "$tmp/rejected-${name}" \
    --baked-pins "$manifest" \
    "$@" 2>&1)"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "$name staging unexpectedly succeeded"
  printf '%s\n' "$output" | grep -Fq "$expected" ||
    fail "$name staging failure mismatch: expected [$expected], output=[$output]"
}

render_common_args=(
  --release-tag 2026.05.28-r1
  --generated-at 2026-05-28T00:00:00Z
)

pre_fragment="$tmp/pre-fragment.txt"
pool_baselines="$tmp/pool-baselines.txt"
: > "$pre_fragment"
: > "$pool_baselines"

plex_v2="$tmp/src/plex/linux-x86_64-v2/libsqlite3.so"
plex_v3="$tmp/src/plex/linux-x86_64-v3/libsqlite3.so"
plex_arm="$tmp/src/plex/linux-arm64/libsqlite3.so"
emby_v2="$tmp/src/emby/linux-x86_64-v2/libsqlite3.so"
emby_v3="$tmp/src/emby/linux-x86_64-v3/libsqlite3.so"
emby_arm="$tmp/src/emby/linux-arm64/libsqlite3.so"
emby_generic2_v2="$tmp/src/emby-generic2/linux-x86_64-v2/libsqlite3.so"
emby_generic2_v3="$tmp/src/emby-generic2/linux-x86_64-v3/libsqlite3.so"
emby_generic2_arm="$tmp/src/emby-generic2/linux-arm64/libsqlite3.so"

plex_v2_sha="$(write_artifact "$plex_v2" "plex stage replacement linux-x86_64-v2")"
plex_v3_sha="$(write_artifact "$plex_v3" "plex stage replacement linux-x86_64-v3")"
plex_arm_sha="$(write_artifact "$plex_arm" "plex stage replacement linux-arm64")"
emby_v2_sha="$(write_artifact "$emby_v2" "emby stage replacement linux-x86_64-v2")"
emby_v3_sha="$(write_artifact "$emby_v3" "emby stage replacement linux-x86_64-v3")"
emby_arm_sha="$(write_artifact "$emby_arm" "emby stage replacement linux-arm64")"
emby_generic2_v2_sha="$(write_artifact "$emby_generic2_v2" "emby generic2 stage replacement linux-x86_64-v2")"
emby_generic2_v3_sha="$(write_artifact "$emby_generic2_v3" "emby generic2 stage replacement linux-x86_64-v3")"
emby_generic2_arm_sha="$(write_artifact "$emby_generic2_arm" "emby generic2 stage replacement linux-arm64")"

direct_v2_manifest="$tmp/direct-v2.manifest"
cat >"$direct_v2_manifest" <<EOF_DIRECT_V2
meta|4|release_tag|test|generated_at|2026-09-11T00:00:00Z
artifact|2|emby|emby-direct|linux-arm64|generic|artifacts/linux-arm64/generic/libsqlite3.so|/app/emby/lib/libsqlite3.so.3.49.2|$emby_arm_sha|supported
EOF_DIRECT_V2
direct_v2_staged="$tmp/direct-v2-staged"
bash tools/lsio-mod/stage-lsio-mod.sh \
  --mod emby \
  --output-dir "$direct_v2_staged" \
  --baked-pins "$direct_v2_manifest" \
  --artifact "linux-arm64:generic:$emby_arm" >"$tmp/direct-v2-stage.out"
assert_staged_artifact "$direct_v2_staged" linux-arm64 generic "$emby_arm"

direct_v1_manifest="$tmp/direct-v1.manifest"
sed 's/^artifact|2|/artifact|1|/' "$direct_v2_manifest" >"$direct_v1_manifest"
expect_stage_failure artifact-v1 'unsupported artifact row version: 1' "$direct_v1_manifest" \
  --artifact "linux-arm64:generic:$emby_arm"

direct_nine_field_manifest="$tmp/direct-nine-field.manifest"
awk 'BEGIN { FS=OFS="|" } $1=="artifact" { NF=9 } { print }' "$direct_v2_manifest" >"$direct_nine_field_manifest"
expect_stage_failure artifact-nine-fields 'malformed artifact row in baked pins' "$direct_nine_field_manifest" \
  --artifact "linux-arm64:generic:$emby_arm"

direct_pending_manifest="$tmp/direct-pending.manifest"
sed 's/[|]supported$/|pending_pool_review/' "$direct_v2_manifest" >"$direct_pending_manifest"
expect_stage_failure pending-status 'unsupported artifact row status: pending_pool_review' \
  "$direct_pending_manifest" --artifact "linux-arm64:generic:$emby_arm"

plex_source_id_old='2022-09-29 15:55:41 a29f9949895322123f7c38fbe94c649a9d6e6c9cd0c3b41c96d694552f26b309'
x86_pool_pre='\276\024\000\000\000\114\211\377\101\270\000\000\000\000\120\152'
arm_pool_pre='\201\002\200\122\340\003\023\252\344\003\037\052\347\003\037\052'
plex_pms_v2="$tmp/plex-pms/linux-x86_64-v2/pristine"
plex_pms_v3="$tmp/plex-pms/linux-x86_64-v3/pristine"
plex_pms_arm="$tmp/plex-pms/linux-arm64/pristine"
write_plex_pms_fixture "$plex_pms_v2" 'PMS-V2----' "$x86_pool_pre" "$plex_source_id_old"
write_plex_pms_fixture "$plex_pms_v3" 'PMS-V3----' "$x86_pool_pre" "$plex_source_id_old"
write_plex_pms_fixture "$plex_pms_arm" 'PMS-ARM---' "$arm_pool_pre" "$plex_source_id_old"
plex_pms_v2_sha="$(sha256_of "$plex_pms_v2")"
plex_pms_v3_sha="$(sha256_of "$plex_pms_v3")"
plex_pms_arm_sha="$(sha256_of "$plex_pms_arm")"

fixture_runtime_baselines="$tmp/runtime-baselines.tsv"
awk -F '\t' -v OFS='\t' \
  -v v2_sha="$plex_pms_v2_sha" \
  -v v3_sha="$plex_pms_v3_sha" \
  -v arm_sha="$plex_pms_arm_sha" '
    $1 == "detect" && $2 == "plex" && $5 == "plex_pms:pristine" {
      if ($4 == "linux-x86_64-v2") $12 = v2_sha
      else if ($4 == "linux-x86_64-v3") $12 = v3_sha
      else if ($4 == "linux-arm64") $12 = arm_sha
    }
    { print }
  ' "$fixture_inputs/runtime-baselines.tsv" > "$fixture_runtime_baselines"
fixture_pool_sites="$tmp/plex-patch-pool-sites.tsv"
awk -F '\t' -v OFS='\t' \
  -v v2_sha="$plex_pms_v2_sha" \
  -v v3_sha="$plex_pms_v3_sha" \
  -v arm_sha="$plex_pms_arm_sha" '
    $1 == "plex-fixture" && $3 == "/usr/lib/plexmediaserver/Plex Media Server" {
      if ($2 == "linux-x86_64-v2") $4 = v2_sha
      else if ($2 == "linux-x86_64-v3") $4 = v3_sha
      else if ($2 == "linux-arm64") $4 = arm_sha
    }
    { print }
  ' "$fixture_inputs/plex-patch-pool-sites.tsv" > "$fixture_pool_sites"
export RENDER_LSIO_MOD_RUNTIME_BASELINES="$fixture_runtime_baselines"
export RENDER_LSIO_MOD_POOL_SITES="$fixture_pool_sites"
plex_pms_args=(
  --plex-pms-pristine "plex-fixture:linux-x86_64-v2:$plex_pms_v2"
  --plex-pms-pristine "plex-fixture:linux-x86_64-v3:$plex_pms_v3"
  --plex-pms-pristine "plex-fixture:linux-arm64:$plex_pms_arm"
)

sha256sums="$tmp/SHA256SUMS"
cat > "$sha256sums" <<EOF_SUMS
$plex_v2_sha  sqlite-2026.05.28-r1-library-plex-icu69-linux-x86_64-v2.so
$plex_v3_sha  sqlite-2026.05.28-r1-library-plex-icu69-linux-x86_64-v3.so
$plex_arm_sha  sqlite-2026.05.28-r1-library-plex-icu69-linux-arm64.so
$emby_v2_sha  sqlite-2026.05.28-r1-library-generic-linux-x86_64-v2.so
$emby_v3_sha  sqlite-2026.05.28-r1-library-generic-linux-x86_64-v3.so
$emby_arm_sha  sqlite-2026.05.28-r1-library-generic-linux-arm64.so
$emby_generic2_v2_sha  sqlite-2026.05.28-r1-library-generic2-linux-x86_64-v2.so
$emby_generic2_v3_sha  sqlite-2026.05.28-r1-library-generic2-linux-x86_64-v3.so
$emby_generic2_arm_sha  sqlite-2026.05.28-r1-library-generic2-linux-arm64.so
EOF_SUMS

plex_manifest="$tmp/baked-pins-plex.txt"
plex_staged="$tmp/staged-plex"
bash tools/lsio-mod/render-lsio-mod-baked-pins.sh \
  --mod plex \
  "${render_common_args[@]}" \
  --sha256sums "$sha256sums" \
  --pre-fragment "$pre_fragment" \
  --pool-baselines "$pool_baselines" \
  "${plex_pms_args[@]}" \
  --artifact "linux-x86_64-v2:icu69:sqlite-2026.05.28-r1-library-plex-icu69-linux-x86_64-v2.so:$plex_v2:/usr/lib/plexmediaserver/lib/libsqlite3.so" \
  --artifact "linux-x86_64-v3:icu69:sqlite-2026.05.28-r1-library-plex-icu69-linux-x86_64-v3.so:$plex_v3:/usr/lib/plexmediaserver/lib/libsqlite3.so" \
  --artifact "linux-arm64:icu69:sqlite-2026.05.28-r1-library-plex-icu69-linux-arm64.so:$plex_arm:/usr/lib/plexmediaserver/lib/libsqlite3.so" \
  --output "$plex_manifest"
bash tools/lsio-mod/stage-lsio-mod.sh \
  --mod plex \
  --output-dir "$plex_staged" \
  --baked-pins "$plex_manifest" \
  --artifact "linux-x86_64-v2:icu69:$plex_v2" \
  --artifact "linux-x86_64-v3:icu69:$plex_v3" \
  --artifact "linux-arm64:icu69:$plex_arm" > "$tmp/stage-plex.out"
assert_valid_staged_manifest "$plex_staged" "plex-stage"
grep -Fq '|plex_pms:source-id-patched|' "$plex_staged/root-fs/opt/sqlite3-lsio-mod/baked-pins.txt" ||
  fail "staged Plex manifest missing source-id-patched detector role"
grep -Fq 'plex_pms:source-id-patched' "$plex_staged/root-fs/opt/sqlite3-lsio-mod/lib/selector.sh" ||
  fail "staged Plex selector missing source-id-patched detector role"
assert_staged_artifact "$plex_staged" linux-x86_64-v2 icu69 "$plex_v2"
assert_staged_artifact "$plex_staged" linux-x86_64-v3 icu69 "$plex_v3"
assert_staged_artifact "$plex_staged" linux-arm64 icu69 "$plex_arm"
[ ! -e "$plex_staged/root-fs/opt/sqlite3-lsio-mod/pins" ] ||
  fail "Plex staging retained source pin files"
pin_ref_status=0
pin_ref_hits="$(grep -rnF '/opt/sqlite3-lsio-mod/pins' "$plex_staged/root-fs/opt/sqlite3-lsio-mod")" || pin_ref_status=$?
[ "$pin_ref_status" -le 1 ] || fail "Plex staged pin-reference search failed with exit $pin_ref_status"
if [ -n "$pin_ref_hits" ]; then
  printf '%s\n' "$pin_ref_hits" >&2
  fail "Plex staged runtime still references source pin files"
fi

emby_manifest="$tmp/baked-pins-emby.txt"
emby_staged="$tmp/staged-emby"
bash tools/lsio-mod/render-lsio-mod-baked-pins.sh \
  --mod emby \
  "${render_common_args[@]}" \
  --sha256sums "$sha256sums" \
  --pre-fragment "$pre_fragment" \
  --artifact "linux-x86_64-v2:generic:sqlite-2026.05.28-r1-library-generic-linux-x86_64-v2.so:$emby_v2:/app/emby/lib/libsqlite3.so.3.49.2" \
  --artifact "linux-x86_64-v3:generic:sqlite-2026.05.28-r1-library-generic-linux-x86_64-v3.so:$emby_v3:/app/emby/lib/libsqlite3.so.3.49.2" \
  --artifact "linux-arm64:generic:sqlite-2026.05.28-r1-library-generic-linux-arm64.so:$emby_arm:/app/emby/lib/libsqlite3.so.3.49.2" \
  --artifact "linux-x86_64-v2:generic2:sqlite-2026.05.28-r1-library-generic2-linux-x86_64-v2.so:$emby_generic2_v2:/app/emby/lib/libsqlite3.so.3.49.2" \
  --artifact "linux-x86_64-v3:generic2:sqlite-2026.05.28-r1-library-generic2-linux-x86_64-v3.so:$emby_generic2_v3:/app/emby/lib/libsqlite3.so.3.49.2" \
  --artifact "linux-arm64:generic2:sqlite-2026.05.28-r1-library-generic2-linux-arm64.so:$emby_generic2_arm:/app/emby/lib/libsqlite3.so.3.49.2" \
  --output "$emby_manifest"
bash tools/lsio-mod/stage-lsio-mod.sh \
  --mod emby \
  --output-dir "$emby_staged" \
  --baked-pins "$emby_manifest" \
  --artifact "linux-x86_64-v2:generic:$emby_v2" \
  --artifact "linux-x86_64-v3:generic:$emby_v3" \
  --artifact "linux-arm64:generic:$emby_arm" \
  --artifact "linux-x86_64-v2:generic2:$emby_generic2_v2" \
  --artifact "linux-x86_64-v3:generic2:$emby_generic2_v3" \
  --artifact "linux-arm64:generic2:$emby_generic2_arm" > "$tmp/stage-emby.out"
assert_valid_staged_manifest "$emby_staged" "emby-stage"
assert_staged_artifact "$emby_staged" linux-x86_64-v2 generic "$emby_v2"
assert_staged_artifact "$emby_staged" linux-x86_64-v3 generic "$emby_v3"
assert_staged_artifact "$emby_staged" linux-arm64 generic "$emby_arm"
assert_staged_artifact "$emby_staged" linux-x86_64-v2 generic2 "$emby_generic2_v2"
assert_staged_artifact "$emby_staged" linux-x86_64-v3 generic2 "$emby_generic2_v3"
assert_staged_artifact "$emby_staged" linux-arm64 generic2 "$emby_generic2_arm"
[ ! -e "$emby_staged/root-fs/opt/sqlite3-lsio-mod/pins/library-compat-groups.tsv" ] ||
  fail "Emby stage unexpectedly contains Plex compatibility groups"

printf 'stage lsio mod baked pins tests passed\n'
