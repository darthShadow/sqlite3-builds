#!/bin/sh
set -eu

target="${1}"
case "${target}" in
  --target=*) target="${target#--target=}" ;;
esac

src="${2}"
compressor="${3:-}"
arch="${src##*/}"
workdir="${arch%.*}"
sqlite_amalg_sha3="${SQLITE_AMALG_SHA3_256}"
sqlite_src_sha3="${SQLITE_SRC_SHA3_256:-}"
SQLITE_SOURCE_ID="${SQLITE_SOURCE_ID:-}"
LIBRARY_VARIANT="${LIBRARY_VARIANT:-generic}"
MARCH="${MARCH:-x86-64-v3}"
MIMALLOC_VERSION="${MIMALLOC_VERSION:-3.5.1}"
MIMALLOC_URL="${MIMALLOC_URL:-https://github.com/microsoft/mimalloc/archive/refs/tags/v3.5.1.tar.gz}"
MIMALLOC_SHA512="${MIMALLOC_SHA512:-3344d4e8854136ce575105117139e2ef7f4da938392784865a933af35ddc4738167076910eb3acf1fce35b213ff0912ae986cfe40f0ba72880af6f22be00e5fe}"
mimalloc_link_inputs=""

if [ "${LIBRARY_VARIANT}" = "plex" ] && [ -z "${SQLITE_SRC_URL:-}" ]; then
  echo 'plex variant requires SQLITE_SRC_URL'; exit 1
fi

case "${target}" in
  cli)
    target_cflags="-DHAVE_READLINE=1 -DSQLITE_HAVE_ZLIB -DSQLITE_ENABLE_BYTECODE_VTAB -DSQLITE_ENABLE_DBSTAT_VTAB -DSQLITE_ENABLE_EXPLAIN_COMMENTS -DSQLITE_ENABLE_STMTVTAB -DSQLITE_OMIT_AUTOINIT -DSQLITE_DEFAULT_PCACHE_INITSZ=128 -DSQLITE_DEFAULT_MEMSTATUS=1"
    sources="shell.c sqlite3.c"
    target_ldflags="-static -lm -lz -ldl -lreadline -lncursesw -pthread"
    output="dist/sqlite3"
    ;;
  library)
    target_cflags="-DSQLITE_ENABLE_NORMALIZE -DSQLITE_DISABLE_PAGECACHE_OVERFLOW_STATS -DSQLITE_ENABLE_UNLOCK_NOTIFY -DSQLITE_DEFAULT_PCACHE_INITSZ=256 -DSQLITE_DEFAULT_MEMSTATUS=0"
    sources="sqlite3.c /app/auto_extension.c /app/runtime_optimize.c /app/observability.c /app/slow_query_tracker.c /app/fts_lex.c /app/plex_fts_rewrite.c /app/emby_fts_rewrite.c"
    target_ldflags="-fPIC -shared -Wl,-z,defs -Wl,--version-script=/app/build/libsqlite3-version-script.ld -lm -ldl -pthread"
    output="dist/libsqlite3.so"
    MIMALLOC_OBJ="${MIMALLOC_OBJ:-/opt/mimalloc/lib/mimalloc.o}"
    MIMALLOC_LIB="${MIMALLOC_LIB:-/opt/mimalloc/lib/libmimalloc.a}"
    mimalloc_link_inputs="${MIMALLOC_OBJ} ${MIMALLOC_LIB}"
    case "${LIBRARY_VARIANT}" in
      generic)
        ;;
      plex)
        target_cflags="${target_cflags} -DSQLITE_ENABLE_ICU -DU_HAVE_LIB_SUFFIX=1 -DU_LIB_SUFFIX_C_NAME=_plex -I${PLEX_ICU_INCLUDE}"
        target_ldflags="${target_ldflags} -L${PLEX_ICU_LIB}"
        target_ldflags="${target_ldflags} -Wl,--push-state,--no-as-needed -licuucplex -licui18nplex -licudataplex -Wl,--pop-state"
        SQLITE_SRC_DIR="/app/$(basename "${SQLITE_SRC_URL%.zip}")"
        sources="${sources} ${SQLITE_SRC_DIR}/ext/icu/icu.c"
        ;;
      *)
        printf "Unknown LIBRARY_VARIANT: %s\n" "${LIBRARY_VARIANT}"
        exit 1
        ;;
    esac
    ;;
  *)
    printf "Unknown target: %s\n" "${target}"
    exit 1
    ;;
esac

if [ ! -f "${arch}" ]; then
  if ! wget -O "${arch}.tmp" "${src}"; then
    echo "===== FAILED ....... ==========================================================="
    printf "Can not download: %s\n\n" "${src}"
    exit 1
  fi

  # WHY: SHA3 verification stays inline at each fetch site so each archive pin
  # stays next to the download it protects.
  if command -v sha3sum >/dev/null 2>&1; then
    if ! printf "%s  %s\n" "${sqlite_amalg_sha3}" "${arch}.tmp" | sha3sum -a 256 -c -; then
      echo "================================ FAILED source verification ===================="
      exit 1
    fi
  else
    actual_sha3="$(openssl dgst -sha3-256 "${arch}.tmp" | awk '{print $2}')"
    if [ "${actual_sha3}" != "${sqlite_amalg_sha3}" ]; then
      echo "================================ FAILED source verification ===================="
      exit 1
    fi
  fi

  mv "${arch}.tmp" "${arch}"
fi

if [ ! -f "${workdir}/sqlite3.c" ]; then
  unzip "${arch}"
fi

if [ "${LIBRARY_VARIANT}" = "plex" ]; then
  cd /app
  src_basename="$(basename "${SQLITE_SRC_URL}")"
  wget -q -O "${src_basename}" "${SQLITE_SRC_URL}"
  if command -v sha3sum >/dev/null 2>&1; then
    if ! printf "%s  %s\n" "${sqlite_src_sha3}" "${src_basename}" | sha3sum -a 256 -c -; then
      echo "================================ FAILED source verification ===================="
      exit 1
    fi
  else
    actual_sha3="$(openssl dgst -sha3-256 "${src_basename}" | awk '{print $2}')"
    if [ "${actual_sha3}" != "${sqlite_src_sha3}" ]; then
      echo "================================ FAILED source verification ===================="
      exit 1
    fi
  fi
  unzip -q "${src_basename}"
  cd "${workdir}"
else
  cd "${workdir}"
fi
mkdir -p dist

if [ "${target}" = "library" ]; then
  if [ -z "${MIMALLOC_VERSION}" ] || [ -z "${MIMALLOC_URL}" ] || [ -z "${MIMALLOC_SHA512}" ]; then
    printf "FATAL: MIMALLOC_VERSION, MIMALLOC_URL, and MIMALLOC_SHA512 are required for library builds\n" >&2
    exit 1
  fi
  if [ ! -f /opt/mimalloc/SHA512 ]; then
    printf "FATAL: mimalloc SHA512 sentinel not found at /opt/mimalloc/SHA512; ensure the Dockerfile mimalloc stage ran\n" >&2
    exit 1
  fi
  if [ "$(cat /opt/mimalloc/SHA512)" != "${MIMALLOC_SHA512}" ]; then
    printf "FATAL: mimalloc SHA512 sentinel drift at /opt/mimalloc/SHA512; ensure the Dockerfile mimalloc stage used the current MIMALLOC_SHA512\n" >&2
    exit 1
  fi
  if [ ! -f "${MIMALLOC_OBJ}" ]; then
    printf "FATAL: mimalloc object not found at %s; ensure the Dockerfile mimalloc stage ran\n" "${MIMALLOC_OBJ}" >&2
    exit 1
  fi
  if [ ! -f "${MIMALLOC_LIB}" ]; then
    printf "FATAL: mimalloc static library not found at %s; ensure the Dockerfile mimalloc stage ran\n" "${MIMALLOC_LIB}" >&2
    exit 1
  fi

  version_script=/app/build/libsqlite3-version-script.ld

  # WHY: the version script is an allowlist, so an SQLITE_API symbol that a
  # SQLite bump adds to sqlite3.h stays hidden unless the script lists it, and
  # the link still succeeds. Fail here, before patching and compiling, when the
  # pinned header declares one the script's global section does not export. One
  # direction only: a stale export left after an upstream removal passes.
  # POSIX awk with no bracket classes, interval expressions or /dev/stderr,
  # because the gate also runs under busybox awk in the Plex image and under
  # the generic base image's awk.
  if [ ! -r sqlite3.h ] || [ ! -r "${version_script}" ]; then
    printf "FATAL: export gate needs readable sqlite3.h and %s\n" "${version_script}" >&2
    exit 1
  fi
  if ! awk '
    function say(msg) { print msg | "cat 1>&2" }
    function fail(msg) { say(msg); bad = 1 }
    FILENAME == ARGV[1] {
      line = $0
      sub(/^[ \t]+/, "", line)
      sub(/[ \t]+$/, "", line)
      if (line == "" || line == "{" || line == "};" || line == "*;") next
      if (line == "global:") { in_global = 1; next }
      if (line == "local:" || line == "local: *;") { in_global = 0; next }
      if (line ~ /^\/\*.*\*\/$/) next
      if (line ~ /^[A-Za-z_][A-Za-z0-9_]*;$/) {
        if (in_global) { sub(/;$/, "", line); exported[line] = 1 }
        next
      }
      fail("FATAL: unrecognized line in " ARGV[1] " line " FNR)
      next
    }
    /^SQLITE_API/ {
      api++
      if (index($0, "SQLITE_EXTERN") > 0) {
        name = $0
        if (!sub(/[ \t]*;[ \t]*$/, "", name)) name = ""
        sub(/\[\]$/, "", name)
        if (name == "" || !match(name, /[A-Za-z_][A-Za-z0-9_]*$/)) {
          fail("FATAL: unparseable SQLITE_API declaration in sqlite3.h line " FNR)
          next
        }
        name = substr(name, RSTART, RLENGTH)
      } else if (match($0, /sqlite3[a-z0-9_]*[ \t]*\(/)) {
        name = substr($0, RSTART, RLENGTH)
        sub(/[ \t]*\($/, "", name)
      } else {
        fail("FATAL: unparseable SQLITE_API declaration in sqlite3.h line " FNR)
        next
      }
      if (!(name in exported)) fail("FATAL: sqlite3.h SQLITE_API symbol not exported by " ARGV[1] ": " name)
    }
    END {
      if (api == 0) fail("FATAL: no SQLITE_API declarations found in sqlite3.h")
      if (bad) exit 1
      say("export gate: all " api " SQLITE_API declarations in sqlite3.h are exported")
    }
  ' "${version_script}" sqlite3.h; then
    exit 1
  fi

  cp sqlite3.c sqlite3-pristine.c
  patch --fuzz=0 -p1 < /app/build/sqlite-amalgamation.patch
  for runtime_hook_wrapper in sqlite3_step sqlite3_reset sqlite3_finalize; do
    if ! awk -v wrapper="${runtime_hook_wrapper}" '
      BEGIN { in_fn = 0; depth = 0; found = 0 }
      $0 ~ "^SQLITE_API int " wrapper "\\(sqlite3_stmt \\*pStmt\\)\\{" { in_fn = 1 }
      in_fn {
        line = $0
        opens = gsub(/\{/, "{", line)
        line = $0
        closes = gsub(/\}/, "}", line)
        depth += opens - closes
        if ($0 ~ /auto_extension_optimize_after_stmt/) found = 1
        if (depth == 0 && $0 ~ /\}/) exit found ? 0 : 1
      }
      END { if (!in_fn || depth != 0) exit 1 }
    ' sqlite3.c; then
      printf "FATAL: auto_extension_optimize_after_stmt missing from patched %s wrapper\n" "${runtime_hook_wrapper}" >&2
      exit 1
    fi
  done
fi

printf "\n\n===== Compiling... Please wait... ==============================================\n\n"

# SQLITE_DEFAULT_MMAP_SIZE=34359738368 is 32 GiB; aggressive for low-memory hosts (raises VSZ).
# SQLITE_ENABLE_UPDATE_DELETE_LIMIT is inactive on amalgamation builds (requires Lemon parser regen).
# SQLITE_MAX_EXPR_DEPTH=0 disables runtime depth checks; relies on MAX_LENGTH/MAX_SQL_LENGTH for DoS protection.
# SQLITE_THREADSAFE=2 is Multi-thread (no per-connection mutex); PMS and Emby call sqlite3_config(SQLITE_CONFIG_MULTITHREAD) at startup, Emby calls it twice per startup and also passes SQLITE_OPEN_NOMUTEX -- neither shares sqlite3* handles across threads.
# Build flag groups are space-delimited argument vectors.
# shellcheck disable=SC2086
if ! ${CC:-gcc} \
  -O3 \
  -march="${MARCH}" \
  -mtune=generic \
  -flto \
  -fno-semantic-interposition \
  -I. \
  -DHAVE_FDATASYNC=1 \
  -DHAVE_MALLOC_USABLE_SIZE=1 \
  -DHAVE_POSIX_FALLOCATE=1 \
  -DHAVE_STRCHRNUL=1 \
  -DHAVE_USLEEP=1 \
  -DSQLITE_CORE \
  -DSQLITE_ALLOW_COVERING_INDEX_SCAN=1 \
  -DSQLITE_DEFAULT_AUTOVACUUM=0 \
  -DSQLITE_DEFAULT_CACHE_SIZE=-1048576 \
  -DSQLITE_DEFAULT_FOREIGN_KEYS=1 \
  -DSQLITE_DEFAULT_LOOKASIDE=2048,512 \
  -DSQLITE_DEFAULT_PAGE_SIZE=16384 \
  -DSQLITE_DEFAULT_MMAP_SIZE=34359738368 \
  -DSQLITE_DEFAULT_SYNCHRONOUS=2 \
  -DSQLITE_DEFAULT_WAL_SYNCHRONOUS=1 \
  -DSQLITE_DEFAULT_WAL_AUTOCHECKPOINT=16000 \
  -DSQLITE_DEFAULT_WORKER_THREADS=8 \
  -DSQLITE_DEFAULT_JOURNAL_SIZE_LIMIT=67108864 \
  -DSQLITE_DIRECT_OVERFLOW_READ \
  -DSQLITE_DISABLE_DIRSYNC \
  -DSQLITE_DQS=1 \
  -DSQLITE_ENABLE_CARRAY \
  -DSQLITE_ENABLE_COLUMN_METADATA \
  -DSQLITE_ENABLE_FTS3 \
  -DSQLITE_ENABLE_FTS3_PARENTHESIS \
  -DSQLITE_ENABLE_FTS3_TOKENIZER \
  -DSQLITE_ENABLE_FTS5 \
  -DSQLITE_ENABLE_LOAD_EXTENSION \
  -DSQLITE_ENABLE_MATH_FUNCTIONS \
  -DSQLITE_ENABLE_NULL_TRIM \
  -DSQLITE_ENABLE_PERCENTILE \
  -DSQLITE_ENABLE_PREUPDATE_HOOK \
  -DSQLITE_ENABLE_RTREE \
  -DSQLITE_ENABLE_SESSION \
  -DSQLITE_ENABLE_SETLK_TIMEOUT \
  -DSQLITE_ENABLE_SORTER_REFERENCES \
  -DSQLITE_ENABLE_STAT4 \
  -DSQLITE_ENABLE_UPDATE_DELETE_LIMIT \
  -DSQLITE_HAVE_ISNAN \
  -DSQLITE_LIKE_DOESNT_MATCH_BLOBS \
  -DSQLITE_MAX_ATTACHED=125 \
  -DSQLITE_MAX_COLUMN=32767 \
  -DSQLITE_MAX_DEFAULT_PAGE_SIZE=32768 \
  -DSQLITE_MAX_EXPR_DEPTH=0 \
  -DSQLITE_MAX_LENGTH=2147483647 \
  -DSQLITE_MAX_MMAP_SIZE=1099511627776 \
  -DSQLITE_MAX_PAGE_COUNT=4294967294 \
  -DSQLITE_MAX_PAGE_SIZE=65536 \
  -DSQLITE_MAX_SCHEMA_RETRY=25 \
  -DSQLITE_MAX_SQL_LENGTH=1073741824 \
  -DSQLITE_MAX_VARIABLE_NUMBER=250000 \
  -DSQLITE_MAX_WORKER_THREADS=8 \
  -DSQLITE_OMIT_SHARED_CACHE \
  -DSQLITE_DEFAULT_SORTERREF_SIZE=512 \
  -DSQLITE_SORTER_PMASZ=8192 \
  -DSQLITE_STAT4_SAMPLES=64 \
  -DSQLITE_STMTJRNL_SPILL=-1 \
  -DSQLITE_TEMP_STORE=3 \
  -DSQLITE_THREADSAFE=2 \
  -DSQLITE_USE_ALLOCA \
  -DSQLITE_USE_URI=1 \
  ${target_cflags} \
  ${mimalloc_link_inputs} \
  ${sources} \
  ${target_ldflags} \
  -o "${output}"; then
  echo "================================ FAILED to compile ============================="
  exit 1
fi

if [ "${target}" = "library" ]; then
  if ! printf '%s\n' "${SQLITE_SOURCE_ID}" | \
    grep -Eq '^[0-9]{4}-[0-9]{2}-[0-9]{2}%20[0-9]{2}:[0-9]{2}:[0-9]{2}%20[0-9a-f]{64}$'; then
    printf 'FATAL: SQLITE_SOURCE_ID must be the canonical URL-encoded source-id pin\n' >&2
    exit 1
  fi
  expected_source_id="$(printf '%s\n' "${SQLITE_SOURCE_ID}" | sed 's/%20/ /g')"

  if ! ${CC:-gcc} -O0 -I. -x c - -o /tmp/sqlite-source-id-check -ldl <<'EOF_SOURCE_ID_CHECK'
#include <dlfcn.h>
#include <sqlite3.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define LOAD_SYMBOL(target, name)                                              \
  do {                                                                         \
    *(void **)(&(target)) = dlsym(handle, (name));                              \
    if (!(target)) {                                                           \
      fprintf(stderr, "FATAL: missing %s in freshly built library: %s\n",      \
              (name), dlerror());                                               \
      dlclose(handle);                                                         \
      return 1;                                                                \
    }                                                                          \
  } while (0)

int main(int argc, char **argv) {
  void *handle;
  sqlite3 *db = NULL;
  sqlite3_stmt *stmt = NULL;
  int (*open_db)(const char *, sqlite3 **);
  int (*prepare)(sqlite3 *, const char *, int, sqlite3_stmt **, const char **);
  int (*step)(sqlite3_stmt *);
  const unsigned char *(*column_text)(sqlite3_stmt *, int);
  int (*finalize)(sqlite3_stmt *);
  int (*close_db)(sqlite3 *);
  const char *(*errmsg)(sqlite3 *);
  const char *actual_source_id;
  const char *expected_source_id;
  int rc;

  if (argc != 3) {
    fprintf(stderr, "usage: %s LIB EXPECTED_SOURCE_ID\n", argv[0]);
    return 2;
  }
  expected_source_id = argv[2];
  handle = dlopen(argv[1], RTLD_NOW | RTLD_LOCAL);
  if (!handle) {
    fprintf(stderr, "FATAL: cannot load freshly built library %s: %s\n",
            argv[1], dlerror());
    return 1;
  }

  LOAD_SYMBOL(open_db, "sqlite3_open");
  LOAD_SYMBOL(prepare, "sqlite3_prepare_v2");
  LOAD_SYMBOL(step, "sqlite3_step");
  LOAD_SYMBOL(column_text, "sqlite3_column_text");
  LOAD_SYMBOL(finalize, "sqlite3_finalize");
  LOAD_SYMBOL(close_db, "sqlite3_close");
  LOAD_SYMBOL(errmsg, "sqlite3_errmsg");

  rc = open_db(":memory:", &db);
  if (rc != SQLITE_OK) {
    fprintf(stderr, "FATAL: sqlite3_open through freshly built library failed: rc=%d error=%s\n",
            rc, db ? errmsg(db) : "unavailable");
    if (db) close_db(db);
    dlclose(handle);
    return 1;
  }
  rc = prepare(db, "SELECT sqlite_source_id()", -1, &stmt, NULL);
  if (rc != SQLITE_OK) {
    fprintf(stderr, "FATAL: SELECT sqlite_source_id() prepare failed: rc=%d error=%s\n",
            rc, errmsg(db));
    close_db(db);
    dlclose(handle);
    return 1;
  }
  rc = step(stmt);
  if (rc != SQLITE_ROW) {
    fprintf(stderr, "FATAL: SELECT sqlite_source_id() returned rc=%d instead of SQLITE_ROW\n", rc);
    finalize(stmt);
    close_db(db);
    dlclose(handle);
    return 1;
  }
  actual_source_id = (const char *)column_text(stmt, 0);
  if (!actual_source_id || strcmp(actual_source_id, expected_source_id) != 0) {
    fprintf(stderr, "FATAL: freshly built sqlite_source_id mismatch: expected=[%s] actual=[%s]\n",
            expected_source_id, actual_source_id ? actual_source_id : "<null>");
    finalize(stmt);
    close_db(db);
    dlclose(handle);
    return 1;
  }
  printf("freshly built sqlite_source_id verified: %s\n", actual_source_id);
  finalize(stmt);
  close_db(db);
  dlclose(handle);
  return 0;
}
EOF_SOURCE_ID_CHECK
  then
    printf 'FATAL: failed to compile fresh-library source-id checker\n' >&2
    exit 1
  fi

  if ! LD_LIBRARY_PATH="${PLEX_ICU_LIB:-}" \
    /tmp/sqlite-source-id-check "${output}" "${expected_source_id}"; then
    printf 'FATAL: freshly built library does not match SQLITE_SOURCE_ID\n' >&2
    exit 1
  fi
fi

if [ "${target}" = "cli" ]; then
  cp dist/sqlite3 dist/sqlite3_orig   # Keep naked, unstripped, unpacked version
  echo "===== Stripping... ============================================================="
  strip --strip-unneeded dist/sqlite3
  if [ -n "${compressor}" ]; then
    echo "===== Compressing... ==========================================================="
    ${compressor} dist/sqlite3
  fi
fi

if [ "${target}" = "library" ]; then
  undefined_real_symbols="$(nm -D --undefined-only "${output}" | awk '$1 == "U" && $2 ~ /^sqlite3_.*_real$/ { print }')"
  if [ -n "${undefined_real_symbols}" ]; then
    printf "FATAL: unresolved sqlite3_*_real symbols in %s:\n%s\n" "${output}" "${undefined_real_symbols}" >&2
    exit 1
  fi
  exported_real_symbols="$(readelf --dyn-syms -W "${output}" | awk '$5 ~ /^(GLOBAL|WEAK)$/ && $7 != "UND" && $8 ~ /^sqlite3_.*_real$/ { print }')"
  if [ -n "${exported_real_symbols}" ]; then
    printf "FATAL: exported sqlite3_*_real symbols in %s:\n%s\n" "${output}" "${exported_real_symbols}" >&2
    exit 1
  fi
  for hidden_runtime_symbol in \
    auto_extension_register_for_open \
    auto_extension_optimize_before_close \
    auto_extension_optimize_after_stmt \
    auto_extension_progress_handler_push \
    auto_extension_progress_handler_pop \
    auto_extension_error_state_push \
    auto_extension_error_state_pop \
    fts_lex_init \
    fts_lex_token_text_eq \
    fts_lex_next_token \
    fts_lex_shape_key \
    fts_lex_match_rhs_is_complete \
    fts_rewrite_db_basename_matches \
    plex_fts_rewrite_prepare \
    emby_fts_rewrite_prepare \
    runtime_optimize_seed_path
  do
    leaked_hidden_symbol="$(readelf --dyn-syms -W "${output}" | awk -v sym="${hidden_runtime_symbol}" '$8 == sym { print }')"
    if [ -n "${leaked_hidden_symbol}" ]; then
      printf "FATAL: %s present in dynamic symbol table for %s:\n%s\n" \
        "${hidden_runtime_symbol}" "${output}" "${leaked_hidden_symbol}" >&2
      exit 1
    fi
  done
  leaked_allocator_symbols="$(readelf --dyn-syms -W "${output}" | awk '$5 ~ /^(GLOBAL|WEAK)$/ && $7 != "UND" && ($8 ~ /^(mi_|_mi_|mimalloc)/ || $8 ~ /^(malloc|calloc|realloc|free|aligned_alloc|posix_memalign)$/) { print }')"
  if [ -n "${leaked_allocator_symbols}" ]; then
    printf "FATAL: leaked allocator symbol in %s:\n%s\n" "${output}" "${leaked_allocator_symbols}" >&2
    exit 1
  fi
  if ! nm --defined-only "${output}" | awk '$NF ~ /^_mi_/ || $NF ~ /^mi_/ || $NF == "malloc" { found=1 } END { exit found ? 0 : 1 }'; then
    printf "FATAL: no local mimalloc implementation symbols found in %s\n" "${output}" >&2
    exit 1
  fi

  missing_obs_entry=0
  config_names="$(grep -E '^#define SQLITE_CONFIG_[A-Z0-9_]+[[:space:]]+[0-9]+' sqlite3.h | awk '$2 !~ /_MAX$/ {print $2}')"
  config_count="$(printf "%s\n" "${config_names}" | awk 'NF { count++ } END { print count + 0 }')"
  if [ ! -f /app/build/expected-sqlite-config-count.txt ]; then
    printf "FATAL: /app/build/expected-sqlite-config-count.txt not found (regenerate from sqlite3.h #define SQLITE_CONFIG_* count if SQLite was bumped)\n" >&2
    exit 1
  fi
  expected_config_count="$(tr -d '[:space:]' < /app/build/expected-sqlite-config-count.txt)"
  case "${expected_config_count}" in
    ''|*[!0-9]*)
      printf "FATAL: /app/build/expected-sqlite-config-count.txt contains non-numeric content: '%s' (regenerate from sqlite3.h #define SQLITE_CONFIG_* count)\n" "${expected_config_count}" >&2
      exit 1
      ;;
  esac
  if [ "${config_count}" -ne "${expected_config_count}" ]; then
    printf "FATAL: extracted %s SQLITE_CONFIG_* names from sqlite3.h; expected exactly %s (regenerate build/expected-sqlite-config-count.txt if SQLite was bumped)\n" \
      "${config_count}" "${expected_config_count}" >&2
    exit 1
  fi
  for name in ${config_names}; do
    if ! grep -Eq "\\{[[:space:]]*${name}," /app/observability.c; then
      printf "FATAL: missing observability config decode entry for %s\n" "${name}" >&2
      missing_obs_entry=1
    fi
    if ! grep -Eq "case[[:space:]]+${name}:" /app/observability.c; then
      printf "FATAL: missing observability config forwarding case for %s\n" "${name}" >&2
      missing_obs_entry=1
    fi
  done
  dbconfig_names="$(grep -E '^#define SQLITE_DBCONFIG_[A-Z0-9_]+[[:space:]]+[0-9]+' sqlite3.h | awk '$2 != "SQLITE_DBCONFIG_MAX" {print $2}')"
  dbconfig_count="$(printf "%s\n" "${dbconfig_names}" | awk 'NF { count++ } END { print count + 0 }')"
  if [ ! -f /app/build/expected-sqlite-dbconfig-count.txt ]; then
    printf "FATAL: /app/build/expected-sqlite-dbconfig-count.txt not found (regenerate from sqlite3.h #define SQLITE_DBCONFIG_* count if SQLite was bumped)\n" >&2
    exit 1
  fi
  expected_dbconfig_count="$(tr -d '[:space:]' < /app/build/expected-sqlite-dbconfig-count.txt)"
  case "${expected_dbconfig_count}" in
    ''|*[!0-9]*)
      printf "FATAL: /app/build/expected-sqlite-dbconfig-count.txt contains non-numeric content: '%s' (regenerate from sqlite3.h #define SQLITE_DBCONFIG_* count)\n" "${expected_dbconfig_count}" >&2
      exit 1
      ;;
  esac
  if [ "${dbconfig_count}" -ne "${expected_dbconfig_count}" ]; then
    printf "FATAL: extracted %s SQLITE_DBCONFIG_* names from sqlite3.h; expected exactly %s (regenerate build/expected-sqlite-dbconfig-count.txt if SQLite was bumped)\n" \
      "${dbconfig_count}" "${expected_dbconfig_count}" >&2
    exit 1
  fi
  for name in ${dbconfig_names}; do
    [ "$name" = "SQLITE_DBCONFIG_MAX" ] && continue
    if ! grep -Eq "\\{[[:space:]]*${name}," /app/observability.c; then
      printf "FATAL: missing observability db-config decode entry for %s\n" "${name}" >&2
      missing_obs_entry=1
    fi
    if ! grep -Eq "case[[:space:]]+${name}:" /app/observability.c; then
      printf "FATAL: missing observability db-config forwarding case for %s\n" "${name}" >&2
      missing_obs_entry=1
    fi
  done
  if [ "${missing_obs_entry}" -ne 0 ]; then
    exit 1
  fi
fi

echo "===================================== Done ====================================="

exit 0
