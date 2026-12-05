#!/usr/bin/env bash

# String-based helpers (return on failure; caller handles diagnostics)

slice_log_after_cursor() {
  cursor=$1
  start_line=$((cursor + 1))
  tail -n +"$start_line"
}

assert_marker_present() {
  log_text=$1
  marker_re=$2
  message=$3
  if ! grep -E "$marker_re" <<<"$log_text" >/dev/null; then
    echo "$message" >&2
    return 1
  fi
}

assert_marker_absent() {
  log_text=$1
  marker_re=$2
  message=$3
  if grep -E "$marker_re" <<<"$log_text" >/dev/null; then
    echo "$message" >&2
    return 1
  fi
}

scan_bad_signal() {
  log_text=$1
  bad_signal_re=$2
  message=$3
  if printf "%s\n" "$log_text" | grep -Ev '^\[sqlite3-builds-obs\]' | grep -E "$bad_signal_re"; then
    echo "$message" >&2
    return 1
  fi
}

assert_open_marker_count() {
  log_text=$1
  label=$2
  open_marker_count="$(printf "%s\n" "$log_text" | grep -Ec '\[sqlite3-builds-obs\].* sqlite3_open(_v2|16)? ' || true)"
  if [ "$open_marker_count" -lt 1 ]; then
    echo "FATAL: ${label} observability positive-mode marker count check failed: open=${open_marker_count}" >&2
    return 1
  fi
  printf "%s\n" "$open_marker_count"
}

assert_no_startup_config_rc21() {
  log_text=$1
  label=$2
  if printf "%s\n" "$log_text" | grep -E '\[sqlite3-builds-obs\] .* sqlite3_config op=SQLITE_CONFIG_[A-Z0-9_]+ rc=21' >/dev/null; then
    echo "FATAL: ${label} logs contain startup sqlite3_config rc=21 after lazy auto-extension registration" >&2
    return 1
  fi
}

assert_emby_sqlite_version() {
  sqlite_version_line=$1
  expected_version=$2
  observed_version="$(printf "%s\n" "$sqlite_version_line" | sed -nE 's/.*Sqlite version:[[:space:]]*([^[:space:]]+).*/\1/p')"
  if [ "$observed_version" != "$expected_version" ]; then
    echo "FATAL: Emby logged Sqlite version $observed_version, expected $expected_version from SQLITE_VERSION_DOTTED=${expected_version}" >&2
    return 1
  fi
}

assert_emby_compile_options() {
  log_text=$1
  compile_options="$(printf "%s\n" "$log_text" | sed -n 's/.*Sqlite compiler options:[[:space:]]*//p' | tail -n 1)"
  printf "Emby Sqlite compiler options: %s\n" "$compile_options"
  if [ -z "$compile_options" ]; then
    echo "FATAL: Emby did not log Sqlite compiler options" >&2
    return 1
  fi

  compile_options_csv="$(printf "%s" "$compile_options" | tr -d '[:space:]')"
  compile_options_wrapped=",${compile_options_csv},"
  required_flags=(
    "DQS=1"
    "DEFAULT_WORKER_THREADS=8"
    "MAX_WORKER_THREADS=8"
    "THREADSAFE=2"
    "DEFAULT_WAL_AUTOCHECKPOINT=16000"
    "DEFAULT_JOURNAL_SIZE_LIMIT=67108864"
    "SORTER_PMASZ=8192"
    "DEFAULT_CACHE_SIZE=-1048576"
    "DEFAULT_MMAP_SIZE=34359738368"
    "MAX_MMAP_SIZE=1099511627776"
    "ENABLE_FTS3_TOKENIZER"
    "ENABLE_SETLK_TIMEOUT"
    "ENABLE_NULL_TRIM"
    "ENABLE_PERCENTILE"
    "ENABLE_FTS5"
    "ENABLE_RTREE"
  )
  missing_flags=()
  for flag in "${required_flags[@]}"; do
    if [[ "$compile_options_wrapped" != *",$flag,"* ]]; then
      missing_flags+=("$flag")
    fi
  done
  if [ "${#missing_flags[@]}" -gt 0 ]; then
    echo "FATAL: Emby Sqlite compiler options missing required flag(s): ${missing_flags[*]}" >&2
    return 1
  fi
}

resolve_emby_target_sqlite() {
  local baselines_file=$1 server_id=$2 arch=$3 image_ref=$4
  awk -F '\t' \
    -v want_server_id="$server_id" \
    -v want_arch="$arch" \
    -v want_image_ref="$image_ref" '
      $1 == "pre" && $2 == "emby" && $3 == want_server_id &&
        $4 == want_arch && $5 == "target_sqlite" {
        count++
        pinned_image_ref = $6
        target_path = $8
      }
      END {
        if (count != 1) {
          printf "FATAL: expected exactly one Emby target_sqlite row for server_id=%s arch=%s, found %d\n", want_server_id, want_arch, count > "/dev/stderr"
          exit 1
        }
        if (pinned_image_ref != want_image_ref) {
          printf "FATAL: Emby target_sqlite image mismatch for server_id=%s arch=%s: pin=%s smoke=%s\n", want_server_id, want_arch, pinned_image_ref, want_image_ref > "/dev/stderr"
          exit 1
        }
        print target_path
      }
    ' "$baselines_file"
}

assert_emby_target_exists_in_image() {
  local image_ref=$1 target_path=$2
  if docker run --rm --entrypoint /bin/sh "$image_ref" -c 'test -f "$1"' sh "$target_path"; then
    return 0
  fi
  echo "FATAL: Emby image $image_ref does not contain pinned target_sqlite path $target_path; refusing a bind mount that would create an unused destination" >&2
  return 1
}

# Print "pid=<pid> command=<cmdline>" for each EmbyServer process whose maps include target_path.
# The kernel lets a process read /proc/<pid>/maps only with the target's uid and gid (or CAP_SYS_PTRACE),
# and docker exec runs as root without it, so each pid is read as its owner. A pid whose maps stay unreadable fails loud.
emby_loaded_processes() {
  local container=$1 target_path=$2
  local pid_owners pid uid gid

  # The [E] keeps this probe's own command line from matching its pattern.
  if ! pid_owners="$(docker exec "$container" /bin/sh -c '
    for proc_dir in /proc/[0-9]*; do
      pid=${proc_dir#/proc/}
      command_line=$(tr "\000" " " 2>/dev/null < "$proc_dir/cmdline") || continue
      case "$command_line" in
        *[E]mbyServer*)
          uid=$(sed -n "s/^Uid:[[:space:]]*\([0-9][0-9]*\).*/\1/p" "$proc_dir/status")
          gid=$(sed -n "s/^Gid:[[:space:]]*\([0-9][0-9]*\).*/\1/p" "$proc_dir/status")
          printf "%s %s %s\n" "$pid" "$uid" "$gid" ;;
      esac
    done
  ')"; then
    echo "FATAL: cannot list EmbyServer processes in Emby container $container" >&2
    return 1
  fi

  while read -r pid uid gid; do
    [ -n "$pid" ] || continue
    if ! docker exec --user "$uid:$gid" "$container" /bin/sh -c '
      target_path=$1 pid=$2
      if ! maps=$(cat "/proc/$pid/maps" 2>&1); then
        [ -d "/proc/$pid" ] || exit 0
        echo "FATAL: cannot read /proc/$pid/maps of EmbyServer pid=$pid as uid=$(id -u) gid=$(id -g): $maps" >&2
        exit 1
      fi
      case "$maps" in
        *"$target_path"*) printf "pid=%s command=%s\n" "$pid" "$(tr "\000" " " < "/proc/$pid/cmdline")" ;;
      esac
    ' sh "$target_path" "$pid"; then
      echo "FATAL: cannot inspect maps of EmbyServer pid=$pid (uid=$uid gid=$gid) in Emby container $container" >&2
      return 1
    fi
  done <<<"$pid_owners"
}

assert_emby_loaded_artifact() {
  local container=$1 target_path=$2 artifact_path=$3
  local artifact_sha_output artifact_sha mounted_sha_output mounted_sha loaded_processes

  if ! artifact_sha_output="$(sha256sum "$artifact_path")"; then
    echo "FATAL: cannot hash extracted generic library at $artifact_path" >&2
    return 1
  fi
  artifact_sha=${artifact_sha_output%% *}

  if ! mounted_sha_output="$(docker exec "$container" sha256sum "$target_path")"; then
    echo "FATAL: cannot hash mounted Emby target $target_path in container $container" >&2
    return 1
  fi
  mounted_sha=${mounted_sha_output%% *}
  if [ "$mounted_sha" != "$artifact_sha" ]; then
    echo "FATAL: mounted Emby target does not match extracted generic library: target=$target_path mounted_sha256=$mounted_sha artifact_sha256=$artifact_sha" >&2
    return 1
  fi

  if ! loaded_processes="$(emby_loaded_processes "$container" "$target_path")"; then
    return 1
  fi
  if [ -z "$loaded_processes" ]; then
    echo "FATAL: no EmbyServer process maps the mounted built library at $target_path" >&2
    return 1
  fi

  printf 'Emby loaded artifact: target=%s sha256=%s\n%s\n' "$target_path" "$artifact_sha" "$loaded_processes"
}

# File-based helpers (exit on failure; cat the file for CI diagnostics)

require_grep() {
  local needle="$1" file="$2" message="$3"
  if grep -Fq "$needle" "$file"; then
    return 0
  fi
  cat "$file"
  echo "$message" >&2
  exit 1
}

require_egrep() {
  local pattern="$1" file="$2" message="$3"
  if grep -Eq "$pattern" "$file"; then
    return 0
  fi
  cat "$file"
  echo "$message" >&2
  exit 1
}

reject_grep() {
  local needle="$1" file="$2" message="$3"
  if grep -Fq "$needle" "$file"; then
    cat "$file"
    echo "$message" >&2
    exit 1
  fi
}

fixed_count() {
  local needle="$1" file="$2"
  awk -v needle="$needle" 'index($0, needle) { count++ } END { print count + 0 }' "$file"
}

assert_library_shadow_marker() {
  local file="$1" label="$2" expected="$3" count
  count="$(fixed_count ' observability event=rewrite_shadow_mode state=on' "$file")"
  case "$expected" in
    present) [ "$count" -eq 1 ] ;;
    absent) [ "$count" -eq 0 ] ;;
    *) echo "FATAL: ${label} invalid shadow marker expectation: ${expected}" >&2; return 1 ;;
  esac || { cat "$file"; echo "FATAL: ${label} shadow marker count: expected=${expected} actual=${count}" >&2; return 1; }
}

assert_shadow_untouched() {
  local file="$1" label="$2" marker
  require_grep 'event=shadow-not-enabled' "$file" "FATAL: ${label} missing shadow-not-enabled"
  for marker in 'event=installed' 'plex_patch event=source-id-patched' 'pool_patch event=patched' 'event=shadow-active'; do
    reject_grep "$marker" "$file" "FATAL: ${label} shadow-disabled run mutated runtime state: ${marker}"
  done
}

assert_shadow_override() {
  local file="$1" label="$2" value_file="$3" value
  [ -f "$value_file" ] || { echo "FATAL: ${label} missing shadow override file" >&2; return 1; }
  value="$(cat "$value_file")"
  [ "$value" = "1" ] || { echo "FATAL: ${label} shadow override value: expected=[1] actual=[${value}]" >&2; return 1; }
  [ "$(fixed_count 'event=shadow-setting-overridden' "$file")" -eq 1 ] || { echo "FATAL: ${label} shadow override marker count" >&2; return 1; }
  reject_grep 'event=shadow-override-failed' "$file" "FATAL: ${label} shadow override reported failure"
}

assert_shadow_candidate() {
  local file="$1" label="$2" original_sql shadow_line
  original_sql="select tags.id from tags join fts4_tag_titles_icu on fts4_tag_titles_icu.rowid=tags.id where fts4_tag_titles_icu.tag match 'Django*' and tag_type=6"
  [ "$(fixed_count 'event=rewrite_shadowed target=plex mode=fts+tag_type' "$file")" -eq 1 ] || { cat "$file"; echo "FATAL: ${label} missing rewrite_shadowed candidate" >&2; return 1; }
  if grep -F ' trace_stmt ' "$file" | grep -F 'unlikely(tag_type=6)' >/dev/null; then
    cat "$file"
    echo "FATAL: ${label} shadow candidate executed rewritten SQL" >&2
    return 1
  fi
  shadow_line="$(grep -F 'event=rewrite_shadowed target=plex mode=fts+tag_type' "$file")"
  case "$shadow_line" in
    *"source_sql=\"${original_sql}\""*) ;;
    *) cat "$file"; echo "FATAL: ${label} shadow candidate source_sql mismatch" >&2; return 1 ;;
  esac
  if ! grep -F ' trace_stmt ' "$file" | grep -F "sql=\"${original_sql}\"" >/dev/null; then
    cat "$file"
    echo "FATAL: ${label} shadow candidate missing original STMT SQL" >&2
    return 1
  fi
  reject_grep 'event=rewrite_applied' "$file" "FATAL: ${label} shadow candidate emitted rewrite_applied"
}

# Emby has no SQL client that loads its library, so a shadow_eligible Emby run is checked on its own log slice:
# the mod chose shadow mode, the library announced it (once per EmbyServer process, so one or more records), and no rewrite was applied.
assert_emby_shadow_run() {
  local file="$1" label="$2"
  require_grep 'mod=emby event=shadow-active' "$file" "FATAL: ${label} missing Emby shadow-active marker"
  require_grep ' observability event=rewrite_shadow_mode state=on' "$file" "FATAL: ${label} missing rewrite_shadow_mode state=on record"
  reject_grep 'event=rewrite_applied' "$file" "FATAL: ${label} Emby shadow run emitted rewrite_applied"
}

assert_smoke_coverage() {
  local expected="$1" observed="$2" ledger duplicate
  for ledger in "$expected" "$observed"; do
    duplicate="$(awk 'NF { count[$0]++ } END { for (row in count) if (count[row] != 1) print row }' "$ledger")"
    [ -z "$duplicate" ] || { echo "FATAL: duplicate smoke coverage row in ${ledger}: ${duplicate}" >&2; return 1; }
  done
  LC_ALL=C sort -u "$expected" >"${expected}.sorted"
  LC_ALL=C sort -u "$observed" >"${observed}.sorted"
  if ! diff -u "${expected}.sorted" "${observed}.sorted"; then
    echo "FATAL: smoke coverage set mismatch" >&2
    return 1
  fi
}

assert_component_present() {
  local slice="$1" run_label="$2"
  if grep -Fq 'component=sqlite3-lsio-mod' "$slice"; then
    return 0
  fi
  cat "$slice"
  if [ "$run_label" = "run 2" ]; then
    echo "FATAL: init-mod SQLite phase chain did not re-run on restart (3-run lifecycle assumption violated)" >&2
  else
    echo "FATAL: LSIO mod markers missing from ${run_label} log slice" >&2
  fi
  exit 1
}

assert_no_bad_signal() {
  local slice="$1" run_label="$2" bad_signal_re="$3"
  if grep -Ev '^\[sqlite3-builds-obs\]' "$slice" | grep -E "$bad_signal_re"; then
    echo "FATAL: LSIO mod smoke ${run_label} logs contain SQLite/runtime bad signal" >&2
    exit 1
  fi
}

assert_common_run() {
  local slice="$1" run_label="$2" expected_arch_re="$3" bad_signal_re="$4"
  assert_component_present "$slice" "$run_label"
  require_egrep "$expected_arch_re" "$slice" "FATAL: ${run_label} log slice missing expected architecture marker"
  assert_no_bad_signal "$slice" "$run_label" "$bad_signal_re"
}

assert_swap_run() {
  local slice="$1" run_label="$2" expected="$3"
  if [ "$expected" = "installed" ]; then
    require_grep 'event=installed' "$slice" "FATAL: ${run_label} missing first-apply install marker"
  else
    require_grep 'event=skip-already-current' "$slice" "FATAL: ${run_label} missing already-current swap marker"
    reject_grep 'event=installed' "$slice" "FATAL: ${run_label} unexpectedly reinstalled SQLite instead of skipping already-current"
  fi
}

assert_runtime_load() {
  local slice="$1" run_label="$2" matrix_mod="$3" sqlite_version_dotted="$4"
  local open_marker_count
  if [ "$matrix_mod" = "emby" ]; then
    local sqlite_version_line observed_version expected_version
    sqlite_version_line="$(grep 'Sqlite version:' "$slice" | tail -n 1 || true)"
    if [ -z "$sqlite_version_line" ]; then
      cat "$slice"
      echo "FATAL: ${run_label} Emby did not log Sqlite version after app readiness" >&2
      exit 1
    fi
    observed_version="$(printf "%s\n" "$sqlite_version_line" | sed -nE 's/.*Sqlite version:[[:space:]]*([^[:space:]]+).*/\1/p')"
    expected_version="${sqlite_version_dotted}"
    if [ "$observed_version" != "$expected_version" ]; then
      cat "$slice"
      echo "FATAL: ${run_label} Emby logged Sqlite version ${observed_version}, expected ${expected_version}" >&2
      exit 1
    fi
    require_grep 'MAX_MMAP_SIZE=1099511627776' "$slice" "FATAL: ${run_label} Emby logs missing tuned MAX_MMAP_SIZE compile option"
  fi

  require_egrep '\[sqlite3-builds-obs\].*SQLITE_TRACE_STMT' "$slice" "FATAL: ${run_label} ${matrix_mod} logs missing SQLITE_TRACE_STMT observability marker"
  open_marker_count="$(grep -Ec '\[sqlite3-builds-obs\].* sqlite3_open(_v2|16)? ' "$slice" || true)"
  if [ "$open_marker_count" -lt 1 ]; then
    cat "$slice"
    echo "FATAL: ${run_label} ${matrix_mod} observability open marker count check failed: open=${open_marker_count}" >&2
    exit 1
  fi
  if grep -E '\[sqlite3-builds-obs\] .* sqlite3_config op=SQLITE_CONFIG_[A-Z0-9_]+ rc=21' "$slice" >/dev/null; then
    cat "$slice"
    echo "FATAL: ${run_label} ${matrix_mod} logs contain startup sqlite3_config rc=21 after lazy auto-extension registration" >&2
    exit 1
  fi
}

assert_plex_run() {
  local slice="$1" run_label="$2" expected_swap="$3" matrix_arch_suffix="$4" expected_arch_re="$5" bad_signal_re="$6"
  assert_common_run "$slice" "$run_label" "$expected_arch_re" "$bad_signal_re"
  assert_swap_run "$slice" "$run_label" "$expected_swap"
  case "$matrix_arch_suffix" in amd64|arm64) ;; *) echo "FATAL: unsupported Plex arch suffix: $matrix_arch_suffix" >&2; exit 1 ;; esac
  require_grep 'phase=04-plex-patch event=complete' "$slice" "FATAL: ${run_label} missing successful Plex patch phase terminal marker"
  if [ "$expected_swap" = "installed" ]; then
    require_grep 'plex_patch event=source-id-patched binary=/usr/lib/plexmediaserver/Plex Media Server' "$slice" "FATAL: ${run_label} missing PMS patch apply marker"
    require_grep 'pool_patch event=patched binary=/usr/lib/plexmediaserver/Plex Media Scanner' "$slice" "FATAL: ${run_label} missing Scanner pool patch apply marker"
  else
    require_grep 'plex_patch event=already-patched binary=/usr/lib/plexmediaserver/Plex Media Server' "$slice" "FATAL: ${run_label} missing PMS already-patched marker"
    require_grep 'pool_patch event=already-patched binary=/usr/lib/plexmediaserver/Plex Media Scanner' "$slice" "FATAL: ${run_label} missing Scanner pool already-patched marker"
    reject_grep 'plex_patch event=source-id-patched binary=/usr/lib/plexmediaserver/Plex Media Server' "$slice" "FATAL: ${run_label} unexpectedly re-applied PMS patch"
    reject_grep 'pool_patch event=patched binary=/usr/lib/plexmediaserver/Plex Media Scanner' "$slice" "FATAL: ${run_label} unexpectedly re-applied Scanner pool patch"
  fi
}

emby_tag_forms() {
  case "$1" in
    MaxLibraryDbConnections) printf '%s\n%s\n' MaxLibraryDbConnections MaxLibraryDatabaseConnections ;;
    MaxAuthDbConnections) printf '%s\n%s\n' MaxAuthDbConnections MaxAuthDatabaseConnections ;;
    MaxOtherDbConnections) printf '%s\n%s\n' MaxOtherDbConnections MaxOtherDatabaseConnections ;;
    EnableSqLiteMmio) printf '%s\n' EnableSqLiteMmio ;;
    *)
      echo "FATAL: unsupported Emby config tag: $1" >&2
      exit 1
      ;;
  esac
}

assert_emby_tag_transition() {
  local slice="$1" tag="$2" run_label="$3"
  local updated_count already_count missing_count total actual_tag
  updated_count=0
  already_count=0
  while IFS= read -r actual_tag; do
    updated_count=$((updated_count + $(fixed_count "event=config-updated tag=${actual_tag}" "$slice")))
    already_count=$((already_count + $(fixed_count "event=config-already-set tag=${actual_tag}" "$slice")))
    reject_grep "event=config-write-failed tag=${actual_tag}" "$slice" "FATAL: ${run_label} Emby config write failed for ${actual_tag}"
  done < <(emby_tag_forms "$tag")
  missing_count="$(fixed_count "event=missing-element tag=${tag}" "$slice")"
  total=$((updated_count + already_count + missing_count))
  if [ "$total" -ne 1 ]; then
    cat "$slice"
    echo "FATAL: ${run_label} Emby tag ${tag} expected exactly one config-updated/config-already-set/missing-element marker, found ${total}" >&2
    exit 1
  fi
}

assert_emby_run3_idempotent() {
  local slice="$1"
  local tag actual_tag total
  for tag in MaxLibraryDbConnections MaxAuthDbConnections MaxOtherDbConnections EnableSqLiteMmio; do
    total="$(fixed_count "event=missing-element tag=${tag}" "$slice")"
    while IFS= read -r actual_tag; do
      reject_grep "event=config-updated tag=${actual_tag}" "$slice" "FATAL: run 3 Emby config updated ${actual_tag} instead of staying idempotent"
      reject_grep "event=config-write-failed tag=${actual_tag}" "$slice" "FATAL: run 3 Emby config write failed for ${actual_tag}"
      total=$((total + $(fixed_count "event=config-already-set tag=${actual_tag}" "$slice")))
    done < <(emby_tag_forms "$tag")
    if [ "$total" -ne 1 ]; then
      cat "$slice"
      echo "FATAL: run 3 Emby tag ${tag} expected exactly one config-already-set/missing-element marker, found ${total}" >&2
      exit 1
    fi
  done
}
