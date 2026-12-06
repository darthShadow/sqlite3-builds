#!/usr/bin/env bash
set -euo pipefail

repo_root="$(cd -- "$(dirname -- "$0")/.." && pwd -P)"
tmp_parent="${TMPDIR:-/tmp}"
tmp_root="$(mktemp -d "${tmp_parent%/}/check-pin-alignment-negative.XXXXXX" 2>/dev/null || mktemp -d /tmp/check-pin-alignment-negative.XXXXXX)"

cleanup() {
  rm -rf "$tmp_root"
}
trap cleanup EXIT

fail() {
  echo "FATAL: $*" >&2
  exit 1
}

stage_scratch() {
  scratch="$1"
  mkdir -p \
    "$scratch/tests" \
    "$scratch/tests/fixtures/emby-fts-rewrite" \
    "$scratch/pins" \
    "$scratch/.github/workflows" \
    "$scratch/build" \
    "$scratch/docker-cli" \
    "$scratch/docker-library" \
    "$scratch/docker-build-base" \
    "$scratch/docs" \
    "$scratch/docs/architecture" \
    "$scratch/docs/invariants" \
    "$scratch/lsio-mods/shared/cont-init-fragments" \
    "$scratch/src" \
    "$scratch/tools/ci" \
    "$scratch/tools/lsio-mod" \
    "$scratch/tools" \
    "$scratch/scripts" \
    "$scratch/lsio-mods/plex/root-fs/etc/s6-overlay/s6-rc.d/init-mod-sqlite3-plexpatch"
  mkdir -p "$scratch/docs/runbooks/query-measure/families"

  cp "$repo_root/tests/check_pin_alignment.sh" "$scratch/tests/check_pin_alignment.sh"
  cp "$repo_root/pins/versions.env" "$scratch/pins/versions.env"
  cp "$repo_root/pins/library-compat-groups.tsv" "$scratch/pins/library-compat-groups.tsv"
  cp "$repo_root/pins/runtime-support.tsv" "$scratch/pins/runtime-support.tsv"
  cp "$repo_root/pins/runtime-baselines.tsv" "$scratch/pins/runtime-baselines.tsv"
  cp "$repo_root/.github/workflows/sqlite-build.yml" "$scratch/.github/workflows/sqlite-build.yml"
  cp "$repo_root/.github/workflows/base.yml" "$scratch/.github/workflows/base.yml"
  cp "$repo_root/build/Build.sh" "$scratch/build/Build.sh"
  cp "$repo_root/build/build_static_sqlite.sh" "$scratch/build/build_static_sqlite.sh"
  cp "$repo_root/build/base_image_ref.sh" "$scratch/build/base_image_ref.sh"
  cp "$repo_root/build/expected-sqlite-config-count.txt" "$scratch/build/expected-sqlite-config-count.txt"
  cp "$repo_root/build/expected-sqlite-dbconfig-count.txt" "$scratch/build/expected-sqlite-dbconfig-count.txt"
  cp "$repo_root/docker-cli/Dockerfile" "$scratch/docker-cli/Dockerfile"
  cp "$repo_root/docker-library/Dockerfile" "$scratch/docker-library/Dockerfile"
  cp "$repo_root/docker-build-base/Dockerfile" "$scratch/docker-build-base/Dockerfile"
  cp "$repo_root/docker-build-base/ubuntu-toolchain-r-test.asc" "$scratch/docker-build-base/ubuntu-toolchain-r-test.asc"
  cp "$repo_root/CLAUDE.md" "$scratch/CLAUDE.md"
  cp "$repo_root/README.md" "$scratch/README.md"
  cp "$repo_root/docs/env-vars.md" "$scratch/docs/env-vars.md"
  cp "$repo_root/docs/baked-pins-schema.md" "$scratch/docs/baked-pins-schema.md"
  cp "$repo_root/docs/runtime-baseline-derivation.md" "$scratch/docs/runtime-baseline-derivation.md"
  cp "$repo_root/tests/plex_fts_rewrite_smoke.c" "$scratch/tests/plex_fts_rewrite_smoke.c"
  cp "$repo_root/tests/emby_fts_rewrite_smoke.c" "$scratch/tests/emby_fts_rewrite_smoke.c"
  cp "$repo_root/tests/stmt_trace_smoke.c" "$scratch/tests/stmt_trace_smoke.c"
  cp "$repo_root/tests/plex_fts_rewrite_prepare_bench.c" "$scratch/tests/plex_fts_rewrite_prepare_bench.c"
  cp "$repo_root/tests/emby_fts_rewrite_prepare_bench.c" "$scratch/tests/emby_fts_rewrite_prepare_bench.c"
  for fixture in \
    latest-episodes-three-step-literal.sql \
    latest-episodes-three-step-bound.sql \
    latest-movies-three-step-literal.sql \
    latest-movies-three-step-bound.sql \
    latest-mixed-three-step-literal.sql \
    latest-mixed-three-step-user-bound.sql \
    latest-mixed-three-step-limit-bound.sql \
    latest-mixed-three-step-both-bound.sql
  do
    cp "$repo_root/tests/fixtures/emby-fts-rewrite/$fixture" \
      "$scratch/tests/fixtures/emby-fts-rewrite/$fixture"
  done
  cp "$repo_root/docs/architecture.md" "$scratch/docs/architecture.md"
  cp "$repo_root/docs/architecture/build.md" "$scratch/docs/architecture/build.md"
  cp "$repo_root/docs/architecture/lsio-mods.md" "$scratch/docs/architecture/lsio-mods.md"
  cp "$repo_root/docs/architecture/observability.md" "$scratch/docs/architecture/observability.md"
  cp "$repo_root/docs/architecture/rewrite-engine.md" "$scratch/docs/architecture/rewrite-engine.md"
  cp "$repo_root/docs/architecture/smoke-tests.md" "$scratch/docs/architecture/smoke-tests.md"
  cp "$repo_root/docs/extending.md" "$scratch/docs/extending.md"
  cp "$repo_root/docs/invariants/sqlite3-builds.md" "$scratch/docs/invariants/sqlite3-builds.md"
  cp "$repo_root/docs/plex-pool-patch-derivation.md" "$scratch/docs/plex-pool-patch-derivation.md"
  cp "$repo_root/src/auto_extension.c" "$scratch/src/auto_extension.c"
  cp "$repo_root/src/emby_fts_rewrite.c" "$scratch/src/emby_fts_rewrite.c"
  cp "$repo_root/src/fts_lex.c" "$scratch/src/fts_lex.c"
  cp "$repo_root/src/observability.c" "$scratch/src/observability.c"
  cp "$repo_root/src/observability.h" "$scratch/src/observability.h"
  cp "$repo_root/src/plex_fts_rewrite.c" "$scratch/src/plex_fts_rewrite.c"
  cp "$repo_root/src/rewrite_modes.h" "$scratch/src/rewrite_modes.h"
  cp "$repo_root/src/runtime_optimize.c" "$scratch/src/runtime_optimize.c"
  cp "$repo_root/src/slow_query_tracker.c" "$scratch/src/slow_query_tracker.c"
  cp "$repo_root/docs/runbooks/query-measure/families/plex-guid-like.sh" "$scratch/docs/runbooks/query-measure/families/plex-guid-like.sh"
  cp "$repo_root/docs/runbooks/query-measure/families/emby-fanout.sh" "$scratch/docs/runbooks/query-measure/families/emby-fanout.sh"
  cp "$repo_root/docs/runbooks/query-measure/families/emby-search.sh" "$scratch/docs/runbooks/query-measure/families/emby-search.sh"
  cp "$repo_root/docs/runbooks/query-measure/families/emby-dashboard.sh" "$scratch/docs/runbooks/query-measure/families/emby-dashboard.sh"
  cp "$repo_root/docs/runbooks/slow-query-investigation.md" "$scratch/docs/runbooks/slow-query-investigation.md"
  cp "$repo_root/tests/abi_obsolete_config_ops_test.sh" "$scratch/tests/abi_obsolete_config_ops_test.sh"
  cp "$repo_root/tests/stage_lsio_mod_baked_pins_test.sh" "$scratch/tests/stage_lsio_mod_baked_pins_test.sh"
  cp "$repo_root/tools/ci/mod-bake-smoke.sh" "$scratch/tools/ci/mod-bake-smoke.sh"
  cp "$repo_root/tools/lsio-mod/render-lsio-mod-baked-pins.sh" "$scratch/tools/lsio-mod/render-lsio-mod-baked-pins.sh"
  cp "$repo_root/tools/lsio-mod/stage-lsio-mod.sh" "$scratch/tools/lsio-mod/stage-lsio-mod.sh"
  cp "$repo_root/lsio-mods/shared/cont-init-fragments/manifest-parser.sh" "$scratch/lsio-mods/shared/cont-init-fragments/manifest-parser.sh"
  cp "$repo_root/lsio-mods/shared/cont-init-fragments/selector.sh" "$scratch/lsio-mods/shared/cont-init-fragments/selector.sh"
  cp "$repo_root/lsio-mods/shared/cont-init-fragments/plex-patch.sh" "$scratch/lsio-mods/shared/cont-init-fragments/plex-patch.sh"
  cp "$repo_root/scripts/optimize_media_servers.sh" "$scratch/scripts/optimize_media_servers.sh"
  cp "$repo_root/lsio-mods/plex/root-fs/etc/s6-overlay/s6-rc.d/init-mod-sqlite3-plexpatch/run" \
    "$scratch/lsio-mods/plex/root-fs/etc/s6-overlay/s6-rc.d/init-mod-sqlite3-plexpatch/run"
}

assert_rejected() {
  name="$1"
  injected_path="$2"
  scratch="$tmp_root/$name"
  stage_scratch "$scratch"

  case "$injected_path" in
    pins/versions.env)
      printf '\nPLEX_IMAGE_TAG=foo\n' >> "$scratch/$injected_path"
      ;;
    scripts/reintroduced-pin.sh)
      printf '%s\n' 'PLEX_IMAGE_TAG=foo' > "$scratch/$injected_path"
      ;;
    docker-build-base/reintroduced-pin.sh)
      printf '%s\n' 'PLEX_IMAGE_TAG=foo' > "$scratch/$injected_path"
      ;;
    *)
      fail "unsupported injected path: $injected_path"
      ;;
  esac

  set +e
  output="$(cd "$scratch" && bash tests/check_pin_alignment.sh 2>&1)"
  status=$?
  set -e

  if [ "$status" -eq 0 ]; then
    printf '%s\n' "$output" >&2
    fail "$name: check_pin_alignment.sh accepted injected retired scalar"
  fi

  if ! printf '%s\n' "$output" | grep -Fq "$injected_path:"; then
    printf '%s\n' "$output" >&2
    fail "$name: missing injected path in guard output"
  fi

  if ! printf '%s\n' "$output" | grep -Fq 'FATAL: retired scalar pin reappeared'; then
    printf '%s\n' "$output" >&2
    fail "$name: missing retired-scalar fatal message"
  fi
}

assert_fails_with() {
  name="$1"
  expected_text="$2"
  scratch="$tmp_root/$name"
  stage_scratch "$scratch"

  case "$name" in
    missing-base-ref-script-input)
      grep -Fv 'printf '\''%s'\'' "${CMAKE_SHA256_AARCH64}"' \
        "$scratch/build/base_image_ref.sh" > "$scratch/build/base_image_ref.sh.tmp"
      mv "$scratch/build/base_image_ref.sh.tmp" "$scratch/build/base_image_ref.sh"
      ;;
    inline-generic-base)
      awk '
        $0 == "FROM ${BASE_IMAGE} AS base-generic" {
          print "FROM ubuntu:18.04 AS base-generic"
          print "RUN add-apt-repository ppa:ubuntu-toolchain-r/test"
          next
        }
        { print }
      ' "$scratch/docker-library/Dockerfile" > "$scratch/docker-library/Dockerfile.tmp"
      mv "$scratch/docker-library/Dockerfile.tmp" "$scratch/docker-library/Dockerfile"
      ;;
    library-copy-before-dependencies)
      python3 - "$scratch/docker-library/Dockerfile" <<'PY'
from pathlib import Path
import sys

path = Path(sys.argv[1])
text = path.read_text()
copy_line = "COPY src/observability.c /app/observability.c\n"
anchor = "ARG ICU_SOURCE_VERSION\n"
if text.count(copy_line) != 1 or text.count(anchor) != 1:
    raise SystemExit("unexpected Dockerfile fixture shape")
text = text.replace(copy_line, "", 1)
text = text.replace(anchor, copy_line + "\n" + anchor, 1)
path.write_text(text)
PY
      ;;
    flagged-library-copy-before-dependencies)
      python3 - "$scratch/docker-library/Dockerfile" <<'PY'
from pathlib import Path
import sys

path = Path(sys.argv[1])
text = path.read_text()
copy_line = "COPY --chown=1000:1000 src/observability.c /app/observability.c\n"
marker = "ENV MIMALLOC_LIB=/opt/mimalloc/lib/libmimalloc.a\n"
if text.count(copy_line) != 0 or text.count(marker) != 1:
    raise SystemExit("unexpected flagged Dockerfile fixture shape")
text = text.replace(marker, copy_line + marker, 1)
path.write_text(text)
PY
      ;;
    gha-cache-backend)
      python3 - "$scratch/.github/workflows/sqlite-build.yml" <<'PY'
from pathlib import Path
import sys

path = Path(sys.argv[1])
text = path.read_text()
old = '--cache-from type=registry,ref="${event_cache_ref}"'
if old not in text:
    raise SystemExit("registry event-cache import fixture missing")
path.write_text(text.replace(old, '--cache-from type=gha,scope="$cache_scope"', 1))
PY
      ;;
    pr-cache-writer)
      python3 - "$scratch/.github/workflows/sqlite-build.yml" <<'PY'
from pathlib import Path
import sys

path = Path(sys.argv[1])
text = path.read_text()
old = "  CACHE_EXPORT_ENABLED: ${{ (github.event_name == 'push' && github.ref == 'refs/heads/main' && github.repository == 'darthshadow/sqlite3-builds') || (github.event_name == 'pull_request' && github.event.pull_request.head.repo.full_name == github.repository) }}"
new = "  CACHE_EXPORT_ENABLED: ${{ (github.event_name == 'push' && github.ref == 'refs/heads/main' && github.repository == 'darthshadow/sqlite3-builds') || github.event_name == 'pull_request' }}"
if text.count(old) != 1:
    raise SystemExit("fork-PR cache-writer gate fixture missing")
path.write_text(text.replace(old, new, 1))
PY
      ;;
    pr-baseline-cache-writer)
      python3 - "$scratch/.github/workflows/sqlite-build.yml" <<'PY'
from pathlib import Path
import sys

path = Path(sys.argv[1])
text = path.read_text()
old = "  CACHE_EVENT_NAME: ${{ github.event_name == 'pull_request' && format('pr-{0}', github.event.pull_request.number) || 'baseline' }}"
new = "  CACHE_EVENT_NAME: baseline"
if text.count(old) != 1:
    raise SystemExit("event-scoped cache-name fixture missing")
path.write_text(text.replace(old, new, 1))
PY
      ;;
    concurrency-pr-source-repo-collision)
      python3 - "$scratch/.github/workflows/sqlite-build.yml" <<'PY'
from pathlib import Path
import sys

path = Path(sys.argv[1])
text = path.read_text()
contexts = [
    ("fork-one/sqlite3-builds", "feature", 101),
    ("fork-two/sqlite3-builds", "feature", 202),
]
legacy_keys = [head_ref for _source_repo, head_ref, _pr_number in contexts]
pr_keys = [f"pr-{pr_number}" for _source_repo, _head_ref, pr_number in contexts]
if contexts[0][0] == contexts[1][0] or legacy_keys[0] != legacy_keys[1] or pr_keys[0] == pr_keys[1]:
    raise SystemExit("cross-repository same-branch concurrency fixture invalid")
old = "  group: ${{ github.workflow }}-${{ github.event_name == 'pull_request' && format('pr-{0}', github.event.pull_request.number) || github.ref || github.run_id }}\n"
new = "  group: ${{ github.workflow }}-${{ github.head_ref || github.ref || github.run_id }}\n"
if text.count(old) != 1:
    raise SystemExit("PR-number concurrency fixture missing")
path.write_text(text.replace(old, new, 1))
PY
      ;;
    moved-cli-event-cache-import-to-generic)
      python3 - "$scratch/.github/workflows/sqlite-build.yml" <<'PY'
from pathlib import Path
import sys

path = Path(sys.argv[1])
text = path.read_text()
cli_start = text.index("      - name: Build sqlite CLI\n")
cli_end = text.index("      - name: Export sqlite CLI build cache\n", cli_start)
generic_start = text.index("      - name: Build sqlite library\n", cli_end)
generic_end = text.index("      - name: Export sqlite generic library build cache\n", generic_start)
cli_block = text[cli_start:cli_end]
generic_block = text[generic_start:generic_end]
line = '            --cache-from type=registry,ref="${event_cache_ref}" \\\n'
anchor = '            --cache-from type=registry,ref="${baseline_cache_ref}" \\\n'
if cli_block.count(line) != 1 or generic_block.count(line) != 1 or generic_block.count(anchor) != 1:
    raise SystemExit("cross-family event-cache import move fixture missing")
cli_block = cli_block.replace(line, "", 1)
generic_block = generic_block.replace(anchor, line + anchor, 1)
text = text[:cli_start] + cli_block + text[cli_end:generic_start] + generic_block + text[generic_end:]
path.write_text(text)
PY
      ;;
    moved-plex-cache-export-to-generic)
      python3 - "$scratch/.github/workflows/sqlite-build.yml" <<'PY'
from pathlib import Path
import sys

path = Path(sys.argv[1])
text = path.read_text()
generic_start = text.index("      - name: Export sqlite generic library build cache\n")
generic_end = text.index("      - name: Extract binary from docker image\n", generic_start)
plex_start = text.index("      - name: Export sqlite Plex library build cache\n", generic_end)
plex_end = text.index("      - name: Extract Plex library from docker image\n", plex_start)
generic_block = text[generic_start:generic_end]
plex_block = text[plex_start:plex_end]
line = '            --cache-to type=registry,ref="${event_cache_ref}",mode=max,oci-mediatypes=true,image-manifest=true,compression=zstd \\\n'
if generic_block.count(line) != 1 or plex_block.count(line) != 1:
    raise SystemExit("cross-family event-cache export move fixture missing")
generic_block = generic_block.replace(line, line + line, 1)
plex_block = plex_block.replace(line, "", 1)
text = text[:generic_start] + generic_block + text[generic_end:plex_start] + plex_block + text[plex_end:]
path.write_text(text)
PY
      ;;
    missing-generic-event-cache-import)
      python3 - "$scratch/.github/workflows/sqlite-build.yml" <<'PY'
from pathlib import Path
import sys

path = Path(sys.argv[1])
text = path.read_text()
start = text.index("      - name: Build sqlite library\n")
end = text.index("      - name: Export sqlite generic library build cache\n", start)
block = text[start:end]
line = '            --cache-from type=registry,ref="${event_cache_ref}" \\\n'
if block.count(line) != 1:
    raise SystemExit("generic event-cache import fixture missing")
text = text[:start] + block.replace(line, "", 1) + text[end:]
path.write_text(text)
PY
      ;;
    missing-plex-cache-export)
      python3 - "$scratch/.github/workflows/sqlite-build.yml" <<'PY'
from pathlib import Path
import sys

path = Path(sys.argv[1])
text = path.read_text()
start = text.index("      - name: Export sqlite Plex library build cache\n")
end = text.index("      - name: Extract Plex library from docker image\n", start)
block = text[start:end]
line = '            --cache-to type=registry,ref="${event_cache_ref}",mode=max,oci-mediatypes=true,image-manifest=true,compression=zstd \\\n'
if block.count(line) != 1:
    raise SystemExit("Plex event-cache export fixture missing")
text = text[:start] + block.replace(line, "", 1) + text[end:]
path.write_text(text)
PY
      ;;
    cache-export-not-best-effort)
      python3 - "$scratch/.github/workflows/sqlite-build.yml" <<'PY'
from pathlib import Path
import sys

path = Path(sys.argv[1])
text = path.read_text()
start = text.index("      - name: Export sqlite generic library build cache\n")
end = text.index("      - name: Extract binary from docker image\n", start)
block = text[start:end]
line = "        continue-on-error: true\n"
if block.count(line) != 1:
    raise SystemExit("generic best-effort export fixture missing")
text = text[:start] + block.replace(line, "", 1) + text[end:]
path.write_text(text)
PY
      ;;
    concurrency-tag-cancel-enabled)
      python3 - "$scratch/.github/workflows/sqlite-build.yml" <<'PY'
from pathlib import Path
import sys

path = Path(sys.argv[1])
text = path.read_text()
old = "  cancel-in-progress: ${{ !startsWith(github.ref, 'refs/tags/') }}\n"
new = "  cancel-in-progress: true\n"
if text.count(old) != 1:
    raise SystemExit("tag concurrency exception fixture missing")
path.write_text(text.replace(old, new, 1))
PY
      ;;
    cache-export-ungated)
      python3 - "$scratch/.github/workflows/sqlite-build.yml" <<'PY'
from pathlib import Path
import sys

path = Path(sys.argv[1])
text = path.read_text()
start = text.index("      - name: Export sqlite Plex library build cache\n")
end = text.index("      - name: Extract Plex library from docker image\n", start)
block = text[start:end]
line = "        if: env.CACHE_EXPORT_ENABLED == 'true'\n"
if block.count(line) != 1:
    raise SystemExit("Plex cache event-gate fixture missing")
text = text[:start] + block.replace(line, "", 1) + text[end:]
path.write_text(text)
PY
      ;;
    rewrite-catalogue-missing-guid)
      python3 - "$scratch/src/rewrite_modes.h" <<'PY'
from pathlib import Path
import sys
path = Path(sys.argv[1])
text = path.read_text()
line = '    X(PLEX_GUID_LIKE, "plex", "guid+like-null", "plex_fts_rewrite", 0) \\\n'
if text.count(line) != 1:
    raise SystemExit("PLEX_GUID_LIKE catalogue fixture missing")
path.write_text(text.replace(line, "", 1))
PY
      ;;
    rewrite-catalogue-browse-eligible)
      python3 - "$scratch/src/rewrite_modes.h" <<'PY'
from pathlib import Path
import sys
path = Path(sys.argv[1])
text = path.read_text()
old = '    X(EMBY_BROWSE, "emby", "fanout+browse", "emby_fts_rewrite", 0) \\\n'
new = '    X(EMBY_BROWSE, "emby", "fanout+browse", "emby_fts_rewrite", 1) \\\n'
if text.count(old) != 1:
    raise SystemExit("EMBY_BROWSE eligibility fixture missing")
path.write_text(text.replace(old, new, 1))
PY
      ;;
    rewrite-resume-wrong-valid-token)
      python3 - "$scratch/src/emby_fts_rewrite.c" <<'PY'
from pathlib import Path
import sys
path = Path(sys.argv[1])
text = path.read_text()
old = "    candidate->mode = OBS_MODE_EMBY_RESUME;\n"
new = "    candidate->mode = OBS_MODE_EMBY_FTS;\n"
if text.count(old) != 1:
    raise SystemExit("Emby resume producer fixture missing")
path.write_text(text.replace(old, new, 1))
PY
      ;;
    rewrite-guid-raw-producer)
      python3 - "$scratch/src/plex_fts_rewrite.c" <<'PY'
from pathlib import Path
import sys
path = Path(sys.argv[1])
text = path.read_text()
old = "                OBS_MODE_PLEX_GUID_LIKE\n"
new = '                "guid+like-null"\n'
if text.count(old) != 1:
    raise SystemExit("Plex GUID producer fixture missing")
path.write_text(text.replace(old, new, 1))
PY
      ;;
    rewrite-raw-wire-slow-query)
      printf '%s\n' 'candidate->mode = "guid+like-null";' >> "$scratch/src/slow_query_tracker.c"
      ;;
    rewrite-docker-copy-missing)
      python3 - "$scratch/docker-library/Dockerfile" <<'PY'
from pathlib import Path
import sys
path = Path(sys.argv[1])
text = path.read_text()
line = "COPY src/rewrite_modes.h /app/rewrite_modes.h\n"
if text.count(line) != 1:
    raise SystemExit("rewrite_modes Docker COPY fixture missing")
path.write_text(text.replace(line, "", 1))
PY
      ;;
    rewrite-docker-count-restored-18)
      python3 - "$scratch/tests/check_pin_alignment.sh" <<'PY'
from pathlib import Path
import sys
path = Path(sys.argv[1])
text = path.read_text()
old = "  19 \\\n  'library dependency layers before all project COPY lines'"
new = "  18 \\\n  'library dependency layers before all project COPY lines'"
if text.count(old) != 1:
    raise SystemExit("19-copy checker fixture missing")
path.write_text(text.replace(old, new, 1))
PY
      ;;
    rewrite-runbook-row-drift)
      python3 - "$scratch/docs/runbooks/query-measure/families/emby-search.sh" <<'PY'
from pathlib import Path
import sys
path = Path(sys.argv[1])
text = path.read_text()
old = "Emby People mode catalogue contract drifted"
new = "Emby people mode catalogue contract drifted"
if text.count(old) != 1:
    raise SystemExit("Emby People runbook row fixture missing")
path.write_text(text.replace(old, new, 1))
PY
      ;;
    rewrite-abi-observability-header-missing)
      grep -Fv 'cp "${repo_root}/src/observability.h" "${tmpdir}/observability.h"' \
        "$scratch/tests/abi_obsolete_config_ops_test.sh" > "$scratch/tests/abi_obsolete_config_ops_test.sh.tmp"
      mv "$scratch/tests/abi_obsolete_config_ops_test.sh.tmp" "$scratch/tests/abi_obsolete_config_ops_test.sh"
      ;;
    rewrite-abi-mode-header-missing)
      grep -Fv 'cp "${repo_root}/src/rewrite_modes.h" "${tmpdir}/rewrite_modes.h"' \
        "$scratch/tests/abi_obsolete_config_ops_test.sh" > "$scratch/tests/abi_obsolete_config_ops_test.sh.tmp"
      mv "$scratch/tests/abi_obsolete_config_ops_test.sh.tmp" "$scratch/tests/abi_obsolete_config_ops_test.sh"
      ;;
    stmt-sampling-source-literal)
      awk '
        $0 == "        (stmt_sampling && strcmp(stmt_sampling, \"1\") == 0) ? 1 : 0," {
          print "        (stmt_sampling && strcmp(stmt_sampling, \"0\") == 0) ? 1 : 0,"
          next
        }
        { print }
      ' "$scratch/src/observability.c" > "$scratch/src/observability.c.tmp"
      mv "$scratch/src/observability.c.tmp" "$scratch/src/observability.c"
      ;;
    stmt-sampling-doc-literal)
      awk '
        index($0, "| `SQLITE3_DISABLE_STMT_TRACE_SAMPLING` |") == 1 {
          sub("Literal `1` logs every", "Literal `0` logs every")
        }
        { print }
      ' "$scratch/docs/env-vars.md" > "$scratch/docs/env-vars.md.tmp"
      mv "$scratch/docs/env-vars.md.tmp" "$scratch/docs/env-vars.md"
      ;;
    stmt-sampling-claude-literal)
      awk '
        { gsub("SQLITE3_DISABLE_STMT_TRACE_SAMPLING=1", "SQLITE3_DISABLE_STMT_TRACE_SAMPLING=0"); print }
      ' "$scratch/CLAUDE.md" > "$scratch/CLAUDE.md.tmp"
      mv "$scratch/CLAUDE.md.tmp" "$scratch/CLAUDE.md"
      ;;
    compat-nine-column)
      awk 'BEGIN { FS=OFS="\t" } { $9="extra"; print }' \
        "$scratch/pins/library-compat-groups.tsv" > "$scratch/pins/library-compat-groups.tsv.tmp"
      mv "$scratch/pins/library-compat-groups.tsv.tmp" "$scratch/pins/library-compat-groups.tsv"
      ;;
    support-seven-column)
      cut -f1-7 "$scratch/pins/runtime-support.tsv" > "$scratch/pins/runtime-support.tsv.tmp"
      mv "$scratch/pins/runtime-support.tsv.tmp" "$scratch/pins/runtime-support.tsv"
      ;;
    active-plex-source-id-malformed)
      awk 'BEGIN { FS=OFS="\t" } $1=="plex" && ($5=="supported" || $5=="shadow_eligible") { $8="bad" } { print }' \
        "$scratch/pins/runtime-support.tsv" > "$scratch/pins/runtime-support.tsv.tmp"
      mv "$scratch/pins/runtime-support.tsv.tmp" "$scratch/pins/runtime-support.tsv"
      ;;
    emby-source-id-present)
      awk 'BEGIN { FS=OFS="\t" } $1=="emby" { $8="2022-09-29 15:55:41 a29f9949895322123f7c38fbe94c649a9d6e6c9cd0c3b41c96d694552f26b309" } { print }' \
        "$scratch/pins/runtime-support.tsv" > "$scratch/pins/runtime-support.tsv.tmp"
      mv "$scratch/pins/runtime-support.tsv.tmp" "$scratch/pins/runtime-support.tsv"
      ;;
    shadow-mode-wrong-polarity)
      python3 - "$scratch/src/observability.c" <<'PY'
from pathlib import Path
import sys
path = Path(sys.argv[1])
text = path.read_text()
old = 'strcmp(shadow_mode, "0") == 0'
new = 'strcmp(shadow_mode, "1") == 0'
if text.count(old) != 1:
    raise SystemExit("shadow polarity fixture missing or ambiguous")
path.write_text(text.replace(old, new, 1))
PY
      ;;
    shadow-range-marker-comment-only)
      python3 - "$scratch/src/observability.c" <<'PY'
from pathlib import Path
import sys
path = Path(sys.argv[1])
text = path.read_text()
old = '        &g_rewrite_shadow,\n'
new = '        /*\n' + old + '        */\n'
if text.count(old) != 1:
    raise SystemExit("shadow range marker fixture missing or ambiguous")
path.write_text(text.replace(old, new, 1))
PY
      ;;
    shadow-line-marker-comment-only)
      python3 - "$scratch/src/observability.c" <<'PY'
from pathlib import Path
import sys
path = Path(sys.argv[1])
text = path.read_text()
old = '    obs_logf("observability", "event=rewrite_shadow_mode state=on");\n'
new = '    /*\n' + old + '    */\n'
if text.count(old) != 1:
    raise SystemExit("shadow exact-line marker fixture missing or ambiguous")
path.write_text(text.replace(old, new, 1))
PY
      ;;
    shadow-plex-commit-missing)
      python3 - "$scratch/src/plex_fts_rewrite.c" <<'PY'
from pathlib import Path
import re
import sys
path = Path(sys.argv[1])
text = path.read_text()
pattern = re.compile(r'    if \(obs_rewrite_shadow_enabled\(\)\) \{.*?\n    \}\n', re.DOTALL)
text, count = pattern.subn('', text, count=1)
if count != 1:
    raise SystemExit("Plex shadow branch fixture missing or ambiguous")
path.write_text(text)
PY
      ;;
    shadow-emby-slow-commit-missing)
      python3 - "$scratch/src/emby_fts_rewrite.c" <<'PY'
from pathlib import Path
import re
import sys
path = Path(sys.argv[1])
text = path.read_text()
pattern = re.compile(r'    if \(obs_rewrite_shadow_enabled\(\)\) \{.*?\n    \}\n', re.DOTALL)
text, count = pattern.subn('', text, count=1)
if count != 1:
    raise SystemExit("Emby slow shadow branch fixture missing or ambiguous")
path.write_text(text)
PY
      ;;
    shadow-plex-applied-before-branch)
      python3 - "$scratch/src/plex_fts_rewrite.c" <<'PY'
from pathlib import Path
import re
import sys
path = Path(sys.argv[1])
text = path.read_text()
call = re.search(r'    plex_log_rewrite_applied\(\n.*?\n    \);\n', text, re.DOTALL)
anchor = '    if (obs_rewrite_shadow_enabled()) {\n'
if call is None or text.count(anchor) != 1:
    raise SystemExit("Plex shadow ordering fixture missing or ambiguous")
text = text[:call.start()] + text[call.end():]
text = text.replace(anchor, call.group(0) + anchor, 1)
path.write_text(text)
PY
      ;;
    shadow-plex-mode-assertion-missing)
      python3 - "$scratch/tests/plex_fts_rewrite_smoke.c" <<'PY'
from pathlib import Path
import sys

path = Path(sys.argv[1])
text = path.read_text()
old = '"event=rewrite_shadowed target=plex mode=fts+tag_type"'
new = '"event=rewrite_shadowed target=plex mode=fts+tag-type-missing"'
if text.count(old) != 1:
    raise SystemExit("Plex per-mode shadow assertion fixture missing or ambiguous")
path.write_text(text.replace(old, new, 1))
PY
      ;;
    emby-readiness-definition-prefix-drift)
      python3 - "$scratch/src/emby_fts_rewrite.c" <<'PY'
from pathlib import Path
import sys

path = Path(sys.argv[1])
text = path.read_text()
old = '    "CREATE INDEX " EMBY_LATEST_MOVIES_INDEX_NAME \\\n'
new = '    "CREATE UNIQUE INDEX " EMBY_LATEST_MOVIES_INDEX_NAME \\\n'
if text.count(old) != 1:
    raise SystemExit("Emby movies readiness definition prefix fixture missing")
path.write_text(text.replace(old, new, 1))
PY
      ;;
    emby-readiness-production-ddl-drift)
      python3 - \
        "$scratch/scripts/optimize_media_servers.sh" \
        "$scratch/tests/check_pin_alignment.sh" <<'PY'
from pathlib import Path
import sys

old = "CREATE INDEX IF NOT EXISTS idx_dshadow_emby_latest_episodes_dcn_gk ON MediaItems ((DateCreated IS NULL), DateCreated DESC, coalesce(SeriesPresentationUniqueKey, PresentationUniqueKey), Id, UserDataKeyId) WHERE Type = 8;"
new = "CREATE INDEX IF NOT EXISTS idx_dshadow_emby_latest_episodes_dcn_gk ON MediaItems ((DateCreated IS NULL), DateCreated ASC, coalesce(SeriesPresentationUniqueKey, PresentationUniqueKey), Id, UserDataKeyId) WHERE Type = 8;"
for raw_path in sys.argv[1:]:
    path = Path(raw_path)
    text = path.read_text()
    if text.count(old) != 1:
        raise SystemExit(f"Emby Episodes production DDL fixture missing from {path}")
    path.write_text(text.replace(old, new, 1))
PY
      ;;
    emby-mixed-readiness-production-ddl-drift)
      python3 - \
        "$scratch/scripts/optimize_media_servers.sh" \
        "$scratch/tests/check_pin_alignment.sh" <<'PY'
from pathlib import Path
import sys

old = "CREATE INDEX IF NOT EXISTS idx_dshadow_emby_latest_mixed_gk_dc ON MediaItems (coalesce(SeriesPresentationUniqueKey, PresentationUniqueKey), DateCreated DESC, Id, UserDataKeyId) WHERE Type IN (8,5);"
new = "CREATE INDEX IF NOT EXISTS idx_dshadow_emby_latest_mixed_gk_dc ON MediaItems (coalesce(SeriesPresentationUniqueKey, PresentationUniqueKey), DateCreated ASC, Id, UserDataKeyId) WHERE Type IN (8,5);"
for raw_path in sys.argv[1:]:
    path = Path(raw_path)
    text = path.read_text()
    if text.count(old) != 1:
        raise SystemExit(f"Emby mixed production DDL fixture missing from {path}")
    path.write_text(text.replace(old, new, 1))
PY
      ;;
    source-id-pin-format)
      python3 - "$scratch/pins/versions.env" <<'PY'
from pathlib import Path
import re
import sys

path = Path(sys.argv[1])
text = path.read_text()
pattern = re.compile(r"^SQLITE_SOURCE_ID=([^\r\n]+)$", re.MULTILINE)
matches = pattern.findall(text)
if len(matches) != 1 or "%20" not in matches[0]:
    raise SystemExit("SQLITE_SOURCE_ID pin fixture missing or ambiguous")
mutated = matches[0].replace("%20", "+20", 1)
path.write_text(pattern.sub(f"SQLITE_SOURCE_ID={mutated}", text, count=1))
PY
      ;;
    maintenance-source-id-literal-drift)
      python3 - "$scratch/pins/versions.env" <<'PY'
from pathlib import Path
import re
import sys

path = Path(sys.argv[1])
text = path.read_text()
pattern = re.compile(r"^SQLITE_SOURCE_ID=([0-9]{4}-[0-9]{2}-[0-9]{2}%20[0-9]{2}:[0-9]{2}:[0-9]{2}%20[0-9a-f]{64})$", re.MULTILINE)
matches = pattern.findall(text)
if len(matches) != 1:
    raise SystemExit("maintenance source-id pin fixture missing or ambiguous")
source_id = matches[0]
mutated = source_id[:-1] + ("0" if source_id[-1] != "0" else "1")
path.write_text(pattern.sub(f"SQLITE_SOURCE_ID={mutated}", text, count=1))
PY
      ;;
    maintenance-versions-env-reintroduced)
      printf '%s\n' 'pin_file="${script_dir}/../pins/versions.env"' >> "$scratch/scripts/optimize_media_servers.sh"
      ;;
    source-id-build-assertion-missing)
      python3 - "$scratch/build/Build.sh" <<'PY'
from pathlib import Path
import sys

path = Path(sys.argv[1])
text = path.read_text()
old = '  rc = prepare(db, "SELECT sqlite_source_id()", -1, &stmt, NULL);'
new = '  rc = prepare(db, "SELECT sqlite_version()", -1, &stmt, NULL);'
if text.count(old) != 1:
    raise SystemExit("fresh-library source-id query fixture missing or ambiguous")
path.write_text(text.replace(old, new, 1))
PY
      ;;
    source-id-workflow-arg-missing)
      python3 - "$scratch/.github/workflows/sqlite-build.yml" <<'PY'
from pathlib import Path
import sys

path = Path(sys.argv[1])
text = path.read_text()
line = '            --build-arg SQLITE_SOURCE_ID="${SQLITE_SOURCE_ID}" \\\n'
if text.count(line) != 4:
    raise SystemExit("workflow SQLITE_SOURCE_ID build-arg fixtures missing")
path.write_text(text.replace(line, "", 1))
PY
      ;;
    curated-source-id-detector)
      printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
        detect plex plex-negative linux-arm64 plex_pms:source-id-patched - - \
        '/usr/lib/plexmediaserver/Plex Media Server' - - - \
        ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff \
        >> "$scratch/pins/runtime-baselines.tsv"
      ;;
    shadow-doc-wrong-polarity)
      sed 's/Literal `0` turns shadow mode on[.]/Literal `1` turns shadow mode on./' \
        "$scratch/docs/env-vars.md" >"$scratch/docs/env-vars.md.tmp"
      mv "$scratch/docs/env-vars.md.tmp" "$scratch/docs/env-vars.md"
      ;;
    shadow-no-bypass-missing)
      grep -Fv 'Runtime SHA mismatch has no bypass environment variable.' \
        "$scratch/docs/architecture.md" >"$scratch/docs/architecture.md.tmp"
      mv "$scratch/docs/architecture.md.tmp" "$scratch/docs/architecture.md"
      ;;
    baked-schema-stale-line-citation)
      printf '%s\n' 'Stale citation: tools/example.sh:123' >>"$scratch/docs/baked-pins-schema.md"
      ;;
    unversioned-exclusion-row)
      python3 - "$scratch/docs/plex-pool-patch-derivation.md" <<'PY'
from pathlib import Path
import sys

path = Path(sys.argv[1])
text = path.read_text()
old = "| `plex-1.43.2` |"
head, marker, exclusions = text.partition("## Exclusions")
if not marker or old not in exclusions:
    raise SystemExit("missing versioned exclusion row")
path.write_text(head + marker + exclusions.replace(old, "| `linux-arm64` |", 1))
PY
      ;;
    shadow-privacy-missing)
      grep -Fv '`SQLITE3_DISABLE_REWRITE_APPLIED_SQL=1` removes source and rewritten SQL from both applied and shadow records.' \
        "$scratch/docs/architecture/observability.md" >"$scratch/docs/architecture/observability.md.tmp"
      mv "$scratch/docs/architecture/observability.md.tmp" "$scratch/docs/architecture/observability.md"
      ;;
    staged-pins-path)
      printf '%s\n' '/opt/sqlite3-lsio-mod/pins' >>"$scratch/docs/architecture/lsio-mods.md"
      ;;
    schema-v3-closure)
      printf '%s\n' 'legacy_schema="meta|3|release_tag"' >>"$scratch/tools/lsio-mod/stage-lsio-mod.sh"
      ;;
    readme-runtime-contract-missing)
      grep -Fv 'schema v4 `baked-pins.txt` contract and validator rules' \
        "$scratch/README.md" >"$scratch/README.md.tmp"
      mv "$scratch/README.md.tmp" "$scratch/README.md"
      ;;
    readme-runtime-contract-comment-only)
      python3 - "$scratch/README.md" <<'PY'
from pathlib import Path
import sys
path = Path(sys.argv[1])
text = path.read_text()
old = (
    'For cold-start runtime support changes, see `docs/extending.md`. For the\n'
    'schema v4 `baked-pins.txt` contract and validator rules, see\n'
)
new = '<!--\n' + old + '-->\n'
if text.count(old) != 1:
    raise SystemExit("README runtime contract fixture missing or ambiguous")
path.write_text(text.replace(old, new, 1))
PY
      ;;
    architecture-build-contract-missing)
      grep -Fv 'Runtime support images live in `pins/runtime-support.tsv`.' \
        "$scratch/docs/architecture/build.md" >"$scratch/docs/architecture/build.md.tmp"
      mv "$scratch/docs/architecture/build.md.tmp" "$scratch/docs/architecture/build.md"
      ;;
    architecture-lsio-activation-missing)
      grep -Fv '`shadow_eligible` installs only when `SQLITE3_DISABLE_SHADOW_MODE` is literal' \
        "$scratch/docs/architecture/lsio-mods.md" >"$scratch/docs/architecture/lsio-mods.md.tmp"
      mv "$scratch/docs/architecture/lsio-mods.md.tmp" "$scratch/docs/architecture/lsio-mods.md"
      ;;
    architecture-observability-shadow-missing)
      grep -Fv 'Shadow mode emits `rewrite_shadowed` after a candidate matches and verifies but' \
        "$scratch/docs/architecture/observability.md" >"$scratch/docs/architecture/observability.md.tmp"
      mv "$scratch/docs/architecture/observability.md.tmp" "$scratch/docs/architecture/observability.md"
      ;;
    architecture-rewrite-commit-missing)
      grep -Fv 'The Plex path has one common commit point in' \
        "$scratch/docs/architecture/rewrite-engine.md" >"$scratch/docs/architecture/rewrite-engine.md.tmp"
      mv "$scratch/docs/architecture/rewrite-engine.md.tmp" "$scratch/docs/architecture/rewrite-engine.md"
      ;;
    architecture-smoke-window-missing)
      grep -Fv '`tools/ci/lib/support-window.sh` is the sole CI selector for active runtime' \
        "$scratch/docs/architecture/smoke-tests.md" >"$scratch/docs/architecture/smoke-tests.md.tmp"
      mv "$scratch/docs/architecture/smoke-tests.md.tmp" "$scratch/docs/architecture/smoke-tests.md"
      ;;
    extending-activation-guidance-missing)
      grep -Fv 'Use `shadow_eligible` only after every static detector, target, artifact,' \
        "$scratch/docs/extending.md" >"$scratch/docs/extending.md.tmp"
      mv "$scratch/docs/extending.md.tmp" "$scratch/docs/extending.md"
      ;;
    slow-query-shadow-procedure-missing)
      grep -Fv 'Require one `rewrite_shadow_mode state=on` announcement. Collect' \
        "$scratch/docs/runbooks/slow-query-investigation.md" >"$scratch/docs/runbooks/slow-query-investigation.md.tmp"
      mv "$scratch/docs/runbooks/slow-query-investigation.md.tmp" "$scratch/docs/runbooks/slow-query-investigation.md"
      ;;
    latest-three-step-missing-fixture)
      rm "$scratch/tests/fixtures/emby-fts-rewrite/latest-mixed-three-step-both-bound.sql"
      ;;
    latest-three-step-fixture-byte)
      python3 - "$scratch/tests/fixtures/emby-fts-rewrite/latest-episodes-three-step-literal.sql" <<'PY'
from pathlib import Path
import sys
path = Path(sys.argv[1])
text = path.read_text()
path.write_text(text.replace("WITH ids", "WITH bad_ids", 1))
PY
      ;;
    latest-fixture-byte-episodes-bound|latest-fixture-byte-movies-literal|latest-fixture-byte-movies-bound|latest-fixture-byte-mixed-literal|latest-fixture-byte-mixed-user-bound|latest-fixture-byte-mixed-limit-bound|latest-fixture-byte-mixed-both-bound)
      python3 - "$name" "$scratch/tests/fixtures/emby-fts-rewrite" <<'PY'
from pathlib import Path
import sys
name = sys.argv[1]
root = Path(sys.argv[2])
files = {
    "latest-fixture-byte-episodes-bound": "latest-episodes-three-step-bound.sql",
    "latest-fixture-byte-movies-literal": "latest-movies-three-step-literal.sql",
    "latest-fixture-byte-movies-bound": "latest-movies-three-step-bound.sql",
    "latest-fixture-byte-mixed-literal": "latest-mixed-three-step-literal.sql",
    "latest-fixture-byte-mixed-user-bound": "latest-mixed-three-step-user-bound.sql",
    "latest-fixture-byte-mixed-limit-bound": "latest-mixed-three-step-limit-bound.sql",
    "latest-fixture-byte-mixed-both-bound": "latest-mixed-three-step-both-bound.sql",
}
path = root / files[name]
text = path.read_text()
if "WITH" not in text:
    raise SystemExit(f"{name} fixture missing")
path.write_text(text.replace("WITH", "WITX", 1))
PY
      ;;
    latest-three-step-source-byte)
      python3 - "$scratch/src/emby_fts_rewrite.c" <<'PY'
from pathlib import Path
import sys
path = Path(sys.argv[1])
text = path.read_text()
old = 'static const char EMBY_MOVIES_LATEST_LITERAL_TPL_0[] = "WITH ids'
new = 'static const char EMBY_MOVIES_LATEST_LITERAL_TPL_0[] = "WITH bad_ids'
if text.count(old) != 1:
    raise SystemExit("movies literal template fixture missing")
path.write_text(text.replace(old, new, 1))
PY
      ;;
    latest-piece-reorder)
      python3 - "$scratch/src/emby_fts_rewrite.c" <<'PY'
from pathlib import Path
import sys
path = Path(sys.argv[1])
text = path.read_text()
one = '        pieces[0] = (emby_piece){EMBY_EPISODES_LATEST_LITERAL_TPL_0, &l1};\n'
two = '        pieces[1] = (emby_piece){EMBY_EPISODES_LATEST_LITERAL_TPL_1, &user_id};\n'
if text.count(one) != 1 or text.count(two) != 1:
    raise SystemExit("Episodes literal piece fixture missing")
text = text.replace(one, '__LATEST_PIECE__\n', 1).replace(two, one, 1)
path.write_text(text.replace('__LATEST_PIECE__\n', two, 1))
PY
      ;;
    latest-piece-duplicate|latest-piece-inserted|latest-piece-missing|latest-piece-trailing-override)
      python3 - "$name" "$scratch/src/emby_fts_rewrite.c" <<'PY'
from pathlib import Path
import sys
name = sys.argv[1]
path = Path(sys.argv[2])
text = path.read_text()
lines = {
    "duplicate": "        pieces[5] = (emby_piece){EMBY_EPISODES_LATEST_LITERAL_TPL_5, &user_id};\n",
    "insert_after": "        pieces[11] = (emby_piece){EMBY_EPISODES_LATEST_LITERAL_TPL_11, &limit_slot};\n",
    "missing": "        pieces[6] = (emby_piece){EMBY_EPISODES_LATEST_LITERAL_TPL_6, &limit_slot};\n",
}
for label, line in lines.items():
    if text.count(line) != 1:
        raise SystemExit(f"Episodes literal {label} fixture missing")
if name == "latest-piece-duplicate":
    old = lines["duplicate"]
    new = old + old
elif name == "latest-piece-inserted":
    old = lines["duplicate"]
    new = old + "        pieces[12] = (emby_piece){EMBY_EPISODES_LATEST_LITERAL_TPL_11, &limit_slot};\n"
elif name == "latest-piece-missing":
    old = lines["missing"]
    new = ""
else:
    old = lines["insert_after"]
    new = old + "        pieces[11] = (emby_piece){EMBY_EPISODES_LATEST_LITERAL_TPL_11, &user_id};\n"
path.write_text(text.replace(old, new, 1))
PY
      ;;
    latest-piece-member-override|latest-piece-cross-family-override)
      python3 - "$name" "$scratch/src/emby_fts_rewrite.c" <<'PY'
from pathlib import Path
import sys
name = sys.argv[1]
path = Path(sys.argv[2])
text = path.read_text()
anchor = "        pieces[11] = (emby_piece){EMBY_EPISODES_LATEST_LITERAL_TPL_11, &limit_slot};\n"
mutations = {
    "latest-piece-member-override": "        pieces[2].slot = &user_id;\n",
    "latest-piece-cross-family-override": "        pieces[2] = (emby_piece){EMBY_MOVIES_LATEST_LITERAL_TPL_2, &user_id};\n",
}
if text.count(anchor) != 1:
    raise SystemExit("Episodes literal trailing piece fixture missing")
path.write_text(text.replace(anchor, anchor + mutations[name], 1))
PY
      ;;
    latest-slot-swap)
      python3 - "$scratch/src/emby_fts_rewrite.c" <<'PY'
from pathlib import Path
import sys
path = Path(sys.argv[1])
text = path.read_text()
old = '        pieces[2] = (emby_piece){EMBY_MOVIES_LATEST_LITERAL_TPL_2, &limit_slot};\n'
new = '        pieces[2] = (emby_piece){EMBY_MOVIES_LATEST_LITERAL_TPL_2, &user_id};\n'
if text.count(old) != 1:
    raise SystemExit("movies literal slot fixture missing")
path.write_text(text.replace(old, new, 1))
PY
      ;;
    latest-mixed-carrier-swap)
      python3 - "$scratch/src/emby_fts_rewrite.c" <<'PY'
from pathlib import Path
import sys
path = Path(sys.argv[1])
text = path.read_text()
user = '        pieces[0] = (emby_piece){EMBY_MIXED_LATEST_BOTH_BOUND_TPL_0, &user_id};\n'
limit = '        pieces[1] = (emby_piece){EMBY_MIXED_LATEST_BOTH_BOUND_TPL_1, &limit_slot};\n'
if text.count(user) != 1 or text.count(limit) != 1:
    raise SystemExit("mixed both-bound carrier fixture missing")
text = text.replace(user, user.replace('&user_id', '&limit_slot'), 1)
path.write_text(text.replace(limit, limit.replace('&limit_slot', '&user_id'), 1))
PY
      ;;
    latest-mode-comment-only)
      python3 - "$scratch/src/emby_fts_rewrite.c" <<'PY'
from pathlib import Path
import sys
path = Path(sys.argv[1])
text = path.read_text()
start = text.index('static emby_match_result emby_match_episodes_latest(')
end = text.index('static emby_match_result emby_match_movies_latest(', start)
block = text[start:end]
old = 'OBS_MODE_EMBY_EPISODES_LATEST'
if block.count(old) < 1:
    raise SystemExit("Episodes mode token fixture missing")
block = block.replace(old, 'OBS_MODE_EMBY_MOVIES_LATEST /* OBS_MODE_EMBY_EPISODES_LATEST */', 1)
path.write_text(text[:start] + block + text[end:])
PY
      ;;
    latest-producer-total)
      printf '%s\n' 'static int latest_extra_mode = OBS_MODE_EMBY_EPISODES_LATEST;' >> "$scratch/src/emby_fts_rewrite.c"
      ;;
    latest-helper-arity)
      python3 - "$scratch/src/emby_fts_rewrite.c" <<'PY'
from pathlib import Path
import sys
path = Path(sys.argv[1])
text = path.read_text()
old = 'static int emby_projection_column_count(\n    const char *sql,\n    const emby_span *projection,\n    int *out_count\n) {'
new = 'static int emby_projection_column_count(\n    const char *sql,\n    const emby_span *projection,\n    int *out_count,\n    int unused\n) {'
if text.count(old) != 1:
    raise SystemExit("projection helper declaration fixture missing")
path.write_text(text.replace(old, new, 1))
PY
      ;;
    latest-bound-guard|latest-bound-cap|latest-bound-vendor-arm|latest-bound-bind|latest-index-pin)
      python3 - "$name" "$scratch/src/emby_fts_rewrite.c" \
        "$scratch/tests/fixtures/emby-fts-rewrite/latest-episodes-three-step-bound.sql" <<'PY'
from pathlib import Path
import sys
name = sys.argv[1]
source = Path(sys.argv[2])
fixture = Path(sys.argv[3])
source_text = source.read_text()
fixture_text = fixture.read_text()
mutations = {
    "latest-bound-guard": ("BETWEEN 1 AND 32", "BETWEEN 1 AND 32", "BETWEEN 1 AND 31"),
    "latest-bound-cap": ("THEN 32 ELSE 0 END)SELECT", "THEN 32 ELSE 0 END)SELECT", "THEN 31 ELSE 0 END)SELECT"),
    "latest-bound-vendor-arm": ("UNION ALL", "UNION ALL", "UNION"),
    "latest-bound-bind": ('FROM(VALUES(";', "FROM(VALUES(?))", "__BIND__"),
    "latest-index-pin": (
        "idx_dshadow_emby_latest_episodes_dcn_gk",
        "idx_dshadow_emby_latest_episodes_dcn_gk",
        "idx_dshadow_emby_latest_episodes_dcn_bad",
    ),
}
source_old, fixture_old, new = mutations[name]
if source_old not in source_text or fixture_old not in fixture_text:
    raise SystemExit(f"{name} fixture missing")
if name == "latest-bound-bind":
    source_new = 'FROM(VALUES(?";'
    fixture_new = "FROM(VALUES(??))"
elif name == "latest-index-pin":
    split = source_text.index("static const char EMBY_EPISODES_LATEST_BOUND_TPL_0")
    head, tail = source_text[:split], source_text[split:]
    if source_old not in tail:
        raise SystemExit("Episodes bound index template fixture missing")
    source.write_text(head + tail.replace(source_old, new, 1))
    fixture.write_text(fixture_text.replace(fixture_old, new, 1))
    raise SystemExit(0)
else:
    source_new = fixture_new = new
source.write_text(source_text.replace(source_old, source_new, 1))
fixture.write_text(fixture_text.replace(fixture_old, fixture_new, 1))
PY
      ;;
    latest-runbook-drift)
      python3 - "$scratch/docs/runbooks/query-measure/families/emby-dashboard.sh" <<'PY'
from pathlib import Path
import sys
path = Path(sys.argv[1])
text = path.read_text()
old = '      print $0 ";"\n'
new = '      print "SELECT 0;"\n'
if text.count(old) != 1:
    raise SystemExit("dashboard renderer fixture missing")
path.write_text(text.replace(old, new, 1))
PY
      ;;
    *)
      fail "unsupported failure case: $name"
      ;;
  esac

  set +e
  output="$(cd "$scratch" && bash tests/check_pin_alignment.sh 2>&1)"
  status=$?
  set -e

  if [ "$status" -eq 0 ]; then
    printf '%s\n' "$output" >&2
    fail "$name: check_pin_alignment.sh accepted invalid fixture"
  fi

  if ! printf '%s\n' "$output" | grep -Fq "$expected_text"; then
    printf '%s\n' "$output" >&2
    fail "$name: missing expected failure text: $expected_text"
  fi
}

assert_rejected pins-source pins/versions.env
assert_rejected scripts-source scripts/reintroduced-pin.sh
assert_rejected retired-scalar-under-base-context docker-build-base/reintroduced-pin.sh
assert_fails_with source-id-pin-format 'pins/versions.env SQLITE_SOURCE_ID must be an 84-byte SQLite source id with spaces encoded as %20'
assert_fails_with maintenance-source-id-literal-drift 'scripts/optimize_media_servers.sh missing exact line:     local expected_source_id="'
assert_fails_with maintenance-versions-env-reintroduced 'scripts/optimize_media_servers.sh contains rejected pattern: versions[.]env'
assert_fails_with source-id-build-assertion-missing 'build/Build.sh missing exact line:   rc = prepare(db, "SELECT sqlite_source_id()", -1, &stmt, NULL);'
assert_fails_with source-id-workflow-arg-missing 'Build sqlite library SQLITE_SOURCE_ID build arg exact-line count drift: observed=0 expected=1'
assert_fails_with curated-source-id-detector 'pins/runtime-baselines.tsv contains rejected pattern:'
assert_fails_with missing-base-ref-script-input CMAKE_SHA256_AARCH64
assert_fails_with inline-generic-base BASE_IMAGE
assert_fails_with library-copy-before-dependencies 'library dependency layers before all project COPY lines invalid'
assert_fails_with flagged-library-copy-before-dependencies 'library dependency layers before all project COPY lines invalid'
assert_fails_with gha-cache-backend 'contains rejected pattern: type=gha'
assert_fails_with pr-cache-writer "missing exact line:   CACHE_EXPORT_ENABLED: \${{ (github.event_name == 'push' && github.ref == 'refs/heads/main' && github.repository == 'darthshadow/sqlite3-builds') || (github.event_name == 'pull_request' && github.event.pull_request.head.repo.full_name == github.repository) }}"
assert_fails_with pr-baseline-cache-writer 'contains rejected exact line:   CACHE_EVENT_NAME: baseline'
assert_fails_with concurrency-pr-source-repo-collision \
  "missing exact line:   group: \${{ github.workflow }}-\${{ github.event_name == 'pull_request' && format('pr-{0}', github.event.pull_request.number) || github.ref || github.run_id }}"
assert_fails_with moved-cli-event-cache-import-to-generic \
  'CLI event cache import exact-line count drift: observed=0 expected=1'
assert_fails_with moved-plex-cache-export-to-generic \
  'generic event-only cache export exact-line count drift: observed=2 expected=1'
assert_fails_with missing-generic-event-cache-import 'event cache import count drift: observed=2 expected=3'
assert_fails_with missing-plex-cache-export 'event cache export count drift: observed=2 expected=3'
assert_fails_with cache-export-not-best-effort 'best-effort cache export count drift: observed=2 expected=3'
assert_fails_with concurrency-tag-cancel-enabled \
  "missing exact line:   cancel-in-progress: \${{ !startsWith(github.ref, 'refs/tags/') }}"
assert_fails_with cache-export-ungated 'Plex cache event gate exact-line count drift: observed=0 expected=1'
assert_fails_with rewrite-catalogue-missing-guid \
  'src/rewrite_modes.h missing exact line:     X(PLEX_GUID_LIKE'
assert_fails_with rewrite-catalogue-browse-eligible \
  'src/rewrite_modes.h missing exact line:     X(EMBY_BROWSE'
assert_fails_with rewrite-resume-wrong-valid-token \
  'Emby resume producer manifest invalid'
assert_fails_with rewrite-guid-raw-producer \
  'Plex prepare producer manifest OBS_MODE_PLEX_GUID_LIKE invalid'
assert_fails_with rewrite-raw-wire-slow-query \
  'src/slow_query_tracker.c contains rejected pattern:'
assert_fails_with rewrite-docker-copy-missing \
  'library dependency layers before all project COPY lines invalid'
assert_fails_with rewrite-docker-count-restored-18 \
  'library dependency layers before all project COPY lines invalid'
assert_fails_with rewrite-runbook-row-drift \
  'docs/runbooks/query-measure/families/emby-search.sh missing exact line:'
assert_fails_with rewrite-abi-observability-header-missing \
  'tests/abi_obsolete_config_ops_test.sh missing exact line:   cp "${repo_root}/src/observability.h"'
assert_fails_with rewrite-abi-mode-header-missing \
  'tests/abi_obsolete_config_ops_test.sh missing exact line:   cp "${repo_root}/src/rewrite_modes.h"'
assert_fails_with stmt-sampling-source-literal 'STMT trace sampling literal-1 override missing'
assert_fails_with stmt-sampling-doc-literal 'docs/env-vars.md missing exact line'
assert_fails_with stmt-sampling-claude-literal 'CLAUDE STMT sampling knob missing from CLAUDE.md'
assert_fails_with compat-nine-column 'malformed compat group row'
assert_fails_with support-seven-column 'malformed runtime support row'
assert_fails_with active-plex-source-id-malformed 'active Plex runtime support row needs an 84-byte bundled SQLite source id'
assert_fails_with emby-source-id-present 'Emby runtime support row must use - bundled SQLite source id'
assert_fails_with shadow-mode-wrong-polarity 'shadow mode literal-0 semantics'
assert_fails_with shadow-range-marker-comment-only 'shadow mode literal-0 semantics'
assert_fails_with shadow-line-marker-comment-only 'src/observability.c missing exact line'
assert_fails_with shadow-plex-commit-missing 'Plex shadow commit-point count'
assert_fails_with shadow-emby-slow-commit-missing 'Emby shadow commit-point count'
assert_fails_with shadow-plex-applied-before-branch 'Plex shadow branch ordering'
assert_fails_with shadow-plex-mode-assertion-missing \
  'Plex shadow record assertion missing: mode=fts+tag_type'
assert_fails_with shadow-doc-wrong-polarity 'docs/env-vars.md shadow mode literal-0 polarity missing'
assert_fails_with shadow-no-bypass-missing 'runtime SHA no-bypass sentence missing'
assert_fails_with baked-schema-stale-line-citation 'docs/baked-pins-schema.md contains rejected pattern: [.](sh|tsv):[0-9]'
assert_fails_with unversioned-exclusion-row 'docs/plex-pool-patch-derivation.md contains rejected pattern:'
assert_fails_with shadow-privacy-missing 'shadow event privacy contract missing'
assert_fails_with staged-pins-path 'docs/architecture/lsio-mods.md contains rejected pattern: /opt/sqlite3-lsio-mod/pins'
assert_fails_with schema-v3-closure 'stale schema-v3 runtime contract'
assert_fails_with readme-runtime-contract-missing 'README.md missing exact line:'
assert_fails_with readme-runtime-contract-comment-only 'README.md missing exact line:'
assert_fails_with architecture-build-contract-missing 'docs/architecture/build.md missing exact line:'
assert_fails_with architecture-lsio-activation-missing 'docs/architecture/lsio-mods.md missing exact line:'
assert_fails_with architecture-observability-shadow-missing 'docs/architecture/observability.md missing exact line:'
assert_fails_with architecture-rewrite-commit-missing 'docs/architecture/rewrite-engine.md missing exact line:'
assert_fails_with architecture-smoke-window-missing 'docs/architecture/smoke-tests.md missing exact line:'
assert_fails_with extending-activation-guidance-missing 'docs/extending.md missing exact line:'
assert_fails_with slow-query-shadow-procedure-missing 'docs/runbooks/slow-query-investigation.md missing exact line:'
assert_fails_with emby-readiness-definition-prefix-drift \
  'Emby readiness index definition drift: idx_dshadow_emby_latest_movies_dcn_puk'
assert_fails_with emby-readiness-production-ddl-drift \
  'Emby readiness index definition drift: idx_dshadow_emby_latest_episodes_dcn_gk'
assert_fails_with emby-mixed-readiness-production-ddl-drift \
  'Emby readiness index definition drift: idx_dshadow_emby_latest_mixed_gk_dc'
assert_fails_with latest-three-step-missing-fixture \
  'Emby Latest tracked fixture missing: tests/fixtures/emby-fts-rewrite/latest-mixed-three-step-both-bound.sql'
assert_fails_with latest-three-step-fixture-byte \
  'Episodes Latest literal assembled candidate diverged from tracked fixture'
assert_fails_with latest-fixture-byte-episodes-bound \
  'Episodes Latest bound assembled candidate diverged from tracked fixture'
assert_fails_with latest-fixture-byte-movies-literal \
  'movies Latest literal fixture payload SHA-256 drift:'
assert_fails_with latest-fixture-byte-movies-bound \
  'movies Latest bound assembled candidate diverged from tracked fixture'
assert_fails_with latest-fixture-byte-mixed-literal \
  'mixed Latest literal assembled candidate diverged from tracked fixture'
assert_fails_with latest-fixture-byte-mixed-user-bound \
  'mixed Latest user-bound assembled candidate diverged from tracked fixture'
assert_fails_with latest-fixture-byte-mixed-limit-bound \
  'mixed Latest limit-bound assembled candidate diverged from tracked fixture'
assert_fails_with latest-fixture-byte-mixed-both-bound \
  'mixed Latest both-bound assembled candidate diverged from tracked fixture'
assert_fails_with latest-three-step-source-byte \
  'movies Latest literal assembled candidate diverged from tracked fixture'
assert_fails_with latest-piece-reorder \
  'Emby Episodes Latest literal piece order active piece order invalid'
assert_fails_with latest-piece-duplicate \
  'Emby Episodes Latest literal piece order active piece order invalid'
assert_fails_with latest-piece-inserted \
  'Emby Episodes Latest literal piece order active piece order invalid'
assert_fails_with latest-piece-missing \
  'Emby Episodes Latest literal piece order active piece order invalid'
assert_fails_with latest-piece-trailing-override \
  'Emby Episodes Latest literal piece order active piece order invalid'
assert_fails_with latest-piece-member-override \
  'Emby Episodes Latest literal piece order active piece order invalid'
assert_fails_with latest-piece-cross-family-override \
  'Emby Episodes Latest literal piece order active piece order invalid'
assert_fails_with latest-slot-swap \
  'Emby movies Latest literal piece order active piece order invalid'
assert_fails_with latest-mixed-carrier-swap \
  'Emby mixed Latest both-bound piece order active piece order invalid'
assert_fails_with latest-mode-comment-only \
  'Emby Episodes Latest producer manifest active-token gate invalid'
assert_fails_with latest-producer-total \
  'Emby producer token total drift: observed=87 expected=86'
assert_fails_with latest-helper-arity \
  'Emby Latest helper emby_projection_column_count active declaration arity drifted'
assert_fails_with latest-bound-guard \
  'ep_bound range count drift: token=BETWEEN 1 AND 32 observed=0 expected=1'
assert_fails_with latest-bound-cap \
  'ep_bound ranked cap count drift: token=THEN 32 ELSE 0 END)SELECT observed=0 expected=1'
assert_fails_with latest-bound-vendor-arm \
  'ep_bound vendor arm count drift: token=UNION ALL observed=0 expected=1'
assert_fails_with latest-bound-bind \
  'ep_bound bind count drift: token=? observed=2 expected=1'
assert_fails_with latest-index-pin \
  'ep_bound date index count drift: token=idx_dshadow_emby_latest_episodes_dcn_gk observed=0 expected=1'
assert_fails_with latest-runbook-drift \
  'Emby episodes-latest runbook SQL diverged from tracked literal fixture'

printf 'negative pin-alignment checks passed\n'
