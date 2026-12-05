#!/usr/bin/env bash
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=tools/ci/lib/assertions.sh
. "${script_dir}/lib/assertions.sh"
# shellcheck source=tools/ci/retry.sh
. "${script_dir}/retry.sh"
# shellcheck source=tools/ci/lib/support-window.sh
. "${script_dir}/lib/support-window.sh"

MATRIX_MOD=$1
MATRIX_IMAGE_NAME=$2
MATRIX_ARCH_SUFFIX=$3
GITHUB_RUN_ID=$4
OWNER_NAME=$5
GITHUB_REF=$6
GITHUB_REF_NAME=$7
SQLITE_VERSION=$8
SQLITE_VERSION_DOTTED=$9
artifact_root=${10}

declare -a support_groups
declare -A artifact_stem_by_group support_group_seen artifact_target_by_group_arch

load_compat_catalog_for_mod() {
  local mod="$1"
  local compat artifact_stem
  while IFS=$'\t' read -r compat artifact_stem; do
    [ -n "$compat" ] || continue
    artifact_stem_by_group[$compat]="$artifact_stem"
  done < <(
    awk -F '\t' -v want_mod="$mod" '
    $0 ~ /^[[:space:]]*($|#)/ { next }
    $1 == "compat_group" { next }
    $2 == want_mod {
      if (seen[$1]++) {
        printf "FATAL: duplicate compat_group for mod: %s %s\n", want_mod, $1 > "/dev/stderr"
        exit 2
      }
      count++
      print $1 "\t" $4
    }
    END {
      if (count == 0) {
        printf "FATAL: missing library compatibility rows for mod: %s\n", want_mod > "/dev/stderr"
        exit 1
      }
    }
    ' pins/library-compat-groups.tsv
  )
}

remember_support_group() {
  local compat_group="$1"
  [ -n "${artifact_stem_by_group[$compat_group]:-}" ] || {
    echo "FATAL: support row uses unknown compatibility group: $compat_group" >&2
    exit 1
  }
  if [ -z "${support_group_seen[$compat_group]:-}" ]; then
    support_group_seen[$compat_group]=1
    support_groups+=("$compat_group")
  fi
}

target_path_for_server_arch() {
  local mod="$1" server_id="$2" arch="$3" target_path
  target_path="$(awk -F '\t' -v want_mod="$mod" -v want_server="$server_id" -v want_arch="$arch" '
    $0 ~ /^[[:space:]]*($|#)/ { next }
    $1 == "kind" { next }
    $1 == "pre" && $2 == want_mod && $3 == want_server && $4 == want_arch && $5 == "target_sqlite" {
      if (value != "") {
        printf "FATAL: duplicate target_sqlite baseline: %s %s\n", want_server, want_arch > "/dev/stderr"
        exit 2
      }
      value = $8
    }
    END {
      if (value == "") {
        printf "FATAL: missing target_sqlite baseline: %s %s\n", want_server, want_arch > "/dev/stderr"
        exit 1
      }
      print value
    }
  ' pins/runtime-baselines.tsv)"
  if [ "$mod" = "plex" ] && [ "$target_path" != "/usr/lib/plexmediaserver/lib/libsqlite3.so" ]; then
    echo "FATAL: invalid Plex target_sqlite baseline: $server_id $arch $target_path" >&2
    exit 1
  fi
  printf '%s\n' "$target_path"
}

pristine_pms_path_for_server_arch() {
  local server_id="$1" arch="$2" pms_path
  pms_path="$(awk -F '\t' -v want_server="$server_id" -v want_arch="$arch" '
    $0 ~ /^[[:space:]]*($|#)/ { next }
    $1 == "kind" { next }
    $1 == "detect" && $2 == "plex" && $3 == want_server && $4 == want_arch && $5 == "plex_pms:pristine" {
      if (value != "") {
        printf "FATAL: duplicate pristine PMS baseline: %s %s\n", want_server, want_arch > "/dev/stderr"
        exit 2
      }
      value = $8
    }
    END {
      if (value == "") {
        printf "FATAL: missing pristine PMS baseline: %s %s\n", want_server, want_arch > "/dev/stderr"
        exit 1
      }
      print value
    }
  ' pins/runtime-baselines.tsv)"
  printf '%s\n' "$pms_path"
}

case "$MATRIX_MOD" in
  plex|emby) ;;
  *)
    echo "FATAL: unsupported mod: $MATRIX_MOD" >&2
    exit 1
    ;;
esac
load_compat_catalog_for_mod "$MATRIX_MOD"
case "$MATRIX_ARCH_SUFFIX" in
  amd64) runtime_arches=(linux-x86_64-v2 linux-x86_64-v3); expected_arch_re='arch=linux-x86_64-v(2|3)' ;;
  arm64) runtime_arches=(linux-arm64); expected_arch_re='arch=linux-arm64' ;;
  *)
    echo "FATAL: unsupported arch suffix: $MATRIX_ARCH_SUFFIX" >&2
    exit 1
    ;;
esac
if [[ "$GITHUB_REF" == refs/tags/* ]]; then
  mod_release_tag="$GITHUB_REF_NAME"
else
  mod_release_tag="run-${GITHUB_RUN_ID}"
fi

tmpdir="$(mktemp -d)"
staged="${tmpdir}/staged"
pre_fragment="${tmpdir}/pre-fragment.txt"
sha256sums="${tmpdir}/SHA256SUMS"
baked_pins="${tmpdir}/baked-pins.txt"
support_rows="${tmpdir}/support-rows.tsv"
expected_coverage="${tmpdir}/expected-coverage.tsv"
observed_coverage="${tmpdir}/observed-coverage.tsv"
: > "$pre_fragment"
: > "$sha256sums"
: > "$expected_coverage"
: > "$observed_coverage"

support_window_rows "$MATRIX_MOD" pins/runtime-support.tsv > "$support_rows"
[ -s "$support_rows" ] || {
  echo "FATAL: no active runtime rows for mod: $MATRIX_MOD" >&2
  exit 1
}

emit_pre_row() {
  local target="$1" arch="$2" image="$3" digest="$4" path="$5" pre_sha
  pre_sha="$(docker run --rm --entrypoint sha256sum "$image" "$path" | awk '{print $1}')"
  [[ "$pre_sha" =~ ^[0-9A-Fa-f]{64}$ ]] || {
    echo "FATAL: invalid runtime SHA for $path from $image: $pre_sha" >&2
    exit 1
  }
  printf 'pre|1|%s|%s|%s|%s|%s|runtime|%s\n' \
    "$target" "$arch" "$image" "$digest" "$path" "$pre_sha" >> "$pre_fragment"
}

extract_image_file() {
  local image="$1" path="$2" output="$3"
  mkdir -p "$(dirname "$output")"
  if ! docker run --rm --entrypoint cat "$image" "$path" > "$output"; then
    echo "FATAL: failed to extract $path from $image" >&2
    exit 1
  fi
  [ -s "$output" ] || {
    echo "FATAL: extracted empty file for $path from $image" >&2
    exit 1
  }
}

plex_pms_render_args=()
while IFS=$'\t' read -r server_id lsio_image compat_group support_status; do
  [ -n "$server_id" ] || continue
  : "$support_status"
  remember_support_group "$compat_group"
  retry docker pull "$lsio_image"
  image_digest="$(docker image inspect --format '{{if .RepoDigests}}{{index .RepoDigests 0}}{{end}}' "$lsio_image")"
  if [ -z "$image_digest" ]; then
    echo "FATAL: docker image inspect returned no repo digest for $lsio_image" >&2
    exit 1
  fi
  for arch in "${runtime_arches[@]}"; do
    target_path="$(target_path_for_server_arch "$MATRIX_MOD" "$server_id" "$arch")"
    target_key="$compat_group|$arch"
    if [ -z "${artifact_target_by_group_arch[$target_key]:-}" ]; then
      artifact_target_by_group_arch[$target_key]="$target_path"
    elif [ "${artifact_target_by_group_arch[$target_key]}" != "$target_path" ]; then
      echo "WARN: divergent target_sqlite baselines share compat_group=$compat_group arch=$arch first=${artifact_target_by_group_arch[$target_key]} current=$target_path" >&2
    fi
    emit_pre_row "$MATRIX_MOD" "$arch" "$lsio_image" "$image_digest" "$target_path"
    if [ "$MATRIX_MOD" = "plex" ]; then
      emit_pre_row plex "$arch" "$lsio_image" "$image_digest" /usr/lib/plexmediaserver/lib/libicuucplex.so.69
      emit_pre_row plex "$arch" "$lsio_image" "$image_digest" /usr/lib/plexmediaserver/lib/libicui18nplex.so.69
      emit_pre_row plex "$arch" "$lsio_image" "$image_digest" /usr/lib/plexmediaserver/lib/libicudataplex.so.69
      pms_path="$(pristine_pms_path_for_server_arch "$server_id" "$arch")"
      pms_input="${tmpdir}/plex-pms/${server_id}/${arch}/Plex Media Server"
      extract_image_file "$lsio_image" "$pms_path" "$pms_input"
      plex_pms_render_args+=(--plex-pms-pristine "${server_id}:${arch}:${pms_input}")
    fi
  done
done < "$support_rows"

render_args=()
stage_args=()
for compat_group in "${support_groups[@]}"; do
  artifact_stem="${artifact_stem_by_group[$compat_group]}"
  artifact_kind="library-${artifact_stem}"
  for arch in "${runtime_arches[@]}"; do
    target_path="${artifact_target_by_group_arch[$compat_group|$arch]:-}"
    [ -n "$target_path" ] || {
      echo "FATAL: missing target_sqlite baseline for compat_group=$compat_group arch=$arch" >&2
      exit 1
    }
    artifact_dir="${artifact_root}/sqlite-${SQLITE_VERSION}-${artifact_kind}-${arch}"
    artifact_path="${artifact_dir}/libsqlite3.so"
    artifact_name="sqlite-${mod_release_tag}-${artifact_kind}-${arch}.so"
    if [ ! -f "$artifact_path" ]; then
      echo "FATAL: missing sqlite artifact: $artifact_path" >&2
      exit 1
    fi
    artifact_sha="$(sha256sum "$artifact_path" | awk '{print $1}')"
    printf '%s  %s\n' "$artifact_sha" "$artifact_name" >> "$sha256sums"
    render_args+=(--artifact "${arch}:${compat_group}:${artifact_name}:${artifact_path}:${target_path}")
    stage_args+=(--artifact "${arch}:${compat_group}:${artifact_path}")
  done
done

if [ "$MATRIX_MOD" = "plex" ]; then
  bash tools/lsio-mod/render-lsio-mod-baked-pins.sh \
    --mod plex \
    --release-tag "$mod_release_tag" \
    --generated-at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    --sha256sums "$sha256sums" \
    --pre-fragment "$pre_fragment" \
    "${plex_pms_render_args[@]}" \
    --output "$baked_pins" \
    "${render_args[@]}"
  bash tools/lsio-mod/stage-lsio-mod.sh \
    --mod plex \
    --output-dir "$staged" \
    --baked-pins "$baked_pins" \
    "${stage_args[@]}"
else
  bash tools/lsio-mod/render-lsio-mod-baked-pins.sh \
    --mod emby \
    --release-tag "$mod_release_tag" \
    --generated-at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    --sha256sums "$sha256sums" \
    --pre-fragment "$pre_fragment" \
    --output "$baked_pins" \
    "${render_args[@]}"
  bash tools/lsio-mod/stage-lsio-mod.sh \
    --mod emby \
    --output-dir "$staged" \
    --baked-pins "$baked_pins" \
    "${stage_args[@]}"
fi

if [ ! -d "$staged/root-fs/etc/s6-overlay/s6-rc.d" ]; then
  echo "FATAL: staged mod is missing native s6-rc init-mod tree" >&2
  exit 1
fi
legacy_init_dir="${staged}/root-fs/etc/cont"'-init.d'
if [ -d "$legacy_init_dir" ]; then
  echo "FATAL: staged mod still contains legacy init scripts" >&2
  exit 1
fi

mod_ref="ghcr.io/${OWNER_NAME}/${MATRIX_IMAGE_NAME}:${GITHUB_RUN_ID}-${MATRIX_MOD}-${MATRIX_ARCH_SUFFIX}"
docker build --rm -t "$mod_ref" "$staged"

bad_signal_re='\bSQLITE_(ERROR|INTERNAL|NOMEM|IOERR|CORRUPT|FULL|CANTOPEN|PROTOCOL|MISMATCH|MISUSE|NOTADB|FORMAT|AUTH)\b|database disk image is malformed|Cannot create table|no such function|no such collation|Failed to open'

write_log_slice() {
  local cursor="$1" output="$2"
  # Use a line-count cursor instead of --since so same-second restarts cannot bleed terminal markers across slices.
  docker logs "$smoke_container" 2>&1 | tail -n +$((cursor + 1)) > "$output" || true
}

debug_cat() {
  local file="$1"
  if [ -n "${RUNNER_DEBUG:-}" ]; then
    cat "$file"
  fi
}

capture_log_cursor() {
  docker logs "$smoke_container" 2>&1 | wc -l | tr -d ' '
}

wait_for_slice_marker() {
  local cursor="$1" slice="$2" marker="$3" run_label="$4"
  local ready=0
  for _ in $(seq 1 30); do
    write_log_slice "$cursor" "$slice"
    if grep -Fq "$marker" "$slice"; then
      ready=1
      break
    fi
    sleep 3
  done
  if [ "$ready" -ne 1 ]; then
    cat "$slice"
    echo "FATAL: LSIO mod bake-in smoke did not reach ${run_label} terminal marker: ${marker}" >&2
    exit 1
  fi
}

wait_for_plex_slice() {
  local cursor="$1" slice="$2" run_label="$3" pms_marker="$4" scanner_marker="$5"
  local ready=0
  for _ in $(seq 1 30); do
    write_log_slice "$cursor" "$slice"
    if grep -Fq "$pms_marker" "$slice"; then
      if grep -Fq "$scanner_marker" "$slice" && grep -Fq 'mod=plex phase=04-plex-patch event=complete' "$slice"; then
        ready=1
        break
      fi
    fi
    sleep 3
  done
  if [ "$ready" -ne 1 ]; then
    cat "$slice"
    echo "FATAL: LSIO mod bake-in smoke did not reach ${run_label} Plex markers: PMS=${pms_marker} Scanner=${scanner_marker}" >&2
    exit 1
  fi
}

wait_for_emby_system_xml() {
  local ready=0
  for _ in $(seq 1 40); do
    if docker exec --user 0:0 "$smoke_container" test -f /config/config/system.xml; then
      ready=1
      break
    fi
    sleep 3
  done
  if [ "$ready" -ne 1 ]; then
    echo "FATAL: Emby did not generate /config/config/system.xml within 120s" >&2
    docker exec --user 0:0 "$smoke_container" ls -la /config || true
    docker exec --user 0:0 "$smoke_container" ls -la /config/config || true
    docker exec --user 0:0 "$smoke_container" cat /config/config/system.xml 2>/dev/null || true
    exit 1
  fi
}

wait_for_tcp_port() {
  local port="$1" run_label="$2"
  local ready=0
  for _ in $(seq 1 60); do
    if docker exec --user 0:0 "$smoke_container" bash -c "echo > /dev/tcp/127.0.0.1/${port}" 2>/dev/null; then
      ready=1
      break
    fi
    sleep 3
  done
  if [ "$ready" -ne 1 ]; then
    echo "FATAL: ${run_label} app did not accept TCP on port ${port} within 180s" >&2
    exit 1
  fi
}

expected_target_sha_for_lane() {
  local server_id="$1" arch_suffix="$2"
  awk -F '\t' -v want_mod="$MATRIX_MOD" -v want_server="$server_id" -v want_arch="$arch_suffix" '
    $1 == "pre" && $2 == want_mod && $3 == want_server && $5 == "target_sqlite" &&
      ((want_arch == "amd64" && ($4 == "linux-x86_64-v2" || $4 == "linux-x86_64-v3")) ||
       (want_arch == "arm64" && $4 == "linux-arm64")) {
      sha[$12] = 1
    }
    END {
      for (value in sha) {
        count++
        selected = value
      }
      if (count != 1 || selected !~ /^[0-9a-f]{64}$/) {
        printf "FATAL: expected one target SHA for server_id=%s arch=%s, found %d\n", want_server, want_arch, count > "/dev/stderr"
        exit 1
      }
      print selected
    }
  ' pins/runtime-baselines.tsv
}

group_smoke_server_for_server() {
  local server_id="$1" compat_group
  compat_group="$(awk -F '\t' -v want_mod="$MATRIX_MOD" -v want_server="$server_id" '
    $1 == want_mod && $2 == want_server { count++; value = $4 }
    END {
      if (count != 1 || value == "") exit 1
      print value
    }
  ' pins/runtime-support.tsv)" || {
    echo "FATAL: cannot resolve compatibility group for $server_id" >&2
    exit 1
  }
  awk -F '\t' -v want_mod="$MATRIX_MOD" -v want_group="$compat_group" '
    $1 == want_group && $2 == want_mod { count++; value = $8 }
    END {
      if (count != 1 || value == "" || value == "-") exit 1
      print value
    }
  ' pins/library-compat-groups.tsv || {
    echo "FATAL: cannot resolve smoke server for compatibility group $compat_group" >&2
    exit 1
  }
}

wait_for_shadow_no_opt_in() {
  local output="$1" run_label="$2"
  wait_for_slice_marker 0 "$output" 'event=shadow-not-enabled' "$run_label"
  wait_for_slice_marker 0 "$output" '[ls.io-init] done.' "$run_label"
  if [ "$MATRIX_MOD" = "plex" ]; then
    wait_for_tcp_port 32400 "$run_label"
  else
    wait_for_tcp_port 8096 "$run_label"
  fi
  write_log_slice 0 "$output"
}

run_shadow_candidate() {
  local output="$1" run_label="$2"
  local sqlite_cli='/usr/lib/plexmediaserver/Plex SQLite'
  # Why: the Plex FTS rewrite matches only a DB named com.plexapp.plugins.library.db (src/plex_fts_rewrite.c), so the candidate DB takes that name in a smoke-owned folder, never under /config.
  local shadow_db_dir='/tmp/sqlite3-builds-shadow-smoke'
  local shadow_db="${shadow_db_dir}/com.plexapp.plugins.library.db"
  local match_sql="select tags.id from tags join fts4_tag_titles_icu on fts4_tag_titles_icu.rowid=tags.id where fts4_tag_titles_icu.tag match 'Django*' and tag_type=6"
  [ "$MATRIX_MOD" = "plex" ] || {
    echo "FATAL: shadow candidate smoke is not defined for mod: $MATRIX_MOD" >&2
    exit 1
  }
  if ! docker exec "$smoke_container" test -f "$shadow_db"; then
    docker exec "$smoke_container" mkdir -p "$shadow_db_dir"
    docker exec -i "$smoke_container" "$sqlite_cli" "$shadow_db" >/dev/null <<'EOF_SHADOW_SCHEMA'
CREATE TABLE tags(id INTEGER PRIMARY KEY, tag_type INTEGER NOT NULL);
CREATE VIRTUAL TABLE fts4_tag_titles_icu USING fts4(tag);
INSERT INTO tags VALUES(10,6),(11,6),(12,1);
INSERT INTO fts4_tag_titles_icu(rowid, tag) VALUES(10,'Django Alpha'),(11,'Django Beta'),(12,'Django Other');
EOF_SHADOW_SCHEMA
  fi
  if ! docker exec "$smoke_container" "$sqlite_cli" "$shadow_db" "$match_sql" >"$output" 2>&1; then
    cat "$output"
    echo "FATAL: ${run_label} shadow candidate command failed" >&2
    exit 1
  fi
  assert_library_shadow_marker "$output" "$run_label" present
  assert_shadow_candidate "$output" "$run_label"
}

run_shadow_off_control() {
  local output="$1"
  local sqlite_cli='/usr/lib/plexmediaserver/Plex SQLite'
  # Why: the Plex FTS rewrite matches only a DB named com.plexapp.plugins.library.db (src/plex_fts_rewrite.c), so the candidate DB takes that name in a smoke-owned folder, never under /config.
  local shadow_db_dir='/tmp/sqlite3-builds-shadow-smoke'
  local shadow_db="${shadow_db_dir}/com.plexapp.plugins.library.db"
  local match_sql="select tags.id from tags join fts4_tag_titles_icu on fts4_tag_titles_icu.rowid=tags.id where fts4_tag_titles_icu.tag match 'Django*' and tag_type=6"
  if ! docker exec -e SQLITE3_DISABLE_SHADOW_MODE=1 "$smoke_container" "$sqlite_cli" "$shadow_db" "$match_sql" >"$output" 2>&1; then
    cat "$output"
    echo "FATAL: shadow-off candidate control failed" >&2
    exit 1
  fi
  if ! grep -Fq 'event=rewrite_applied' "$output" &&
     ! grep -F ' trace_stmt ' "$output" | grep -Fq 'unlikely(tag_type=6)'; then
    cat "$output"
    echo "FATAL: shadow-off control did not expose rewritten SQL" >&2
    exit 1
  fi
}

run_support_smoke() {
  local server_id lsio_image support_status server_tag smoke_ref smoke_dockerfile log_cursor config_tag
  local target_path expected_target_sha actual_target_sha smoke_server_id
  local -a runtime_env
  server_id="$1"
  lsio_image="$2"
  support_status="$3"
  server_tag="$(printf '%s' "$server_id" | tr -c 'A-Za-z0-9_.-' '-')"
  smoke_ref="ghcr.io/${OWNER_NAME}/${MATRIX_IMAGE_NAME}:${GITHUB_RUN_ID}-${MATRIX_MOD}-${MATRIX_ARCH_SUFFIX}-${server_tag}-smoke"
  smoke_dockerfile="${tmpdir}/Dockerfile.smoke.${server_tag}"
  # Why: mod-build has no registry credentials, so smoke bakes root-fs into a derived image instead of coupling validation to post-publish install flow.
  printf 'FROM %s\nCOPY root-fs /\n' "$lsio_image" > "$smoke_dockerfile"
  docker build --rm -t "$smoke_ref" -f "$smoke_dockerfile" "$staged"

  smoke_container="sqlite-mod-smoke-${GITHUB_RUN_ID}-${MATRIX_MOD}-${MATRIX_ARCH_SUFFIX}-${server_tag}"
  run1_logs="${tmpdir}/smoke-${server_tag}-run1.log"
  run2_logs="${tmpdir}/smoke-${server_tag}-run2.log"
  run3_logs="${tmpdir}/smoke-${server_tag}-run3.log"

  case "$support_status" in
    supported)
      runtime_env=(-e SQLITE3_DISABLE_STMT_TRACE=0)
      printf '%s\t%s\n' "$server_id" normal_install >>"$expected_coverage"
      printf '%s\t%s\n' "$server_id" normal_restart_1 >>"$expected_coverage"
      printf '%s\t%s\n' "$server_id" normal_restart_2 >>"$expected_coverage"
      ;;
    shadow_eligible)
      runtime_env=(
        -e SQLITE3_DISABLE_SHADOW_MODE=0
        -e SQLITE3_DISABLE_STMT_TRACE=0
        -e SQLITE3_DISABLE_STMT_TRACE_SAMPLING=1
      )
      if [ "$MATRIX_MOD" = "plex" ]; then
        runtime_env+=(
          -e SQLITE3_DISABLE_PLEX_GUID_LIKE_REWRITE=0
          -e SQLITE3_DISABLE_PLEX_ONDECK_REWRITE=0
        )
      else
        runtime_env+=(-e SQLITE3_DISABLE_EMBY_DASHBOARD_REWRITE=0)
      fi
      printf '%s\t%s\n' "$server_id" shadow_no_opt_in >>"$expected_coverage"
      printf '%s\t%s\n' "$server_id" shadow_install >>"$expected_coverage"
      printf '%s\t%s\n' "$server_id" shadow_restart_1 >>"$expected_coverage"
      printf '%s\t%s\n' "$server_id" shadow_restart_2 >>"$expected_coverage"
      ;;
    *)
      echo "FATAL: unsupported runtime-support status: $support_status" >&2
      exit 1
      ;;
  esac

  trap 'docker logs "$smoke_container" 2>&1 || true; docker rm -f "$smoke_container" >/dev/null 2>&1 || true' EXIT

  if [ "$support_status" = "shadow_eligible" ]; then
    shadow_no_opt_in_logs="${tmpdir}/smoke-${server_tag}-shadow-no-opt-in.log"
    docker run --detach \
      --name "$smoke_container" \
      -e PUID=1000 \
      -e PGID=1000 \
      "$smoke_ref"
    wait_for_shadow_no_opt_in "$shadow_no_opt_in_logs" "shadow no-opt-in"
    debug_cat "$shadow_no_opt_in_logs"
    assert_shadow_untouched "$shadow_no_opt_in_logs" "shadow no-opt-in"
    target_path="$(target_path_for_server_arch "$MATRIX_MOD" "$server_id" "${runtime_arches[0]}")"
    expected_target_sha="$(expected_target_sha_for_lane "$server_id" "$MATRIX_ARCH_SUFFIX")"
    actual_target_sha="$(docker exec "$smoke_container" sha256sum "$target_path" | awk '{print $1}')"
    [ "$actual_target_sha" = "$expected_target_sha" ] || {
      echo "FATAL: shadow no-opt-in changed target: expected_sha256=$expected_target_sha actual_sha256=$actual_target_sha" >&2
      exit 1
    }
    if docker exec "$smoke_container" test -e "${target_path}.bundled.bak"; then
      echo "FATAL: shadow no-opt-in created bundled backup: ${target_path}.bundled.bak" >&2
      exit 1
    fi
    printf '%s\t%s\n' "$server_id" shadow_no_opt_in >>"$observed_coverage"
    docker rm -f "$smoke_container" >/dev/null
  fi

  log_cursor=0
  docker run --detach \
    --name "$smoke_container" \
    -e PUID=1000 \
    -e PGID=1000 \
    "${runtime_env[@]}" \
    "$smoke_ref"
  if [ "$MATRIX_MOD" = "plex" ]; then
    wait_for_plex_slice "$log_cursor" "$run1_logs" "run 1" 'plex_patch event=source-id-patched binary=/usr/lib/plexmediaserver/Plex Media Server' 'pool_patch event=patched binary=/usr/lib/plexmediaserver/Plex Media Scanner'
    wait_for_slice_marker "$log_cursor" "$run1_logs" '[ls.io-init] done.' "run 1"
    wait_for_tcp_port 32400 "run 1"
    write_log_slice "$log_cursor" "$run1_logs"
    debug_cat "$run1_logs"
    assert_plex_run "$run1_logs" "run 1" installed "$MATRIX_ARCH_SUFFIX" "$expected_arch_re" "$bad_signal_re"
    assert_runtime_load "$run1_logs" "run 1" "$MATRIX_MOD" "$SQLITE_VERSION_DOTTED"
  else
    wait_for_slice_marker "$log_cursor" "$run1_logs" 'mod=emby phase=04-config event=missing-config' "run 1"
    wait_for_slice_marker "$log_cursor" "$run1_logs" '[ls.io-init] done.' "run 1"
    wait_for_tcp_port 8096 "run 1"
    docker exec --user 0:0 "$smoke_container" test -f /config/config/system.xml || wait_for_emby_system_xml
    write_log_slice "$log_cursor" "$run1_logs"
    debug_cat "$run1_logs"
    assert_common_run "$run1_logs" "run 1" "$expected_arch_re" "$bad_signal_re"
    assert_swap_run "$run1_logs" "run 1" installed
    require_grep 'mod=emby phase=04-config event=missing-config' "$run1_logs" "FATAL: run 1 missing Emby initial missing-config marker"
    assert_runtime_load "$run1_logs" "run 1" "$MATRIX_MOD" "$SQLITE_VERSION_DOTTED"
  fi
  if [ "$support_status" = "shadow_eligible" ] && [ "$MATRIX_MOD" = "plex" ]; then
    run_shadow_candidate "${tmpdir}/smoke-${server_tag}-run1-candidate.log" "run 1"
    run_shadow_off_control "${tmpdir}/smoke-${server_tag}-shadow-off-control.log"
    printf '%s\t%s\n' "$server_id" shadow_install >>"$observed_coverage"
  elif [ "$support_status" = "shadow_eligible" ]; then
    # Emby has no SQL client that loads its library, so there is no candidate query and no shadow-off control; the run's own log slice proves shadow mode.
    assert_emby_shadow_run "$run1_logs" "run 1"
    printf '%s\t%s\n' "$server_id" shadow_install >>"$observed_coverage"
  else
    printf '%s\t%s\n' "$server_id" normal_install >>"$observed_coverage"
  fi

  log_cursor="$(capture_log_cursor)"
  docker stop -t 60 "$smoke_container" >/dev/null
  docker start "$smoke_container" >/dev/null
  if [ "$MATRIX_MOD" = "plex" ]; then
    wait_for_plex_slice "$log_cursor" "$run2_logs" "run 2" 'plex_patch event=already-patched binary=/usr/lib/plexmediaserver/Plex Media Server' 'pool_patch event=already-patched binary=/usr/lib/plexmediaserver/Plex Media Scanner'
    wait_for_slice_marker "$log_cursor" "$run2_logs" '[ls.io-init] done.' "run 2"
    wait_for_tcp_port 32400 "run 2"
    write_log_slice "$log_cursor" "$run2_logs"
    debug_cat "$run2_logs"
    assert_plex_run "$run2_logs" "run 2" skip "$MATRIX_ARCH_SUFFIX" "$expected_arch_re" "$bad_signal_re"
    assert_runtime_load "$run2_logs" "run 2" "$MATRIX_MOD" "$SQLITE_VERSION_DOTTED"
  else
    wait_for_slice_marker "$log_cursor" "$run2_logs" 'mod=emby phase=04-config event=complete' "run 2"
    wait_for_tcp_port 8096 "run 2"
    write_log_slice "$log_cursor" "$run2_logs"
    debug_cat "$run2_logs"
    assert_common_run "$run2_logs" "run 2" "$expected_arch_re" "$bad_signal_re"
    assert_swap_run "$run2_logs" "run 2" skip
    for config_tag in MaxLibraryDbConnections MaxAuthDbConnections MaxOtherDbConnections EnableSqLiteMmio; do
      assert_emby_tag_transition "$run2_logs" "$config_tag" "run 2"
    done
    assert_runtime_load "$run2_logs" "run 2" "$MATRIX_MOD" "$SQLITE_VERSION_DOTTED"
  fi
  if [ "$support_status" = "shadow_eligible" ] && [ "$MATRIX_MOD" = "plex" ]; then
    run_shadow_candidate "${tmpdir}/smoke-${server_tag}-run2-candidate.log" "run 2"
    printf '%s\t%s\n' "$server_id" shadow_restart_1 >>"$observed_coverage"
  elif [ "$support_status" = "shadow_eligible" ]; then
    assert_emby_shadow_run "$run2_logs" "run 2"
    printf '%s\t%s\n' "$server_id" shadow_restart_1 >>"$observed_coverage"
  else
    printf '%s\t%s\n' "$server_id" normal_restart_1 >>"$observed_coverage"
  fi

  log_cursor="$(capture_log_cursor)"
  docker stop -t 60 "$smoke_container" >/dev/null
  docker start "$smoke_container" >/dev/null
  if [ "$MATRIX_MOD" = "plex" ]; then
    wait_for_plex_slice "$log_cursor" "$run3_logs" "run 3" 'plex_patch event=already-patched binary=/usr/lib/plexmediaserver/Plex Media Server' 'pool_patch event=already-patched binary=/usr/lib/plexmediaserver/Plex Media Scanner'
    wait_for_slice_marker "$log_cursor" "$run3_logs" '[ls.io-init] done.' "run 3"
    wait_for_tcp_port 32400 "run 3"
    write_log_slice "$log_cursor" "$run3_logs"
    debug_cat "$run3_logs"
    assert_plex_run "$run3_logs" "run 3" skip "$MATRIX_ARCH_SUFFIX" "$expected_arch_re" "$bad_signal_re"
    assert_runtime_load "$run3_logs" "run 3" "$MATRIX_MOD" "$SQLITE_VERSION_DOTTED"
  else
    wait_for_slice_marker "$log_cursor" "$run3_logs" 'mod=emby phase=04-config event=complete' "run 3"
    wait_for_tcp_port 8096 "run 3"
    write_log_slice "$log_cursor" "$run3_logs"
    debug_cat "$run3_logs"
    assert_common_run "$run3_logs" "run 3" "$expected_arch_re" "$bad_signal_re"
    assert_swap_run "$run3_logs" "run 3" skip
    assert_emby_run3_idempotent "$run3_logs"
    assert_runtime_load "$run3_logs" "run 3" "$MATRIX_MOD" "$SQLITE_VERSION_DOTTED"
  fi
  if [ "$support_status" = "shadow_eligible" ] && [ "$MATRIX_MOD" = "plex" ]; then
    run_shadow_candidate "${tmpdir}/smoke-${server_tag}-run3-candidate.log" "run 3"
    printf '%s\t%s\n' "$server_id" shadow_restart_2 >>"$observed_coverage"
  elif [ "$support_status" = "shadow_eligible" ]; then
    assert_emby_shadow_run "$run3_logs" "run 3"
    printf '%s\t%s\n' "$server_id" shadow_restart_2 >>"$observed_coverage"
  else
    printf '%s\t%s\n' "$server_id" normal_restart_2 >>"$observed_coverage"
  fi

  docker rm -f "$smoke_container" >/dev/null 2>&1 || true
  trap - EXIT

  if [ "$support_status" = "supported" ] && [ "$MATRIX_ARCH_SUFFIX" = "amd64" ]; then
    smoke_server_id="$(group_smoke_server_for_server "$server_id")"
    if [ "$server_id" = "$smoke_server_id" ]; then
      override_logs="${tmpdir}/smoke-${server_tag}-supported-override.log"
      override_value="${tmpdir}/smoke-${server_tag}-supported-override-value"
      printf '%s\t%s\n' "$server_id" supported_override >>"$expected_coverage"
      trap 'docker logs "$smoke_container" 2>&1 || true; docker rm -f "$smoke_container" >/dev/null 2>&1 || true' EXIT
      docker run --detach \
        --name "$smoke_container" \
        -e PUID=1000 \
        -e PGID=1000 \
        -e SQLITE3_DISABLE_SHADOW_MODE=0 \
        "$smoke_ref"
      wait_for_slice_marker 0 "$override_logs" 'event=shadow-setting-overridden' "supported override"
      wait_for_slice_marker 0 "$override_logs" '[ls.io-init] done.' "supported override"
      write_log_slice 0 "$override_logs"
      docker exec "$smoke_container" cat /run/s6/container_environment/SQLITE3_DISABLE_SHADOW_MODE >"$override_value"
      assert_shadow_override "$override_logs" "supported override" "$override_value"
      printf '%s\t%s\n' "$server_id" supported_override >>"$observed_coverage"
      docker rm -f "$smoke_container" >/dev/null 2>&1 || true
      trap - EXIT
    fi
  fi
}

while IFS=$'\t' read -r server_id lsio_image _compat_group support_status; do
  [ -n "$server_id" ] || continue
  run_support_smoke "$server_id" "$lsio_image" "$support_status"
done < "$support_rows"

assert_smoke_coverage "$expected_coverage" "$observed_coverage"
mkdir -p "mod-image-${MATRIX_MOD}-${MATRIX_ARCH_SUFFIX}"
docker save "$mod_ref" -o "mod-image-${MATRIX_MOD}-${MATRIX_ARCH_SUFFIX}/image.tar"
printf '%s\n' "$mod_ref" > "mod-image-${MATRIX_MOD}-${MATRIX_ARCH_SUFFIX}/image-ref.txt"
