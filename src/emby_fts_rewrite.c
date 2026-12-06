#include "emby_fts_rewrite.h"
#include "fts_lex.h"
#include "observability.h"

#include <limits.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stddef.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#define EMBY_DB_BASENAME "library.db"
#define EMBY_SCALAR_NAME "dshadow_emby_fts_rewrite"
#define EMBY_SCALAR_OPEN "dshadow_emby_fts_rewrite("
#define EMBY_SCALAR_OPEN_LEN (sizeof(EMBY_SCALAR_OPEN) - 1)
#define EMBY_SCALAR_CLOSE_LEN 1
#define EMBY_SLOT_CAP (64u * 1024u)
#define EMBY_SCALAR_INPUT_CAP (64u * 1024u)
#define EMBY_CLIENTDATA_KEY "sqlite3-builds-emby-fts-rewrite"
#define EMBY_TOKENIZER_CLIENTDATA_KEY "sqlite3-builds-emby-fts-tokenizer"
#define EMBY_OWNER_PROBE "__dshadow_emby_owner_probe__"
#define EMBY_LATEST_INDEX_NAME "idx_dshadow_emby_latest_gk_dc"
#define EMBY_LATEST_EPISODES_DCN_GK_INDEX_NAME "idx_dshadow_emby_latest_episodes_dcn_gk"
#define EMBY_LATEST_MOVIES_INDEX_NAME "idx_dshadow_emby_latest_movies_dcn_puk"
#define EMBY_LATEST_MOVIES_PUK_DC_INDEX_NAME "idx_dshadow_emby_latest_movies_puk_dc_cover"
#define EMBY_LATEST_MIXED_DCN_GK_INDEX_NAME "idx_dshadow_emby_latest_mixed_dcn_gk"
#define EMBY_LATEST_MIXED_GK_DC_INDEX_NAME "idx_dshadow_emby_latest_mixed_gk_dc"
#define EMBY_LATEST_INDEX_DEFINITION \
    "CREATE INDEX " EMBY_LATEST_INDEX_NAME \
    " ON MediaItems (coalesce(SeriesPresentationUniqueKey, PresentationUniqueKey), DateCreated DESC, Id, UserDataKeyId) WHERE Type = 8"
#define EMBY_LATEST_EPISODES_DCN_GK_INDEX_DEFINITION \
    "CREATE INDEX " EMBY_LATEST_EPISODES_DCN_GK_INDEX_NAME \
    " ON MediaItems ((DateCreated IS NULL), DateCreated DESC, coalesce(SeriesPresentationUniqueKey, PresentationUniqueKey), Id, UserDataKeyId) WHERE Type = 8"
#define EMBY_LATEST_MOVIES_INDEX_DEFINITION \
    "CREATE INDEX " EMBY_LATEST_MOVIES_INDEX_NAME \
    " ON MediaItems ((DateCreated IS NULL), DateCreated DESC, PresentationUniqueKey, Id, UserDataKeyId) WHERE Type = 5"
#define EMBY_LATEST_MOVIES_PUK_DC_INDEX_DEFINITION \
    "CREATE INDEX " EMBY_LATEST_MOVIES_PUK_DC_INDEX_NAME \
    " ON MediaItems (PresentationUniqueKey, DateCreated, Id, UserDataKeyId) WHERE Type = 5"
#define EMBY_LATEST_MIXED_DCN_GK_INDEX_DEFINITION \
    "CREATE INDEX " EMBY_LATEST_MIXED_DCN_GK_INDEX_NAME \
    " ON MediaItems ((DateCreated IS NULL), DateCreated DESC, coalesce(SeriesPresentationUniqueKey, PresentationUniqueKey), Id, UserDataKeyId) WHERE Type IN (8,5)"
#define EMBY_LATEST_MIXED_GK_DC_INDEX_DEFINITION \
    "CREATE INDEX " EMBY_LATEST_MIXED_GK_DC_INDEX_NAME \
    " ON MediaItems (coalesce(SeriesPresentationUniqueKey, PresentationUniqueKey), DateCreated DESC, Id, UserDataKeyId) WHERE Type IN (8,5)"
typedef struct emby_span {
    size_t start;
    size_t end;
} emby_span;

typedef struct emby_slots {
    emby_span l1;
    emby_span t1;
    emby_span t2;
    emby_span l2;
    emby_span mid;
    emby_span membership;
} emby_slots;

__attribute__((visibility("hidden"))) SQLITE_API int sqlite3_prepare_v2_real(
    sqlite3 *db,
    const char *zSql,
    int nByte,
    sqlite3_stmt **ppStmt,
    const char **pzTail
);
static pthread_once_t g_emby_rewrite_once = PTHREAD_ONCE_INIT;
static atomic_int g_emby_rewrite_enabled;
static pthread_once_t g_emby_fanout_once = PTHREAD_ONCE_INIT;
static atomic_int g_emby_fanout_enabled;
static pthread_once_t g_emby_dashboard_once = PTHREAD_ONCE_INIT;
static atomic_int g_emby_dashboard_enabled;
static pthread_once_t g_emby_person_list_once = PTHREAD_ONCE_INIT;
static atomic_int g_emby_person_list_enabled;
static char g_emby_scalar_owner_sentinel;
static char g_emby_scalar_ready_sentinel;
static char g_emby_scalar_bypass_sentinel;
static _Thread_local int g_emby_owner_canary_seen;

#ifdef EMBY_FTS_REWRITE_TEST_API
static atomic_int g_emby_scalar_calls;

__attribute__((visibility("hidden"))) int emby_fts_rewrite_test_scalar_calls(void) {
    return atomic_load_explicit(&g_emby_scalar_calls, memory_order_acquire);
}

__attribute__((visibility("hidden"))) void emby_fts_rewrite_test_reset_scalar_calls(void) {
    atomic_store_explicit(&g_emby_scalar_calls, 0, memory_order_release);
}

/* 0: none; 1: the tokenizer cannot be created for good; 2: xTokenize fails;
 * 3: creation fails with a transient error (out of memory or cancelled). */
static atomic_int g_emby_test_tokenizer_fault;

__attribute__((visibility("hidden"))) void emby_fts_rewrite_test_set_tokenizer_fault(int mode) {
    atomic_store_explicit(&g_emby_test_tokenizer_fault, mode, memory_order_release);
}
#endif

static void emby_fts_rewrite_init_once(void) {
    const char *value = getenv("SQLITE3_DISABLE_EMBY_FTS_REWRITE");
    /* Opt-out: literal "1" disables; unset, "0", and every other value enable. */
    atomic_store_explicit(
        &g_emby_rewrite_enabled,
        (value && strcmp(value, "1") == 0) ? 0 : 1,
        memory_order_release
    );
}

static int emby_rewrite_enabled(void) {
    pthread_once(&g_emby_rewrite_once, emby_fts_rewrite_init_once);
    return atomic_load_explicit(&g_emby_rewrite_enabled, memory_order_acquire);
}

static void emby_fanout_rewrite_init_once(void) {
    const char *value = getenv("SQLITE3_DISABLE_EMBY_FANOUT_REWRITE");
    /* Opt-out: literal "1" disables; unset, "0", and every other value enable. */
    atomic_store_explicit(
        &g_emby_fanout_enabled,
        (value && strcmp(value, "1") == 0) ? 0 : 1,
        memory_order_release
    );
}

static int emby_fanout_enabled(void) {
    pthread_once(&g_emby_fanout_once, emby_fanout_rewrite_init_once);
    return atomic_load_explicit(&g_emby_fanout_enabled, memory_order_acquire);
}

static void emby_person_list_rewrite_init_once(void) {
    const char *value = getenv("SQLITE3_DISABLE_EMBY_PERSON_LIST_REWRITE");
    /* Opt-out: literal "1" disables; unset, "0", and every other value enable. */
    atomic_store_explicit(
        &g_emby_person_list_enabled,
        (value && strcmp(value, "1") == 0) ? 0 : 1,
        memory_order_release
    );
}

static int emby_person_list_enabled(void) {
    pthread_once(&g_emby_person_list_once, emby_person_list_rewrite_init_once);
    return atomic_load_explicit(&g_emby_person_list_enabled, memory_order_acquire);
}

static void emby_dashboard_rewrite_init_once(void) {
    const char *value = getenv("SQLITE3_DISABLE_EMBY_DASHBOARD_REWRITE");
    atomic_store_explicit(
        &g_emby_dashboard_enabled,
        (value && strcmp(value, "0") == 0) ? 1 : 0,
        memory_order_release
    );
}

static int emby_dashboard_enabled(void) {
    pthread_once(&g_emby_dashboard_once, emby_dashboard_rewrite_init_once);
    return atomic_load_explicit(&g_emby_dashboard_enabled, memory_order_acquire);
}

static int call_downstream_prepare(
    fts_rewrite_prepare_kind kind,
    sqlite3 *db,
    const char *zSql,
    int nByte,
    unsigned int prepFlags,
    sqlite3_stmt **ppStmt,
    const char **pzTail
) {
    return plex_fts_rewrite_prepare(db, zSql, nByte, prepFlags, ppStmt, pzTail, kind);
}

static int emby_prepare_input_lengths(
    const char *zSql,
    int nByte,
    size_t *bounded_len,
    size_t *scan_len
) {
    if (nByte < 0) {
        size_t n = strlen(zSql);
        if (n > SIZE_MAX - EMBY_SCALAR_OPEN_LEN - EMBY_SCALAR_CLOSE_LEN - 1) return 0;
        *bounded_len = n;
        *scan_len = n;
        return 1;
    }

    if (nByte == 0) return 0;
    *bounded_len = (size_t)nByte;
    *scan_len = *bounded_len;
    if (*scan_len > 0 && zSql[*scan_len - 1] == 0) {
        (*scan_len)--;
    }
    if (memchr(zSql, 0, *scan_len) != NULL) return 0;
    return 1;
}

static int validate_single_statement_and_match(
    const char *zSql,
    size_t len,
    emby_span *rhs_span
) {
    fts_lex lx;
    int depth = 0;
    int matches = 0;

    fts_lex_init(&lx, zSql, len, FTS_LEX_PARAM_NUMBERED_OR_NAMED);
    rhs_span->start = 0;
    rhs_span->end = 0;

    for (;;) {
        fts_lex_token tok = fts_lex_next_token(&lx);
        if (tok.type == FTS_LEX_TOK_ERROR) return 0;
        if (tok.type == FTS_LEX_TOK_EOF) break;
        if (tok.type == FTS_LEX_TOK_SYMBOL && tok.symbol == ';') return 0;
        if (tok.type == FTS_LEX_TOK_SYMBOL && tok.symbol == '(') {
            depth++;
            continue;
        }
        if (tok.type == FTS_LEX_TOK_SYMBOL && tok.symbol == ')') {
            if (depth == 0) return 0;
            depth--;
            continue;
        }
        if (tok.type == FTS_LEX_TOK_IDENT && fts_lex_token_text_eq(zSql, &tok, "fts_search9")) {
            fts_lex look = lx;
            fts_lex_token match = fts_lex_next_token(&look);
            fts_lex_token rhs;
            if (match.type == FTS_LEX_TOK_IDENT && fts_lex_token_text_eq(zSql, &match, "match")) {
                rhs = fts_lex_next_token(&look);
                if (rhs.type == FTS_LEX_TOK_PARAM) {
                    if (!fts_lex_match_rhs_is_complete(&look, &rhs)) return 0;
                    matches++;
                    rhs_span->start = rhs.start;
                    rhs_span->end = rhs.end;
#ifdef EMBY_FTS_REWRITE_TEST_LITERAL_MATCH
                } else if (rhs.type == FTS_LEX_TOK_STRING) {
                    if (!fts_lex_match_rhs_is_complete(&look, &rhs)) return 0;
                    matches++;
                    rhs_span->start = rhs.start;
                    rhs_span->end = rhs.end;
#endif
                } else {
                    return 0;
                }
            }
        }
    }
    if (depth != 0) return 0;
    return matches == 1;
}

static int count_tokens_after(
    const char *sql,
    size_t len,
    size_t start,
    const char *needle,
    emby_span *out
) {
    size_t needle_len = strlen(needle);
    fts_lex lx;
    int found = 0;

    if (needle_len == 0 || start > len || needle_len > len) return -1;
    fts_lex_init(&lx, sql, len, FTS_LEX_PARAM_NUMBERED_OR_NAMED);

    for (;;) {
        fts_lex_token tok = fts_lex_next_token(&lx);
        if (tok.type == FTS_LEX_TOK_ERROR) return -1;
        if (tok.type == FTS_LEX_TOK_EOF) break;
        if (tok.start < start || tok.start > len - needle_len) continue;
        if (memcmp(sql + tok.start, needle, needle_len) != 0) continue;
        if (found == 0) {
            out->start = tok.start;
            out->end = tok.start + needle_len;
        }
        found++;
    }
    return found;
}

static int find_unique_token_after(
    const char *sql,
    size_t len,
    size_t start,
    const char *needle,
    emby_span *out
) {
    return count_tokens_after(sql, len, start, needle, out) == 1;
}

#ifdef EMBY_FTS_REWRITE_TEST_API
__attribute__((visibility("hidden"))) int emby_fts_rewrite_test_duplicate_anchor_guard(void) {
    static const char sql[] = "select 1 select 2";
    emby_span out;
    return find_unique_token_after(sql, sizeof(sql) - 1, 0, "select", &out);
}

__attribute__((visibility("hidden"))) int emby_fts_rewrite_test_string_anchor_immunity(void) {
    static const char sql[] = "select 'select'";
    emby_span out;
    if (!find_unique_token_after(sql, sizeof(sql) - 1, 0, "select", &out)) return 0;
    return out.start == 0 && out.end == 6;
}
#endif

static int add_size(size_t *acc, size_t v);
static void append_bytes(char **p, const char *z, size_t n);
static void append_slot(char **p, const char *sql, const emby_span *slot);

static int validate_numeric_slot(const char *sql, const emby_span *slot) {
    size_t i;
    int saw_digit = 0;
    if (slot->end <= slot->start) return 0;
    if (slot->end - slot->start > EMBY_SLOT_CAP) return 0;
    for (i = slot->start; i < slot->end; i++) {
        unsigned char c = (unsigned char)sql[i];
        if (c >= '0' && c <= '9') {
            saw_digit = 1;
            continue;
        }
        if (c == ',' || fts_lex_is_space(c)) continue;
        return 0;
    }
    return saw_digit;
}

static int emby_sql_has_bytes(const char *sql, size_t len, const char *needle) {
    size_t needle_len = strlen(needle);
    size_t i;
    if (needle_len == 0 || needle_len > len) return 0;
    for (i = 0; i <= len - needle_len; i++) {
        if (memcmp(sql + i, needle, needle_len) == 0) return 1;
    }
    return 0;
}

/* ASCII case-insensitive form of emby_sql_has_bytes, for a lowercase needle. */
static int emby_sql_has_word_nocase(const char *sql, size_t len, const char *needle) {
    size_t needle_len = strlen(needle);
    size_t i;
    size_t j;
    if (needle_len == 0 || needle_len > len) return 0;
    for (i = 0; i <= len - needle_len; i++) {
        for (j = 0; j < needle_len; j++) {
            if (fts_lex_ascii_lower((unsigned char)sql[i + j]) != (unsigned char)needle[j]) break;
        }
        if (j == needle_len) return 1;
    }
    return 0;
}

static int emby_validate_single_statement(const char *zSql, size_t len) {
    fts_lex lx;
    int depth = 0;

    fts_lex_init(&lx, zSql, len, FTS_LEX_PARAM_NUMBERED_OR_NAMED);
    for (;;) {
        fts_lex_token tok = fts_lex_next_token(&lx);
        if (tok.type == FTS_LEX_TOK_ERROR) return 0;
        if (tok.type == FTS_LEX_TOK_EOF) break;
        if (tok.type == FTS_LEX_TOK_SYMBOL && tok.symbol == ';') return 0;
        if (tok.type == FTS_LEX_TOK_SYMBOL && tok.symbol == '(') {
            depth++;
            continue;
        }
        if (tok.type == FTS_LEX_TOK_SYMBOL && tok.symbol == ')') {
            if (depth == 0) return 0;
            depth--;
            continue;
        }
    }
    return depth == 0;
}

static int emby_statement_has_bind_parameter(const char *zSql, size_t len) {
    fts_lex lx;

    fts_lex_init(&lx, zSql, len, FTS_LEX_PARAM_SQLITE_VARIABLE);
    for (;;) {
        fts_lex_token tok = fts_lex_next_token(&lx);
        if (tok.type == FTS_LEX_TOK_ERROR) return 1;
        if (tok.type == FTS_LEX_TOK_PARAM) return 1;
        if (tok.type == FTS_LEX_TOK_EOF) return 0;
    }
}

static int emby_token_present(const char *sql, size_t len, const char *word) {
    fts_lex lx;

    fts_lex_init(&lx, sql, len, FTS_LEX_PARAM_NUMBERED_OR_NAMED);
    for (;;) {
        fts_lex_token tok = fts_lex_next_token(&lx);
        if (tok.type == FTS_LEX_TOK_ERROR) return 0;
        if (tok.type == FTS_LEX_TOK_EOF) return 0;
        if (tok.type == FTS_LEX_TOK_IDENT && fts_lex_token_text_eq(sql, &tok, word)) return 1;
    }
}

static void emby_span_rtrim(const char *sql, emby_span *span) {
    while (span->end > span->start && fts_lex_is_space((unsigned char)sql[span->end - 1])) {
        span->end--;
    }
}

static int emby_validate_integer_slot(const char *sql, const emby_span *slot) {
    size_t i;
    if (slot->end <= slot->start) return 0;
    if (slot->end - slot->start > EMBY_SLOT_CAP) return 0;
    for (i = slot->start; i < slot->end; i++) {
        if (sql[i] < '0' || sql[i] > '9') return 0;
    }
    return 1;
}

static int emby_latest_ancestor_json_safe(
    const char *sql,
    const emby_span *slot,
    int scalar
) {
    size_t i = slot->start;
    int need_value = 1;

    if (scalar && slot->end - slot->start == 2 &&
        memcmp(sql + slot->start, "-1", 2) == 0) {
        return 1;
    }
    while (i < slot->end) {
        while (i < slot->end && fts_lex_is_space((unsigned char)sql[i])) i++;
        if (i == slot->end) return !need_value;
        if (!need_value) {
            if (sql[i++] != ',') return 0;
            need_value = 1;
            continue;
        }
        if (sql[i] < '0' || sql[i] > '9') return 0;
        if (sql[i] == '0' && i + 1 < slot->end &&
            sql[i + 1] >= '0' && sql[i + 1] <= '9') {
            return 0;
        }
        do {
            i++;
        } while (i < slot->end && sql[i] >= '0' && sql[i] <= '9');
        need_value = 0;
    }
    return !need_value;
}

static int emby_latest_limit_supported(const char *sql, const emby_span *slot) {
    size_t i;
    size_t n = slot->end - slot->start;
    unsigned value = 0;

    if (n == 0 || n > 2) return 0;
    if (n > 1 && sql[slot->start] == '0') return 0;
    for (i = slot->start; i < slot->end; i++) {
        if (sql[i] < '0' || sql[i] > '9') return 0;
        value = value * 10u + (unsigned)(sql[i] - '0');
    }
    return value >= 1u && value <= 32u;
}

typedef struct emby_piece {
    const char *lit;
    const emby_span *slot;
} emby_piece;

static char *emby_build_pieces(
    const char *sql,
    const emby_piece *pieces,
    size_t n,
    size_t *out_len
) {
    size_t i;
    size_t len = 0;
    char *buf;
    char *p;

    for (i = 0; i < n; i++) {
        if (pieces[i].lit && !add_size(&len, strlen(pieces[i].lit))) return NULL;
        if (pieces[i].slot &&
            !add_size(&len, pieces[i].slot->end - pieces[i].slot->start)) {
            return NULL;
        }
    }
    buf = (char *)malloc(len + 1);
    if (!buf) return NULL;
    p = buf;
    for (i = 0; i < n; i++) {
        if (pieces[i].lit) append_bytes(&p, pieces[i].lit, strlen(pieces[i].lit));
        if (pieces[i].slot) append_slot(&p, sql, pieces[i].slot);
    }
    *p = 0;
    *out_len = len;
    return buf;
}

static char *emby_splice_span(
    sqlite3 *db,
    const char *zSql,
    size_t bounded_len,
    size_t scan_len,
    emby_span span,
    const char *repl,
    size_t repl_len,
    size_t *scan_out_len,
    size_t *rewrite_len
) {
    size_t old_len;
    size_t out_len;
    size_t limit;
    char *buf;
    char *p;

    if (span.start > span.end || span.end > scan_len) return NULL;
    old_len = span.end - span.start;
    if (bounded_len < old_len) return NULL;
    out_len = bounded_len - old_len;
    if (!add_size(&out_len, repl_len)) return NULL;
    limit = (size_t)sqlite3_limit(db, SQLITE_LIMIT_SQL_LENGTH, -1);
    if (out_len > limit || out_len > (size_t)INT_MAX) return NULL;
    buf = (char *)malloc(out_len + 1);
    if (!buf) return NULL;
    p = buf;
    append_bytes(&p, zSql, span.start);
    append_bytes(&p, repl, repl_len);
    append_bytes(&p, zSql + span.end, bounded_len - span.end);
    buf[out_len] = 0;
    *scan_out_len = scan_len - old_len + repl_len;
    *rewrite_len = out_len;
    return buf;
}

typedef enum emby_latest_index_state {
    EMBY_LATEST_INDEX_PROBE_ERROR = -1,
    EMBY_LATEST_INDEX_MISSING = 0,
    EMBY_LATEST_INDEX_PRESENT = 1
} emby_latest_index_state;

static emby_latest_index_state emby_latest_index_ready(sqlite3 *db) {
    static const char probe_sql[] =
        "SELECT 1 WHERE "
        "EXISTS (SELECT 1 FROM sqlite_master "
        "WHERE type='index' "
        "AND name='" EMBY_LATEST_INDEX_NAME "' "
        "AND tbl_name='MediaItems' COLLATE NOCASE "
        "AND sql='" EMBY_LATEST_INDEX_DEFINITION "') "
        "AND EXISTS (SELECT 1 FROM sqlite_master "
        "WHERE type='index' "
        "AND name='" EMBY_LATEST_EPISODES_DCN_GK_INDEX_NAME "' "
        "AND tbl_name='MediaItems' COLLATE NOCASE "
        "AND sql='" EMBY_LATEST_EPISODES_DCN_GK_INDEX_DEFINITION "')";
    sqlite3_stmt *stmt = NULL;
    const char *tail = NULL;
    int rc;
    int step_rc;
    int final_rc;
    int ready = 0;

    rc = sqlite3_prepare_v2_real(db, probe_sql, -1, &stmt, &tail);
    if (rc != SQLITE_OK) {
        if (stmt) sqlite3_finalize(stmt);
        return EMBY_LATEST_INDEX_PROBE_ERROR;
    }
    if (!tail || tail != probe_sql + strlen(probe_sql)) {
        sqlite3_finalize(stmt);
        return EMBY_LATEST_INDEX_PROBE_ERROR;
    }
    step_rc = sqlite3_step(stmt);
    if (step_rc == SQLITE_ROW) {
        ready = 1;
    } else if (step_rc != SQLITE_DONE) {
        sqlite3_finalize(stmt);
        return EMBY_LATEST_INDEX_PROBE_ERROR;
    }
    final_rc = sqlite3_finalize(stmt);
    if (final_rc != SQLITE_OK) return EMBY_LATEST_INDEX_PROBE_ERROR;
    return ready ? EMBY_LATEST_INDEX_PRESENT : EMBY_LATEST_INDEX_MISSING;
}

static emby_latest_index_state emby_latest_movies_indexes_ready(sqlite3 *db) {
    static const char probe_sql[] =
        "SELECT 1 WHERE "
        "EXISTS (SELECT 1 FROM sqlite_master "
        "WHERE type='index' "
        "AND name='" EMBY_LATEST_MOVIES_INDEX_NAME "' "
        "AND tbl_name='MediaItems' COLLATE NOCASE "
        "AND sql='" EMBY_LATEST_MOVIES_INDEX_DEFINITION "') "
        "AND EXISTS (SELECT 1 FROM sqlite_master "
        "WHERE type='index' "
        "AND name='" EMBY_LATEST_MOVIES_PUK_DC_INDEX_NAME "' "
        "AND tbl_name='MediaItems' COLLATE NOCASE "
        "AND sql='" EMBY_LATEST_MOVIES_PUK_DC_INDEX_DEFINITION "')";
    sqlite3_stmt *stmt = NULL;
    const char *tail = NULL;
    int rc;
    int step_rc;
    int final_rc;
    int ready = 0;

    rc = sqlite3_prepare_v2_real(db, probe_sql, -1, &stmt, &tail);
    if (rc != SQLITE_OK) {
        if (stmt) sqlite3_finalize(stmt);
        return EMBY_LATEST_INDEX_PROBE_ERROR;
    }
    if (!tail || tail != probe_sql + strlen(probe_sql)) {
        sqlite3_finalize(stmt);
        return EMBY_LATEST_INDEX_PROBE_ERROR;
    }
    step_rc = sqlite3_step(stmt);
    if (step_rc == SQLITE_ROW) {
        ready = 1;
    } else if (step_rc != SQLITE_DONE) {
        sqlite3_finalize(stmt);
        return EMBY_LATEST_INDEX_PROBE_ERROR;
    }
    final_rc = sqlite3_finalize(stmt);
    if (final_rc != SQLITE_OK) return EMBY_LATEST_INDEX_PROBE_ERROR;
    return ready ? EMBY_LATEST_INDEX_PRESENT : EMBY_LATEST_INDEX_MISSING;
}

static emby_latest_index_state emby_latest_mixed_indexes_ready(sqlite3 *db) {
    static const char probe_sql[] =
        "SELECT 1 WHERE "
        "EXISTS (SELECT 1 FROM sqlite_master "
        "WHERE type='index' "
        "AND name='" EMBY_LATEST_MIXED_DCN_GK_INDEX_NAME "' "
        "AND tbl_name='MediaItems' COLLATE NOCASE "
        "AND sql='" EMBY_LATEST_MIXED_DCN_GK_INDEX_DEFINITION "') "
        "AND EXISTS (SELECT 1 FROM sqlite_master "
        "WHERE type='index' "
        "AND name='" EMBY_LATEST_MIXED_GK_DC_INDEX_NAME "' "
        "AND tbl_name='MediaItems' COLLATE NOCASE "
        "AND sql='" EMBY_LATEST_MIXED_GK_DC_INDEX_DEFINITION "')";
    sqlite3_stmt *stmt = NULL;
    const char *tail = NULL;
    int rc;
    int step_rc;
    int final_rc;
    int ready = 0;

    rc = sqlite3_prepare_v2_real(db, probe_sql, -1, &stmt, &tail);
    if (rc != SQLITE_OK) {
        if (stmt) sqlite3_finalize(stmt);
        return EMBY_LATEST_INDEX_PROBE_ERROR;
    }
    if (!tail || tail != probe_sql + strlen(probe_sql)) {
        sqlite3_finalize(stmt);
        return EMBY_LATEST_INDEX_PROBE_ERROR;
    }
    step_rc = sqlite3_step(stmt);
    if (step_rc == SQLITE_ROW) {
        ready = 1;
    } else if (step_rc != SQLITE_DONE) {
        sqlite3_finalize(stmt);
        return EMBY_LATEST_INDEX_PROBE_ERROR;
    }
    final_rc = sqlite3_finalize(stmt);
    if (final_rc != SQLITE_OK) return EMBY_LATEST_INDEX_PROBE_ERROR;
    return ready ? EMBY_LATEST_INDEX_PRESENT : EMBY_LATEST_INDEX_MISSING;
}

static int capture_membership_slots(const char *sql, size_t len, emby_slots *slots) {
    static const char pre_l1[] =
        "WithAncestors AS (SELECT itemid FROM AncestorIds2 WHERE AncestorId in (";
    static const char after_l1[] =
        ") ),WithItemLinkItemIds AS (select ItemLinks2.LinkedId From ItemLinks2 join withancestors on withancestors.itemid=itemlinks2.itemid  where ItemLinks2.Type in (";
    static const char after_t1[] =
        ") union select ItemLinks2TwoLevel.LinkedId from ItemLinks2 ItemLinks2TwoLevel where itemid in (select ItemLinks2.LinkedId From ItemLinks2 join withancestors on withancestors.itemid=itemlinks2.itemid  where ItemLinks2.Type in (";
    static const char after_t2[] =
        ")))select";
    static const char pre_l2[] =
        "(A.Id in WithAncestors OR A.Id in (select ListItemsExemptionForPlaylists.ListId from ListItems ListItemsExemptionForPlaylists join ancestorids2 AncestorIdExemptionForPlaylists on ListItemsExemptionForPlaylists.ListItemId=AncestorIdExemptionForPlaylists.itemid and AncestorIdExemptionForPlaylists.AncestorId in (";
    static const char after_l2[] =
        ")) OR A.Id in (select PersonId from itemPeople2 where ItemId in WithAncestors) OR A.Id in WithItemLinkItemIds)";
    emby_span a;
    emby_span b;
    emby_span c;
    emby_span d;
    emby_span e;
    emby_span f;

    memset(slots, 0, sizeof(*slots));
    if (!find_unique_token_after(sql, len, 0, pre_l1, &a)) return 0;
    if (!find_unique_token_after(sql, len, a.end, after_l1, &b)) return 0;
    if (!find_unique_token_after(sql, len, b.end, after_t1, &c)) return 0;
    if (!find_unique_token_after(sql, len, c.end, after_t2, &d)) return 0;
    if (!find_unique_token_after(sql, len, d.end, pre_l2, &e)) return 0;
    if (!find_unique_token_after(sql, len, e.end, after_l2, &f)) return 0;

    slots->l1.start = a.end;
    slots->l1.end = b.start;
    slots->t1.start = b.end;
    slots->t1.end = c.start;
    slots->t2.start = c.end;
    slots->t2.end = d.start;
    slots->l2.start = e.end;
    slots->l2.end = f.start;
    slots->membership.start = e.start;
    slots->membership.end = f.end;

    if (!validate_numeric_slot(sql, &slots->l1)) return 0;
    if (!validate_numeric_slot(sql, &slots->t1)) return 0;
    if (!validate_numeric_slot(sql, &slots->t2)) return 0;
    if (!validate_numeric_slot(sql, &slots->l2)) return 0;
    return 1;
}

static int add_size(size_t *acc, size_t v) {
    if (*acc > SIZE_MAX - v) return 0;
    *acc += v;
    return 1;
}

typedef enum emby_slot_ref {
    EMBY_SLOT_L1 = 0,
    EMBY_SLOT_L2,
    EMBY_SLOT_T1,
    EMBY_SLOT_T2
} emby_slot_ref;

static const char *const EMBY_EXISTS_PARTS[] = {
    "(EXISTS (SELECT 1 FROM AncestorIds2 WHERE AncestorIds2.itemid = A.Id AND AncestorIds2.AncestorId in (",
    ")) OR  exists (select 1 from ListItems join ancestorids2 on ListItems.ListItemId=ancestorids2.itemid and ancestorids2.AncestorId in (",
    ") where ListItems.ListId=A.Id) OR EXISTS (SELECT 1 FROM itemPeople2 JOIN AncestorIds2 ON AncestorIds2.itemid = itemPeople2.ItemId WHERE itemPeople2.PersonId = A.Id and AncestorIds2.AncestorId in (",
    ")) OR Exists (select 1 From ItemLinks2 join ancestorids2 on ancestorids2.itemid=itemlinks2.itemid and ancestorids2.ancestorid in (",
    ")  where ItemLinks2.LinkedId = A.Id AND ItemLinks2.Type in (",
    ")) OR Exists (select 1 from ItemLinks2 ItemLinks2TwoLevel where exists (select 1 From ItemLinks2 join ancestorids2 on ancestorids2.itemid=itemlinks2.itemid and ancestorids2.ancestorid in (",
    ")  where itemlinks2.linkedid = itemlinks2twolevel.itemid AND ItemLinks2.Type in (",
    ")) and ItemLinks2TwoLevel.LinkedId=A.Id))"
};

static const emby_slot_ref EMBY_EXISTS_SLOT_ORDER[] = {
    EMBY_SLOT_L1,
    EMBY_SLOT_L2,
    EMBY_SLOT_L1,
    EMBY_SLOT_L1,
    EMBY_SLOT_T1,
    EMBY_SLOT_L1,
    EMBY_SLOT_T2
};

static const emby_span *slot_by_ref(const emby_slots *slots, emby_slot_ref ref) {
    switch (ref) {
        case EMBY_SLOT_L1:
            return &slots->l1;
        case EMBY_SLOT_L2:
            return &slots->l2;
        case EMBY_SLOT_T1:
            return &slots->t1;
        case EMBY_SLOT_T2:
            return &slots->t2;
        default:
            return &slots->l1;
    }
}

static void append_bytes(char **p, const char *z, size_t n) {
    if (n) {
        memcpy(*p, z, n);
        *p += n;
    }
}

static void append_slot(char **p, const char *sql, const emby_span *slot) {
    append_bytes(p, sql + slot->start, slot->end - slot->start);
}

static size_t exists_arms_static_len(void) {
    size_t i;
    size_t n = 0;
    for (i = 0; i < sizeof(EMBY_EXISTS_PARTS) / sizeof(EMBY_EXISTS_PARTS[0]); i++) {
        n += strlen(EMBY_EXISTS_PARTS[i]);
    }
    return n;
}

static char *build_exists_arms(const char *sql, const emby_slots *slots, size_t *out_len) {
    size_t n = exists_arms_static_len();
    char *buf;
    char *p;
    size_t i;

    for (i = 0; i < sizeof(EMBY_EXISTS_SLOT_ORDER) / sizeof(EMBY_EXISTS_SLOT_ORDER[0]); i++) {
        const emby_span *slot = slot_by_ref(slots, EMBY_EXISTS_SLOT_ORDER[i]);
        if (!add_size(&n, slot->end - slot->start)) return NULL;
    }
    buf = (char *)malloc(n + 1);
    if (!buf) return NULL;
    p = buf;
    for (i = 0; i < sizeof(EMBY_EXISTS_SLOT_ORDER) / sizeof(EMBY_EXISTS_SLOT_ORDER[0]); i++) {
        append_bytes(&p, EMBY_EXISTS_PARTS[i], strlen(EMBY_EXISTS_PARTS[i]));
        append_slot(&p, sql, slot_by_ref(slots, EMBY_EXISTS_SLOT_ORDER[i]));
    }
    append_bytes(&p, EMBY_EXISTS_PARTS[i], strlen(EMBY_EXISTS_PARTS[i]));
    *p = 0;
    *out_len = (size_t)(p - buf);
    return buf;
}

typedef enum emby_exists_arm_id {
    EMBY_EXISTS_ARM_ANCESTOR = 0,
    EMBY_EXISTS_ARM_PEOPLE,
    EMBY_EXISTS_ARM_LINKS_ONE_LEVEL,
    EMBY_EXISTS_ARM_LINKS_TWO_LEVEL,
    EMBY_EXISTS_ARM_PEOPLE_410,
    EMBY_EXISTS_ARM_LINKS_ONE_LEVEL_410,
    EMBY_EXISTS_ARM_LINKS_TWO_LEVEL_410,
    EMBY_EXISTS_ARM_PERSON_LIST_ANCESTORS,
    EMBY_EXISTS_ARM_PERSON_LIST_LINKS
} emby_exists_arm_id;

static const char EMBY_EXISTS_ANCESTOR_0[] =
    "EXISTS (SELECT 1 FROM AncestorIds2 WHERE AncestorIds2.itemid = A.Id AND AncestorIds2.AncestorId in (";
static const char EMBY_EXISTS_ANCESTOR_1[] = "))";

static const char EMBY_EXISTS_PEOPLE_0[] =
    "EXISTS (SELECT 1 FROM itemPeople2 JOIN AncestorIds2 ON AncestorIds2.itemid = itemPeople2.ItemId WHERE itemPeople2.PersonId = A.Id and AncestorIds2.AncestorId in (";
static const char EMBY_EXISTS_PEOPLE_1[] = "))";

static const char EMBY_EXISTS_LINKS_ONE_0[] =
    "Exists (select 1 From ItemLinks2 join ancestorids2 on ancestorids2.itemid=itemlinks2.itemid and ancestorids2.ancestorid in (";
static const char EMBY_EXISTS_LINKS_ONE_1[] =
    ")  where ItemLinks2.LinkedId = A.Id AND ItemLinks2.Type in (";
static const char EMBY_EXISTS_LINKS_ONE_2[] = "))";

static const char EMBY_EXISTS_LINKS_TWO_0[] =
    "Exists (select 1 from ItemLinks2 ItemLinks2TwoLevel where exists (select 1 From ItemLinks2 join ancestorids2 on ancestorids2.itemid=itemlinks2.itemid and ancestorids2.ancestorid in (";
static const char EMBY_EXISTS_LINKS_TWO_1[] =
    ")  where itemlinks2.linkedid = itemlinks2twolevel.itemid AND ItemLinks2.Type in (";
static const char EMBY_EXISTS_LINKS_TWO_2[] =
    ")) and ItemLinks2TwoLevel.LinkedId=A.Id)";

/* Emby 4.10.3 People: one correlated EXISTS over ItemPeople2 joined to
 * MediaItems keeps the type list and probes the ancestors per item. */
static const char EMBY_EXISTS_PEOPLE_410_0[] =
    "EXISTS (SELECT 1 FROM ItemPeople2 JOIN MediaItems MediaItemsInnerPeople ON MediaItemsInnerPeople.Id = ItemPeople2.ItemId WHERE ItemPeople2.PersonId = A.Id AND MediaItemsInnerPeople.Type in (";
static const char EMBY_EXISTS_PEOPLE_410_1[] =
    ") AND EXISTS (SELECT 1 FROM AncestorIds2 WHERE AncestorIds2.itemid = MediaItemsInnerPeople.Id AND AncestorIds2.AncestorId in (";
static const char EMBY_EXISTS_PEOPLE_410_2[] = ")))";

/* Emby 4.10.3 links search: the arms carry the CTE's inner MediaItems join
 * (slot mid: the CASE unplayed-series predicate, the ancestor membership,
 * and the LEFT JOIN UserDatas) verbatim; that UserDatas alias shadows the
 * outer one inside the arm, as it did inside the CTE. */
static const char EMBY_EXISTS_LINKS_ONE_410_0[] =
    "Exists (select 1 From ItemLinks2 join MediaItems MediaItemsInnerItemLinks on MediaItemsInnerItemLinks.Id=ItemLinks2.ItemId and ";
static const char EMBY_EXISTS_LINKS_ONE_410_1[] =
    " where ItemLinks2.LinkedId = A.Id AND ItemLinks2.Type=";
static const char EMBY_EXISTS_LINKS_ONE_410_2[] = ")";
static const char EMBY_EXISTS_LINKS_TWO_410_0[] =
    "Exists (select 1 from ItemLinks2 ItemLinks2TwoLevel where exists (select 1 From ItemLinks2 join MediaItems MediaItemsInnerItemLinks on MediaItemsInnerItemLinks.Id=ItemLinks2.ItemId and ";
static const char EMBY_EXISTS_LINKS_TWO_410_1[] =
    " where itemlinks2.linkedid = itemlinks2twolevel.itemid AND ItemLinks2.Type in (";
static const char EMBY_EXISTS_LINKS_TWO_410_2[] =
    ")) and ItemLinks2TwoLevel.LinkedId=A.Id)";

/* Emby 4.10.3 person list: the membership arm probes each CTE per row. The
 * CTE column names (itemid, LinkedId) come from the CTE definitions the
 * matcher has checked. */
static const char EMBY_EXISTS_PERSON_LIST_ANCESTORS[] =
    "EXISTS (SELECT 1 FROM WithAncestors WAx WHERE WAx.itemid=A.Id)";
static const char EMBY_EXISTS_PERSON_LIST_LINKS[] =
    "EXISTS (SELECT 1 FROM WithItemLinkItemIds WLx WHERE WLx.LinkedId=A.Id)";

static const char EMBY_EXISTS_JOIN[] = " OR ";

static int exists_arm_len(
    const emby_slots *slots,
    emby_exists_arm_id arm,
    size_t *n
) {
    switch (arm) {
        case EMBY_EXISTS_ARM_ANCESTOR:
            return add_size(n, strlen(EMBY_EXISTS_ANCESTOR_0)) &&
                   add_size(n, slots->l1.end - slots->l1.start) &&
                   add_size(n, strlen(EMBY_EXISTS_ANCESTOR_1));
        case EMBY_EXISTS_ARM_PEOPLE:
            return add_size(n, strlen(EMBY_EXISTS_PEOPLE_0)) &&
                   add_size(n, slots->l1.end - slots->l1.start) &&
                   add_size(n, strlen(EMBY_EXISTS_PEOPLE_1));
        case EMBY_EXISTS_ARM_LINKS_ONE_LEVEL:
            return add_size(n, strlen(EMBY_EXISTS_LINKS_ONE_0)) &&
                   add_size(n, slots->l1.end - slots->l1.start) &&
                   add_size(n, strlen(EMBY_EXISTS_LINKS_ONE_1)) &&
                   add_size(n, slots->t1.end - slots->t1.start) &&
                   add_size(n, strlen(EMBY_EXISTS_LINKS_ONE_2));
        case EMBY_EXISTS_ARM_LINKS_TWO_LEVEL:
            return add_size(n, strlen(EMBY_EXISTS_LINKS_TWO_0)) &&
                   add_size(n, slots->l1.end - slots->l1.start) &&
                   add_size(n, strlen(EMBY_EXISTS_LINKS_TWO_1)) &&
                   add_size(n, slots->t2.end - slots->t2.start) &&
                   add_size(n, strlen(EMBY_EXISTS_LINKS_TWO_2));
        case EMBY_EXISTS_ARM_PEOPLE_410:
            return add_size(n, strlen(EMBY_EXISTS_PEOPLE_410_0)) &&
                   add_size(n, slots->t1.end - slots->t1.start) &&
                   add_size(n, strlen(EMBY_EXISTS_PEOPLE_410_1)) &&
                   add_size(n, slots->l1.end - slots->l1.start) &&
                   add_size(n, strlen(EMBY_EXISTS_PEOPLE_410_2));
        case EMBY_EXISTS_ARM_LINKS_ONE_LEVEL_410:
            return add_size(n, strlen(EMBY_EXISTS_LINKS_ONE_410_0)) &&
                   add_size(n, slots->mid.end - slots->mid.start) &&
                   add_size(n, strlen(EMBY_EXISTS_LINKS_ONE_410_1)) &&
                   add_size(n, slots->t1.end - slots->t1.start) &&
                   add_size(n, strlen(EMBY_EXISTS_LINKS_ONE_410_2));
        case EMBY_EXISTS_ARM_LINKS_TWO_LEVEL_410:
            return add_size(n, strlen(EMBY_EXISTS_LINKS_TWO_410_0)) &&
                   add_size(n, slots->mid.end - slots->mid.start) &&
                   add_size(n, strlen(EMBY_EXISTS_LINKS_TWO_410_1)) &&
                   add_size(n, slots->t2.end - slots->t2.start) &&
                   add_size(n, strlen(EMBY_EXISTS_LINKS_TWO_410_2));
        case EMBY_EXISTS_ARM_PERSON_LIST_ANCESTORS:
            return add_size(n, strlen(EMBY_EXISTS_PERSON_LIST_ANCESTORS));
        case EMBY_EXISTS_ARM_PERSON_LIST_LINKS:
            return add_size(n, strlen(EMBY_EXISTS_PERSON_LIST_LINKS));
        default:
            return 0;
    }
}

static int append_exists_arm(
    char **p,
    const char *sql,
    const emby_slots *slots,
    emby_exists_arm_id arm
) {
    switch (arm) {
        case EMBY_EXISTS_ARM_ANCESTOR:
            append_bytes(p, EMBY_EXISTS_ANCESTOR_0, strlen(EMBY_EXISTS_ANCESTOR_0));
            append_slot(p, sql, &slots->l1);
            append_bytes(p, EMBY_EXISTS_ANCESTOR_1, strlen(EMBY_EXISTS_ANCESTOR_1));
            return 1;
        case EMBY_EXISTS_ARM_PEOPLE:
            append_bytes(p, EMBY_EXISTS_PEOPLE_0, strlen(EMBY_EXISTS_PEOPLE_0));
            append_slot(p, sql, &slots->l1);
            append_bytes(p, EMBY_EXISTS_PEOPLE_1, strlen(EMBY_EXISTS_PEOPLE_1));
            return 1;
        case EMBY_EXISTS_ARM_LINKS_ONE_LEVEL:
            append_bytes(p, EMBY_EXISTS_LINKS_ONE_0, strlen(EMBY_EXISTS_LINKS_ONE_0));
            append_slot(p, sql, &slots->l1);
            append_bytes(p, EMBY_EXISTS_LINKS_ONE_1, strlen(EMBY_EXISTS_LINKS_ONE_1));
            append_slot(p, sql, &slots->t1);
            append_bytes(p, EMBY_EXISTS_LINKS_ONE_2, strlen(EMBY_EXISTS_LINKS_ONE_2));
            return 1;
        case EMBY_EXISTS_ARM_LINKS_TWO_LEVEL:
            append_bytes(p, EMBY_EXISTS_LINKS_TWO_0, strlen(EMBY_EXISTS_LINKS_TWO_0));
            append_slot(p, sql, &slots->l1);
            append_bytes(p, EMBY_EXISTS_LINKS_TWO_1, strlen(EMBY_EXISTS_LINKS_TWO_1));
            append_slot(p, sql, &slots->t2);
            append_bytes(p, EMBY_EXISTS_LINKS_TWO_2, strlen(EMBY_EXISTS_LINKS_TWO_2));
            return 1;
        case EMBY_EXISTS_ARM_PEOPLE_410:
            append_bytes(p, EMBY_EXISTS_PEOPLE_410_0, strlen(EMBY_EXISTS_PEOPLE_410_0));
            append_slot(p, sql, &slots->t1);
            append_bytes(p, EMBY_EXISTS_PEOPLE_410_1, strlen(EMBY_EXISTS_PEOPLE_410_1));
            append_slot(p, sql, &slots->l1);
            append_bytes(p, EMBY_EXISTS_PEOPLE_410_2, strlen(EMBY_EXISTS_PEOPLE_410_2));
            return 1;
        case EMBY_EXISTS_ARM_LINKS_ONE_LEVEL_410:
            append_bytes(p, EMBY_EXISTS_LINKS_ONE_410_0, strlen(EMBY_EXISTS_LINKS_ONE_410_0));
            append_slot(p, sql, &slots->mid);
            append_bytes(p, EMBY_EXISTS_LINKS_ONE_410_1, strlen(EMBY_EXISTS_LINKS_ONE_410_1));
            append_slot(p, sql, &slots->t1);
            append_bytes(p, EMBY_EXISTS_LINKS_ONE_410_2, strlen(EMBY_EXISTS_LINKS_ONE_410_2));
            return 1;
        case EMBY_EXISTS_ARM_LINKS_TWO_LEVEL_410:
            append_bytes(p, EMBY_EXISTS_LINKS_TWO_410_0, strlen(EMBY_EXISTS_LINKS_TWO_410_0));
            append_slot(p, sql, &slots->mid);
            append_bytes(p, EMBY_EXISTS_LINKS_TWO_410_1, strlen(EMBY_EXISTS_LINKS_TWO_410_1));
            append_slot(p, sql, &slots->t2);
            append_bytes(p, EMBY_EXISTS_LINKS_TWO_410_2, strlen(EMBY_EXISTS_LINKS_TWO_410_2));
            return 1;
        case EMBY_EXISTS_ARM_PERSON_LIST_ANCESTORS:
            append_bytes(
                p, EMBY_EXISTS_PERSON_LIST_ANCESTORS,
                strlen(EMBY_EXISTS_PERSON_LIST_ANCESTORS)
            );
            return 1;
        case EMBY_EXISTS_ARM_PERSON_LIST_LINKS:
            append_bytes(
                p, EMBY_EXISTS_PERSON_LIST_LINKS,
                strlen(EMBY_EXISTS_PERSON_LIST_LINKS)
            );
            return 1;
        default:
            return 0;
    }
}

static char *build_exists_arms_for_family(
    const char *sql,
    const emby_slots *slots,
    const emby_exists_arm_id *arms,
    size_t arm_count,
    int wrap_outer,
    size_t *out_len
) {
    size_t n = 0;
    size_t i;
    char *buf;
    char *p;

    if (arm_count == 0) return NULL;
    if (wrap_outer && !add_size(&n, 2)) return NULL;
    for (i = 0; i < arm_count; i++) {
        if (i > 0 && !add_size(&n, strlen(EMBY_EXISTS_JOIN))) return NULL;
        if (!exists_arm_len(slots, arms[i], &n)) return NULL;
    }
    buf = (char *)malloc(n + 1);
    if (!buf) return NULL;
    p = buf;
    if (wrap_outer) *p++ = '(';
    for (i = 0; i < arm_count; i++) {
        if (i > 0) append_bytes(&p, EMBY_EXISTS_JOIN, strlen(EMBY_EXISTS_JOIN));
        if (!append_exists_arm(&p, sql, slots, arms[i])) {
            free(buf);
            return NULL;
        }
    }
    if (wrap_outer) *p++ = ')';
    *p = 0;
    *out_len = (size_t)(p - buf);
    return buf;
}

static const char EMBY_ANCHOR_PRE_L1[] =
    "WithAncestors AS (SELECT itemid FROM AncestorIds2 WHERE AncestorId in (";
static const char EMBY_ANCHOR_PRE_L1_SCALAR[] =
    "WithAncestors AS (SELECT itemid FROM AncestorIds2 WHERE AncestorId=";
static const char EMBY_ANCHOR_LINKS_CTE_IN[] =
    ") ),WithItemLinkItemIds AS (select ItemLinks2.LinkedId From ItemLinks2 join withancestors on withancestors.itemid=itemlinks2.itemid  where ItemLinks2.Type in (";
static const char EMBY_ANCHOR_LINKS_CTE_EQ[] =
    ") ),WithItemLinkItemIds AS (select ItemLinks2.LinkedId From ItemLinks2 join withancestors on withancestors.itemid=itemlinks2.itemid  where ItemLinks2.Type=";
static const char EMBY_ANCHOR_TWOLEVEL_BARE[] =
    "union select ItemLinks2TwoLevel.LinkedId from ItemLinks2 ItemLinks2TwoLevel where itemid in (select ItemLinks2.LinkedId From ItemLinks2 join withancestors on withancestors.itemid=itemlinks2.itemid  where ItemLinks2.Type in (";
static const char EMBY_ANCHOR_CTE_END3[] = ")))select";
static const char EMBY_ANCHOR_CTE_END2[] = "))select";
static const char EMBY_ANCHOR_SELECT_AFTER_L1[] = ") )select";
static const char EMBY_ANCHOR_SIMILAR_AFTER_L1[] = ") ),SimB_Ids AS (";
static const char EMBY_MEMBER_LINKS[] = "A.Id in WithItemLinkItemIds";
static const char EMBY_MEMBER_ANCESTORS[] = "A.Id in WithAncestors";
static const char EMBY_MEMBER_FAVORITES[] =
    "(A.Id in WithAncestors OR A.Id in WithItemLinkItemIds)";
static const char EMBY_MEMBER_PEOPLE[] =
    "A.Id in (select PersonId from itemPeople2 where ItemId in WithAncestors)";
static const char EMBY_MEMBER_PEOPLE_410_PRE[] =
    "A.Id in (Select PersonId from ItemPeople2 where ItemId in (select Id from MediaItems MediaItemsInnerPeople where MediaItemsInnerPeople.Type in (";
static const char EMBY_MEMBER_PEOPLE_410_POST[] =
    ") AND MediaItemsInnerPeople.Id in WithAncestors))";
static const char EMBY_ANCHOR_LINKS_410_CTE[] =
    ") ),WithItemLinkItemIds AS (select ItemLinks2.LinkedId From ItemLinks2 join MediaItems MediaItemsInnerItemLinks on MediaItemsInnerItemLinks.Id=ItemLinks2.ItemId and ";
static const char EMBY_ANCHOR_LINKS_410_TYPE1[] = "where ItemLinks2.Type=";
static const char EMBY_ANCHOR_LINKS_410_TWO[] =
    "union select ItemLinks2TwoLevel.LinkedId from ItemLinks2 ItemLinks2TwoLevel where itemid in (select ItemLinks2.LinkedId From ItemLinks2 join MediaItems MediaItemsInnerItemLinks on MediaItemsInnerItemLinks.Id=ItemLinks2.ItemId and ";
static const char EMBY_ANCHOR_LINKS_410_TYPE2[] = "where ItemLinks2.Type in (";
static const char EMBY_LINKS_410_MID_0[] =
    "(select case when MediaItemsInnerItemLinks.Type=6 then (MediaItemsInnerItemLinks.PresentationUniqueKey in (select S.SeriesPresentationUniqueKey from MediaItems S left join UserDatas UD on S.UserDataKeyId=UD.UserDataKeyId And UD.UserId=";
static const char EMBY_LINKS_410_MID_1[] =
    " where (UD.Played=0 or UD.Played is null) and S.Type=8 and S.SeriesPresentationUniqueKey not null)) else (UserDatas.Played=0 or UserDatas.Played is null) end) AND MediaItemsInnerItemLinks.Id in WithAncestors  left join UserDatas on MediaItemsInnerItemLinks.UserDataKeyId=UserDatas.UserDataKeyId And UserDatas.UserId=";
static const char EMBY_ANCHOR_RESUME_GROUP[] = " Group by coalesce(";
static const char EMBY_GUARD_RESUME_LASTWATCHED_NOT_NULL[] =
    "AND LastWatchedEpisodes.LastPlayedDateInt not null";
static const char EMBY_ANCHOR_RESUME_TAIL[] =
    "Group by coalesce(A.SeriesPresentationUniqueKey, A.PresentationUniqueKey) ORDER BY COALESCE(lastwatchedepisodes.lastplayeddateint, userdatas.lastplayeddateint, 0) DESC,Min(EpisodeAbsoluteIndexNumber) ASC LIMIT";
static const char EMBY_ANCHOR_RESUME_SIMPLE_TAIL[] =
    "AND A.Id in WithAncestors Group by A.PresentationUniqueKey ORDER BY UserDatas.LastPlayedDateInt DESC LIMIT";
static const char EMBY_ANCHOR_SIMILAR_TAIL[] =
    "Group by A.PresentationUniqueKey ORDER BY SimilarityScore DESC,RANDOM() ASC LIMIT";
static const char EMBY_GUARD_PLAYLISTS[] = "ListItemsExemptionForPlaylists";

static const char EMBY_TYPE_EPISODES_LATEST[] = "where A.Type=8 ";
static const char EMBY_TYPE_MOVIES_LATEST[] = "where A.Type=5 ";
static const char EMBY_TYPE_MIXED_LATEST[] = "where A.Type in (8,5) ";
static const char EMBY_ANCHOR_LATEST_SELECT[] = ") )select ";
static const char EMBY_ANCHOR_LATEST_SELECT_SCALAR[] = ")select ";
static const char EMBY_ANCHOR_LATEST_FROM[] =
    "from mediaitems A left join UserDatas on A.UserDataKeyId=UserDatas.UserDataKeyId And UserDatas.UserId=";
static const char EMBY_ANCHOR_LATEST_TAIL[] =
    "where A.Type=8 AND Coalesce(UserDatas.played, 0)=0 AND A.Id in WithAncestors Group by coalesce(A.SeriesPresentationUniqueKey, A.PresentationUniqueKey) ORDER BY MAX(A.DateCreated) DESC LIMIT";
static const char EMBY_ANCHOR_MOVIES_LATEST_TAIL[] =
    "where A.Type=5 AND Coalesce(UserDatas.played, 0)=0 AND A.Id in WithAncestors Group by A.PresentationUniqueKey ORDER BY A.DateCreated DESC LIMIT";
static const char EMBY_ANCHOR_MIXED_LATEST_TAIL[] =
    "where A.Type in (8,5) AND Coalesce(UserDatas.played, 0)=0 AND A.Id in WithAncestors Group by coalesce(A.SeriesPresentationUniqueKey, A.PresentationUniqueKey) ORDER BY MAX(A.DateCreated) DESC LIMIT";
/* Emby 4.10.3 writes the played filter as
 * "(UserDatas.Played=0 or UserDatas.Played is null)", which selects the same
 * rows as Coalesce(UserDatas.played, 0)=0, and orders the movies groups by
 * MAX(A.DateCreated). Each tail is accepted whole, beside the 4.9.x tail. */
static const char EMBY_ANCHOR_LATEST_TAIL_410[] =
    "where A.Type=8 AND (UserDatas.Played=0 or UserDatas.Played is null) AND A.Id in WithAncestors Group by coalesce(A.SeriesPresentationUniqueKey, A.PresentationUniqueKey) ORDER BY MAX(A.DateCreated) DESC LIMIT";
static const char EMBY_ANCHOR_MOVIES_LATEST_TAIL_410[] =
    "where A.Type=5 AND (UserDatas.Played=0 or UserDatas.Played is null) AND A.Id in WithAncestors Group by A.PresentationUniqueKey ORDER BY MAX(A.DateCreated) DESC LIMIT";
static const char EMBY_ANCHOR_MIXED_LATEST_TAIL_410[] =
    "where A.Type in (8,5) AND (UserDatas.Played=0 or UserDatas.Played is null) AND A.Id in WithAncestors Group by coalesce(A.SeriesPresentationUniqueKey, A.PresentationUniqueKey) ORDER BY MAX(A.DateCreated) DESC LIMIT";
static const char EMBY_MIXED_LATEST_PROJECTION[] =
    "A.type,A.Id,A.IndexNumber,A.Name,A.ParentIndexNumber,A.RunTimeTicks,A.ParentId,A.SeriesName,A.AlbumId,A.SeriesId,A.Images,A.SortIndexNumber,A.SortParentIndexNumber,A.IndexNumberEnd,UserDatas.IsFavorite,UserDatas.Played,UserDatas.PlaybackPositionTicks,UserDatas.AudioStreamIndex,UserDatas.SubtitleStreamIndex ";
/* Correctness relies on Emby's UserDatas PK uniqueness on (UserDataKeyId, UserId). */
static const char EMBY_EPISODES_LATEST_LITERAL_TPL_0[] = "WITH ids(id)AS MATERIALIZED(SELECT value FROM json_each('[";
static const char EMBY_EPISODES_LATEST_LITERAL_TPL_1[] = "]')),head2(id,gk,udk)AS NOT MATERIALIZED(SELECT A.Id,coalesce(A.SeriesPresentationUniqueKey,A.PresentationUniqueKey),A.UserDataKeyId FROM MediaItems AS A INDEXED BY idx_dshadow_emby_latest_episodes_dcn_gk WHERE A.Type=8 ORDER BY(A.DateCreated IS NULL)ASC,A.DateCreated DESC,coalesce(A.SeriesPresentationUniqueKey,A.PresentationUniqueKey)ASC,A.Id ASC LIMIT 20000),s1(c)AS MATERIALIZED(SELECT count(*)FROM(SELECT 1 FROM AncestorIds2 AS XC WHERE XC.AncestorId IN(SELECT id FROM ids)LIMIT 20000)),s2(c,wj)AS MATERIALIZED(SELECT c,CASE WHEN c>=20000 THEN(SELECT json_group_array(gk)FROM(SELECT DISTINCT H.gk AS gk FROM head2 AS H WHERE EXISTS(SELECT 1 FROM AncestorIds2 AS X WHERE X.ItemId=H.id AND(X.AncestorId IN(SELECT id FROM ids))IS TRUE LIMIT 1)AND NOT EXISTS(SELECT 1 FROM UserDatas AS U WHERE U.UserDataKeyId=H.udk AND U.UserId=";
static const char EMBY_EPISODES_LATEST_LITERAL_TPL_2[] = " AND U.played<>0)LIMIT ";
static const char EMBY_EPISODES_LATEST_LITERAL_TPL_3[] = "))END FROM s1),dec(path,gj)AS MATERIALIZED(SELECT CASE WHEN c<20000 THEN 1 WHEN json_array_length(wj)>=";
static const char EMBY_EPISODES_LATEST_LITERAL_TPL_4[] = " THEN 2 ELSE 3 END,CASE WHEN json_array_length(wj)>=";
static const char EMBY_EPISODES_LATEST_LITERAL_TPL_5[] = " THEN wj ELSE(SELECT json_group_array(gk)FROM(SELECT coalesce(A.SeriesPresentationUniqueKey,A.PresentationUniqueKey)AS gk FROM AncestorIds2 AS X CROSS JOIN MediaItems AS A WHERE X.AncestorId IN(SELECT id FROM ids)AND A.Id=X.ItemId AND A.Type=8 AND NOT EXISTS(SELECT 1 FROM UserDatas AS U WHERE U.UserDataKeyId=A.UserDataKeyId AND U.UserId=";
static const char EMBY_EPISODES_LATEST_LITERAL_TPL_6[] = " AND U.played<>0)GROUP BY gk ORDER BY(max(A.DateCreated)IS NULL)ASC,max(A.DateCreated)DESC,gk ASC LIMIT ";
static const char EMBY_EPISODES_LATEST_LITERAL_TPL_7[] = "))END FROM s2),ranked(id)AS MATERIALIZED(SELECT(SELECT B.Id FROM MediaItems AS B INDEXED BY idx_dshadow_emby_latest_gk_dc WHERE B.Type=8 AND coalesce(B.SeriesPresentationUniqueKey,B.PresentationUniqueKey)IS G.value AND EXISTS(SELECT 1 FROM AncestorIds2 AS XB WHERE XB.ItemId=B.Id AND(XB.AncestorId IN(SELECT id FROM ids))IS TRUE LIMIT 1)AND NOT EXISTS(SELECT 1 FROM UserDatas AS UB WHERE UB.UserDataKeyId=B.UserDataKeyId AND UB.UserId=";
static const char EMBY_EPISODES_LATEST_LITERAL_TPL_8[] = " AND UB.played<>0)ORDER BY B.DateCreated DESC,B.Id ASC LIMIT 1)FROM dec AS D,json_each(D.gj)AS G LIMIT ";
static const char EMBY_EPISODES_LATEST_LITERAL_TPL_9[] = ")SELECT ";
static const char EMBY_EPISODES_LATEST_LITERAL_TPL_10[] = "FROM ranked AS R JOIN MediaItems AS A ON A.Id=R.id LEFT JOIN UserDatas ON A.UserDataKeyId=UserDatas.UserDataKeyId AND UserDatas.UserId=";
static const char EMBY_EPISODES_LATEST_LITERAL_TPL_11[] = " ORDER BY(A.DateCreated IS NULL)ASC,A.DateCreated DESC,coalesce(A.SeriesPresentationUniqueKey,A.PresentationUniqueKey)ASC LIMIT ";
static const char EMBY_EPISODES_LATEST_BOUND_TPL_0[] = "WITH args(row_limit,use_rewrite)AS MATERIALIZED(SELECT column1,column1 BETWEEN 1 AND 32 FROM(VALUES(";
static const char EMBY_EPISODES_LATEST_BOUND_TPL_1[] = "))),ids(id)AS MATERIALIZED(SELECT value FROM json_each(CASE WHEN(SELECT use_rewrite FROM args)IS TRUE THEN '[";
static const char EMBY_EPISODES_LATEST_BOUND_TPL_2[] = "]' ELSE '[]' END)),head2(id,gk,udk)AS NOT MATERIALIZED(SELECT A.Id,coalesce(A.SeriesPresentationUniqueKey,A.PresentationUniqueKey),A.UserDataKeyId FROM MediaItems AS A INDEXED BY idx_dshadow_emby_latest_episodes_dcn_gk WHERE A.Type=8 ORDER BY(A.DateCreated IS NULL)ASC,A.DateCreated DESC,coalesce(A.SeriesPresentationUniqueKey,A.PresentationUniqueKey)ASC,A.Id ASC LIMIT CASE WHEN(SELECT use_rewrite FROM args)IS TRUE THEN 20000 ELSE 0 END),s1(c)AS MATERIALIZED(SELECT count(*)FROM(SELECT 1 FROM AncestorIds2 AS XC WHERE XC.AncestorId IN(SELECT id FROM ids)LIMIT CASE WHEN(SELECT use_rewrite FROM args)IS TRUE THEN 20000 ELSE 0 END)WHERE(SELECT use_rewrite FROM args)IS TRUE),s2(c,wj)AS MATERIALIZED(SELECT c,CASE WHEN c>=20000 THEN(SELECT json_group_array(gk)FROM(SELECT DISTINCT H.gk AS gk FROM head2 AS H WHERE EXISTS(SELECT 1 FROM AncestorIds2 AS X WHERE X.ItemId=H.id AND(X.AncestorId IN(SELECT id FROM ids))IS TRUE LIMIT 1)AND NOT EXISTS(SELECT 1 FROM UserDatas AS U WHERE U.UserDataKeyId=H.udk AND U.UserId=";
static const char EMBY_EPISODES_LATEST_BOUND_TPL_3[] = " AND U.played<>0)LIMIT CASE WHEN(SELECT use_rewrite FROM args)IS TRUE THEN(SELECT row_limit FROM args)ELSE 0 END))END FROM s1 WHERE(SELECT use_rewrite FROM args)IS TRUE),dec(path,gj)AS MATERIALIZED(SELECT CASE WHEN c<20000 THEN 1 WHEN json_array_length(wj)>=(SELECT row_limit FROM args)THEN 2 ELSE 3 END,CASE WHEN json_array_length(wj)>=(SELECT row_limit FROM args)THEN wj ELSE(SELECT json_group_array(gk)FROM(SELECT coalesce(A.SeriesPresentationUniqueKey,A.PresentationUniqueKey)AS gk FROM AncestorIds2 AS X CROSS JOIN MediaItems AS A WHERE X.AncestorId IN(SELECT id FROM ids)AND A.Id=X.ItemId AND A.Type=8 AND NOT EXISTS(SELECT 1 FROM UserDatas AS U WHERE U.UserDataKeyId=A.UserDataKeyId AND U.UserId=";
static const char EMBY_EPISODES_LATEST_BOUND_TPL_4[] = " AND U.played<>0)GROUP BY gk ORDER BY(max(A.DateCreated)IS NULL)ASC,max(A.DateCreated)DESC,gk ASC LIMIT CASE WHEN(SELECT use_rewrite FROM args)IS TRUE THEN(SELECT row_limit FROM args)ELSE 0 END))END FROM s2 WHERE(SELECT use_rewrite FROM args)IS TRUE),ranked(id)AS MATERIALIZED(SELECT(SELECT B.Id FROM MediaItems AS B INDEXED BY idx_dshadow_emby_latest_gk_dc WHERE B.Type=8 AND coalesce(B.SeriesPresentationUniqueKey,B.PresentationUniqueKey)IS G.value AND EXISTS(SELECT 1 FROM AncestorIds2 AS XB WHERE XB.ItemId=B.Id AND(XB.AncestorId IN(SELECT id FROM ids))IS TRUE LIMIT 1)AND NOT EXISTS(SELECT 1 FROM UserDatas AS UB WHERE UB.UserDataKeyId=B.UserDataKeyId AND UB.UserId=";
static const char EMBY_EPISODES_LATEST_BOUND_TPL_5[] = " AND UB.played<>0)ORDER BY B.DateCreated DESC,B.Id ASC LIMIT 1)FROM dec AS D,json_each(D.gj)AS G LIMIT CASE WHEN(SELECT use_rewrite FROM args)IS TRUE THEN 32 ELSE 0 END)SELECT * FROM(SELECT ";
static const char EMBY_EPISODES_LATEST_BOUND_TPL_6[] = "FROM ranked AS R JOIN MediaItems AS A ON A.Id=R.id LEFT JOIN UserDatas ON A.UserDataKeyId=UserDatas.UserDataKeyId AND UserDatas.UserId=";
static const char EMBY_EPISODES_LATEST_BOUND_TPL_7[] = " ORDER BY(A.DateCreated IS NULL)ASC,A.DateCreated DESC,coalesce(A.SeriesPresentationUniqueKey,A.PresentationUniqueKey)ASC LIMIT CASE WHEN(SELECT use_rewrite FROM args)IS TRUE THEN(SELECT row_limit FROM args)ELSE 0 END)UNION ALL SELECT * FROM(";
static const char EMBY_EPISODES_LATEST_BOUND_TPL_8[] = "CASE WHEN(SELECT use_rewrite FROM args)IS TRUE THEN 0 ELSE(SELECT row_limit FROM args)END)";

static const char EMBY_MOVIES_LATEST_LITERAL_TPL_0[] = "WITH ids(id)AS MATERIALIZED(SELECT value FROM json_each('[";
static const char EMBY_MOVIES_LATEST_LITERAL_TPL_1[] = "]')),head2(id,gk,udk)AS NOT MATERIALIZED(SELECT A.Id,A.PresentationUniqueKey,A.UserDataKeyId FROM MediaItems AS A INDEXED BY idx_dshadow_emby_latest_movies_dcn_puk WHERE A.Type=5 ORDER BY(A.DateCreated IS NULL)ASC,A.DateCreated DESC,A.PresentationUniqueKey ASC,A.Id ASC LIMIT 20000),s1(c)AS MATERIALIZED(SELECT count(*)FROM(SELECT 1 FROM AncestorIds2 AS XC WHERE XC.AncestorId IN(SELECT id FROM ids)LIMIT 20000)),s2(c,wj)AS MATERIALIZED(SELECT c,CASE WHEN c>=20000 THEN(SELECT json_group_array(gk)FROM(SELECT DISTINCT H.gk AS gk FROM head2 AS H WHERE EXISTS(SELECT 1 FROM AncestorIds2 AS X WHERE X.ItemId=H.id AND(X.AncestorId IN(SELECT id FROM ids))IS TRUE LIMIT 1)AND NOT EXISTS(SELECT 1 FROM UserDatas AS U WHERE U.UserDataKeyId=H.udk AND U.UserId=";
static const char EMBY_MOVIES_LATEST_LITERAL_TPL_2[] = " AND U.played<>0)LIMIT ";
static const char EMBY_MOVIES_LATEST_LITERAL_TPL_3[] = "))END FROM s1),dec(path,gj)AS MATERIALIZED(SELECT CASE WHEN c<20000 THEN 1 WHEN json_array_length(wj)>=";
static const char EMBY_MOVIES_LATEST_LITERAL_TPL_4[] = " THEN 2 ELSE 3 END,CASE WHEN json_array_length(wj)>=";
static const char EMBY_MOVIES_LATEST_LITERAL_TPL_5[] = " THEN wj ELSE(SELECT json_group_array(gk)FROM(SELECT A.PresentationUniqueKey AS gk FROM AncestorIds2 AS X CROSS JOIN MediaItems AS A WHERE X.AncestorId IN(SELECT id FROM ids)AND A.Id=X.ItemId AND A.Type=5 AND NOT EXISTS(SELECT 1 FROM UserDatas AS U WHERE U.UserDataKeyId=A.UserDataKeyId AND U.UserId=";
static const char EMBY_MOVIES_LATEST_LITERAL_TPL_6[] = " AND U.played<>0)GROUP BY gk ORDER BY(max(A.DateCreated)IS NULL)ASC,max(A.DateCreated)DESC,gk ASC LIMIT ";
static const char EMBY_MOVIES_LATEST_LITERAL_TPL_7[] = "))END FROM s2),ranked(id)AS MATERIALIZED(SELECT(SELECT B.Id FROM MediaItems AS B INDEXED BY idx_dshadow_emby_latest_movies_puk_dc_cover WHERE B.Type=5 AND B.PresentationUniqueKey IS G.value AND EXISTS(SELECT 1 FROM AncestorIds2 AS XB WHERE XB.ItemId=B.Id AND(XB.AncestorId IN(SELECT id FROM ids))IS TRUE LIMIT 1)AND NOT EXISTS(SELECT 1 FROM UserDatas AS UB WHERE UB.UserDataKeyId=B.UserDataKeyId AND UB.UserId=";
static const char EMBY_MOVIES_LATEST_LITERAL_TPL_8[] = " AND UB.played<>0)ORDER BY B.DateCreated DESC,B.Id ASC LIMIT 1)FROM dec AS D,json_each(D.gj)AS G LIMIT ";
static const char EMBY_MOVIES_LATEST_LITERAL_TPL_9[] = ")SELECT ";
static const char EMBY_MOVIES_LATEST_LITERAL_TPL_10[] = "FROM ranked AS R JOIN MediaItems AS A ON A.Id=R.id LEFT JOIN UserDatas ON A.UserDataKeyId=UserDatas.UserDataKeyId AND UserDatas.UserId=";
static const char EMBY_MOVIES_LATEST_LITERAL_TPL_11[] = " ORDER BY(A.DateCreated IS NULL)ASC,A.DateCreated DESC,A.PresentationUniqueKey ASC LIMIT ";
static const char EMBY_MOVIES_LATEST_BOUND_TPL_0[] = "WITH args(row_limit,use_rewrite)AS MATERIALIZED(SELECT column1,column1 BETWEEN 1 AND 32 FROM(VALUES(";
static const char EMBY_MOVIES_LATEST_BOUND_TPL_1[] = "))),ids(id)AS MATERIALIZED(SELECT value FROM json_each(CASE WHEN(SELECT use_rewrite FROM args)IS TRUE THEN '[";
static const char EMBY_MOVIES_LATEST_BOUND_TPL_2[] = "]' ELSE '[]' END)),head2(id,gk,udk)AS NOT MATERIALIZED(SELECT A.Id,A.PresentationUniqueKey,A.UserDataKeyId FROM MediaItems AS A INDEXED BY idx_dshadow_emby_latest_movies_dcn_puk WHERE A.Type=5 ORDER BY(A.DateCreated IS NULL)ASC,A.DateCreated DESC,A.PresentationUniqueKey ASC,A.Id ASC LIMIT CASE WHEN(SELECT use_rewrite FROM args)IS TRUE THEN 20000 ELSE 0 END),s1(c)AS MATERIALIZED(SELECT count(*)FROM(SELECT 1 FROM AncestorIds2 AS XC WHERE XC.AncestorId IN(SELECT id FROM ids)LIMIT CASE WHEN(SELECT use_rewrite FROM args)IS TRUE THEN 20000 ELSE 0 END)WHERE(SELECT use_rewrite FROM args)IS TRUE),s2(c,wj)AS MATERIALIZED(SELECT c,CASE WHEN c>=20000 THEN(SELECT json_group_array(gk)FROM(SELECT DISTINCT H.gk AS gk FROM head2 AS H WHERE EXISTS(SELECT 1 FROM AncestorIds2 AS X WHERE X.ItemId=H.id AND(X.AncestorId IN(SELECT id FROM ids))IS TRUE LIMIT 1)AND NOT EXISTS(SELECT 1 FROM UserDatas AS U WHERE U.UserDataKeyId=H.udk AND U.UserId=";
static const char EMBY_MOVIES_LATEST_BOUND_TPL_3[] = " AND U.played<>0)LIMIT CASE WHEN(SELECT use_rewrite FROM args)IS TRUE THEN(SELECT row_limit FROM args)ELSE 0 END))END FROM s1 WHERE(SELECT use_rewrite FROM args)IS TRUE),dec(path,gj)AS MATERIALIZED(SELECT CASE WHEN c<20000 THEN 1 WHEN json_array_length(wj)>=(SELECT row_limit FROM args)THEN 2 ELSE 3 END,CASE WHEN json_array_length(wj)>=(SELECT row_limit FROM args)THEN wj ELSE(SELECT json_group_array(gk)FROM(SELECT A.PresentationUniqueKey AS gk FROM AncestorIds2 AS X CROSS JOIN MediaItems AS A WHERE X.AncestorId IN(SELECT id FROM ids)AND A.Id=X.ItemId AND A.Type=5 AND NOT EXISTS(SELECT 1 FROM UserDatas AS U WHERE U.UserDataKeyId=A.UserDataKeyId AND U.UserId=";
static const char EMBY_MOVIES_LATEST_BOUND_TPL_4[] = " AND U.played<>0)GROUP BY gk ORDER BY(max(A.DateCreated)IS NULL)ASC,max(A.DateCreated)DESC,gk ASC LIMIT CASE WHEN(SELECT use_rewrite FROM args)IS TRUE THEN(SELECT row_limit FROM args)ELSE 0 END))END FROM s2 WHERE(SELECT use_rewrite FROM args)IS TRUE),ranked(id)AS MATERIALIZED(SELECT(SELECT B.Id FROM MediaItems AS B INDEXED BY idx_dshadow_emby_latest_movies_puk_dc_cover WHERE B.Type=5 AND B.PresentationUniqueKey IS G.value AND EXISTS(SELECT 1 FROM AncestorIds2 AS XB WHERE XB.ItemId=B.Id AND(XB.AncestorId IN(SELECT id FROM ids))IS TRUE LIMIT 1)AND NOT EXISTS(SELECT 1 FROM UserDatas AS UB WHERE UB.UserDataKeyId=B.UserDataKeyId AND UB.UserId=";
static const char EMBY_MOVIES_LATEST_BOUND_TPL_5[] = " AND UB.played<>0)ORDER BY B.DateCreated DESC,B.Id ASC LIMIT 1)FROM dec AS D,json_each(D.gj)AS G LIMIT CASE WHEN(SELECT use_rewrite FROM args)IS TRUE THEN 32 ELSE 0 END)SELECT * FROM(SELECT ";
static const char EMBY_MOVIES_LATEST_BOUND_TPL_6[] = "FROM ranked AS R JOIN MediaItems AS A ON A.Id=R.id LEFT JOIN UserDatas ON A.UserDataKeyId=UserDatas.UserDataKeyId AND UserDatas.UserId=";
static const char EMBY_MOVIES_LATEST_BOUND_TPL_7[] = " ORDER BY(A.DateCreated IS NULL)ASC,A.DateCreated DESC,A.PresentationUniqueKey ASC LIMIT CASE WHEN(SELECT use_rewrite FROM args)IS TRUE THEN(SELECT row_limit FROM args)ELSE 0 END)UNION ALL SELECT * FROM(";
static const char EMBY_MOVIES_LATEST_BOUND_TPL_8[] = "CASE WHEN(SELECT use_rewrite FROM args)IS TRUE THEN 0 ELSE(SELECT row_limit FROM args)END)";

static const char EMBY_MIXED_LATEST_LITERAL_TPL_0[] = "WITH ids(id)AS MATERIALIZED(SELECT value FROM json_each('[";
static const char EMBY_MIXED_LATEST_LITERAL_TPL_1[] = "]')),head2(id,gk,udk)AS NOT MATERIALIZED(SELECT A.Id,coalesce(A.SeriesPresentationUniqueKey,A.PresentationUniqueKey),A.UserDataKeyId FROM MediaItems AS A INDEXED BY idx_dshadow_emby_latest_mixed_dcn_gk WHERE A.Type IN(8,5)ORDER BY(A.DateCreated IS NULL)ASC,A.DateCreated DESC,coalesce(A.SeriesPresentationUniqueKey,A.PresentationUniqueKey)ASC,A.Id ASC LIMIT 20000),s1(c)AS MATERIALIZED(SELECT count(*)FROM(SELECT 1 FROM AncestorIds2 AS XC WHERE XC.AncestorId IN(SELECT id FROM ids)LIMIT 20000)),s2(c,wj)AS MATERIALIZED(SELECT c,CASE WHEN c>=20000 THEN(SELECT json_group_array(gk)FROM(SELECT DISTINCT H.gk AS gk FROM head2 AS H WHERE EXISTS(SELECT 1 FROM AncestorIds2 AS X WHERE X.ItemId=H.id AND(X.AncestorId IN(SELECT id FROM ids))IS TRUE LIMIT 1)AND NOT EXISTS(SELECT 1 FROM UserDatas AS U WHERE U.UserDataKeyId=H.udk AND U.UserId=";
static const char EMBY_MIXED_LATEST_LITERAL_TPL_2[] = " AND U.played<>0)LIMIT ";
static const char EMBY_MIXED_LATEST_LITERAL_TPL_3[] = "))END FROM s1),dec(path,gj)AS MATERIALIZED(SELECT CASE WHEN c<20000 THEN 1 WHEN json_array_length(wj)>=";
static const char EMBY_MIXED_LATEST_LITERAL_TPL_4[] = " THEN 2 ELSE 3 END,CASE WHEN json_array_length(wj)>=";
static const char EMBY_MIXED_LATEST_LITERAL_TPL_5[] = " THEN wj ELSE(SELECT json_group_array(gk)FROM(SELECT coalesce(A.SeriesPresentationUniqueKey,A.PresentationUniqueKey)AS gk FROM AncestorIds2 AS X CROSS JOIN MediaItems AS A WHERE X.AncestorId IN(SELECT id FROM ids)AND A.Id=X.ItemId AND A.Type IN(8,5)AND NOT EXISTS(SELECT 1 FROM UserDatas AS U WHERE U.UserDataKeyId=A.UserDataKeyId AND U.UserId=";
static const char EMBY_MIXED_LATEST_LITERAL_TPL_6[] = " AND U.played<>0)GROUP BY gk ORDER BY(max(A.DateCreated)IS NULL)ASC,max(A.DateCreated)DESC,gk ASC LIMIT ";
static const char EMBY_MIXED_LATEST_LITERAL_TPL_7[] = "))END FROM s2),ranked(id)AS MATERIALIZED(SELECT(SELECT B.Id FROM MediaItems AS B INDEXED BY idx_dshadow_emby_latest_mixed_gk_dc WHERE B.Type IN(8,5)AND coalesce(B.SeriesPresentationUniqueKey,B.PresentationUniqueKey)IS G.value AND EXISTS(SELECT 1 FROM AncestorIds2 AS XB WHERE XB.ItemId=B.Id AND(XB.AncestorId IN(SELECT id FROM ids))IS TRUE LIMIT 1)AND NOT EXISTS(SELECT 1 FROM UserDatas AS UB WHERE UB.UserDataKeyId=B.UserDataKeyId AND UB.UserId=";
static const char EMBY_MIXED_LATEST_LITERAL_TPL_8[] = " AND UB.played<>0)ORDER BY B.DateCreated DESC,B.Id ASC LIMIT 1)FROM dec AS D,json_each(D.gj)AS G LIMIT ";
static const char EMBY_MIXED_LATEST_LITERAL_TPL_9[] = ")SELECT ";
static const char EMBY_MIXED_LATEST_LITERAL_TPL_10[] = "FROM ranked AS R JOIN MediaItems AS A ON A.Id=R.id LEFT JOIN UserDatas ON A.UserDataKeyId=UserDatas.UserDataKeyId AND UserDatas.UserId=";
static const char EMBY_MIXED_LATEST_LITERAL_TPL_11[] = " ORDER BY(A.DateCreated IS NULL)ASC,A.DateCreated DESC,coalesce(A.SeriesPresentationUniqueKey,A.PresentationUniqueKey)ASC LIMIT ";
static const char EMBY_MIXED_LATEST_USER_BOUND_TPL_0[] = "WITH args(user_id)AS MATERIALIZED(VALUES(";
static const char EMBY_MIXED_LATEST_USER_BOUND_TPL_1[] = ")),ids(id)AS MATERIALIZED(SELECT value FROM json_each('[";
static const char EMBY_MIXED_LATEST_USER_BOUND_TPL_2[] = "]')),head2(id,gk,udk)AS NOT MATERIALIZED(SELECT A.Id,coalesce(A.SeriesPresentationUniqueKey,A.PresentationUniqueKey),A.UserDataKeyId FROM MediaItems AS A INDEXED BY idx_dshadow_emby_latest_mixed_dcn_gk WHERE A.Type IN(8,5)ORDER BY(A.DateCreated IS NULL)ASC,A.DateCreated DESC,coalesce(A.SeriesPresentationUniqueKey,A.PresentationUniqueKey)ASC,A.Id ASC LIMIT 20000),s1(c)AS MATERIALIZED(SELECT count(*)FROM(SELECT 1 FROM AncestorIds2 AS XC WHERE XC.AncestorId IN(SELECT id FROM ids)LIMIT 20000)),s2(c,wj)AS MATERIALIZED(SELECT c,CASE WHEN c>=20000 THEN(SELECT json_group_array(gk)FROM(SELECT DISTINCT H.gk AS gk FROM head2 AS H WHERE EXISTS(SELECT 1 FROM AncestorIds2 AS X WHERE X.ItemId=H.id AND(X.AncestorId IN(SELECT id FROM ids))IS TRUE LIMIT 1)AND NOT EXISTS(SELECT 1 FROM UserDatas AS U WHERE U.UserDataKeyId=H.udk AND U.UserId=(SELECT user_id FROM args) AND U.played<>0)LIMIT ";
static const char EMBY_MIXED_LATEST_USER_BOUND_TPL_3[] = "))END FROM s1),dec(path,gj)AS MATERIALIZED(SELECT CASE WHEN c<20000 THEN 1 WHEN json_array_length(wj)>=";
static const char EMBY_MIXED_LATEST_USER_BOUND_TPL_4[] = " THEN 2 ELSE 3 END,CASE WHEN json_array_length(wj)>=";
static const char EMBY_MIXED_LATEST_USER_BOUND_TPL_5[] = " THEN wj ELSE(SELECT json_group_array(gk)FROM(SELECT coalesce(A.SeriesPresentationUniqueKey,A.PresentationUniqueKey)AS gk FROM AncestorIds2 AS X CROSS JOIN MediaItems AS A WHERE X.AncestorId IN(SELECT id FROM ids)AND A.Id=X.ItemId AND A.Type IN(8,5)AND NOT EXISTS(SELECT 1 FROM UserDatas AS U WHERE U.UserDataKeyId=A.UserDataKeyId AND U.UserId=(SELECT user_id FROM args) AND U.played<>0)GROUP BY gk ORDER BY(max(A.DateCreated)IS NULL)ASC,max(A.DateCreated)DESC,gk ASC LIMIT ";
static const char EMBY_MIXED_LATEST_USER_BOUND_TPL_6[] = "))END FROM s2),ranked(id)AS MATERIALIZED(SELECT(SELECT B.Id FROM MediaItems AS B INDEXED BY idx_dshadow_emby_latest_mixed_gk_dc WHERE B.Type IN(8,5)AND coalesce(B.SeriesPresentationUniqueKey,B.PresentationUniqueKey)IS G.value AND EXISTS(SELECT 1 FROM AncestorIds2 AS XB WHERE XB.ItemId=B.Id AND(XB.AncestorId IN(SELECT id FROM ids))IS TRUE LIMIT 1)AND NOT EXISTS(SELECT 1 FROM UserDatas AS UB WHERE UB.UserDataKeyId=B.UserDataKeyId AND UB.UserId=(SELECT user_id FROM args) AND UB.played<>0)ORDER BY B.DateCreated DESC,B.Id ASC LIMIT 1)FROM dec AS D,json_each(D.gj)AS G LIMIT ";
static const char EMBY_MIXED_LATEST_USER_BOUND_TPL_7[] = ")SELECT ";
static const char EMBY_MIXED_LATEST_USER_BOUND_TPL_8[] = "FROM ranked AS R JOIN MediaItems AS A ON A.Id=R.id LEFT JOIN UserDatas ON A.UserDataKeyId=UserDatas.UserDataKeyId AND UserDatas.UserId=(SELECT user_id FROM args) ORDER BY(A.DateCreated IS NULL)ASC,A.DateCreated DESC,coalesce(A.SeriesPresentationUniqueKey,A.PresentationUniqueKey)ASC LIMIT ";
static const char EMBY_MIXED_LATEST_LIMIT_BOUND_TPL_0[] = "WITH args(user_id,row_limit,use_rewrite)AS MATERIALIZED(SELECT column1,column2,column2 BETWEEN 1 AND 32 FROM(VALUES(";
static const char EMBY_MIXED_LATEST_LIMIT_BOUND_TPL_1[] = ",";
static const char EMBY_MIXED_LATEST_LIMIT_BOUND_TPL_2[] = "))),ids(id)AS MATERIALIZED(SELECT value FROM json_each(CASE WHEN(SELECT use_rewrite FROM args)IS TRUE THEN '[";
static const char EMBY_MIXED_LATEST_LIMIT_BOUND_TPL_3[] = "]' ELSE '[]' END)),head2(id,gk,udk)AS NOT MATERIALIZED(SELECT A.Id,coalesce(A.SeriesPresentationUniqueKey,A.PresentationUniqueKey),A.UserDataKeyId FROM MediaItems AS A INDEXED BY idx_dshadow_emby_latest_mixed_dcn_gk WHERE A.Type IN(8,5)ORDER BY(A.DateCreated IS NULL)ASC,A.DateCreated DESC,coalesce(A.SeriesPresentationUniqueKey,A.PresentationUniqueKey)ASC,A.Id ASC LIMIT CASE WHEN(SELECT use_rewrite FROM args)IS TRUE THEN 20000 ELSE 0 END),s1(c)AS MATERIALIZED(SELECT count(*)FROM(SELECT 1 FROM AncestorIds2 AS XC WHERE XC.AncestorId IN(SELECT id FROM ids)LIMIT CASE WHEN(SELECT use_rewrite FROM args)IS TRUE THEN 20000 ELSE 0 END)WHERE(SELECT use_rewrite FROM args)IS TRUE),s2(c,wj)AS MATERIALIZED(SELECT c,CASE WHEN c>=20000 THEN(SELECT json_group_array(gk)FROM(SELECT DISTINCT H.gk AS gk FROM head2 AS H WHERE EXISTS(SELECT 1 FROM AncestorIds2 AS X WHERE X.ItemId=H.id AND(X.AncestorId IN(SELECT id FROM ids))IS TRUE LIMIT 1)AND NOT EXISTS(SELECT 1 FROM UserDatas AS U WHERE U.UserDataKeyId=H.udk AND U.UserId=(SELECT user_id FROM args)AND U.played<>0)LIMIT CASE WHEN(SELECT use_rewrite FROM args)IS TRUE THEN(SELECT row_limit FROM args)ELSE 0 END))END FROM s1 WHERE(SELECT use_rewrite FROM args)IS TRUE),dec(path,gj)AS MATERIALIZED(SELECT CASE WHEN c<20000 THEN 1 WHEN json_array_length(wj)>=(SELECT row_limit FROM args)THEN 2 ELSE 3 END,CASE WHEN json_array_length(wj)>=(SELECT row_limit FROM args)THEN wj ELSE(SELECT json_group_array(gk)FROM(SELECT coalesce(A.SeriesPresentationUniqueKey,A.PresentationUniqueKey)AS gk FROM AncestorIds2 AS X CROSS JOIN MediaItems AS A WHERE X.AncestorId IN(SELECT id FROM ids)AND A.Id=X.ItemId AND A.Type IN(8,5)AND NOT EXISTS(SELECT 1 FROM UserDatas AS U WHERE U.UserDataKeyId=A.UserDataKeyId AND U.UserId=(SELECT user_id FROM args)AND U.played<>0)GROUP BY gk ORDER BY(max(A.DateCreated)IS NULL)ASC,max(A.DateCreated)DESC,gk ASC LIMIT CASE WHEN(SELECT use_rewrite FROM args)IS TRUE THEN(SELECT row_limit FROM args)ELSE 0 END))END FROM s2 WHERE(SELECT use_rewrite FROM args)IS TRUE),ranked(id)AS MATERIALIZED(SELECT(SELECT B.Id FROM MediaItems AS B INDEXED BY idx_dshadow_emby_latest_mixed_gk_dc WHERE B.Type IN(8,5)AND coalesce(B.SeriesPresentationUniqueKey,B.PresentationUniqueKey)IS G.value AND EXISTS(SELECT 1 FROM AncestorIds2 AS XB WHERE XB.ItemId=B.Id AND(XB.AncestorId IN(SELECT id FROM ids))IS TRUE LIMIT 1)AND NOT EXISTS(SELECT 1 FROM UserDatas AS UB WHERE UB.UserDataKeyId=B.UserDataKeyId AND UB.UserId=(SELECT user_id FROM args)AND UB.played<>0)ORDER BY B.DateCreated DESC,B.Id ASC LIMIT 1)FROM dec AS D,json_each(D.gj)AS G LIMIT CASE WHEN(SELECT use_rewrite FROM args)IS TRUE THEN 32 ELSE 0 END)SELECT * FROM(SELECT ";
static const char EMBY_MIXED_LATEST_LIMIT_BOUND_TPL_4[] = "FROM ranked AS R JOIN MediaItems AS A ON A.Id=R.id LEFT JOIN UserDatas ON A.UserDataKeyId=UserDatas.UserDataKeyId AND UserDatas.UserId=(SELECT user_id FROM args)ORDER BY(A.DateCreated IS NULL)ASC,A.DateCreated DESC,coalesce(A.SeriesPresentationUniqueKey,A.PresentationUniqueKey)ASC LIMIT CASE WHEN(SELECT use_rewrite FROM args)IS TRUE THEN(SELECT row_limit FROM args)ELSE 0 END)UNION ALL SELECT * FROM(";
static const char EMBY_MIXED_LATEST_LIMIT_BOUND_TPL_5[] = "CASE WHEN(SELECT use_rewrite FROM args)IS TRUE THEN 0 ELSE(SELECT row_limit FROM args)END)";
static const char EMBY_MIXED_LATEST_BOTH_BOUND_TPL_0[] = "WITH args(user_id,row_limit,use_rewrite)AS MATERIALIZED(SELECT column1,column2,column2 BETWEEN 1 AND 32 FROM(VALUES(";
static const char EMBY_MIXED_LATEST_BOTH_BOUND_TPL_1[] = ",";
static const char EMBY_MIXED_LATEST_BOTH_BOUND_TPL_2[] = "))),ids(id)AS MATERIALIZED(SELECT value FROM json_each(CASE WHEN(SELECT use_rewrite FROM args)IS TRUE THEN '[";
static const char EMBY_MIXED_LATEST_BOTH_BOUND_TPL_3[] = "]' ELSE '[]' END)),head2(id,gk,udk)AS NOT MATERIALIZED(SELECT A.Id,coalesce(A.SeriesPresentationUniqueKey,A.PresentationUniqueKey),A.UserDataKeyId FROM MediaItems AS A INDEXED BY idx_dshadow_emby_latest_mixed_dcn_gk WHERE A.Type IN(8,5)ORDER BY(A.DateCreated IS NULL)ASC,A.DateCreated DESC,coalesce(A.SeriesPresentationUniqueKey,A.PresentationUniqueKey)ASC,A.Id ASC LIMIT CASE WHEN(SELECT use_rewrite FROM args)IS TRUE THEN 20000 ELSE 0 END),s1(c)AS MATERIALIZED(SELECT count(*)FROM(SELECT 1 FROM AncestorIds2 AS XC WHERE XC.AncestorId IN(SELECT id FROM ids)LIMIT CASE WHEN(SELECT use_rewrite FROM args)IS TRUE THEN 20000 ELSE 0 END)WHERE(SELECT use_rewrite FROM args)IS TRUE),s2(c,wj)AS MATERIALIZED(SELECT c,CASE WHEN c>=20000 THEN(SELECT json_group_array(gk)FROM(SELECT DISTINCT H.gk AS gk FROM head2 AS H WHERE EXISTS(SELECT 1 FROM AncestorIds2 AS X WHERE X.ItemId=H.id AND(X.AncestorId IN(SELECT id FROM ids))IS TRUE LIMIT 1)AND NOT EXISTS(SELECT 1 FROM UserDatas AS U WHERE U.UserDataKeyId=H.udk AND U.UserId=(SELECT user_id FROM args)AND U.played<>0)LIMIT CASE WHEN(SELECT use_rewrite FROM args)IS TRUE THEN(SELECT row_limit FROM args)ELSE 0 END))END FROM s1 WHERE(SELECT use_rewrite FROM args)IS TRUE),dec(path,gj)AS MATERIALIZED(SELECT CASE WHEN c<20000 THEN 1 WHEN json_array_length(wj)>=(SELECT row_limit FROM args)THEN 2 ELSE 3 END,CASE WHEN json_array_length(wj)>=(SELECT row_limit FROM args)THEN wj ELSE(SELECT json_group_array(gk)FROM(SELECT coalesce(A.SeriesPresentationUniqueKey,A.PresentationUniqueKey)AS gk FROM AncestorIds2 AS X CROSS JOIN MediaItems AS A WHERE X.AncestorId IN(SELECT id FROM ids)AND A.Id=X.ItemId AND A.Type IN(8,5)AND NOT EXISTS(SELECT 1 FROM UserDatas AS U WHERE U.UserDataKeyId=A.UserDataKeyId AND U.UserId=(SELECT user_id FROM args)AND U.played<>0)GROUP BY gk ORDER BY(max(A.DateCreated)IS NULL)ASC,max(A.DateCreated)DESC,gk ASC LIMIT CASE WHEN(SELECT use_rewrite FROM args)IS TRUE THEN(SELECT row_limit FROM args)ELSE 0 END))END FROM s2 WHERE(SELECT use_rewrite FROM args)IS TRUE),ranked(id)AS MATERIALIZED(SELECT(SELECT B.Id FROM MediaItems AS B INDEXED BY idx_dshadow_emby_latest_mixed_gk_dc WHERE B.Type IN(8,5)AND coalesce(B.SeriesPresentationUniqueKey,B.PresentationUniqueKey)IS G.value AND EXISTS(SELECT 1 FROM AncestorIds2 AS XB WHERE XB.ItemId=B.Id AND(XB.AncestorId IN(SELECT id FROM ids))IS TRUE LIMIT 1)AND NOT EXISTS(SELECT 1 FROM UserDatas AS UB WHERE UB.UserDataKeyId=B.UserDataKeyId AND UB.UserId=(SELECT user_id FROM args)AND UB.played<>0)ORDER BY B.DateCreated DESC,B.Id ASC LIMIT 1)FROM dec AS D,json_each(D.gj)AS G LIMIT CASE WHEN(SELECT use_rewrite FROM args)IS TRUE THEN 32 ELSE 0 END)SELECT * FROM(SELECT ";
static const char EMBY_MIXED_LATEST_BOTH_BOUND_TPL_4[] = "FROM ranked AS R JOIN MediaItems AS A ON A.Id=R.id LEFT JOIN UserDatas ON A.UserDataKeyId=UserDatas.UserDataKeyId AND UserDatas.UserId=(SELECT user_id FROM args)ORDER BY(A.DateCreated IS NULL)ASC,A.DateCreated DESC,coalesce(A.SeriesPresentationUniqueKey,A.PresentationUniqueKey)ASC LIMIT CASE WHEN(SELECT use_rewrite FROM args)IS TRUE THEN(SELECT row_limit FROM args)ELSE 0 END)UNION ALL SELECT * FROM(";
static const char EMBY_MIXED_LATEST_BOTH_BOUND_TPL_5[] = "(SELECT user_id FROM args)";
static const char EMBY_MIXED_LATEST_BOTH_BOUND_TPL_6[] = "CASE WHEN(SELECT use_rewrite FROM args)IS TRUE THEN 0 ELSE(SELECT row_limit FROM args)END)";

typedef enum emby_match_result {
    EMBY_MATCH_MISS = 0,
    EMBY_MATCH_BUILT,
    EMBY_MATCH_BUILD_FAILED
} emby_match_result;

typedef struct emby_rewrite_candidate {
    char *sql;
    size_t scan_out_len;
    size_t rewrite_len;
    obs_rewrite_mode mode;
    int expected_bind_count;
    int expected_column_count;
    const char *date_index_name;
    const char *group_index_name;
    int require_latest_acceptance;
} emby_rewrite_candidate;

static int emby_find_bytes_after(
    const char *sql,
    size_t len,
    size_t start,
    const char *needle,
    emby_span *out
) {
    size_t needle_len = strlen(needle);
    size_t i;
    if (needle_len == 0 || start > len || needle_len > len) return 0;
    for (i = start; i <= len - needle_len; i++) {
        if (memcmp(sql + i, needle, needle_len) == 0) {
            out->start = i;
            out->end = i + needle_len;
            return 1;
        }
    }
    return 0;
}

static int emby_find_unique_bytes_between(
    const char *sql,
    size_t start,
    size_t end,
    const char *needle,
    emby_span *out
) {
    size_t needle_len = strlen(needle);
    size_t i;
    int found = 0;
    if (needle_len == 0 || start > end || needle_len > end - start) return 0;
    for (i = start; i <= end - needle_len; i++) {
        if (memcmp(sql + i, needle, needle_len) != 0) continue;
        if (found) return 0;
        out->start = i;
        out->end = i + needle_len;
        found = 1;
    }
    return found;
}

static int emby_find_unique_token_between(
    const char *sql,
    size_t len,
    size_t start,
    size_t end,
    const char *needle,
    emby_span *out
) {
    size_t needle_len = strlen(needle);
    fts_lex lx;
    int found = 0;
    if (needle_len == 0 || start > end || end > len || needle_len > end - start) return 0;
    fts_lex_init(&lx, sql, len, FTS_LEX_PARAM_NUMBERED_OR_NAMED);

    for (;;) {
        fts_lex_token tok = fts_lex_next_token(&lx);
        if (tok.type == FTS_LEX_TOK_ERROR) return 0;
        if (tok.type == FTS_LEX_TOK_EOF) break;
        if (tok.start < start) continue;
        if (tok.start > end - needle_len) break;
        if (memcmp(sql + tok.start, needle, needle_len) != 0) continue;
        if (found) return 0;
        out->start = tok.start;
        out->end = tok.start + needle_len;
        found = 1;
    }
    return found;
}

static int emby_parse_trailing_integer(
    const char *sql,
    size_t len,
    size_t start,
    emby_span *slot
) {
    fts_lex lx;
    fts_lex_token tok;
    fts_lex_token eof_tok;

    if (start > len) return 0;
    fts_lex_init(&lx, sql, len, FTS_LEX_PARAM_NUMBERED_OR_NAMED);
    lx.pos = start;
    tok = fts_lex_next_token(&lx);
    if (tok.type != FTS_LEX_TOK_NUMBER) return 0;
    eof_tok = fts_lex_next_token(&lx);
    if (eof_tok.type != FTS_LEX_TOK_EOF) return 0;
    slot->start = tok.start;
    slot->end = tok.end;
    return emby_validate_integer_slot(sql, slot);
}

static int emby_span_is_parameter_token(
    const char *sql,
    size_t len,
    const emby_span *span
) {
    fts_lex lx;
    fts_lex_token tok;
    fts_lex_token eof_tok;

    if (span->start >= span->end || span->end > len) return 0;
    fts_lex_init(&lx, sql, span->end, FTS_LEX_PARAM_SQLITE_VARIABLE);
    lx.pos = span->start;
    tok = fts_lex_next_token(&lx);
    if (tok.type != FTS_LEX_TOK_PARAM || tok.start != span->start ||
        tok.end != span->end) {
        return 0;
    }
    eof_tok = fts_lex_next_token(&lx);
    return eof_tok.type == FTS_LEX_TOK_EOF;
}

static int emby_parse_trailing_integer_or_parameter(
    const char *sql,
    size_t len,
    size_t start,
    emby_span *slot
) {
    fts_lex lx;
    fts_lex_token tok;
    fts_lex_token eof_tok;

    if (start > len) return 0;
    fts_lex_init(&lx, sql, len, FTS_LEX_PARAM_SQLITE_VARIABLE);
    lx.pos = start;
    tok = fts_lex_next_token(&lx);
    if (tok.type != FTS_LEX_TOK_NUMBER && tok.type != FTS_LEX_TOK_PARAM) return 0;
    eof_tok = fts_lex_next_token(&lx);
    if (eof_tok.type != FTS_LEX_TOK_EOF) return 0;
    slot->start = tok.start;
    slot->end = tok.end;
    return tok.type == FTS_LEX_TOK_PARAM || emby_validate_integer_slot(sql, slot);
}

static int emby_latest_bind_slots_valid(
    const char *sql,
    size_t len,
    const emby_span *user_slot,
    const emby_span *limit_slot,
    int *bind_count
) {
    fts_lex lx;
    int count = 0;

    fts_lex_init(&lx, sql, len, FTS_LEX_PARAM_SQLITE_VARIABLE);
    for (;;) {
        fts_lex_token tok = fts_lex_next_token(&lx);
        int user_match;
        int limit_match;
        if (tok.type == FTS_LEX_TOK_ERROR) return 0;
        if (tok.type == FTS_LEX_TOK_EOF) break;
        if (tok.type != FTS_LEX_TOK_PARAM) continue;
        user_match = user_slot && tok.start == user_slot->start &&
                     tok.end == user_slot->end;
        limit_match = tok.start == limit_slot->start && tok.end == limit_slot->end;
        if ((!user_match && !limit_match) || tok.end != tok.start + 1 ||
            sql[tok.start] != '?') {
            return 0;
        }
        count++;
    }
    *bind_count = count;
    return 1;
}

static int emby_span_has_byte(const char *sql, const emby_span *span, char c) {
    size_t i;
    for (i = span->start; i < span->end; i++) {
        if (sql[i] == c) return 1;
    }
    return 0;
}

static int emby_projection_has_rejected_ident(
    const char *sql,
    const emby_span *span
) {
    static const char *const rejected[] = {
        "distinct", "all", "max", "min", "count", "sum", "avg", "total", "group_concat",
        "row_number", "rank", "dense_rank", "first_value", "last_value",
        "lead", "lag", "over"
    };
    fts_lex lx;
    fts_lex_token prev = {0};
    fts_lex_token prev_prev = {0};
    size_t i;

    fts_lex_init(&lx, sql, span->end, FTS_LEX_PARAM_NUMBERED_OR_NAMED);
    lx.pos = span->start;
    for (;;) {
        fts_lex_token tok = fts_lex_next_token(&lx);
        if (tok.type == FTS_LEX_TOK_ERROR) return 1;
        if (tok.type == FTS_LEX_TOK_EOF || tok.start >= span->end) return 0;
        if (tok.type == FTS_LEX_TOK_SYMBOL && tok.symbol == '*' &&
            !(prev.type == FTS_LEX_TOK_SYMBOL && prev.symbol == '.' &&
              prev_prev.type == FTS_LEX_TOK_IDENT)) {
            return 1;
        }
        if (tok.type == FTS_LEX_TOK_IDENT) {
            for (i = 0; i < sizeof(rejected) / sizeof(rejected[0]); i++) {
                if (fts_lex_token_text_eq(sql, &tok, rejected[i])) return 1;
            }
        }
        prev_prev = prev;
        prev = tok;
    }
}

static int emby_projection_column_count(
    const char *sql,
    const emby_span *projection,
    int *out_count
) {
    fts_lex lx;
    int count = 1;
    int depth = 0;
    int saw_token = 0;

    fts_lex_init(&lx, sql, projection->end, FTS_LEX_PARAM_NUMBERED_OR_NAMED);
    lx.pos = projection->start;
    for (;;) {
        fts_lex_token tok = fts_lex_next_token(&lx);
        if (tok.type == FTS_LEX_TOK_ERROR) return 0;
        if (tok.type == FTS_LEX_TOK_EOF || tok.start >= projection->end) break;
        saw_token = 1;
        if (tok.type != FTS_LEX_TOK_SYMBOL) continue;
        if (tok.symbol == '(') {
            depth++;
        } else if (tok.symbol == ')') {
            if (depth == 0) return 0;
            depth--;
        } else if (tok.symbol == ',' && depth == 0) {
            if (count == INT_MAX) return 0;
            count++;
        }
    }
    if (!saw_token || depth != 0) return 0;
    *out_count = count;
    return 1;
}

static emby_match_result emby_build_splice_candidate(
    sqlite3 *db,
    const char *zSql,
    size_t bounded_len,
    size_t scan_len,
    emby_span target,
    const emby_slots *slots,
    const emby_exists_arm_id *arms,
    size_t arm_count,
    int wrap_outer,
    obs_rewrite_mode mode,
    emby_rewrite_candidate *candidate
) {
    size_t repl_len = 0;
    char *repl = build_exists_arms_for_family(zSql, slots, arms, arm_count, wrap_outer, &repl_len);
    candidate->mode = mode;
    if (!repl) return EMBY_MATCH_BUILD_FAILED;
    candidate->sql = emby_splice_span(
        db, zSql, bounded_len, scan_len, target, repl, repl_len,
        &candidate->scan_out_len, &candidate->rewrite_len
    );
    free(repl);
    if (!candidate->sql) return EMBY_MATCH_BUILD_FAILED;
    return EMBY_MATCH_BUILT;
}

static emby_match_result emby_capture_miss(
    sqlite3 *db,
    int enabled,
    obs_miss_reason reason,
    obs_rewrite_mode mode,
    const char *sub_reason,
    const char *zSql,
    size_t scan_len
) {
    if (enabled) {
        uint64_t shape = 0;

        if (!obs_is_disabled()) shape = fts_lex_shape_key(zSql, scan_len);
        obs_log_rewrite_miss(
            mode, reason, sub_reason, db, zSql, scan_len, shape
        );
    }
    return EMBY_MATCH_MISS;
}

static int emby_spans_byte_equal(
    const char *sql,
    const emby_span *left,
    const emby_span *right
) {
    size_t left_len = left->end - left->start;
    size_t right_len = right->end - right->start;
    return left_len == right_len &&
           memcmp(sql + left->start, sql + right->start, left_len) == 0;
}

static int emby_span_is_single_space(const char *sql, size_t start, size_t end) {
    return end == start + 1 && sql[start] == ' ';
}

static int emby_resume_membership_has_context(
    const char *sql,
    size_t len,
    size_t start,
    const emby_span *membership,
    const emby_span *tail
) {
    fts_lex lx;
    fts_lex_token prev = {FTS_LEX_TOK_EOF, 0, 0, 0};
    fts_lex_token tok;

    if (start > len || membership->start < start || membership->end > tail->start) return 0;
    if (!emby_span_is_single_space(sql, membership->end, tail->start)) return 0;

    fts_lex_init(&lx, sql, len, FTS_LEX_PARAM_NUMBERED_OR_NAMED);
    lx.pos = start;
    for (;;) {
        tok = fts_lex_next_token(&lx);
        if (tok.type == FTS_LEX_TOK_ERROR) return 0;
        if (tok.type == FTS_LEX_TOK_EOF || tok.start >= membership->start) break;
        prev = tok;
    }
    if (tok.type != FTS_LEX_TOK_IDENT || tok.start != membership->start) return 0;
    return prev.type == FTS_LEX_TOK_IDENT && fts_lex_token_text_eq(sql, &prev, "AND");
}

static int emby_capture_literal_user_id_after(
    const char *sql,
    size_t len,
    size_t start,
    const char *anchor,
    emby_span *slot
) {
    emby_span a;
    fts_lex lx;
    fts_lex_token tok;

    if (!find_unique_token_after(sql, len, start, anchor, &a)) return 0;
    fts_lex_init(&lx, sql, len, FTS_LEX_PARAM_NUMBERED_OR_NAMED);
    lx.pos = a.end;
    tok = fts_lex_next_token(&lx);
    if (tok.type != FTS_LEX_TOK_NUMBER) return 0;
    slot->start = tok.start;
    slot->end = tok.end;
    return emby_validate_integer_slot(sql, slot);
}

static char *emby_build_complex_resume_watched_progress_conjunct(
    const char *sql,
    const emby_span *user_id,
    size_t *out_len
) {
    emby_piece pieces[3];

    pieces[0].lit =
        " AND ((A.Type=5 AND A.UserDataKeyId IN (SELECT UserDataKeyId FROM UserDatas WHERE UserId=";
    pieces[0].slot = user_id;
    pieces[1].lit =
        " AND playbackPositionTicks>0)) OR (A.Type=8 AND A.SeriesPresentationUniqueKey IN (SELECT N2.SeriesPresentationUniqueKey FROM MediaItems N2 JOIN UserDatas UN2 ON N2.UserDataKeyId=UN2.UserDataKeyId AND UN2.UserId=";
    pieces[1].slot = user_id;
    pieces[2].lit =
        " WHERE N2.Type=8 AND Coalesce(N2.SortParentIndexNumber,N2.ParentIndexNumber,-1) <> 0 AND (UN2.Played=1 OR UN2.playbackPositionTicks>0))))";
    pieces[2].slot = NULL;
    return emby_build_pieces(sql, pieces, 3, out_len);
}

static emby_match_result emby_build_resume_candidate(
    sqlite3 *db,
    const char *zSql,
    size_t bounded_len,
    size_t scan_len,
    emby_span target,
    emby_span insert_before,
    const emby_slots *slots,
    const emby_exists_arm_id *arms,
    size_t arm_count,
    const emby_span *user_id,
    emby_rewrite_candidate *candidate
) {
    size_t ancestor_exists_splice_len = 0;
    size_t watched_progress_conjunct_len = 0;
    size_t old_len;
    size_t out_len;
    size_t limit;
    char *ancestor_exists_splice = NULL;
    char *watched_progress_conjunct = NULL;
    char *buf = NULL;
    char *p;

    candidate->mode = OBS_MODE_EMBY_RESUME;
    if (target.start > target.end || target.end > scan_len ||
        insert_before.start > scan_len || target.end > insert_before.start) {
        return EMBY_MATCH_BUILD_FAILED;
    }
    ancestor_exists_splice = build_exists_arms_for_family(
        zSql, slots, arms, arm_count, 0, &ancestor_exists_splice_len
    );
    watched_progress_conjunct =
        emby_build_complex_resume_watched_progress_conjunct(
            zSql, user_id, &watched_progress_conjunct_len
        );
    if (!ancestor_exists_splice || !watched_progress_conjunct) goto fail;

    old_len = target.end - target.start;
    if (bounded_len < old_len) goto fail;
    out_len = bounded_len - old_len;
    if (!add_size(&out_len, ancestor_exists_splice_len) ||
        !add_size(&out_len, watched_progress_conjunct_len)) goto fail;
    limit = (size_t)sqlite3_limit(db, SQLITE_LIMIT_SQL_LENGTH, -1);
    if (out_len > limit || out_len > (size_t)INT_MAX) goto fail;

    buf = (char *)malloc(out_len + 1);
    if (!buf) goto fail;
    p = buf;
    append_bytes(&p, zSql, target.start);
    append_bytes(&p, ancestor_exists_splice, ancestor_exists_splice_len);
    append_bytes(&p, zSql + target.end, insert_before.start - target.end);
    append_bytes(&p, watched_progress_conjunct, watched_progress_conjunct_len);
    append_bytes(&p, zSql + insert_before.start, bounded_len - insert_before.start);
    buf[out_len] = 0;

    candidate->sql = buf;
    candidate->scan_out_len = scan_len - old_len + ancestor_exists_splice_len +
                              watched_progress_conjunct_len;
    candidate->rewrite_len = out_len;
    free(ancestor_exists_splice);
    free(watched_progress_conjunct);
    return EMBY_MATCH_BUILT;

fail:
    free(ancestor_exists_splice);
    free(watched_progress_conjunct);
    free(buf);
    return EMBY_MATCH_BUILD_FAILED;
}

static emby_match_result emby_match_resume(
    sqlite3 *db,
    const char *zSql,
    size_t bounded_len,
    size_t scan_len,
    emby_rewrite_candidate *candidate
) {
    static const emby_exists_arm_id arms[] = {EMBY_EXISTS_ARM_ANCESTOR};
    emby_slots slots;
    emby_span a1;
    emby_span a2;
    emby_span a3;
    emby_span group_anchor;
    emby_span limit_slot;
    emby_span not_null_gate;
    emby_span user_derived;
    emby_span user_outer;
    emby_span user_hide;

    memset(&slots, 0, sizeof(slots));
    if (!emby_token_present(zSql, scan_len, "LastWatchedEpisodes")) return EMBY_MATCH_MISS;
    if (!find_unique_token_after(zSql, scan_len, 0, EMBY_ANCHOR_PRE_L1, &a1)) return EMBY_MATCH_MISS;
    if (!find_unique_token_after(zSql, scan_len, a1.end, EMBY_ANCHOR_SELECT_AFTER_L1, &a2)) return EMBY_MATCH_MISS;
    slots.l1.start = a1.end;
    slots.l1.end = a2.start;
    emby_span_rtrim(zSql, &slots.l1);
    if (!validate_numeric_slot(zSql, &slots.l1)) return EMBY_MATCH_MISS;
    if (!find_unique_token_after(zSql, scan_len, a2.end, EMBY_ANCHOR_RESUME_TAIL, &a3)) return EMBY_MATCH_MISS;
    if (!emby_parse_trailing_integer(zSql, scan_len, a3.end, &limit_slot)) return EMBY_MATCH_MISS;
    if (!find_unique_token_after(zSql, scan_len, a2.end, EMBY_GUARD_RESUME_LASTWATCHED_NOT_NULL,
                                 &not_null_gate)) {
        return EMBY_MATCH_MISS;
    }
    if (not_null_gate.end > a3.start) return EMBY_MATCH_MISS;
    if (!emby_find_unique_token_between(zSql, scan_len, 0, scan_len, EMBY_MEMBER_ANCESTORS,
                                        &slots.membership)) {
        return EMBY_MATCH_MISS;
    }
    if (slots.membership.end > a3.start || slots.membership.start < a2.end) return EMBY_MATCH_MISS;
    if (!emby_resume_membership_has_context(zSql, scan_len, a2.end, &slots.membership, &a3)) {
        return EMBY_MATCH_MISS;
    }
    if (!emby_find_unique_bytes_between(zSql, slots.membership.end, a3.end, EMBY_ANCHOR_RESUME_GROUP,
                                        &group_anchor)) {
        return EMBY_MATCH_MISS;
    }
    if (!emby_capture_literal_user_id_after(zSql, scan_len, a2.end, "UserDatas_N.UserId=",
                                            &user_derived)) {
        return EMBY_MATCH_MISS;
    }
    if (!emby_capture_literal_user_id_after(zSql, scan_len, a2.end, "UserDatas.UserId=",
                                            &user_outer)) {
        return EMBY_MATCH_MISS;
    }
    if (!emby_capture_literal_user_id_after(zSql, scan_len, a2.end, "userdatas.userid=",
                                            &user_hide)) {
        return EMBY_MATCH_MISS;
    }
    if (!emby_spans_byte_equal(zSql, &user_derived, &user_outer) ||
        !emby_spans_byte_equal(zSql, &user_derived, &user_hide)) {
        return EMBY_MATCH_MISS;
    }
    return emby_build_resume_candidate(
        db, zSql, bounded_len, scan_len, slots.membership, group_anchor, &slots,
        arms, sizeof(arms) / sizeof(arms[0]), &user_derived, candidate
    );
}

static emby_match_result emby_match_favorites(
    sqlite3 *db,
    const char *zSql,
    size_t bounded_len,
    size_t scan_len,
    emby_rewrite_candidate *candidate
) {
    static const emby_exists_arm_id arms[] = {
        EMBY_EXISTS_ARM_ANCESTOR, EMBY_EXISTS_ARM_LINKS_ONE_LEVEL
    };
    emby_slots slots;
    emby_span a1;
    emby_span a2;
    emby_span a3;
    emby_span a4;

    if (emby_token_present(zSql, scan_len, EMBY_GUARD_PLAYLISTS)) return EMBY_MATCH_MISS;
    memset(&slots, 0, sizeof(slots));
    if (!find_unique_token_after(zSql, scan_len, 0, EMBY_ANCHOR_PRE_L1, &a1)) return EMBY_MATCH_MISS;
    if (!find_unique_token_after(zSql, scan_len, a1.end, EMBY_ANCHOR_LINKS_CTE_IN, &a2)) return EMBY_MATCH_MISS;
    slots.l1.start = a1.end;
    slots.l1.end = a2.start;
    emby_span_rtrim(zSql, &slots.l1);
    if (!validate_numeric_slot(zSql, &slots.l1)) return EMBY_MATCH_MISS;
    if (!find_unique_token_after(zSql, scan_len, a2.end, EMBY_ANCHOR_CTE_END2, &a3)) return EMBY_MATCH_MISS;
    slots.t1.start = a2.end;
    slots.t1.end = a3.start;
    emby_span_rtrim(zSql, &slots.t1);
    if (!validate_numeric_slot(zSql, &slots.t1)) return EMBY_MATCH_MISS;
    if (!find_unique_token_after(zSql, scan_len, a3.end, EMBY_MEMBER_FAVORITES, &a4)) return EMBY_MATCH_MISS;
    slots.membership = a4;
    return emby_build_splice_candidate(
        db, zSql, bounded_len, scan_len, slots.membership, &slots,
        arms, sizeof(arms) / sizeof(arms[0]), 1, OBS_MODE_EMBY_FAVORITES, candidate
    );
}

static emby_match_result emby_match_browse(
    sqlite3 *db,
    const char *zSql,
    size_t bounded_len,
    size_t scan_len,
    emby_rewrite_candidate *candidate
) {
    static const emby_exists_arm_id arms[] = {
        EMBY_EXISTS_ARM_LINKS_ONE_LEVEL, EMBY_EXISTS_ARM_LINKS_TWO_LEVEL
    };
    emby_slots slots;
    emby_span a1;
    emby_span a2;
    emby_span a3;
    emby_span a4;
    emby_span a5;

    if (emby_token_present(zSql, scan_len, EMBY_GUARD_PLAYLISTS)) return EMBY_MATCH_MISS;
    if (emby_sql_has_bytes(zSql, scan_len, EMBY_MEMBER_ANCESTORS)) return EMBY_MATCH_MISS;
    memset(&slots, 0, sizeof(slots));
    if (!find_unique_token_after(zSql, scan_len, 0, EMBY_ANCHOR_PRE_L1, &a1)) return EMBY_MATCH_MISS;
    if (!find_unique_token_after(zSql, scan_len, a1.end, EMBY_ANCHOR_LINKS_CTE_EQ, &a2)) return EMBY_MATCH_MISS;
    slots.l1.start = a1.end;
    slots.l1.end = a2.start;
    emby_span_rtrim(zSql, &slots.l1);
    if (!validate_numeric_slot(zSql, &slots.l1)) return EMBY_MATCH_MISS;
    if (!find_unique_token_after(zSql, scan_len, a2.end, EMBY_ANCHOR_TWOLEVEL_BARE, &a3)) return EMBY_MATCH_MISS;
    slots.t1.start = a2.end;
    slots.t1.end = a3.start;
    emby_span_rtrim(zSql, &slots.t1);
    if (!emby_validate_integer_slot(zSql, &slots.t1)) return EMBY_MATCH_MISS;
    if (!find_unique_token_after(zSql, scan_len, a3.end, EMBY_ANCHOR_CTE_END3, &a4)) return EMBY_MATCH_MISS;
    slots.t2.start = a3.end;
    slots.t2.end = a4.start;
    emby_span_rtrim(zSql, &slots.t2);
    if (!validate_numeric_slot(zSql, &slots.t2)) return EMBY_MATCH_MISS;
    if (!find_unique_token_after(zSql, scan_len, a4.end, EMBY_MEMBER_LINKS, &a5)) return EMBY_MATCH_MISS;
    slots.membership = a5;
    return emby_build_splice_candidate(
        db, zSql, bounded_len, scan_len, slots.membership, &slots,
        arms, sizeof(arms) / sizeof(arms[0]), 1, OBS_MODE_EMBY_BROWSE, candidate
    );
}

static emby_match_result emby_match_people(
    sqlite3 *db,
    const char *zSql,
    size_t bounded_len,
    size_t scan_len,
    emby_rewrite_candidate *candidate
) {
    static const emby_exists_arm_id arms[] = {EMBY_EXISTS_ARM_PEOPLE};
    static const emby_exists_arm_id people_410_arms[] = {EMBY_EXISTS_ARM_PEOPLE_410};
    int capture_boundary;
    emby_slots slots;
    emby_span a1;
    emby_span a2;
    emby_span a3;

    if (emby_token_present(zSql, scan_len, "WithItemLinkItemIds")) return EMBY_MATCH_MISS;
    if (emby_token_present(zSql, scan_len, EMBY_GUARD_PLAYLISTS)) return EMBY_MATCH_MISS;
    capture_boundary = emby_token_present(zSql, scan_len, "itemPeople2");
    memset(&slots, 0, sizeof(slots));
    if (!find_unique_token_after(zSql, scan_len, 0, EMBY_ANCHOR_PRE_L1, &a1)) {
        return emby_capture_miss(
            db, capture_boundary, OBS_MISS_CAPTURE,
            OBS_MODE_EMBY_PEOPLE, "pre_l1", zSql, scan_len
        );
    }
    if (!find_unique_token_after(zSql, scan_len, a1.end, EMBY_ANCHOR_SELECT_AFTER_L1, &a2)) {
        return emby_capture_miss(
            db, capture_boundary, OBS_MISS_CAPTURE,
            OBS_MODE_EMBY_PEOPLE, "select_anchor", zSql, scan_len
        );
    }
    slots.l1.start = a1.end;
    slots.l1.end = a2.start;
    emby_span_rtrim(zSql, &slots.l1);
    if (!validate_numeric_slot(zSql, &slots.l1)) {
        return emby_capture_miss(
            db, capture_boundary, OBS_MISS_CAPTURE,
            OBS_MODE_EMBY_PEOPLE, "ancestor_slot", zSql, scan_len
        );
    }
    if (!find_unique_token_after(zSql, scan_len, a2.end, EMBY_MEMBER_PEOPLE, &a3)) {
        emby_span post;

        /* Emby 4.10.3 membership: the type list sits between PRE and POST. */
        if (!find_unique_token_after(zSql, scan_len, a2.end, EMBY_MEMBER_PEOPLE_410_PRE, &a3) ||
            !find_unique_token_after(zSql, scan_len, a3.end, EMBY_MEMBER_PEOPLE_410_POST, &post)) {
            return emby_capture_miss(
                db, capture_boundary, OBS_MISS_CAPTURE,
                OBS_MODE_EMBY_PEOPLE, "membership", zSql, scan_len
            );
        }
        slots.t1.start = a3.end;
        slots.t1.end = post.start;
        emby_span_rtrim(zSql, &slots.t1);
        if (!validate_numeric_slot(zSql, &slots.t1)) {
            return emby_capture_miss(
                db, capture_boundary, OBS_MISS_CAPTURE,
                OBS_MODE_EMBY_PEOPLE, "type_slot", zSql, scan_len
            );
        }
        slots.membership.start = a3.start;
        slots.membership.end = post.end;
        return emby_build_splice_candidate(
            db, zSql, bounded_len, scan_len, slots.membership, &slots,
            people_410_arms, sizeof(people_410_arms) / sizeof(people_410_arms[0]),
            0, OBS_MODE_EMBY_PEOPLE, candidate
        );
    }
    slots.membership = a3;
    return emby_build_splice_candidate(
        db, zSql, bounded_len, scan_len, slots.membership, &slots,
        arms, sizeof(arms) / sizeof(arms[0]), 0, OBS_MODE_EMBY_PEOPLE, candidate
    );
}

static emby_match_result emby_match_links_search_410(
    sqlite3 *db,
    const char *zSql,
    size_t bounded_len,
    size_t scan_len,
    const emby_span *pre_l1,
    int capture_boundary,
    emby_rewrite_candidate *candidate
);

static emby_match_result emby_match_links_search(
    sqlite3 *db,
    const char *zSql,
    size_t bounded_len,
    size_t scan_len,
    emby_rewrite_candidate *candidate
) {
    static const emby_exists_arm_id arms[] = {EMBY_EXISTS_ARM_LINKS_ONE_LEVEL};
    static const emby_exists_arm_id two_level_arms[] = {
        EMBY_EXISTS_ARM_LINKS_ONE_LEVEL, EMBY_EXISTS_ARM_LINKS_TWO_LEVEL
    };
    int capture_boundary;
    emby_slots slots;
    emby_span a1;
    emby_span a2;
    emby_span a3;
    emby_span a4;
    emby_span a5;

    if (emby_token_present(zSql, scan_len, EMBY_GUARD_PLAYLISTS)) return EMBY_MATCH_MISS;
    if (emby_sql_has_bytes(zSql, scan_len, EMBY_MEMBER_ANCESTORS)) return EMBY_MATCH_MISS;
    capture_boundary = emby_token_present(zSql, scan_len, "WithItemLinkItemIds");
    memset(&slots, 0, sizeof(slots));
    if (!find_unique_token_after(zSql, scan_len, 0, EMBY_ANCHOR_PRE_L1, &a1)) {
        return emby_capture_miss(
            db, capture_boundary, OBS_MISS_CAPTURE,
            OBS_MODE_EMBY_LINKS_SEARCH, "pre_l1", zSql, scan_len
        );
    }
    if (!find_unique_token_after(zSql, scan_len, a1.end, EMBY_ANCHOR_LINKS_CTE_IN, &a2)) {
        return emby_match_links_search_410(
            db, zSql, bounded_len, scan_len, &a1, capture_boundary, candidate
        );
    }
    slots.l1.start = a1.end;
    slots.l1.end = a2.start;
    emby_span_rtrim(zSql, &slots.l1);
    if (!validate_numeric_slot(zSql, &slots.l1)) {
        return emby_capture_miss(
            db, capture_boundary, OBS_MISS_CAPTURE,
            OBS_MODE_EMBY_LINKS_SEARCH, "ancestor_slot", zSql, scan_len
        );
    }
    if (find_unique_token_after(zSql, scan_len, a2.end, EMBY_ANCHOR_TWOLEVEL_BARE, &a3)) {
        slots.t1.start = a2.end;
        slots.t1.end = a3.start;
        emby_span_rtrim(zSql, &slots.t1);
        if (slots.t1.end <= slots.t1.start || zSql[slots.t1.end - 1] != ')') {
            return emby_capture_miss(
                db, capture_boundary, OBS_MISS_CAPTURE,
                OBS_MODE_EMBY_LINKS_SEARCH, "type_slot", zSql, scan_len
            );
        }
        slots.t1.end--;
        emby_span_rtrim(zSql, &slots.t1);
        if (!validate_numeric_slot(zSql, &slots.t1)) {
            return emby_capture_miss(
                db, capture_boundary, OBS_MISS_CAPTURE,
                OBS_MODE_EMBY_LINKS_SEARCH, "type_slot", zSql, scan_len
            );
        }
        if (!find_unique_token_after(zSql, scan_len, a3.end, EMBY_ANCHOR_CTE_END3, &a4)) {
            return emby_capture_miss(
                db, capture_boundary, OBS_MISS_CAPTURE,
                OBS_MODE_EMBY_LINKS_SEARCH, "tail_anchor", zSql, scan_len
            );
        }
        slots.t2.start = a3.end;
        slots.t2.end = a4.start;
        emby_span_rtrim(zSql, &slots.t2);
        if (!validate_numeric_slot(zSql, &slots.t2)) {
            return emby_capture_miss(
                db, capture_boundary, OBS_MISS_CAPTURE,
                OBS_MODE_EMBY_LINKS_SEARCH, "type_slot", zSql, scan_len
            );
        }
        if (count_tokens_after(zSql, scan_len, 0, EMBY_MEMBER_LINKS, &a5) != 1 ||
            a5.start < a4.end) {
            return emby_capture_miss(
                db, capture_boundary, OBS_MISS_CAPTURE,
                OBS_MODE_EMBY_LINKS_SEARCH, "membership", zSql, scan_len
            );
        }
        slots.membership = a5;
        return emby_build_splice_candidate(
            db, zSql, bounded_len, scan_len, slots.membership, &slots,
            two_level_arms, sizeof(two_level_arms) / sizeof(two_level_arms[0]),
            1, OBS_MODE_EMBY_LINKS_SEARCH, candidate
        );
    }
    if (!find_unique_token_after(zSql, scan_len, a2.end, EMBY_ANCHOR_CTE_END2, &a3)) {
        return emby_capture_miss(
            db, capture_boundary, OBS_MISS_CAPTURE,
            OBS_MODE_EMBY_LINKS_SEARCH, "tail_anchor", zSql, scan_len
        );
    }
    slots.t1.start = a2.end;
    slots.t1.end = a3.start;
    emby_span_rtrim(zSql, &slots.t1);
    if (!validate_numeric_slot(zSql, &slots.t1)) {
        return emby_capture_miss(
            db, capture_boundary, OBS_MISS_CAPTURE,
            OBS_MODE_EMBY_LINKS_SEARCH, "type_slot", zSql, scan_len
        );
    }
    if (!find_unique_token_after(zSql, scan_len, a3.end, EMBY_MEMBER_LINKS, &a4)) {
        return emby_capture_miss(
            db, capture_boundary, OBS_MISS_CAPTURE,
            OBS_MODE_EMBY_LINKS_SEARCH, "membership", zSql, scan_len
        );
    }
    slots.membership = a4;
    return emby_build_splice_candidate(
        db, zSql, bounded_len, scan_len, slots.membership, &slots,
        arms, sizeof(arms) / sizeof(arms[0]), 0, OBS_MODE_EMBY_LINKS_SEARCH, candidate
    );
}

static int emby_links_410_mid_valid(const char *sql, const emby_span *mid) {
    const char *text = sql + mid->start;
    size_t len = mid->end - mid->start;
    size_t pre = strlen(EMBY_LINKS_410_MID_0);
    size_t between = strlen(EMBY_LINKS_410_MID_1);
    size_t digits = 0;
    size_t i;

    if (len <= pre || memcmp(text, EMBY_LINKS_410_MID_0, pre) != 0) return 0;
    while (pre + digits < len && text[pre + digits] >= '0' && text[pre + digits] <= '9') {
        digits++;
    }
    if (digits == 0 || digits > 18) return 0;
    if (len != pre + digits + between + digits) return 0;
    if (memcmp(text + pre + digits, EMBY_LINKS_410_MID_1, between) != 0) return 0;
    for (i = 0; i < digits; i++) {
        if (text[pre + i] != text[pre + digits + between + i]) return 0;
    }
    return 1;
}

/* Emby 4.10.3 links search: one inner MediaItems join, byte-equal in both
 * CTE levels, carried into the two EXISTS arms. */
static emby_match_result emby_match_links_search_410(
    sqlite3 *db,
    const char *zSql,
    size_t bounded_len,
    size_t scan_len,
    const emby_span *pre_l1,
    int capture_boundary,
    emby_rewrite_candidate *candidate
) {
    static const emby_exists_arm_id arms[] = {
        EMBY_EXISTS_ARM_LINKS_ONE_LEVEL_410, EMBY_EXISTS_ARM_LINKS_TWO_LEVEL_410
    };
    emby_slots slots;
    emby_span cte;
    emby_span type1;
    emby_span two;
    emby_span type2;
    emby_span end3;
    emby_span mid2;
    emby_span member;

    memset(&slots, 0, sizeof(slots));
    if (!find_unique_token_after(zSql, scan_len, pre_l1->end, EMBY_ANCHOR_LINKS_410_CTE, &cte)) {
        return emby_capture_miss(
            db, capture_boundary, OBS_MISS_CAPTURE,
            OBS_MODE_EMBY_LINKS_SEARCH, "select_anchor", zSql, scan_len
        );
    }
    slots.l1.start = pre_l1->end;
    slots.l1.end = cte.start;
    emby_span_rtrim(zSql, &slots.l1);
    if (!validate_numeric_slot(zSql, &slots.l1)) {
        return emby_capture_miss(
            db, capture_boundary, OBS_MISS_CAPTURE,
            OBS_MODE_EMBY_LINKS_SEARCH, "ancestor_slot", zSql, scan_len
        );
    }
    if (!find_unique_token_after(zSql, scan_len, cte.end, EMBY_ANCHOR_LINKS_410_TYPE1, &type1) ||
        !find_unique_token_after(zSql, scan_len, type1.end, EMBY_ANCHOR_LINKS_410_TWO, &two) ||
        !find_unique_token_after(zSql, scan_len, two.end, EMBY_ANCHOR_LINKS_410_TYPE2, &type2) ||
        !find_unique_token_after(zSql, scan_len, type2.end, EMBY_ANCHOR_CTE_END3, &end3)) {
        return emby_capture_miss(
            db, capture_boundary, OBS_MISS_CAPTURE,
            OBS_MODE_EMBY_LINKS_SEARCH, "tail_anchor", zSql, scan_len
        );
    }
    slots.mid.start = cte.end;
    slots.mid.end = type1.start;
    emby_span_rtrim(zSql, &slots.mid);
    mid2.start = two.end;
    mid2.end = type2.start;
    emby_span_rtrim(zSql, &mid2);
    if (!emby_spans_byte_equal(zSql, &slots.mid, &mid2) ||
        !emby_links_410_mid_valid(zSql, &slots.mid)) {
        return emby_capture_miss(
            db, capture_boundary, OBS_MISS_CAPTURE,
            OBS_MODE_EMBY_LINKS_SEARCH, "tail_anchor", zSql, scan_len
        );
    }
    slots.t1.start = type1.end;
    slots.t1.end = two.start;
    emby_span_rtrim(zSql, &slots.t1);
    slots.t2.start = type2.end;
    slots.t2.end = end3.start;
    emby_span_rtrim(zSql, &slots.t2);
    if (!emby_validate_integer_slot(zSql, &slots.t1) ||
        !validate_numeric_slot(zSql, &slots.t2)) {
        return emby_capture_miss(
            db, capture_boundary, OBS_MISS_CAPTURE,
            OBS_MODE_EMBY_LINKS_SEARCH, "type_slot", zSql, scan_len
        );
    }
    if (count_tokens_after(zSql, scan_len, 0, EMBY_MEMBER_LINKS, &member) != 1 ||
        member.start < end3.end) {
        return emby_capture_miss(
            db, capture_boundary, OBS_MISS_CAPTURE,
            OBS_MODE_EMBY_LINKS_SEARCH, "membership", zSql, scan_len
        );
    }
    slots.membership = member;
    return emby_build_splice_candidate(
        db, zSql, bounded_len, scan_len, slots.membership, &slots,
        arms, sizeof(arms) / sizeof(arms[0]), 1, OBS_MODE_EMBY_LINKS_SEARCH, candidate
    );
}

static emby_match_result emby_match_resume_simple(
    sqlite3 *db,
    const char *zSql,
    size_t bounded_len,
    size_t scan_len,
    emby_rewrite_candidate *candidate
) {
    static const emby_exists_arm_id arms[] = {EMBY_EXISTS_ARM_ANCESTOR};
    emby_slots slots;
    emby_span a1;
    emby_span a2;
    emby_span a3;
    emby_span limit_slot;

    if (emby_token_present(zSql, scan_len, EMBY_GUARD_PLAYLISTS)) return EMBY_MATCH_MISS;
    if (emby_token_present(zSql, scan_len, "LastWatchedEpisodes")) return EMBY_MATCH_MISS;
    if (emby_token_present(zSql, scan_len, "SimB_Ids")) return EMBY_MATCH_MISS;
    if (!emby_sql_has_bytes(zSql, scan_len, "UserDatas.playbackPositionTicks > 0")) {
        return EMBY_MATCH_MISS;
    }
    memset(&slots, 0, sizeof(slots));
    if (!find_unique_token_after(zSql, scan_len, 0, EMBY_ANCHOR_PRE_L1, &a1)) return EMBY_MATCH_MISS;
    if (!find_unique_token_after(zSql, scan_len, a1.end, EMBY_ANCHOR_SELECT_AFTER_L1, &a2)) return EMBY_MATCH_MISS;
    slots.l1.start = a1.end;
    slots.l1.end = a2.start;
    emby_span_rtrim(zSql, &slots.l1);
    if (!validate_numeric_slot(zSql, &slots.l1)) return EMBY_MATCH_MISS;
    if (!find_unique_token_after(zSql, scan_len, a2.end, EMBY_ANCHOR_RESUME_SIMPLE_TAIL, &a3)) {
        return EMBY_MATCH_MISS;
    }
    if (!emby_parse_trailing_integer(zSql, scan_len, a3.end, &limit_slot)) return EMBY_MATCH_MISS;
    if (!emby_find_unique_token_between(zSql, scan_len, 0, scan_len, EMBY_MEMBER_ANCESTORS,
                                        &slots.membership)) {
        return EMBY_MATCH_MISS;
    }
    if (slots.membership.start < a3.start || slots.membership.end > a3.end) return EMBY_MATCH_MISS;
    return emby_build_splice_candidate(
        db, zSql, bounded_len, scan_len, slots.membership, &slots,
        arms, sizeof(arms) / sizeof(arms[0]), 0, OBS_MODE_EMBY_RESUME_SIMPLE, candidate
    );
}

static emby_match_result emby_match_similar(
    sqlite3 *db,
    const char *zSql,
    size_t bounded_len,
    size_t scan_len,
    emby_rewrite_candidate *candidate
) {
    static const emby_exists_arm_id arms[] = {EMBY_EXISTS_ARM_ANCESTOR};
    emby_slots slots;
    emby_span a1;
    emby_span a2;
    emby_span a3;
    emby_span limit_slot;

    if (emby_token_present(zSql, scan_len, EMBY_GUARD_PLAYLISTS)) return EMBY_MATCH_MISS;
    if (!emby_token_present(zSql, scan_len, "SimB_Ids")) return EMBY_MATCH_MISS;
    if (!emby_token_present(zSql, scan_len, "LinkedCounts")) return EMBY_MATCH_MISS;
    if (!emby_token_present(zSql, scan_len, "SimilarityScore")) return EMBY_MATCH_MISS;
    memset(&slots, 0, sizeof(slots));
    if (!find_unique_token_after(zSql, scan_len, 0, EMBY_ANCHOR_PRE_L1, &a1)) return EMBY_MATCH_MISS;
    if (!find_unique_token_after(zSql, scan_len, a1.end, EMBY_ANCHOR_SIMILAR_AFTER_L1, &a2)) {
        return EMBY_MATCH_MISS;
    }
    slots.l1.start = a1.end;
    slots.l1.end = a2.start;
    emby_span_rtrim(zSql, &slots.l1);
    if (!validate_numeric_slot(zSql, &slots.l1)) return EMBY_MATCH_MISS;
    if (!find_unique_token_after(zSql, scan_len, a2.end, EMBY_ANCHOR_SIMILAR_TAIL, &a3)) {
        return EMBY_MATCH_MISS;
    }
    if (!emby_parse_trailing_integer(zSql, scan_len, a3.end, &limit_slot)) return EMBY_MATCH_MISS;
    if (!emby_find_unique_token_between(zSql, scan_len, 0, scan_len, EMBY_MEMBER_ANCESTORS,
                                        &slots.membership)) {
        return EMBY_MATCH_MISS;
    }
    if (slots.membership.end > a3.start || slots.membership.start < a2.end) return EMBY_MATCH_MISS;
    return emby_build_splice_candidate(
        db, zSql, bounded_len, scan_len, slots.membership, &slots,
        arms, sizeof(arms) / sizeof(arms[0]), 0, OBS_MODE_EMBY_SIMILAR, candidate
    );
}

static int latest_tail_has_guard(const char *zSql, size_t scan_len, const char *guard) {
    return emby_sql_has_bytes(zSql, scan_len, guard);
}

static int emby_latest_prefix_is_with(const char *zSql, size_t prefix_len) {
    fts_lex lx;
    fts_lex_token tok;
    fts_lex_token eof_tok;

    fts_lex_init(&lx, zSql, prefix_len, FTS_LEX_PARAM_NUMBERED_OR_NAMED);
    tok = fts_lex_next_token(&lx);
    if (tok.type != FTS_LEX_TOK_IDENT || !fts_lex_token_text_eq(zSql, &tok, "with")) {
        return 0;
    }
    eof_tok = fts_lex_next_token(&lx);
    return eof_tok.type == FTS_LEX_TOK_EOF;
}

static int emby_find_latest_ancestor_slot(
    const char *zSql,
    size_t scan_len,
    emby_span *slot,
    emby_span *select_anchor,
    const char **sub_reason
) {
    emby_span list_pre;
    emby_span scalar_pre;
    const emby_span *pre;
    const char *select_needle;
    int list_count;
    int scalar_count;
    int select_count;
    int scalar;

    *sub_reason = "prefix";
    list_count = count_tokens_after(
        zSql, scan_len, 0, EMBY_ANCHOR_PRE_L1, &list_pre
    );
    scalar_count = count_tokens_after(
        zSql, scan_len, 0, EMBY_ANCHOR_PRE_L1_SCALAR, &scalar_pre
    );
    if (list_count < 0 || scalar_count < 0 || list_count > 1 || scalar_count > 1 ||
        (list_count == 1) == (scalar_count == 1)) {
        return 0;
    }
    scalar = scalar_count == 1;
    pre = scalar ? &scalar_pre : &list_pre;
    select_needle = scalar ? EMBY_ANCHOR_LATEST_SELECT_SCALAR
                           : EMBY_ANCHOR_LATEST_SELECT;
    if (!emby_latest_prefix_is_with(zSql, pre->start)) {
        return 0;
    }
    *sub_reason = "select_anchor";
    select_count = count_tokens_after(
        zSql, scan_len, pre->end, select_needle, select_anchor
    );
    if (select_count != 1) return 0;
    slot->start = pre->end;
    slot->end = select_anchor->start;
    emby_span_rtrim(zSql, slot);
    *sub_reason = "ancestor_slot";
    if (scalar) {
        if (!emby_validate_integer_slot(zSql, slot) &&
            !(slot->end - slot->start == 2 &&
              memcmp(zSql + slot->start, "-1", 2) == 0)) {
            return 0;
        }
    } else if (!validate_numeric_slot(zSql, slot)) {
        return 0;
    }
    *sub_reason = "ancestor_json";
    return emby_latest_ancestor_json_safe(zSql, slot, scalar);
}

/* The 4.9.x tail first, then the 4.10.3 tail. Both texts contain the type
 * gate and the played filter, so at most one of them occurs in a statement. */
static int emby_find_latest_tail(
    const char *zSql,
    size_t scan_len,
    size_t from,
    const char *tail_49,
    const char *tail_410,
    emby_span *out
) {
    return find_unique_token_after(zSql, scan_len, from, tail_49, out) ||
           find_unique_token_after(zSql, scan_len, from, tail_410, out);
}

static emby_match_result emby_match_episodes_latest(
    sqlite3 *db,
    const char *zSql,
    size_t scan_len,
    emby_rewrite_candidate *candidate
) {
    emby_span a1;
    emby_span a2;
    emby_span a3;
    emby_span a4;
    emby_span l1;
    emby_span projection;
    emby_span user_id;
    emby_span limit_slot;
    emby_span vendor_before_limit;
    emby_piece pieces[12];
    emby_latest_index_state index_state;
    const char *sub_reason;
    size_t limit;
    size_t piece_count;
    int bind_count = 0;
    int limit_is_parameter;

    if (!find_unique_token_after(zSql, scan_len, 0, EMBY_TYPE_EPISODES_LATEST, &a1)) {
        return EMBY_MATCH_MISS;
    }
    if (emby_token_present(zSql, scan_len, "over")) return EMBY_MATCH_MISS;
    if (emby_sql_has_bytes(zSql, scan_len, "LastWatchedEpisodes")) return EMBY_MATCH_MISS;
    if (latest_tail_has_guard(zSql, scan_len, "ORDER BY SeriesName")) return EMBY_MATCH_MISS;
    if (latest_tail_has_guard(zSql, scan_len, "COLLATE NATURALSORT")) return EMBY_MATCH_MISS;
    if (!emby_find_latest_ancestor_slot(
            zSql, scan_len, &l1, &a2, &sub_reason
        )) {
        return emby_capture_miss(
            db, 1, OBS_MISS_CAPTURE,
            OBS_MODE_EMBY_EPISODES_LATEST, sub_reason, zSql, scan_len
        );
    }
    if (!find_unique_token_after(zSql, scan_len, a2.end, EMBY_ANCHOR_LATEST_FROM, &a3)) {
        return emby_capture_miss(
            db, 1, OBS_MISS_CAPTURE,
            OBS_MODE_EMBY_EPISODES_LATEST, "from_anchor", zSql, scan_len
        );
    }

    projection.start = a2.end;
    projection.end = a3.start;
    if (projection.end <= projection.start || projection.end - projection.start > EMBY_SLOT_CAP ||
        emby_sql_has_bytes(zSql + projection.start, projection.end - projection.start, "WithAncestors") ||
        emby_span_has_byte(zSql, &projection, '(') ||
        emby_projection_has_rejected_ident(zSql, &projection)) {
        return emby_capture_miss(
            db, 1, OBS_MISS_CAPTURE,
            OBS_MODE_EMBY_EPISODES_LATEST, "projection", zSql, scan_len
        );
    }
    if (!emby_find_latest_tail(
            zSql, scan_len, a3.end, EMBY_ANCHOR_LATEST_TAIL,
            EMBY_ANCHOR_LATEST_TAIL_410, &a4
        )) {
        return emby_capture_miss(
            db, 1, OBS_MISS_CAPTURE,
            OBS_MODE_EMBY_EPISODES_LATEST, "tail_anchor", zSql, scan_len
        );
    }
    user_id.start = a3.end;
    user_id.end = a4.start;
    emby_span_rtrim(zSql, &user_id);
    if (!emby_validate_integer_slot(zSql, &user_id)) {
        return emby_capture_miss(
            db, 1, OBS_MISS_CAPTURE,
            OBS_MODE_EMBY_EPISODES_LATEST, "user_slot", zSql, scan_len
        );
    }
    if (!emby_parse_trailing_integer_or_parameter(
            zSql, scan_len, a4.end, &limit_slot
        )) {
        return emby_capture_miss(
            db, 1, OBS_MISS_CAPTURE,
            OBS_MODE_EMBY_EPISODES_LATEST, "limit", zSql, scan_len
        );
    }
    limit_is_parameter = emby_span_is_parameter_token(zSql, scan_len, &limit_slot);
    if (!limit_is_parameter && !emby_latest_limit_supported(zSql, &limit_slot)) {
        return emby_capture_miss(
            db, 1, OBS_MISS_OUT_OF_SCOPE,
            OBS_MODE_EMBY_EPISODES_LATEST, "limit_unsupported", zSql, scan_len
        );
    }
    if (!emby_latest_bind_slots_valid(
            zSql, scan_len, NULL, &limit_slot, &bind_count
        ) || bind_count != limit_is_parameter) {
        return emby_capture_miss(
            db, 1, OBS_MISS_OUT_OF_SCOPE,
            OBS_MODE_EMBY_EPISODES_LATEST, "bind", zSql, scan_len
        );
    }
    index_state = emby_latest_index_ready(db);
    if (index_state != EMBY_LATEST_INDEX_PRESENT) {
        if (index_state == EMBY_LATEST_INDEX_MISSING) {
            obs_log_index_missing(db, OBS_MODE_EMBY_EPISODES_LATEST);
        } else {
            obs_log_rewrite_skipped(
                db, "index_probe_error", OBS_MODE_EMBY_EPISODES_LATEST
            );
        }
        return EMBY_MATCH_MISS;
    }

    if (limit_is_parameter) {
        vendor_before_limit.start = 0;
        vendor_before_limit.end = limit_slot.start;
        pieces[0] = (emby_piece){EMBY_EPISODES_LATEST_BOUND_TPL_0, &limit_slot};
        pieces[1] = (emby_piece){EMBY_EPISODES_LATEST_BOUND_TPL_1, &l1};
        pieces[2] = (emby_piece){EMBY_EPISODES_LATEST_BOUND_TPL_2, &user_id};
        pieces[3] = (emby_piece){EMBY_EPISODES_LATEST_BOUND_TPL_3, &user_id};
        pieces[4] = (emby_piece){EMBY_EPISODES_LATEST_BOUND_TPL_4, &user_id};
        pieces[5] = (emby_piece){EMBY_EPISODES_LATEST_BOUND_TPL_5, &projection};
        pieces[6] = (emby_piece){EMBY_EPISODES_LATEST_BOUND_TPL_6, &user_id};
        pieces[7] = (emby_piece){EMBY_EPISODES_LATEST_BOUND_TPL_7, &vendor_before_limit};
        pieces[8] = (emby_piece){EMBY_EPISODES_LATEST_BOUND_TPL_8, NULL};
        piece_count = 9;
    } else {
        pieces[0] = (emby_piece){EMBY_EPISODES_LATEST_LITERAL_TPL_0, &l1};
        pieces[1] = (emby_piece){EMBY_EPISODES_LATEST_LITERAL_TPL_1, &user_id};
        pieces[2] = (emby_piece){EMBY_EPISODES_LATEST_LITERAL_TPL_2, &limit_slot};
        pieces[3] = (emby_piece){EMBY_EPISODES_LATEST_LITERAL_TPL_3, &limit_slot};
        pieces[4] = (emby_piece){EMBY_EPISODES_LATEST_LITERAL_TPL_4, &limit_slot};
        pieces[5] = (emby_piece){EMBY_EPISODES_LATEST_LITERAL_TPL_5, &user_id};
        pieces[6] = (emby_piece){EMBY_EPISODES_LATEST_LITERAL_TPL_6, &limit_slot};
        pieces[7] = (emby_piece){EMBY_EPISODES_LATEST_LITERAL_TPL_7, &user_id};
        pieces[8] = (emby_piece){EMBY_EPISODES_LATEST_LITERAL_TPL_8, &limit_slot};
        pieces[9] = (emby_piece){EMBY_EPISODES_LATEST_LITERAL_TPL_9, &projection};
        pieces[10] = (emby_piece){EMBY_EPISODES_LATEST_LITERAL_TPL_10, &user_id};
        pieces[11] = (emby_piece){EMBY_EPISODES_LATEST_LITERAL_TPL_11, &limit_slot};
        piece_count = 12;
    }
    candidate->mode = OBS_MODE_EMBY_EPISODES_LATEST;
    candidate->sql = emby_build_pieces(
        zSql, pieces, piece_count, &candidate->rewrite_len
    );
    if (!candidate->sql) return EMBY_MATCH_BUILD_FAILED;
    limit = (size_t)sqlite3_limit(db, SQLITE_LIMIT_SQL_LENGTH, -1);
    if (candidate->rewrite_len > limit || candidate->rewrite_len > (size_t)INT_MAX) {
        free(candidate->sql);
        candidate->sql = NULL;
        return EMBY_MATCH_BUILD_FAILED;
    }
    if (!emby_projection_column_count(
            zSql, &projection, &candidate->expected_column_count
        )) {
        free(candidate->sql);
        candidate->sql = NULL;
        return emby_capture_miss(
            db, 1, OBS_MISS_CAPTURE,
            OBS_MODE_EMBY_EPISODES_LATEST, "projection", zSql, scan_len
        );
    }
    candidate->expected_bind_count = bind_count;
    candidate->date_index_name = EMBY_LATEST_EPISODES_DCN_GK_INDEX_NAME;
    candidate->group_index_name = EMBY_LATEST_INDEX_NAME;
    candidate->require_latest_acceptance = 1;
    candidate->scan_out_len = candidate->rewrite_len;
    return EMBY_MATCH_BUILT;
}

static emby_match_result emby_match_movies_latest(
    sqlite3 *db,
    const char *zSql,
    size_t scan_len,
    emby_rewrite_candidate *candidate
) {
    emby_span type_gate;
    emby_span a2;
    emby_span a3;
    emby_span a4;
    emby_span l1;
    emby_span projection;
    emby_span user_id;
    emby_span limit_slot;
    emby_span vendor_before_limit;
    emby_piece pieces[12];
    emby_latest_index_state index_state;
    const char *sub_reason;
    size_t limit;
    size_t piece_count;
    int bind_count = 0;
    int limit_is_parameter;

    if (!find_unique_token_after(zSql, scan_len, 0, EMBY_TYPE_MOVIES_LATEST, &type_gate)) {
        return EMBY_MATCH_MISS;
    }
    if (emby_token_present(zSql, scan_len, "over")) return EMBY_MATCH_MISS;
    if (emby_sql_has_bytes(zSql, scan_len, "LastWatchedEpisodes")) return EMBY_MATCH_MISS;
    if (!emby_find_latest_ancestor_slot(
            zSql, scan_len, &l1, &a2, &sub_reason
        )) {
        return emby_capture_miss(
            db, 1, OBS_MISS_CAPTURE,
            OBS_MODE_EMBY_MOVIES_LATEST, sub_reason, zSql, scan_len
        );
    }
    if (!find_unique_token_after(zSql, scan_len, a2.end, EMBY_ANCHOR_LATEST_FROM, &a3)) {
        return emby_capture_miss(
            db, 1, OBS_MISS_CAPTURE,
            OBS_MODE_EMBY_MOVIES_LATEST, "from_anchor", zSql, scan_len
        );
    }
    projection.start = a2.end;
    projection.end = a3.start;
    if (projection.end <= projection.start || projection.end - projection.start > EMBY_SLOT_CAP ||
        emby_sql_has_bytes(zSql + projection.start, projection.end - projection.start, "WithAncestors") ||
        emby_span_has_byte(zSql, &projection, '(') ||
        emby_projection_has_rejected_ident(zSql, &projection)) {
        return emby_capture_miss(
            db, 1, OBS_MISS_CAPTURE,
            OBS_MODE_EMBY_MOVIES_LATEST, "projection", zSql, scan_len
        );
    }
    if (!emby_find_latest_tail(
            zSql, scan_len, a3.end, EMBY_ANCHOR_MOVIES_LATEST_TAIL,
            EMBY_ANCHOR_MOVIES_LATEST_TAIL_410, &a4
        )) {
        return emby_capture_miss(
            db, 1, OBS_MISS_CAPTURE,
            OBS_MODE_EMBY_MOVIES_LATEST, "tail_anchor", zSql, scan_len
        );
    }
    user_id.start = a3.end;
    user_id.end = a4.start;
    emby_span_rtrim(zSql, &user_id);
    if (!emby_validate_integer_slot(zSql, &user_id)) {
        return emby_capture_miss(
            db, 1, OBS_MISS_CAPTURE,
            OBS_MODE_EMBY_MOVIES_LATEST, "user_slot", zSql, scan_len
        );
    }
    if (!emby_parse_trailing_integer_or_parameter(
            zSql, scan_len, a4.end, &limit_slot
        )) {
        return emby_capture_miss(
            db, 1, OBS_MISS_CAPTURE,
            OBS_MODE_EMBY_MOVIES_LATEST, "limit", zSql, scan_len
        );
    }
    limit_is_parameter = emby_span_is_parameter_token(zSql, scan_len, &limit_slot);
    if (!limit_is_parameter && !emby_latest_limit_supported(zSql, &limit_slot)) {
        return emby_capture_miss(
            db, 1, OBS_MISS_OUT_OF_SCOPE,
            OBS_MODE_EMBY_MOVIES_LATEST, "limit_unsupported", zSql, scan_len
        );
    }
    if (!emby_latest_bind_slots_valid(
            zSql, scan_len, NULL, &limit_slot, &bind_count
        ) || bind_count != limit_is_parameter) {
        return emby_capture_miss(
            db, 1, OBS_MISS_OUT_OF_SCOPE,
            OBS_MODE_EMBY_MOVIES_LATEST, "bind", zSql, scan_len
        );
    }
    index_state = emby_latest_movies_indexes_ready(db);
    if (index_state != EMBY_LATEST_INDEX_PRESENT) {
        if (index_state == EMBY_LATEST_INDEX_MISSING) {
            obs_log_index_missing(db, OBS_MODE_EMBY_MOVIES_LATEST);
        } else {
            obs_log_rewrite_skipped(
                db, "index_probe_error", OBS_MODE_EMBY_MOVIES_LATEST
            );
        }
        return EMBY_MATCH_MISS;
    }

    if (limit_is_parameter) {
        vendor_before_limit.start = 0;
        vendor_before_limit.end = limit_slot.start;
        pieces[0] = (emby_piece){EMBY_MOVIES_LATEST_BOUND_TPL_0, &limit_slot};
        pieces[1] = (emby_piece){EMBY_MOVIES_LATEST_BOUND_TPL_1, &l1};
        pieces[2] = (emby_piece){EMBY_MOVIES_LATEST_BOUND_TPL_2, &user_id};
        pieces[3] = (emby_piece){EMBY_MOVIES_LATEST_BOUND_TPL_3, &user_id};
        pieces[4] = (emby_piece){EMBY_MOVIES_LATEST_BOUND_TPL_4, &user_id};
        pieces[5] = (emby_piece){EMBY_MOVIES_LATEST_BOUND_TPL_5, &projection};
        pieces[6] = (emby_piece){EMBY_MOVIES_LATEST_BOUND_TPL_6, &user_id};
        pieces[7] = (emby_piece){EMBY_MOVIES_LATEST_BOUND_TPL_7, &vendor_before_limit};
        pieces[8] = (emby_piece){EMBY_MOVIES_LATEST_BOUND_TPL_8, NULL};
        piece_count = 9;
    } else {
        pieces[0] = (emby_piece){EMBY_MOVIES_LATEST_LITERAL_TPL_0, &l1};
        pieces[1] = (emby_piece){EMBY_MOVIES_LATEST_LITERAL_TPL_1, &user_id};
        pieces[2] = (emby_piece){EMBY_MOVIES_LATEST_LITERAL_TPL_2, &limit_slot};
        pieces[3] = (emby_piece){EMBY_MOVIES_LATEST_LITERAL_TPL_3, &limit_slot};
        pieces[4] = (emby_piece){EMBY_MOVIES_LATEST_LITERAL_TPL_4, &limit_slot};
        pieces[5] = (emby_piece){EMBY_MOVIES_LATEST_LITERAL_TPL_5, &user_id};
        pieces[6] = (emby_piece){EMBY_MOVIES_LATEST_LITERAL_TPL_6, &limit_slot};
        pieces[7] = (emby_piece){EMBY_MOVIES_LATEST_LITERAL_TPL_7, &user_id};
        pieces[8] = (emby_piece){EMBY_MOVIES_LATEST_LITERAL_TPL_8, &limit_slot};
        pieces[9] = (emby_piece){EMBY_MOVIES_LATEST_LITERAL_TPL_9, &projection};
        pieces[10] = (emby_piece){EMBY_MOVIES_LATEST_LITERAL_TPL_10, &user_id};
        pieces[11] = (emby_piece){EMBY_MOVIES_LATEST_LITERAL_TPL_11, &limit_slot};
        piece_count = 12;
    }
    candidate->mode = OBS_MODE_EMBY_MOVIES_LATEST;
    candidate->sql = emby_build_pieces(
        zSql, pieces, piece_count, &candidate->rewrite_len
    );
    if (!candidate->sql) return EMBY_MATCH_BUILD_FAILED;
    limit = (size_t)sqlite3_limit(db, SQLITE_LIMIT_SQL_LENGTH, -1);
    if (candidate->rewrite_len > limit || candidate->rewrite_len > (size_t)INT_MAX) {
        free(candidate->sql);
        candidate->sql = NULL;
        return EMBY_MATCH_BUILD_FAILED;
    }
    if (!emby_projection_column_count(
            zSql, &projection, &candidate->expected_column_count
        )) {
        free(candidate->sql);
        candidate->sql = NULL;
        return emby_capture_miss(
            db, 1, OBS_MISS_CAPTURE,
            OBS_MODE_EMBY_MOVIES_LATEST, "projection", zSql, scan_len
        );
    }
    candidate->expected_bind_count = bind_count;
    candidate->date_index_name = EMBY_LATEST_MOVIES_INDEX_NAME;
    candidate->group_index_name = EMBY_LATEST_MOVIES_PUK_DC_INDEX_NAME;
    candidate->require_latest_acceptance = 1;
    candidate->scan_out_len = candidate->rewrite_len;
    return EMBY_MATCH_BUILT;
}

static emby_match_result emby_match_mixed_latest(
    sqlite3 *db,
    const char *zSql,
    size_t scan_len,
    emby_rewrite_candidate *candidate
) {
    emby_span type_gate;
    emby_span list_anchor;
    emby_span select_anchor;
    emby_span from_anchor;
    emby_span tail_anchor;
    emby_span ancestors;
    emby_span projection;
    emby_span user_id;
    emby_span limit_slot;
    emby_span vendor_before_limit;
    emby_span vendor_before_user;
    emby_span vendor_between_user_and_limit;
    emby_piece pieces[12];
    emby_latest_index_state index_state;
    const char *sub_reason;
    size_t limit;
    size_t projection_len;
    size_t piece_count;
    int bind_count = 0;
    int user_is_parameter;
    int limit_is_parameter;

    if (!find_unique_token_after(zSql, scan_len, 0, EMBY_TYPE_MIXED_LATEST, &type_gate)) {
        return EMBY_MATCH_MISS;
    }
    if (emby_token_present(zSql, scan_len, "over") ||
        emby_sql_has_bytes(zSql, scan_len, "LastWatchedEpisodes") ||
        emby_sql_has_bytes(zSql, scan_len, "IsFavorite=1") ||
        emby_sql_has_bytes(zSql, scan_len, "PremiereDate>=") ||
        emby_sql_has_bytes(zSql, scan_len, "COLLATE NATURALSORT") ||
        emby_sql_has_bytes(zSql, scan_len, "ORDER BY RANDOM()") ||
        emby_token_present(zSql, scan_len, "OFFSET")) {
        return EMBY_MATCH_MISS;
    }
    sub_reason = "prefix";
    if (count_tokens_after(zSql, scan_len, 0, EMBY_ANCHOR_PRE_L1, &list_anchor) != 1 ||
        !emby_find_latest_ancestor_slot(
            zSql, scan_len, &ancestors, &select_anchor, &sub_reason
        )) {
        obs_miss_reason reason = OBS_MISS_CAPTURE;
        if (strcmp(sub_reason, "ancestor_slot") == 0 &&
            emby_statement_has_bind_parameter(zSql, scan_len)) {
            reason = OBS_MISS_OUT_OF_SCOPE;
            sub_reason = "bind";
        }
        return emby_capture_miss(
            db, 1, reason,
            OBS_MODE_EMBY_MIXED_LATEST, sub_reason, zSql, scan_len
        );
    }
    if (!find_unique_token_after(
            zSql, scan_len, select_anchor.end, EMBY_ANCHOR_LATEST_FROM, &from_anchor
        )) {
        return emby_capture_miss(
            db, 1, OBS_MISS_CAPTURE,
            OBS_MODE_EMBY_MIXED_LATEST, "from_anchor", zSql, scan_len
        );
    }
    projection.start = select_anchor.end;
    projection.end = from_anchor.start;
    projection_len = projection.end - projection.start;
    if (projection.end <= projection.start ||
        projection_len != sizeof(EMBY_MIXED_LATEST_PROJECTION) - 1 ||
        memcmp(zSql + projection.start, EMBY_MIXED_LATEST_PROJECTION,
               sizeof(EMBY_MIXED_LATEST_PROJECTION) - 1) != 0) {
        obs_miss_reason reason = OBS_MISS_CAPTURE;
        const char *projection_reason = "projection";
        if (projection.end > projection.start &&
            emby_statement_has_bind_parameter(
                zSql + projection.start, projection_len
            )) {
            reason = OBS_MISS_OUT_OF_SCOPE;
            projection_reason = "bind";
        }
        return emby_capture_miss(
            db, 1, reason,
            OBS_MODE_EMBY_MIXED_LATEST, projection_reason, zSql, scan_len
        );
    }
    if (!emby_find_latest_tail(
            zSql, scan_len, from_anchor.end, EMBY_ANCHOR_MIXED_LATEST_TAIL,
            EMBY_ANCHOR_MIXED_LATEST_TAIL_410, &tail_anchor
        )) {
        return emby_capture_miss(
            db, 1, OBS_MISS_CAPTURE,
            OBS_MODE_EMBY_MIXED_LATEST, "tail_anchor", zSql, scan_len
        );
    }
    user_id.start = from_anchor.end;
    user_id.end = tail_anchor.start;
    emby_span_rtrim(zSql, &user_id);
    user_is_parameter = emby_span_is_parameter_token(zSql, scan_len, &user_id);
    if (!user_is_parameter && !emby_validate_integer_slot(zSql, &user_id)) {
        return emby_capture_miss(
            db, 1, OBS_MISS_CAPTURE,
            OBS_MODE_EMBY_MIXED_LATEST, "user_slot", zSql, scan_len
        );
    }
    if (!emby_parse_trailing_integer_or_parameter(
            zSql, scan_len, tail_anchor.end, &limit_slot
        )) {
        return emby_capture_miss(
            db, 1, OBS_MISS_CAPTURE,
            OBS_MODE_EMBY_MIXED_LATEST, "limit", zSql, scan_len
        );
    }
    limit_is_parameter = emby_span_is_parameter_token(zSql, scan_len, &limit_slot);
    if (!limit_is_parameter && !emby_latest_limit_supported(zSql, &limit_slot)) {
        return emby_capture_miss(
            db, 1, OBS_MISS_OUT_OF_SCOPE,
            OBS_MODE_EMBY_MIXED_LATEST, "limit_unsupported", zSql, scan_len
        );
    }
    if (!emby_latest_bind_slots_valid(
            zSql, scan_len, &user_id, &limit_slot, &bind_count
        ) || bind_count != user_is_parameter + limit_is_parameter) {
        return emby_capture_miss(
            db, 1, OBS_MISS_OUT_OF_SCOPE,
            OBS_MODE_EMBY_MIXED_LATEST, "bind", zSql, scan_len
        );
    }
    index_state = emby_latest_mixed_indexes_ready(db);
    if (index_state != EMBY_LATEST_INDEX_PRESENT) {
        if (index_state == EMBY_LATEST_INDEX_MISSING) {
            obs_log_index_missing(db, OBS_MODE_EMBY_MIXED_LATEST);
        } else {
            obs_log_rewrite_skipped(
                db, "index_probe_error", OBS_MODE_EMBY_MIXED_LATEST
            );
        }
        return EMBY_MATCH_MISS;
    }

    if (!user_is_parameter && !limit_is_parameter) {
        pieces[0] = (emby_piece){EMBY_MIXED_LATEST_LITERAL_TPL_0, &ancestors};
        pieces[1] = (emby_piece){EMBY_MIXED_LATEST_LITERAL_TPL_1, &user_id};
        pieces[2] = (emby_piece){EMBY_MIXED_LATEST_LITERAL_TPL_2, &limit_slot};
        pieces[3] = (emby_piece){EMBY_MIXED_LATEST_LITERAL_TPL_3, &limit_slot};
        pieces[4] = (emby_piece){EMBY_MIXED_LATEST_LITERAL_TPL_4, &limit_slot};
        pieces[5] = (emby_piece){EMBY_MIXED_LATEST_LITERAL_TPL_5, &user_id};
        pieces[6] = (emby_piece){EMBY_MIXED_LATEST_LITERAL_TPL_6, &limit_slot};
        pieces[7] = (emby_piece){EMBY_MIXED_LATEST_LITERAL_TPL_7, &user_id};
        pieces[8] = (emby_piece){EMBY_MIXED_LATEST_LITERAL_TPL_8, &limit_slot};
        pieces[9] = (emby_piece){EMBY_MIXED_LATEST_LITERAL_TPL_9, &projection};
        pieces[10] = (emby_piece){EMBY_MIXED_LATEST_LITERAL_TPL_10, &user_id};
        pieces[11] = (emby_piece){EMBY_MIXED_LATEST_LITERAL_TPL_11, &limit_slot};
        piece_count = 12;
    } else if (user_is_parameter && !limit_is_parameter) {
        pieces[0] = (emby_piece){EMBY_MIXED_LATEST_USER_BOUND_TPL_0, &user_id};
        pieces[1] = (emby_piece){EMBY_MIXED_LATEST_USER_BOUND_TPL_1, &ancestors};
        pieces[2] = (emby_piece){EMBY_MIXED_LATEST_USER_BOUND_TPL_2, &limit_slot};
        pieces[3] = (emby_piece){EMBY_MIXED_LATEST_USER_BOUND_TPL_3, &limit_slot};
        pieces[4] = (emby_piece){EMBY_MIXED_LATEST_USER_BOUND_TPL_4, &limit_slot};
        pieces[5] = (emby_piece){EMBY_MIXED_LATEST_USER_BOUND_TPL_5, &limit_slot};
        pieces[6] = (emby_piece){EMBY_MIXED_LATEST_USER_BOUND_TPL_6, &limit_slot};
        pieces[7] = (emby_piece){EMBY_MIXED_LATEST_USER_BOUND_TPL_7, &projection};
        pieces[8] = (emby_piece){EMBY_MIXED_LATEST_USER_BOUND_TPL_8, &limit_slot};
        piece_count = 9;
    } else if (!user_is_parameter && limit_is_parameter) {
        vendor_before_limit.start = 0;
        vendor_before_limit.end = limit_slot.start;
        pieces[0] = (emby_piece){EMBY_MIXED_LATEST_LIMIT_BOUND_TPL_0, &user_id};
        pieces[1] = (emby_piece){EMBY_MIXED_LATEST_LIMIT_BOUND_TPL_1, &limit_slot};
        pieces[2] = (emby_piece){EMBY_MIXED_LATEST_LIMIT_BOUND_TPL_2, &ancestors};
        pieces[3] = (emby_piece){EMBY_MIXED_LATEST_LIMIT_BOUND_TPL_3, &projection};
        pieces[4] = (emby_piece){EMBY_MIXED_LATEST_LIMIT_BOUND_TPL_4, &vendor_before_limit};
        pieces[5] = (emby_piece){EMBY_MIXED_LATEST_LIMIT_BOUND_TPL_5, NULL};
        piece_count = 6;
    } else {
        vendor_before_user.start = 0;
        vendor_before_user.end = user_id.start;
        vendor_between_user_and_limit.start = user_id.end;
        vendor_between_user_and_limit.end = limit_slot.start;
        pieces[0] = (emby_piece){EMBY_MIXED_LATEST_BOTH_BOUND_TPL_0, &user_id};
        pieces[1] = (emby_piece){EMBY_MIXED_LATEST_BOTH_BOUND_TPL_1, &limit_slot};
        pieces[2] = (emby_piece){EMBY_MIXED_LATEST_BOTH_BOUND_TPL_2, &ancestors};
        pieces[3] = (emby_piece){EMBY_MIXED_LATEST_BOTH_BOUND_TPL_3, &projection};
        pieces[4] = (emby_piece){EMBY_MIXED_LATEST_BOTH_BOUND_TPL_4, &vendor_before_user};
        pieces[5] = (emby_piece){EMBY_MIXED_LATEST_BOTH_BOUND_TPL_5, &vendor_between_user_and_limit};
        pieces[6] = (emby_piece){EMBY_MIXED_LATEST_BOTH_BOUND_TPL_6, NULL};
        piece_count = 7;
    }
    candidate->mode = OBS_MODE_EMBY_MIXED_LATEST;
    candidate->sql = emby_build_pieces(
        zSql, pieces, piece_count, &candidate->rewrite_len
    );
    if (!candidate->sql) return EMBY_MATCH_BUILD_FAILED;
    limit = (size_t)sqlite3_limit(db, SQLITE_LIMIT_SQL_LENGTH, -1);
    if (candidate->rewrite_len > limit || candidate->rewrite_len > (size_t)INT_MAX) {
        free(candidate->sql);
        candidate->sql = NULL;
        return EMBY_MATCH_BUILD_FAILED;
    }
    candidate->expected_bind_count = bind_count;
    candidate->expected_column_count = 19;
    candidate->date_index_name = EMBY_LATEST_MIXED_DCN_GK_INDEX_NAME;
    candidate->group_index_name = EMBY_LATEST_MIXED_GK_DC_INDEX_NAME;
    candidate->require_latest_acceptance = 1;
    candidate->scan_out_len = candidate->rewrite_len;
    return EMBY_MATCH_BUILT;
}

static char *emby_build_rewritten_sql(
    sqlite3 *db,
    const char *zSql,
    size_t bounded_len,
    size_t scan_len,
    const emby_span *rhs_span,
    const emby_slots *slots,
    size_t *scan_out_len,
    size_t *rewrite_len
) {
    size_t arms_len = 0;
    char *arms = build_exists_arms(zSql, slots, &arms_len);
    size_t membership_old_len = slots->membership.end - slots->membership.start;
    size_t rhs_len = rhs_span->end - rhs_span->start;
    size_t out_len = bounded_len;
    size_t limit;
    char *rewritten;
    char *p;

    if (!arms) return NULL;
    if (rhs_span->start > rhs_span->end ||
        slots->membership.start > slots->membership.end ||
        rhs_span->end > scan_len ||
        slots->membership.end > scan_len) {
        free(arms);
        return NULL;
    }
    if (rhs_span->end > slots->membership.start) {
        free(arms);
        return NULL;
    }

    if (out_len < membership_old_len) {
        free(arms);
        return NULL;
    }
    out_len -= membership_old_len;
    if (!add_size(&out_len, arms_len)) {
        free(arms);
        return NULL;
    }
    if (!add_size(&out_len, EMBY_SCALAR_OPEN_LEN + EMBY_SCALAR_CLOSE_LEN)) {
        free(arms);
        return NULL;
    }

    limit = (size_t)sqlite3_limit(db, SQLITE_LIMIT_SQL_LENGTH, -1);
    if (out_len > limit || out_len > (size_t)INT_MAX) {
        free(arms);
        return NULL;
    }

    rewritten = (char *)malloc(out_len + 1);
    if (!rewritten) {
        free(arms);
        return NULL;
    }
    p = rewritten;

    append_bytes(&p, zSql, rhs_span->start);
    append_bytes(&p, EMBY_SCALAR_OPEN, EMBY_SCALAR_OPEN_LEN);
    append_bytes(&p, zSql + rhs_span->start, rhs_len);
    *p++ = ')';
    append_bytes(&p, zSql + rhs_span->end, slots->membership.start - rhs_span->end);
    append_bytes(&p, arms, arms_len);
    append_bytes(&p, zSql + slots->membership.end, bounded_len - slots->membership.end);

    rewritten[out_len] = 0;
    *scan_out_len = scan_len - membership_old_len + arms_len +
                    EMBY_SCALAR_OPEN_LEN + EMBY_SCALAR_CLOSE_LEN;
    *rewrite_len = out_len;
    free(arms);
    return rewritten;
}

static int emby_map_end_tail(
    const char *zSql,
    const char *rewritten,
    const char *rewritten_tail,
    size_t original_sql_len,
    size_t rewritten_sql_len,
    const char **mapped_tail
) {
    if (!rewritten_tail) {
        *mapped_tail = NULL;
        return 1;
    }
    if (rewritten_tail != rewritten + rewritten_sql_len) return 0;
    *mapped_tail = zSql + original_sql_len;
    return 1;
}

typedef enum emby_candidate_acceptance {
    EMBY_CANDIDATE_ACCEPTED = 0,
    EMBY_CANDIDATE_BIND_MISMATCH,
    EMBY_CANDIDATE_COLUMN_MISMATCH,
    EMBY_CANDIDATE_INDEX_MISMATCH
} emby_candidate_acceptance;

static int emby_count_bytes(const char *text, const char *needle) {
    int count = 0;
    size_t needle_len = strlen(needle);
    const char *p = text;

    if (needle_len == 0) return 0;
    while ((p = strstr(p, needle)) != NULL) {
        count++;
        p += needle_len;
    }
    return count;
}

static emby_candidate_acceptance emby_accept_latest_candidate(
    sqlite3_stmt *stmt,
    const emby_rewrite_candidate *candidate
) {
    int i;
    int bind_count;

    if (!stmt) return EMBY_CANDIDATE_BIND_MISMATCH;
    bind_count = sqlite3_bind_parameter_count(stmt);
    if (bind_count != candidate->expected_bind_count) {
        return EMBY_CANDIDATE_BIND_MISMATCH;
    }
    for (i = 1; i <= bind_count; i++) {
        if (sqlite3_bind_parameter_name(stmt, i) != NULL) {
            return EMBY_CANDIDATE_BIND_MISMATCH;
        }
    }
    if (sqlite3_column_count(stmt) != candidate->expected_column_count) {
        return EMBY_CANDIDATE_COLUMN_MISMATCH;
    }
    if (!candidate->date_index_name || !candidate->group_index_name ||
        emby_count_bytes(candidate->sql, candidate->date_index_name) != 1 ||
        emby_count_bytes(candidate->sql, candidate->group_index_name) != 1) {
        return EMBY_CANDIDATE_INDEX_MISMATCH;
    }
    return EMBY_CANDIDATE_ACCEPTED;
}

static const char *emby_candidate_acceptance_reason(emby_candidate_acceptance acceptance) {
    switch (acceptance) {
        case EMBY_CANDIDATE_BIND_MISMATCH:
            return "candidate_bind_mismatch";
        case EMBY_CANDIDATE_COLUMN_MISMATCH:
            return "candidate_column_mismatch";
        case EMBY_CANDIDATE_INDEX_MISMATCH:
            return "candidate_index_mismatch";
        default:
            return "candidate_acceptance_failed";
    }
}

static void emby_log_rewrite_applied(
    sqlite3 *db,
    const char *source,
    size_t source_len,
    const char *rewritten,
    size_t rewritten_len,
    obs_rewrite_mode mode
) {
    obs_log_rewrite_applied(
        mode, db, source, source_len, rewritten, rewritten_len
    );
}

static void maybe_log_l1_l2_mismatch(sqlite3 *db, const char *sql, const emby_slots *slots) {
    size_t l1_len = slots->l1.end - slots->l1.start;
    size_t l2_len = slots->l2.end - slots->l2.start;
    if (l1_len == l2_len &&
        memcmp(sql + slots->l1.start, sql + slots->l2.start, l1_len) == 0) {
        return;
    }
    obs_logf("emby_fts_rewrite",
             "event=slot_mismatch target=emby slot=L1_L2 db=%p l1_len=%zu l2_len=%zu",
             (void*)db, l1_len, l2_len);
}

static int emby_retry_original_after_rewrite_failure(
    fts_rewrite_prepare_kind kind,
    sqlite3 *db,
    const char *zSql,
    int nByte,
    unsigned int prepFlags,
    sqlite3_stmt **ppStmt,
    const char **pzTail
) {
    if (ppStmt && *ppStmt) {
        sqlite3_finalize(*ppStmt);
        *ppStmt = NULL;
    }
    return call_downstream_prepare(kind, db, zSql, nByte, prepFlags, ppStmt, pzTail);
}

/* Emby 4.10.3 person list (person-items). The statement names one person in
 * both CTE copies and the outer join, and filters on the membership arm
 * `(A.Id in WithAncestors OR A.Id in WithItemLinkItemIds)` as a top-level
 * WHERE conjunct. Only that arm changes. */
static const char EMBY_PL_LINKS_CTE[] =
    ") ),WithItemLinkItemIds AS (select ItemLinks2.LinkedId From ItemLinks2 join MediaItems MediaItemsInnerItemLinks on MediaItemsInnerItemLinks.Id=ItemLinks2.ItemId and MediaItemsInnerItemLinks.Type in (";
static const char EMBY_PL_LINKS_MID[] =
    ") AND (MediaItemsInnerItemLinks.Id in WithAncestors OR MediaItemsInnerItemLinks.Type=9)  Join ItemPeople2 ItemPeopleFilters on ItemPeopleFilters.ItemId=MediaItemsInnerItemLinks.Id and ItemPeopleFilters.PersonId=";
static const char EMBY_PL_LINKS_TWO[] =
    "where ItemLinks2.Type=6 union select ItemLinks2TwoLevel.LinkedId from ItemLinks2 ItemLinks2TwoLevel where itemid in (select ItemLinks2.LinkedId From ItemLinks2 join MediaItems MediaItemsInnerItemLinks on MediaItemsInnerItemLinks.Id=ItemLinks2.ItemId and MediaItemsInnerItemLinks.Type in (";
static const char EMBY_PL_LINKS_END[] = "where ItemLinks2.Type=6))select";
static const char EMBY_PL_OUTER[] =
    "from mediaitems A Join ItemPeople2 ItemPeopleFilters on ItemPeopleFilters.ItemId=A.Id and ItemPeopleFilters.PersonId=";

/* The arm at `arm` sits at paren depth 0 of a WHERE clause that starts after
 * `start`, right after an AND and before an AND or the end of the WHERE
 * clause: a positive conjunct, never negated and never tested further. */
static int emby_arm_is_where_conjunct(
    const char *sql,
    size_t len,
    size_t start,
    const emby_span *arm
) {
    fts_lex lx;
    fts_lex_token prev = {FTS_LEX_TOK_EOF, 0, 0, 0};
    fts_lex_token tok;
    int depth = 0;
    int where_seen = 0;

    if (start > len || arm->start < start) return 0;
    fts_lex_init(&lx, sql, len, FTS_LEX_PARAM_NUMBERED_OR_NAMED);
    lx.pos = start;
    for (;;) {
        tok = fts_lex_next_token(&lx);
        if (tok.type == FTS_LEX_TOK_ERROR) return 0;
        if (tok.type == FTS_LEX_TOK_EOF || tok.start >= arm->start) break;
        if (tok.type == FTS_LEX_TOK_SYMBOL && tok.symbol == '(') {
            depth++;
        } else if (tok.type == FTS_LEX_TOK_SYMBOL && tok.symbol == ')') {
            if (depth == 0) return 0;
            depth--;
        } else if (depth == 0 && tok.type == FTS_LEX_TOK_IDENT &&
                   fts_lex_token_text_eq(sql, &tok, "where")) {
            where_seen = 1;
        }
        prev = tok;
    }
    if (tok.type == FTS_LEX_TOK_EOF || tok.start != arm->start) return 0;
    if (!(depth == 0 && where_seen &&
          prev.type == FTS_LEX_TOK_IDENT && fts_lex_token_text_eq(sql, &prev, "AND"))) {
        return 0;
    }
    /* What follows must end the conjunct: a postfix operator such as IS
     * FALSE or IS NULL tells NULL from false, which IN and EXISTS differ on. */
    lx.pos = arm->end;
    tok = fts_lex_next_token(&lx);
    if (tok.type == FTS_LEX_TOK_EOF) return 1;
    if (tok.type == FTS_LEX_TOK_SYMBOL) return tok.symbol == ';';
    if (tok.type != FTS_LEX_TOK_IDENT) return 0;
    return fts_lex_token_text_eq(sql, &tok, "AND") ||
           fts_lex_token_text_eq(sql, &tok, "GROUP") ||
           fts_lex_token_text_eq(sql, &tok, "HAVING") ||
           fts_lex_token_text_eq(sql, &tok, "WINDOW") ||
           fts_lex_token_text_eq(sql, &tok, "ORDER") ||
           fts_lex_token_text_eq(sql, &tok, "LIMIT") ||
           fts_lex_token_text_eq(sql, &tok, "UNION") ||
           fts_lex_token_text_eq(sql, &tok, "INTERSECT") ||
           fts_lex_token_text_eq(sql, &tok, "EXCEPT");
}

static emby_match_result emby_match_person_list(
    sqlite3 *db,
    const char *zSql,
    size_t bounded_len,
    size_t scan_len,
    emby_rewrite_candidate *candidate
) {
    static const emby_exists_arm_id arms[] = {
        EMBY_EXISTS_ARM_PERSON_LIST_ANCESTORS, EMBY_EXISTS_ARM_PERSON_LIST_LINKS
    };
    emby_span pre;
    emby_span links;
    emby_span mid1;
    emby_span mid2;
    emby_span two;
    emby_span end;
    emby_span outer;
    emby_span arm;
    emby_span l1;
    emby_span t1;
    emby_span t2;
    emby_span p1;
    emby_span p2;
    emby_span p3;
    emby_slots slots;
    size_t i;
    int capture_boundary;

    /* Only a statement that filters on a person is a person-list candidate;
     * every other statement leaves no record. */
    capture_boundary = emby_token_present(zSql, scan_len, "ItemPeopleFilters");
    if (!capture_boundary) return EMBY_MATCH_MISS;
    memset(&slots, 0, sizeof(slots));
    if (!find_unique_token_after(zSql, scan_len, 0, EMBY_ANCHOR_PRE_L1, &pre) ||
        !find_unique_token_after(zSql, scan_len, pre.end, EMBY_PL_LINKS_CTE, &links)) {
        return emby_capture_miss(
            db, capture_boundary, OBS_MISS_CAPTURE,
            OBS_MODE_EMBY_PERSON_LIST, "links_cte", zSql, scan_len
        );
    }
    l1.start = pre.end;
    l1.end = links.start;
    emby_span_rtrim(zSql, &l1);
    if (!validate_numeric_slot(zSql, &l1) ||
        count_tokens_after(zSql, scan_len, links.end, EMBY_PL_LINKS_MID, &mid1) != 2 ||
        !find_unique_token_after(zSql, scan_len, mid1.end, EMBY_PL_LINKS_MID, &mid2) ||
        !find_unique_token_after(zSql, scan_len, mid1.end, EMBY_PL_LINKS_TWO, &two) ||
        !find_unique_token_after(zSql, scan_len, mid2.end, EMBY_PL_LINKS_END, &end) ||
        !(mid1.end < two.start && two.end < mid2.start && mid2.end < end.start)) {
        return emby_capture_miss(
            db, capture_boundary, OBS_MISS_CAPTURE,
            OBS_MODE_EMBY_PERSON_LIST, "links_shape", zSql, scan_len
        );
    }
    t1.start = links.end;
    t1.end = mid1.start;
    t2.start = two.end;
    t2.end = mid2.start;
    p1.start = mid1.end;
    p1.end = two.start;
    p2.start = mid2.end;
    p2.end = end.start;
    emby_span_rtrim(zSql, &t1);
    emby_span_rtrim(zSql, &t2);
    emby_span_rtrim(zSql, &p1);
    emby_span_rtrim(zSql, &p2);
    if (!validate_numeric_slot(zSql, &t1) || !validate_numeric_slot(zSql, &t2) ||
        !emby_spans_byte_equal(zSql, &t1, &t2) ||
        !emby_validate_integer_slot(zSql, &p1) ||
        !emby_validate_integer_slot(zSql, &p2) ||
        !emby_spans_byte_equal(zSql, &p1, &p2)) {
        return emby_capture_miss(
            db, capture_boundary, OBS_MISS_CAPTURE,
            OBS_MODE_EMBY_PERSON_LIST, "links_slot", zSql, scan_len
        );
    }
    if (!find_unique_token_after(zSql, scan_len, end.end, EMBY_PL_OUTER, &outer)) {
        return emby_capture_miss(
            db, capture_boundary, OBS_MISS_CAPTURE,
            OBS_MODE_EMBY_PERSON_LIST, "outer_join", zSql, scan_len
        );
    }
    p3.start = outer.end;
    for (i = p3.start; i < scan_len && zSql[i] >= '0' && zSql[i] <= '9'; i++) {}
    p3.end = i;
    if (!emby_validate_integer_slot(zSql, &p3) ||
        !emby_spans_byte_equal(zSql, &p1, &p3)) {
        return emby_capture_miss(
            db, capture_boundary, OBS_MISS_CAPTURE,
            OBS_MODE_EMBY_PERSON_LIST, "outer_person", zSql, scan_len
        );
    }
    if (count_tokens_after(zSql, scan_len, 0, EMBY_MEMBER_FAVORITES, &arm) != 1 ||
        !emby_arm_is_where_conjunct(zSql, scan_len, end.end, &arm)) {
        return emby_capture_miss(
            db, capture_boundary, OBS_MISS_CAPTURE,
            OBS_MODE_EMBY_PERSON_LIST, "membership", zSql, scan_len
        );
    }
    return emby_build_splice_candidate(
        db, zSql, bounded_len, scan_len, arm, &slots,
        arms, sizeof(arms) / sizeof(arms[0]), 1, OBS_MODE_EMBY_PERSON_LIST, candidate
    );
}

static emby_match_result emby_try_fanout_matchers(
    sqlite3 *db,
    const char *zSql,
    size_t bounded_len,
    size_t scan_len,
    emby_rewrite_candidate *candidate
) {
    emby_match_result mr;

    mr = emby_match_resume(db, zSql, bounded_len, scan_len, candidate);
    if (mr != EMBY_MATCH_MISS) return mr;
    mr = emby_match_favorites(db, zSql, bounded_len, scan_len, candidate);
    if (mr != EMBY_MATCH_MISS) return mr;
    mr = emby_match_browse(db, zSql, bounded_len, scan_len, candidate);
    if (mr != EMBY_MATCH_MISS) return mr;
    mr = emby_match_people(db, zSql, bounded_len, scan_len, candidate);
    if (mr != EMBY_MATCH_MISS) return mr;
    mr = emby_match_links_search(db, zSql, bounded_len, scan_len, candidate);
    if (mr != EMBY_MATCH_MISS) return mr;
    mr = emby_match_resume_simple(db, zSql, bounded_len, scan_len, candidate);
    if (mr != EMBY_MATCH_MISS) return mr;
    return emby_match_similar(db, zSql, bounded_len, scan_len, candidate);
}

static int ensure_scalar_ready(sqlite3 *db);

typedef struct emby_wrap_result {
    char *sql;
    size_t scan_out_len;
    size_t rewrite_len;
    const char *mapped_tail;
} emby_wrap_result;

/* All-words wrap. The base is the family candidate when one was built, else
 * the original text. When the base holds exactly one bare
 * `fts_search9 match <param>` site, the combined text wraps that parameter in
 * the scalar and is prepared into *ppStmt; the wrap is kept only if the
 * combined statement is read-only. Returns 1 when kept. On every other result
 * *ppStmt is NULL, `wrap` owns nothing, and the caller continues with the
 * family candidate alone, then the original. */
static int emby_try_wrap_prepare(
    fts_rewrite_prepare_kind kind,
    sqlite3 *db,
    const char *zSql,
    int nByte,
    unsigned int prepFlags,
    sqlite3_stmt **ppStmt,
    size_t bounded_len,
    size_t scan_len,
    const emby_rewrite_candidate *family,
    emby_wrap_result *wrap
) {
    const char *base = family ? family->sql : zSql;
    size_t base_bounded = family ? family->rewrite_len : bounded_len;
    size_t base_scan = family ? family->scan_out_len : scan_len;
    const char *rewritten_tail = NULL;
    emby_span rhs;
    char *repl;
    size_t repl_len;
    int rewrite_nbyte;
    int rc;

    memset(wrap, 0, sizeof(*wrap));
    if (!emby_sql_has_word_nocase(base, base_scan, "fts_search9")) return 0;
    if (!validate_single_statement_and_match(base, base_scan, &rhs)) return 0;
    if (!ensure_scalar_ready(db)) {
        obs_log_rewrite_skipped(db, "scalar_unavailable", OBS_MODE_EMBY_FTS_ALL_WORDS);
        return 0;
    }

    repl_len = EMBY_SCALAR_OPEN_LEN + (rhs.end - rhs.start) + EMBY_SCALAR_CLOSE_LEN;
    repl = (char *)malloc(repl_len + 1);
    if (!repl) {
        obs_log_rewrite_skipped(db, "build_failed", OBS_MODE_EMBY_FTS_ALL_WORDS);
        return 0;
    }
    memcpy(repl, EMBY_SCALAR_OPEN, EMBY_SCALAR_OPEN_LEN);
    memcpy(repl + EMBY_SCALAR_OPEN_LEN, base + rhs.start, rhs.end - rhs.start);
    repl[repl_len - 1] = ')';
    repl[repl_len] = 0;
    wrap->sql = emby_splice_span(
        db, base, base_bounded, base_scan, rhs, repl, repl_len,
        &wrap->scan_out_len, &wrap->rewrite_len
    );
    free(repl);
    if (!wrap->sql) {
        obs_log_rewrite_skipped(db, "build_failed", OBS_MODE_EMBY_FTS_ALL_WORDS);
        return 0;
    }

    rewrite_nbyte = nByte < 0 ? -1 : (int)wrap->rewrite_len;
    if (ppStmt) *ppStmt = NULL;
    rc = call_downstream_prepare(
        kind, db, wrap->sql, rewrite_nbyte, prepFlags, ppStmt, &rewritten_tail
    );
    if (rc != SQLITE_OK || !ppStmt || !*ppStmt) {
        obs_log_rewrite_skipped(
            db, "rewritten_prepare_failed", OBS_MODE_EMBY_FTS_ALL_WORDS
        );
        goto fail;
    }
    if (!emby_map_end_tail(zSql, wrap->sql, rewritten_tail, scan_len,
                           wrap->scan_out_len, &wrap->mapped_tail)) {
        obs_log_rewrite_skipped(db, "tail_mismatch", OBS_MODE_EMBY_FTS_ALL_WORDS);
        goto fail;
    }
    /* The wrap never changes what a write statement does: keep it only for a
     * read-only statement. */
    if (!sqlite3_stmt_readonly(*ppStmt)) {
        obs_log_rewrite_skipped(db, "not_readonly", OBS_MODE_EMBY_FTS_ALL_WORDS);
        goto fail;
    }
    return 1;

fail:
    if (ppStmt && *ppStmt) {
        sqlite3_finalize(*ppStmt);
        *ppStmt = NULL;
    }
    free(wrap->sql);
    memset(wrap, 0, sizeof(*wrap));
    return 0;
}

static int emby_slow_rewrite_prepare(
    fts_rewrite_prepare_kind kind,
    sqlite3 *db,
    const char *zSql,
    int nByte,
    unsigned int prepFlags,
    sqlite3_stmt **ppStmt,
    const char **pzTail,
    size_t bounded_len,
    size_t scan_len,
    int fts_on,
    int fanout_on,
    int dashboard_on,
    int person_list_on
) {
    emby_rewrite_candidate candidate;
    emby_match_result mr = EMBY_MATCH_MISS;
    emby_wrap_result wrap;
    /* Named once here, outside both commit-point branches, so the gate's
     * token total and commit-point checks stay independent of each other. */
    const obs_rewrite_mode wrap_mode = OBS_MODE_EMBY_FTS_ALL_WORDS;
    int have_wrap = 0;
    int rewrite_nbyte;
    const char *rewritten_tail = NULL;
    const char *mapped_tail = NULL;
    emby_candidate_acceptance acceptance;
    int rc = SQLITE_OK;

    memset(&candidate, 0, sizeof(candidate));
    memset(&wrap, 0, sizeof(wrap));
    if ((fanout_on || dashboard_on || person_list_on) &&
        emby_sql_has_bytes(zSql, scan_len, "WithAncestors") &&
        emby_validate_single_statement(zSql, scan_len)) {
        if (fanout_on) {
            mr = emby_try_fanout_matchers(db, zSql, bounded_len, scan_len, &candidate);
        }
        if (mr == EMBY_MATCH_MISS && person_list_on) {
            mr = emby_match_person_list(db, zSql, bounded_len, scan_len, &candidate);
        }
        if (mr == EMBY_MATCH_MISS && dashboard_on) {
            mr = emby_match_episodes_latest(db, zSql, scan_len, &candidate);
            if (mr == EMBY_MATCH_MISS) {
                mr = emby_match_movies_latest(db, zSql, scan_len, &candidate);
            }
            if (mr == EMBY_MATCH_MISS) {
                mr = emby_match_mixed_latest(db, zSql, scan_len, &candidate);
            }
        }
        if (mr == EMBY_MATCH_BUILD_FAILED) {
            obs_log_rewrite_skipped(db, "build_failed", candidate.mode);
            free(candidate.sql);
            memset(&candidate, 0, sizeof(candidate));
            mr = EMBY_MATCH_MISS;
        }
    }

    /* The all-words wrap composes with the family candidate, or stands alone. */
    if (fts_on) {
        have_wrap = emby_try_wrap_prepare(
            kind, db, zSql, nByte, prepFlags, ppStmt, bounded_len, scan_len,
            mr == EMBY_MATCH_BUILT ? &candidate : NULL, &wrap
        );
    }
    if (mr != EMBY_MATCH_BUILT && !have_wrap) {
        return call_downstream_prepare(kind, db, zSql, nByte, prepFlags, ppStmt, pzTail);
    }

    if (have_wrap) {
        mapped_tail = wrap.mapped_tail;
    } else {
        rewrite_nbyte = nByte < 0 ? -1 : (int)candidate.rewrite_len;
        if (ppStmt) *ppStmt = NULL;
        rc = call_downstream_prepare(
            kind, db, candidate.sql, rewrite_nbyte, prepFlags, ppStmt, &rewritten_tail
        );
        if (rc != SQLITE_OK) {
            obs_log_rewrite_skipped(db, "rewritten_prepare_failed", candidate.mode);
            free(candidate.sql);
            return emby_retry_original_after_rewrite_failure(
                kind, db, zSql, nByte, prepFlags, ppStmt, pzTail
            );
        }
        if (!emby_map_end_tail(zSql, candidate.sql, rewritten_tail, scan_len,
                               candidate.scan_out_len, &mapped_tail)) {
            obs_log_rewrite_skipped(db, "tail_mismatch", candidate.mode);
            free(candidate.sql);
            return emby_retry_original_after_rewrite_failure(
                kind, db, zSql, nByte, prepFlags, ppStmt, pzTail
            );
        }
        if (candidate.require_latest_acceptance) {
            acceptance = emby_accept_latest_candidate(*ppStmt, &candidate);
            if (acceptance != EMBY_CANDIDATE_ACCEPTED) {
                obs_log_rewrite_skipped(
                    db, emby_candidate_acceptance_reason(acceptance), candidate.mode
                );
                free(candidate.sql);
                return emby_retry_original_after_rewrite_failure(
                    kind, db, zSql, nByte, prepFlags, ppStmt, pzTail
                );
            }
        }
    }
    if (obs_rewrite_shadow_enabled()) {
        if (mr == EMBY_MATCH_BUILT) {
            obs_log_rewrite_shadowed(
                candidate.mode, db, zSql, scan_len,
                candidate.sql, candidate.scan_out_len
            );
        }
        if (have_wrap) {
            obs_log_rewrite_shadowed(
                wrap_mode, db, zSql, scan_len,
                wrap.sql, wrap.scan_out_len
            );
        }
        free(wrap.sql);
        free(candidate.sql);
        return emby_retry_original_after_rewrite_failure(
            kind, db, zSql, nByte, prepFlags, ppStmt, pzTail
        );
    }
    if (mr == EMBY_MATCH_BUILT) {
        emby_log_rewrite_applied(
            db, zSql, scan_len, candidate.sql,
            candidate.scan_out_len, candidate.mode
        );
    }
    if (have_wrap) {
        emby_log_rewrite_applied(
            db, zSql, scan_len, wrap.sql,
            wrap.scan_out_len, wrap_mode
        );
    }
    if (pzTail) *pzTail = mapped_tail;
    free(wrap.sql);
    free(candidate.sql);
    return rc;
}

static int probe_existing_function(sqlite3 *db, int *exists) {
    static const char probe_sql[] =
        "SELECT 1 FROM pragma_function_list WHERE name='dshadow_emby_fts_rewrite' COLLATE NOCASE LIMIT 1";
    sqlite3_stmt *probe_stmt = NULL;
    const char *probe_tail = NULL;
    int rc;
    int step_rc;
    int final_rc;

    *exists = 0;
    rc = sqlite3_prepare_v2_real(db, probe_sql, -1, &probe_stmt, &probe_tail);
    if (rc != SQLITE_OK) {
        if (probe_stmt) sqlite3_finalize(probe_stmt);
        return 0;
    }
    if (!probe_tail || probe_tail != probe_sql + strlen(probe_sql)) {
        sqlite3_finalize(probe_stmt);
        return 0;
    }
    step_rc = sqlite3_step(probe_stmt);
    if (step_rc == SQLITE_ROW) {
        *exists = 1;
    } else if (step_rc != SQLITE_DONE) {
        sqlite3_finalize(probe_stmt);
        return 0;
    }
    final_rc = sqlite3_finalize(probe_stmt);
    if (final_rc != SQLITE_OK) return 0;
    return 1;
}

static void *scalar_connection_state(sqlite3 *db) {
    return sqlite3_get_clientdata(db, EMBY_CLIENTDATA_KEY);
}

static int set_scalar_connection_state(sqlite3 *db, void *state) {
    return sqlite3_set_clientdata(db, EMBY_CLIENTDATA_KEY, state, NULL);
}

static int emby_utf8_valid(const unsigned char *z, int n) {
    int i = 0;

    while (i < n) {
        unsigned char c = z[i];
        int extra;
        int k;
        unsigned char lo = 0x80;
        unsigned char hi = 0xBF;

        if (c < 0x80) {
            i++;
            continue;
        }
        if (c >= 0xC2 && c <= 0xDF) {
            extra = 1;
        } else if (c >= 0xE0 && c <= 0xEF) {
            extra = 2;
            if (c == 0xE0) lo = 0xA0;
            if (c == 0xED) hi = 0x9F;
        } else if (c >= 0xF0 && c <= 0xF4) {
            extra = 3;
            if (c == 0xF0) lo = 0x90;
            if (c == 0xF4) hi = 0x8F;
        } else {
            return 0;
        }
        if (i + extra >= n) return 0;
        if (z[i + 1] < lo || z[i + 1] > hi) return 0;
        for (k = 2; k <= extra; k++) {
            if (z[i + k] < 0x80 || z[i + k] > 0xBF) return 0;
        }
        i += extra + 1;
    }
    return 1;
}

/* One atom is ("word"*): the word holds no space, parenthesis, star, or
 * quote, and its bytes at 0x80 and above form valid UTF-8. */
static int parse_scalar_atom(const unsigned char *z, int n, int start, int *end) {
    int p = start;
    int word_start;
    if (p + 5 > n) return 0;
    if (z[p++] != '(') return 0;
    if (z[p++] != '"') return 0;
    if (p >= n || z[p] == '"') return 0;
    word_start = p;
    while (p < n && z[p] != '"') {
        if (fts_lex_is_space(z[p]) || z[p] == '(' || z[p] == ')' || z[p] == '*') {
            return 0;
        }
        p++;
    }
    if (!emby_utf8_valid(z + word_start, p - word_start)) return 0;
    if (p >= n || z[p++] != '"') return 0;
    if (p >= n || z[p++] != '*') return 0;
    if (p >= n || z[p++] != ')') return 0;
    *end = p;
    return 1;
}

/* One FTS5 unicode61 tokenizer per connection, created with Emby's arguments,
 * answers how many tokens an atom yields. The holder lives in its own
 * clientdata key; its destructor deletes the tokenizer and frees the holder
 * when the connection closes. A creation failure that cannot change (no FTS5
 * API, an old API version, no usable tokenizer) is cached in the holder, so it
 * is not retried per call. */
typedef struct emby_tokenizer_holder {
    fts5_tokenizer_v2 *api;
    Fts5Tokenizer *tok;
    int failed;
} emby_tokenizer_holder;

static void emby_tokenizer_holder_free(void *p) {
    emby_tokenizer_holder *holder = (emby_tokenizer_holder *)p;

    if (!holder) return;
    if (holder->tok && holder->api && holder->api->xDelete) {
        holder->api->xDelete(holder->tok);
    }
    free(holder);
}

static int emby_test_tokenizer_fault(void) {
#ifdef EMBY_FTS_REWRITE_TEST_API
    return atomic_load_explicit(&g_emby_test_tokenizer_fault, memory_order_acquire);
#else
    return 0;
#endif
}

/* A call that ran out of memory or was cancelled may succeed on the next call;
 * every other failure repeats, so the connection remembers it. */
typedef enum {
    EMBY_TOKENIZER_READY = 0,
    EMBY_TOKENIZER_PERMANENT,
    EMBY_TOKENIZER_TRANSIENT
} emby_tokenizer_status;

static emby_tokenizer_status emby_tokenizer_fail(int rc) {
    int primary = rc & 0xff;

    return primary == SQLITE_NOMEM || primary == SQLITE_INTERRUPT
               ? EMBY_TOKENIZER_TRANSIENT
               : EMBY_TOKENIZER_PERMANENT;
}

/* The fts5_api pointer comes from SELECT fts5(?1) with a pointer bind; the
 * tokenizer v2 interface needs fts5_api iVersion 3 or later. Test fault 1 is a
 * permanent failure, fault 3 a transient one. */
static emby_tokenizer_status emby_tokenizer_create(sqlite3 *db, emby_tokenizer_holder *holder) {
    static const char api_sql[] = "SELECT fts5(?1)";
    const char *args[] = {"remove_diacritics", "2"};
    fts5_api *api = NULL;
    sqlite3_stmt *stmt = NULL;
    const char *tail = NULL;
    fts5_tokenizer_v2 *tokenizer = NULL;
    void *user_data = NULL;
    Fts5Tokenizer *tok = NULL;
    int rc;

    if (emby_test_tokenizer_fault() == 1) return EMBY_TOKENIZER_PERMANENT;
    if (emby_test_tokenizer_fault() == 3) return EMBY_TOKENIZER_TRANSIENT;
    rc = sqlite3_prepare_v2_real(db, api_sql, -1, &stmt, &tail);
    if (rc != SQLITE_OK || !stmt) {
        if (stmt) sqlite3_finalize(stmt);
        return emby_tokenizer_fail(rc);
    }
    rc = sqlite3_bind_pointer(stmt, 1, (void *)&api, "fts5_api_ptr", NULL);
    if (rc == SQLITE_OK) rc = sqlite3_step(stmt);
    if (rc != SQLITE_ROW && rc != SQLITE_DONE) {
        sqlite3_finalize(stmt);
        return emby_tokenizer_fail(rc);
    }
    rc = sqlite3_finalize(stmt);
    if (rc != SQLITE_OK) return emby_tokenizer_fail(rc);
    if (!api || api->iVersion < 3 || !api->xFindTokenizer_v2) return EMBY_TOKENIZER_PERMANENT;
    rc = api->xFindTokenizer_v2(api, "unicode61", &user_data, &tokenizer);
    if (rc != SQLITE_OK || !tokenizer || !tokenizer->xCreate ||
        !tokenizer->xDelete || !tokenizer->xTokenize) {
        return emby_tokenizer_fail(rc);
    }
    rc = tokenizer->xCreate(user_data, args, 2, &tok);
    if (rc != SQLITE_OK || !tok) return emby_tokenizer_fail(rc);
    holder->api = tokenizer;
    holder->tok = tok;
    return EMBY_TOKENIZER_READY;
}

/* The connection's tokenizer, or NULL when this call cannot have one. A
 * permanent failure is kept in the holder; a transient one leaves no holder, so
 * the next call tries again. */
static emby_tokenizer_holder *emby_tokenizer_get(sqlite3 *db) {
    emby_tokenizer_holder *holder =
        (emby_tokenizer_holder *)sqlite3_get_clientdata(db, EMBY_TOKENIZER_CLIENTDATA_KEY);
    emby_tokenizer_status status;

    if (holder) return holder;
    holder = (emby_tokenizer_holder *)calloc(1, sizeof(*holder));
    if (!holder) return NULL;
    status = emby_tokenizer_create(db, holder);
    if (status == EMBY_TOKENIZER_TRANSIENT) {
        free(holder);
        return NULL;
    }
    holder->failed = status != EMBY_TOKENIZER_READY;
    /* On failure to register, SQLite calls the destructor itself. */
    if (sqlite3_set_clientdata(
            db, EMBY_TOKENIZER_CLIENTDATA_KEY, holder, emby_tokenizer_holder_free
        ) != SQLITE_OK) {
        return NULL;
    }
    return holder;
}

static int emby_count_token_cb(
    void *ctx,
    int tflags,
    const char *token,
    int ntoken,
    int istart,
    int iend
) {
    (void)tflags;
    (void)token;
    (void)ntoken;
    (void)istart;
    (void)iend;
    (*(int *)ctx)++;
    return SQLITE_OK;
}

/* Tokens the unicode61 tokenizer yields for one atom's word, tokenized the way
 * FTS5 tokenizes a prefix query term. Returns 0 on success. */
static int emby_tokenizer_count(
    emby_tokenizer_holder *holder,
    const unsigned char *word,
    int n,
    int *tokens
) {
    int rc;

    *tokens = 0;
    if (emby_test_tokenizer_fault() == 2) return SQLITE_ERROR;
    rc = holder->api->xTokenize(
        holder->tok, tokens, FTS5_TOKENIZE_QUERY | FTS5_TOKENIZE_PREFIX,
        (const char *)word, n, NULL, 0, emby_count_token_cb
    );
    return rc;
}

/* Emby's `("w1"*) OR ("w2"*)` becomes `("w1"*) AND ("w2"*)`. An atom with no
 * tokens (an emoji, punctuation) is dropped, since it matches nothing; fewer
 * than two remaining atoms, invalid UTF-8, or a tokenizer failure keep the
 * input as sent. A tokenize error affects only the call that met it. */
static char *rewrite_scalar_or_to_and(sqlite3 *db, const unsigned char *z, int n, int *out_n) {
    int p = 0;
    int atom_end = 0;
    int count = 0;
    int kept = 0;
    int kept_bytes = 0;
    int i;
    unsigned char *keep;
    emby_tokenizer_holder *holder;
    char *out;
    char *w;

    if (n <= 0 || n > (int)EMBY_SCALAR_INPUT_CAP) return NULL;
    if (!parse_scalar_atom(z, n, p, &atom_end)) return NULL;
    count = 1;
    p = atom_end;
    while (p < n) {
        if (p + 4 > n || memcmp(z + p, " OR ", 4) != 0) return NULL;
        p += 4;
        if (!parse_scalar_atom(z, n, p, &atom_end)) return NULL;
        count++;
        p = atom_end;
    }
    if (count < 2) return NULL;

    holder = emby_tokenizer_get(db);
    if (!holder || holder->failed) return NULL;
    keep = (unsigned char *)malloc((size_t)count);
    if (!keep) return NULL;
    p = 0;
    for (i = 0; i < count; i++) {
        int tokens = 0;

        parse_scalar_atom(z, n, p, &atom_end);
        /* The word sits between the opening ("  and the closing "*) . */
        if (emby_tokenizer_count(holder, z + p + 2, atom_end - p - 5, &tokens) != SQLITE_OK) {
            /* This call passes through; the next one tokenizes again. */
            free(keep);
            return NULL;
        }
        keep[i] = tokens > 0;
        if (keep[i]) {
            kept++;
            kept_bytes += atom_end - p;
        }
        p = atom_end;
        if (p < n) p += 4;
    }
    if (kept < 2) {
        free(keep);
        return NULL;
    }

    *out_n = kept_bytes + 5 * (kept - 1);
    out = (char *)malloc((size_t)*out_n + 1);
    if (!out) {
        free(keep);
        return NULL;
    }
    w = out;
    p = 0;
    kept_bytes = 0;
    for (i = 0; i < count; i++) {
        parse_scalar_atom(z, n, p, &atom_end);
        if (keep[i]) {
            if (kept_bytes++ > 0) {
                memcpy(w, " AND ", 5);
                w += 5;
            }
            memcpy(w, z + p, (size_t)(atom_end - p));
            w += atom_end - p;
        }
        p = atom_end;
        if (p < n) p += 4;
    }
    out[*out_n] = 0;
    free(keep);
    return out;
}

static void emby_fts_scalar(sqlite3_context *ctx, int argc, sqlite3_value **argv) {
    void *owner = sqlite3_user_data(ctx);
    int value_type;
    const unsigned char *text;
    int n;
    int out_n = 0;
    char *rewritten;

    if (argc != 1) {
        sqlite3_result_null(ctx);
        return;
    }
#ifdef EMBY_FTS_REWRITE_TEST_API
    atomic_fetch_add_explicit(&g_emby_scalar_calls, 1, memory_order_acq_rel);
#endif
    value_type = sqlite3_value_type(argv[0]);
    if (value_type == SQLITE_NULL) {
        sqlite3_result_null(ctx);
        return;
    }
    if (value_type != SQLITE_TEXT) {
        sqlite3_result_value(ctx, argv[0]);
        return;
    }
    text = sqlite3_value_text(argv[0]);
    n = sqlite3_value_bytes(argv[0]);
    if (!text) {
        sqlite3_result_value(ctx, argv[0]);
        return;
    }
    if (n == (int)strlen(EMBY_OWNER_PROBE) &&
        memcmp(text, EMBY_OWNER_PROBE, (size_t)n) == 0 &&
        owner == &g_emby_scalar_owner_sentinel) {
        g_emby_owner_canary_seen = 1;
        sqlite3_result_value(ctx, argv[0]);
        return;
    }
    rewritten = rewrite_scalar_or_to_and(sqlite3_context_db_handle(ctx), text, n, &out_n);
    if (!rewritten) {
        sqlite3_result_value(ctx, argv[0]);
        return;
    }
    sqlite3_result_text(ctx, rewritten, out_n, free);
}

static int ownership_canary_ok(sqlite3 *db) {
    static const char canary_sql[] =
        "SELECT dshadow_emby_fts_rewrite('__dshadow_emby_owner_probe__')";
    sqlite3_stmt *stmt = NULL;
    const char *tail = NULL;
    int rc;
    int step_rc;
    int ok = 0;

    g_emby_owner_canary_seen = 0;
    rc = sqlite3_prepare_v2_real(db, canary_sql, -1, &stmt, &tail);
    if (rc != SQLITE_OK) {
        if (stmt) sqlite3_finalize(stmt);
        g_emby_owner_canary_seen = 0;
        return 0;
    }
    if (!tail || tail != canary_sql + strlen(canary_sql)) {
        sqlite3_finalize(stmt);
        g_emby_owner_canary_seen = 0;
        return 0;
    }
    step_rc = sqlite3_step(stmt);
    if (step_rc == SQLITE_ROW) {
        ok = g_emby_owner_canary_seen;
    }
    rc = sqlite3_finalize(stmt);
    if (rc != SQLITE_OK) ok = 0;
    g_emby_owner_canary_seen = 0;
    return ok;
}

static int ensure_scalar_ready(sqlite3 *db) {
    void *state = scalar_connection_state(db);
    int exists = 0;
    int rc;

    if (state == &g_emby_scalar_bypass_sentinel) return 0;
    /* Per-prepare ready-sentinel re-verification trades cost for collision safety; do not remove it as dead work. */
    if (state == &g_emby_scalar_ready_sentinel) return ownership_canary_ok(db);
    if (state) return 0;

    /* The get/probe-create/set path is idempotent for one-thread-per-connection use; benign double-register races fail open. */
    if (!probe_existing_function(db, &exists)) return 0;
    if (exists) {
        (void)set_scalar_connection_state(db, &g_emby_scalar_bypass_sentinel);
        return 0;
    }

    rc = sqlite3_create_function_v2(
        db,
        EMBY_SCALAR_NAME,
        1,
        SQLITE_UTF8 | SQLITE_DETERMINISTIC | SQLITE_DIRECTONLY,
        &g_emby_scalar_owner_sentinel,
        emby_fts_scalar,
        NULL,
        NULL,
        NULL
    );
    if (rc != SQLITE_OK) return 0;
    /* OOM-only safe fail-open: next candidate prepare converges this connection to permanent bypass. */
    if (set_scalar_connection_state(db, &g_emby_scalar_ready_sentinel) != SQLITE_OK) return 0;
    return ownership_canary_ok(db);
}

__attribute__((visibility("hidden"))) int emby_fts_rewrite_prepare(
    sqlite3 *db,
    const char *zSql,
    int nByte,
    unsigned int prepFlags,
    sqlite3_stmt **ppStmt,
    const char **pzTail,
    fts_rewrite_prepare_kind kind
) {
    size_t bounded_len = 0;
    size_t scan_len = 0;
    size_t scan_out_len = 0;
    size_t rewrite_len = 0;
    int rewrite_nbyte = -1;
    emby_span rhs_span;
    emby_slots slots;
    const char *raw_fn;
    const char *rewritten_tail = NULL;
    const char *mapped_tail = NULL;
    char *rewritten = NULL;
    int fts_on;
    int fanout_on;
    int dashboard_on;
    int person_list_on;
    int rc;

    fts_on = emby_rewrite_enabled();
    fanout_on = emby_fanout_enabled();
    dashboard_on = emby_dashboard_enabled();
    person_list_on = emby_person_list_enabled();

    if ((!fts_on && !fanout_on && !dashboard_on && !person_list_on) ||
        !db || !zSql || !ppStmt || nByte == 0) {
        return call_downstream_prepare(kind, db, zSql, nByte, prepFlags, ppStmt, pzTail);
    }

    raw_fn = sqlite3_db_filename(db, "main");
    if (!fts_rewrite_db_basename_matches(raw_fn, EMBY_DB_BASENAME)) {
        return call_downstream_prepare(kind, db, zSql, nByte, prepFlags, ppStmt, pzTail);
    }
    if (!emby_prepare_input_lengths(zSql, nByte, &bounded_len, &scan_len)) {
        return call_downstream_prepare(kind, db, zSql, nByte, prepFlags, ppStmt, pzTail);
    }
    if (fts_on &&
        validate_single_statement_and_match(zSql, scan_len, &rhs_span) &&
        capture_membership_slots(zSql, scan_len, &slots)) {
        if (!ensure_scalar_ready(db)) {
            obs_log_rewrite_skipped(db, "scalar_unavailable", OBS_MODE_EMBY_FTS);
            return call_downstream_prepare(kind, db, zSql, nByte, prepFlags, ppStmt, pzTail);
        }

        rewritten = emby_build_rewritten_sql(
            db, zSql, bounded_len, scan_len, &rhs_span, &slots, &scan_out_len, &rewrite_len
        );
        if (!rewritten) {
            obs_log_rewrite_skipped(db, "build_failed", OBS_MODE_EMBY_FTS);
            return call_downstream_prepare(kind, db, zSql, nByte, prepFlags, ppStmt, pzTail);
        }

        rewrite_nbyte = nByte < 0 ? -1 : (int)rewrite_len;
        if (ppStmt) *ppStmt = NULL;
        rc = call_downstream_prepare(
            kind, db, rewritten, rewrite_nbyte, prepFlags, ppStmt, &rewritten_tail
        );
        if (rc != SQLITE_OK) {
            obs_log_rewrite_skipped(
                db, "rewritten_prepare_failed", OBS_MODE_EMBY_FTS
            );
            free(rewritten);
            return emby_retry_original_after_rewrite_failure(
                kind, db, zSql, nByte, prepFlags, ppStmt, pzTail
            );
        }
        if (!emby_map_end_tail(zSql, rewritten, rewritten_tail, scan_len, scan_out_len, &mapped_tail)) {
            obs_log_rewrite_skipped(db, "tail_mismatch", OBS_MODE_EMBY_FTS);
            free(rewritten);
            return emby_retry_original_after_rewrite_failure(
                kind, db, zSql, nByte, prepFlags, ppStmt, pzTail
            );
        }

        maybe_log_l1_l2_mismatch(db, zSql, &slots);
        if (obs_rewrite_shadow_enabled()) {
            obs_log_rewrite_shadowed(
                OBS_MODE_EMBY_FTS, db, zSql, scan_len,
                rewritten, scan_out_len
            );
            free(rewritten);
            return emby_retry_original_after_rewrite_failure(
                kind, db, zSql, nByte, prepFlags, ppStmt, pzTail
            );
        }
        emby_log_rewrite_applied(
            db, zSql, scan_len, rewritten, scan_out_len, OBS_MODE_EMBY_FTS
        );
        if (pzTail) *pzTail = mapped_tail;
        free(rewritten);
        return rc;
    }

    return emby_slow_rewrite_prepare(
        kind, db, zSql, nByte, prepFlags, ppStmt, pzTail,
        bounded_len, scan_len, fts_on, fanout_on, dashboard_on, person_list_on
    );
}
