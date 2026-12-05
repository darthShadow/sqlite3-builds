#!/usr/bin/env bash
set -euo pipefail

. ./tools/ci/lib/assertions.sh
. ./tools/ci/lib/support-window.sh

bad_signal_re='\bSQLITE_(ERROR|INTERNAL|NOMEM|IOERR|CORRUPT|FULL|CANTOPEN|PROTOCOL|MISMATCH|MISUSE|NOTADB|FORMAT|AUTH)\b|database disk image is malformed|Cannot create table|no such function|no such collation|Failed to open'

fail() {
  echo "FATAL: $*" >&2
  exit 1
}

. ./pins/versions.env

[ -n "${SQLITE_VERSION_DOTTED:-}" ] || fail "SQLITE_VERSION_DOTTED is not set in pins/versions.env"

assert_eq() {
  expected=$1
  actual=$2
  context=$3
  [ "$expected" = "$actual" ] || fail "$context: expected [$expected], actual [$actual]"
}

fixture() {
  printf 'tests/fixtures/%s\n' "$1"
}

tmpdir="$(mktemp -d /tmp/mod-bake-assertions-test.XXXXXX)"
trap 'rm -rf "$tmpdir"' EXIT

render_fixture() {
  name=$1
  rendered="${tmpdir}/${name}"
  sed "s/@SQLITE_VERSION_DOTTED@/${SQLITE_VERSION_DOTTED}/g" "$(fixture "$name")" > "$rendered"
  printf '%s\n' "$rendered"
}

run_expect_fail() {
  context=$1
  shift
  set +e
  bash -c '. ./tools/ci/lib/assertions.sh; "$@"' _ "$@" >/tmp/mod-bake-negative.out 2>/tmp/mod-bake-negative.err
  rc=$?
  set -e
  if [ "$rc" -eq 0 ]; then
    cat /tmp/mod-bake-negative.out >&2
    cat /tmp/mod-bake-negative.err >&2
    fail "$context: expected non-zero exit"
  fi
}

emby_run2="$(render_fixture mod-bake-emby-run2-pass.txt)"
emby_run3="$(render_fixture mod-bake-emby-run3-pass.txt)"
plex_run1="$(fixture mod-bake-plex-amd64-run1-pass.txt)"

assert_eq "1" "$(fixed_count 'event=config-updated tag=MaxLibraryDbConnections' "$emby_run2")" "fixed_count"
require_grep 'event=skip-already-current' "$emby_run2" "skip marker should be present"
require_egrep 'arch=linux-x86_64-v(2|3)' "$emby_run2" "arch marker should match"
reject_grep 'event=installed' "$emby_run2" "installed marker should be absent"
assert_component_present "$emby_run2" "run 2"
assert_no_bad_signal "$emby_run2" "run 2" "$bad_signal_re"
assert_common_run "$emby_run2" "run 2" 'arch=linux-x86_64-v(2|3)' "$bad_signal_re"
assert_swap_run "$emby_run2" "run 2" skip
assert_runtime_load "$emby_run2" "run 2" emby "$SQLITE_VERSION_DOTTED"
assert_plex_run "$plex_run1" "run 1" installed amd64 'arch=linux-x86_64-v(2|3)' "$bad_signal_re"
assert_emby_tag_transition "$emby_run2" MaxLibraryDbConnections "run 2"
assert_emby_tag_transition "$emby_run2" MaxAuthDbConnections "run 2"
assert_emby_tag_transition "$emby_run2" MaxOtherDbConnections "run 2"
assert_emby_tag_transition "$emby_run2" EnableSqLiteMmio "run 2"
assert_emby_run3_idempotent "$emby_run3"

run_expect_fail "require_grep missing marker" require_grep missing "$(fixture mod-bake-require-missing.txt)" "missing marker"
run_expect_fail "require_egrep missing marker" require_egrep 'arch=linux-arm64' "$emby_run2" "missing arch"
run_expect_fail "reject_grep unexpected marker" reject_grep 'event=skip-already-current' "$emby_run2" "unexpected skip"
run_expect_fail "assert_component_present missing component" assert_component_present "$(fixture mod-bake-component-missing.txt)" "run 1"
run_expect_fail "assert_no_bad_signal detects signal" assert_no_bad_signal "$(fixture mod-bake-bad-signal.txt)" "run 1" "$bad_signal_re"
run_expect_fail "assert_common_run missing arch" assert_common_run "$emby_run2" "run 2" 'arch=linux-arm64' "$bad_signal_re"

run_expect_fail "assert_swap_run installed missing installed" assert_swap_run "$(fixture mod-bake-swap-missing-installed.txt)" "run 1" installed
run_expect_fail "assert_swap_run skip missing skip" assert_swap_run "$(fixture mod-bake-swap-missing-skip.txt)" "run 2" skip
run_expect_fail "assert_swap_run skip reinstalled" assert_swap_run "$(fixture mod-bake-swap-reinstalled.txt)" "run 2" skip

run_expect_fail "assert_runtime_load missing version" assert_runtime_load "$(fixture mod-bake-runtime-missing-version.txt)" "run 1" emby "$SQLITE_VERSION_DOTTED"
run_expect_fail "assert_runtime_load wrong version" assert_runtime_load "$(fixture mod-bake-runtime-wrong-version.txt)" "run 1" emby "$SQLITE_VERSION_DOTTED"
run_expect_fail "assert_runtime_load missing mmap" assert_runtime_load "$(render_fixture mod-bake-runtime-missing-mmap.txt)" "run 1" emby "$SQLITE_VERSION_DOTTED"
run_expect_fail "assert_runtime_load missing trace" assert_runtime_load "$(render_fixture mod-bake-runtime-missing-trace.txt)" "run 1" emby "$SQLITE_VERSION_DOTTED"
run_expect_fail "assert_runtime_load missing open" assert_runtime_load "$(render_fixture mod-bake-runtime-missing-open.txt)" "run 1" emby "$SQLITE_VERSION_DOTTED"
run_expect_fail "assert_runtime_load rc21" assert_runtime_load "$(render_fixture mod-bake-runtime-rc21.txt)" "run 1" emby "$SQLITE_VERSION_DOTTED"
run_expect_fail "assert_plex_run missing pool patch" assert_plex_run "$(fixture mod-bake-plex-missing-patched.txt)" "run 1" installed amd64 'arch=linux-x86_64-v(2|3)' "$bad_signal_re"

run_expect_fail "assert_emby_tag_transition zero markers" assert_emby_tag_transition "$(fixture mod-bake-emby-transition-zero.txt)" MaxLibraryDbConnections "run 2"
run_expect_fail "assert_emby_tag_transition two different markers" assert_emby_tag_transition "$(fixture mod-bake-emby-transition-two-different.txt)" MaxLibraryDbConnections "run 2"
run_expect_fail "assert_emby_tag_transition config write failed" assert_emby_tag_transition "$(fixture mod-bake-emby-transition-write-failed.txt)" MaxLibraryDbConnections "run 2"
run_expect_fail "assert_emby_tag_transition ambiguous element" assert_emby_tag_transition "$(fixture mod-bake-emby-transition-ambiguous-element.txt)" MaxLibraryDbConnections "run 2"
run_expect_fail "emby_tag_forms unsupported" emby_tag_forms UnsupportedTag

run_expect_fail "assert_emby_run3_idempotent updated" assert_emby_run3_idempotent "$(fixture mod-bake-emby-run3-updated.txt)"
run_expect_fail "assert_emby_run3_idempotent write failed" assert_emby_run3_idempotent "$(fixture mod-bake-emby-run3-write-failed.txt)"
run_expect_fail "assert_emby_run3_idempotent total break" assert_emby_run3_idempotent "$(fixture mod-bake-emby-run3-total-break.txt)"

shadow_untouched="$tmpdir/shadow-untouched.log"
printf '%s\n' 'level=warn component=sqlite3-lsio-mod mod=plex event=shadow-not-enabled support_status=shadow_eligible' >"$shadow_untouched"
assert_shadow_untouched "$shadow_untouched" "shadow untouched control"
for marker in 'event=installed' 'plex_patch event=source-id-patched' 'pool_patch event=patched' 'event=shadow-active'; do
  planted="$tmpdir/shadow-untouched-${marker//[^A-Za-z0-9]/-}.log"
  cp "$shadow_untouched" "$planted"
  printf '%s\n' "$marker" >>"$planted"
  run_expect_fail "shadow untouched rejects $marker" assert_shadow_untouched "$planted" "shadow untouched negative"
done

shadow_marker="$tmpdir/shadow-marker.log"
printf '%s\n' '[sqlite3-builds-obs] 2026-09-11T00:00:00Z 1 1 observability event=rewrite_shadow_mode state=on' >"$shadow_marker"
assert_library_shadow_marker "$shadow_marker" "shadow marker present control" present
: >"$tmpdir/shadow-marker-absent.log"
assert_library_shadow_marker "$tmpdir/shadow-marker-absent.log" "shadow marker absent control" absent
run_expect_fail "shadow marker present rejects zero" assert_library_shadow_marker "$tmpdir/shadow-marker-absent.log" "shadow marker zero negative" present
cp "$shadow_marker" "$tmpdir/shadow-marker-two.log"
cat "$shadow_marker" >>"$tmpdir/shadow-marker-two.log"
run_expect_fail "shadow marker present rejects two" assert_library_shadow_marker "$tmpdir/shadow-marker-two.log" "shadow marker two negative" present
run_expect_fail "shadow marker absent rejects one" assert_library_shadow_marker "$shadow_marker" "shadow marker absent negative" absent

shadow_override_log="$tmpdir/shadow-override.log"
shadow_override_value="$tmpdir/shadow-override-value"
printf '%s\n' 'level=info component=sqlite3-lsio-mod mod=plex event=shadow-setting-overridden' >"$shadow_override_log"
printf '1\n' >"$shadow_override_value"
assert_shadow_override "$shadow_override_log" "shadow override control" "$shadow_override_value"
printf '0\n' >"$tmpdir/shadow-override-zero"
run_expect_fail "shadow override rejects zero" assert_shadow_override "$shadow_override_log" "shadow override zero negative" "$tmpdir/shadow-override-zero"
run_expect_fail "shadow override rejects missing file" assert_shadow_override "$shadow_override_log" "shadow override missing negative" "$tmpdir/shadow-override-missing"
cp "$shadow_override_log" "$tmpdir/shadow-override-failed.log"
printf '%s\n' 'level=warn component=sqlite3-lsio-mod mod=plex event=shadow-override-failed' >>"$tmpdir/shadow-override-failed.log"
run_expect_fail "shadow override rejects failure" assert_shadow_override "$tmpdir/shadow-override-failed.log" "shadow override failure negative" "$shadow_override_value"

coverage_expected="$tmpdir/coverage-expected.tsv"
coverage_observed="$tmpdir/coverage-observed.tsv"
printf 'plex-supported\tnormal_install\nplex-shadow\tshadow_no_opt_in\n' >"$coverage_expected"
cp "$coverage_expected" "$coverage_observed"
assert_smoke_coverage "$coverage_expected" "$coverage_observed"
printf 'plex-supported\tnormal_install\n' >"$tmpdir/coverage-missing.tsv"
run_expect_fail "coverage rejects missing shadow id" assert_smoke_coverage "$coverage_expected" "$tmpdir/coverage-missing.tsv"
cp "$coverage_expected" "$tmpdir/coverage-duplicate.tsv"
printf 'plex-supported\tnormal_install\n' >>"$tmpdir/coverage-duplicate.tsv"
run_expect_fail "coverage rejects duplicate key" assert_smoke_coverage "$coverage_expected" "$tmpdir/coverage-duplicate.tsv"
cp "$coverage_expected" "$tmpdir/coverage-unexpected.tsv"
printf 'plex-extra\tnormal_install\n' >>"$tmpdir/coverage-unexpected.tsv"
run_expect_fail "coverage rejects unexpected key" assert_smoke_coverage "$coverage_expected" "$tmpdir/coverage-unexpected.tsv"

shadow_candidate_pass="$tmpdir/shadow-candidate-pass.log"
cat >"$shadow_candidate_pass" <<'EOF_SHADOW_PASS'
[sqlite3-builds-obs] 2026-09-11T00:00:00Z 1 1 observability event=rewrite_shadow_mode state=on
[sqlite3-builds-obs] 2026-09-11T00:00:01Z 1 1 plex_fts event=rewrite_shadowed target=plex mode=fts+tag_type db=0x1 sample=first count=1 source_corr=1 corr=2 source_sql="select tags.id from tags join fts4_tag_titles_icu on fts4_tag_titles_icu.rowid=tags.id where fts4_tag_titles_icu.tag match 'Django*' and tag_type=6" sql="select tags.id from tags join fts4_tag_titles_icu on fts4_tag_titles_icu.rowid=tags.id where fts4_tag_titles_icu.tag match 'Django*' and unlikely(tag_type=6)"
[sqlite3-builds-obs] 2026-09-11T00:00:01Z 1 1 trace_stmt sql="select tags.id from tags join fts4_tag_titles_icu on fts4_tag_titles_icu.rowid=tags.id where fts4_tag_titles_icu.tag match 'Django*' and tag_type=6"
EOF_SHADOW_PASS
assert_library_shadow_marker "$shadow_candidate_pass" "shadow candidate control" present
assert_shadow_candidate "$shadow_candidate_pass" "shadow candidate control"

shadow_no_candidate="$tmpdir/shadow-no-candidate.log"
printf '%s\n' '[sqlite3-builds-obs] 2026-09-11T00:00:00Z 1 1 observability event=rewrite_shadow_mode state=on' >"$shadow_no_candidate"
run_expect_fail "shadow candidate missing" assert_shadow_candidate "$shadow_no_candidate" "shadow no-candidate negative"

shadow_rewritten="$tmpdir/shadow-rewritten.log"
cat >"$shadow_rewritten" <<'EOF_SHADOW_REWRITTEN'
[sqlite3-builds-obs] 2026-09-11T00:00:00Z 1 1 observability event=rewrite_shadow_mode state=on
[sqlite3-builds-obs] 2026-09-11T00:00:01Z 1 1 plex_fts event=rewrite_shadowed target=plex mode=fts+tag_type db=0x1 sample=first count=1 source_sql="select tag_type=6" sql="select unlikely(tag_type=6)"
[sqlite3-builds-obs] 2026-09-11T00:00:01Z 1 1 trace_stmt sql="select unlikely(tag_type=6)"
[sqlite3-builds-obs] 2026-09-11T00:00:01Z 1 1 plex_fts event=rewrite_applied target=plex mode=fts+tag_type
EOF_SHADOW_REWRITTEN
run_expect_fail "shadow candidate rewritten" assert_shadow_candidate "$shadow_rewritten" "shadow rewritten-SQL negative"

shadow_source_field_wrong="$tmpdir/shadow-source-field-wrong.log"
cat >"$shadow_source_field_wrong" <<'EOF_SHADOW_SOURCE_FIELD_WRONG'
[sqlite3-builds-obs] 2026-09-11T00:00:00Z 1 1 observability event=rewrite_shadow_mode state=on
[sqlite3-builds-obs] 2026-09-11T00:00:01Z 1 1 plex_fts event=rewrite_shadowed target=plex mode=fts+tag_type db=0x1 sample=first count=1 source_corr=1 corr=2 source_sql="select 1" sql="select tags.id from tags join fts4_tag_titles_icu on fts4_tag_titles_icu.rowid=tags.id where fts4_tag_titles_icu.tag match 'Django*' and tag_type=6"
[sqlite3-builds-obs] 2026-09-11T00:00:01Z 1 1 trace_stmt sql="select tags.id from tags join fts4_tag_titles_icu on fts4_tag_titles_icu.rowid=tags.id where fts4_tag_titles_icu.tag match 'Django*' and tag_type=6"
EOF_SHADOW_SOURCE_FIELD_WRONG
run_expect_fail "shadow candidate rejects wrong source_sql" assert_shadow_candidate "$shadow_source_field_wrong" "shadow wrong-source negative"

shadow_trace_missing="$tmpdir/shadow-trace-missing.log"
cat >"$shadow_trace_missing" <<'EOF_SHADOW_TRACE_MISSING'
[sqlite3-builds-obs] 2026-09-11T00:00:00Z 1 1 observability event=rewrite_shadow_mode state=on
[sqlite3-builds-obs] 2026-09-11T00:00:01Z 1 1 plex_fts event=rewrite_shadowed target=plex mode=fts+tag_type db=0x1 sample=first count=1 source_corr=1 corr=2 source_sql="select tags.id from tags join fts4_tag_titles_icu on fts4_tag_titles_icu.rowid=tags.id where fts4_tag_titles_icu.tag match 'Django*' and tag_type=6" sql="select tags.id from tags join fts4_tag_titles_icu on fts4_tag_titles_icu.rowid=tags.id where fts4_tag_titles_icu.tag match 'Django*' and unlikely(tag_type=6)"
EOF_SHADOW_TRACE_MISSING
run_expect_fail "shadow candidate requires original STMT" assert_shadow_candidate "$shadow_trace_missing" "shadow missing-STMT negative"

emby_shadow_pass="$tmpdir/emby-shadow-pass.log"
cat >"$emby_shadow_pass" <<'EOF_EMBY_SHADOW_PASS'
level=info component=sqlite3-lsio-mod mod=emby event=shadow-active arch=linux-x86_64-v3 server_id=emby-4.10.3 support_status=shadow_eligible
[sqlite3-builds-obs] 2026-09-11T00:00:00Z 1 1 observability event=rewrite_shadow_mode state=on
[sqlite3-builds-obs] 2026-09-11T00:00:01Z 1 1 trace_stmt sql="select 1"
EOF_EMBY_SHADOW_PASS
assert_emby_shadow_run "$emby_shadow_pass" "emby shadow control"

emby_shadow_two_records="$tmpdir/emby-shadow-two-records.log"
cp "$emby_shadow_pass" "$emby_shadow_two_records"
printf '%s\n' '[sqlite3-builds-obs] 2026-09-11T00:00:02Z 2 2 observability event=rewrite_shadow_mode state=on' >>"$emby_shadow_two_records"
assert_emby_shadow_run "$emby_shadow_two_records" "emby shadow two-process control"

emby_shadow_no_active="$tmpdir/emby-shadow-no-active.log"
grep -Fv 'event=shadow-active' "$emby_shadow_pass" >"$emby_shadow_no_active"
run_expect_fail "emby shadow requires shadow-active" assert_emby_shadow_run "$emby_shadow_no_active" "emby shadow missing-active negative"

emby_shadow_no_mode="$tmpdir/emby-shadow-no-mode.log"
grep -Fv 'rewrite_shadow_mode' "$emby_shadow_pass" >"$emby_shadow_no_mode"
run_expect_fail "emby shadow requires shadow-mode record" assert_emby_shadow_run "$emby_shadow_no_mode" "emby shadow missing-mode negative"

emby_shadow_applied="$tmpdir/emby-shadow-applied.log"
cp "$emby_shadow_pass" "$emby_shadow_applied"
printf '%s\n' '[sqlite3-builds-obs] 2026-09-11T00:00:03Z 1 1 emby_fts event=rewrite_applied target=emby mode=emby_fts' >>"$emby_shadow_applied"
run_expect_fail "emby shadow rejects rewrite_applied" assert_emby_shadow_run "$emby_shadow_applied" "emby shadow applied negative"

candidate_support="$tmpdir/candidate-support.tsv"
cat >"$candidate_support" <<'EOF_CANDIDATE_SUPPORT'
mod	server_id	image_ref	compat_group	status	review_ref	notes	bundled_sqlite_source_id
plex	plex-supported	image:supported	icu69	supported	review	active	2022-09-29 15:55:41 a29f9949895322123f7c38fbe94c649a9d6e6c9cd0c3b41c96d694552f26b309
plex	plex-shadow	image:shadow	icu69	shadow_eligible	review	active	2022-09-29 15:55:41 a29f9949895322123f7c38fbe94c649a9d6e6c9cd0c3b41c96d694552f26b309
plex	plex-pending	image:pending	icu69	pending_pool_review	review	ineligible	-
plex	plex-unsupported	image:unsupported	icu69	unsupported	review	unsupported	-
emby	emby-ineligible	image:emby	generic	supported	review	other mod	-
EOF_CANDIDATE_SUPPORT
candidate_rows="$tmpdir/candidate-rows.tsv"
support_window_rows plex "$candidate_support" >"$candidate_rows"
cat >"$tmpdir/candidate-expected.tsv" <<'EOF_CANDIDATE_EXPECTED'
plex-supported	image:supported	icu69	supported
plex-shadow	image:shadow	icu69	shadow_eligible
EOF_CANDIDATE_EXPECTED
cmp -s "$tmpdir/candidate-expected.tsv" "$candidate_rows" || fail "mod-bake candidate window included an ineligible state"
for state in pending unsupported ineligible; do
  cp "$candidate_rows" "$tmpdir/candidate-${state}.tsv"
  printf 'plex-%s\timage:%s\ticu69\t%s\n' "$state" "$state" "$state" >>"$tmpdir/candidate-${state}.tsv"
  run_expect_fail "candidate window rejects ${state}" cmp -s \
    "$tmpdir/candidate-expected.tsv" "$tmpdir/candidate-${state}.tsv"
done
invalid_candidate_support="$tmpdir/candidate-invalid.tsv"
sed 's/unsupported\treview/invalid\treview/' "$candidate_support" >"$invalid_candidate_support"
run_expect_fail "candidate window rejects invalid status" support_window_rows plex "$invalid_candidate_support"
grep -Fq 'support_window_rows "$MATRIX_MOD" pins/runtime-support.tsv > "$support_rows"' tools/ci/mod-bake-smoke.sh ||
  fail "mod-bake does not consume the closed candidate window"
grep -Fq '[ -s "$support_rows" ] || {' tools/ci/mod-bake-smoke.sh ||
  fail "mod-bake does not reject an empty candidate window"

printf 'mod bake assertions tests passed\n'
