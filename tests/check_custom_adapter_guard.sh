#!/usr/bin/env bash
set -euo pipefail

repo_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
forbidden_api_pattern='(^|[^[:alnum:]_])(sqlite3_close|sqlite3_open|sqlite3_open_v2|sqlite3_open16|setenv|unsetenv|mkdir|rmdir|fork|execl|execlp|execv|execvp)([^[:alnum:]_]|$)'

fail() {
  printf 'FATAL: %s\n' "$1" >&2
  exit 1
}

adapter_name_violations() {
  awk '
    FNR == 1 && pending {
      print assignment_file ":" assignment_line ": incomplete assert_custom assignment"
      violations++
      pending = 0
    }
    {
      if (!pending) {
        if ($0 !~ /\.assert_custom[[:space:]]*=/) next
        pending = 1
        assignment_file = FILENAME
        assignment_line = FNR
        assignment = $0
      } else {
        assignment = assignment " " $0
      }
      value = assignment
      sub(/^.*\.assert_custom[[:space:]]*=[[:space:]]*/, "", value)
      if (value !~ /[,;]/) next
      sub(/[[:space:]]*[,;].*$/, "", value)
      gsub(/[[:space:]]/, "", value)
      if (value !~ /^rsh_custom_adapter_[[:alnum:]_]+$/) {
        print assignment_file ":" assignment_line ":" assignment
        violations++
      }
      pending = 0
      assignment = ""
    }
    END {
      if (pending) {
        print assignment_file ":" assignment_line ": incomplete assert_custom assignment"
        violations++
      }
      exit(violations ? 0 : 1)
    }
  ' "$@"
}

extract_adapter_bodies() {
  awk '
    function brace_delta(text, copy, opens, closes) {
      copy = text
      opens = gsub(/\{/, "", copy)
      copy = text
      closes = gsub(/\}/, "", copy)
      return opens - closes
    }
    {
      line = $0
      if (!pending && !active) {
        if (line ~ /rsh_custom_adapter_[[:alnum:]_]+[[:space:]]*\(/) {
          pending = 1
        } else {
          next
        }
      }
      if (pending && !active) {
        if (index(line, ";") != 0 && index(line, "{") == 0) {
          pending = 0
          next
        }
        if (index(line, "{") != 0) {
          pending = 0
          active = 1
          depth = brace_delta(line)
          print FILENAME ":" FNR ":" line
          if (depth <= 0) active = 0
        }
        next
      }
      if (active) {
        print FILENAME ":" FNR ":" line
        depth += brace_delta(line)
        if (depth <= 0) active = 0
      }
    }
  ' "$@"
}

adapter_body_violations() {
  extract_adapter_bodies "$@" | grep -E -- "${forbidden_api_pattern}"
}

# A suite-level failf() that writes to stderr before rsh_restore_active_stderr()
# loses its message inside an RSH_CAPTURE_STDERR run: stderr then points at an
# unlinked capture file that dies with the child. Print a line for each failf
# definition whose body does not call the restore before its first stderr use
# (comment lines are skipped). Order is judged by position, so a stderr write
# that precedes the restore call on the same line is rejected like one on an
# earlier line. A failf whose body does not close before the file ends cannot
# be ordered and is rejected.
failf_restore_violations() {
  awk '
    function brace_delta(text, copy, opens, closes) {
      copy = text
      opens = gsub(/\{/, "", copy)
      copy = text
      closes = gsub(/\}/, "", copy)
      return opens - closes
    }
    function finish(closed) {
      if (!closed) {
        print def_file ":" def_line ": failf body does not close; stderr use order cannot be established"
        violations++
      } else if (!restored) {
        print def_file ":" def_line ": failf does not call rsh_restore_active_stderr() before its first stderr use"
        violations++
      }
      active = 0
    }
    FNR == 1 && active { finish(0) }
    {
      line = $0
      if (!active) {
        if (line !~ /^static[[:space:]]+void[[:space:]]+failf[[:space:]]*\(/) next
        active = 1
        def_file = FILENAME
        def_line = FNR
        depth = 0
        opened = 0
        restored = 0
        written = 0
      }
      if (line !~ /^[[:space:]]*(\/\*|\*|\/\/)/) {
        if (!restored && !written) {
          masked = line
          gsub(/rsh_restore_active_stderr[[:space:]]*\(\)/, "@RESTORE@", masked)
          restore_at = index(masked, "@RESTORE@")
          stderr_at = index(masked, "stderr")
          if (stderr_at != 0 && (restore_at == 0 || stderr_at < restore_at)) {
            written = 1
          } else if (restore_at != 0) {
            restored = 1
          }
        }
      }
      depth += brace_delta(line)
      if (index(line, "{") != 0) opened = 1
      if (opened && depth <= 0) finish(1)
    }
    END {
      if (active) finish(0)
      exit(violations ? 0 : 1)
    }
  ' "$@"
}

if ! failf_restore_violations - <<'EOF'
static void failf(const char *fmt, ...) {
    va_list ap;

    va_start(ap, fmt);
    vfprintf(stderr, fmt, ap);
    va_end(ap);
    exit(1);
}
EOF
then
  fail "failf negative demonstration did not detect a failf that writes before restoring stderr"
fi
printf 'failf stderr guard negative demonstration: unrestored failf rejected\n'

if ! failf_restore_violations - <<'EOF'
static void failf(const char *fmt, ...) {
    va_list ap;

    va_start(ap, fmt);
    vfprintf(stderr, fmt, ap); rsh_restore_active_stderr();
    va_end(ap);
    exit(1);
}
EOF
then
  fail "failf negative demonstration did not detect a stderr write that precedes the restore on the same line"
fi
printf 'failf stderr guard negative demonstration: same-line write before restore rejected\n'

if ! failf_restore_violations - <<'EOF'
static void failf(const char *fmt, ...) {
    va_list ap;

    va_start(ap, fmt);
EOF
then
  fail "failf negative demonstration did not detect a failf body that never closes"
fi
printf 'failf stderr guard negative demonstration: unterminated failf rejected\n'

if failf_restore_violations - <<'EOF'
static void failf(const char *fmt, ...) {
    va_list ap;

    rsh_restore_active_stderr(); va_start(ap, fmt);
    vfprintf(stderr, fmt, ap);
    va_end(ap);
    exit(1);
}
EOF
then
  fail "failf positive demonstration: a failf that restores before writing was rejected"
fi
printf 'failf stderr guard positive demonstration: restore before write accepted\n'

if ! adapter_body_violations - <<'EOF'
static int rsh_custom_adapter_guard_negative_demo(
    const rsh_case_context *context,
    const void *immutable_data
) {
    (void)context;
    (void)immutable_data;
    return setenv("RSH_GUARD_DEMO", "1", 1);
}
EOF
then
  fail "custom-adapter negative demonstration did not detect planted setenv"
fi
printf 'custom-adapter negative demonstration: planted setenv rejected\n'

sources=("${repo_root}"/tests/*.c "${repo_root}"/tests/*.h)
if adapter_name_violations "${sources[@]}"; then
  fail "assert_custom assignment does not use the rsh_custom_adapter_ prefix"
fi
if adapter_body_violations "${sources[@]}"; then
  fail "custom assertion adapter references a runner-owned lifecycle API"
fi

harness_sources=()
while IFS= read -r source; do
  harness_sources+=("${source}")
done < <(grep -l -- '#include "rewrite_smoke_harness.h"' "${repo_root}"/tests/*.c)
if [[ ${#harness_sources[@]} -eq 0 ]]; then
  fail "no smoke suite includes rewrite_smoke_harness.h; failf guard has no input"
fi
if grep -L -- '^static void failf(' "${harness_sources[@]}" | grep -q .; then
  fail "a smoke suite that includes rewrite_smoke_harness.h defines no failf; the failf guard cannot check it"
fi
if failf_restore_violations "${harness_sources[@]}"; then
  fail "a smoke suite failf writes to stderr before rsh_restore_active_stderr()"
fi

printf 'custom-adapter guard: clean tree passed\n'
