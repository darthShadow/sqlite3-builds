#!/usr/bin/env bash
set -euo pipefail

. ./lsio-mods/shared/cont-init-fragments/logging.sh
. ./lsio-mods/shared/cont-init-fragments/manifest-parser.sh
. ./lsio-mods/shared/cont-init-fragments/selector.sh

fail() { printf 'FATAL: %s\n' "$*" >&2; exit 1; }
tmp_root="$(mktemp -d "${TMPDIR:-/tmp}/lsio-shadow-phase.XXXXXX")"
trap 'rm -rf "$tmp_root"' EXIT
manifest="$tmp_root/baked-pins.txt"
arch=linux-arm64
sha=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
old='2022-09-29 15:55:41 a29f9949895322123f7c38fbe94c649a9d6e6c9cd0c3b41c96d694552f26b309'
new='2026-07-24 19:02:57 bf7c7f30031888f4e796e429ab3978879485813aaca6f641c7b33e4e09459bcc'
cat >"$manifest" <<EOF_MANIFEST
meta|4|release_tag|test|generated_at|2026-09-11T00:00:00Z
artifact|2|plex|plex-shadow|$arch|icu69|artifacts/$arch/icu69/libsqlite3.so|/usr/lib/plexmediaserver/lib/libsqlite3.so|$sha|shadow_eligible
source-id|1|plex|plex-shadow|$arch|$old|$new
artifact|2|emby|emby-supported|$arch|generic|artifacts/$arch/generic/libsqlite3.so|/app/emby/lib/libsqlite3.so.3.49.2|$sha|supported
EOF_MANIFEST

for value in __unset 1 '' false; do
  if [ "$value" = __unset ]; then unset SQLITE3_DISABLE_SHADOW_MODE; else export SQLITE3_DISABLE_SHADOW_MODE="$value"; fi
  output="$(selected_artifact_status plex "$arch" "$manifest" plex-shadow)" || fail "shadow status accessor failed"
  [ "$output" = shadow_eligible ] || fail "shadow status mismatch: $output"
done

export SQLITE3_DISABLE_SHADOW_MODE=0
log="$tmp_root/shadow.log"
sqlite3_mod_apply_shadow_decision plex "$arch" "$manifest" plex-shadow >"$tmp_root/shadow.out" 2>"$log"
grep -Fq 'event=shadow-active' "$tmp_root/shadow.out" || fail "shadow-active marker missing"

sqlite3_mod_container_env_dir="$tmp_root/container-environment"
mkdir -p "$sqlite3_mod_container_env_dir"
sqlite3_mod_apply_shadow_decision emby "$arch" "$manifest" emby-supported >"$tmp_root/supported.out" 2>"$tmp_root/supported.log"
[ "$(cat "$sqlite3_mod_container_env_dir/SQLITE3_DISABLE_SHADOW_MODE")" = 1 ] || fail "supported override value mismatch"
grep -Fq 'event=shadow-setting-overridden' "$tmp_root/supported.out" || fail "supported override marker missing"

for run in \
  lsio-mods/plex/root-fs/etc/s6-overlay/s6-rc.d/init-mod-sqlite3-swap/run \
  lsio-mods/emby/root-fs/etc/s6-overlay/s6-rc.d/init-mod-sqlite3-swap/run; do
  grep -Fq 'sqlite3_mod_apply_shadow_decision' "$run" || fail "shadow decision missing from $run"
done

sha_file() { sha256sum "$1" | awk '{print $1}'; }

assert_file_content() {
  local expected="$1" actual="$2" context="$3"
  cmp -s "$expected" "$actual" || fail "$context: files differ: $expected $actual"
}

assert_log() {
  local needle="$1" path="$2" context="$3"
  grep -Fq "$needle" "$path" || fail "$context: missing [$needle], output=[$(cat "$path")]"
}

mkdir -p "$tmp_root/bin"
cat >"$tmp_root/bin/uname" <<'EOF_UNAME'
#!/usr/bin/env bash
printf 'arm64\n'
EOF_UNAME
chmod +x "$tmp_root/bin/uname"
real_mv="$(command -v mv)"
cat >"$tmp_root/bin/mv" <<'EOF_MV'
#!/usr/bin/env bash
destination="${!#}"
if [ "${FAIL_SHADOW_OVERRIDE_MV:-0}" = 1 ] && [ "${destination##*/}" = SQLITE3_DISABLE_SHADOW_MODE ]; then
  exit 1
fi
exec "$REAL_MV" "$@"
EOF_MV
chmod +x "$tmp_root/bin/mv"
export REAL_MV="$real_mv"

pool_old='00112233445566778899aabbccddeeff'
pool_new='ff112233445566778899aabbccddeeff'

setup_phase_case() {
  local name="$1"
  case_mod="$2"
  case_status="$3"
  case_root="$tmp_root/$name"
  fixture="$case_root/root"
  mod_root="$fixture/opt/sqlite3-lsio-mod"
  lib_root="$mod_root/lib"
  env_dir="$case_root/container-environment"
  if [ "$case_mod" = plex ]; then compat=icu69; else compat=generic; fi
  artifact="$mod_root/artifacts/linux-arm64/$compat/libsqlite3.so"
  manifest="$mod_root/baked-pins.txt"
  mkdir -p "$lib_root" "$(dirname "$artifact")" "$env_dir"
  cp lsio-mods/shared/cont-init-fragments/{logging,sha,arch,manifest-parser,selector,atomic-write,swap}.sh "$lib_root/"
  [ "$case_mod" != plex ] || cp lsio-mods/shared/cont-init-fragments/plex-patch.sh "$lib_root/"
  printf '%s replacement\n' "$case_mod" >"$artifact"
  artifact_sha="$(sha_file "$artifact")"

  if [ "$case_mod" = plex ]; then
    target="$fixture/usr/lib/plexmediaserver/lib/libsqlite3.so"
    pms="$fixture/usr/lib/plexmediaserver/Plex Media Server"
    scanner="$fixture/usr/lib/plexmediaserver/Plex Media Scanner"
    mkdir -p "$(dirname "$target")"
    printf 'plex bundled\n' >"$target"
    printf '%s' "$pool_old" | xxd -r -p >"$pms"
    printf '%s' "$old" >>"$pms"
    printf '%s' '102132435465768798a9bacbdcedfe0f' | xxd -r -p >"$scanner"
    printf '%s' "$pool_new" | xxd -r -p >"$case_root/pms-patched"
    printf '%s' "$old" >>"$case_root/pms-patched"
    printf '%s' "$pool_new" | xxd -r -p >"$case_root/pms-source-patched"
    printf '%s' "$new" >>"$case_root/pms-source-patched"
    printf '%s' 'ef2132435465768798a9bacbdcedfe0f' | xxd -r -p >"$case_root/scanner-patched"
    for soname in libicuucplex.so.69 libicui18nplex.so.69 libicudataplex.so.69; do
      printf '%s\n' "$soname" >"$(dirname "$target")/$soname"
    done
    cat >"$manifest" <<EOF_PLEX
meta|4|release_tag|test|generated_at|2026-09-11T00:00:00Z
detect|1|plex|plex-fixture|linux-arm64|plex_pms:pristine|$pms|$(sha_file "$pms")
detect|1|plex|plex-fixture|linux-arm64|plex_pms:patched|$pms|$(sha_file "$case_root/pms-patched")
detect|1|plex|plex-fixture|linux-arm64|plex_pms:source-id-patched|$pms|$(sha_file "$case_root/pms-source-patched")
detect|1|plex|plex-fixture|linux-arm64|plex_scanner:pristine|$scanner|$(sha_file "$scanner")
detect|1|plex|plex-fixture|linux-arm64|plex_scanner:patched|$scanner|$(sha_file "$case_root/scanner-patched")
artifact|2|plex|plex-fixture|linux-arm64|icu69|artifacts/linux-arm64/icu69/libsqlite3.so|$target|$artifact_sha|$case_status
source-id|1|plex|plex-fixture|linux-arm64|$old|$new
pre|2|plex|plex-fixture|linux-arm64|target_sqlite|fixture|-|$target|$(sha_file "$target")
pre|2|plex|plex-fixture|linux-arm64|plex_icu_linked:libicuucplex.so.69|fixture|-|$(dirname "$target")/libicuucplex.so.69|$(sha_file "$(dirname "$target")/libicuucplex.so.69")
pre|2|plex|plex-fixture|linux-arm64|plex_icu_linked:libicui18nplex.so.69|fixture|-|$(dirname "$target")/libicui18nplex.so.69|$(sha_file "$(dirname "$target")/libicui18nplex.so.69")
pre|2|plex|plex-fixture|linux-arm64|plex_icu_linked:libicudataplex.so.69|fixture|-|$(dirname "$target")/libicudataplex.so.69|$(sha_file "$(dirname "$target")/libicudataplex.so.69")
pool-site|1|plex|plex-fixture|linux-arm64|$pms|pms-site|0|0|$pool_old|$pool_new
pool-site|1|plex|plex-fixture|linux-arm64|$scanner|scanner-site|0|0|102132435465768798a9bacbdcedfe0f|ef2132435465768798a9bacbdcedfe0f
EOF_PLEX
  else
    target="$fixture/app/emby/lib/libsqlite3.so.3.49.2"
    deps="$fixture/app/emby/system/EmbyServer.deps.json"
    dll="$fixture/app/emby/system/EmbyServer.dll"
    mkdir -p "$(dirname "$target")" "$(dirname "$deps")"
    printf 'emby bundled\n' >"$target"
    printf 'deps\n' >"$deps"
    printf 'dll\n' >"$dll"
    cat >"$manifest" <<EOF_EMBY
meta|4|release_tag|test|generated_at|2026-09-11T00:00:00Z
detect|1|emby|emby-fixture|linux-arm64|emby_deps|$deps|$(sha_file "$deps")
detect|1|emby|emby-fixture|linux-arm64|emby_dll|$dll|$(sha_file "$dll")
artifact|2|emby|emby-fixture|linux-arm64|generic|artifacts/linux-arm64/generic/libsqlite3.so|$target|$artifact_sha|$case_status
pre|2|emby|emby-fixture|linux-arm64|target_sqlite|fixture|-|$target|$(sha_file "$target")
EOF_EMBY
  fi
  baseline_copy="$case_root/baseline"
  artifact_copy="$case_root/artifact"
  cp "$target" "$baseline_copy"
  cp "$artifact" "$artifact_copy"
  swap_script="$case_root/swap"
  cp "lsio-mods/$case_mod/root-fs/etc/s6-overlay/s6-rc.d/init-mod-sqlite3-swap/run" "$swap_script"
  sed -i.bak "s|/opt/sqlite3-lsio-mod|$mod_root|g; s|/usr/lib/plexmediaserver|$fixture/usr/lib/plexmediaserver|g" "$swap_script"
  rm -f "$swap_script.bak"
  chmod +x "$swap_script"
  if [ "$case_mod" = plex ]; then
    patch_script="$case_root/plexpatch"
    cp lsio-mods/plex/root-fs/etc/s6-overlay/s6-rc.d/init-mod-sqlite3-plexpatch/run "$patch_script"
    sed -i.bak "s|/opt/sqlite3-lsio-mod|$mod_root|g" "$patch_script"
    rm -f "$patch_script.bak"
    chmod +x "$patch_script"
  fi
}

run_swap() {
  local name="$1"
  swap_log="$case_root/$name.log"
  set +e
  PATH="$tmp_root/bin:$PATH" sqlite3_mod_container_env_dir="$env_dir" bash "$swap_script" >"$swap_log" 2>&1
  swap_rc=$?
  set -e
  [ "$swap_rc" -eq 0 ] || fail "$name swap exited $swap_rc: $(cat "$swap_log")"
}

run_plex_patch() {
  patch_log="$case_root/plexpatch.log"
  PATH="$tmp_root/bin:$PATH" bash "$patch_script" >"$patch_log" 2>&1
}

for phase_script in \
  lsio-mods/plex/root-fs/etc/s6-overlay/s6-rc.d/init-mod-sqlite3-swap/run \
  lsio-mods/emby/root-fs/etc/s6-overlay/s6-rc.d/init-mod-sqlite3-swap/run; do
  shadow_line="$(grep -n 'sqlite3_mod_apply_shadow_decision' "$phase_script" | cut -d: -f1)"
  current_line="$(grep -n 'selected_artifact_is_current' "$phase_script" | cut -d: -f1)"
  [ "$shadow_line" -lt "$current_line" ] || fail "shadow decision runs after current-artifact exit in $phase_script"
done

for phase_mod in plex emby; do
  for value in __unset 1 '' false; do
    setup_phase_case "$phase_mod-ineligible-${value:-empty}" "$phase_mod" shadow_eligible
    if [ "$value" = __unset ]; then unset SQLITE3_DISABLE_SHADOW_MODE; else export SQLITE3_DISABLE_SHADOW_MODE="$value"; fi
    run_swap ineligible
    assert_file_content "$baseline_copy" "$target" "$phase_mod ineligible target"
    [ ! -e "$target.bundled.bak" ] || fail "$phase_mod ineligible path created a backup"
    assert_log 'event=shadow-not-enabled' "$swap_log" "$phase_mod ineligible selection"
    if [ "$phase_mod" = plex ]; then
      grep -aFq "$old" "$pms" || fail "Plex ineligible PMS changed"
      grep -aFq '102132435465768798a9bacbdcedfe0f' <(od -An -tx1 -v "$scanner" | tr -d ' \n') || fail "Plex ineligible Scanner changed"
    fi
  done
done
unset SQLITE3_DISABLE_SHADOW_MODE

for phase_mod in plex emby; do
  setup_phase_case "$phase_mod-shadow-active" "$phase_mod" shadow_eligible
  export SQLITE3_DISABLE_SHADOW_MODE=0
  run_swap active
  assert_file_content "$artifact_copy" "$target" "$phase_mod shadow-active install"
  assert_log 'event=shadow-active' "$swap_log" "$phase_mod shadow-active marker"
  [ ! -e "$env_dir/SQLITE3_DISABLE_SHADOW_MODE" ] || fail "$phase_mod shadow-active wrote an override"
  if [ "$phase_mod" = plex ]; then
    run_plex_patch
    LC_ALL=C grep -aFq "$new" "$pms" || fail "Plex shadow-active patch did not use selected source-id row"
    assert_log 'event=complete' "$patch_log" 'Plex shadow-active patch'
  fi
done

for inactive_status in pending_pool_review unsupported unknown; do
  setup_phase_case "emby-$inactive_status" emby "$inactive_status"
  export SQLITE3_DISABLE_SHADOW_MODE=0
  if [ "$inactive_status" = unsupported ]; then
    awk -F'|' 'BEGIN { OFS="|" } $1!="artifact" && $1!="pre" { print } END { print "unsupported|1|emby|emby-fixture|linux-arm64|generic|fixture" }' "$manifest" >"$manifest.tmp"
    mv "$manifest.tmp" "$manifest"
  fi
  run_swap "$inactive_status"
  assert_file_content "$baseline_copy" "$target" "Emby $inactive_status target"
  [ ! -e "$target.bundled.bak" ] || fail "Emby $inactive_status created a backup"
  if [ "$inactive_status" = unsupported ]; then
    assert_log 'event=unsupported-server' "$swap_log" 'Emby unsupported status'
  else
    assert_log 'event=invalid-support-status' "$swap_log" "Emby $inactive_status status"
  fi
done

for phase_mod in plex emby; do
  setup_phase_case "$phase_mod-supported-restart" "$phase_mod" supported
  export SQLITE3_DISABLE_SHADOW_MODE=0
  printf '0\n' >"$env_dir/SQLITE3_DISABLE_SHADOW_MODE"
  run_swap install
  printf '1\n' >"$case_root/expected-one"
  assert_file_content "$case_root/expected-one" "$env_dir/SQLITE3_DISABLE_SHADOW_MODE" "$phase_mod supported override"
  assert_file_content "$artifact_copy" "$target" "$phase_mod supported install"
  printf '0\n' >"$env_dir/SQLITE3_DISABLE_SHADOW_MODE"
  run_swap restart
  assert_file_content "$case_root/expected-one" "$env_dir/SQLITE3_DISABLE_SHADOW_MODE" "$phase_mod restart override"
  assert_log 'event=shadow-setting-overridden' "$swap_log" "$phase_mod restart override marker"
  assert_log 'event=skip-already-current' "$swap_log" "$phase_mod restart current marker"

  setup_phase_case "$phase_mod-supported-missing-env" "$phase_mod" supported
  export SQLITE3_DISABLE_SHADOW_MODE=0
  env_dir="$case_root/missing-environment"
  run_swap missing-env
  assert_file_content "$artifact_copy" "$target" "$phase_mod missing-env install"
  assert_log 'event=shadow-override-failed reason=missing-container-environment' "$swap_log" "$phase_mod missing-env warning"

  setup_phase_case "$phase_mod-supported-mv-failure" "$phase_mod" supported
  export SQLITE3_DISABLE_SHADOW_MODE=0 FAIL_SHADOW_OVERRIDE_MV=1
  printf '0\n' >"$env_dir/SQLITE3_DISABLE_SHADOW_MODE"
  run_swap mv-failure
  unset FAIL_SHADOW_OVERRIDE_MV
  printf '0\n' >"$case_root/expected-zero"
  assert_file_content "$case_root/expected-zero" "$env_dir/SQLITE3_DISABLE_SHADOW_MODE" "$phase_mod mv-failure retained request"
  assert_file_content "$artifact_copy" "$target" "$phase_mod mv-failure install"
  assert_log 'event=shadow-override-failed reason=write-failed' "$swap_log" "$phase_mod mv-failure warning"
  if find "$env_dir" -name '.SQLITE3_DISABLE_SHADOW_MODE.*' -print -quit | grep -q .; then
    fail "$phase_mod mv-failure left a temporary file"
  fi
done

for active_status in supported shadow_eligible; do
  for mismatch in detector target artifact; do
    setup_phase_case "emby-$active_status-$mismatch" emby "$active_status"
    export SQLITE3_DISABLE_SHADOW_MODE=0
    case "$mismatch" in
      detector)
        printf 'changed\n' >"$deps"
        printf 'changed\n' >"$dll"
        expected_event='event=detector-mismatch'
        ;;
      target)
        printf 'changed\n' >"$target"
        expected_event='event=unknown-target-sha'
        ;;
      artifact)
        awk 'BEGIN { FS=OFS="|" } $1=="artifact" { $9="ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff" } { print }' "$manifest" >"$manifest.tmp"
        mv "$manifest.tmp" "$manifest"
        expected_event='event=temp-sha-mismatch'
        ;;
    esac
    cp "$target" "$case_root/expected-target"
    run_swap mismatch
    assert_file_content "$case_root/expected-target" "$target" "Emby $active_status $mismatch target"
    assert_log "$expected_event" "$swap_log" "Emby $active_status $mismatch"
  done

  setup_phase_case "plex-$active_status-icu" plex "$active_status"
  export SQLITE3_DISABLE_SHADOW_MODE=0
  printf 'changed\n' >"$(dirname "$target")/libicuucplex.so.69"
  run_swap icu-mismatch
  assert_file_content "$baseline_copy" "$target" "Plex $active_status ICU mismatch target"
  assert_log 'event=runtime-icu-mismatch' "$swap_log" "Plex $active_status ICU mismatch"
done

printf 'LSIO mod shadow phase tests passed\n'
