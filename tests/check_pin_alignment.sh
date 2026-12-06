#!/usr/bin/env bash
# shellcheck disable=SC2016
set -eu

unset CDPATH
repo_root="$(cd -- "$(dirname -- "$0")/.." && pwd -P)"
cd "${repo_root}"

fail() {
  printf 'FATAL: %s\n' "$1" >&2
  exit 1
}

require_line() {
  file="$1"
  line="$2"
  PIN_ALIGNMENT_REQUIRED_LINE="$line" awk '
    BEGIN { wanted = ENVIRON["PIN_ALIGNMENT_REQUIRED_LINE"] }
    function active_text(raw, text, trimmed) {
      text = raw
      trimmed = text
      sub(/^[[:space:]]+/, "", trimmed)
      if (in_block_comment) {
        if (trimmed ~ /\*\//) in_block_comment = 0
        return ""
      }
      if (in_html_comment) {
        if (trimmed ~ /-->/) in_html_comment = 0
        return ""
      }
      if (trimmed ~ /^\/\*/) {
        if (trimmed !~ /\*\//) in_block_comment = 1
        return ""
      }
      if (trimmed ~ /^<!--/) {
        if (trimmed !~ /-->/) in_html_comment = 1
        return ""
      }
      if (trimmed ~ /^#[[:space:]]/ || trimmed == "#" ||
          trimmed ~ /^\/\// || trimmed ~ /^<!--/) return ""
      return text
    }
    active_text($0) == wanted { found = 1; exit }
    END { exit(found ? 0 : 1) }
  ' "$file" || fail "$file missing exact line: $line"
}

require_nearby_line() {
  file="$1"
  anchor="$2"
  expected="$3"
  label="$4"
  awk -v anchor="$anchor" -v expected="$expected" '
    $0 == anchor { remaining = 40 }
    remaining > 0 && $0 == expected { found = 1; exit }
    remaining > 0 { remaining-- }
    END { exit(found ? 0 : 1) }
  ' "$file" || fail "$label missing from $file near: $anchor"
}

reject_line() {
  file="$1"
  line="$2"
  if grep -Fxq -- "$line" "$file"; then
    fail "$file contains rejected exact line: $line"
  fi
}

reject_pattern() {
  file="$1"
  pattern="$2"
  if grep -Eq -- "$pattern" "$file"; then
    fail "$file contains rejected pattern: $pattern"
  fi
}

require_pattern() {
  file="$1"
  pattern="$2"
  label="$3"
  grep -Eq -- "$pattern" "$file" || fail "$label missing from $file"
}

require_project_copies_after() {
  file="$1"
  marker="$2"
  expected_count="$3"
  label="$4"
  awk -v marker="$marker" -v expected_count="$expected_count" '
    $0 == marker { marker_seen = 1 }
    /^COPY ([^ ]+ )*(build\/|src\/|tests\/)/ {
      copy_count++
      if (!marker_seen) {
        copy_before_marker = 1
      }
    }
    END {
      exit(marker_seen && copy_count == expected_count && !copy_before_marker ? 0 : 1)
    }
  ' "$file" || fail "$label invalid in $file: expected $expected_count project COPY lines after '$marker'"
}

require_range_token_count() {
  file="$1"
  start="$2"
  end="$3"
  token="$4"
  expected_count="$5"
  label="$6"
  awk -v start="$start" -v end="$end" -v token="$token" -v expected="$expected_count" '
    $0 == start {
      start_count++
      active = 1
    }
    end != "__EOF__" && $0 == end {
      end_count++
      active = 0
    }
    active {
      line = $0
      while ((at = index(line, token)) != 0) {
        count++
        line = substr(line, at + length(token))
      }
    }
    END {
      end_ok = end == "__EOF__" ? 1 : end_count == 1
      exit(start_count == 1 && end_ok && count == expected ? 0 : 1)
    }
  ' "$file" || fail "$label invalid in $file: expected $expected_count occurrences of $token"
}

c_active_source() {
  awk '
    function emit(c) { out = out c }
    {
      out = ""
      i = 1
      while (i <= length($0)) {
        c = substr($0, i, 1)
        n = i < length($0) ? substr($0, i + 1, 1) : ""
        if (state == "block") {
          if (c == "*" && n == "/") { state = "code"; i += 2 }
          else i++
        } else if (state == "string" || state == "char") {
          quote = state == "string" ? "\"" : "\047"
          if (c == "\\") i += 2
          else if (c == quote) { state = "code"; emit(" "); i++ }
          else i++
        } else if (c == "/" && n == "*") {
          state = "block"; emit(" "); i += 2
        } else if (c == "/" && n == "/") {
          break
        } else if (c == "\"") {
          state = "string"; emit(" "); i++
        } else if (c == "\047") {
          state = "char"; emit(" "); i++
        } else {
          emit(c); i++
        }
      }
      print out
    }
    END { exit(state == "block" || state == "string" || state == "char") }
  ' "$1"
}

require_active_function_arity() {
  file="$1"
  function_name="$2"
  expected_arity="$3"
  label="$4"
  c_active_source "$file" | awk -v name="$function_name" -v expected="$expected_arity" '
    $0 ~ "^[[:space:]]*static .*" name "[(]" { found++; active = 1 }
    active {
      declaration = declaration " " $0
      if (index($0, "{")) active = 0
    }
    END {
      if (found != 1 || active) exit 1
      start = index(declaration, name "(") + length(name) + 1
      depth = 1
      commas = 0
      nonspace = 0
      for (i = start; i <= length(declaration); i++) {
        c = substr(declaration, i, 1)
        if (c == "(") depth++
        else if (c == ")") {
          depth--
          if (depth == 0) break
        } else if (depth == 1 && c == ",") commas++
        else if (depth == 1 && c !~ /[[:space:]]/) nonspace = 1
      }
      arity = nonspace ? commas + 1 : 0
      exit(depth == 0 && arity == expected ? 0 : 1)
    }
  ' || fail "$label active declaration arity drifted in $file: expected $expected_arity"
}

require_active_range_token_count() {
  file="$1"
  start="$2"
  end="$3"
  token="$4"
  expected_count="$5"
  label="$6"
  c_active_source "$file" | awk -v start="$start" -v end="$end" \
      -v token="$token" -v expected="$expected_count" '
    index($0, start) { start_count++; active = 1 }
    end != "__EOF__" && index($0, end) { end_count++; active = 0 }
    active {
      line = $0
      while ((at = index(line, token)) != 0) {
        count++
        line = substr(line, at + length(token))
      }
    }
    END {
      end_ok = end == "__EOF__" ? 1 : end_count == 1
      exit(start_count == 1 && end_ok && count == expected ? 0 : 1)
    }
  ' || fail "$label active-token gate invalid in $file: expected $expected_count occurrences of $token"
}

require_active_range_order() {
  file="$1"
  start="$2"
  end="$3"
  label="$4"
  expected_sequence="$5"
  c_active_source "$file" | awk -v start="$start" -v end="$end" \
      -v expected_sequence="$expected_sequence" '
    BEGIN {
      wanted_count = split(expected_sequence, wanted, "|")
      template_prefix = wanted[1]
      sub(/_TPL_.*/, "", template_prefix)
      family_prefix = template_prefix
      sub(/_(LITERAL|USER_BOUND|LIMIT_BOUND|BOTH_BOUND|BOUND)$/, "", family_prefix)
      family_variants = family_prefix ~ /_MIXED_LATEST$/ \
        ? "(LITERAL|USER_BOUND|LIMIT_BOUND|BOTH_BOUND)" \
        : "(LITERAL|BOUND)"
      family_template = family_prefix "_" family_variants "_TPL_[0-9]+"
    }
    index($0, start) { start_count++; active = 1 }
    end != "__EOF__" && index($0, end) { end_count++; active = 0 }
    active && index($0, "pieces[") {
      line = $0
      if (line ~ /^[[:space:]]*emby_piece[[:space:]]+pieces\[[0-9]+\][[:space:]]*;[[:space:]]*$/) {
        declaration_count++
        next
      }
      while (match(line, /pieces\[[0-9]+\][[:space:]]*=[[:space:]]*\(emby_piece\)\{[^{}]*\};/)) {
        if (substr(line, 1, RSTART - 1) ~ /pieces\[/) invalid = 1
        assignment = substr(line, RSTART, RLENGTH)
        compact = assignment
        gsub(/[[:space:]]/, "", compact)
        if (compact !~ family_template) invalid = 1
        if (index(compact, template_prefix "_TPL_") != 0) {
          seen++
          expected_index = seen - 1
          expected = "pieces[" expected_index "]=(emby_piece){" wanted[seen] "};"
          gsub(/[[:space:]]/, "", expected)
          if (seen > wanted_count || compact != expected) invalid = 1
        }
        line = substr(line, RSTART + RLENGTH)
      }
      if (line ~ /pieces\[/) invalid = 1
    }
    END {
      end_ok = end == "__EOF__" ? 1 : end_count == 1
      exit(start_count == 1 && end_ok && declaration_count == 1 && \
           !invalid && seen == wanted_count ? 0 : 1)
    }
  ' || fail "$label active piece order invalid in $file"
}

require_range_order() {
  file="$1"
  start="$2"
  end="$3"
  label="$4"
  first="$5"
  second="$6"
  third="$7"
  fourth="$8"
  fifth="$9"
  shift 9
  sixth="${1:-}"
  seventh="${2:-}"
  eighth="${3:-}"
  awk -v start="$start" -v end="$end" -v first="$first" \
      -v second="$second" -v third="$third" -v fourth="$fourth" \
      -v fifth="$fifth" -v sixth="$sixth" -v seventh="$seventh" \
      -v eighth="$eighth" '
    BEGIN {
      wanted[1] = first
      wanted[2] = second
      wanted[3] = third
      wanted[4] = fourth
      wanted[5] = fifth
      wanted[6] = sixth
      wanted[7] = seventh
      wanted[8] = eighth
      wanted_count = 5
      if (sixth != "") wanted_count = 6
      if (seventh != "") wanted_count = 7
      if (eighth != "") wanted_count = 8
    }
    $0 == start {
      start_count++
      active = 1
    }
    end != "__EOF__" && $0 == end {
      end_count++
      active = 0
    }
    {
      source_line = $0
      trimmed = source_line
      sub(/^[[:space:]]+/, "", trimmed)
      if (in_block_comment) {
        if (trimmed ~ /\*\//) in_block_comment = 0
        source_line = ""
      } else if (in_html_comment) {
        if (trimmed ~ /-->/) in_html_comment = 0
        source_line = ""
      } else if (trimmed ~ /^\/\*/) {
        if (trimmed !~ /\*\//) in_block_comment = 1
        source_line = ""
      } else if (trimmed ~ /^<!--/) {
        if (trimmed !~ /-->/) in_html_comment = 1
        source_line = ""
      }
      if (trimmed ~ /^#[[:space:]]/ || trimmed == "#" ||
          trimmed ~ /^\/\// ||
          trimmed ~ /^<!--/) source_line = ""
    }
    active && next_wanted < wanted_count &&
      index(source_line, wanted[next_wanted + 1]) != 0 {
      next_wanted++
    }
    END {
      end_ok = end == "__EOF__" ? 1 : end_count == 1
      exit(start_count == 1 && end_ok && next_wanted == wanted_count ? 0 : 1)
    }
  ' "$file" || fail "$label gate order invalid in $file"
}

c_string_define_value() {
  emby_contract_define_symbol="$1"
  awk -v symbol="$emby_contract_define_symbol" '
    $1 == "#define" && $2 == symbol {
      if (match($0, /"[^"]*"$/)) {
        print substr($0, RSTART + 1, RLENGTH - 2)
        found++
      }
    }
    END { exit(found == 1 ? 0 : 1) }
  ' src/emby_fts_rewrite.c
}

c_index_definition_value() {
  emby_readiness_definition_symbol="$1"
  emby_readiness_name_symbol="$2"
  emby_readiness_index_name="$3"
  awk -v definition_symbol="$emby_readiness_definition_symbol" \
      -v name_symbol="$emby_readiness_name_symbol" \
      -v index_name="$emby_readiness_index_name" '
    $1 == "#define" && $2 == definition_symbol {
      active = 1
      found++
      next
    }
    active {
      line = $0
      gsub(name_symbol, "\"" index_name "\"", line)
      while (match(line, /"[^"]*"/)) {
        printf "%s", substr(line, RSTART + 1, RLENGTH - 2)
        line = substr(line, RSTART + RLENGTH)
      }
      if ($0 !~ /\\[[:space:]]*$/) active = 0
    }
    END { exit(found == 1 && !active ? 0 : 1) }
  ' src/emby_fts_rewrite.c
}

emby_production_index_ddl() {
  emby_readiness_index_name="$1"
  awk -v index_name="$emby_readiness_index_name" '
    $0 == "    _EMBY_INDEXES=(" {
      active = 1
      array_count++
      next
    }
    active && /^[[:space:]]*\)/ {
      active = 0
      next
    }
    active && /^[[:space:]]*"CREATE (UNIQUE )?INDEX / {
      line = $0
      sub(/^[[:space:]]*"/, "", line)
      sub(/"[[:space:]]*$/, "", line)
      if (index(line, " " index_name " ") != 0) {
        print line
        found++
      }
    }
    END { exit(array_count == 1 && found == 1 ? 0 : 1) }
  ' scripts/optimize_media_servers.sh
}

emby_sqlite_master_index_definition() {
  emby_readiness_production_ddl="$1"
  printf '%s\n%s\n%s\n' \
    'CREATE TABLE MediaItems (SeriesPresentationUniqueKey, PresentationUniqueKey, DateCreated, Id, UserDataKeyId, Type);' \
    "$emby_readiness_production_ddl" \
    "SELECT sql FROM sqlite_master WHERE type='index';" \
    | sqlite3 -batch -noheader :memory:
}

canonicalize_emby_production_index_ddl() {
  sed -E \
    -e 's/^CREATE ((UNIQUE )?INDEX) IF NOT EXISTS /CREATE \1 /' \
    -e 's/;$//'
}

check_emby_readiness_index_definition() {
  emby_readiness_name_symbol="$1"
  emby_readiness_definition_symbol="$2"

  if ! emby_readiness_index_name="$(c_string_define_value "$emby_readiness_name_symbol")"; then
    fail "Emby readiness index name macro missing or ambiguous: $emby_readiness_name_symbol"
  fi
  if ! emby_readiness_expected="$(c_index_definition_value \
    "$emby_readiness_definition_symbol" \
    "$emby_readiness_name_symbol" \
    "$emby_readiness_index_name")"; then
    fail "Emby readiness index definition macro missing or ambiguous for $emby_readiness_index_name: $emby_readiness_definition_symbol"
  fi
  if ! emby_readiness_production_ddl="$(emby_production_index_ddl "$emby_readiness_index_name")"; then
    fail "Emby readiness production DDL missing or ambiguous for index: $emby_readiness_index_name"
  fi

  if [ "$emby_readiness_sqlite_available" -eq 1 ]; then
    if ! emby_readiness_actual="$(emby_sqlite_master_index_definition \
      "$emby_readiness_production_ddl" 2>&1)"; then
      printf 'production DDL: %s\n' "$emby_readiness_production_ddl" >&2
      printf 'sqlite3 output: %s\n' "$emby_readiness_actual" >&2
      fail "Emby readiness production DDL failed SQLite round-trip: $emby_readiness_index_name"
    fi
  else
    emby_readiness_actual="$(printf '%s\n' "$emby_readiness_production_ddl" \
      | canonicalize_emby_production_index_ddl)"
  fi

  if [ "$emby_readiness_expected" != "$emby_readiness_actual" ]; then
    printf 'readiness macro %s: %s\n' \
      "$emby_readiness_definition_symbol" "$emby_readiness_expected" >&2
    printf 'production sqlite_master.sql for %s: %s\n' \
      "$emby_readiness_index_name" "$emby_readiness_actual" >&2
    fail "Emby readiness index definition drift: $emby_readiness_index_name"
  fi
}

check_emby_readiness_index_definitions() {
  if command -v sqlite3 >/dev/null 2>&1; then
    emby_readiness_sqlite_available=1
  else
    emby_readiness_sqlite_available=0
    printf '%s\n' \
      'WARNING: sqlite3 unavailable; checking Emby readiness definitions with strict production-DDL canonicalization' >&2
  fi

  check_emby_readiness_index_definition \
    EMBY_LATEST_INDEX_NAME \
    EMBY_LATEST_INDEX_DEFINITION
  check_emby_readiness_index_definition \
    EMBY_LATEST_EPISODES_DCN_GK_INDEX_NAME \
    EMBY_LATEST_EPISODES_DCN_GK_INDEX_DEFINITION
  check_emby_readiness_index_definition \
    EMBY_LATEST_MOVIES_INDEX_NAME \
    EMBY_LATEST_MOVIES_INDEX_DEFINITION
  check_emby_readiness_index_definition \
    EMBY_LATEST_MOVIES_PUK_DC_INDEX_NAME \
    EMBY_LATEST_MOVIES_PUK_DC_INDEX_DEFINITION
  check_emby_readiness_index_definition \
    EMBY_LATEST_MIXED_DCN_GK_INDEX_NAME \
    EMBY_LATEST_MIXED_DCN_GK_INDEX_DEFINITION
  check_emby_readiness_index_definition \
    EMBY_LATEST_MIXED_GK_DC_INDEX_NAME \
    EMBY_LATEST_MIXED_GK_DC_INDEX_DEFINITION
}

emby_latest_template_value() {
  emby_contract_template_symbol="$1"
  awk -v symbol="$emby_contract_template_symbol" '
    $0 ~ "^static const char " symbol "\\[\\] =" {
      active = 1
      found++
    }
    active {
      line = $0
      while (match(line, /"[^"]*"/)) {
        printf "%s", substr(line, RSTART + 1, RLENGTH - 2)
        line = substr(line, RSTART + RLENGTH)
      }
      if ($0 ~ /;[[:space:]]*$/) active = 0
    }
    END { exit(found == 1 && !active ? 0 : 1) }
  ' src/emby_fts_rewrite.c
}

emby_assemble_latest_candidate() {
  emby_contract_prefix="$1"
  shift
  emby_contract_piece=0
  emby_contract_output=
  for emby_contract_slot in "$@"; do
    if ! emby_contract_literal="$(emby_latest_template_value \
      "${emby_contract_prefix}_TPL_${emby_contract_piece}")"; then
      fail "Emby Latest template missing or ambiguous: ${emby_contract_prefix}_TPL_${emby_contract_piece}"
    fi
    emby_contract_output="${emby_contract_output}${emby_contract_literal}"
    if [ "$emby_contract_slot" != '__NONE__' ]; then
      emby_contract_output="${emby_contract_output}${emby_contract_slot}"
    fi
    emby_contract_piece=$((emby_contract_piece + 1))
  done
  printf '%s' "$emby_contract_output"
}

emby_require_fixed_count() {
  local emby_contract_label emby_contract_text emby_contract_needle
  local emby_contract_expected emby_contract_actual
  emby_contract_label="$1"
  emby_contract_text="$2"
  emby_contract_needle="$3"
  emby_contract_expected="$4"
  emby_contract_actual="$(printf '%s' "$emby_contract_text" | \
    grep -Fo -- "$emby_contract_needle" | wc -l | tr -d ' ' || true)"
  [ "$emby_contract_actual" = "$emby_contract_expected" ] || \
    fail "$emby_contract_label count drift: token=$emby_contract_needle observed=$emby_contract_actual expected=$emby_contract_expected"
}

emby_require_fixture_bytes() {
  emby_contract_label="$1"
  emby_contract_candidate="$2"
  emby_contract_fixture="$3"
  emby_contract_expected="$(sed -n '1p' "$emby_contract_fixture")"
  [ "$emby_contract_candidate" = "$emby_contract_expected" ] || \
    fail "$emby_contract_label assembled candidate diverged from tracked fixture"
}

normalize_emby_latest_sql() {
  tr '\r\n\t' '   ' | sed -E \
    -e 's/[[:space:]]+/ /g' \
    -e 's/[[:space:]]*([(),=<>])[[:space:]]*/\1/g' \
    -e 's/^ //; s/[[:space:]]*;$//; s/ $//'
}

check_emby_dashboard_latest_sql_contracts() {
  emby_contract_runbook='docs/runbooks/query-measure/families/emby-dashboard.sh'
  emby_contract_ancestors='100,200'
  emby_contract_user='12'
  emby_contract_projection='A.Id '
  emby_contract_mixed_projection='A.type,A.Id,A.IndexNumber,A.Name,A.ParentIndexNumber,A.RunTimeTicks,A.ParentId,A.SeriesName,A.AlbumId,A.SeriesId,A.Images,A.SortIndexNumber,A.SortParentIndexNumber,A.IndexNumberEnd,UserDatas.IsFavorite,UserDatas.Played,UserDatas.PlaybackPositionTicks,UserDatas.AudioStreamIndex,UserDatas.SubtitleStreamIndex '
  emby_contract_fixture_dir='tests/fixtures/emby-fts-rewrite'
  for emby_contract_name in \
    latest-episodes-three-step-literal.sql \
    latest-episodes-three-step-bound.sql \
    latest-movies-three-step-literal.sql \
    latest-movies-three-step-bound.sql \
    latest-mixed-three-step-literal.sql \
    latest-mixed-three-step-user-bound.sql \
    latest-mixed-three-step-limit-bound.sql \
    latest-mixed-three-step-both-bound.sql
  do
    [ -r "$emby_contract_fixture_dir/$emby_contract_name" ] || \
      fail "Emby Latest tracked fixture missing: $emby_contract_fixture_dir/$emby_contract_name"
  done

  emby_contract_episodes_source='with WithAncestors AS (SELECT itemid FROM AncestorIds2 WHERE AncestorId in (100,200) )select A.Id from mediaitems A left join UserDatas on A.UserDataKeyId=UserDatas.UserDataKeyId And UserDatas.UserId=12 where A.Type=8 AND Coalesce(UserDatas.played, 0)=0 AND A.Id in WithAncestors Group by coalesce(A.SeriesPresentationUniqueKey, A.PresentationUniqueKey) ORDER BY MAX(A.DateCreated) DESC LIMIT ?'
  emby_contract_movies_source='with WithAncestors AS (SELECT itemid FROM AncestorIds2 WHERE AncestorId in (100,200) )select A.Id from mediaitems A left join UserDatas on A.UserDataKeyId=UserDatas.UserDataKeyId And UserDatas.UserId=12 where A.Type=5 AND Coalesce(UserDatas.played, 0)=0 AND A.Id in WithAncestors Group by A.PresentationUniqueKey ORDER BY A.DateCreated DESC LIMIT ?'
  emby_contract_mixed_source='with WithAncestors AS (SELECT itemid FROM AncestorIds2 WHERE AncestorId in (100,200) )select A.type,A.Id,A.IndexNumber,A.Name,A.ParentIndexNumber,A.RunTimeTicks,A.ParentId,A.SeriesName,A.AlbumId,A.SeriesId,A.Images,A.SortIndexNumber,A.SortParentIndexNumber,A.IndexNumberEnd,UserDatas.IsFavorite,UserDatas.Played,UserDatas.PlaybackPositionTicks,UserDatas.AudioStreamIndex,UserDatas.SubtitleStreamIndex from mediaitems A left join UserDatas on A.UserDataKeyId=UserDatas.UserDataKeyId And UserDatas.UserId=12 where A.Type in (8,5) AND Coalesce(UserDatas.played, 0)=0 AND A.Id in WithAncestors Group by coalesce(A.SeriesPresentationUniqueKey, A.PresentationUniqueKey) ORDER BY MAX(A.DateCreated) DESC LIMIT ?'
  emby_contract_episodes_source="$(printf '%s' "$emby_contract_episodes_source" | normalize_emby_latest_sql)"
  emby_contract_movies_source="$(printf '%s' "$emby_contract_movies_source" | normalize_emby_latest_sql)"
  emby_contract_mixed_source="$(printf '%s' "$emby_contract_mixed_source" | normalize_emby_latest_sql)"
  emby_contract_episodes_prefix="${emby_contract_episodes_source%?}"
  emby_contract_movies_prefix="${emby_contract_movies_source%?}"
  emby_contract_mixed_prefix="${emby_contract_mixed_source%?}"
  emby_contract_mixed_user_source="$(printf '%s' "$emby_contract_mixed_source" | sed 's/UserDatas[.]UserId=12/UserDatas.UserId=?/')"
  emby_contract_mixed_before_user="${emby_contract_mixed_user_source%%\?*}"
  emby_contract_mixed_after_user="${emby_contract_mixed_user_source#*\?}"
  emby_contract_mixed_between="${emby_contract_mixed_after_user%?}"
  emby_contract_mixed_between="${emby_contract_mixed_between# }"

  emby_contract_ep_literal="$(emby_assemble_latest_candidate EMBY_EPISODES_LATEST_LITERAL \
    "$emby_contract_ancestors" "$emby_contract_user" 16 16 16 "$emby_contract_user" \
    16 "$emby_contract_user" 16 "$emby_contract_projection" "$emby_contract_user" 16)"
  emby_contract_ep_bound="$(emby_assemble_latest_candidate EMBY_EPISODES_LATEST_BOUND \
    '?' "$emby_contract_ancestors" "$emby_contract_user" "$emby_contract_user" \
    "$emby_contract_user" "$emby_contract_projection" "$emby_contract_user" \
    "$emby_contract_episodes_prefix" __NONE__)"
  emby_contract_mv_literal="$(emby_assemble_latest_candidate EMBY_MOVIES_LATEST_LITERAL \
    "$emby_contract_ancestors" "$emby_contract_user" 16 16 16 "$emby_contract_user" \
    16 "$emby_contract_user" 16 "$emby_contract_projection" "$emby_contract_user" 16)"
  emby_contract_mv_bound="$(emby_assemble_latest_candidate EMBY_MOVIES_LATEST_BOUND \
    '?' "$emby_contract_ancestors" "$emby_contract_user" "$emby_contract_user" \
    "$emby_contract_user" "$emby_contract_projection" "$emby_contract_user" \
    "$emby_contract_movies_prefix" __NONE__)"
  emby_contract_mx_literal="$(emby_assemble_latest_candidate EMBY_MIXED_LATEST_LITERAL \
    "$emby_contract_ancestors" "$emby_contract_user" 3 3 3 "$emby_contract_user" \
    3 "$emby_contract_user" 3 "$emby_contract_mixed_projection" "$emby_contract_user" 3)"
  emby_contract_mx_user_bound="$(emby_assemble_latest_candidate EMBY_MIXED_LATEST_USER_BOUND \
    '?' "$emby_contract_ancestors" 3 3 3 3 3 "$emby_contract_mixed_projection" 3)"
  emby_contract_mx_limit_bound="$(emby_assemble_latest_candidate EMBY_MIXED_LATEST_LIMIT_BOUND \
    "$emby_contract_user" '?' "$emby_contract_ancestors" "$emby_contract_mixed_projection" \
    "$emby_contract_mixed_prefix" __NONE__)"
  emby_contract_mx_both_bound="$(emby_assemble_latest_candidate EMBY_MIXED_LATEST_BOTH_BOUND \
    '?' '?' "$emby_contract_ancestors" "$emby_contract_mixed_projection" \
    "$emby_contract_mixed_before_user" "$emby_contract_mixed_between" __NONE__)"

  emby_contract_hash_actual="$(sed -n '1p' "$emby_contract_fixture_dir/latest-movies-three-step-literal.sql" | tr -d '\n' | sha256sum | awk '{print $1}')"
  [ "$emby_contract_hash_actual" = '69e7407d4d5244414e216485bcb7b477c0564de0444155341b9f6c72cc076fe8' ] || \
    fail "movies Latest literal fixture payload SHA-256 drift: observed=$emby_contract_hash_actual expected=69e7407d4d5244414e216485bcb7b477c0564de0444155341b9f6c72cc076fe8"

  emby_require_fixture_bytes 'Episodes Latest literal' "$emby_contract_ep_literal" "$emby_contract_fixture_dir/latest-episodes-three-step-literal.sql"
  emby_require_fixture_bytes 'Episodes Latest bound' "$emby_contract_ep_bound" "$emby_contract_fixture_dir/latest-episodes-three-step-bound.sql"
  emby_require_fixture_bytes 'movies Latest literal' "$emby_contract_mv_literal" "$emby_contract_fixture_dir/latest-movies-three-step-literal.sql"
  emby_require_fixture_bytes 'movies Latest bound' "$emby_contract_mv_bound" "$emby_contract_fixture_dir/latest-movies-three-step-bound.sql"
  emby_require_fixture_bytes 'mixed Latest literal' "$emby_contract_mx_literal" "$emby_contract_fixture_dir/latest-mixed-three-step-literal.sql"
  emby_require_fixture_bytes 'mixed Latest user-bound' "$emby_contract_mx_user_bound" "$emby_contract_fixture_dir/latest-mixed-three-step-user-bound.sql"
  emby_require_fixture_bytes 'mixed Latest limit-bound' "$emby_contract_mx_limit_bound" "$emby_contract_fixture_dir/latest-mixed-three-step-limit-bound.sql"
  emby_require_fixture_bytes 'mixed Latest both-bound' "$emby_contract_mx_both_bound" "$emby_contract_fixture_dir/latest-mixed-three-step-both-bound.sql"

  for emby_contract_hash_row in \
    'latest-episodes-three-step-literal.sql|4de3aa4a053a3fb1bbf6c16b5b842fc461d1138657437a2ab13254edf48bdac8|Episodes' \
    'latest-mixed-three-step-literal.sql|e97d2257a2d3c0f6943a70ed7393c7a48019273d4e46f32ef6325a1c6f90456c|mixed'
  do
    IFS='|' read -r emby_contract_hash_fixture emby_contract_hash_expected emby_contract_hash_family <<EOF
$emby_contract_hash_row
EOF
    emby_contract_hash_actual="$(sed -n '1p' "$emby_contract_fixture_dir/$emby_contract_hash_fixture" | tr -d '\n' | sha256sum | awk '{print $1}')"
    [ "$emby_contract_hash_actual" = "$emby_contract_hash_expected" ] || \
      fail "$emby_contract_hash_family Latest literal fixture payload SHA-256 drift: observed=$emby_contract_hash_actual expected=$emby_contract_hash_expected"
  done

  for emby_contract_row in \
    'ep_literal|idx_dshadow_emby_latest_episodes_dcn_gk|idx_dshadow_emby_latest_gk_dc' \
    'ep_bound|idx_dshadow_emby_latest_episodes_dcn_gk|idx_dshadow_emby_latest_gk_dc' \
    'mv_literal|idx_dshadow_emby_latest_movies_dcn_puk|idx_dshadow_emby_latest_movies_puk_dc_cover' \
    'mv_bound|idx_dshadow_emby_latest_movies_dcn_puk|idx_dshadow_emby_latest_movies_puk_dc_cover' \
    'mx_literal|idx_dshadow_emby_latest_mixed_dcn_gk|idx_dshadow_emby_latest_mixed_gk_dc' \
    'mx_user_bound|idx_dshadow_emby_latest_mixed_dcn_gk|idx_dshadow_emby_latest_mixed_gk_dc' \
    'mx_limit_bound|idx_dshadow_emby_latest_mixed_dcn_gk|idx_dshadow_emby_latest_mixed_gk_dc' \
    'mx_both_bound|idx_dshadow_emby_latest_mixed_dcn_gk|idx_dshadow_emby_latest_mixed_gk_dc'
  do
    IFS='|' read -r emby_contract_label emby_contract_date_index emby_contract_group_index <<EOF
$emby_contract_row
EOF
    emby_contract_sql=
    eval "emby_contract_sql=\$emby_contract_$emby_contract_label"
    emby_require_fixed_count "$emby_contract_label date index" "$emby_contract_sql" "$emby_contract_date_index" 1
    emby_require_fixed_count "$emby_contract_label group index" "$emby_contract_sql" "$emby_contract_group_index" 1
  done

  for emby_contract_row in \
    'ep_literal|0|0|0' 'mv_literal|0|0|0' 'mx_literal|0|0|0' \
    'ep_bound|1|1|1' 'mv_bound|1|1|1' 'mx_limit_bound|1|1|1' \
    'mx_both_bound|2|1|1' 'mx_user_bound|1|0|0'
  do
    IFS='|' read -r emby_contract_label emby_contract_binds emby_contract_ranges emby_contract_arms <<EOF
$emby_contract_row
EOF
    eval "emby_contract_sql=\$emby_contract_$emby_contract_label"
    emby_require_fixed_count "$emby_contract_label bind" "$emby_contract_sql" '?' "$emby_contract_binds"
    emby_require_fixed_count "$emby_contract_label range" "$emby_contract_sql" 'BETWEEN 1 AND 32' "$emby_contract_ranges"
    emby_require_fixed_count "$emby_contract_label vendor arm" "$emby_contract_sql" 'UNION ALL' "$emby_contract_arms"
  done
  for emby_contract_label in ep_bound mv_bound mx_limit_bound mx_both_bound; do
    eval "emby_contract_sql=\$emby_contract_$emby_contract_label"
    emby_require_fixed_count "$emby_contract_label ranked cap" "$emby_contract_sql" \
      'THEN 32 ELSE 0 END)SELECT' 1
  done

  for emby_contract_family in episodes-latest movies-latest mixed-latest; do
    case "$emby_contract_family" in
      episodes-latest) emby_contract_limit=16; emby_contract_fixture=latest-episodes-three-step-literal.sql ;;
      movies-latest) emby_contract_limit=16; emby_contract_fixture=latest-movies-three-step-literal.sql ;;
      mixed-latest) emby_contract_limit=3; emby_contract_fixture=latest-mixed-three-step-literal.sql ;;
    esac
    emby_contract_runbook_sql="$(bash -c 'REPO_ROOT=$1; . "$2"; DASHBOARD_ANCESTORS=100,200; DASHBOARD_USER_ID=12; DASHBOARD_LIMIT=$3; family_render "$4" candidate' bash "$repo_root" "$emby_contract_runbook" "$emby_contract_limit" "$emby_contract_family")"
    emby_contract_fixture_sql="$(sed -n '1p' "$emby_contract_fixture_dir/$emby_contract_fixture")"
    emby_contract_runbook_projection="$(bash -c '. "$1"; dashboard_projection "$2"' bash "$emby_contract_runbook" "$emby_contract_family")"
    if [ "$emby_contract_family" != mixed-latest ]; then
      emby_contract_fixture_sql="$(printf '%s' "$emby_contract_fixture_sql" | sed "s|SELECT A[.]Id FROM ranked|SELECT ${emby_contract_runbook_projection}FROM ranked|")"
    fi
    [ "$(printf '%s' "$emby_contract_runbook_sql" | normalize_emby_latest_sql)" = "$emby_contract_fixture_sql" ] || \
      fail "Emby $emby_contract_family runbook SQL diverged from tracked literal fixture"
  done
}

legacy_scalar_keys() {
  printf '%s_%s_%s\n' PLEX IMAGE TAG
  printf '%s_%s_%s\n' EMBY IMAGE TAG
  printf '%s_%s\n' ICU VERSION
  printf '%s_%s\n' ICU SHA512
}

reject_legacy_scalar_keys() {
  key_list="$(legacy_scalar_keys)"
  set -- pins .github/workflows build docker-library docker-build-base tools scripts
  for key in $key_list; do
    matches="$(grep -R -n -- "$key" "$@" 2>/dev/null || true)"
    if [ -n "$matches" ]; then
      printf '%s\n' "$matches" >&2
      fail "retired scalar pin reappeared"
    fi
  done
}

pin_file="pins/versions.env"
[ -r "$pin_file" ] || fail "$pin_file not readable"
# shellcheck source=pins/versions.env
. "$pin_file"
reject_legacy_scalar_keys

required_pins='
SQLITE_VERSION
SQLITE_VERSION_DOTTED
SQLITE_AMALG_URL
SQLITE_AMALG_SHA3_256
SQLITE_SRC_URL
SQLITE_SRC_SHA3_256
SQLITE_SOURCE_ID
MIMALLOC_VERSION
MIMALLOC_URL
MIMALLOC_SHA512
CMAKE_VERSION
CMAKE_SHA256_X86_64
CMAKE_SHA256_AARCH64
UBUNTU_TOOLCHAIN_R_TEST_KEY_FINGERPRINT
SQLITE_EXPECTED_CONFIG_COUNT
SQLITE_EXPECTED_DBCONFIG_COUNT
BASEIMAGE_UBUNTU
BASEIMAGE_ALPINE
GENERIC_GLIBC_MAX
'

for key in $required_pins; do
  eval "value=\${${key}-}"
  [ -n "$value" ] || fail "$pin_file missing non-empty $key"
done

printf '%s\n' "$UBUNTU_TOOLCHAIN_R_TEST_KEY_FINGERPRINT" | grep -Eq '^[0-9A-F]{40}$' || \
  fail "$pin_file UBUNTU_TOOLCHAIN_R_TEST_KEY_FINGERPRINT must be 40 uppercase hex characters"

printf '%s\n' "$SQLITE_SOURCE_ID" | \
  grep -Eq '^[0-9]{4}-[0-9]{2}-[0-9]{2}%20[0-9]{2}:[0-9]{2}:[0-9]{2}%20[0-9a-f]{64}$' || \
  fail "$pin_file SQLITE_SOURCE_ID must be an 84-byte SQLite source id with spaces encoded as %20"
sqlite_source_id_decoded="$(printf '%s\n' "$SQLITE_SOURCE_ID" | sed 's/%20/ /g')"
[ "${#sqlite_source_id_decoded}" -eq 84 ] || \
  fail "$pin_file decoded SQLITE_SOURCE_ID must be exactly 84 bytes"

assert_eq() {
  label="$1"
  expected="$2"
  actual="$3"
  [ -n "$actual" ] || fail "$label missing"
  [ "$actual" = "$expected" ] || fail "$label drift: observed=$actual expected=$expected"
}

extract_sqlite_url_version_suffix() {
  label="$1"
  url="$2"
  basename="${url##*/}"
  suffix="${basename%.zip}"
  suffix="${suffix##*-}"
  case "$suffix" in
    ''|*[!0-9]*) fail "$label version suffix is not numeric: observed=$suffix expected=$SQLITE_VERSION" ;;
  esac
  printf '%s\n' "$suffix"
}

assert_eq 'SQLITE_AMALG_URL version suffix' "$SQLITE_VERSION" "$(extract_sqlite_url_version_suffix SQLITE_AMALG_URL "$SQLITE_AMALG_URL")"
assert_eq 'SQLITE_SRC_URL version suffix' "$SQLITE_VERSION" "$(extract_sqlite_url_version_suffix SQLITE_SRC_URL "$SQLITE_SRC_URL")"

extract_build_sh_default() {
  key="$1"
  value="$(sed -n "s/^${key}=\"\${${key}:-\\([^\}]*\\)}\"$/\\1/p" build/Build.sh)"
  [ -n "$value" ] || fail "build/Build.sh missing ${key} default"
  printf '%s\n' "$value"
}

extract_single_int() {
  file="$1"
  pattern="$2"
  label="$3"
  count="$(grep -Ec -- "$pattern" "$file" || true)"
  [ "$count" = "1" ] || fail "$label matched $count lines in $file"
  value="$(grep -E -- "$pattern" "$file" | sed -E "s/$pattern/\\1/")"
  [ -n "$value" ] || fail "$label missing integer in $file"
  printf '%s\n' "$value"
}

extract_single_value() {
  file="$1"
  pattern="$2"
  label="$3"
  count="$(grep -Ec -- "$pattern" "$file" || true)"
  [ "$count" = "1" ] || fail "$label matched $count lines in $file"
  value="$(grep -E -- "$pattern" "$file" | sed -E "s|$pattern|\\1|")"
  [ -n "$value" ] || fail "$label missing value in $file"
  printf '%s\n' "$value"
}

assert_wrapper_pin_default() {
  key="$1"
  needle="${key}=\"\${${key}-\$(pin_default ${key})}\""
  grep -Fq "$needle" build/build_static_sqlite.sh || \
    fail "build/build_static_sqlite.sh does not default $key from pins/versions.env"
}

assert_wrapper_compat_default() {
  key="$1"
  compat_group="$2"
  field="$3"
  needle="${key}=\"\${${key}-\$(compat_group_pin ${compat_group} ${field})}\""
  grep -Fq "$needle" build/build_static_sqlite.sh || \
    fail "build/build_static_sqlite.sh does not default $key from pins/library-compat-groups.tsv"
}

assert_wrapper_build_arg() {
  key="$1"
  needle="--build-arg ${key}=\"\${${key}}\""
  grep -Fq -- "$needle" build/build_static_sqlite.sh || \
    fail "build/build_static_sqlite.sh does not forward $key as a docker build arg"
}

assert_wrapper_library_build_arg_absent() {
  key="$1"
  if ! awk -v key="$key" '
    index($0, "DockerLibraryImage") && index($0, "build --rm --no-cache=true") {
      in_library_build = 1
    }
    in_library_build && index($0, "--build-arg " key "=") {
      print
      found = 1
    }
    in_library_build && index($0, "-f docker-library/Dockerfile .") {
      in_library_build = 0
    }
    END {
      exit found ? 1 : 0
    }
  ' build/build_static_sqlite.sh; then
    fail "build/build_static_sqlite.sh forwards $key to docker-library/Dockerfile"
  fi
}

require_workflow_step_no_pattern() {
  file="$1"
  step="$2"
  pattern="$3"
  label="$4"
  step_body="$(awk -v step="$step" '
    /^[[:space:]]+- name: / {
      if (in_step) {
        in_step = 0
      }
      if (index($0, "- name: " step) > 0) {
        in_step = 1
        found = 1
        next
      }
    }
    in_step {
      print
    }
    END {
      if (!found) {
        exit 2
      }
    }
  ' "$file")" || fail "$file missing workflow step: $step"
  if printf '%s\n' "$step_body" | grep -Eq -- "$pattern"; then
    fail "$label contains rejected pattern: $pattern"
  fi
}

require_workflow_step_line() {
  workflow_step_file="$1"
  workflow_step_name="$2"
  workflow_step_expected="$3"
  workflow_step_label="$4"
  workflow_step_body="$(awk -v step="$workflow_step_name" '
    /^[[:space:]]+- name: / {
      if (in_step) {
        in_step = 0
      }
      if (index($0, "- name: " step) > 0) {
        in_step = 1
        found = 1
        next
      }
    }
    in_step { print }
    END { if (!found) exit 2 }
  ' "$workflow_step_file")" || fail "$workflow_step_file missing workflow step: $workflow_step_name"
  workflow_step_line_count="$(printf '%s\n' "$workflow_step_body" | grep -Fxc -- "$workflow_step_expected" || true)"
  assert_eq "$workflow_step_label exact-line count" '1' "$workflow_step_line_count"
}

require_cache_family_topology() {
  cache_file="$1"
  cache_build_step="$2"
  cache_export_step="$3"
  cache_label="$4"
  require_workflow_step_line \
    "$cache_file" \
    "$cache_build_step" \
    '            --cache-from type=registry,ref="${event_cache_ref}" \' \
    "$cache_label event cache import"
  require_workflow_step_line \
    "$cache_file" \
    "$cache_build_step" \
    '            --cache-from type=registry,ref="${baseline_cache_ref}" \' \
    "$cache_label baseline cache import"
  require_workflow_step_line \
    "$cache_file" \
    "$cache_export_step" \
    '            --cache-to type=registry,ref="${event_cache_ref}",mode=max,oci-mediatypes=true,image-manifest=true,compression=zstd \' \
    "$cache_label event-only cache export"
  require_workflow_step_line \
    "$cache_file" \
    "$cache_export_step" \
    "        if: env.CACHE_EXPORT_ENABLED == 'true'" \
    "$cache_label cache event gate"
  require_workflow_step_line \
    "$cache_file" \
    "$cache_export_step" \
    '        continue-on-error: true' \
    "$cache_label cache best-effort policy"
}

compat_group_pin() {
  compat_group="$1"
  field="$2"
  awk -F '\t' -v want_group="$compat_group" -v want_field="$field" '
    NR == 1 {
      for (i = 1; i <= NF; i++) {
        if ($i == want_field) {
          field_index = i
        }
      }
      if (field_index == 0) {
        printf "FATAL: missing compat group field: %s\n", want_field > "/dev/stderr"
        exit 2
      }
      next
    }
    $0 ~ /^[[:space:]]*($|#)/ { next }
    $1 == want_group {
      if (value != "") {
        printf "FATAL: duplicate compat group: %s\n", want_group > "/dev/stderr"
        exit 2
      }
      value = $field_index
    }
    END {
      if (value == "") {
        printf "FATAL: missing compat group: %s\n", want_group > "/dev/stderr"
        exit 1
      }
      print value
    }
  ' pins/library-compat-groups.tsv
}

for key in \
  SQLITE_AMALG_URL \
  SQLITE_AMALG_SHA3_256 \
  SQLITE_SRC_URL \
  SQLITE_SRC_SHA3_256 \
  SQLITE_SOURCE_ID \
  MIMALLOC_VERSION \
  MIMALLOC_URL \
  MIMALLOC_SHA512
do
  assert_wrapper_pin_default "$key"
done

reject_line build/build_static_sqlite.sh 'CMAKE_VERSION="${CMAKE_VERSION-$(pin_default CMAKE_VERSION)}"'
reject_line build/build_static_sqlite.sh 'CMAKE_SHA256_X86_64="${CMAKE_SHA256_X86_64-$(pin_default CMAKE_SHA256_X86_64)}"'
reject_line build/build_static_sqlite.sh 'CMAKE_SHA256_AARCH64="${CMAKE_SHA256_AARCH64-$(pin_default CMAKE_SHA256_AARCH64)}"'
for key in CMAKE_VERSION CMAKE_SHA256_X86_64 CMAKE_SHA256_AARCH64; do
  assert_wrapper_library_build_arg_absent "$key"
done

assert_wrapper_compat_default ICU_SOURCE_VERSION icu69 icu_source_version
assert_wrapper_compat_default ICU_SOURCE_SHA512 icu69 icu_source_sha512

require_line build/build_static_sqlite.sh 'pins_file="${script_dir}/../pins/versions.env"'
require_line build/build_static_sqlite.sh 'compat_groups_file="${script_dir}/../pins/library-compat-groups.tsv"'
require_line .github/workflows/sqlite-build.yml '        run: grep -E '\''^[A-Za-z_][A-Za-z0-9_]*='\'' pins/versions.env >> "$GITHUB_ENV"'

load_step_count="$(grep -Fc "run: grep -E '^[A-Za-z_][A-Za-z0-9_]*=' pins/versions.env >> \"\$GITHUB_ENV\"" .github/workflows/sqlite-build.yml)"
assert_eq '.github/workflows/sqlite-build.yml Load version pins step count' '6' "$load_step_count"

top_env_pins="$(awk '
  /^env:/ { in_env=1; next }
  /^jobs:/ { in_env=0 }
  in_env && /^[[:space:]]+[A-Z_]+:/ { print }
' .github/workflows/sqlite-build.yml | grep -E 'SQLITE_|MIMALLOC_|ICU_|(PLEX|EMBY)_.*TAG' || true)"
[ -z "$top_env_pins" ] || fail ".github/workflows/sqlite-build.yml keeps pin keys in top-level env: $top_env_pins"

assert_eq 'build/Build.sh MIMALLOC_VERSION' "$MIMALLOC_VERSION" "$(extract_build_sh_default MIMALLOC_VERSION)"
assert_eq 'build/Build.sh MIMALLOC_URL' "$MIMALLOC_URL" "$(extract_build_sh_default MIMALLOC_URL)"
assert_eq 'build/Build.sh MIMALLOC_SHA512' "$MIMALLOC_SHA512" "$(extract_build_sh_default MIMALLOC_SHA512)"

build_sorterref="$(extract_single_int \
  build/Build.sh \
  '^[[:space:]]*-DSQLITE_DEFAULT_SORTERREF_SIZE=([0-9]+)([[:space:]]*\\)?$' \
  'build/Build.sh SQLITE_DEFAULT_SORTERREF_SIZE')"
build_pmasz="$(extract_single_int \
  build/Build.sh \
  '^[[:space:]]*-DSQLITE_SORTER_PMASZ=([0-9]+)([[:space:]]*\\)?$' \
  'build/Build.sh SQLITE_SORTER_PMASZ')"
rt_sorterref="$(extract_single_int \
  src/auto_extension.c \
  '^[[:space:]]*int[[:space:]]+cfg_rc[[:space:]]*=[[:space:]]*sqlite3_config\(SQLITE_CONFIG_SORTERREF_SIZE,[[:space:]]*([0-9]+)\);$' \
  'src/auto_extension.c SQLITE_CONFIG_SORTERREF_SIZE')"
rt_pmasz="$(extract_single_int \
  src/auto_extension.c \
  '^[[:space:]]*int[[:space:]]+pmasz_rc[[:space:]]*=[[:space:]]*sqlite3_config\(SQLITE_CONFIG_PMASZ,[[:space:]]*([0-9]+)\);$' \
  'src/auto_extension.c SQLITE_CONFIG_PMASZ')"

assert_eq 'SORTERREF compile<->runtime alignment' "$build_sorterref" "$rt_sorterref"
assert_eq 'PMASZ compile<->runtime alignment' "$build_pmasz" "$rt_pmasz"

reject_pattern scripts/optimize_media_servers.sh 'versions[.]env'
require_line scripts/optimize_media_servers.sh "    local expected_source_id=\"${sqlite_source_id_decoded}\""
require_line tools/lsio-mod/render-lsio-mod-baked-pins.sh 'versions_env="${RENDER_LSIO_MOD_VERSIONS_ENV:-pins/versions.env}"'
require_line tools/lsio-mod/render-lsio-mod-baked-pins.sh '  plex_source_id_new="${encoded_source_id//%20/ }"'
reject_pattern lsio-mods/plex/root-fs/etc/s6-overlay/s6-rc.d/init-mod-sqlite3-plexpatch/run "source_id_new='[0-9]{4}-[0-9]{2}-[0-9]{2}[[:space:]][0-9]{2}:[0-9]{2}:[0-9]{2}[[:space:]][0-9a-f]{64}'"

source_id_wrapper_arg_count="$(grep -Fc -- '--build-arg SQLITE_SOURCE_ID="${SQLITE_SOURCE_ID}"' build/build_static_sqlite.sh || true)"
assert_eq 'build/build_static_sqlite.sh SQLITE_SOURCE_ID build-arg count' '2' "$source_id_wrapper_arg_count"
require_line build/Build.sh 'SQLITE_SOURCE_ID="${SQLITE_SOURCE_ID:-}"'
require_line build/Build.sh '  rc = prepare(db, "SELECT sqlite_source_id()", -1, &stmt, NULL);'
require_line build/Build.sh '  -DSQLITE_STAT4_SAMPLES=64 \'
require_pattern build/Build.sh 'strcmp[(]actual_source_id, expected_source_id[)]' 'fresh-library source-id pin comparison'
require_line docker-library/Dockerfile 'ARG SQLITE_SOURCE_ID'
require_line docker-library/Dockerfile '    SQLITE_SOURCE_ID="$SQLITE_SOURCE_ID" \'

require_line scripts/optimize_media_servers.sh '        "CREATE INDEX IF NOT EXISTS idx_dshadow_emby_latest_gk_dc ON MediaItems (coalesce(SeriesPresentationUniqueKey, PresentationUniqueKey), DateCreated DESC, Id, UserDataKeyId) WHERE Type = 8;"'
require_line scripts/optimize_media_servers.sh '        "CREATE INDEX IF NOT EXISTS idx_dshadow_emby_latest_episodes_dcn_gk ON MediaItems ((DateCreated IS NULL), DateCreated DESC, coalesce(SeriesPresentationUniqueKey, PresentationUniqueKey), Id, UserDataKeyId) WHERE Type = 8;"'
require_line scripts/optimize_media_servers.sh '        "CREATE INDEX IF NOT EXISTS idx_dshadow_taggings_tag_id_metadata_item_id ON taggings (tag_id, metadata_item_id);"'
require_line scripts/optimize_media_servers.sh '        "CREATE INDEX IF NOT EXISTS idx_dshadow_metadata_items_guid_nocase ON metadata_items (guid COLLATE NOCASE);"'
require_line scripts/optimize_media_servers.sh '        "CREATE INDEX IF NOT EXISTS idx_dshadow_metadata_item_views_account_grandparent_guid ON metadata_item_views (account_id, grandparent_guid);"'
require_line scripts/optimize_media_servers.sh '        "CREATE INDEX IF NOT EXISTS idx_dshadow_metadata_items_section_id_type ON metadata_items (library_section_id, id, metadata_type);"'
require_line scripts/optimize_media_servers.sh '        "idx_dshadow_taggings_tag_id_metadata_item_id"'
require_line scripts/optimize_media_servers.sh '        "idx_dshadow_metadata_items_guid_nocase"'
require_line scripts/optimize_media_servers.sh '        "idx_dshadow_metadata_item_views_account_grandparent_guid"'
require_line scripts/optimize_media_servers.sh '        "idx_dshadow_metadata_items_section_id_type"'
require_line src/emby_fts_rewrite.c '#define EMBY_LATEST_INDEX_NAME "idx_dshadow_emby_latest_gk_dc"'
require_line src/emby_fts_rewrite.c '#define EMBY_LATEST_EPISODES_DCN_GK_INDEX_NAME "idx_dshadow_emby_latest_episodes_dcn_gk"'
require_line src/emby_fts_rewrite.c "#define EMBY_LATEST_INDEX_DEFINITION \\"
require_line src/emby_fts_rewrite.c '    " ON MediaItems (coalesce(SeriesPresentationUniqueKey, PresentationUniqueKey), DateCreated DESC, Id, UserDataKeyId) WHERE Type = 8"'
require_line src/emby_fts_rewrite.c "#define EMBY_LATEST_EPISODES_DCN_GK_INDEX_DEFINITION \\"
require_line src/emby_fts_rewrite.c '    " ON MediaItems ((DateCreated IS NULL), DateCreated DESC, coalesce(SeriesPresentationUniqueKey, PresentationUniqueKey), Id, UserDataKeyId) WHERE Type = 8"'
require_line src/emby_fts_rewrite.c "        \"AND name='\" EMBY_LATEST_INDEX_NAME \"' \""
require_line src/emby_fts_rewrite.c "        \"AND name='\" EMBY_LATEST_EPISODES_DCN_GK_INDEX_NAME \"' \""
require_line src/emby_fts_rewrite.c '        "AND sql='\''" EMBY_LATEST_INDEX_DEFINITION "'\'') "'
require_line src/emby_fts_rewrite.c '        "AND sql='\''" EMBY_LATEST_EPISODES_DCN_GK_INDEX_DEFINITION "'\'')";'
require_line scripts/optimize_media_servers.sh '        "CREATE INDEX IF NOT EXISTS idx_dshadow_emby_latest_movies_dcn_puk ON MediaItems ((DateCreated IS NULL), DateCreated DESC, PresentationUniqueKey, Id, UserDataKeyId) WHERE Type = 5;"'
require_line scripts/optimize_media_servers.sh '        "CREATE INDEX IF NOT EXISTS idx_dshadow_emby_latest_movies_puk_dc_cover ON MediaItems (PresentationUniqueKey, DateCreated, Id, UserDataKeyId) WHERE Type = 5;"'
require_line scripts/optimize_media_servers.sh '        "CREATE INDEX IF NOT EXISTS idx_dshadow_emby_latest_mixed_dcn_gk ON MediaItems ((DateCreated IS NULL), DateCreated DESC, coalesce(SeriesPresentationUniqueKey, PresentationUniqueKey), Id, UserDataKeyId) WHERE Type IN (8,5);"'
require_line scripts/optimize_media_servers.sh '        "CREATE INDEX IF NOT EXISTS idx_dshadow_emby_latest_mixed_gk_dc ON MediaItems (coalesce(SeriesPresentationUniqueKey, PresentationUniqueKey), DateCreated DESC, Id, UserDataKeyId) WHERE Type IN (8,5);"'
require_line src/emby_fts_rewrite.c '#define EMBY_LATEST_MOVIES_INDEX_NAME "idx_dshadow_emby_latest_movies_dcn_puk"'
require_line src/emby_fts_rewrite.c '#define EMBY_LATEST_MOVIES_PUK_DC_INDEX_NAME "idx_dshadow_emby_latest_movies_puk_dc_cover"'
require_line src/emby_fts_rewrite.c "#define EMBY_LATEST_MOVIES_INDEX_DEFINITION \\"
require_line src/emby_fts_rewrite.c '    " ON MediaItems ((DateCreated IS NULL), DateCreated DESC, PresentationUniqueKey, Id, UserDataKeyId) WHERE Type = 5"'
require_line src/emby_fts_rewrite.c "#define EMBY_LATEST_MOVIES_PUK_DC_INDEX_DEFINITION \\"
require_line src/emby_fts_rewrite.c '    " ON MediaItems (PresentationUniqueKey, DateCreated, Id, UserDataKeyId) WHERE Type = 5"'
require_line src/emby_fts_rewrite.c "        \"AND name='\" EMBY_LATEST_MOVIES_INDEX_NAME \"' \""
require_line src/emby_fts_rewrite.c "        \"AND name='\" EMBY_LATEST_MOVIES_PUK_DC_INDEX_NAME \"' \""
require_line src/emby_fts_rewrite.c '        "AND sql='\''" EMBY_LATEST_MOVIES_INDEX_DEFINITION "'\'') "'
require_line src/emby_fts_rewrite.c '        "AND sql='\''" EMBY_LATEST_MOVIES_PUK_DC_INDEX_DEFINITION "'\'')";'
require_line src/emby_fts_rewrite.c '#define EMBY_LATEST_MIXED_DCN_GK_INDEX_NAME "idx_dshadow_emby_latest_mixed_dcn_gk"'
require_line src/emby_fts_rewrite.c '#define EMBY_LATEST_MIXED_GK_DC_INDEX_NAME "idx_dshadow_emby_latest_mixed_gk_dc"'
require_line src/emby_fts_rewrite.c "#define EMBY_LATEST_MIXED_DCN_GK_INDEX_DEFINITION \\"
require_line src/emby_fts_rewrite.c '    " ON MediaItems ((DateCreated IS NULL), DateCreated DESC, coalesce(SeriesPresentationUniqueKey, PresentationUniqueKey), Id, UserDataKeyId) WHERE Type IN (8,5)"'
require_line src/emby_fts_rewrite.c "#define EMBY_LATEST_MIXED_GK_DC_INDEX_DEFINITION \\"
require_line src/emby_fts_rewrite.c '    " ON MediaItems (coalesce(SeriesPresentationUniqueKey, PresentationUniqueKey), DateCreated DESC, Id, UserDataKeyId) WHERE Type IN (8,5)"'
check_emby_readiness_index_definitions
require_line src/plex_fts_rewrite.c '#define PLEX_TAG_INDEX_NAME "idx_dshadow_taggings_tag_id_metadata_item_id"'
require_line src/plex_fts_rewrite.c '#define PLEX_ONDECK_INDEX_NAME "idx_dshadow_metadata_item_views_account_grandparent_guid"'
require_line src/rewrite_modes.h '#define OBS_REWRITE_MODE_CATALOG(X) \'
require_line src/rewrite_modes.h '    X(PLEX_FTS, "plex", "fts+tag_type", "plex_fts_rewrite", 0) \'
require_line src/rewrite_modes.h '    X(PLEX_GUID_LIKE, "plex", "guid+like-null", "plex_fts_rewrite", 0) \'
require_line src/rewrite_modes.h '    X(PLEX_TAGGINGS, "plex", "taggings+membership", "plex_fts_rewrite", 1) \'
require_line src/rewrite_modes.h '    X(PLEX_ONDECK, "plex", "ondeck", "plex_fts_rewrite", 1) \'
require_line src/rewrite_modes.h '    X(PLEX_APP_ANALYZE, "plex", "analyze+stats_reload", "plex_fts_rewrite", 0) \'
require_line src/rewrite_modes.h '    X(EMBY_FTS, "emby", "fts+membership", "emby_fts_rewrite", 0) \'
require_line src/rewrite_modes.h '    X(EMBY_BROWSE, "emby", "fanout+browse", "emby_fts_rewrite", 0) \'
require_line src/rewrite_modes.h '    X(EMBY_FAVORITES, "emby", "fanout+favorites", "emby_fts_rewrite", 0) \'
require_line src/rewrite_modes.h '    X(EMBY_LINKS_SEARCH, "emby", "fanout+links_search", "emby_fts_rewrite", 0) \'
require_line src/rewrite_modes.h '    X(EMBY_PEOPLE, "emby", "fanout+people", "emby_fts_rewrite", 0) \'
require_line src/rewrite_modes.h '    X(EMBY_RESUME, "emby", "fanout+resume", "emby_fts_rewrite", 0) \'
require_line src/rewrite_modes.h '    X(EMBY_RESUME_SIMPLE, "emby", "fanout+resume_simple", "emby_fts_rewrite", 0) \'
require_line src/rewrite_modes.h '    X(EMBY_SIMILAR, "emby", "fanout+similar", "emby_fts_rewrite", 0) \'
require_line src/rewrite_modes.h '    X(EMBY_EPISODES_LATEST, "emby", "dashboard+episodes_latest", "emby_fts_rewrite", 1) \'
require_line src/rewrite_modes.h '    X(EMBY_MOVIES_LATEST, "emby", "dashboard+movies_latest", "emby_fts_rewrite", 1) \'
require_line src/rewrite_modes.h '    X(EMBY_MIXED_LATEST, "emby", "dashboard+mixed_latest", "emby_fts_rewrite", 1) \'
require_line src/rewrite_modes.h '    X(EMBY_PERSON_LIST, "emby", "fanout+person_list", "emby_fts_rewrite", 0) \'
require_line src/rewrite_modes.h '    X(EMBY_FTS_ALL_WORDS, "emby", "fts+all_words", "emby_fts_rewrite", 0)'
require_line src/rewrite_modes.h 'typedef int32_t obs_rewrite_mode;'
require_line src/rewrite_modes.h '    OBS_MODE_NONE = 0,'
require_line src/rewrite_modes.h '    OBS_MODE_COUNT'
awk '
  /^    X\(/ {
    rows++
    row = $0
    sub(/^    X\(/, "", row)
    suffix = row
    sub(/,.*/, "", suffix)
    split($0, quoted, "\"")
    wire = quoted[4]
    suffix_seen[suffix]++
    wire_seen[wire]++
    if ($0 ~ /, 1\)( \\)?$/) eligible[suffix]++
  }
  END {
    if (rows != 18) exit 1
    for (suffix in suffix_seen) {
      if (suffix_seen[suffix] != 1) exit 1
      suffix_count++
    }
    for (wire in wire_seen) {
      if (wire_seen[wire] != 1) exit 1
      wire_count++
    }
    for (suffix in eligible) eligible_count++
    if (suffix_count != 18 || wire_count != 18 || eligible_count != 5) exit 1
    if (!eligible["PLEX_TAGGINGS"] || !eligible["PLEX_ONDECK"] ||
        !eligible["EMBY_EPISODES_LATEST"] ||
        !eligible["EMBY_MOVIES_LATEST"] ||
        !eligible["EMBY_MIXED_LATEST"]) exit 1
  }
' src/rewrite_modes.h || fail 'rewrite mode catalogue cardinality, uniqueness, or eligibility invalid'

for emby_contract_arity in \
  'emby_build_pieces|4' \
  'emby_match_episodes_latest|4' \
  'emby_match_movies_latest|4' \
  'emby_match_mixed_latest|4' \
  'emby_find_latest_ancestor_slot|5' \
  'emby_latest_limit_supported|2' \
  'emby_parse_trailing_integer_or_parameter|4' \
  'emby_latest_bind_slots_valid|5' \
  'emby_accept_latest_candidate|2' \
  'emby_projection_has_rejected_ident|2' \
  'emby_projection_column_count|3' \
  'emby_count_bytes|2' \
  'emby_slow_rewrite_prepare|13'
do
  IFS='|' read -r emby_contract_function emby_contract_expected_arity <<EOF
$emby_contract_arity
EOF
  require_active_function_arity src/emby_fts_rewrite.c \
    "$emby_contract_function" "$emby_contract_expected_arity" \
    "Emby Latest helper $emby_contract_function"
done

require_range_token_count src/plex_fts_rewrite.c \
  'static plex_match_result match_tag_membership_query(' \
  'static int plex_expect_bytes(' OBS_MODE_PLEX_TAGGINGS 2 \
  'Plex taggings producer manifest'
require_range_token_count src/plex_fts_rewrite.c \
  'static void plex_log_ondeck_miss(' \
  'static int plex_ondeck_is_per_guid_variant(' OBS_MODE_PLEX_ONDECK 1 \
  'Plex On-Deck miss producer manifest'
require_range_token_count src/plex_fts_rewrite.c \
  'static plex_match_result match_ondeck_query(' \
  'static int plex_prepare_input_lengths(' OBS_MODE_PLEX_ONDECK 2 \
  'Plex On-Deck producer manifest'
for manifest in \
  'OBS_MODE_PLEX_GUID_LIKE 2' \
  'OBS_MODE_PLEX_FTS 2' \
  'OBS_MODE_PLEX_TAGGINGS 2' \
  'OBS_MODE_PLEX_ONDECK 2' \
  'OBS_MODE_PLEX_APP_ANALYZE 2'
do
  set -- $manifest
  require_range_token_count src/plex_fts_rewrite.c \
    '__attribute__((visibility("hidden"))) int plex_fts_rewrite_prepare(' \
    __EOF__ "$1" "$2" "Plex prepare producer manifest $1"
done

require_range_token_count src/emby_fts_rewrite.c \
  'static emby_match_result emby_build_resume_candidate(' \
  'static emby_match_result emby_match_resume(' OBS_MODE_EMBY_RESUME 1 \
  'Emby resume producer manifest'
require_range_token_count src/emby_fts_rewrite.c \
  'static emby_match_result emby_match_favorites(' \
  'static emby_match_result emby_match_browse(' OBS_MODE_EMBY_FAVORITES 1 \
  'Emby favorites producer manifest'
require_range_token_count src/emby_fts_rewrite.c \
  'static emby_match_result emby_match_browse(' \
  'static emby_match_result emby_match_people(' OBS_MODE_EMBY_BROWSE 1 \
  'Emby browse producer manifest'
require_range_token_count src/emby_fts_rewrite.c \
  'static emby_match_result emby_match_people(' \
  'static emby_match_result emby_match_links_search(' OBS_MODE_EMBY_PEOPLE 7 \
  'Emby people producer manifest'
require_range_token_count src/emby_fts_rewrite.c \
  'static emby_match_result emby_match_links_search(' \
  'static emby_match_result emby_match_resume_simple(' OBS_MODE_EMBY_LINKS_SEARCH 19 \
  'Emby links-search producer manifest'
require_range_token_count src/emby_fts_rewrite.c \
  'static emby_match_result emby_match_resume_simple(' \
  'static emby_match_result emby_match_similar(' OBS_MODE_EMBY_RESUME_SIMPLE 1 \
  'Emby resume-simple producer manifest'
require_range_token_count src/emby_fts_rewrite.c \
  'static emby_match_result emby_match_similar(' \
  'static int latest_tail_has_guard(const char *zSql, size_t scan_len, const char *guard) {' \
  OBS_MODE_EMBY_SIMILAR 1 \
  'Emby similar producer manifest'
require_active_range_token_count src/emby_fts_rewrite.c \
  'static emby_match_result emby_match_episodes_latest(' \
  'static emby_match_result emby_match_movies_latest(' \
  OBS_MODE_EMBY_EPISODES_LATEST 12 \
  'Emby Episodes Latest producer manifest'
require_active_range_order src/emby_fts_rewrite.c \
  'static emby_match_result emby_match_episodes_latest(' \
  'static emby_match_result emby_match_movies_latest(' \
  'Emby Episodes Latest literal piece order' \
  'EMBY_EPISODES_LATEST_LITERAL_TPL_0, &l1|EMBY_EPISODES_LATEST_LITERAL_TPL_1, &user_id|EMBY_EPISODES_LATEST_LITERAL_TPL_2, &limit_slot|EMBY_EPISODES_LATEST_LITERAL_TPL_3, &limit_slot|EMBY_EPISODES_LATEST_LITERAL_TPL_4, &limit_slot|EMBY_EPISODES_LATEST_LITERAL_TPL_5, &user_id|EMBY_EPISODES_LATEST_LITERAL_TPL_6, &limit_slot|EMBY_EPISODES_LATEST_LITERAL_TPL_7, &user_id|EMBY_EPISODES_LATEST_LITERAL_TPL_8, &limit_slot|EMBY_EPISODES_LATEST_LITERAL_TPL_9, &projection|EMBY_EPISODES_LATEST_LITERAL_TPL_10, &user_id|EMBY_EPISODES_LATEST_LITERAL_TPL_11, &limit_slot'
require_active_range_order src/emby_fts_rewrite.c \
  'static emby_match_result emby_match_episodes_latest(' \
  'static emby_match_result emby_match_movies_latest(' \
  'Emby Episodes Latest bound piece order' \
  'EMBY_EPISODES_LATEST_BOUND_TPL_0, &limit_slot|EMBY_EPISODES_LATEST_BOUND_TPL_1, &l1|EMBY_EPISODES_LATEST_BOUND_TPL_2, &user_id|EMBY_EPISODES_LATEST_BOUND_TPL_3, &user_id|EMBY_EPISODES_LATEST_BOUND_TPL_4, &user_id|EMBY_EPISODES_LATEST_BOUND_TPL_5, &projection|EMBY_EPISODES_LATEST_BOUND_TPL_6, &user_id|EMBY_EPISODES_LATEST_BOUND_TPL_7, &vendor_before_limit|EMBY_EPISODES_LATEST_BOUND_TPL_8, NULL'
require_active_range_token_count src/emby_fts_rewrite.c \
  'static emby_match_result emby_match_movies_latest(' \
  'static emby_match_result emby_match_mixed_latest(' OBS_MODE_EMBY_MOVIES_LATEST 12 \
  'Emby movies Latest producer manifest'
require_active_range_order src/emby_fts_rewrite.c \
  'static emby_match_result emby_match_movies_latest(' \
  'static emby_match_result emby_match_mixed_latest(' \
  'Emby movies Latest literal piece order' \
  'EMBY_MOVIES_LATEST_LITERAL_TPL_0, &l1|EMBY_MOVIES_LATEST_LITERAL_TPL_1, &user_id|EMBY_MOVIES_LATEST_LITERAL_TPL_2, &limit_slot|EMBY_MOVIES_LATEST_LITERAL_TPL_3, &limit_slot|EMBY_MOVIES_LATEST_LITERAL_TPL_4, &limit_slot|EMBY_MOVIES_LATEST_LITERAL_TPL_5, &user_id|EMBY_MOVIES_LATEST_LITERAL_TPL_6, &limit_slot|EMBY_MOVIES_LATEST_LITERAL_TPL_7, &user_id|EMBY_MOVIES_LATEST_LITERAL_TPL_8, &limit_slot|EMBY_MOVIES_LATEST_LITERAL_TPL_9, &projection|EMBY_MOVIES_LATEST_LITERAL_TPL_10, &user_id|EMBY_MOVIES_LATEST_LITERAL_TPL_11, &limit_slot'
require_active_range_order src/emby_fts_rewrite.c \
  'static emby_match_result emby_match_movies_latest(' \
  'static emby_match_result emby_match_mixed_latest(' \
  'Emby movies Latest bound piece order' \
  'EMBY_MOVIES_LATEST_BOUND_TPL_0, &limit_slot|EMBY_MOVIES_LATEST_BOUND_TPL_1, &l1|EMBY_MOVIES_LATEST_BOUND_TPL_2, &user_id|EMBY_MOVIES_LATEST_BOUND_TPL_3, &user_id|EMBY_MOVIES_LATEST_BOUND_TPL_4, &user_id|EMBY_MOVIES_LATEST_BOUND_TPL_5, &projection|EMBY_MOVIES_LATEST_BOUND_TPL_6, &user_id|EMBY_MOVIES_LATEST_BOUND_TPL_7, &vendor_before_limit|EMBY_MOVIES_LATEST_BOUND_TPL_8, NULL'
require_active_range_token_count src/emby_fts_rewrite.c \
  'static emby_match_result emby_match_mixed_latest(' \
  'static char *emby_build_rewritten_sql(' OBS_MODE_EMBY_MIXED_LATEST 11 \
  'Emby mixed Latest producer manifest'
require_active_range_order src/emby_fts_rewrite.c \
  'static emby_match_result emby_match_mixed_latest(' \
  'static char *emby_build_rewritten_sql(' \
  'Emby mixed Latest literal piece order' \
  'EMBY_MIXED_LATEST_LITERAL_TPL_0, &ancestors|EMBY_MIXED_LATEST_LITERAL_TPL_1, &user_id|EMBY_MIXED_LATEST_LITERAL_TPL_2, &limit_slot|EMBY_MIXED_LATEST_LITERAL_TPL_3, &limit_slot|EMBY_MIXED_LATEST_LITERAL_TPL_4, &limit_slot|EMBY_MIXED_LATEST_LITERAL_TPL_5, &user_id|EMBY_MIXED_LATEST_LITERAL_TPL_6, &limit_slot|EMBY_MIXED_LATEST_LITERAL_TPL_7, &user_id|EMBY_MIXED_LATEST_LITERAL_TPL_8, &limit_slot|EMBY_MIXED_LATEST_LITERAL_TPL_9, &projection|EMBY_MIXED_LATEST_LITERAL_TPL_10, &user_id|EMBY_MIXED_LATEST_LITERAL_TPL_11, &limit_slot'
require_active_range_order src/emby_fts_rewrite.c \
  'static emby_match_result emby_match_mixed_latest(' \
  'static char *emby_build_rewritten_sql(' \
  'Emby mixed Latest user-bound piece order' \
  'EMBY_MIXED_LATEST_USER_BOUND_TPL_0, &user_id|EMBY_MIXED_LATEST_USER_BOUND_TPL_1, &ancestors|EMBY_MIXED_LATEST_USER_BOUND_TPL_2, &limit_slot|EMBY_MIXED_LATEST_USER_BOUND_TPL_3, &limit_slot|EMBY_MIXED_LATEST_USER_BOUND_TPL_4, &limit_slot|EMBY_MIXED_LATEST_USER_BOUND_TPL_5, &limit_slot|EMBY_MIXED_LATEST_USER_BOUND_TPL_6, &limit_slot|EMBY_MIXED_LATEST_USER_BOUND_TPL_7, &projection|EMBY_MIXED_LATEST_USER_BOUND_TPL_8, &limit_slot'
require_active_range_order src/emby_fts_rewrite.c \
  'static emby_match_result emby_match_mixed_latest(' \
  'static char *emby_build_rewritten_sql(' \
  'Emby mixed Latest limit-bound piece order' \
  'EMBY_MIXED_LATEST_LIMIT_BOUND_TPL_0, &user_id|EMBY_MIXED_LATEST_LIMIT_BOUND_TPL_1, &limit_slot|EMBY_MIXED_LATEST_LIMIT_BOUND_TPL_2, &ancestors|EMBY_MIXED_LATEST_LIMIT_BOUND_TPL_3, &projection|EMBY_MIXED_LATEST_LIMIT_BOUND_TPL_4, &vendor_before_limit|EMBY_MIXED_LATEST_LIMIT_BOUND_TPL_5, NULL'
require_active_range_order src/emby_fts_rewrite.c \
  'static emby_match_result emby_match_mixed_latest(' \
  'static char *emby_build_rewritten_sql(' \
  'Emby mixed Latest both-bound piece order' \
  'EMBY_MIXED_LATEST_BOTH_BOUND_TPL_0, &user_id|EMBY_MIXED_LATEST_BOTH_BOUND_TPL_1, &limit_slot|EMBY_MIXED_LATEST_BOTH_BOUND_TPL_2, &ancestors|EMBY_MIXED_LATEST_BOTH_BOUND_TPL_3, &projection|EMBY_MIXED_LATEST_BOTH_BOUND_TPL_4, &vendor_before_user|EMBY_MIXED_LATEST_BOTH_BOUND_TPL_5, &vendor_between_user_and_limit|EMBY_MIXED_LATEST_BOTH_BOUND_TPL_6, NULL'
require_range_token_count src/emby_fts_rewrite.c \
  '__attribute__((visibility("hidden"))) int emby_fts_rewrite_prepare(' \
  __EOF__ OBS_MODE_EMBY_FTS 6 'Emby FTS producer and shadow logger manifest'
require_range_token_count src/emby_fts_rewrite.c \
  'static emby_match_result emby_match_person_list(' \
  'static emby_match_result emby_try_fanout_matchers(' OBS_MODE_EMBY_PERSON_LIST 7 \
  'Emby person-list producer manifest'
require_range_token_count src/emby_fts_rewrite.c \
  'static int emby_try_wrap_prepare(' \
  'static int emby_slow_rewrite_prepare(' OBS_MODE_EMBY_FTS_ALL_WORDS 6 \
  'Emby all-words wrap skip-reason manifest'
require_range_token_count src/emby_fts_rewrite.c \
  'static int emby_slow_rewrite_prepare(' \
  'static int probe_existing_function(sqlite3 *db, int *exists) {' \
  OBS_MODE_EMBY_FTS_ALL_WORDS 1 \
  'Emby all-words wrap mode constant manifest'
plex_mode_token_count="$(c_active_source src/plex_fts_rewrite.c | grep -Eo 'OBS_MODE_PLEX_[A-Z_]+' | wc -l | tr -d ' ')"
emby_mode_token_count="$(c_active_source src/emby_fts_rewrite.c | grep -Eo 'OBS_MODE_EMBY_[A-Z_]+' | wc -l | tr -d ' ')"
assert_eq 'Plex producer token total' 15 "$plex_mode_token_count"
assert_eq 'Emby producer token total' 86 "$emby_mode_token_count"

raw_mode_wire_ere='"(fts[+]tag_type|guid[+]like-null|taggings[+]membership|ondeck|analyze[+]stats_reload|fts[+]membership|fanout[+]browse|fanout[+]favorites|fanout[+]links_search|fanout[+]people|fanout[+]resume|fanout[+]resume_simple|fanout[+]similar|dashboard[+]episodes_latest|dashboard[+]movies_latest|dashboard[+]mixed_latest|fanout[+]person_list|fts[+]all_words)"'
for file in \
  src/auto_extension.c \
  src/emby_fts_rewrite.c \
  src/fts_lex.c \
  src/observability.c \
  src/plex_fts_rewrite.c \
  src/runtime_optimize.c \
  src/slow_query_tracker.c
do
  reject_pattern "$file" "$raw_mode_wire_ere"
done
reject_pattern src/observability.c 'OBS_APPLIED_|OBS_INDEX_MISSING_MODE_COUNT|obs_applied_mode_index|obs_index_missing_slot'
reject_pattern src/plex_fts_rewrite.c 'PLEX_MODE_|const char \*mode'
reject_pattern src/emby_fts_rewrite.c 'const char \*mode|candidate[-.]>mode[[:space:]]*=[[:space:]]*"'
reject_pattern src/observability.h 'const char \*mode'

require_line src/observability.c '        obs_logf("observability",'
require_line src/observability.c '            "event=obs_mode_unregistered mode_id=%" PRId32 " site=%s",'
require_range_order src/observability.c \
  'static void obs_log_verified_rewrite(' \
  '__attribute__((visibility("hidden"))) SQLITE_API void obs_log_rewrite_skipped(' \
  'verified rewrite mode validation' \
  'if (obs_is_disabled()) return;' \
  'metadata = obs_rewrite_mode_lookup(mode, site);' \
  'state = obs_connection_state_get(db, 1);' \
  '&state->applied_counts[mode_index]' \
  'corr_result = obs_corr_set_observe(corr_set, corr);' \
  'sample_label = obs_sample_label(count, corr_result);'
require_range_order src/observability.c \
  '__attribute__((visibility("hidden"))) SQLITE_API void obs_log_rewrite_miss(' \
  'static void obs_emit_rewrite_applied(' \
  'rewrite miss validation order' \
  'if (obs_is_disabled()) return;' \
  'reason_name = obs_miss_reason_name(reason);' \
  'if (!reason_name) return;' \
  'metadata = obs_rewrite_mode_lookup(mode, "rewrite_miss");' \
  '&g_miss_counts[(unsigned int)reason][mode_index]' \
  'obs_corr_set_observe(&g_miss_shape_set, key)' \
  'sample_label = obs_sample_label(count, observed);'
require_range_order src/observability.c \
  '__attribute__((visibility("hidden"))) SQLITE_API void obs_log_index_missing(' \
  'static uint64_t obs_mix_string(uint64_t hash, const char *value) {' \
  'index-missing validation and admission order' \
  'if (obs_is_disabled()) return;' \
  'metadata = obs_rewrite_mode_lookup(mode, "index_missing");' \
  'if (!metadata) return;' \
  'if (metadata->index_missing_eligible == 0) return;' \
  '&g_index_missing_counts[mode_index]' \
  'sample_label = obs_sample_label(count, OBS_CORR_UNAVAILABLE);'
require_range_order src/observability.c \
  '__attribute__((visibility("hidden"))) SQLITE_API void obs_log_rewrite_skipped(' \
  'static void obs_decode_open_flags(int flags, char *buf, size_t n) {' \
  'rewrite skipped validation order' \
  'if (obs_is_disabled()) return;' \
  'metadata = obs_rewrite_mode_lookup(mode, "rewrite_skipped");' \
  'if (!metadata) return;' \
  'obs_logf(' \
  'metadata->target, reason, metadata->mode, (void *)db'

require_line tests/abi_obsolete_config_ops_test.sh '  cp "${repo_root}/src/observability.h" "${tmpdir}/observability.h"'
require_line tests/abi_obsolete_config_ops_test.sh '  cp "${repo_root}/src/rewrite_modes.h" "${tmpdir}/rewrite_modes.h"'
require_line docs/runbooks/query-measure/families/plex-guid-like.sh '  grep -Fx '\''    X(PLEX_GUID_LIKE, "plex", "guid+like-null", "plex_fts_rewrite", 0) \'\'' "${REPO_ROOT}/src/rewrite_modes.h" >/dev/null || die '\''Plex GUID LIKE mode catalogue contract drifted'\'''
require_line docs/runbooks/query-measure/families/emby-fanout.sh '  grep -Fx '\''    X(EMBY_RESUME, "emby", "fanout+resume", "emby_fts_rewrite", 0) \'\'' "${REPO_ROOT}/src/rewrite_modes.h" >/dev/null || die '\''Emby resume mode catalogue contract drifted'\'''
require_line docs/runbooks/query-measure/families/emby-fanout.sh '  grep -Fx '\''    X(EMBY_RESUME_SIMPLE, "emby", "fanout+resume_simple", "emby_fts_rewrite", 0) \'\'' "${REPO_ROOT}/src/rewrite_modes.h" >/dev/null || die '\''Emby resume-simple mode catalogue contract drifted'\'''
require_line docs/runbooks/query-measure/families/emby-search.sh '  grep -Fx '\''    X(EMBY_PEOPLE, "emby", "fanout+people", "emby_fts_rewrite", 0) \'\'' "${REPO_ROOT}/src/rewrite_modes.h" >/dev/null || die '\''Emby People mode catalogue contract drifted'\'''
require_line docs/runbooks/query-measure/families/emby-search.sh '  grep -Fx '\''    X(EMBY_LINKS_SEARCH, "emby", "fanout+links_search", "emby_fts_rewrite", 0) \'\'' "${REPO_ROOT}/src/rewrite_modes.h" >/dev/null || die '\''Emby links-search mode catalogue contract drifted'\'''
require_line docs/runbooks/query-measure/families/emby-dashboard.sh '  grep -Fx '\''    X(EMBY_EPISODES_LATEST, "emby", "dashboard+episodes_latest", "emby_fts_rewrite", 1) \'\'' "${REPO_ROOT}/src/rewrite_modes.h" >/dev/null || die '\''Emby Episodes Latest mode catalogue contract drifted'\'''
require_line docs/runbooks/query-measure/families/emby-dashboard.sh '  grep -Fx '\''    X(EMBY_MOVIES_LATEST, "emby", "dashboard+movies_latest", "emby_fts_rewrite", 1) \'\'' "${REPO_ROOT}/src/rewrite_modes.h" >/dev/null || die '\''Emby movies Latest mode catalogue contract drifted'\'''
require_line docs/runbooks/query-measure/families/emby-dashboard.sh '  grep -Fx '\''    X(EMBY_MIXED_LATEST, "emby", "dashboard+mixed_latest", "emby_fts_rewrite", 1)'\'' "${REPO_ROOT}/src/rewrite_modes.h" >/dev/null || die '\''Emby mixed Latest mode catalogue contract drifted'\'''
check_emby_dashboard_latest_sql_contracts
reject_line docs/runbooks/query-measure/families/plex-guid-like.sh '  grep -F '\''#define PLEX_MODE_GUID_LIKE "guid+like-null"'\'' "$source" >/dev/null || die '\''Plex GUID LIKE mode source contract drifted'\'''
reject_pattern docs/runbooks/query-measure/families/emby-fanout.sh 'for _mode in.*fanout[+]resume'
reject_pattern docs/runbooks/query-measure/families/emby-search.sh 'for _mode in.*fanout[+]people'
reject_pattern docs/runbooks/query-measure/families/emby-dashboard.sh 'candidate->mode'
require_nearby_line \
  src/plex_fts_rewrite.c \
  '    const char *value = getenv("SQLITE3_DISABLE_PLEX_GUID_LIKE_REWRITE");' \
  '        (value && strcmp(value, "0") == 0) ? 1 : 0,' \
  'Plex GUID LIKE rewrite literal-0 opt-in'
require_nearby_line \
  src/plex_fts_rewrite.c \
  '    const char *value = getenv("SQLITE3_DISABLE_PLEX_APP_ANALYZE_REWRITE");' \
  '        (value && strcmp(value, "0") == 0) ? 1 : 0,' \
  'Plex app ANALYZE rewrite literal-0 opt-in'
require_nearby_line \
  src/plex_fts_rewrite.c \
  '    const char *value = getenv("SQLITE3_DISABLE_PLEX_TAGGINGS_REWRITE");' \
  '        (value && strcmp(value, "1") == 0) ? 0 : 1,' \
  'Plex taggings rewrite literal-1 opt-out'
require_nearby_line \
  src/emby_fts_rewrite.c \
  '    const char *value = getenv("SQLITE3_DISABLE_EMBY_FANOUT_REWRITE");' \
  '        (value && strcmp(value, "1") == 0) ? 0 : 1,' \
  'Emby fan-out rewrite literal-1 opt-out'
require_nearby_line \
  src/emby_fts_rewrite.c \
  '    const char *value = getenv("SQLITE3_DISABLE_EMBY_PERSON_LIST_REWRITE");' \
  '        (value && strcmp(value, "1") == 0) ? 0 : 1,' \
  'Emby person-list rewrite literal-1 opt-out'
require_line docs/env-vars.md '| `SQLITE3_DISABLE_PLEX_GUID_LIKE_REWRITE` | kill-switch | Control the Plex GUID LIKE NULL-pattern guard rewrite. | GUID LIKE rewrite disabled. | opt-in | Literal `0` enables the rewrite. | Unset, literal `1`, and any other value disable the rewrite. | Plex-ICU only. | Cached once per process. Independent of FTS and `SQLITE3_DISABLE_AUTOPRAGMA`; build or verification failure prepares original SQL. |'
require_line docs/env-vars.md '| `SQLITE3_DISABLE_PLEX_APP_ANALYZE_REWRITE` | kill-switch | Control the Plex app ANALYZE stats-reload rewrite. | App ANALYZE rewrite disabled. | opt-in | Literal `0` enables the rewrite of a bare `ANALYZE` or `ANALYZE main` on the Plex library DB to `ANALYZE main.sqlite_stat4`. | Unset, literal `1`, and any other value disable the rewrite. | Plex-ICU only. | Cached once per process. Independent of FTS and `SQLITE3_DISABLE_AUTOPRAGMA`. Fails open at prepare: a missing `sqlite_stat4` table or rewrite failure prepares the original SQL. Runtime optimize statements are never rewritten. Bare `ANALYZE` stays native when a database is attached at prepare. Enable only after the shadow census in `docs/architecture/rewrite-engine.md`. |'
require_line docs/env-vars.md '| `SQLITE3_DISABLE_PLEX_TAGGINGS_REWRITE` | kill-switch | Control the Plex taggings-membership rewrite. | Taggings rewrite enabled in the Plex-ICU build. | opt-out | Literal `1` disables the rewrite. | Unset, literal `0`, and any other value enable the rewrite. | Plex-ICU only. | Cached once per process. Independent of FTS and `SQLITE3_DISABLE_AUTOPRAGMA`; missing taggings index or rewrite failure prepares original SQL. |'
require_line docs/env-vars.md '| `SQLITE3_DISABLE_EMBY_FANOUT_REWRITE` | kill-switch | Control Emby fan-out rewrites: Browse-by-name, Favorites-first, the complex-resume ancestor-EXISTS splice and complex-resume watched/progress conjunct, resume-simple, Similar-items, People, Studios, Type-29, and links-search. | Fan-out rewrites enabled. | opt-out | Literal `1` disables the fan-out rewrites. | Unset, literal `0`, and any other value enable the fan-out rewrites. | Both variants; runtime-gated by target DB basename. | Cached once per process. Independent of FTS, dashboard, and `SQLITE3_DISABLE_AUTOPRAGMA`. |'
require_line docs/env-vars.md '| `SQLITE3_DISABLE_EMBY_PERSON_LIST_REWRITE` | kill-switch | Control the Emby person-list rewrite: the person-items list whose ancestor and linked-item membership arms become correlated EXISTS probes. | Person-list rewrite enabled. | opt-out | Literal `1` disables the rewrite. | Unset, literal `0`, and any other value enable the rewrite. | Both variants; runtime-gated by target DB basename. | Cached once per process. Independent of FTS, fan-out, dashboard, and `SQLITE3_DISABLE_AUTOPRAGMA`; mode is `fanout+person_list`. |'
require_line CLAUDE.md '  `SQLITE3_DISABLE_PLEX_GUID_LIKE_REWRITE` (GUID LIKE NULL guard) enables on'
require_line CLAUDE.md '  literal `0`; unset, literal `1`, and every other value disable. It fails open'
require_line CLAUDE.md '  `SQLITE3_DISABLE_PLEX_APP_ANALYZE_REWRITE` (bare `ANALYZE` or `ANALYZE main`'
require_line CLAUDE.md '  `0`; unset, literal `1`, and every other value disable. It fails open at'
require_line CLAUDE.md '  Keep Plex taggings rewrite opt-out (default-on in the Plex/ICU build): literal'
require_line CLAUDE.md '  `SQLITE3_DISABLE_PLEX_TAGGINGS_REWRITE=1` disables; unset, literal `0`, and'
require_line CLAUDE.md '  value enable. Keep Emby fan-out rewrite'
require_line CLAUDE.md '  (`SQLITE3_DISABLE_EMBY_FANOUT_REWRITE`) opt-out (default-on in the Emby build):'
require_line CLAUDE.md '  literal `1` disables; unset, literal `0`, and every other value enable. Keep'
require_line CLAUDE.md '  Keep the Emby person-list rewrite opt-out (default-on in the Emby build):'
require_line CLAUDE.md '  literal SQLITE3_DISABLE_EMBY_PERSON_LIST_REWRITE=1 disables; unset, literal 0,'
require_line CLAUDE.md '  and every other value enable. It fails open and is independent of'
require_line CLAUDE.md '  SQLITE3_DISABLE_AUTOPRAGMA and the other Emby knobs.'
require_nearby_line \
  src/observability.c \
  '    const char *stmt_sampling = getenv("SQLITE3_DISABLE_STMT_TRACE_SAMPLING");' \
  '        (stmt_sampling && strcmp(stmt_sampling, "1") == 0) ? 1 : 0,' \
  'STMT trace sampling literal-1 override'
require_nearby_line \
  src/observability.c \
  '    const char *applied_sql = getenv("SQLITE3_DISABLE_REWRITE_APPLIED_SQL");' \
  '        (applied_sql && strcmp(applied_sql, "1") == 0) ? 1 : 0,' \
  'rewrite-applied SQL literal-1 suppression'
require_line docs/env-vars.md '| `SQLITE3_DISABLE_REWRITE_APPLIED_SQL` | kill-switch | Omit SQL text from sampled `rewrite_applied` records. | Source and rewritten SQL text included on `sample=first`, `sample=periodic`, and `sample=new` records. | opt-out | Literal `1` omits `source_sql` and rewritten `sql` while retaining counters and correlation keys. | Unset, literal `0`, and any other value keep both SQL text fields. | generic and Plex-ICU shared libraries. | Cached once per process. Subordinate to `SQLITE3_DISABLE_OBSERVABILITY=1`; it does not gate rewrites. |'
require_line docs/env-vars.md '| `SQLITE3_DISABLE_STMT_TRACE_SAMPLING` | kill-switch | Disable sampling for explicitly enabled STMT trace. | Enabled STMT trace logs the first callback, each bounded first-seen `corr` shape, and every 1024th callback per connection. | opt-out | Literal `1` logs every enabled STMT callback. | Unset, literal `0`, and any other value retain `sample=first`, `sample=periodic`, and `sample=new` hybrid sampling. | generic and Plex-ICU shared libraries. | Cached once per process. Never enables STMT trace; `SQLITE3_DISABLE_STMT_TRACE=0` and observability enabled are still required. |'
require_pattern CLAUDE.md 'SQLITE3_DISABLE_REWRITE_APPLIED_SQL=1' 'CLAUDE rewrite-applied SQL knob'
require_pattern CLAUDE.md 'SQLITE3_DISABLE_STMT_TRACE_SAMPLING=1' 'CLAUDE STMT sampling knob'
require_line CLAUDE.md '  mimalloc dependency layers above all 19 project `COPY` lines; keep the'
require_line CLAUDE.md '- Keep `src/rewrite_modes.h` as the only rewrite-mode catalogue. Producers pass'
require_pattern CLAUDE.md 'Applied counters remain per connection' 'CLAUDE applied counter lifetime'
require_pattern CLAUDE.md 'miss and index-missing counters remain process-global' 'CLAUDE global counter lifetimes'
require_pattern CLAUDE.md 'Only Plex taggings' 'CLAUDE index-missing admission set'

plex_icu_source_version="$(compat_group_pin icu69 icu_source_version)"
plex_icu_source_sha512="$(compat_group_pin icu69 icu_source_sha512)"
generic_icu_source_version="$(compat_group_pin generic icu_source_version)"
generic_icu_source_sha512="$(compat_group_pin generic icu_source_sha512)"
[ "$plex_icu_source_version" != "-" ] || fail "icu69 missing ICU source version"
[ "$plex_icu_source_sha512" != "-" ] || fail "icu69 missing ICU source SHA512"
[ "$generic_icu_source_version" = "-" ] || fail "generic compat group must not carry ICU source version"
[ "$generic_icu_source_sha512" = "-" ] || fail "generic compat group must not carry ICU source SHA512"

for key in ICU_SOURCE_VERSION ICU_SOURCE_SHA512 MIMALLOC_VERSION MIMALLOC_URL MIMALLOC_SHA512; do
  require_line docker-library/Dockerfile "ARG $key"
  reject_pattern docker-library/Dockerfile "^ARG ${key}="
done
reject_pattern .github/workflows/sqlite-build.yml '--build-arg ICU_(VERSION|SHA512)='
for key in CMAKE_VERSION CMAKE_SHA256_X86_64 CMAKE_SHA256_AARCH64; do
  require_line docker-build-base/Dockerfile "ARG $key"
  reject_pattern docker-build-base/Dockerfile "^ARG ${key}="
  reject_pattern docker-library/Dockerfile "^ARG ${key}$"
  reject_pattern docker-library/Dockerfile "$key"
done
require_line docker-build-base/Dockerfile 'ARG BASEIMAGE_UBUNTU'
require_line docker-build-base/Dockerfile 'FROM ${BASEIMAGE_UBUNTU}'
require_line docker-build-base/Dockerfile 'ARG UBUNTU_TOOLCHAIN_R_TEST_KEY_FINGERPRINT'
require_pattern docker-build-base/Dockerfile 'COPY ubuntu-toolchain-r-test[.]asc' 'vendored toolchain key copy'
require_pattern docker-build-base/Dockerfile 'https://ppa[.]launchpadcontent[.]net/ubuntu-toolchain-r/test/ubuntu' 'direct toolchain PPA URL'
require_pattern docker-build-base/Dockerfile 'bionic' 'bionic PPA codename'
require_pattern docker-build-base/Dockerfile 'openssl' 'OpenSSL package/smoke'
require_pattern docker-build-base/Dockerfile '345bd227155241c08ab64f6a3e34ec2b1b590f4b9c98087dfef0d7e70dbe578b' 'OpenSSL SHA3 smoke hash'
reject_pattern docker-build-base/Dockerfile 'add-apt-repository|apt-key|keyserver|launchpad[.]net/api|software-properties-common|apt-transport-https'

for key in BASEIMAGE_UBUNTU CMAKE_VERSION CMAKE_SHA256_X86_64 CMAKE_SHA256_AARCH64; do
  require_pattern .github/workflows/base.yml "\\$\\{${key}\\}" ".github/workflows/base.yml $key reference"
  require_line build/base_image_ref.sh ": \"\${${key}:?missing pin ${key}}\""
  require_line build/base_image_ref.sh "  printf '%s' \"\${${key}}\""
done
require_line build/base_image_ref.sh '  cat "${repo_root}/docker-build-base/Dockerfile"'
require_line build/base_image_ref.sh '  cat "${repo_root}/docker-build-base/ubuntu-toolchain-r-test.asc"'

require_line .github/workflows/base.yml '        run: grep -E '\''^[A-Za-z_][A-Za-z0-9_]*='\'' pins/versions.env >> "$GITHUB_ENV"'
require_pattern .github/workflows/base.yml 'build/base_image_ref[.]sh' 'base ref script call'
require_pattern .github/workflows/base.yml 'docker/setup-buildx-action@d7f5e7f509e45cec5c76c4d5afdd7de93d0b3df5' 'pinned setup-buildx action'
require_pattern .github/workflows/base.yml 'docker buildx imagetools inspect "\$\{base_ref\}"|docker buildx imagetools inspect "\$\{BASE_REF\}"' 'base image inspect'
require_pattern .github/workflows/base.yml 'provenance=false' 'base build provenance disable'
require_pattern .github/workflows/base.yml 'docker buildx imagetools create' 'base manifest publish'
require_pattern .github/workflows/base.yml 'ghcr[.]io/darthshadow/sqlite3-build-base@sha256:<digest>|ghcr[.]io/darthshadow/sqlite3-build-base@%s|ghcr\[.\]io/darthshadow/sqlite3-build-base@sha256:' 'resolved base digest output'
require_line .github/workflows/base.yml '            --build-arg CMAKE_VERSION="${CMAKE_VERSION}" \'
require_line .github/workflows/base.yml '            --build-arg CMAKE_SHA256_X86_64="${CMAKE_SHA256_X86_64}" \'
require_line .github/workflows/base.yml '            --build-arg CMAKE_SHA256_AARCH64="${CMAKE_SHA256_AARCH64}" \'
require_line .github/workflows/base.yml '            --build-arg UBUNTU_TOOLCHAIN_R_TEST_KEY_FINGERPRINT="${UBUNTU_TOOLCHAIN_R_TEST_KEY_FINGERPRINT}" \'

require_pattern .github/workflows/sqlite-build.yml 'docker/setup-buildx-action@d7f5e7f509e45cec5c76c4d5afdd7de93d0b3df5' 'main workflow setup-buildx action'
require_pattern .github/workflows/sqlite-build.yml 'docker buildx build --load' 'main workflow buildx local load'
require_workflow_step_line \
  .github/workflows/sqlite-build.yml \
  'Custom adapter guard' \
  '        run: bash tests/check_custom_adapter_guard.sh' \
  'custom adapter guard invocation'
require_line .github/workflows/sqlite-build.yml "  group: \${{ github.workflow }}-\${{ github.event_name == 'pull_request' && format('pr-{0}', github.event.pull_request.number) || github.ref || github.run_id }}"
require_line .github/workflows/sqlite-build.yml "  cancel-in-progress: \${{ !startsWith(github.ref, 'refs/tags/') }}"
reject_line .github/workflows/sqlite-build.yml '  CACHE_EVENT_NAME: baseline'
reject_pattern .github/workflows/sqlite-build.yml '--cache-to type=registry,ref="\$\{baseline_cache_ref\}"'
reject_pattern .github/workflows/sqlite-build.yml 'type=gha'
require_line .github/workflows/sqlite-build.yml "  CACHE_EVENT_NAME: \${{ github.event_name == 'pull_request' && format('pr-{0}', github.event.pull_request.number) || 'baseline' }}"
require_line .github/workflows/sqlite-build.yml "  CACHE_EXPORT_ENABLED: \${{ (github.event_name == 'push' && github.ref == 'refs/heads/main' && github.repository == 'darthshadow/sqlite3-builds') || (github.event_name == 'pull_request' && github.event.pull_request.head.repo.full_name == github.repository) }}"
require_line .github/workflows/sqlite-build.yml "        if: env.CACHE_EXPORT_ENABLED == 'true'"
require_line .github/workflows/sqlite-build.yml '          cache_scope="sqlite3-cli-${{ matrix.march }}-${{ runner.arch }}"'
require_line .github/workflows/sqlite-build.yml '          cache_scope="sqlite3-library-generic-${{ matrix.march }}-${{ runner.arch }}"'
require_line .github/workflows/sqlite-build.yml '          cache_scope="sqlite3-library-plex-${{ matrix.march }}-${{ runner.arch }}"'
cli_scope_count="$(grep -Fc 'cache_scope="sqlite3-cli-${{ matrix.march }}-${{ runner.arch }}"' .github/workflows/sqlite-build.yml || true)"
assert_eq '.github/workflows/sqlite-build.yml CLI cache scope count' '2' "$cli_scope_count"
generic_scope_count="$(grep -Fc 'cache_scope="sqlite3-library-generic-${{ matrix.march }}-${{ runner.arch }}"' .github/workflows/sqlite-build.yml || true)"
assert_eq '.github/workflows/sqlite-build.yml generic cache scope count' '2' "$generic_scope_count"
plex_scope_count="$(grep -Fc 'cache_scope="sqlite3-library-plex-${{ matrix.march }}-${{ runner.arch }}"' .github/workflows/sqlite-build.yml || true)"
assert_eq '.github/workflows/sqlite-build.yml Plex cache scope count' '2' "$plex_scope_count"
baseline_ref_count="$(grep -Fc 'baseline_cache_ref="ghcr.io/${owner_lc}/sqlite3-build-cache:${cache_scope}-baseline"' .github/workflows/sqlite-build.yml || true)"
assert_eq '.github/workflows/sqlite-build.yml baseline cache ref count' '3' "$baseline_ref_count"
event_ref_count="$(grep -Fc 'event_cache_ref="ghcr.io/${owner_lc}/sqlite3-build-cache:${cache_scope}-${CACHE_EVENT_NAME}"' .github/workflows/sqlite-build.yml || true)"
assert_eq '.github/workflows/sqlite-build.yml event cache ref count' '6' "$event_ref_count"
event_import_count="$(grep -Fc '            --cache-from type=registry,ref="${event_cache_ref}" \' .github/workflows/sqlite-build.yml || true)"
assert_eq '.github/workflows/sqlite-build.yml event cache import count' '3' "$event_import_count"
baseline_import_count="$(grep -Fc '            --cache-from type=registry,ref="${baseline_cache_ref}" \' .github/workflows/sqlite-build.yml || true)"
assert_eq '.github/workflows/sqlite-build.yml baseline cache import count' '3' "$baseline_import_count"
cache_import_total_count="$(grep -Fc -- '--cache-from ' .github/workflows/sqlite-build.yml || true)"
assert_eq '.github/workflows/sqlite-build.yml total cache import count' '6' "$cache_import_total_count"
event_export_count="$(grep -Fc '            --cache-to type=registry,ref="${event_cache_ref}",mode=max,oci-mediatypes=true,image-manifest=true,compression=zstd \' .github/workflows/sqlite-build.yml || true)"
assert_eq '.github/workflows/sqlite-build.yml event cache export count' '3' "$event_export_count"
cache_export_total_count="$(grep -Fc -- '--cache-to ' .github/workflows/sqlite-build.yml || true)"
assert_eq '.github/workflows/sqlite-build.yml total cache export count' '3' "$cache_export_total_count"
best_effort_export_count="$(grep -Fc '        continue-on-error: true' .github/workflows/sqlite-build.yml || true)"
assert_eq '.github/workflows/sqlite-build.yml best-effort cache export count' '3' "$best_effort_export_count"
require_cache_family_topology \
  .github/workflows/sqlite-build.yml \
  'Build sqlite CLI' \
  'Export sqlite CLI build cache' \
  'CLI'
require_cache_family_topology \
  .github/workflows/sqlite-build.yml \
  'Build sqlite library' \
  'Export sqlite generic library build cache' \
  'generic'
require_cache_family_topology \
  .github/workflows/sqlite-build.yml \
  'Build sqlite Plex library' \
  'Export sqlite Plex library build cache' \
  'Plex'
for step in \
  'Build sqlite library' \
  'Export sqlite generic library build cache' \
  'Build sqlite Plex library' \
  'Export sqlite Plex library build cache'
do
  require_workflow_step_line \
    .github/workflows/sqlite-build.yml \
    "$step" \
    '            --build-arg SQLITE_SOURCE_ID="${SQLITE_SOURCE_ID}" \' \
    "$step SQLITE_SOURCE_ID build arg"
done
require_pattern .github/workflows/sqlite-build.yml '--build-arg BASE_IMAGE="\$\{BASE_IMAGE\}"' 'library BASE_IMAGE build arg'
require_pattern .github/workflows/sqlite-build.yml '--build-arg BASEIMAGE_ALPINE="\$\{BASEIMAGE_ALPINE\}"' 'library BASEIMAGE_ALPINE build arg'
reject_pattern .github/workflows/sqlite-build.yml 'sudo docker build|--platform'
for step in 'Build sqlite library' 'Build sqlite Plex library'; do
  require_workflow_step_no_pattern \
    .github/workflows/sqlite-build.yml \
    "$step" \
    '--build-arg CMAKE_(VERSION|SHA256_X86_64|SHA256_AARCH64)=' \
    "$step"
done
reject_pattern .github/workflows/sqlite-build.yml 'env\.(PLEX|EMBY)_.*TAG'
reject_pattern .github/workflows/sqlite-build.yml '\$(PLEX|EMBY)_.*TAG'
reject_pattern tools/ci/mod-bake-smoke.sh '(PLEX|EMBY)_.*TAG'
require_pattern tools/lsio-mod/render-lsio-mod-baked-pins.sh "printf '# baked-pins schema=4\\\\n'" 'schema-v4 render comment'
require_pattern tools/lsio-mod/render-lsio-mod-baked-pins.sh "printf 'meta[|]4[|]release_tag[|]%s[|]generated_at[|]%s\\\\n'" 'schema-v4 meta render'
require_line lsio-mods/shared/cont-init-fragments/manifest-parser.sh '    plex\|plex_pms:pristine|plex\|plex_pms:patched|plex\|plex_pms:source-id-patched|plex\|plex_scanner:pristine|plex\|plex_scanner:patched) return 0 ;;'
require_line lsio-mods/shared/cont-init-fragments/selector.sh '    plex\|plex_pms:pristine|plex\|plex_pms:patched|plex\|plex_pms:source-id-patched) printf '\''%s\n'\'' "plex_pms" ;;'
require_line tools/lsio-mod/render-lsio-mod-baked-pins.sh '    plex\|plex_pms:pristine|plex\|plex_pms:patched|plex\|plex_scanner:pristine|plex\|plex_scanner:patched) return 0 ;;'
require_line tools/lsio-mod/render-lsio-mod-baked-pins.sh '      for role in plex_pms:pristine plex_pms:patched plex_scanner:pristine plex_scanner:patched; do'
require_line tools/lsio-mod/render-lsio-mod-baked-pins.sh '  if ! plex_patch_populate_pms_tmp "$derived_pms_tmp" "$input_path" "$source_id_offset" "$plex_source_id_new" "${pms_sites[@]}"; then'
require_line tools/lsio-mod/render-lsio-mod-baked-pins.sh '          printf '\''%s\n'\'' "${detect_line[$server_id|$arch|plex_pms:source-id-patched]}"'
require_line tools/ci/mod-bake-smoke.sh '  if ! docker run --rm --entrypoint cat "$image" "$path" > "$output"; then'
require_line tools/ci/mod-bake-smoke.sh '      plex_pms_render_args+=(--plex-pms-pristine "${server_id}:${arch}:${pms_input}")'
reject_pattern pins/runtime-baselines.tsv '^detect[[:space:]]+plex[[:space:]]+[^[:space:]]+[[:space:]]+[^[:space:]]+[[:space:]]+plex_pms:source-id-patched[[:space:]]'
require_line tools/lsio-mod/stage-lsio-mod.sh 'cp lsio-mods/shared/cont-init-fragments/*.sh "$output_dir/root-fs/opt/sqlite3-lsio-mod/lib/"'
require_line tools/lsio-mod/stage-lsio-mod.sh 'cp "$baked_pins" "$output_dir/root-fs/opt/sqlite3-lsio-mod/baked-pins.txt"'
reject_pattern tools/lsio-mod/stage-lsio-mod.sh '/opt/sqlite3-lsio-mod/pins'
require_line tests/stage_lsio_mod_baked_pins_test.sh 'grep -Fq '\''|plex_pms:source-id-patched|'\'' "$plex_staged/root-fs/opt/sqlite3-lsio-mod/baked-pins.txt" ||'
require_line tests/stage_lsio_mod_baked_pins_test.sh '[ ! -e "$plex_staged/root-fs/opt/sqlite3-lsio-mod/pins" ] ||'
# GitHub runners ship grep, sed, and awk but not ripgrep; a CI-run script that calls it exits 127 or, inside an if condition, silently skips its check.
# The bracketed [g] keeps this line from matching itself.
ci_rg_status=0
ci_rg_hits="$(grep -rIEn -e '(^|[^A-Za-z0-9_./-])r[g]( |$)' \
  .github tests tools build scripts lsio-mods docker-build-base docker-cli docker-library)" || ci_rg_status=$?
[ "$ci_rg_status" -le 1 ] || fail "ripgrep call search failed with exit $ci_rg_status"
if [ -n "$ci_rg_hits" ]; then
  printf '%s\n' "$ci_rg_hits" >&2
  fail 'CI-run scripts must not call rg: it is not installed on the runners'
fi
stale_schema_status=0
stale_schema_hits="$(grep -rIEn -e 'meta[|]3[|]|artifact[|]1[|]|schema=3|manifest-v3[.]template' \
  --exclude=manifest-v3.template \
  --exclude=manifest_parser_test.sh \
  --exclude=stage_lsio_mod_baked_pins_test.sh \
  --exclude=check_pin_alignment.sh \
  --exclude=check_pin_alignment_negative_test.sh \
  lsio-mods tools/lsio-mod tests)" || stale_schema_status=$?
[ "$stale_schema_status" -le 1 ] || fail "stale schema-v3 search failed with exit $stale_schema_status"
if [ -n "$stale_schema_hits" ]; then
  printf '%s\n' "$stale_schema_hits" >&2
  fail 'stale schema-v3 runtime contract outside approved legacy fixtures'
fi
require_pattern docs/baked-pins-schema.md 'exactly one `plex_pms:pristine`, `plex_pms:patched`, `plex_pms:source-id-patched`, `plex_scanner:pristine`, and `plex_scanner:patched`' 'five-role Plex detector schema'
require_pattern docs/runtime-baseline-derivation.md '`plex_pms:source-id-patched` is computed during manifest rendering' 'PMS source-id-patched render-time derivation contract'

awk -F '\t' '
  function die(message) {
    printf "FATAL: %s\n", message > "/dev/stderr"
    exit 1
  }
  function nonempty(label, value) {
    if (value == "") {
      die(label " is empty")
    }
  }
  function valid_mod(value) {
    return value == "plex" || value == "emby"
  }
  FILENAME == "pins/library-compat-groups.tsv" {
    if ($0 ~ /^[[:space:]]*($|#)/ || $1 == "compat_group") {
      next
    }
    if (NF != 8) {
      die("malformed compat group row at line " FNR)
    }
    for (i = 1; i <= 8; i++) {
      nonempty("compat group field " i " at line " FNR, $i)
    }
    if (!valid_mod($2)) {
      die("invalid compat group mod at line " FNR ": " $2)
    }
    if ($1 in compat_mod) {
      die("duplicate compat_group: " $1)
    }
    if ($2 in mod_group) {
      die("duplicate compat group for mod: " $2)
    }
    if ($2 == "plex") {
      if ($5 == "-" || $6 == "-") {
        die("Plex compat group missing ICU source fields: " $1)
      }
      if ($7 != "libicuucplex.so.69;libicui18nplex.so.69;libicudataplex.so.69") {
        die("Plex compat group linked ICU sonames drift: " $1)
      }
    }
    if ($2 == "emby" && ($5 != "-" || $6 != "-" || $7 != "-")) {
      die("Emby compat group must not carry ICU fields: " $1)
    }
    compat_mod[$1] = $2
    compat_smoke[$1] = $8
    mod_group[$2] = $1
    next
  }
  FILENAME == "pins/runtime-support.tsv" {
    if ($0 ~ /^[[:space:]]*($|#)/ || $1 == "mod") {
      next
    }
    if (NF != 8) {
      die("malformed runtime support row at line " FNR)
    }
    for (i = 1; i <= 8; i++) {
      nonempty("runtime support field " i " at line " FNR, $i)
    }
    if (!valid_mod($1)) {
      die("invalid runtime support mod at line " FNR ": " $1)
    }
    if (!($4 in compat_mod)) {
      die("runtime support references unknown compat_group at line " FNR ": " $4)
    }
    if (compat_mod[$4] != $1) {
      die("runtime support compat_group/mod mismatch at line " FNR ": " $4)
    }
    active = ($5 == "supported" || $5 == "shadow_eligible")
    if ($1 == "plex" && active && $8 !~ /^[0-9]{4}-[0-9]{2}-[0-9]{2} [0-9]{2}:[0-9]{2}:[0-9]{2} [0-9a-f]{64}$/) {
      die("active Plex runtime support row needs an 84-byte bundled SQLite source id: " $2)
    }
    if ($1 == "emby" && $8 != "-") {
      die("Emby runtime support row must use - bundled SQLite source id: " $2)
    }
    if (active) {
      if ($2 in server_compat) {
        die("duplicate active server_id: " $2)
      }
      server_compat[$2] = $4
      supported_by_mod[$1]++
      supported_by_group[$4]++
    }
    next
  }
  END {
    for (compat in compat_mod) {
      if (!(compat in supported_by_group)) {
        die("compat_group has no supported runtime-support row: " compat)
      }
      smoke = compat_smoke[compat]
      if (!(smoke in server_compat)) {
        die("compat_group smoke_server_id does not resolve to a supported row: " compat " -> " smoke)
      }
      if (server_compat[smoke] != compat) {
        die("compat_group smoke_server_id uses another compat_group: " compat " -> " smoke)
      }
    }
    if (supported_by_mod["plex"] == 0) {
      die("missing supported Plex runtime-support row")
    }
    if (supported_by_mod["emby"] == 0) {
      die("missing supported Emby runtime-support row")
    }
  }
' pins/library-compat-groups.tsv pins/runtime-support.tsv

require_line docker-cli/Dockerfile "FROM ${BASEIMAGE_ALPINE}"
require_line docker-cli/Dockerfile 'ENTRYPOINT []'
require_line docker-cli/Dockerfile 'CMD ["/bin/sh"]'
require_line docker-library/Dockerfile 'ARG BASE_IMAGE'
require_line docker-library/Dockerfile 'FROM ${BASE_IMAGE} AS base-generic'
require_line docker-library/Dockerfile 'ARG BASEIMAGE_ALPINE'
require_line docker-library/Dockerfile 'FROM ${BASEIMAGE_ALPINE} AS base-plex'
require_line docker-library/Dockerfile "      generic_glibc_max=\"${GENERIC_GLIBC_MAX}\"; \\"
check_shadow_mode_contract() {
  local exclusion_table
  require_line src/observability.c '    const char *shadow_mode = getenv("SQLITE3_DISABLE_SHADOW_MODE");'
  require_range_order src/observability.c \
    'static void obs_init_once(void) {' \
    '__attribute__((constructor(101)))' \
    'shadow mode literal-0 semantics' \
    'const char *applied_sql = getenv("SQLITE3_DISABLE_REWRITE_APPLIED_SQL");' \
    'const char *shadow_mode = getenv("SQLITE3_DISABLE_SHADOW_MODE");' \
    '&g_rewrite_shadow,' \
    '(shadow_mode && strcmp(shadow_mode, "0") == 0) ? 1 : 0,' \
    'memory_order_release'
  reject_pattern src/observability.c 'strcmp\(shadow_mode, "1"\)[[:space:]]*==[[:space:]]*0'
  require_pattern src/observability.c '"event=%s target=%s mode=%s db=%p sample=%s "' 'parameterized rewrite event'
  require_line src/observability.c '        "rewrite_shadowed", "rewrite_shadowed", mode, db,'
  require_line src/observability.c '    obs_logf("observability", "event=rewrite_shadow_mode state=on");'
  assert_eq 'Plex shadow commit-point count' 1 "$(grep -Fc 'if (obs_rewrite_shadow_enabled()) {' src/plex_fts_rewrite.c)"
  assert_eq 'Emby shadow commit-point count' 2 "$(grep -Fc 'if (obs_rewrite_shadow_enabled()) {' src/emby_fts_rewrite.c)"
  require_range_order src/plex_fts_rewrite.c \
    'static int plex_prepare_rewritten_sql(' \
    '__attribute__((visibility("hidden"))) int plex_fts_rewrite_prepare(' \
    'Plex shadow branch ordering' \
    'if (obs_rewrite_shadow_enabled()) {' \
    'obs_log_rewrite_shadowed(' \
    'free(rewritten);' \
    'return plex_retry_original_after_rewrite_failure(' \
    'plex_log_rewrite_applied('
  require_range_order src/emby_fts_rewrite.c \
    'static int emby_slow_rewrite_prepare(' \
    '__attribute__((visibility("hidden"))) int emby_fts_rewrite_prepare(' \
    'Emby slow shadow commit point' \
    'if (obs_rewrite_shadow_enabled()) {' \
    'obs_log_rewrite_shadowed(' \
    'free(candidate.sql);' \
    'return emby_retry_original_after_rewrite_failure(' \
    'emby_log_rewrite_applied('
  require_range_order src/emby_fts_rewrite.c \
    '__attribute__((visibility("hidden"))) int emby_fts_rewrite_prepare(' \
    __EOF__ \
    'Emby FTS shadow commit point' \
    'maybe_log_l1_l2_mismatch(db, zSql, &slots);' \
    'if (obs_rewrite_shadow_enabled()) {' \
    'obs_log_rewrite_shadowed(' \
    'free(rewritten);' \
    'return emby_retry_original_after_rewrite_failure(' \
    'emby_log_rewrite_applied('
  for file in tests/plex_fts_rewrite_smoke.c tests/emby_fts_rewrite_smoke.c tests/stmt_trace_smoke.c; do
    grep -Fq -- '"event=rewrite_shadowed target=' "$file" ||
      fail "shadow record assertion missing from $file"
  done
  catalogue_rows=0
  while IFS='|' read -r _suffix target mode _logger_label _eligible; do
    catalogue_rows=$((catalogue_rows + 1))
    case "$target" in
      plex)
        grep -Fq -- "\"event=rewrite_shadowed target=${target} mode=${mode}\"" \
          tests/plex_fts_rewrite_smoke.c ||
          fail "Plex shadow record assertion missing: mode=${mode}"
        ;;
      emby)
        grep -Fq -- "\"event=rewrite_shadowed target=${target} mode=${mode}\"" \
          tests/emby_fts_rewrite_smoke.c ||
          fail "Emby shadow record assertion missing: mode=${mode}"
        ;;
    esac
  done < <(sed -nE 's/^[[:space:]]*X\(([^,]+),[[:space:]]*"([^"]+)",[[:space:]]*"([^"]+)",[[:space:]]*"([^"]+)",[[:space:]]*([01])\).*/\1|\2|\3|\4|\5/p' src/rewrite_modes.h)
  assert_eq 'rewrite shadow catalogue row count' 18 "$catalogue_rows"
  grep -Fq -- 'run_child("shadow-enabled-match",' \
    tests/plex_fts_rewrite_prepare_bench.c ||
    fail 'Plex shadow-enabled prepare benchmark missing'
  grep -Fq -- 'run_child("shadow-enabled-match",' \
    tests/emby_fts_rewrite_prepare_bench.c ||
    fail 'Emby shadow-enabled prepare benchmark missing'
  grep -Fq 'Literal `0` turns shadow mode on.' docs/env-vars.md ||
    fail 'docs/env-vars.md shadow mode literal-0 polarity missing'
  grep -Fq 'literal `0` enables shadow mode' CLAUDE.md ||
    fail 'CLAUDE shadow mode literal-0 polarity missing'
  grep -Fq 'Literal `0` enables shadow mode.' docs/invariants/sqlite3-builds.md ||
    fail 'invariants shadow mode literal-0 polarity missing'
  grep -Fq '`rewrite_shadowed` uses the same per-connection/per-mode first, new-correlation, and every-1024th sampler as `rewrite_applied`.' docs/architecture/observability.md ||
    fail 'shadow event sampler contract missing'
  grep -Fq '`SQLITE3_DISABLE_REWRITE_APPLIED_SQL=1` removes source and rewritten SQL from both applied and shadow records.' docs/architecture/observability.md ||
    fail 'shadow event privacy contract missing'
  reject_pattern docs/baked-pins-schema.md '[.](sh|tsv):[0-9]' 'mutable line citation in baked pins schema'
  reject_pattern docs/baked-pins-schema.md 'schema v3' 'stale schema-v3 current-state claim'
  grep -Fq 'artifact|2|<mod>|<server_id>|<arch>|<compat_group>|<artifact_relpath>|<target_path>|<artifact_sha256>|<support_status>' docs/baked-pins-schema.md ||
    fail 'artifact-v2 schema contract missing'
  grep -Fq 'source-id|1|plex|<server_id>|<arch>|<old_source_id>|<new_source_id>' docs/baked-pins-schema.md ||
    fail 'source-id schema contract missing'
  grep -Fq 'Runtime SHA mismatch has no bypass environment variable.' docs/architecture.md ||
    fail 'runtime SHA no-bypass sentence missing'
  grep -Fq 'Shadow mode never bypasses detector, target, artifact, ICU, pool-site, review, source-id, or SHA gates.' docs/architecture.md ||
    fail 'shadow no-bypass sentence missing'
  exclusion_table="$(sed -n '/^## Exclusions$/,/^## /p' docs/plex-pool-patch-derivation.md)"
  if grep -Eq '^\| `(linux-|/usr/)' <<<"$exclusion_table"; then
    fail 'docs/plex-pool-patch-derivation.md contains rejected pattern: ^\| `(linux-|/usr/) (unversioned pool exclusion row)'
  fi
  assert_eq 'plex-1.43.2 exclusion row count' 4 "$(grep -Ec '^\| `plex-1[.]43[.]2` ' <<<"$exclusion_table")"
  assert_eq 'plex-1.43.4 exclusion row count' 4 "$(grep -Ec '^\| `plex-1[.]43[.]4` ' <<<"$exclusion_table")"
  assert_eq 'plex-1.43.6 exclusion row count' 4 "$(grep -Ec '^\| `plex-1[.]43[.]6` ' <<<"$exclusion_table")"
  reject_pattern docs/architecture/lsio-mods.md '/opt/sqlite3-lsio-mod/pins' 'staged source-pin path in runtime architecture'
  require_line README.md 'For cold-start runtime support changes, see `docs/extending.md`. For the'
  require_line README.md 'schema v4 `baked-pins.txt` contract and validator rules, see'
  require_line docs/architecture.md '- `baked-pins.txt` uses schema v4 with metadata row'
  require_line docs/architecture.md '- Shadow mode never bypasses detector, target, artifact, ICU, pool-site, review, source-id, or SHA gates.'
  require_line docs/architecture/build.md 'Runtime support images live in `pins/runtime-support.tsv`. Library'
  require_line docs/architecture/build.md 'For extension procedures, use `docs/extending.md`. For the schema v4 manifest'
  require_line docs/architecture/lsio-mods.md '`baked-pins.txt` is the only runtime SHA and source-id authority. It uses schema v4 rows:'
  require_line docs/architecture/lsio-mods.md '`shadow_eligible` installs only when `SQLITE3_DISABLE_SHADOW_MODE` is literal'
  require_line docs/architecture/observability.md 'Shadow mode emits `rewrite_shadowed` after a candidate matches and verifies but'
  require_line docs/architecture/observability.md '`SQLITE3_DISABLE_REWRITE_APPLIED_SQL=1` removes source and rewritten SQL from both applied and shadow records.'
  require_line docs/architecture/rewrite-engine.md 'verification. The Plex path has one common commit point in'
  require_line docs/architecture/rewrite-engine.md 'At either commit point, shadow mode logs sampled `rewrite_shadowed`, finalizes'
  require_line docs/architecture/smoke-tests.md '`tools/ci/lib/support-window.sh` is the sole CI selector for active runtime'
  require_line docs/architecture/smoke-tests.md 'and `shadow_eligible` rows with their status. Release output and support-image'
  require_line docs/extending.md '1. Add the eight-column `pins/runtime-support.tsv` row. Use'
  require_line docs/extending.md '   Use `shadow_eligible` only after every static detector, target, artifact,'
  require_line docs/extending.md '6. Render and stage the mod, then run the local gates. Run the shadow census'
  require_line docs/extending.md '7. To leave shadow mode or demote a server, remove the setting or change the'
  require_line docs/runbooks/slow-query-investigation.md '   **Shadow promotion procedure:**'
  require_line docs/runbooks/slow-query-investigation.md '   1. Set shadow mode, STMT trace, Plex GUID-LIKE, Plex On-Deck, and Emby'
  require_line docs/runbooks/slow-query-investigation.md '   2. Require one `rewrite_shadow_mode state=on` announcement. Collect'
  require_line docs/runbooks/slow-query-investigation.md '   4. Promote only after the census and live RAW-prepare matcher checks pass.'
}
check_shadow_mode_contract
require_line docker-library/Dockerfile 'ENTRYPOINT []'
require_line docker-library/Dockerfile 'CMD ["/bin/sh"]'
require_project_copies_after \
  docker-library/Dockerfile \
  'ENV MIMALLOC_LIB=/opt/mimalloc/lib/libmimalloc.a' \
  19 \
  'library dependency layers before all project COPY lines'
require_line docker-library/Dockerfile 'COPY src/rewrite_modes.h /app/rewrite_modes.h'
require_line docker-library/Dockerfile 'ARG SQLITE_AMALG_URL'
require_line docker-library/Dockerfile 'ARG SQLITE_AMALG_SHA3_256'
require_line docker-library/Dockerfile 'ARG SQLITE_SRC_URL=""'
require_line docker-library/Dockerfile 'ARG SQLITE_SRC_SHA3_256=""'
require_line docker-cli/Dockerfile 'ARG SQLITE_AMALG_URL'
require_line docker-cli/Dockerfile 'ARG SQLITE_AMALG_SHA3_256'
reject_pattern docker-library/Dockerfile 'add-apt-repository|ppa:ubuntu-toolchain-r/test|^FROM ubuntu:18[.]04|wget[[:space:]]+-O'

require_pattern build/build_static_sqlite.sh 'build/base_image_ref[.]sh' 'local wrapper base ref script call'
require_pattern build/build_static_sqlite.sh 'buildx build --load' 'local wrapper base buildx local load'
require_pattern build/build_static_sqlite.sh '--build-arg BASE_IMAGE="\$\{BASE_IMAGE\}"' 'local wrapper BASE_IMAGE build arg'
require_pattern build/build_static_sqlite.sh '--build-arg BASEIMAGE_ALPINE="\$\{BASEIMAGE_ALPINE\}"' 'local wrapper BASEIMAGE_ALPINE build arg'

config_count="$(tr -d '[:space:]' < build/expected-sqlite-config-count.txt)"
dbconfig_count="$(tr -d '[:space:]' < build/expected-sqlite-dbconfig-count.txt)"
assert_eq 'build/expected-sqlite-config-count.txt' "$SQLITE_EXPECTED_CONFIG_COUNT" "$config_count"
assert_eq 'build/expected-sqlite-dbconfig-count.txt' "$SQLITE_EXPECTED_DBCONFIG_COUNT" "$dbconfig_count"

printf 'pins aligned: sqlite=%s mimalloc=%s base_cmake=%s base_ref_script=%s toolchain_key=%s icu_source=%s bases=%s,%s generic_glibc_max=%s counts=%s/%s sorterref=%s pmasz=%s\n' \
  "$SQLITE_VERSION_DOTTED" \
  "$MIMALLOC_VERSION" \
  "$CMAKE_VERSION" \
  "build/base_image_ref.sh" \
  "$UBUNTU_TOOLCHAIN_R_TEST_KEY_FINGERPRINT" \
  "$plex_icu_source_version" \
  "$BASEIMAGE_UBUNTU" \
  "$BASEIMAGE_ALPINE" \
  "$GENERIC_GLIBC_MAX" \
  "$SQLITE_EXPECTED_CONFIG_COUNT" \
  "$SQLITE_EXPECTED_DBCONFIG_COUNT" \
  "$build_sorterref" \
  "$build_pmasz"
