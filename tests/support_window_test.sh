#!/usr/bin/env bash
set -euo pipefail

fail() { printf 'FATAL: %s\n' "$*" >&2; exit 1; }
tmp_dir="$(mktemp -d /tmp/support-window-test.XXXXXX)"
trap 'rm -rf "$tmp_dir"' EXIT
fixture="$tmp_dir/runtime-support.tsv"
cat >"$fixture" <<'EOF_SUPPORT'
mod	server_id	image_ref	compat_group	status	review_ref	notes	bundled_sqlite_source_id
plex	plex-supported	ghcr.io/linuxserver/plex:supported	icu69	supported	review	notes	2022-09-29 15:55:41 a29f9949895322123f7c38fbe94c649a9d6e6c9cd0c3b41c96d694552f26b309
plex	plex-shadow	ghcr.io/linuxserver/plex:shadow	icu69	shadow_eligible	review	notes	2026-06-26 20:14:12 d4c0e51e4aeb96955b99185ab9cde75c339e2c29c3f3f12428d364a10d782c62
plex	plex-pending	ghcr.io/linuxserver/plex:pending	icu69	pending_pool_review	review	notes	-
emby	emby-supported	ghcr.io/linuxserver/emby:supported	generic	supported	review	notes	-
emby	emby-shadow	ghcr.io/linuxserver/emby:shadow	generic	shadow_eligible	review	notes	-
EOF_SUPPORT

. ./tools/ci/lib/support-window.sh
expected_plex="$tmp_dir/expected-plex.tsv"
printf 'plex-supported\tghcr.io/linuxserver/plex:supported\ticu69\tsupported\nplex-shadow\tghcr.io/linuxserver/plex:shadow\ticu69\tshadow_eligible\n' >"$expected_plex"
support_window_rows plex "$fixture" >"$tmp_dir/actual-plex.tsv"
cmp -s "$expected_plex" "$tmp_dir/actual-plex.tsv" || fail "Plex rows differ: expected=[$(cat "$expected_plex")] actual=[$(cat "$tmp_dir/actual-plex.tsv")]"

expected_emby="$tmp_dir/expected-emby.tsv"
printf 'emby-supported\tghcr.io/linuxserver/emby:supported\tgeneric\tsupported\nemby-shadow\tghcr.io/linuxserver/emby:shadow\tgeneric\tshadow_eligible\n' >"$expected_emby"
support_window_rows emby "$fixture" >"$tmp_dir/actual-emby.tsv"
cmp -s "$expected_emby" "$tmp_dir/actual-emby.tsv" || fail "Emby rows differ: expected=[$(cat "$expected_emby")] actual=[$(cat "$tmp_dir/actual-emby.tsv")]"

expect_failure() {
  local name="$1" expected="$2"
  shift 2
  set +e
  "$@" >"$tmp_dir/${name}.out" 2>"$tmp_dir/${name}.err"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "$name accepted invalid input"
  grep -Fq "$expected" "$tmp_dir/${name}.err" || fail "$name wrong diagnostic: expected=[$expected] actual=[$(cat "$tmp_dir/${name}.err")]"
}

cp "$fixture" "$tmp_dir/no-active.tsv"
sed -i.bak 's/\tsupported\t/\tunsupported\t/g; s/\tshadow_eligible\t/\tunsupported\t/g' "$tmp_dir/no-active.tsv"
expect_failure no-active 'FATAL: no active runtime-support rows for mod: plex' support_window_rows plex "$tmp_dir/no-active.tsv"
expect_failure bad-mod 'FATAL: unsupported runtime-support mod: jf' support_window_rows jf "$fixture"
tail -n +2 "$fixture" >"$tmp_dir/bad-header.tsv"
expect_failure bad-header 'FATAL: malformed runtime-support header' support_window_rows plex "$tmp_dir/bad-header.tsv"
cp "$fixture" "$tmp_dir/bad-arity.tsv"; printf 'plex\tshort\n' >>"$tmp_dir/bad-arity.tsv"
expect_failure bad-arity 'FATAL: malformed runtime-support row' support_window_rows plex "$tmp_dir/bad-arity.tsv"
cp "$fixture" "$tmp_dir/bad-status.tsv"; sed -i.bak 's/\tshadow_eligible\t/\tshadow\t/' "$tmp_dir/bad-status.tsv"
expect_failure bad-status 'FATAL: invalid runtime-support status' support_window_rows plex "$tmp_dir/bad-status.tsv"
cp "$fixture" "$tmp_dir/empty-field.tsv"; sed -i.bak 's/plex-supported\tghcr/\tghcr/' "$tmp_dir/empty-field.tsv"
expect_failure empty-field 'FATAL: incomplete active runtime-support row' support_window_rows plex "$tmp_dir/empty-field.tsv"

mutated_helper="$tmp_dir/support-window-without-shadow.sh"
sed 's/ || $5 == "shadow_eligible"//' tools/ci/lib/support-window.sh >"$mutated_helper"
set +e
mutated_output="$(bash -c '. "$1"; support_window_rows plex "$2"' _ "$mutated_helper" "$fixture" 2>"$tmp_dir/mutated.err")"
mutated_rc=$?
set -e
[ "$mutated_rc" -eq 0 ] || fail "shadow-status mutation failed before output comparison: stderr=[$(cat "$tmp_dir/mutated.err")]"
if [ "$mutated_output" = "$(cat "$expected_plex")" ]; then
  fail "shadow-status mutation was not detected"
fi
if grep -Fq 'plex-shadow' <<<"$mutated_output"; then
  fail "shadow-status mutation retained the removed shadow row: output=[$mutated_output]"
fi

printf 'support window tests passed\n'
