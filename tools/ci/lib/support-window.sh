#!/usr/bin/env bash

support_window_rows() {
  local want_mod support_file
  want_mod="$1"
  support_file="${2:-pins/runtime-support.tsv}"
  case "$want_mod" in
    plex|emby) ;;
    *) printf 'FATAL: unsupported runtime-support mod: %s\n' "$want_mod" >&2; return 1 ;;
  esac
  [ -f "$support_file" ] || {
    printf 'FATAL: missing runtime-support file: %s\n' "$support_file" >&2
    return 1
  }
  awk -F '\t' -v want_mod="$want_mod" '
    NR == 1 {
      expected = "mod\tserver_id\timage_ref\tcompat_group\tstatus\treview_ref\tnotes\tbundled_sqlite_source_id"
      if ($0 != expected) {
        print "FATAL: malformed runtime-support header" > "/dev/stderr"
        fatal = 1
        exit 1
      }
      next
    }
    $0 ~ /^[[:space:]]*($|#)/ { next }
    NF != 8 {
      printf "FATAL: malformed runtime-support row: line=%d fields=%d\n", NR, NF > "/dev/stderr"
      fatal = 1
      exit 1
    }
    $1 != "plex" && $1 != "emby" {
      printf "FATAL: invalid runtime-support mod: line=%d mod=%s\n", NR, $1 > "/dev/stderr"
      fatal = 1
      exit 1
    }
    $5 != "supported" && $5 != "shadow_eligible" && $5 != "pending_pool_review" && $5 != "unsupported" {
      printf "FATAL: invalid runtime-support status: line=%d status=%s\n", NR, $5 > "/dev/stderr"
      fatal = 1
      exit 1
    }
    $1 == want_mod && ($5 == "supported" || $5 == "shadow_eligible") {
      if ($2 == "" || $3 == "" || $4 == "") {
        printf "FATAL: incomplete active runtime-support row: line=%d\n", NR > "/dev/stderr"
        fatal = 1
        exit 1
      }
      print $2 "\t" $3 "\t" $4 "\t" $5
      found++
    }
    END {
      if (!found && !fatal) {
        printf "FATAL: no active runtime-support rows for mod: %s\n", want_mod > "/dev/stderr"
        exit 1
      }
    }
  ' "$support_file"
}
