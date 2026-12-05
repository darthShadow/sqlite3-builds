#!/bin/sh
# shellcheck disable=SC1007,SC2016
set -eu

# Strategy: invoke a temporary copy of Build.sh with a minimal local
# sqlite-amalgamation zip so execution reaches the library precheck block and
# exits before patching or compiling. The temp copy only redirects the
# hardcoded mimalloc sentinel read and the version-script path into a tmpdir
# and, for case 1, drops the MIMALLOC_SHA512 default so the existing precheck
# string is reachable. The export-gate cases also place a fixture sqlite3.h
# beside the empty sqlite3.c.

repo_root="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
good_version="$(sed -n 's/^MIMALLOC_VERSION="\${MIMALLOC_VERSION:-\([^"]*\)}"$/\1/p' "$repo_root/build/Build.sh")"
good_url="$(sed -n 's/^MIMALLOC_URL="\${MIMALLOC_URL:-\([^"]*\)}"$/\1/p' "$repo_root/build/Build.sh")"
good_sha="$(sed -n 's/^MIMALLOC_SHA512="\${MIMALLOC_SHA512:-\([a-f0-9]\{128\}\)}"$/\1/p' "$repo_root/build/Build.sh")"
if [ -z "$good_version" ] || [ -z "$good_url" ] || [ -z "$good_sha" ] || [ "${#good_sha}" -ne 128 ]; then
  echo "FATAL: could not extract mimalloc defaults from build/Build.sh" >&2
  exit 1
fi

make_archive() {
  archive_dir="$1/sqlite-amalgamation-test"
  archive_path="$1/sqlite-amalgamation-test.zip"

  mkdir -p "$archive_dir"
  : > "$archive_dir/sqlite3.c"
  if [ "$#" -ge 2 ]; then
    printf '%s\n' "$2" > "$archive_dir/sqlite3.h"
  fi
  python3 - "$archive_path" "$archive_dir" <<'PY'
import pathlib
import sys
import zipfile

archive = pathlib.Path(sys.argv[1])
root = pathlib.Path(sys.argv[2])
with zipfile.ZipFile(archive, "w") as zf:
    for path in root.rglob("*"):
        zf.write(path, path.relative_to(root.parent).as_posix())
PY
}

make_build_sh_copy() {
  mode="$1"
  dst="$2"

  python3 - "$repo_root/build/Build.sh" "$dst" "$mode" <<'PY'
import pathlib
import re
import sys

src = pathlib.Path(sys.argv[1]).read_text()
src = src.replace(
    'mimalloc_link_inputs=""\n',
    'mimalloc_link_inputs=""\nMIMALLOC_SENTINEL="${MIMALLOC_SENTINEL:-/opt/mimalloc/SHA512}"\n',
    1,
)
src = src.replace(
    'if [ ! -f /opt/mimalloc/SHA512 ]; then',
    'if [ ! -f "${MIMALLOC_SENTINEL}" ]; then',
    1,
)
src = src.replace(
    'if [ "$(cat /opt/mimalloc/SHA512)" != "${MIMALLOC_SHA512}" ]; then',
    'if [ "$(cat "${MIMALLOC_SENTINEL}")" != "${MIMALLOC_SHA512}" ]; then',
    1,
)
src, seam_count = re.subn(
    r'^([ \t]*)version_script=/app/build/libsqlite3-version-script\.ld$',
    lambda m: m.group(1) + 'version_script="${VERSION_SCRIPT:-/app/build/libsqlite3-version-script.ld}"',
    src,
    count=1,
    flags=re.M,
)
if seam_count != 1:
    raise SystemExit("FATAL: build/Build.sh has no version_script= line for the test seam to rewrite")
if sys.argv[3] == "missing-sha":
    src = re.sub(
        r'MIMALLOC_SHA512="\$\{MIMALLOC_SHA512:-[^"]+\}"',
        'MIMALLOC_SHA512="${MIMALLOC_SHA512:-}"',
        src,
        count=1,
    )
pathlib.Path(sys.argv[2]).write_text(src)
PY
  chmod 755 "$dst"
}

assert_expected() {
  stderr="$1"
  expected="$2"

  if ! grep -Fq "$expected" "$stderr"; then
    echo "FAIL: expected fatal line not found" >&2
    printf "expected: %s\n" "$expected" >&2
    printf "observed:\n" >&2
    cat "$stderr" >&2
    exit 1
  fi
}

assert_line_count() {
  stderr="$1"
  pattern="$2"
  want="$3"

  got="$(grep -Fc "$pattern" "$stderr" || true)"
  if [ "$got" != "$want" ]; then
    echo "FAIL: expected $want line(s) containing the pattern, found $got" >&2
    printf "pattern: %s\n" "$pattern" >&2
    printf "observed:\n" >&2
    cat "$stderr" >&2
    exit 1
  fi
}

# Runs the temp Build.sh against a fixture sqlite3.h and version script, both
# under $1, and requires a nonzero exit. The caller asserts on "$1/stderr".
run_export_gate_build() {
  gate_tmp="$1"
  gate_header="$2"
  gate_script="$3"

  make_archive "$gate_tmp" "$gate_header"
  make_build_sh_copy current "$gate_tmp/Build.sh"
  : > "$gate_tmp/mimalloc.o"
  : > "$gate_tmp/libmimalloc.a"
  printf "%s\n" "$good_sha" > "$gate_tmp/SHA512"
  printf "%s\n" "$gate_script" > "$gate_tmp/version-script.ld"
  cd "$gate_tmp"
  if env -i PATH="$PATH" \
    MIMALLOC_VERSION="$good_version" \
    MIMALLOC_URL="$good_url" \
    MIMALLOC_SHA512="$good_sha" \
    MIMALLOC_SENTINEL="$gate_tmp/SHA512" \
    MIMALLOC_OBJ="$gate_tmp/mimalloc.o" \
    MIMALLOC_LIB="$gate_tmp/libmimalloc.a" \
    VERSION_SCRIPT="$gate_tmp/version-script.ld" \
    SQLITE_AMALG_SHA3_256=dummy \
    /bin/sh "$gate_tmp/Build.sh" --target=library sqlite-amalgamation-test.zip \
    2>"$gate_tmp/stderr"; then
    echo "FAIL: export-gate case unexpectedly succeeded" >&2
    exit 1
  fi
}

(
  tmpdir="$(mktemp -d)"
  trap 'rm -rf "$tmpdir"' EXIT HUP INT TERM
  make_archive "$tmpdir"
  make_build_sh_copy missing-sha "$tmpdir/Build.sh"
  cd "$tmpdir"
  stderr="$tmpdir/stderr"
  if env -i PATH="$PATH" \
    MIMALLOC_VERSION="$good_version" \
    MIMALLOC_URL="$good_url" \
    SQLITE_AMALG_SHA3_256=dummy \
    /bin/sh "$tmpdir/Build.sh" --target=library sqlite-amalgamation-test.zip \
    2>"$stderr"; then
    echo "FAIL: missing-sha case unexpectedly succeeded" >&2
    exit 1
  fi
  assert_expected \
    "$stderr" \
    "FATAL: MIMALLOC_VERSION, MIMALLOC_URL, and MIMALLOC_SHA512 are required for library builds"
)

(
  tmpdir="$(mktemp -d)"
  trap 'rm -rf "$tmpdir"' EXIT HUP INT TERM
  make_archive "$tmpdir"
  make_build_sh_copy current "$tmpdir/Build.sh"
  : > "$tmpdir/mimalloc.o"
  : > "$tmpdir/libmimalloc.a"
  printf "00000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000\n" > "$tmpdir/SHA512"
  cd "$tmpdir"
  stderr="$tmpdir/stderr"
  if env -i PATH="$PATH" \
    MIMALLOC_SHA512="$good_sha" \
    MIMALLOC_SENTINEL="$tmpdir/SHA512" \
    MIMALLOC_OBJ="$tmpdir/mimalloc.o" \
    MIMALLOC_LIB="$tmpdir/libmimalloc.a" \
    SQLITE_AMALG_SHA3_256=dummy \
    /bin/sh "$tmpdir/Build.sh" --target=library sqlite-amalgamation-test.zip \
    2>"$stderr"; then
    echo "FAIL: sentinel-drift case unexpectedly succeeded" >&2
    exit 1
  fi
  assert_expected \
    "$stderr" \
    "FATAL: mimalloc SHA512 sentinel drift at /opt/mimalloc/SHA512; ensure the Dockerfile mimalloc stage used the current MIMALLOC_SHA512"
)

(
  tmpdir="$(mktemp -d)"
  trap 'rm -rf "$tmpdir"' EXIT HUP INT TERM
  make_archive "$tmpdir"
  make_build_sh_copy current "$tmpdir/Build.sh"
  : > "$tmpdir/libmimalloc.a"
  printf "%s\n" "$good_sha" > "$tmpdir/SHA512"
  missing_obj="$tmpdir/missing-mimalloc.o"
  cd "$tmpdir"
  stderr="$tmpdir/stderr"
  if env -i PATH="$PATH" \
    MIMALLOC_VERSION="$good_version" \
    MIMALLOC_URL="$good_url" \
    MIMALLOC_SHA512="$good_sha" \
    MIMALLOC_SENTINEL="$tmpdir/SHA512" \
    MIMALLOC_OBJ="$missing_obj" \
    MIMALLOC_LIB="$tmpdir/libmimalloc.a" \
    SQLITE_AMALG_SHA3_256=dummy \
    /bin/sh "$tmpdir/Build.sh" --target=library sqlite-amalgamation-test.zip \
    2>"$stderr"; then
    echo "FAIL: missing-object case unexpectedly succeeded" >&2
    exit 1
  fi
  assert_expected \
    "$stderr" \
    "FATAL: mimalloc object not found at $missing_obj; ensure the Dockerfile mimalloc stage ran"
)

# Export-gate fixtures. Every header starts with the real header's three line
# shapes: a SQLITE_EXTERN data symbol, a pointer-returning function, and a
# function with pointer parameters. The script exports all three names.
gate_header='SQLITE_API SQLITE_EXTERN const char sqlite3_version[];
SQLITE_API const char *sqlite3_libversion(void);
SQLITE_API int sqlite3_open(const char*, sqlite3**);'
gate_exports='  global:
    sqlite3_version;
    sqlite3_libversion;
    sqlite3_open;'
gate_script="{
${gate_exports}

  local: *;
};"

(
  tmpdir="$(mktemp -d)"
  trap 'rm -rf "$tmpdir"' EXIT HUP INT TERM
  run_export_gate_build \
    "$tmpdir" \
    "${gate_header}
SQLITE_API int sqlite3_test_missing_export(void);" \
    "$gate_script"
  stderr="$tmpdir/stderr"
  assert_expected \
    "$stderr" \
    "FATAL: sqlite3.h SQLITE_API symbol not exported by $tmpdir/version-script.ld: sqlite3_test_missing_export"
  assert_line_count "$stderr" "SQLITE_API symbol not exported by" 1
)

(
  tmpdir="$(mktemp -d)"
  trap 'rm -rf "$tmpdir"' EXIT HUP INT TERM
  run_export_gate_build \
    "$tmpdir" \
    "${gate_header}
SQLITE_API int sqlite3_test_local_only(void);" \
    "{
${gate_exports}

  local:
    sqlite3_test_local_only;
    *;
};"
  stderr="$tmpdir/stderr"
  assert_expected \
    "$stderr" \
    "FATAL: sqlite3.h SQLITE_API symbol not exported by $tmpdir/version-script.ld: sqlite3_test_local_only"
  assert_line_count "$stderr" "SQLITE_API symbol not exported by" 1
)

# A SQLITE_EXTERN data symbol the version script does not export fails the
# gate, so dropping the data-symbol branch of the gate is caught here.
(
  tmpdir="$(mktemp -d)"
  trap 'rm -rf "$tmpdir"' EXIT HUP INT TERM
  run_export_gate_build \
    "$tmpdir" \
    "${gate_header}
SQLITE_API SQLITE_EXTERN char *sqlite3_data_directory;" \
    "$gate_script"
  stderr="$tmpdir/stderr"
  assert_expected \
    "$stderr" \
    "FATAL: sqlite3.h SQLITE_API symbol not exported by $tmpdir/version-script.ld: sqlite3_data_directory"
  assert_line_count "$stderr" "SQLITE_API symbol not exported by" 1
)

# A header with no SQLITE_API declaration fails closed instead of passing an
# empty comparison.
(
  tmpdir="$(mktemp -d)"
  trap 'rm -rf "$tmpdir"' EXIT HUP INT TERM
  run_export_gate_build \
    "$tmpdir" \
    "/* no public declarations */" \
    "$gate_script"
  stderr="$tmpdir/stderr"
  assert_expected \
    "$stderr" \
    "FATAL: no SQLITE_API declarations found in sqlite3.h"
)

(
  tmpdir="$(mktemp -d)"
  trap 'rm -rf "$tmpdir"' EXIT HUP INT TERM
  run_export_gate_build \
    "$tmpdir" \
    "${gate_header}
SQLITE_API int unparseable_decl(void);" \
    "$gate_script"
  stderr="$tmpdir/stderr"
  assert_expected \
    "$stderr" \
    "FATAL: unparseable SQLITE_API declaration in sqlite3.h line 4"
)

(
  tmpdir="$(mktemp -d)"
  trap 'rm -rf "$tmpdir"' EXIT HUP INT TERM
  run_export_gate_build \
    "$tmpdir" \
    "$gate_header" \
    "{
${gate_exports}
  extern \"C++\" {

  local: *;
};"
  stderr="$tmpdir/stderr"
  assert_expected \
    "$stderr" \
    "FATAL: unrecognized line in $tmpdir/version-script.ld line 6"
)

printf "PASS check_build_sh_prechecks\n"
