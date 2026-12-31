/*
 * Native C/128-bit DataRules Accelerator for Selecto.Rule.FastEvaluator
 * Included from c_src/nif_entry.c and compiled into selecto_analytics_nif.so.
 */

#include <erl_nif.h>
#include <stddef.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#define RULES_WORK_BUDGET  2000000LL
#define RULES_MAX_BYTES    4096
#define RULES_MAX_TEXT     16384
#define RULES_MAX_ITEMS    1000
#define RULES_MAX_DIGITS   1024
#define RULES_MAX_SMALL_I  9999999999999999LL
#define RULES_MAX_PATH_LEN 16
#define RULES_MAX_DEPTH    32

/* Stage IDs */
#define STAGE_INPUT        0
#define STAGE_ACTION_INPUT 1
#define STAGE_CANDIDATE    2
#define STAGE_TRANSACTION  3
#define STAGE_EVIDENCE     4

/* Normalizer step codes */
#define NORM_TRIM          1
#define NORM_UPPERCASE     2
#define NORM_LOWERCASE     3
#define NORM_NFC           4
#define NORM_LINE_ENDINGS  5
#define NORM_EMPTY_TO_NULL 6

/* Type kinds */
#define TYPE_TEXT       0
#define TYPE_INTEGER    1
#define TYPE_DECIMAL    2
#define TYPE_BOOLEAN    3
#define TYPE_COLLECTION 4
#define TYPE_OBJECT     5

/* Numeric & path comparisons */
#define NCMP_GT  0
#define NCMP_GTE 1
#define NCMP_LT  2
#define NCMP_LTE 3

#define PCMP_EQ  0
#define PCMP_NEQ 1
#define PCMP_GT  2
#define PCMP_GTE 3
#define PCMP_LT  4
#define PCMP_LTE 5

/* Test node opcodes */
#define OP_PRESENCE_REQUIRED 1
#define OP_PRESENCE_NON_NULL 2
#define OP_PRESENCE_ABSENT   3
#define OP_TYPE_IS           4
#define OP_TEXT_NONBLANK     5
#define OP_TEXT_LENGTH       6
#define OP_TEXT_PATTERN      7
#define OP_TEXT_PREFIX       8
#define OP_TEXT_SUFFIX       9
#define OP_TEXT_CONTAINS     10
#define OP_NUM_CMP           11
#define OP_NUM_RANGE         12
#define OP_NUM_INTEGER       13
#define OP_NUM_MULTIPLE_OF   14
#define OP_VALUE_EQ          15
#define OP_VALUE_NEQ         16
#define OP_MEMBERSHIP_IN     17
#define OP_MEMBERSHIP_NOT_IN 18
#define OP_COLL_COUNT        19
#define OP_COLL_SUM          20
#define OP_COLL_UNIQUE_BY    21
#define OP_COMPARE_PATH      22
#define OP_PATH_TEST         23
#define OP_ALL               24
#define OP_ANY               25
#define OP_NOT               26

/* Eval return codes */
#define EV_PASS     0
#define EV_FAIL     1
#define EV_ERROR    2
#define EV_LIMIT    3
#define EV_FALLBACK 4

/* Failure/error code indices */
#define CODE_NONE                     0
#define CODE_REQUIRED                 1
#define CODE_NULL                     2
#define CODE_FORBIDDEN                3
#define CODE_INVALID_TYPE             4
#define CODE_BLANK                    5
#define CODE_INVALID_TEXT_LENGTH      6
#define CODE_PATTERN_MISMATCH         7
#define CODE_TEXT_MISMATCH            8
#define CODE_NUMERIC_BOUND            9
#define CODE_NUMERIC_RANGE            10
#define CODE_NOT_INTEGER              11
#define CODE_NOT_MULTIPLE             12
#define CODE_NOT_INCLUDED             13
#define CODE_EXCLUDED                 14
#define CODE_NOT_EQUAL                15
#define CODE_EQUAL_TO_EXCLUDED        16
#define CODE_INVALID_COLLECTION_COUNT 17
#define CODE_INVALID_COLLECTION_SUM   18
#define CODE_MISSING_SUM_FIELD        19
#define CODE_INVALID_SUM_VALUE        20
#define CODE_MISSING_UNIQUE_FIELD     21
#define CODE_INVALID_COLLECTION_ITEM  22
#define CODE_DUPLICATE_COLLECTION_VAL 23
#define CODE_MISSING_RELATED_VALUE    24
#define CODE_INVALID_RELATED_TYPE     25
#define CODE_RELATED_VALUE_COMPARISON 26
#define CODE_NO_RULE_MATCHED          27
#define CODE_NEGATED_RULE_MATCHED     28
#define CODE_NORMALIZATION_ERROR      29
#define CODE_EVALUATION_LIMIT         30
#define CODE_INVALID_PATTERN          31
#define CODE_COUNT                    32

/* Scalar types */
#define SCALAR_NIL  0
#define SCALAR_BOOL 1
#define SCALAR_INT  2
#define SCALAR_BIN  3

typedef __int128 i128_t;
typedef unsigned __int128 u128_t;

static const i128_t I128_MAX_VAL = (i128_t)((~(u128_t)0) >> 1);
static const i128_t I128_MIN_VAL = -(i128_t)((~(u128_t)0) >> 1) - 1;

static i128_t POW10_128[39];
static int rules_tables_initialized = 0;

static ErlNifResourceType *RULES_GROUP_RES_TYPE = NULL;

/* Atoms used by rules NIF */
static ERL_NIF_TERM R_ATOM_UNSUPPORTED;
static ERL_NIF_TERM R_ATOM_ALL_PASSED;
static ERL_NIF_TERM R_ATOM_ALL_PENDING;
static ERL_NIF_TERM R_ATOM_OUTCOMES;
static ERL_NIF_TERM R_ATOM_SINGLE_NA;
static ERL_NIF_TERM R_ATOM_SINGLE_FAIL;
static ERL_NIF_TERM R_ATOM_NEED_NFC;
static ERL_NIF_TERM R_ATOM_LIMIT_EXCEEDED;
static ERL_NIF_TERM R_ATOM_PASSED;
static ERL_NIF_TERM R_ATOM_FAILED;
static ERL_NIF_TERM R_ATOM_PENDING;
static ERL_NIF_TERM R_ATOM_ERROR;
static ERL_NIF_TERM R_ATOM_NOT_APPLICABLE;
static ERL_NIF_TERM R_ATOM_P;
static ERL_NIF_TERM R_ATOM_NA;
static ERL_NIF_TERM R_ATOM_PEND;
static ERL_NIF_TERM R_ATOM_F;
static ERL_NIF_TERM R_ATOM_E;
static ERL_NIF_TERM R_CODE_ATOMS[CODE_COUNT];

/* AST tag atoms for compile_rules_group */
static ERL_NIF_TERM T_PRESENCE_REQUIRED;
static ERL_NIF_TERM T_PRESENCE_NON_NULL;
static ERL_NIF_TERM T_PRESENCE_ABSENT;
static ERL_NIF_TERM T_TYPE_IS;
static ERL_NIF_TERM T_TEXT_NONBLANK;
static ERL_NIF_TERM T_TEXT_LENGTH;
static ERL_NIF_TERM T_TEXT_PATTERN;
static ERL_NIF_TERM T_TEXT_PREFIX;
static ERL_NIF_TERM T_TEXT_SUFFIX;
static ERL_NIF_TERM T_TEXT_CONTAINS;
static ERL_NIF_TERM T_NUM_CMP;
static ERL_NIF_TERM T_NUM_RANGE;
static ERL_NIF_TERM T_NUM_INTEGER;
static ERL_NIF_TERM T_NUM_MULTIPLE_OF;
static ERL_NIF_TERM T_VALUE_EQ;
static ERL_NIF_TERM T_VALUE_NEQ;
static ERL_NIF_TERM T_MEMBERSHIP_IN;
static ERL_NIF_TERM T_MEMBERSHIP_NOT_IN;
static ERL_NIF_TERM T_COLL_COUNT;
static ERL_NIF_TERM T_COLL_SUM;
static ERL_NIF_TERM T_COLL_UNIQUE_BY;
static ERL_NIF_TERM T_COMPARE_PATH;
static ERL_NIF_TERM T_PATH_TEST;
static ERL_NIF_TERM T_ALL;
static ERL_NIF_TERM T_ANY;
static ERL_NIF_TERM T_NOT;

/* Compiled structures.
 * ERTS enif_alloc/enif_realloc/enif_alloc_resource only guarantee 8-byte
 * alignment on 64-bit Linux, whereas __int128 has 16-byte ABI alignment on
 * x86-64 (causing GCC -O3 to emit aligned movaps instructions that SIGSEGV on
 * 8-byte-aligned ERTS heap blocks). Pack `coef` to 8-byte alignment so every
 * NIF-allocated struct has alignment <= 8. */
typedef struct {
    i128_t coef __attribute__((packed, aligned(8)));
    int64_t cost;
    uint8_t scale;
    uint8_t is_small_int;
} dec128_t;
_Static_assert(_Alignof(dec128_t) <= 8, "dec128_t alignment must be <= 8 for enif_alloc");

typedef struct {
    uint8_t kind;
    int64_t ival;
    uint8_t *bytes;
    size_t len;
} r_scalar_t;

typedef struct {
    ERL_NIF_TERM bin_key;   /* Stored in group->env for read-only map lookup */
    ERL_NIF_TERM atom_key;  /* Global existing atom, or 0 if not yet interned */
    uint8_t *bytes;
    size_t len;
} r_path_seg_t;

typedef struct {
    uint32_t len;
    r_path_seg_t *segs;
} r_path_t;

typedef struct {
    int64_t nodes;
    int64_t decs;
    int64_t pats;
    uint8_t deep;
} r_pf_meta_t;

typedef struct {
    uint8_t op;
    union {
        uint8_t type_kind;
        struct {
            int has_exact, has_min, has_max;
            int64_t exact, min_v, max_v;
        } bounds;
        struct {
            uint8_t *dfa;
            uint8_t *accept;
            uint32_t dfa_states;
            int64_t state_count;
            uint8_t is_search;
        } pattern;
        struct {
            uint8_t *bytes;
            size_t len;
        } text;
        struct {
            uint8_t cmp;
            dec128_t bound;
        } num_cmp;
        struct {
            dec128_t min_b;
            dec128_t max_b;
            uint8_t inc_min;
            uint8_t inc_max;
        } num_range;
        struct {
            dec128_t factor;
        } num_mult;
        struct {
            r_scalar_t expected;
            int64_t cost;
        } scalar_eq;
        struct {
            r_scalar_t *items;
            uint32_t count;
            int64_t cost;
        } membership;
        struct {
            r_path_t path;
            uint8_t has_exact, has_min, has_max;
            dec128_t exact_b, min_b, max_b;
        } coll_sum;
        struct {
            r_path_t *paths;
            uint32_t path_count;
            int64_t cost;
        } unique_by;
        struct {
            r_path_t path;
            uint8_t cmp;
        } cmp_path;
        struct {
            r_path_t path;
            uint32_t nested_idx;
        } path_test;
        struct {
            uint32_t *kids;
            uint32_t count;
        } combo;
        struct {
            uint32_t kid_idx;
        } not_op;
    } u;
} r_node_t;
_Static_assert(_Alignof(r_node_t) <= 8, "r_node_t alignment must be <= 8 for enif_alloc");

typedef struct {
    r_path_t path;
    int32_t path_group_id;
    uint8_t stage_id;
    uint8_t requires_authority;
    int64_t artifact_cost;
    uint32_t step_count;
    uint8_t *steps;
} r_norm_loc_t;

typedef struct {
    r_path_t path;
    uint32_t path_group_id;
    int32_t norm_loc_idx;
    uint8_t stage_id;
    uint8_t required;
    uint8_t requires_authority;
    int64_t test_cost;
    int64_t cond_cost;
    r_pf_meta_t test_pf;
    r_pf_meta_t cond_pf;
    uint32_t test_idx;
    int32_t cond_idx;
} r_binding_t;

typedef struct {
    ErlNifEnv *env;
    uint32_t binding_count;
    uint32_t unique_path_count;
    uint32_t norm_loc_count;
    int64_t sum_artifact_costs;
    uint8_t any_limit_exceeded;
    uint8_t all_require_authority;
    uint8_t uniform_stage_id;
    uint8_t any_norm_overlaps_nested;
    r_binding_t *bindings;
    r_norm_loc_t *norm_locs;
    r_node_t *nodes;
    uint32_t node_count;
    uint32_t node_cap;
} rules_group_t;

/* ---- Cleanup helpers ---- */

static void free_path(r_path_t *p) {
    if (p->segs) {
        for (uint32_t i = 0; i < p->len; i++) {
            if (p->segs[i].bytes) enif_free(p->segs[i].bytes);
        }
        enif_free(p->segs);
        p->segs = NULL;
    }
    p->len = 0;
}

static void free_scalar(r_scalar_t *s) {
    if (s->kind == SCALAR_BIN && s->bytes) {
        enif_free(s->bytes);
        s->bytes = NULL;
    }
}

static void free_node(r_node_t *n) {
    switch (n->op) {
        case OP_TEXT_PATTERN:
            if (n->u.pattern.dfa) enif_free(n->u.pattern.dfa);
            if (n->u.pattern.accept) enif_free(n->u.pattern.accept);
            break;
        case OP_TEXT_PREFIX:
        case OP_TEXT_SUFFIX:
        case OP_TEXT_CONTAINS:
            if (n->u.text.bytes) enif_free(n->u.text.bytes);
            break;
        case OP_VALUE_EQ:
        case OP_VALUE_NEQ:
            free_scalar(&n->u.scalar_eq.expected);
            break;
        case OP_MEMBERSHIP_IN:
        case OP_MEMBERSHIP_NOT_IN:
            if (n->u.membership.items) {
                for (uint32_t i = 0; i < n->u.membership.count; i++) {
                    free_scalar(&n->u.membership.items[i]);
                }
                enif_free(n->u.membership.items);
            }
            break;
        case OP_COLL_SUM:
            free_path(&n->u.coll_sum.path);
            break;
        case OP_COLL_UNIQUE_BY:
            if (n->u.unique_by.paths) {
                for (uint32_t i = 0; i < n->u.unique_by.path_count; i++) {
                    free_path(&n->u.unique_by.paths[i]);
                }
                enif_free(n->u.unique_by.paths);
            }
            break;
        case OP_COMPARE_PATH:
            free_path(&n->u.cmp_path.path);
            break;
        case OP_PATH_TEST:
            free_path(&n->u.path_test.path);
            break;
        case OP_ALL:
        case OP_ANY:
            if (n->u.combo.kids) enif_free(n->u.combo.kids);
            break;
        default:
            break;
    }
}

static void destroy_rules_group_contents(rules_group_t *g) {
    if (g->bindings) {
        for (uint32_t i = 0; i < g->binding_count; i++) {
            free_path(&g->bindings[i].path);
        }
        enif_free(g->bindings);
        g->bindings = NULL;
    }
    if (g->norm_locs) {
        for (uint32_t i = 0; i < g->norm_loc_count; i++) {
            free_path(&g->norm_locs[i].path);
            if (g->norm_locs[i].steps) enif_free(g->norm_locs[i].steps);
        }
        enif_free(g->norm_locs);
        g->norm_locs = NULL;
    }
    if (g->nodes) {
        for (uint32_t i = 0; i < g->node_count; i++) {
            free_node(&g->nodes[i]);
        }
        enif_free(g->nodes);
        g->nodes = NULL;
    }
    if (g->env) {
        enif_free_env(g->env);
        g->env = NULL;
    }
}

static void rules_group_dtor(ErlNifEnv *env, void *obj) {
    (void)env;
    destroy_rules_group_contents((rules_group_t *)obj);
}

static int rules_nif_load(ErlNifEnv *env) {
    if (!rules_tables_initialized) {
        POW10_128[0] = 1;
        for (int i = 1; i <= 38; i++) {
            POW10_128[i] = POW10_128[i - 1] * (i128_t)10;
        }
        rules_tables_initialized = 1;
    }

    RULES_GROUP_RES_TYPE = enif_open_resource_type(
        env, NULL, "selecto_rules_group", rules_group_dtor,
        ERL_NIF_RT_CREATE | ERL_NIF_RT_TAKEOVER, NULL
    );
    if (!RULES_GROUP_RES_TYPE) return -1;

    R_ATOM_UNSUPPORTED    = enif_make_atom(env, "unsupported");
    R_ATOM_ALL_PASSED     = enif_make_atom(env, "all_passed");
    R_ATOM_ALL_PENDING    = enif_make_atom(env, "all_pending");
    R_ATOM_OUTCOMES       = enif_make_atom(env, "outcomes");
    R_ATOM_SINGLE_NA      = enif_make_atom(env, "s_na");
    R_ATOM_SINGLE_FAIL    = enif_make_atom(env, "s_f");
    R_ATOM_NEED_NFC       = enif_make_atom(env, "need_nfc");
    R_ATOM_LIMIT_EXCEEDED = enif_make_atom(env, "limit_exceeded");
    R_ATOM_PASSED         = enif_make_atom(env, "passed");
    R_ATOM_FAILED         = enif_make_atom(env, "failed");
    R_ATOM_PENDING        = enif_make_atom(env, "pending");
    R_ATOM_ERROR          = enif_make_atom(env, "error");
    R_ATOM_NOT_APPLICABLE = enif_make_atom(env, "not_applicable");
    R_ATOM_P              = enif_make_atom(env, "p");
    R_ATOM_NA             = enif_make_atom(env, "na");
    R_ATOM_PEND           = enif_make_atom(env, "pend");
    R_ATOM_F              = enif_make_atom(env, "f");
    R_ATOM_E              = enif_make_atom(env, "e");

    R_CODE_ATOMS[CODE_NONE]                     = ATOM_NIL;
    R_CODE_ATOMS[CODE_REQUIRED]                 = enif_make_atom(env, "required");
    R_CODE_ATOMS[CODE_NULL]                     = enif_make_atom(env, "null");
    R_CODE_ATOMS[CODE_FORBIDDEN]                = enif_make_atom(env, "forbidden");
    R_CODE_ATOMS[CODE_INVALID_TYPE]             = enif_make_atom(env, "invalid_type");
    R_CODE_ATOMS[CODE_BLANK]                    = enif_make_atom(env, "blank");
    R_CODE_ATOMS[CODE_INVALID_TEXT_LENGTH]      = enif_make_atom(env, "invalid_text_length");
    R_CODE_ATOMS[CODE_PATTERN_MISMATCH]         = enif_make_atom(env, "pattern_mismatch");
    R_CODE_ATOMS[CODE_TEXT_MISMATCH]            = enif_make_atom(env, "text_mismatch");
    R_CODE_ATOMS[CODE_NUMERIC_BOUND]            = enif_make_atom(env, "numeric_bound");
    R_CODE_ATOMS[CODE_NUMERIC_RANGE]            = enif_make_atom(env, "numeric_range");
    R_CODE_ATOMS[CODE_NOT_INTEGER]              = enif_make_atom(env, "not_integer");
    R_CODE_ATOMS[CODE_NOT_MULTIPLE]             = enif_make_atom(env, "not_multiple");
    R_CODE_ATOMS[CODE_NOT_INCLUDED]             = enif_make_atom(env, "not_included");
    R_CODE_ATOMS[CODE_EXCLUDED]                 = enif_make_atom(env, "excluded");
    R_CODE_ATOMS[CODE_NOT_EQUAL]                = enif_make_atom(env, "not_equal");
    R_CODE_ATOMS[CODE_EQUAL_TO_EXCLUDED]        = enif_make_atom(env, "equal_to_excluded");
    R_CODE_ATOMS[CODE_INVALID_COLLECTION_COUNT] = enif_make_atom(env, "invalid_collection_count");
    R_CODE_ATOMS[CODE_INVALID_COLLECTION_SUM]   = enif_make_atom(env, "invalid_collection_sum");
    R_CODE_ATOMS[CODE_MISSING_SUM_FIELD]        = enif_make_atom(env, "missing_sum_field");
    R_CODE_ATOMS[CODE_INVALID_SUM_VALUE]        = enif_make_atom(env, "invalid_sum_value");
    R_CODE_ATOMS[CODE_MISSING_UNIQUE_FIELD]     = enif_make_atom(env, "missing_unique_field");
    R_CODE_ATOMS[CODE_INVALID_COLLECTION_ITEM]  = enif_make_atom(env, "invalid_collection_item");
    R_CODE_ATOMS[CODE_DUPLICATE_COLLECTION_VAL] = enif_make_atom(env, "duplicate_collection_value");
    R_CODE_ATOMS[CODE_MISSING_RELATED_VALUE]    = enif_make_atom(env, "missing_related_value");
    R_CODE_ATOMS[CODE_INVALID_RELATED_TYPE]     = enif_make_atom(env, "invalid_related_value_type");
    R_CODE_ATOMS[CODE_RELATED_VALUE_COMPARISON] = enif_make_atom(env, "related_value_comparison");
    R_CODE_ATOMS[CODE_NO_RULE_MATCHED]          = enif_make_atom(env, "no_rule_matched");
    R_CODE_ATOMS[CODE_NEGATED_RULE_MATCHED]     = enif_make_atom(env, "negated_rule_matched");
    R_CODE_ATOMS[CODE_NORMALIZATION_ERROR]      = enif_make_atom(env, "normalization_error");
    R_CODE_ATOMS[CODE_EVALUATION_LIMIT]         = enif_make_atom(env, "evaluation_limit");
    R_CODE_ATOMS[CODE_INVALID_PATTERN]          = enif_make_atom(env, "invalid_pattern");

    T_PRESENCE_REQUIRED = enif_make_atom(env, "presence_required");
    T_PRESENCE_NON_NULL = enif_make_atom(env, "presence_non_null");
    T_PRESENCE_ABSENT   = enif_make_atom(env, "presence_absent");
    T_TYPE_IS           = enif_make_atom(env, "type_is");
    T_TEXT_NONBLANK     = enif_make_atom(env, "text_nonblank");
    T_TEXT_LENGTH       = enif_make_atom(env, "text_length");
    T_TEXT_PATTERN      = enif_make_atom(env, "text_pattern");
    T_TEXT_PREFIX       = enif_make_atom(env, "text_prefix");
    T_TEXT_SUFFIX       = enif_make_atom(env, "text_suffix");
    T_TEXT_CONTAINS     = enif_make_atom(env, "text_contains");
    T_NUM_CMP           = enif_make_atom(env, "num_cmp");
    T_NUM_RANGE         = enif_make_atom(env, "num_range");
    T_NUM_INTEGER       = enif_make_atom(env, "num_integer");
    T_NUM_MULTIPLE_OF   = enif_make_atom(env, "num_multiple_of");
    T_VALUE_EQ          = enif_make_atom(env, "value_eq");
    T_VALUE_NEQ         = enif_make_atom(env, "value_neq");
    T_MEMBERSHIP_IN     = enif_make_atom(env, "membership_in");
    T_MEMBERSHIP_NOT_IN = enif_make_atom(env, "membership_not_in");
    T_COLL_COUNT        = enif_make_atom(env, "coll_count");
    T_COLL_SUM          = enif_make_atom(env, "coll_sum");
    T_COLL_UNIQUE_BY    = enif_make_atom(env, "coll_unique_by");
    T_COMPARE_PATH      = enif_make_atom(env, "compare_path");
    T_PATH_TEST         = enif_make_atom(env, "path_test");
    T_ALL               = enif_make_atom(env, "all");
    T_ANY               = enif_make_atom(env, "any");
    T_NOT               = enif_make_atom(env, "not");

    return 0;
}

/* ---- Fast UTF-8, ASCII, and Integer helpers ---- */

static inline int is_nfc_trivial_fast(const uint8_t *s, size_t len) {
    size_t i = 0;
    while (i + 8 <= len) {
        uint64_t w;
        memcpy(&w, s + i, 8);
        if (w & 0x8080808080808080ULL) break;
        i += 8;
    }
    while (i < len) {
        uint8_t b = s[i];
        if (b < 0x80) {
            i++;
        } else if (b >= 0xC2 && b <= 0xCB && i + 1 < len && (s[i + 1] & 0xC0) == 0x80) {
            i += 2;
        } else {
            return 0;
        }
    }
    return 1;
}

/* Exact UAX #15 Latin-1 canonical composition for ASCII base + combining diacritic
 * (U+0300, U+0301, U+0302, U+0303, U+0308, U+030A, U+0327) when not followed by
 * another combining mark (>= 0xCC). Safe to run in-place (dst == src) because
 * output length is always <= input length. Returns 1 if fully normalized, or 0
 * to fall back to Erlang's full Unicode 16 :unicode.characters_to_nfc_binary/1.
 */
static inline uint8_t compose_latin1_combining(uint8_t base, uint8_t c2) {
    switch (c2) {
        case 0x80: /* U+0300 COMBINING GRAVE ACCENT */
            switch (base) {
                case 'A': return 0x80; case 'E': return 0x88; case 'I': return 0x8C;
                case 'O': return 0x92; case 'U': return 0x99;
                case 'a': return 0xA0; case 'e': return 0xA8; case 'i': return 0xAC;
                case 'o': return 0xB2; case 'u': return 0xB9;
                default: return 0;
            }
        case 0x81: /* U+0301 COMBINING ACUTE ACCENT */
            switch (base) {
                case 'A': return 0x81; case 'E': return 0x89; case 'I': return 0x8D;
                case 'O': return 0x93; case 'U': return 0x9A; case 'Y': return 0x9D;
                case 'a': return 0xA1; case 'e': return 0xA9; case 'i': return 0xAD;
                case 'o': return 0xB3; case 'u': return 0xBA; case 'y': return 0xBD;
                default: return 0;
            }
        case 0x82: /* U+0302 COMBINING CIRCUMFLEX ACCENT */
            switch (base) {
                case 'A': return 0x82; case 'E': return 0x8A; case 'I': return 0x8E;
                case 'O': return 0x94; case 'U': return 0x9B;
                case 'a': return 0xA2; case 'e': return 0xAA; case 'i': return 0xAE;
                case 'o': return 0xB4; case 'u': return 0xBB;
                default: return 0;
            }
        case 0x83: /* U+0303 COMBINING TILDE */
            switch (base) {
                case 'A': return 0x83; case 'N': return 0x91; case 'O': return 0x95;
                case 'a': return 0xA3; case 'n': return 0xB1; case 'o': return 0xB5;
                default: return 0;
            }
        case 0x88: /* U+0308 COMBINING DIAERESIS */
            switch (base) {
                case 'A': return 0x84; case 'E': return 0x8B; case 'I': return 0x8F;
                case 'O': return 0x96; case 'U': return 0x9C;
                case 'a': return 0xA4; case 'e': return 0xAB; case 'i': return 0xAF;
                case 'o': return 0xB6; case 'u': return 0xBC; case 'y': return 0xBF;
                default: return 0;
            }
        case 0x8A: /* U+030A COMBINING RING ABOVE */
            if (base == 'A') return 0x85;
            if (base == 'a') return 0xA5;
            return 0;
        case 0xA7: /* U+0327 COMBINING CEDILLA */
            if (base == 'C') return 0x87;
            if (base == 'c') return 0xA7;
            return 0;
        default:
            return 0;
    }
}

static int try_nfc_latin_fast(const uint8_t *src, size_t len, uint8_t *dst, size_t *out_len) {
    size_t i = 0;
    size_t w = 0;
    while (i < len) {
        uint8_t b = src[i];
        if (b < 0x80) {
            if (i + 2 < len && src[i + 1] == 0xCC) {
                uint8_t c2 = src[i + 2];
                if ((c2 & 0xC0) != 0x80) return 0;
                /* If another byte >= 0xCC immediately follows, defer to full Unicode NFC */
                if (i + 3 < len && src[i + 3] >= 0xCC) return 0;
                uint8_t composed = compose_latin1_combining(b, c2);
                if (composed == 0) return 0;
                dst[w++] = 0xC3;
                dst[w++] = composed;
                i += 3;
            } else {
                dst[w++] = b;
                i++;
            }
        } else if (b >= 0xC2 && b <= 0xCB && i + 1 < len && (src[i + 1] & 0xC0) == 0x80) {
            /* Precomposed starter in U+0080..U+02FF; defer if followed by any combining mark */
            if (i + 2 < len && src[i + 2] >= 0xCC) return 0;
            dst[w++] = b;
            dst[w++] = src[i + 1];
            i += 2;
        } else {
            return 0;
        }
    }
    *out_len = w;
    return 1;
}

static inline int is_valid_utf8_fast(const uint8_t *s, size_t len) {
    if (len < 8) {
        uint8_t acc = 0;
        for (size_t i = 0; i < len; i++) acc |= s[i];
        if (__builtin_expect(acc >= 0x80, 0)) return is_valid_utf8_slow(s, len);
        return 1;
    }
    size_t i = 0;
    while (i + 8 <= len) {
        uint64_t w;
        memcpy(&w, s + i, 8);
        if (__builtin_expect((w & 0x8080808080808080ULL) != 0, 0)) {
            return is_valid_utf8_slow(s + i, len - i);
        }
        i += 8;
    }
    uint8_t tail = 0;
    for (size_t j = i; j < len; j++) tail |= s[j];
    if (__builtin_expect(tail >= 0x80, 0)) return is_valid_utf8_slow(s + i, len - i);
    return 1;
}

static inline int64_t int64_digits(int64_t v) {
    uint64_t u;
    int64_t extra = 0;
    if (v < 0) {
        extra = 1;
        u = (uint64_t)(-(v + 1)) + 1ULL;
    } else {
        u = (uint64_t)v;
    }
    if (u < 10ULL) return 1 + extra;
    if (u < 100ULL) return 2 + extra;
    if (u < 1000ULL) return 3 + extra;
    if (u < 10000ULL) return 4 + extra;
    if (u < 100000ULL) return 5 + extra;
    if (u < 1000000ULL) return 6 + extra;
    if (u < 10000000ULL) return 7 + extra;
    if (u < 100000000ULL) return 8 + extra;
    if (u < 1000000000ULL) return 9 + extra;
    if (u < 10000000000ULL) return 10 + extra;
    if (u < 100000000000ULL) return 11 + extra;
    if (u < 1000000000000ULL) return 12 + extra;
    if (u < 10000000000000ULL) return 13 + extra;
    if (u < 100000000000000ULL) return 14 + extra;
    if (u < 1000000000000000ULL) return 15 + extra;
    if (u < 10000000000000000ULL) return 16 + extra;
    if (u < 100000000000000000ULL) return 17 + extra;
    if (u < 1000000000000000000ULL) return 18 + extra;
    if (u < 10000000000000000000ULL) return 19 + extra;
    return 20 + extra;
}

static inline int spend_work(int64_t *rem, int64_t amount) {
    if (amount > RULES_WORK_BUDGET) {
        *rem = -1;
        return 0;
    }
    *rem -= amount;
    if (*rem < 0) return 0;
    return 1;
}

/* ---- 128-bit Exact Decimal Engine ---- */

/*
 * Scans exact decimal syntax `-?(?:0|[1-9][0-9]*)(?:\.[0-9]+)?`.
 * Returns:
 *   1 = valid syntax (fills total_digits, sig_digits, scale, neg)
 *   0 = invalid syntax
 */
static inline int scan_dec_syntax(
    const uint8_t *s,
    size_t len,
    size_t *out_total_digits,
    size_t *out_sig_digits,
    size_t *out_scale,
    int *out_neg
) {
    size_t i = 0;
    int neg = 0;
    if (len == 0) return 0;
    if (s[0] == '-') {
        neg = 1;
        i = 1;
        if (i >= len) return 0;
    }
    size_t int_start = i;
    if (s[i] == '0') {
        i++;
        if (i == len) {
            *out_total_digits = 1;
            *out_sig_digits = 1;
            *out_scale = 0;
            *out_neg = neg;
            return 1;
        }
        if (s[i] != '.') return 0;
        i++;
        if (i >= len) return 0;
        size_t frac_start = i;
        size_t first_nz = len;
        while (i < len) {
            uint8_t c = s[i];
            if (c < '0' || c > '9') return 0;
            if (first_nz == len && c != '0') first_nz = i;
            i++;
        }
        size_t scale = len - frac_start;
        *out_total_digits = 1 + scale;
        *out_sig_digits = (first_nz == len) ? 1 : (len - first_nz);
        *out_scale = scale;
        *out_neg = neg;
        return 1;
    }
    if (s[i] < '1' || s[i] > '9') return 0;
    i++;
    while (i < len && s[i] >= '0' && s[i] <= '9') i++;
    size_t int_digits = i - int_start;
    if (i == len) {
        *out_total_digits = int_digits;
        *out_sig_digits = int_digits;
        *out_scale = 0;
        *out_neg = neg;
        return 1;
    }
    if (s[i] != '.') return 0;
    i++;
    size_t frac_start = i;
    if (i >= len) return 0;
    while (i < len) {
        if (s[i] < '0' || s[i] > '9') return 0;
        i++;
    }
    size_t scale = len - frac_start;
    *out_total_digits = int_digits + scale;
    *out_sig_digits = int_digits + scale;
    *out_scale = scale;
    *out_neg = neg;
    return 1;
}

/*
 * Parse exact decimal string into dec128_t.
 * Returns:
 *   1 = parsed into dec128_t
 *   0 = invalid decimal syntax
 *  -1 = exceeds 1024 digits / 4096 bytes (budget limit)
 *  -2 = valid syntax within 1024 digits, but > 38 digits (fallback to BEAM bigint)
 */
static inline int parse_dec128_bytes(const uint8_t *s, size_t len, dec128_t *out, int64_t *out_sig_digits) {
    size_t total_digits = 0, sig_digits = 0, scale = 0;
    int neg = 0;
    if (len > RULES_MAX_BYTES) return -1;
    if (!scan_dec_syntax(s, len, &total_digits, &sig_digits, &scale, &neg)) return 0;
    if (total_digits > RULES_MAX_DIGITS) return -1;
    int64_t dec_size = (scale > 0)
        ? ((int64_t)(sig_digits > (1 + scale) ? sig_digits : (1 + scale)) + 2)
        : (int64_t)sig_digits;
    if (dec_size + neg > RULES_MAX_BYTES) return -1;
    if (sig_digits > 38 || scale > 38) return -2;

    i128_t acc = 0;
    size_t i = neg ? 1 : 0;
    /* Accumulate in 18-digit u64 chunks for maximum speed */
    uint64_t chunk = 0;
    int chunk_len = 0;
    while (i < len) {
        uint8_t c = s[i++];
        if (c == '.') continue;
        chunk = chunk * 10ULL + (uint64_t)(c - '0');
        chunk_len++;
        if (chunk_len == 18) {
            acc = acc * POW10_128[18] + (i128_t)chunk;
            chunk = 0;
            chunk_len = 0;
        }
    }
    if (chunk_len > 0) {
        acc = acc * POW10_128[chunk_len] + (i128_t)chunk;
    }
    if (neg) acc = -acc;

    out->coef = acc;
    out->scale = (uint8_t)scale;
    out->is_small_int = (scale == 0 && acc >= -RULES_MAX_SMALL_I && acc <= RULES_MAX_SMALL_I) ? 1 : 0;
    out->cost = dec_size;
    if (out_sig_digits) *out_sig_digits = (int64_t)sig_digits;
    return 1;
}

static inline int rescale_i128(i128_t m, uint8_t from, uint8_t to, i128_t *out) {
    if (from == to) {
        *out = m;
        return 1;
    }
    uint8_t diff = to - from;
    if (diff > 38) return 0;
    i128_t p = POW10_128[diff];
    i128_t limit = I128_MAX_VAL / p;
    if (m > limit || m < -limit) return 0;
    *out = m * p;
    return 1;
}

static inline int align_dec128(const dec128_t *a, const dec128_t *b, i128_t *oa, i128_t *ob, uint8_t *osc) {
    uint8_t sc = (a->scale >= b->scale) ? a->scale : b->scale;
    if (!rescale_i128(a->coef, a->scale, sc, oa)) return 0;
    if (!rescale_i128(b->coef, b->scale, sc, ob)) return 0;
    *osc = sc;
    return 1;
}

static inline int cmp_dec128(const dec128_t *a, const dec128_t *b, int64_t *rem, int *out_ord) {
    int64_t diff = (a->scale >= b->scale) ? (a->scale - b->scale) : (b->scale - a->scale);
    if (!spend_work(rem, 2 * (a->cost + b->cost) + diff)) return EV_LIMIT;
    i128_t va, vb;
    uint8_t sc;
    if (!align_dec128(a, b, &va, &vb, &sc)) return EV_FALLBACK;
    *out_ord = (va > vb) ? 1 : ((va < vb) ? -1 : 0);
    return EV_PASS;
}

static inline int add_dec128(const dec128_t *a, const dec128_t *b, int64_t *rem, dec128_t *out) {
    int64_t diff = (a->scale >= b->scale) ? (a->scale - b->scale) : (b->scale - a->scale);
    if (!spend_work(rem, 2 * (a->cost + b->cost) + diff)) return EV_LIMIT;
    i128_t va, vb;
    uint8_t sc;
    if (!align_dec128(a, b, &va, &vb, &sc)) return EV_FALLBACK;
    if ((vb > 0 && va > I128_MAX_VAL - vb) || (vb < 0 && va < I128_MIN_VAL - vb)) {
        return EV_FALLBACK;
    }
    i128_t sum = va + vb;
    int64_t est = (a->cost > b->cost ? a->cost : b->cost) + diff + 1;
    if (est > RULES_MAX_BYTES - 8) return EV_FALLBACK;
    if (!spend_work(rem, est)) return EV_LIMIT;
    out->coef = sum;
    out->scale = sc;
    out->is_small_int = (sc == 0 && sum >= -RULES_MAX_SMALL_I && sum <= RULES_MAX_SMALL_I) ? 1 : 0;
    out->cost = est;
    return EV_PASS;
}

static inline int multiple_of_dec128(const dec128_t *a, const dec128_t *b, int64_t *rem, int *out_ok) {
    if (!spend_work(rem, a->cost + b->cost + a->cost * b->cost)) return EV_LIMIT;
    i128_t num, den;
    uint8_t sc;
    if (!align_dec128(a, b, &num, &den, &sc)) return EV_FALLBACK;
    if (den == 0) {
        *out_ok = 0;
        return EV_PASS;
    }
    if (num == I128_MIN_VAL && den == -1) {
        *out_ok = 1;
        return EV_PASS;
    }
    *out_ok = ((num % den) == 0) ? 1 : 0;
    return EV_PASS;
}

static inline int decode_term_dec128(ErlNifEnv *env, ERL_NIF_TERM term, int64_t *rem, dec128_t *out) {
    ErlNifSInt64 iv;
    ErlNifBinary bin;
    if (enif_get_int64(env, term, &iv)) {
        int64_t d = int64_digits((int64_t)iv);
        if ((int64_t)iv >= -RULES_MAX_SMALL_I && (int64_t)iv <= RULES_MAX_SMALL_I) {
            if (!spend_work(rem, 1 + d)) return EV_LIMIT;
            out->coef = (i128_t)iv;
            out->scale = 0;
            out->is_small_int = 1;
            out->cost = d;
            return EV_PASS;
        }
        if (!spend_work(rem, 1 + 2 * d)) return EV_LIMIT;
        out->coef = (i128_t)iv;
        out->scale = 0;
        out->is_small_int = 0;
        out->cost = d;
        return EV_PASS;
    }
    if (enif_inspect_binary(env, term, &bin)) {
        if (bin.size > RULES_MAX_BYTES) return EV_LIMIT;
        if (!spend_work(rem, (int64_t)bin.size)) return EV_LIMIT;
        int64_t sig_d = 0;
        int rc = parse_dec128_bytes(bin.data, bin.size, out, &sig_d);
        if (rc == 1) {
            int64_t charge = out->is_small_int ? out->cost : (sig_d + out->cost);
            if (!spend_work(rem, charge)) return EV_LIMIT;
            return EV_PASS;
        }
        if (rc == -1) return EV_LIMIT;
        if (rc == -2) return EV_FALLBACK;
        return EV_FAIL;
    }
    if (enif_is_map(env, term)) {
        ERL_NIF_TERM st;
        if (enif_get_map_value(env, term, ATOM_STRUCT, &st) && enif_is_identical(st, ATOM_DECIMAL)) {
            return EV_FALLBACK;
        }
        return EV_FAIL;
    }
    if (enif_is_number(env, term)) {
        double dv;
        if (enif_get_double(env, term, &dv)) return EV_FAIL; /* floats are not exact decimals */
        return EV_FALLBACK; /* bigint outside int64 */
    }
    return EV_FAIL;
}

/* ---- Compile Helpers ---- */

static int parse_path(ErlNifEnv *caller_env, ErlNifEnv *res_env, ERL_NIF_TERM list, r_path_t *out) {
    unsigned len = 0;
    if (!enif_get_list_length(caller_env, list, &len) || len == 0 || len > RULES_MAX_PATH_LEN) {
        return 0;
    }
    r_path_seg_t *segs = (r_path_seg_t *)enif_alloc(len * sizeof(r_path_seg_t));
    if (!segs) return 0;
    memset(segs, 0, len * sizeof(r_path_seg_t));

    ERL_NIF_TERM head, tail = list;
    for (unsigned i = 0; i < len; i++) {
        ErlNifBinary bin;
        if (!enif_get_list_cell(caller_env, tail, &head, &tail) ||
            !enif_inspect_binary(caller_env, head, &bin)) {
            out->segs = segs;
            out->len = i;
            free_path(out);
            return 0;
        }
        segs[i].bytes = (uint8_t *)enif_alloc(bin.size ? bin.size : 1);
        if (!segs[i].bytes) {
            out->segs = segs;
            out->len = i;
            free_path(out);
            return 0;
        }
        if (bin.size) memcpy(segs[i].bytes, bin.data, bin.size);
        segs[i].len = bin.size;
        segs[i].bin_key = enif_make_copy(res_env, head);
        ERL_NIF_TERM atom_k;
        if (enif_make_existing_atom_len(caller_env, (const char *)bin.data, bin.size, &atom_k, ERL_NIF_UTF8)) {
            segs[i].atom_key = atom_k;
        } else {
            segs[i].atom_key = 0;
        }
    }
    out->segs = segs;
    out->len = len;
    return 1;
}

static int parse_scalar(ErlNifEnv *env, ERL_NIF_TERM term, r_scalar_t *out) {
    ErlNifSInt64 iv;
    ErlNifBinary bin;
    memset(out, 0, sizeof(*out));
    if (enif_is_identical(term, ATOM_NIL)) {
        out->kind = SCALAR_NIL;
        return 1;
    }
    if (enif_is_identical(term, ATOM_TRUE)) {
        out->kind = SCALAR_BOOL;
        out->ival = 1;
        return 1;
    }
    if (enif_is_identical(term, ATOM_FALSE)) {
        out->kind = SCALAR_BOOL;
        out->ival = 0;
        return 1;
    }
    if (enif_get_int64(env, term, &iv)) {
        out->kind = SCALAR_INT;
        out->ival = (int64_t)iv;
        return 1;
    }
    if (enif_inspect_binary(env, term, &bin)) {
        out->kind = SCALAR_BIN;
        out->len = bin.size;
        out->bytes = (uint8_t *)enif_alloc(bin.size ? bin.size : 1);
        if (!out->bytes) return 0;
        if (bin.size) memcpy(out->bytes, bin.data, bin.size);
        return 1;
    }
    return 0;
}

static int parse_dec_spec(ErlNifEnv *env, ERL_NIF_TERM term, dec128_t *out) {
    const ERL_NIF_TERM *tup;
    int arity = 0;
    ErlNifBinary bin;
    ErlNifSInt64 size_cost = 0;
    if (!enif_get_tuple(env, term, &arity, &tup) || arity != 2) return 0;
    if (!enif_inspect_binary(env, tup[0], &bin)) return 0;
    if (!enif_get_int64(env, tup[1], &size_cost)) return 0;
    int rc = parse_dec128_bytes(bin.data, bin.size, out, NULL);
    if (rc != 1) return 0;
    out->cost = (int64_t)size_cost;
    return 1;
}

static int parse_opt_int64(ErlNifEnv *env, ERL_NIF_TERM term, int *has, int64_t *val) {
    ErlNifSInt64 iv;
    if (enif_is_identical(term, ATOM_NIL)) {
        *has = 0;
        *val = 0;
        return 1;
    }
    if (enif_get_int64(env, term, &iv)) {
        *has = 1;
        *val = (int64_t)iv;
        return 1;
    }
    return 0;
}

static int parse_pf_meta(ErlNifEnv *env, ERL_NIF_TERM term, r_pf_meta_t *out) {
    const ERL_NIF_TERM *tup;
    int arity = 0;
    ErlNifSInt64 n, d, p;
    int deep = 0;
    if (!enif_get_tuple(env, term, &arity, &tup) || arity != 4) return 0;
    if (!enif_get_int64(env, tup[0], &n)) return 0;
    if (!enif_get_int64(env, tup[1], &d)) return 0;
    if (!enif_get_int64(env, tup[2], &p)) return 0;
    if (!enif_get_int(env, tup[3], &deep)) return 0;
    out->nodes = (int64_t)n;
    out->decs = (int64_t)d;
    out->pats = (int64_t)p;
    out->deep = (uint8_t)(deep ? 1 : 0);
    return 1;
}

static int alloc_node(rules_group_t *g, uint32_t *out_idx) {
    if (g->node_count >= g->node_cap) {
        uint32_t next_cap = g->node_cap ? g->node_cap * 2 : 32;
        r_node_t *next = (r_node_t *)enif_realloc(g->nodes, next_cap * sizeof(r_node_t));
        if (!next) return 0;
        g->nodes = next;
        g->node_cap = next_cap;
    }
    uint32_t idx = g->node_count++;
    memset(&g->nodes[idx], 0, sizeof(r_node_t));
    *out_idx = idx;
    return 1;
}

static int compile_node(ErlNifEnv *env, rules_group_t *g, ERL_NIF_TERM term, uint32_t *out_idx) {
    const ERL_NIF_TERM *tup;
    int arity = 0;
    if (!enif_get_tuple(env, term, &arity, &tup) || arity < 1) return 0;

    uint32_t idx = 0;
    if (!alloc_node(g, &idx)) return 0;
    ERL_NIF_TERM tag = tup[0];

    if (enif_is_identical(tag, T_PRESENCE_REQUIRED) && arity == 1) {
        g->nodes[idx].op = OP_PRESENCE_REQUIRED;
    } else if (enif_is_identical(tag, T_PRESENCE_NON_NULL) && arity == 1) {
        g->nodes[idx].op = OP_PRESENCE_NON_NULL;
    } else if (enif_is_identical(tag, T_PRESENCE_ABSENT) && arity == 1) {
        g->nodes[idx].op = OP_PRESENCE_ABSENT;
    } else if (enif_is_identical(tag, T_TYPE_IS) && arity == 2) {
        int kind = 0;
        if (!enif_get_int(env, tup[1], &kind) || kind < 0 || kind > 5) return 0;
        g->nodes[idx].op = OP_TYPE_IS;
        g->nodes[idx].u.type_kind = (uint8_t)kind;
    } else if (enif_is_identical(tag, T_TEXT_NONBLANK) && arity == 1) {
        g->nodes[idx].op = OP_TEXT_NONBLANK;
    } else if (enif_is_identical(tag, T_TEXT_LENGTH) && arity == 4) {
        g->nodes[idx].op = OP_TEXT_LENGTH;
        if (!parse_opt_int64(env, tup[1], &g->nodes[idx].u.bounds.has_exact, &g->nodes[idx].u.bounds.exact)) return 0;
        if (!parse_opt_int64(env, tup[2], &g->nodes[idx].u.bounds.has_min, &g->nodes[idx].u.bounds.min_v)) return 0;
        if (!parse_opt_int64(env, tup[3], &g->nodes[idx].u.bounds.has_max, &g->nodes[idx].u.bounds.max_v)) return 0;
    } else if (enif_is_identical(tag, T_TEXT_PATTERN) && arity == 5) {
        ErlNifBinary dfa_b, acc_b;
        ErlNifSInt64 st_cnt = 0;
        int is_search = 0;
        if (!enif_inspect_binary(env, tup[1], &dfa_b) || !enif_inspect_binary(env, tup[2], &acc_b)) return 0;
        if (!enif_get_int64(env, tup[3], &st_cnt) || !enif_get_int(env, tup[4], &is_search)) return 0;
        if (dfa_b.size == 0 || acc_b.size == 0 || dfa_b.size != acc_b.size * 129) return 0;
        uint8_t *dfa = (uint8_t *)enif_alloc(dfa_b.size);
        uint8_t *acc = (uint8_t *)enif_alloc(acc_b.size);
        if (!dfa || !acc) {
            if (dfa) enif_free(dfa);
            if (acc) enif_free(acc);
            return 0;
        }
        memcpy(dfa, dfa_b.data, dfa_b.size);
        memcpy(acc, acc_b.data, acc_b.size);
        g->nodes[idx].op = OP_TEXT_PATTERN;
        g->nodes[idx].u.pattern.dfa = dfa;
        g->nodes[idx].u.pattern.accept = acc;
        g->nodes[idx].u.pattern.dfa_states = (uint32_t)acc_b.size;
        g->nodes[idx].u.pattern.state_count = (int64_t)st_cnt;
        g->nodes[idx].u.pattern.is_search = (uint8_t)(is_search ? 1 : 0);
    } else if ((enif_is_identical(tag, T_TEXT_PREFIX) ||
                enif_is_identical(tag, T_TEXT_SUFFIX) ||
                enif_is_identical(tag, T_TEXT_CONTAINS)) && arity == 2) {
        ErlNifBinary bin;
        if (!enif_inspect_binary(env, tup[1], &bin)) return 0;
        uint8_t *buf = (uint8_t *)enif_alloc(bin.size ? bin.size : 1);
        if (!buf) return 0;
        if (bin.size) memcpy(buf, bin.data, bin.size);
        g->nodes[idx].op = enif_is_identical(tag, T_TEXT_PREFIX) ? OP_TEXT_PREFIX
                         : (enif_is_identical(tag, T_TEXT_SUFFIX) ? OP_TEXT_SUFFIX : OP_TEXT_CONTAINS);
        g->nodes[idx].u.text.bytes = buf;
        g->nodes[idx].u.text.len = bin.size;
    } else if (enif_is_identical(tag, T_NUM_CMP) && arity == 3) {
        int cmp = 0;
        if (!enif_get_int(env, tup[1], &cmp) || cmp < 0 || cmp > 3) return 0;
        if (!parse_dec_spec(env, tup[2], &g->nodes[idx].u.num_cmp.bound)) return 0;
        g->nodes[idx].op = OP_NUM_CMP;
        g->nodes[idx].u.num_cmp.cmp = (uint8_t)cmp;
    } else if (enif_is_identical(tag, T_NUM_RANGE) && arity == 5) {
        int inc_min = 0, inc_max = 0;
        if (!parse_dec_spec(env, tup[1], &g->nodes[idx].u.num_range.min_b)) return 0;
        if (!parse_dec_spec(env, tup[2], &g->nodes[idx].u.num_range.max_b)) return 0;
        if (!enif_get_int(env, tup[3], &inc_min) || !enif_get_int(env, tup[4], &inc_max)) return 0;
        g->nodes[idx].op = OP_NUM_RANGE;
        g->nodes[idx].u.num_range.inc_min = (uint8_t)(inc_min ? 1 : 0);
        g->nodes[idx].u.num_range.inc_max = (uint8_t)(inc_max ? 1 : 0);
    } else if (enif_is_identical(tag, T_NUM_INTEGER) && arity == 1) {
        g->nodes[idx].op = OP_NUM_INTEGER;
    } else if (enif_is_identical(tag, T_NUM_MULTIPLE_OF) && arity == 2) {
        if (!parse_dec_spec(env, tup[1], &g->nodes[idx].u.num_mult.factor)) return 0;
        g->nodes[idx].op = OP_NUM_MULTIPLE_OF;
    } else if ((enif_is_identical(tag, T_VALUE_EQ) || enif_is_identical(tag, T_VALUE_NEQ)) && arity == 3) {
        ErlNifSInt64 cost = 0;
        if (!enif_get_int64(env, tup[2], &cost)) return 0;
        if (!parse_scalar(env, tup[1], &g->nodes[idx].u.scalar_eq.expected)) return 0;
        g->nodes[idx].op = enif_is_identical(tag, T_VALUE_EQ) ? OP_VALUE_EQ : OP_VALUE_NEQ;
        g->nodes[idx].u.scalar_eq.cost = (int64_t)cost;
    } else if ((enif_is_identical(tag, T_MEMBERSHIP_IN) || enif_is_identical(tag, T_MEMBERSHIP_NOT_IN)) && arity == 3) {
        unsigned cnt = 0;
        ErlNifSInt64 cost = 0;
        if (!enif_get_list_length(env, tup[1], &cnt) || !enif_get_int64(env, tup[2], &cost)) return 0;
        r_scalar_t *items = cnt ? (r_scalar_t *)enif_alloc(cnt * sizeof(r_scalar_t)) : NULL;
        if (cnt && !items) return 0;
        if (items) memset(items, 0, cnt * sizeof(r_scalar_t));
        g->nodes[idx].op = enif_is_identical(tag, T_MEMBERSHIP_IN) ? OP_MEMBERSHIP_IN : OP_MEMBERSHIP_NOT_IN;
        g->nodes[idx].u.membership.items = items;
        g->nodes[idx].u.membership.count = 0;
        g->nodes[idx].u.membership.cost = (int64_t)cost;
        ERL_NIF_TERM h, t = tup[1];
        for (unsigned i = 0; i < cnt; i++) {
            if (!enif_get_list_cell(env, t, &h, &t) || !parse_scalar(env, h, &items[i])) return 0;
            g->nodes[idx].u.membership.count = i + 1;
        }
    } else if (enif_is_identical(tag, T_COLL_COUNT) && arity == 4) {
        g->nodes[idx].op = OP_COLL_COUNT;
        if (!parse_opt_int64(env, tup[1], &g->nodes[idx].u.bounds.has_exact, &g->nodes[idx].u.bounds.exact)) return 0;
        if (!parse_opt_int64(env, tup[2], &g->nodes[idx].u.bounds.has_min, &g->nodes[idx].u.bounds.min_v)) return 0;
        if (!parse_opt_int64(env, tup[3], &g->nodes[idx].u.bounds.has_max, &g->nodes[idx].u.bounds.max_v)) return 0;
    } else if (enif_is_identical(tag, T_COLL_SUM) && arity == 5) {
        g->nodes[idx].op = OP_COLL_SUM;
        if (!parse_path(env, g->env, tup[1], &g->nodes[idx].u.coll_sum.path)) return 0;
        if (!enif_is_identical(tup[2], ATOM_NIL)) {
            if (!parse_dec_spec(env, tup[2], &g->nodes[idx].u.coll_sum.exact_b)) return 0;
            g->nodes[idx].u.coll_sum.has_exact = 1;
        }
        if (!enif_is_identical(tup[3], ATOM_NIL)) {
            if (!parse_dec_spec(env, tup[3], &g->nodes[idx].u.coll_sum.min_b)) return 0;
            g->nodes[idx].u.coll_sum.has_min = 1;
        }
        if (!enif_is_identical(tup[4], ATOM_NIL)) {
            if (!parse_dec_spec(env, tup[4], &g->nodes[idx].u.coll_sum.max_b)) return 0;
            g->nodes[idx].u.coll_sum.has_max = 1;
        }
    } else if (enif_is_identical(tag, T_COLL_UNIQUE_BY) && arity == 3) {
        unsigned pcnt = 0;
        ErlNifSInt64 cost = 0;
        if (!enif_get_list_length(env, tup[1], &pcnt) || pcnt == 0 || pcnt > 16) return 0;
        if (!enif_get_int64(env, tup[2], &cost)) return 0;
        r_path_t *paths = (r_path_t *)enif_alloc(pcnt * sizeof(r_path_t));
        if (!paths) return 0;
        memset(paths, 0, pcnt * sizeof(r_path_t));
        g->nodes[idx].op = OP_COLL_UNIQUE_BY;
        g->nodes[idx].u.unique_by.paths = paths;
        g->nodes[idx].u.unique_by.path_count = 0;
        g->nodes[idx].u.unique_by.cost = (int64_t)cost;
        ERL_NIF_TERM h, t = tup[1];
        for (unsigned i = 0; i < pcnt; i++) {
            if (!enif_get_list_cell(env, t, &h, &t) || !parse_path(env, g->env, h, &paths[i])) return 0;
            g->nodes[idx].u.unique_by.path_count = i + 1;
        }
    } else if (enif_is_identical(tag, T_COMPARE_PATH) && arity == 3) {
        int cmp = 0;
        if (!enif_get_int(env, tup[2], &cmp) || cmp < 0 || cmp > 5) return 0;
        g->nodes[idx].op = OP_COMPARE_PATH;
        if (!parse_path(env, g->env, tup[1], &g->nodes[idx].u.cmp_path.path)) return 0;
        g->nodes[idx].u.cmp_path.cmp = (uint8_t)cmp;
    } else if (enif_is_identical(tag, T_PATH_TEST) && arity == 3) {
        uint32_t nested_idx = 0;
        r_path_t p;
        memset(&p, 0, sizeof(p));
        if (!parse_path(env, g->env, tup[1], &p)) return 0;
        if (!compile_node(env, g, tup[2], &nested_idx)) {
            free_path(&p);
            return 0;
        }
        g->nodes[idx].op = OP_PATH_TEST;
        g->nodes[idx].u.path_test.path = p;
        g->nodes[idx].u.path_test.nested_idx = nested_idx;
    } else if ((enif_is_identical(tag, T_ALL) || enif_is_identical(tag, T_ANY)) && arity == 2) {
        unsigned cnt = 0;
        if (!enif_get_list_length(env, tup[1], &cnt)) return 0;
        uint32_t *kids = cnt ? (uint32_t *)enif_alloc(cnt * sizeof(uint32_t)) : NULL;
        if (cnt && !kids) return 0;
        g->nodes[idx].op = enif_is_identical(tag, T_ALL) ? OP_ALL : OP_ANY;
        g->nodes[idx].u.combo.kids = kids;
        g->nodes[idx].u.combo.count = cnt;
        ERL_NIF_TERM h, t = tup[1];
        for (unsigned i = 0; i < cnt; i++) {
            uint32_t kid_idx = 0;
            if (!enif_get_list_cell(env, t, &h, &t) || !compile_node(env, g, h, &kid_idx)) return 0;
            kids[i] = kid_idx;
        }
    } else if (enif_is_identical(tag, T_NOT) && arity == 2) {
        uint32_t kid_idx = 0;
        if (!compile_node(env, g, tup[1], &kid_idx)) return 0;
        g->nodes[idx].op = OP_NOT;
        g->nodes[idx].u.not_op.kid_idx = kid_idx;
    } else {
        return 0;
    }

    *out_idx = idx;
    return 1;
}

static ERL_NIF_TERM compile_rules_group_impl(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    const ERL_NIF_TERM *spec;
    int arity = 0;
    unsigned b_cnt = 0, n_cnt = 0, unique_paths = 0;
    int any_lim = 0;
    (void)argc;

    if (!enif_get_tuple(env, argv[0], &arity, &spec) || arity != 4) return R_ATOM_UNSUPPORTED;
    if (!enif_get_list_length(env, spec[0], &b_cnt) || b_cnt == 0 || b_cnt > 1000) return R_ATOM_UNSUPPORTED;
    if (!enif_get_list_length(env, spec[1], &n_cnt) || n_cnt > 1000) return R_ATOM_UNSUPPORTED;
    if (!enif_get_uint(env, spec[2], &unique_paths) || unique_paths == 0 || unique_paths > 1000) return R_ATOM_UNSUPPORTED;
    if (!enif_get_int(env, spec[3], &any_lim)) return R_ATOM_UNSUPPORTED;

    rules_group_t *g = (rules_group_t *)enif_alloc_resource(RULES_GROUP_RES_TYPE, sizeof(rules_group_t));
    if (!g) return R_ATOM_UNSUPPORTED;
    memset(g, 0, sizeof(*g));
    g->env = enif_alloc_env();
    if (!g->env) {
        enif_release_resource(g);
        return R_ATOM_UNSUPPORTED;
    }
    g->unique_path_count = unique_paths;
    g->any_limit_exceeded = (uint8_t)(any_lim ? 1 : 0);

    /* Parse norm_locs */
    if (n_cnt > 0) {
        g->norm_locs = (r_norm_loc_t *)enif_alloc(n_cnt * sizeof(r_norm_loc_t));
        if (!g->norm_locs) goto fail;
        memset(g->norm_locs, 0, n_cnt * sizeof(r_norm_loc_t));

        ERL_NIF_TERM h, t = spec[1];
        for (unsigned i = 0; i < n_cnt; i++) {
            const ERL_NIF_TERM *nt;
            int na = 0;
            int st_id = 0, req_auth = 0;
            ErlNifSInt64 ac = 0;
            unsigned scnt = 0;
            if (!enif_get_list_cell(env, t, &h, &t)) goto fail;
            if (!enif_get_tuple(env, h, &na, &nt) || na != 5) goto fail;
            if (!parse_path(env, g->env, nt[0], &g->norm_locs[i].path)) goto fail;
            g->norm_locs[i].path_group_id = -1;
            g->norm_loc_count = i + 1;
            if (!enif_get_int(env, nt[1], &st_id) || !enif_get_int(env, nt[2], &req_auth)) goto fail;
            if (!enif_get_int64(env, nt[3], &ac)) goto fail;
            if (!enif_get_list_length(env, nt[4], &scnt)) goto fail;
            g->norm_locs[i].stage_id = (uint8_t)st_id;
            g->norm_locs[i].requires_authority = (uint8_t)(req_auth ? 1 : 0);
            g->norm_locs[i].artifact_cost = (int64_t)ac;
            if (scnt > 0) {
                g->norm_locs[i].steps = (uint8_t *)enif_alloc(scnt);
                if (!g->norm_locs[i].steps) goto fail;
                ERL_NIF_TERM sh, st = nt[4];
                for (unsigned j = 0; j < scnt; j++) {
                    int code = 0;
                    if (!enif_get_list_cell(env, st, &sh, &st) || !enif_get_int(env, sh, &code) || code < 1 || code > 6) {
                        goto fail;
                    }
                    g->norm_locs[i].steps[j] = (uint8_t)code;
                }
                g->norm_locs[i].step_count = scnt;
            }
        }
    }

    /* Parse bindings */
    g->bindings = (r_binding_t *)enif_alloc(b_cnt * sizeof(r_binding_t));
    if (!g->bindings) goto fail;
    memset(g->bindings, 0, b_cnt * sizeof(r_binding_t));

    g->all_require_authority = 1;
    g->sum_artifact_costs = 0;

    {
        ERL_NIF_TERM h, t = spec[0];
        for (unsigned i = 0; i < b_cnt; i++) {
            const ERL_NIF_TERM *bt;
            int ba = 0;
            unsigned pgid = 0;
            int nl_idx = -1, st_id = 0, req = 0, req_auth = 0;
            ErlNifSInt64 tc = 0, cc = 0;
            uint32_t test_idx = 0;
            if (!enif_get_list_cell(env, t, &h, &t)) goto fail;
            if (!enif_get_tuple(env, h, &ba, &bt) || ba != 12) goto fail;
            if (!parse_path(env, g->env, bt[0], &g->bindings[i].path)) goto fail;
            g->binding_count = i + 1;
            if (!enif_get_uint(env, bt[1], &pgid) || pgid >= unique_paths) goto fail;
            if (!enif_get_int(env, bt[2], &nl_idx) || nl_idx < -1 || nl_idx >= (int)n_cnt) goto fail;
            if (!enif_get_int(env, bt[3], &st_id) || !enif_get_int(env, bt[4], &req) || !enif_get_int(env, bt[5], &req_auth)) goto fail;
            if (!enif_get_int64(env, bt[6], &tc) || !enif_get_int64(env, bt[7], &cc)) goto fail;
            if (!parse_pf_meta(env, bt[8], &g->bindings[i].test_pf)) goto fail;
            if (!compile_node(env, g, bt[10], &test_idx)) goto fail;

            g->bindings[i].path_group_id = pgid;
            g->bindings[i].norm_loc_idx = (int32_t)nl_idx;
            if (nl_idx >= 0) {
                g->norm_locs[nl_idx].path_group_id = (int32_t)pgid;
            }
            g->bindings[i].stage_id = (uint8_t)st_id;
            g->bindings[i].required = (uint8_t)(req ? 1 : 0);
            g->bindings[i].requires_authority = (uint8_t)(req_auth ? 1 : 0);
            g->bindings[i].test_cost = (int64_t)tc;
            g->bindings[i].cond_cost = (int64_t)cc;
            g->bindings[i].test_idx = test_idx;
            if (tc < 0 || cc < 0) {
                g->any_limit_exceeded = 1;
            } else {
                g->sum_artifact_costs += (int64_t)tc + (int64_t)cc;
            }
            if (i == 0) g->uniform_stage_id = (uint8_t)st_id;
            if (!req_auth || (uint8_t)st_id != g->uniform_stage_id) {
                g->all_require_authority = 0;
            }

            if (enif_is_identical(bt[11], ATOM_NIL)) {
                g->bindings[i].cond_idx = -1;
            } else {
                uint32_t cond_idx = 0;
                if (!parse_pf_meta(env, bt[9], &g->bindings[i].cond_pf)) goto fail;
                if (!compile_node(env, g, bt[11], &cond_idx)) goto fail;
                g->bindings[i].cond_idx = (int32_t)cond_idx;
            }
        }
    }

    /* Check whether any normalizer can affect nested binding paths.
     * When false (all normalizers are single-key top-level fields not shadowed
     * by any multi-segment binding path), step 4 can read directly from the
     * incrementally updated path cache instead of re-fetching all bindings.
     */
    g->any_norm_overlaps_nested = 0;
    for (uint32_t ni = 0; ni < g->norm_loc_count; ni++) {
        const r_norm_loc_t *loc = &g->norm_locs[ni];
        if (loc->path.len != 1 || loc->path_group_id < 0) {
            g->any_norm_overlaps_nested = 1;
            break;
        }
        const r_path_seg_t *nseg = &loc->path.segs[0];
        for (uint32_t bi = 0; bi < g->binding_count; bi++) {
            const r_path_t *bp = &g->bindings[bi].path;
            if (bp->len > 1 && bp->segs[0].len == nseg->len &&
                (nseg->len == 0 || memcmp(bp->segs[0].bytes, nseg->bytes, nseg->len) == 0)) {
                g->any_norm_overlaps_nested = 1;
                break;
            }
        }
        if (g->any_norm_overlaps_nested) break;
    }

    {
        ERL_NIF_TERM res = enif_make_resource(env, g);
        enif_release_resource(g);
        return enif_make_tuple2(env, ATOM_OK, res);
    }

fail:
    enif_release_resource(g);
    return R_ATOM_UNSUPPORTED;
}

/* ---- Runtime Evaluation Helpers ---- */

/* Sentinel for missing path value (cannot collide with any real ERL_NIF_TERM; 0 is invalid term) */
#define MISSING_TERM ((ERL_NIF_TERM)0)

/* Combined value-budget + consumed-text single-pass traversal.
 * Computes exact check_value_budget cost AND exact consumed_text cost + max binary size
 * in ONE walk of any subtree (eliminating redundant walks of large lists/maps like items).
 */
typedef struct {
    ERL_NIF_TERM val;
    int64_t text_cost;
    size_t max_bin;
    uint32_t list_len;
    uint8_t all_plain_maps;
} top_entry_t;

typedef struct {
    uint32_t node_idx;
    ERL_NIF_TERM val;
    int64_t eval_cost;
    dec128_t total;
} coll_sum_cache_t;

typedef struct {
    const top_entry_t *top;
    uint32_t top_count;
    coll_sum_cache_t sum_cache[4];
    uint32_t sum_cache_count;
} eval_ctx_t;

static int check_value_budget_fused(
    ErlNifEnv *env,
    ERL_NIF_TERM val,
    int64_t *rem,
    int depth,
    int64_t *out_text_cost,
    size_t *out_max_bin,
    int *out_is_plain_map
) {
    ErlNifBinary bin;
    ErlNifSInt64 iv;
    if (out_is_plain_map) *out_is_plain_map = 0;
    if (__builtin_expect(depth > RULES_MAX_DEPTH, 0)) return EV_LIMIT;

    switch (enif_term_type(env, val)) {
        case ERL_NIF_TERM_TYPE_BITSTRING:
            if (!enif_inspect_binary(env, val, &bin)) return spend_work(rem, 1) ? EV_PASS : EV_LIMIT;
            if (__builtin_expect(bin.size > RULES_MAX_TEXT || !is_valid_utf8_fast(bin.data, bin.size), 0)) {
                return EV_LIMIT;
            }
            *out_text_cost += (int64_t)bin.size;
            if (bin.size > *out_max_bin) *out_max_bin = bin.size;
            return spend_work(rem, 1 + (int64_t)bin.size) ? EV_PASS : EV_LIMIT;

        case ERL_NIF_TERM_TYPE_INTEGER:
            if (enif_get_int64(env, val, &iv)) {
                return spend_work(rem, 1 + int64_digits((int64_t)iv)) ? EV_PASS : EV_LIMIT;
            }
            return EV_FALLBACK;

        case ERL_NIF_TERM_TYPE_ATOM:
            return spend_work(rem, 1) ? EV_PASS : EV_LIMIT;

        case ERL_NIF_TERM_TYPE_LIST: {
            ERL_NIF_TERM head, tail = val;
            int count = 0;
            if (!spend_work(rem, 1)) return EV_LIMIT;
            while (enif_get_list_cell(env, tail, &head, &tail)) {
                if (__builtin_expect(count >= RULES_MAX_ITEMS, 0)) return EV_LIMIT;
                int rc = check_value_budget_fused(env, head, rem, depth + 1, out_text_cost, out_max_bin, NULL);
                if (rc != EV_PASS) return rc;
                count++;
            }
            if (!enif_is_empty_list(env, tail)) return EV_FALLBACK;
            return EV_PASS;
        }

        case ERL_NIF_TERM_TYPE_MAP: {
            size_t msz = 0;
            if (!enif_get_map_size(env, val, &msz) || msz > RULES_MAX_ITEMS) return EV_LIMIT;
            if (!spend_work(rem, 1)) return EV_LIMIT;
            if (msz == 0) {
                if (out_is_plain_map) *out_is_plain_map = 1;
                return EV_PASS;
            }
            ErlNifMapIterator iter;
            ERL_NIF_TERM k, v;
            if (!enif_map_iterator_create(env, val, &iter, ERL_NIF_MAP_ITERATOR_FIRST)) return EV_FALLBACK;
            int rc = EV_PASS;
            int is_struct = 0;
            int64_t local_tc = 0;
            size_t local_max = 0;
            int64_t local_work = 0;
            while (enif_map_iterator_get_pair(env, &iter, &k, &v)) {
                ErlNifBinary kbin;
                if (__builtin_expect(enif_inspect_binary(env, k, &kbin), 1)) {
                    if (__builtin_expect(kbin.size > RULES_MAX_TEXT || !is_valid_utf8_fast(kbin.data, kbin.size), 0)) {
                        rc = EV_LIMIT;
                        break;
                    }
                    local_tc += (int64_t)kbin.size;
                    local_work += (int64_t)kbin.size;
                    if (kbin.size > local_max) local_max = kbin.size;
                } else if (enif_is_atom(env, k)) {
                    if (enif_is_identical(k, ATOM_STRUCT)) {
                        if (enif_is_identical(v, ATOM_DECIMAL)) {
                            rc = EV_FALLBACK;
                            break;
                        }
                        is_struct = 1;
                    }
                } else {
                    rc = EV_LIMIT;
                    break;
                }
                /* Fast inline leaf handling via single enif_term_type dispatch */
                switch (enif_term_type(env, v)) {
                    case ERL_NIF_TERM_TYPE_BITSTRING: {
                        ErlNifBinary vbin;
                        if (enif_inspect_binary(env, v, &vbin)) {
                            if (__builtin_expect(depth + 1 > RULES_MAX_DEPTH || vbin.size > RULES_MAX_TEXT ||
                                !is_valid_utf8_fast(vbin.data, vbin.size), 0)) {
                                rc = EV_LIMIT;
                                break;
                            }
                            local_tc += (int64_t)vbin.size;
                            local_work += 1 + (int64_t)vbin.size;
                            if (vbin.size > local_max) local_max = vbin.size;
                        } else {
                            if (__builtin_expect(depth + 1 > RULES_MAX_DEPTH, 0)) {
                                rc = EV_LIMIT;
                                break;
                            }
                            local_work += 1;
                        }
                        break;
                    }
                    case ERL_NIF_TERM_TYPE_INTEGER: {
                        ErlNifSInt64 viv;
                        if (__builtin_expect(depth + 1 > RULES_MAX_DEPTH, 0)) {
                            rc = EV_LIMIT;
                            break;
                        }
                        if (enif_get_int64(env, v, &viv)) {
                            local_work += 1 + int64_digits((int64_t)viv);
                        } else {
                            rc = EV_FALLBACK;
                        }
                        break;
                    }
                    case ERL_NIF_TERM_TYPE_ATOM:
                    case ERL_NIF_TERM_TYPE_FLOAT:
                        if (__builtin_expect(depth + 1 > RULES_MAX_DEPTH, 0)) {
                            rc = EV_LIMIT;
                            break;
                        }
                        local_work += 1;
                        break;
                    default:
                        if (local_work > 0) {
                            if (!spend_work(rem, local_work)) {
                                rc = EV_LIMIT;
                                break;
                            }
                            local_work = 0;
                        }
                        rc = check_value_budget_fused(env, v, rem, depth + 1, &local_tc, &local_max, NULL);
                        break;
                }
                if (rc != EV_PASS) break;
                enif_map_iterator_next(env, &iter);
            }
            enif_map_iterator_destroy(env, &iter);
            if (rc == EV_PASS && local_work > 0 && !spend_work(rem, local_work)) {
                rc = EV_LIMIT;
            }
            if (rc == EV_PASS && !is_struct) {
                *out_text_cost += local_tc;
                if (local_max > *out_max_bin) *out_max_bin = local_max;
                if (out_is_plain_map) *out_is_plain_map = 1;
            }
            return rc;
        }

        case ERL_NIF_TERM_TYPE_FLOAT:
            return spend_work(rem, 1) ? EV_PASS : EV_LIMIT;

        default:
            return spend_work(rem, 1) ? EV_PASS : EV_LIMIT;
    }
}

static int check_value_budget_c(ErlNifEnv *env, ERL_NIF_TERM val, int64_t *rem, int depth) {
    int64_t dummy_tc = 0;
    size_t dummy_max = 0;
    return check_value_budget_fused(env, val, rem, depth, &dummy_tc, &dummy_max, NULL);
}

static int check_root_budget_with_top(
    ErlNifEnv *env,
    ERL_NIF_TERM root,
    int64_t *rem,
    top_entry_t top[32],
    uint32_t *out_top_count
) {
    *out_top_count = 0;
    if (!enif_is_map(env, root)) {
        return check_value_budget_c(env, root, rem, 0);
    }
    size_t msz = 0;
    if (!enif_get_map_size(env, root, &msz) || msz > RULES_MAX_ITEMS) return EV_LIMIT;
    if (!spend_work(rem, 1)) return EV_LIMIT;
    if (msz == 0) return EV_PASS;

    ErlNifMapIterator iter;
    ERL_NIF_TERM k, v;
    if (!enif_map_iterator_create(env, root, &iter, ERL_NIF_MAP_ITERATOR_FIRST)) return EV_FALLBACK;
    int rc = EV_PASS;
    uint32_t cnt = 0;
    while (enif_map_iterator_get_pair(env, &iter, &k, &v)) {
        ErlNifBinary kbin;
        if (enif_inspect_binary(env, k, &kbin)) {
            if (kbin.size > RULES_MAX_TEXT || !is_valid_utf8_fast(kbin.data, kbin.size) ||
                !spend_work(rem, (int64_t)kbin.size)) {
                rc = EV_LIMIT;
                break;
            }
        } else if (enif_is_atom(env, k)) {
            if (enif_is_identical(k, ATOM_STRUCT) && enif_is_identical(v, ATOM_DECIMAL)) {
                rc = EV_FALLBACK;
                break;
            }
        } else {
            rc = EV_LIMIT;
            break;
        }
        int64_t tc = 0;
        size_t mb = 0;
        uint32_t list_len = 0;
        uint8_t all_plain_maps = 0;
        if (enif_is_list(env, v)) {
            if (!spend_work(rem, 1)) {
                rc = EV_LIMIT;
                break;
            }
            ERL_NIF_TERM lh, lt = v;
            all_plain_maps = 1;
            while (enif_get_list_cell(env, lt, &lh, &lt)) {
                if (list_len >= RULES_MAX_ITEMS) {
                    rc = EV_LIMIT;
                    break;
                }
                int item_plain = 0;
                rc = check_value_budget_fused(env, lh, rem, 2, &tc, &mb, &item_plain);
                if (rc != EV_PASS) break;
                if (!item_plain) all_plain_maps = 0;
                list_len++;
            }
            if (rc == EV_PASS && !enif_is_empty_list(env, lt)) rc = EV_FALLBACK;
            if (rc != EV_PASS) break;
            if (cnt < 32) {
                top[cnt].val = v;
                top[cnt].text_cost = tc;
                top[cnt].max_bin = mb;
                top[cnt].list_len = list_len;
                top[cnt].all_plain_maps = all_plain_maps;
                cnt++;
            }
        } else {
            rc = check_value_budget_fused(env, v, rem, 1, &tc, &mb, NULL);
            if (rc != EV_PASS) break;
            if (cnt < 32 && enif_is_map(env, v)) {
                top[cnt].val = v;
                top[cnt].text_cost = tc;
                top[cnt].max_bin = mb;
                top[cnt].list_len = 0;
                top[cnt].all_plain_maps = 0;
                cnt++;
            }
        }
        enif_map_iterator_next(env, &iter);
    }
    enif_map_iterator_destroy(env, &iter);
    *out_top_count = cnt;
    return rc;
}

static int compute_consumed_text_c(ErlNifEnv *env, ERL_NIF_TERM val, int64_t *acc) {
    ErlNifBinary bin;
    if (val == MISSING_TERM) return EV_PASS;
    if (enif_inspect_binary(env, val, &bin)) {
        if (bin.size > RULES_MAX_BYTES) return EV_LIMIT;
        *acc += (int64_t)bin.size;
        return EV_PASS;
    }
    if (enif_is_atom(env, val) || enif_is_number(env, val)) {
        return EV_PASS;
    }
    if (enif_is_list(env, val)) {
        ERL_NIF_TERM h, t = val;
        while (enif_get_list_cell(env, t, &h, &t)) {
            int rc = compute_consumed_text_c(env, h, acc);
            if (rc != EV_PASS) return rc;
        }
        return EV_PASS;
    }
    if (enif_is_map(env, val)) {
        ERL_NIF_TERM st;
        if (enif_get_map_value(env, val, ATOM_STRUCT, &st)) return EV_PASS; /* structs are skipped in consumed_text */
        ErlNifMapIterator iter;
        ERL_NIF_TERM k, v;
        if (!enif_map_iterator_create(env, val, &iter, ERL_NIF_MAP_ITERATOR_FIRST)) return EV_FALLBACK;
        int rc = EV_PASS;
        while (enif_map_iterator_get_pair(env, &iter, &k, &v)) {
            ErlNifBinary kbin;
            if (enif_inspect_binary(env, k, &kbin)) {
                if (kbin.size > RULES_MAX_BYTES) {
                    rc = EV_LIMIT;
                    break;
                }
                *acc += (int64_t)kbin.size;
            }
            rc = compute_consumed_text_c(env, v, acc);
            if (rc != EV_PASS) break;
            enif_map_iterator_next(env, &iter);
        }
        enif_map_iterator_destroy(env, &iter);
        return rc;
    }
    return EV_PASS;
}

static inline int fetch_seg_c(
    ErlNifEnv *env,
    ERL_NIF_TERM map,
    const r_path_seg_t *seg,
    int64_t *rem,
    ERL_NIF_TERM *out_val
) {
    size_t msz = 0;
    if (!enif_get_map_size(env, map, &msz)) {
        if (!spend_work(rem, 1)) return EV_LIMIT;
        *out_val = MISSING_TERM;
        return EV_PASS;
    }
    if (!spend_work(rem, (int64_t)msz + 1)) return EV_LIMIT;

    ERL_NIF_TERM v;
    if (enif_get_map_value(env, map, seg->bin_key, &v)) {
        *out_val = v;
        return EV_PASS;
    }
    if (seg->atom_key != 0) {
        if (enif_get_map_value(env, map, seg->atom_key, &v)) {
            *out_val = v;
            return EV_PASS;
        }
    } else {
        ERL_NIF_TERM atom_k;
        if (enif_make_existing_atom_len(env, (const char *)seg->bytes, seg->len, &atom_k, ERL_NIF_UTF8)) {
            if (enif_get_map_value(env, map, atom_k, &v)) {
                *out_val = v;
                return EV_PASS;
            }
        }
    }
    *out_val = MISSING_TERM;
    return EV_PASS;
}

static inline int fetch_path_c(
    ErlNifEnv *env,
    ERL_NIF_TERM root,
    const r_path_t *path,
    int64_t *rem,
    ERL_NIF_TERM *out_val
) {
    ERL_NIF_TERM cur = root;
    for (uint32_t i = 0; i < path->len; i++) {
        int rc = fetch_seg_c(env, cur, &path->segs[i], rem, &cur);
        if (rc != EV_PASS) return rc;
        if (cur == MISSING_TERM) {
            *out_val = MISSING_TERM;
            return EV_PASS;
        }
    }
    *out_val = cur;
    return EV_PASS;
}

static int put_path_c(
    ErlNifEnv *env,
    ERL_NIF_TERM map,
    const r_path_t *path,
    uint32_t idx,
    ERL_NIF_TERM new_val,
    int64_t *rem,
    ERL_NIF_TERM *out_map
) {
    if (!enif_is_map(env, map)) {
        *out_map = map;
        return EV_PASS;
    }
    size_t msz = 0;
    enif_get_map_size(env, map, &msz);
    if (!spend_work(rem, (int64_t)msz + 1)) return EV_LIMIT;

    const r_path_seg_t *seg = &path->segs[idx];
    ERL_NIF_TERM existing_val;
    ERL_NIF_TERM key_to_put = 0;
    int has_existing = 0;

    if (enif_get_map_value(env, map, seg->bin_key, &existing_val)) {
        has_existing = 1;
        unsigned char *dst = enif_make_new_binary(env, seg->len, &key_to_put);
        if (seg->len) memcpy(dst, seg->bytes, seg->len);
    } else {
        ERL_NIF_TERM atom_k = seg->atom_key;
        if (atom_k == 0) {
            if (!enif_make_existing_atom_len(env, (const char *)seg->bytes, seg->len, &atom_k, ERL_NIF_UTF8)) {
                atom_k = 0;
            }
        }
        if (atom_k != 0 && enif_get_map_value(env, map, atom_k, &existing_val)) {
            has_existing = 1;
            key_to_put = atom_k;
        } else {
            unsigned char *dst = enif_make_new_binary(env, seg->len, &key_to_put);
            if (seg->len) memcpy(dst, seg->bytes, seg->len);
        }
    }

    if (idx + 1 == path->len) {
        if (!enif_make_map_put(env, map, key_to_put, new_val, out_map)) return EV_FALLBACK;
        return EV_PASS;
    }

    ERL_NIF_TERM child = has_existing ? existing_val : enif_make_new_map(env);
    ERL_NIF_TERM updated_child;
    int rc = put_path_c(env, child, path, idx + 1, new_val, rem, &updated_child);
    if (rc != EV_PASS) return rc;
    if (!enif_make_map_put(env, map, key_to_put, updated_child, out_map)) return EV_FALLBACK;
    return EV_PASS;
}

/* ---- Preflight ---- */

static inline int preflight_decimal_c(ErlNifEnv *env, ERL_NIF_TERM val, int64_t *rem) {
    ErlNifSInt64 iv;
    ErlNifBinary bin;
    if (val == MISSING_TERM) return EV_PASS;
    if (enif_get_int64(env, val, &iv)) {
        return spend_work(rem, 1 + int64_digits((int64_t)iv)) ? EV_PASS : EV_LIMIT;
    }
    if (enif_inspect_binary(env, val, &bin)) {
        if (bin.size > RULES_MAX_BYTES) return EV_LIMIT;
        if (!spend_work(rem, (int64_t)bin.size)) return EV_LIMIT;
        size_t total_d = 0, sig_d = 0, scale = 0;
        int neg = 0;
        if (scan_dec_syntax(bin.data, bin.size, &total_d, &sig_d, &scale, &neg)) {
            if (total_d > RULES_MAX_DIGITS) return EV_LIMIT;
            int64_t dec_size = (scale > 0)
                ? ((int64_t)(sig_d > (1 + scale) ? sig_d : (1 + scale)) + 2)
                : (int64_t)sig_d;
            if (dec_size + neg > RULES_MAX_BYTES) return EV_LIMIT;
            if (!spend_work(rem, (int64_t)sig_d + dec_size)) return EV_LIMIT;
        }
        return EV_PASS;
    }
    if (enif_is_map(env, val)) {
        ERL_NIF_TERM st;
        if (enif_get_map_value(env, val, ATOM_STRUCT, &st) && enif_is_identical(st, ATOM_DECIMAL)) {
            return EV_FALLBACK;
        }
        return EV_PASS;
    }
    if (enif_is_number(env, val)) {
        double dv;
        if (enif_get_double(env, val, &dv)) return EV_PASS;
        return EV_FALLBACK;
    }
    return EV_PASS;
}

static int is_exact_numeric_term(ErlNifEnv *env, ERL_NIF_TERM val) {
    ErlNifSInt64 iv;
    ErlNifBinary bin;
    if (val == MISSING_TERM) return 0;
    if (enif_get_int64(env, val, &iv)) return 1;
    if (enif_inspect_binary(env, val, &bin)) {
        size_t td, sd, sc;
        int neg;
        return scan_dec_syntax(bin.data, bin.size, &td, &sd, &sc, &neg);
    }
    if (enif_is_map(env, val)) {
        ERL_NIF_TERM st;
        if (enif_get_map_value(env, val, ATOM_STRUCT, &st) && enif_is_identical(st, ATOM_DECIMAL)) return 1;
        return 0;
    }
    if (enif_is_number(env, val)) {
        double dv;
        return !enif_get_double(env, val, &dv);
    }
    return 0;
}

static int preflight_node_full(ErlNifEnv *env, const rules_group_t *g, uint32_t idx, ERL_NIF_TERM val, ERL_NIF_TERM root, eval_ctx_t *ctx, int64_t *rem);

static int preflight_deep_c(ErlNifEnv *env, const rules_group_t *g, uint32_t idx, ERL_NIF_TERM val, ERL_NIF_TERM root, eval_ctx_t *ctx, int64_t *rem) {
    const r_node_t *n = &g->nodes[idx];
    switch (n->op) {
        case OP_ALL:
        case OP_ANY:
            for (uint32_t i = 0; i < n->u.combo.count; i++) {
                int rc = preflight_deep_c(env, g, n->u.combo.kids[i], val, root, ctx, rem);
                if (rc != EV_PASS) return rc;
            }
            return EV_PASS;
        case OP_NOT:
            return preflight_deep_c(env, g, n->u.not_op.kid_idx, val, root, ctx, rem);
        case OP_PATH_TEST: {
            ERL_NIF_TERM rel;
            int rc = fetch_path_c(env, root, &n->u.path_test.path, rem, &rel);
            if (rc != EV_PASS) return rc;
            return preflight_node_full(env, g, n->u.path_test.nested_idx, rel, root, ctx, rem);
        }
        case OP_COLL_SUM: {
            if (val != MISSING_TERM && enif_is_list(env, val)) {
                ERL_NIF_TERM h, t = val;
                int can_cache = (ctx != NULL && ctx->sum_cache_count < 4);
                dec128_t total;
                total.coef = 0;
                total.scale = 0;
                total.is_small_int = 1;
                total.cost = 1;
                int64_t ev_rem = RULES_WORK_BUDGET;

                while (enif_get_list_cell(env, t, &h, &t)) {
                    ERL_NIF_TERM rv;
                    int64_t rb = *rem;
                    int rc = fetch_path_c(env, h, &n->u.coll_sum.path, rem, &rv);
                    if (rc != EV_PASS) return rc;
                    int64_t fetch_c = rb - *rem;

                    if (can_cache) {
                        if (rv == MISSING_TERM || !spend_work(&ev_rem, fetch_c)) {
                            can_cache = 0;
                            rc = preflight_decimal_c(env, rv, rem);
                            if (rc != EV_PASS) return rc;
                            continue;
                        }
                        ErlNifSInt64 iv;
                        ErlNifBinary bin;
                        if (enif_get_int64(env, rv, &iv)) {
                            int64_t d = int64_digits((int64_t)iv);
                            if (!spend_work(rem, 1 + d)) return EV_LIMIT;
                            dec128_t item_d;
                            item_d.coef = (i128_t)iv;
                            item_d.scale = 0;
                            item_d.is_small_int = ((int64_t)iv >= -RULES_MAX_SMALL_I && (int64_t)iv <= RULES_MAX_SMALL_I) ? 1 : 0;
                            item_d.cost = d;
                            int64_t ev_d = item_d.is_small_int ? (1 + d) : (1 + 2 * d);
                            dec128_t next_t;
                            if (!spend_work(&ev_rem, ev_d) ||
                                add_dec128(&total, &item_d, &ev_rem, &next_t) != EV_PASS) {
                                can_cache = 0;
                            } else {
                                total = next_t;
                            }
                            continue;
                        }
                        if (enif_inspect_binary(env, rv, &bin)) {
                            if (bin.size > RULES_MAX_BYTES) return EV_LIMIT;
                            if (!spend_work(rem, (int64_t)bin.size)) return EV_LIMIT;
                            dec128_t item_d;
                            int64_t sig_d = 0;
                            int prc = parse_dec128_bytes(bin.data, bin.size, &item_d, &sig_d);
                            if (prc == 1) {
                                if (!spend_work(rem, sig_d + item_d.cost)) return EV_LIMIT;
                                int64_t ev_charge = (int64_t)bin.size + (item_d.is_small_int ? item_d.cost : (sig_d + item_d.cost));
                                dec128_t next_t;
                                if (!spend_work(&ev_rem, ev_charge) ||
                                    add_dec128(&total, &item_d, &ev_rem, &next_t) != EV_PASS) {
                                    can_cache = 0;
                                } else {
                                    total = next_t;
                                }
                                continue;
                            }
                            if (prc == -1) return EV_LIMIT;
                            can_cache = 0;
                            if (prc == -2) {
                                /* Fallback to scan_dec_syntax for >38-digit preflight cost */
                                size_t total_d = 0, s_d = 0, sc = 0;
                                int neg = 0;
                                if (scan_dec_syntax(bin.data, bin.size, &total_d, &s_d, &sc, &neg)) {
                                    if (total_d > RULES_MAX_DIGITS) return EV_LIMIT;
                                    int64_t dec_size = (sc > 0)
                                        ? ((int64_t)(s_d > (1 + sc) ? s_d : (1 + sc)) + 2)
                                        : (int64_t)s_d;
                                    if (dec_size + neg > RULES_MAX_BYTES) return EV_LIMIT;
                                    if (!spend_work(rem, (int64_t)s_d + dec_size)) return EV_LIMIT;
                                }
                            }
                            continue;
                        }
                        can_cache = 0;
                    }
                    rc = preflight_decimal_c(env, rv, rem);
                    if (rc != EV_PASS) return rc;
                }
                if (can_cache && enif_is_empty_list(env, t)) {
                    coll_sum_cache_t *sc_entry = &ctx->sum_cache[ctx->sum_cache_count++];
                    sc_entry->node_idx = idx;
                    sc_entry->val = val;
                    sc_entry->eval_cost = RULES_WORK_BUDGET - ev_rem;
                    sc_entry->total = total;
                }
            }
            return EV_PASS;
        }
        case OP_COMPARE_PATH: {
            ERL_NIF_TERM rel;
            int rc = fetch_path_c(env, root, &n->u.cmp_path.path, rem, &rel);
            if (rc != EV_PASS) return rc;
            int64_t rel_tc = 0;
            rc = compute_consumed_text_c(env, rel, &rel_tc);
            if (rc != EV_PASS) return rc;
            if (!spend_work(rem, rel_tc)) return EV_LIMIT;
            if (n->u.cmp_path.cmp >= PCMP_GT &&
                is_exact_numeric_term(env, val) &&
                is_exact_numeric_term(env, rel)) {
                rc = preflight_decimal_c(env, val, rem);
                if (rc != EV_PASS) return rc;
                return preflight_decimal_c(env, rel, rem);
            }
            return EV_PASS;
        }
        default:
            return EV_PASS;
    }
}

static int preflight_node_full(ErlNifEnv *env, const rules_group_t *g, uint32_t idx, ERL_NIF_TERM val, ERL_NIF_TERM root, eval_ctx_t *ctx, int64_t *rem) {
    const r_node_t *n = &g->nodes[idx];
    if (!spend_work(rem, 1)) return EV_LIMIT;
    int64_t tc = 0;
    int rc = compute_consumed_text_c(env, val, &tc);
    if (rc != EV_PASS) return rc;
    if (!spend_work(rem, tc)) return EV_LIMIT;

    switch (n->op) {
        case OP_ALL:
        case OP_ANY:
            for (uint32_t i = 0; i < n->u.combo.count; i++) {
                rc = preflight_node_full(env, g, n->u.combo.kids[i], val, root, ctx, rem);
                if (rc != EV_PASS) return rc;
            }
            return EV_PASS;
        case OP_NOT:
            return preflight_node_full(env, g, n->u.not_op.kid_idx, val, root, ctx, rem);
        case OP_PATH_TEST:
        case OP_COLL_SUM:
        case OP_COMPARE_PATH:
            return preflight_deep_c(env, g, idx, val, root, ctx, rem);
        case OP_NUM_CMP:
        case OP_NUM_RANGE:
        case OP_NUM_INTEGER:
        case OP_NUM_MULTIPLE_OF:
            return preflight_decimal_c(env, val, rem);
        case OP_TYPE_IS:
            if (n->u.type_kind == TYPE_DECIMAL) return preflight_decimal_c(env, val, rem);
            return EV_PASS;
        case OP_TEXT_PATTERN: {
            ErlNifBinary bin;
            if (val != MISSING_TERM && enif_inspect_binary(env, val, &bin)) {
                if (bin.size > RULES_MAX_BYTES) return EV_LIMIT;
                if (!spend_work(rem, (int64_t)bin.size)) return EV_LIMIT;
            }
            return EV_PASS;
        }
        default:
            return EV_PASS;
    }
}

static inline int preflight_with_meta_c(
    ErlNifEnv *env,
    const rules_group_t *g,
    uint32_t node_idx,
    const r_pf_meta_t *pf,
    ERL_NIF_TERM val,
    int64_t text_cost,
    ERL_NIF_TERM root,
    eval_ctx_t *ctx,
    int64_t *rem
) {
    if (!spend_work(rem, pf->nodes + text_cost * pf->nodes)) return EV_LIMIT;
    if (pf->pats > 0 && val != MISSING_TERM) {
        ErlNifBinary bin;
        if (enif_inspect_binary(env, val, &bin)) {
            if (!spend_work(rem, (int64_t)bin.size * pf->pats)) return EV_LIMIT;
        }
    }
    if (pf->decs > 0) {
        int64_t rem_before = *rem;
        int rc = preflight_decimal_c(env, val, rem);
        if (rc != EV_PASS) return rc;
        if (pf->decs > 1) {
            int64_t dc = rem_before - *rem;
            if (!spend_work(rem, dc * (pf->decs - 1))) return EV_LIMIT;
        }
    }
    if (pf->deep) {
        return preflight_deep_c(env, g, node_idx, val, root, ctx, rem);
    }
    return EV_PASS;
}

/* ---- Normalizer Execution ---- */

#define NORM_RES_OK       0
#define NORM_RES_LIMIT    1
#define NORM_RES_FAILED   2
#define NORM_RES_NEED_NFC 3

typedef struct {
    int status;
    const char *err_msg;
    ERL_NIF_TERM need_nfc_term;
} norm_loc_res_t;

static int run_normalizer_c(
    ErlNifEnv *env,
    const r_norm_loc_t *loc,
    ERL_NIF_TERM orig_val,
    ERL_NIF_TERM nfc_cache,
    int64_t *rem,
    ERL_NIF_TERM *out_val,
    int *out_changed,
    norm_loc_res_t *res
) {
    res->status = NORM_RES_OK;
    res->err_msg = NULL;
    res->need_nfc_term = 0;
    *out_changed = 0;
    *out_val = orig_val;

    if (loc->artifact_cost < 0) {
        *rem = -1;
        res->status = NORM_RES_LIMIT;
        return NORM_RES_LIMIT;
    }
    if (!spend_work(rem, loc->artifact_cost)) {
        *rem = -1;
        res->status = NORM_RES_LIMIT;
        return NORM_RES_LIMIT;
    }

    ErlNifBinary bin;
    if (!enif_inspect_binary(env, orig_val, &bin)) {
        /* Non-binary: first step fails with "text normalizer requires text" */
        if (loc->step_count > 0) {
            if (!spend_work(rem, 1)) {
                res->status = NORM_RES_LIMIT;
                return NORM_RES_LIMIT;
            }
            res->status = NORM_RES_FAILED;
            res->err_msg = "text normalizer requires text";
            return NORM_RES_FAILED;
        }
        return NORM_RES_OK;
    }

    uint8_t stack_buf[RULES_MAX_TEXT];
    const uint8_t *cur = bin.data;
    size_t cur_len = bin.size;
    int changed = 0;
    int is_nil = 0;

    for (uint32_t s = 0; s < loc->step_count; s++) {
        if (is_nil) break;
        if (!spend_work(rem, 1)) {
            res->status = NORM_RES_LIMIT;
            return NORM_RES_LIMIT;
        }
        switch (loc->steps[s]) {
            case NORM_TRIM: {
                size_t l = 0, r = cur_len;
                while (l < r) {
                    uint8_t b = cur[l];
                    if (b == ' ' || (b >= '\t' && b <= '\r')) l++;
                    else break;
                }
                while (r > l) {
                    uint8_t b = cur[r - 1];
                    if (b == ' ' || (b >= '\t' && b <= '\r')) r--;
                    else break;
                }
                if (l > 0 || r < cur_len) {
                    cur += l;
                    cur_len = r - l;
                    changed = 1;
                }
                break;
            }
            case NORM_UPPERCASE: {
                int needs_conv = 0;
                for (size_t i = 0; i < cur_len; i++) {
                    uint8_t b = cur[i];
                    if (b >= 0x80) {
                        res->status = NORM_RES_FAILED;
                        res->err_msg = "ascii_v1 normalizer requires ASCII text";
                        return NORM_RES_FAILED;
                    }
                    if (b >= 'a' && b <= 'z') needs_conv = 1;
                }
                if (needs_conv) {
                    if (cur_len > RULES_MAX_TEXT) {
                        res->status = NORM_RES_LIMIT;
                        return NORM_RES_LIMIT;
                    }
                    for (size_t i = 0; i < cur_len; i++) {
                        uint8_t b = cur[i];
                        stack_buf[i] = (b >= 'a' && b <= 'z') ? (uint8_t)(b - 32) : b;
                    }
                    cur = stack_buf;
                    changed = 1;
                }
                break;
            }
            case NORM_LOWERCASE: {
                int needs_conv = 0;
                for (size_t i = 0; i < cur_len; i++) {
                    uint8_t b = cur[i];
                    if (b >= 0x80) {
                        res->status = NORM_RES_FAILED;
                        res->err_msg = "ascii_v1 normalizer requires ASCII text";
                        return NORM_RES_FAILED;
                    }
                    if (b >= 'A' && b <= 'Z') needs_conv = 1;
                }
                if (needs_conv) {
                    if (cur_len > RULES_MAX_TEXT) {
                        res->status = NORM_RES_LIMIT;
                        return NORM_RES_LIMIT;
                    }
                    for (size_t i = 0; i < cur_len; i++) {
                        uint8_t b = cur[i];
                        stack_buf[i] = (b >= 'A' && b <= 'Z') ? (uint8_t)(b + 32) : b;
                    }
                    cur = stack_buf;
                    changed = 1;
                }
                break;
            }
            case NORM_LINE_ENDINGS: {
                const uint8_t *cr = (const uint8_t *)memchr(cur, '\r', cur_len);
                if (cr != NULL) {
                    if (cur_len > RULES_MAX_TEXT) {
                        res->status = NORM_RES_LIMIT;
                        return NORM_RES_LIMIT;
                    }
                    size_t w = 0;
                    for (size_t i = 0; i < cur_len; i++) {
                        if (cur[i] == '\r') {
                            stack_buf[w++] = '\n';
                            if (i + 1 < cur_len && cur[i + 1] == '\n') i++;
                        } else {
                            stack_buf[w++] = cur[i];
                        }
                    }
                    cur = stack_buf;
                    cur_len = w;
                    changed = 1;
                }
                break;
            }
            case NORM_EMPTY_TO_NULL: {
                if (cur_len == 0) {
                    is_nil = 1;
                    changed = 1;
                    if (!spend_work(rem, 1)) {
                        res->status = NORM_RES_LIMIT;
                        return NORM_RES_LIMIT;
                    }
                    *out_val = ATOM_NIL;
                    *out_changed = 1;
                    return NORM_RES_OK;
                }
                break;
            }
            case NORM_NFC: {
                if (!is_nfc_trivial_fast(cur, cur_len)) {
                    size_t fast_len = 0;
                    if (cur_len <= RULES_MAX_TEXT &&
                        try_nfc_latin_fast(cur, cur_len, stack_buf, &fast_len)) {
                        if (fast_len != cur_len ||
                            (cur != stack_buf && fast_len > 0 && memcmp(stack_buf, cur, fast_len) != 0)) {
                            cur = stack_buf;
                            cur_len = fast_len;
                            changed = 1;
                        } else {
                            cur = stack_buf;
                            cur_len = fast_len;
                        }
                        break;
                    }
                    ERL_NIF_TERM key_term = 0;
                    ERL_NIF_TERM cached = 0;
                    int found = 0;
                    const ERL_NIF_TERM *ctup;
                    int carity = 0;
                    if (enif_get_tuple(env, nfc_cache, &carity, &ctup) && carity == 2) {
                        ErlNifBinary kb;
                        if (enif_inspect_binary(env, ctup[0], &kb) &&
                            kb.size == cur_len && (cur_len == 0 || memcmp(kb.data, cur, cur_len) == 0)) {
                            cached = ctup[1];
                            found = 1;
                        }
                    } else if (enif_is_map(env, nfc_cache)) {
                        if (!changed && cur == bin.data && cur_len == bin.size) {
                            key_term = orig_val;
                        } else {
                            unsigned char *dst = enif_make_new_binary(env, cur_len, &key_term);
                            if (cur_len) memcpy(dst, cur, cur_len);
                        }
                        if (enif_get_map_value(env, nfc_cache, key_term, &cached)) {
                            found = 1;
                        }
                    }
                    if (found) {
                        if (enif_is_identical(cached, R_ATOM_ERROR)) {
                            res->status = NORM_RES_FAILED;
                            res->err_msg = "normalizer failed safely";
                            return NORM_RES_FAILED;
                        }
                        ErlNifBinary nfc_b;
                        if (!enif_inspect_binary(env, cached, &nfc_b)) {
                            res->status = NORM_RES_FAILED;
                            res->err_msg = "normalizer failed safely";
                            return NORM_RES_FAILED;
                        }
                        if (nfc_b.size > RULES_MAX_TEXT) {
                            *rem = -1;
                            res->status = NORM_RES_LIMIT;
                            return NORM_RES_LIMIT;
                        }
                        if (nfc_b.size != cur_len || (cur_len && memcmp(nfc_b.data, cur, cur_len) != 0)) {
                            if (nfc_b.size) memcpy(stack_buf, nfc_b.data, nfc_b.size);
                            cur = stack_buf;
                            cur_len = nfc_b.size;
                            changed = 1;
                        }
                    } else {
                        if (key_term == 0) {
                            if (!changed && cur == bin.data && cur_len == bin.size) {
                                key_term = orig_val;
                            } else {
                                unsigned char *dst = enif_make_new_binary(env, cur_len, &key_term);
                                if (cur_len) memcpy(dst, cur, cur_len);
                            }
                        }
                        res->status = NORM_RES_NEED_NFC;
                        res->need_nfc_term = key_term;
                        return NORM_RES_NEED_NFC;
                    }
                }
                break;
            }
            default:
                res->status = NORM_RES_FAILED;
                res->err_msg = "text normalizer requires text";
                return NORM_RES_FAILED;
        }
        if (cur_len > RULES_MAX_TEXT) {
            *rem = -1;
            res->status = NORM_RES_LIMIT;
            return NORM_RES_LIMIT;
        }
        if (!spend_work(rem, 1 + (int64_t)cur_len)) {
            *rem = -1;
            res->status = NORM_RES_LIMIT;
            return NORM_RES_LIMIT;
        }
    }

    if (changed) {
        if (cur_len == bin.size && (cur_len == 0 || memcmp(cur, bin.data, cur_len) == 0)) {
            *out_val = orig_val;
            *out_changed = 0;
        } else {
            ERL_NIF_TERM new_bin;
            unsigned char *dst = enif_make_new_binary(env, cur_len, &new_bin);
            if (cur_len) memcpy(dst, cur, cur_len);
            *out_val = new_bin;
            *out_changed = 1;
        }
    }
    return NORM_RES_OK;
}

/* ---- Node Evaluation ---- */

static inline int check_bounds_i64(int64_t actual, int has_ex, int64_t ex, int has_mn, int64_t mn, int has_mx, int64_t mx) {
    if (has_ex) return actual == ex;
    if (has_mn && actual < mn) return 0;
    if (has_mx && actual > mx) return 0;
    return 1;
}

static inline int run_dfa_c(const r_node_t *n, const uint8_t *s, size_t len) {
    const uint8_t *dfa = n->u.pattern.dfa;
    const uint8_t *acc = n->u.pattern.accept;
    uint8_t state = 0;

    if (n->u.pattern.is_search) {
        if (acc[0] == 1) return 1;
        size_t i = 0;
        while (i < len) {
            uint8_t b = s[i];
            uint8_t sym;
            if (b < 0x80) {
                sym = b;
                i++;
            } else {
                sym = 128;
                if (b < 0xE0) i += 2;
                else if (b < 0xF0) i += 3;
                else i += 4;
                if (i > len) return 0;
            }
            state = dfa[(size_t)state * 129 + sym];
            if (state >= n->u.pattern.dfa_states) return 0;
            if (acc[state] == 1) return 1;
        }
        return acc[state] == 1;
    } else {
        size_t i = 0;
        while (i < len) {
            uint8_t b = s[i];
            uint8_t sym;
            if (b < 0x80) {
                sym = b;
                i++;
            } else {
                sym = 128;
                if (b < 0xE0) i += 2;
                else if (b < 0xF0) i += 3;
                else i += 4;
                if (i > len) return 0;
            }
            state = dfa[(size_t)state * 129 + sym];
            if (state == 255) return 0;
        }
        return acc[state] == 1;
    }
}

static inline int scalar_eq_term(ErlNifEnv *env, ERL_NIF_TERM val, const r_scalar_t *exp) {
    switch (exp->kind) {
        case SCALAR_NIL:
            return enif_is_identical(val, ATOM_NIL);
        case SCALAR_BOOL:
            return enif_is_identical(val, exp->ival ? ATOM_TRUE : ATOM_FALSE);
        case SCALAR_INT: {
            ErlNifSInt64 iv;
            return enif_get_int64(env, val, &iv) && (int64_t)iv == exp->ival;
        }
        case SCALAR_BIN: {
            ErlNifBinary bin;
            return enif_inspect_binary(env, val, &bin) &&
                   bin.size == exp->len &&
                   (bin.size == 0 || memcmp(bin.data, exp->bytes, bin.size) == 0);
        }
        default:
            return 0;
    }
}

#define SCALAR_TERM 4

/* Lightweight runtime scalar/JSON view for unique_by hashing & equality */
typedef struct {
    uint8_t kind;
    int64_t ival;
    const uint8_t *ptr;
    size_t len;
    ERL_NIF_TERM term;
} rt_scalar_t;

static inline uint64_t hash_bytes_fast(uint64_t h, const uint8_t *ptr, size_t len) {
    h ^= (uint64_t)len;
    h *= 0x100000001b3ULL;
    size_t i = 0;
    while (i + 8 <= len) {
        uint64_t w;
        memcpy(&w, ptr + i, 8);
        h ^= w;
        h *= 0x100000001b3ULL;
        i += 8;
    }
    while (i < len) {
        h ^= ptr[i++];
        h *= 0x100000001b3ULL;
    }
    return h;
}

static uint64_t hash_json_term(ErlNifEnv *env, ERL_NIF_TERM term, int depth, int *ok) {
    ErlNifBinary bin;
    ErlNifSInt64 iv;
    if (depth > 16) { *ok = 0; return 0; }
    if (enif_inspect_binary(env, term, &bin)) {
        return hash_bytes_fast(0xcbf29ce484222325ULL ^ SCALAR_BIN, bin.data, bin.size);
    }
    if (enif_get_int64(env, term, &iv)) {
        return (0xcbf29ce484222325ULL ^ SCALAR_INT ^ (uint64_t)iv) * 0x100000001b3ULL;
    }
    if (enif_is_identical(term, ATOM_TRUE)) return 0x9e3779b97f4a7c15ULL;
    if (enif_is_identical(term, ATOM_FALSE)) return 0x517cc1b727220a95ULL;
    if (enif_is_identical(term, ATOM_NIL)) return 0x123456789abcdef0ULL;
    if (enif_is_list(env, term)) {
        uint64_t h = 0x243f6a8885a308d3ULL;
        ERL_NIF_TERM head, tail = term;
        while (enif_get_list_cell(env, tail, &head, &tail)) {
            uint64_t ch = hash_json_term(env, head, depth + 1, ok);
            if (!*ok) return 0;
            h ^= ch;
            h *= 0x100000001b3ULL;
        }
        if (!enif_is_empty_list(env, tail)) { *ok = 0; return 0; }
        return h;
    }
    size_t msz = 0;
    if (enif_get_map_size(env, term, &msz)) {
        ErlNifMapIterator iter;
        ERL_NIF_TERM k, v;
        if (!enif_map_iterator_create(env, term, &iter, ERL_NIF_MAP_ITERATOR_FIRST)) { *ok = 0; return 0; }
        uint64_t h = 0x13198a2e03707344ULL ^ (uint64_t)msz;
        while (enif_map_iterator_get_pair(env, &iter, &k, &v)) {
            ErlNifBinary kb;
            uint64_t kh;
            if (enif_inspect_binary(env, k, &kb)) {
                kh = hash_bytes_fast(0xcbf29ce484222325ULL, kb.data, kb.size);
            } else if (enif_is_atom(env, k)) {
                if (enif_is_identical(k, ATOM_STRUCT)) {
                    enif_map_iterator_destroy(env, &iter);
                    *ok = 0;
                    return 0;
                }
                char abuf[256];
                int alen = enif_get_atom(env, k, abuf, sizeof(abuf), ERL_NIF_UTF8);
                if (alen <= 0) {
                    enif_map_iterator_destroy(env, &iter);
                    *ok = 0;
                    return 0;
                }
                kh = hash_bytes_fast(0xcbf29ce484222325ULL, (const uint8_t *)abuf, (size_t)(alen - 1));
            } else {
                enif_map_iterator_destroy(env, &iter);
                *ok = 0;
                return 0;
            }
            uint64_t vh = hash_json_term(env, v, depth + 1, ok);
            if (!*ok) {
                enif_map_iterator_destroy(env, &iter);
                return 0;
            }
            /* Order-independent combination of map entries */
            h ^= (kh * 0x9e3779b97f4a7c15ULL) ^ (vh + 0x9e3779b97f4a7c15ULL + (kh << 6) + (kh >> 2));
            enif_map_iterator_next(env, &iter);
        }
        enif_map_iterator_destroy(env, &iter);
        return h;
    }
    *ok = 0;
    return 0;
}

static int eq_json_term(ErlNifEnv *env, ERL_NIF_TERM a, ERL_NIF_TERM b, int depth) {
    if (enif_is_identical(a, b)) return 1;
    if (depth > 16) return 0;
    ErlNifBinary ba, bb;
    if (enif_inspect_binary(env, a, &ba)) {
        return enif_inspect_binary(env, b, &bb) && ba.size == bb.size &&
               (ba.size == 0 || memcmp(ba.data, bb.data, ba.size) == 0);
    }
    ErlNifSInt64 ia, ib;
    if (enif_get_int64(env, a, &ia)) {
        return enif_get_int64(env, b, &ib) && ia == ib;
    }
    if (enif_is_list(env, a)) {
        if (!enif_is_list(env, b)) return 0;
        ERL_NIF_TERM ha, ta = a, hb, tb = b;
        while (enif_get_list_cell(env, ta, &ha, &ta)) {
            if (!enif_get_list_cell(env, tb, &hb, &tb)) return 0;
            if (!eq_json_term(env, ha, hb, depth + 1)) return 0;
        }
        return enif_is_empty_list(env, ta) && enif_is_empty_list(env, tb);
    }
    size_t sa = 0, sb = 0;
    if (enif_get_map_size(env, a, &sa)) {
        if (!enif_get_map_size(env, b, &sb) || sa != sb) return 0;
        ErlNifMapIterator iter;
        ERL_NIF_TERM k, va, vb;
        if (!enif_map_iterator_create(env, a, &iter, ERL_NIF_MAP_ITERATOR_FIRST)) return 0;
        int same = 1;
        while (enif_map_iterator_get_pair(env, &iter, &k, &va)) {
            if (!enif_get_map_value(env, b, k, &vb)) {
                /* Try atom<->binary equivalent key */
                ErlNifBinary kb;
                int matched = 0;
                if (enif_inspect_binary(env, k, &kb)) {
                    ERL_NIF_TERM ak;
                    if (enif_make_existing_atom_len(env, (const char *)kb.data, kb.size, &ak, ERL_NIF_UTF8) &&
                        enif_get_map_value(env, b, ak, &vb)) {
                        matched = 1;
                    }
                } else if (enif_is_atom(env, k)) {
                    char abuf[256];
                    int alen = enif_get_atom(env, k, abuf, sizeof(abuf), ERL_NIF_UTF8);
                    if (alen > 0) {
                        ERL_NIF_TERM bk;
                        unsigned char *dst = enif_make_new_binary(env, (size_t)(alen - 1), &bk);
                        if (alen > 1) memcpy(dst, abuf, (size_t)(alen - 1));
                        if (enif_get_map_value(env, b, bk, &vb)) {
                            matched = 1;
                        }
                    }
                }
                if (!matched) { same = 0; break; }
            }
            if (!eq_json_term(env, va, vb, depth + 1)) { same = 0; break; }
            enif_map_iterator_next(env, &iter);
        }
        enif_map_iterator_destroy(env, &iter);
        return same;
    }
    return 0;
}

static inline int extract_rt_scalar(ErlNifEnv *env, ERL_NIF_TERM val, rt_scalar_t *out) {
    ErlNifBinary bin;
    ErlNifSInt64 iv;
    if (enif_inspect_binary(env, val, &bin)) {
        out->kind = SCALAR_BIN;
        out->ptr = bin.data;
        out->len = bin.size;
        out->ival = 0;
        out->term = val;
        return 1;
    }
    if (enif_get_int64(env, val, &iv)) {
        out->kind = SCALAR_INT;
        out->ival = (int64_t)iv;
        out->ptr = NULL;
        out->len = 0;
        out->term = val;
        return 1;
    }
    if (enif_is_identical(val, ATOM_TRUE)) {
        out->kind = SCALAR_BOOL;
        out->ival = 1;
        out->ptr = NULL;
        out->len = 0;
        out->term = val;
        return 1;
    }
    if (enif_is_identical(val, ATOM_FALSE)) {
        out->kind = SCALAR_BOOL;
        out->ival = 0;
        out->ptr = NULL;
        out->len = 0;
        out->term = val;
        return 1;
    }
    if (enif_is_identical(val, ATOM_NIL)) {
        out->kind = SCALAR_NIL;
        out->ival = 0;
        out->ptr = NULL;
        out->len = 0;
        out->term = val;
        return 1;
    }
    return 0;
}

static inline int extract_rt_unique_key(ErlNifEnv *env, ERL_NIF_TERM val, rt_scalar_t *out) {
    if (extract_rt_scalar(env, val, out)) return 1;
    if (enif_is_map(env, val) || enif_is_list(env, val)) {
        int ok = 1;
        uint64_t h = hash_json_term(env, val, 0, &ok);
        if (!ok) return 0;
        out->kind = SCALAR_TERM;
        out->ival = (int64_t)h;
        out->ptr = NULL;
        out->len = 0;
        out->term = val;
        return 1;
    }
    return 0;
}

static inline uint64_t hash_rt_scalar(uint64_t h, const rt_scalar_t *s) {
    h ^= (uint64_t)s->kind + 0x9e3779b97f4a7c15ULL;
    h *= 0x100000001b3ULL;
    if (s->kind == SCALAR_BIN) {
        return hash_bytes_fast(h, s->ptr, s->len);
    } else if (s->kind == SCALAR_INT || s->kind == SCALAR_BOOL || s->kind == SCALAR_TERM) {
        h ^= (uint64_t)s->ival;
        h *= 0x100000001b3ULL;
    }
    return h;
}

static inline int eq_rt_scalar(ErlNifEnv *env, const rt_scalar_t *a, const rt_scalar_t *b) {
    if (a->kind != b->kind) return 0;
    if (a->kind == SCALAR_BIN) {
        return a->len == b->len && (a->len == 0 || memcmp(a->ptr, b->ptr, a->len) == 0);
    }
    if (a->kind == SCALAR_INT || a->kind == SCALAR_BOOL) {
        return a->ival == b->ival;
    }
    if (a->kind == SCALAR_TERM) {
        return a->ival == b->ival && eq_json_term(env, a->term, b->term, 0);
    }
    return 1;
}

static int eval_unique_by_c(
    ErlNifEnv *env,
    const r_node_t *n,
    ERL_NIF_TERM list_val,
    const top_entry_t *top,
    uint32_t top_count,
    int64_t *rem,
    uint8_t *out_code
) {
    if (!enif_is_list(env, list_val)) {
        *out_code = CODE_INVALID_TYPE;
        return EV_FAIL;
    }
    if (n->u.unique_by.cost < 0) return EV_LIMIT;

    /* Pass 1: reuse top_entry_t check when available, else verify all items are non-struct maps */
    ERL_NIF_TERM h, t = list_val;
    uint32_t item_count = 0;
    int verified_plain = 0;
    for (uint32_t j = 0; j < top_count; j++) {
        if (enif_is_identical(list_val, top[j].val) && top[j].all_plain_maps) {
            item_count = top[j].list_len;
            verified_plain = 1;
            break;
        }
    }
    if (!verified_plain) {
        while (enif_get_list_cell(env, t, &h, &t)) {
            ERL_NIF_TERM st;
            if (!enif_is_map(env, h) || enif_get_map_value(env, h, ATOM_STRUCT, &st)) {
                *out_code = CODE_INVALID_COLLECTION_ITEM;
                return EV_FAIL;
            }
            item_count++;
        }
        if (!enif_is_empty_list(env, t)) return EV_FALLBACK;
    }

    if (!spend_work(rem, n->u.unique_by.cost)) return EV_LIMIT;
    if (item_count == 0) return EV_PASS;

    uint32_t pcnt = n->u.unique_by.path_count;
    const r_path_t *paths = n->u.unique_by.paths;

    if (item_count == 1) {
        ERL_NIF_TERM item0, rest;
        enif_get_list_cell(env, list_val, &item0, &rest);
        for (uint32_t p = 0; p < pcnt; p++) {
            ERL_NIF_TERM fv;
            int rc = fetch_path_c(env, item0, &paths[p], rem, &fv);
            if (rc != EV_PASS) return rc;
            if (fv == MISSING_TERM) {
                *out_code = CODE_MISSING_UNIQUE_FIELD;
                return EV_FAIL;
            }
        }
        return EV_PASS;
    }

    size_t total_keys = (size_t)item_count * (size_t)pcnt;
    uint32_t tbl_size = 16;
    while (tbl_size < item_count * 2) tbl_size <<= 1;

    rt_scalar_t stack_keys[256];
    uint32_t stack_tbl[256];
    rt_scalar_t *keys = (total_keys <= 256) ? stack_keys : (rt_scalar_t *)enif_alloc(total_keys * sizeof(rt_scalar_t));
    uint32_t *tbl = (tbl_size <= 256) ? stack_tbl : (uint32_t *)enif_alloc(tbl_size * sizeof(uint32_t));
    if (!keys || !tbl) {
        if (keys && keys != stack_keys) enif_free(keys);
        if (tbl && tbl != stack_tbl) enif_free(tbl);
        return EV_FALLBACK;
    }
    memset(tbl, 0, tbl_size * sizeof(uint32_t));
    uint32_t mask = tbl_size - 1;

    int dup_found = 0;
    int rc_final = EV_PASS;
    t = list_val;
    for (uint32_t i = 0; i < item_count; i++) {
        enif_get_list_cell(env, t, &h, &t);
        rt_scalar_t *row = &keys[(size_t)i * pcnt];
        uint64_t hash = 0xcbf29ce484222325ULL;
        for (uint32_t p = 0; p < pcnt; p++) {
            ERL_NIF_TERM fv;
            int rc = fetch_path_c(env, h, &paths[p], rem, &fv);
            if (rc != EV_PASS) {
                rc_final = rc;
                goto done;
            }
            if (fv == MISSING_TERM) {
                *out_code = CODE_MISSING_UNIQUE_FIELD;
                rc_final = EV_FAIL;
                goto done;
            }
            if (!extract_rt_unique_key(env, fv, &row[p])) {
                rc_final = EV_FALLBACK;
                goto done;
            }
            if (!dup_found) {
                hash = hash_rt_scalar(hash, &row[p]);
            }
        }
        if (!dup_found) {
            uint32_t slot = (uint32_t)hash & mask;
            while (1) {
                uint32_t entry = tbl[slot];
                if (entry == 0) {
                    tbl[slot] = i + 1;
                    break;
                }
                const rt_scalar_t *other = &keys[(size_t)(entry - 1) * pcnt];
                int same = 1;
                for (uint32_t p = 0; p < pcnt; p++) {
                    if (!eq_rt_scalar(env, &row[p], &other[p])) {
                        same = 0;
                        break;
                    }
                }
                if (same) {
                    dup_found = 1;
                    break;
                }
                slot = (slot + 1) & mask;
            }
        }
    }

    if (dup_found) {
        *out_code = CODE_DUPLICATE_COLLECTION_VAL;
        rc_final = EV_FAIL;
    }

done:
    if (keys != stack_keys) enif_free(keys);
    if (tbl != stack_tbl) enif_free(tbl);
    return rc_final;
}

static inline int nonblank_utf8_c(const uint8_t *s, size_t len) {
    size_t i = 0;
    while (i < len) {
        uint8_t b = s[i];
        if (b == ' ' || (b >= '\t' && b <= '\r')) {
            i++;
            continue;
        }
        if (b < 0x80) return 1;
        uint32_t cp = 0;
        size_t adv = 1;
        if (b < 0xE0) {
            if (i + 1 >= len) return 1;
            cp = ((uint32_t)(b & 0x1F) << 6) | (uint32_t)(s[i + 1] & 0x3F);
            adv = 2;
        } else if (b < 0xF0) {
            if (i + 2 >= len) return 1;
            cp = ((uint32_t)(b & 0x0F) << 12) | ((uint32_t)(s[i + 1] & 0x3F) << 6) | (uint32_t)(s[i + 2] & 0x3F);
            adv = 3;
        } else {
            if (i + 3 >= len) return 1;
            cp = ((uint32_t)(b & 0x07) << 18) | ((uint32_t)(s[i + 1] & 0x3F) << 12) | ((uint32_t)(s[i + 2] & 0x3F) << 6) | (uint32_t)(s[i + 3] & 0x3F);
            adv = 4;
        }
        if (cp == 0x0085 || cp == 0x00A0 || cp == 0x1680 ||
            (cp >= 0x2000 && cp <= 0x200A) || cp == 0x2028 ||
            cp == 0x2029 || cp == 0x202F || cp == 0x205F || cp == 0x3000) {
            i += adv;
            continue;
        }
        return 1;
    }
    return 0;
}

static int eval_node_c(
    ErlNifEnv *env,
    const rules_group_t *g,
    uint32_t idx,
    ERL_NIF_TERM val,
    ERL_NIF_TERM root,
    const eval_ctx_t *ctx,
    int64_t *rem,
    uint8_t *out_code
) {
    const r_node_t *n = &g->nodes[idx];

    switch (n->op) {
        case OP_PRESENCE_REQUIRED:
            if (val == MISSING_TERM) {
                *out_code = CODE_REQUIRED;
                return EV_FAIL;
            }
            return EV_PASS;
        case OP_PRESENCE_NON_NULL:
            if (val == MISSING_TERM || enif_is_identical(val, ATOM_NIL)) {
                *out_code = CODE_NULL;
                return EV_FAIL;
            }
            return EV_PASS;
        case OP_PRESENCE_ABSENT:
            if (val == MISSING_TERM) return EV_PASS;
            *out_code = CODE_FORBIDDEN;
            return EV_FAIL;
        case OP_ALL: {
            int has_err = 0, has_fail = 0;
            uint8_t err_code = 0, fail_code = 0;
            for (uint32_t i = 0; i < n->u.combo.count; i++) {
                if (!spend_work(rem, 1)) return EV_LIMIT;
                uint8_t c = 0;
                int rc = eval_node_c(env, g, n->u.combo.kids[i], val, root, ctx, rem, &c);
                if (rc == EV_LIMIT || rc == EV_FALLBACK) return rc;
                if (rc == EV_ERROR && !has_err) { has_err = 1; err_code = c; }
                else if (rc == EV_FAIL && !has_fail) { has_fail = 1; fail_code = c; }
            }
            if (has_err) { *out_code = err_code; return EV_ERROR; }
            if (has_fail) { *out_code = fail_code; return EV_FAIL; }
            return EV_PASS;
        }
        case OP_ANY: {
            int has_err = 0, any_passed = 0;
            uint8_t err_code = 0;
            for (uint32_t i = 0; i < n->u.combo.count; i++) {
                if (!spend_work(rem, 1)) return EV_LIMIT;
                uint8_t c = 0;
                int rc = eval_node_c(env, g, n->u.combo.kids[i], val, root, ctx, rem, &c);
                if (rc == EV_LIMIT || rc == EV_FALLBACK) return rc;
                if (rc == EV_PASS) any_passed = 1;
                else if (rc == EV_ERROR && !has_err) { has_err = 1; err_code = c; }
            }
            if (has_err) { *out_code = err_code; return EV_ERROR; }
            if (any_passed) return EV_PASS;
            *out_code = CODE_NO_RULE_MATCHED;
            return EV_FAIL;
        }
        case OP_NOT: {
            if (!spend_work(rem, 1)) return EV_LIMIT;
            uint8_t c = 0;
            int rc = eval_node_c(env, g, n->u.not_op.kid_idx, val, root, ctx, rem, &c);
            if (rc == EV_LIMIT || rc == EV_FALLBACK) return rc;
            if (rc == EV_ERROR) { *out_code = c; return EV_ERROR; }
            if (rc == EV_PASS) { *out_code = CODE_NEGATED_RULE_MATCHED; return EV_FAIL; }
            return EV_PASS;
        }
        case OP_PATH_TEST: {
            ERL_NIF_TERM rel;
            int rc = fetch_path_c(env, root, &n->u.path_test.path, rem, &rel);
            if (rc != EV_PASS) return rc;
            if (!spend_work(rem, 1)) return EV_LIMIT;
            return eval_node_c(env, g, n->u.path_test.nested_idx, rel, root, ctx, rem, out_code);
        }
        default:
            break;
    }

    if (val == MISSING_TERM) {
        *out_code = CODE_INVALID_TYPE;
        return EV_FAIL;
    }

    switch (n->op) {
        case OP_TYPE_IS: {
            int valid = 0;
            switch (n->u.type_kind) {
                case TYPE_TEXT:
                    valid = enif_is_binary(env, val);
                    break;
                case TYPE_INTEGER: {
                    ErlNifSInt64 iv;
                    if (enif_get_int64(env, val, &iv)) {
                        valid = 1;
                    } else if (enif_is_number(env, val)) {
                        double dv;
                        valid = !enif_get_double(env, val, &dv);
                    }
                    break;
                }
                case TYPE_BOOLEAN:
                    valid = enif_is_identical(val, ATOM_TRUE) || enif_is_identical(val, ATOM_FALSE);
                    break;
                case TYPE_COLLECTION:
                    valid = enif_is_list(env, val);
                    break;
                case TYPE_OBJECT: {
                    ERL_NIF_TERM st;
                    valid = enif_is_map(env, val) && !enif_get_map_value(env, val, ATOM_STRUCT, &st);
                    break;
                }
                case TYPE_DECIMAL: {
                    dec128_t d;
                    int rc = decode_term_dec128(env, val, rem, &d);
                    if (rc == EV_LIMIT || rc == EV_FALLBACK) return rc;
                    valid = (rc == EV_PASS);
                    break;
                }
            }
            if (valid) return EV_PASS;
            *out_code = CODE_INVALID_TYPE;
            return EV_FAIL;
        }
        case OP_TEXT_NONBLANK: {
            ErlNifBinary bin;
            if (!enif_inspect_binary(env, val, &bin)) {
                *out_code = CODE_INVALID_TYPE;
                return EV_FAIL;
            }
            if (nonblank_utf8_c(bin.data, bin.size)) return EV_PASS;
            *out_code = CODE_BLANK;
            return EV_FAIL;
        }
        case OP_TEXT_LENGTH: {
            ErlNifBinary bin;
            if (!enif_inspect_binary(env, val, &bin)) {
                *out_code = CODE_INVALID_TYPE;
                return EV_FAIL;
            }
            int64_t scalars = 0;
            for (size_t i = 0; i < bin.size; i++) {
                scalars += ((bin.data[i] & 0xC0) != 0x80);
            }
            if (check_bounds_i64(scalars, n->u.bounds.has_exact, n->u.bounds.exact,
                                 n->u.bounds.has_min, n->u.bounds.min_v,
                                 n->u.bounds.has_max, n->u.bounds.max_v)) {
                return EV_PASS;
            }
            *out_code = CODE_INVALID_TEXT_LENGTH;
            return EV_FAIL;
        }
        case OP_TEXT_PATTERN: {
            ErlNifBinary bin;
            if (!enif_inspect_binary(env, val, &bin)) {
                *out_code = CODE_INVALID_TYPE;
                return EV_FAIL;
            }
            if (bin.size > RULES_MAX_BYTES) return EV_LIMIT;
            if (!spend_work(rem, (int64_t)bin.size + n->u.pattern.state_count * ((int64_t)bin.size + 1))) {
                return EV_LIMIT;
            }
            if (run_dfa_c(n, bin.data, bin.size)) return EV_PASS;
            *out_code = CODE_PATTERN_MISMATCH;
            return EV_FAIL;
        }
        case OP_TEXT_PREFIX: {
            ErlNifBinary bin;
            if (!enif_inspect_binary(env, val, &bin)) {
                *out_code = CODE_INVALID_TYPE;
                return EV_FAIL;
            }
            if (bin.size >= n->u.text.len &&
                (n->u.text.len == 0 || memcmp(bin.data, n->u.text.bytes, n->u.text.len) == 0)) {
                return EV_PASS;
            }
            *out_code = CODE_TEXT_MISMATCH;
            return EV_FAIL;
        }
        case OP_TEXT_SUFFIX: {
            ErlNifBinary bin;
            if (!enif_inspect_binary(env, val, &bin)) {
                *out_code = CODE_INVALID_TYPE;
                return EV_FAIL;
            }
            if (bin.size >= n->u.text.len &&
                (n->u.text.len == 0 || memcmp(bin.data + (bin.size - n->u.text.len), n->u.text.bytes, n->u.text.len) == 0)) {
                return EV_PASS;
            }
            *out_code = CODE_TEXT_MISMATCH;
            return EV_FAIL;
        }
        case OP_TEXT_CONTAINS: {
            ErlNifBinary bin;
            if (!enif_inspect_binary(env, val, &bin)) {
                *out_code = CODE_INVALID_TYPE;
                return EV_FAIL;
            }
            size_t nlen = n->u.text.len;
            if (nlen == 0) return EV_PASS;
            if (bin.size >= nlen) {
                uint8_t first = n->u.text.bytes[0];
                const uint8_t *p = bin.data;
                const uint8_t *end = bin.data + (bin.size - nlen + 1);
                while (p < end) {
                    const uint8_t *q = (const uint8_t *)memchr(p, first, (size_t)(end - p));
                    if (!q) break;
                    if (nlen == 1 || memcmp(q + 1, n->u.text.bytes + 1, nlen - 1) == 0) {
                        return EV_PASS;
                    }
                    p = q + 1;
                }
            }
            *out_code = CODE_TEXT_MISMATCH;
            return EV_FAIL;
        }
        case OP_NUM_CMP: {
            dec128_t num;
            int rc = decode_term_dec128(env, val, rem, &num);
            if (rc == EV_LIMIT || rc == EV_FALLBACK) return rc;
            if (rc != EV_PASS) {
                *out_code = CODE_INVALID_TYPE;
                return EV_FAIL;
            }
            int ord = 0;
            rc = cmp_dec128(&num, &n->u.num_cmp.bound, rem, &ord);
            if (rc != EV_PASS) return rc;
            int ok = 0;
            switch (n->u.num_cmp.cmp) {
                case NCMP_GT:  ok = (ord > 0); break;
                case NCMP_GTE: ok = (ord >= 0); break;
                case NCMP_LT:  ok = (ord < 0); break;
                case NCMP_LTE: ok = (ord <= 0); break;
            }
            if (ok) return EV_PASS;
            *out_code = CODE_NUMERIC_BOUND;
            return EV_FAIL;
        }
        case OP_NUM_RANGE: {
            dec128_t num;
            int rc = decode_term_dec128(env, val, rem, &num);
            if (rc == EV_LIMIT || rc == EV_FALLBACK) return rc;
            if (rc != EV_PASS) {
                *out_code = CODE_INVALID_TYPE;
                return EV_FAIL;
            }
            int lo = 0, hi = 0;
            rc = cmp_dec128(&num, &n->u.num_range.min_b, rem, &lo);
            if (rc != EV_PASS) return rc;
            rc = cmp_dec128(&num, &n->u.num_range.max_b, rem, &hi);
            if (rc != EV_PASS) return rc;
            int ok_min = n->u.num_range.inc_min ? (lo >= 0) : (lo > 0);
            int ok_max = n->u.num_range.inc_max ? (hi <= 0) : (hi < 0);
            if (ok_min && ok_max) return EV_PASS;
            *out_code = CODE_NUMERIC_RANGE;
            return EV_FAIL;
        }
        case OP_NUM_INTEGER: {
            dec128_t num;
            int rc = decode_term_dec128(env, val, rem, &num);
            if (rc == EV_LIMIT || rc == EV_FALLBACK) return rc;
            if (rc != EV_PASS) {
                *out_code = CODE_INVALID_TYPE;
                return EV_FAIL;
            }
            if (!spend_work(rem, num.cost)) return EV_LIMIT;
            if (num.scale == 0 || (num.coef % POW10_128[num.scale]) == 0) return EV_PASS;
            *out_code = CODE_NOT_INTEGER;
            return EV_FAIL;
        }
        case OP_NUM_MULTIPLE_OF: {
            dec128_t num;
            int rc = decode_term_dec128(env, val, rem, &num);
            if (rc == EV_LIMIT || rc == EV_FALLBACK) return rc;
            if (rc != EV_PASS) {
                *out_code = CODE_INVALID_TYPE;
                return EV_FAIL;
            }
            int ok = 0;
            rc = multiple_of_dec128(&num, &n->u.num_mult.factor, rem, &ok);
            if (rc != EV_PASS) return rc;
            if (ok) return EV_PASS;
            *out_code = CODE_NOT_MULTIPLE;
            return EV_FAIL;
        }
        case OP_VALUE_EQ: {
            if (n->u.scalar_eq.cost < 0) return EV_LIMIT;
            int rc = check_value_budget_c(env, val, rem, 0);
            if (rc != EV_PASS) return rc;
            if (!spend_work(rem, n->u.scalar_eq.cost)) return EV_LIMIT;
            if (scalar_eq_term(env, val, &n->u.scalar_eq.expected)) return EV_PASS;
            *out_code = CODE_NOT_EQUAL;
            return EV_FAIL;
        }
        case OP_VALUE_NEQ: {
            if (n->u.scalar_eq.cost < 0) return EV_LIMIT;
            int rc = check_value_budget_c(env, val, rem, 0);
            if (rc != EV_PASS) return rc;
            if (!spend_work(rem, n->u.scalar_eq.cost)) return EV_LIMIT;
            if (!scalar_eq_term(env, val, &n->u.scalar_eq.expected)) return EV_PASS;
            *out_code = CODE_EQUAL_TO_EXCLUDED;
            return EV_FAIL;
        }
        case OP_MEMBERSHIP_IN:
        case OP_MEMBERSHIP_NOT_IN: {
            if (n->u.membership.cost < 0) return EV_LIMIT;
            if (!spend_work(rem, n->u.membership.cost)) return EV_LIMIT;
            int found = 0;
            for (uint32_t i = 0; i < n->u.membership.count; i++) {
                if (scalar_eq_term(env, val, &n->u.membership.items[i])) {
                    found = 1;
                    break;
                }
            }
            if (n->op == OP_MEMBERSHIP_IN) {
                if (found) return EV_PASS;
                *out_code = CODE_NOT_INCLUDED;
                return EV_FAIL;
            } else {
                if (!found) return EV_PASS;
                *out_code = CODE_EXCLUDED;
                return EV_FAIL;
            }
        }
        case OP_COLL_COUNT: {
            unsigned cnt = 0;
            if (!enif_get_list_length(env, val, &cnt)) {
                *out_code = CODE_INVALID_TYPE;
                return EV_FAIL;
            }
            if (check_bounds_i64((int64_t)cnt, n->u.bounds.has_exact, n->u.bounds.exact,
                                 n->u.bounds.has_min, n->u.bounds.min_v,
                                 n->u.bounds.has_max, n->u.bounds.max_v)) {
                return EV_PASS;
            }
            *out_code = CODE_INVALID_COLLECTION_COUNT;
            return EV_FAIL;
        }
        case OP_COLL_SUM: {
            if (!enif_is_list(env, val)) {
                *out_code = CODE_INVALID_TYPE;
                return EV_FAIL;
            }
            dec128_t total;
            int hit_cache = 0;
            if (ctx != NULL) {
                for (uint32_t ci = 0; ci < ctx->sum_cache_count; ci++) {
                    if (ctx->sum_cache[ci].node_idx == idx &&
                        enif_is_identical(ctx->sum_cache[ci].val, val)) {
                        if (!spend_work(rem, ctx->sum_cache[ci].eval_cost)) return EV_LIMIT;
                        total = ctx->sum_cache[ci].total;
                        hit_cache = 1;
                        break;
                    }
                }
            }
            if (!hit_cache) {
                total.coef = 0;
                total.scale = 0;
                total.is_small_int = 1;
                total.cost = 1;

                ERL_NIF_TERM h, t = val;
                while (enif_get_list_cell(env, t, &h, &t)) {
                    ERL_NIF_TERM fv;
                    int rc = fetch_path_c(env, h, &n->u.coll_sum.path, rem, &fv);
                    if (rc != EV_PASS) return rc;
                    if (fv == MISSING_TERM) {
                        *out_code = CODE_MISSING_SUM_FIELD;
                        return EV_FAIL;
                    }
                    dec128_t item_d;
                    rc = decode_term_dec128(env, fv, rem, &item_d);
                    if (rc == EV_LIMIT || rc == EV_FALLBACK) return rc;
                    if (rc != EV_PASS) {
                        *out_code = CODE_INVALID_SUM_VALUE;
                        return EV_FAIL;
                    }
                    dec128_t next_total;
                    rc = add_dec128(&total, &item_d, rem, &next_total);
                    if (rc != EV_PASS) return rc;
                    total = next_total;
                }
                if (!enif_is_empty_list(env, t)) return EV_FALLBACK;
            }

            int ok = 1;
            if (n->u.coll_sum.has_exact) {
                int ord = 0;
                int rc = cmp_dec128(&total, &n->u.coll_sum.exact_b, rem, &ord);
                if (rc != EV_PASS) return rc;
                ok = (ord == 0);
            } else {
                if (n->u.coll_sum.has_min) {
                    int lo = 0;
                    int rc = cmp_dec128(&total, &n->u.coll_sum.min_b, rem, &lo);
                    if (rc != EV_PASS) return rc;
                    if (lo < 0) ok = 0;
                }
                if (ok && n->u.coll_sum.has_max) {
                    int hi = 0;
                    int rc = cmp_dec128(&total, &n->u.coll_sum.max_b, rem, &hi);
                    if (rc != EV_PASS) return rc;
                    if (hi > 0) ok = 0;
                }
            }
            if (ok) return EV_PASS;
            *out_code = CODE_INVALID_COLLECTION_SUM;
            return EV_FAIL;
        }
        case OP_COLL_UNIQUE_BY:
            return eval_unique_by_c(env, n, val, ctx ? ctx->top : NULL, ctx ? ctx->top_count : 0, rem, out_code);
        case OP_COMPARE_PATH: {
            ERL_NIF_TERM rel;
            int rc = fetch_path_c(env, root, &n->u.cmp_path.path, rem, &rel);
            if (rc != EV_PASS) return rc;
            if (rel == MISSING_TERM) {
                *out_code = CODE_MISSING_RELATED_VALUE;
                return EV_FAIL;
            }
            uint8_t cmp = n->u.cmp_path.cmp;
            if (cmp == PCMP_EQ || cmp == PCMP_NEQ) {
                rc = check_value_budget_c(env, val, rem, 0);
                if (rc != EV_PASS) return rc;
                rc = check_value_budget_c(env, rel, rem, 0);
                if (rc != EV_PASS) return rc;
                rt_scalar_t sa, sb;
                int pa = extract_rt_scalar(env, val, &sa);
                int pb = extract_rt_scalar(env, rel, &sb);
                int same = 0;
                if (pa && pb) {
                    same = eq_rt_scalar(env, &sa, &sb);
                } else if (!pa && !pb) {
                    return EV_FALLBACK;
                } else {
                    same = 0;
                }
                int ok = (cmp == PCMP_EQ) ? same : !same;
                if (ok) return EV_PASS;
                *out_code = CODE_RELATED_VALUE_COMPARISON;
                return EV_FAIL;
            }
            if (is_exact_numeric_term(env, val) && is_exact_numeric_term(env, rel)) {
                dec128_t da, db;
                rc = decode_term_dec128(env, val, rem, &da);
                if (rc != EV_PASS) return rc;
                rc = decode_term_dec128(env, rel, rem, &db);
                if (rc != EV_PASS) return rc;
                int ord = 0;
                rc = cmp_dec128(&da, &db, rem, &ord);
                if (rc != EV_PASS) return rc;
                int ok = 0;
                if (cmp == PCMP_GT) ok = (ord > 0);
                else if (cmp == PCMP_GTE) ok = (ord >= 0);
                else if (cmp == PCMP_LT) ok = (ord < 0);
                else ok = (ord <= 0);
                if (ok) return EV_PASS;
                *out_code = CODE_RELATED_VALUE_COMPARISON;
                return EV_FAIL;
            }
            {
                ErlNifBinary ba, bb;
                if (enif_inspect_binary(env, val, &ba) && enif_inspect_binary(env, rel, &bb)) {
                    if (ba.size > RULES_MAX_BYTES || bb.size > RULES_MAX_BYTES) return EV_LIMIT;
                    if (!spend_work(rem, (int64_t)ba.size + (int64_t)bb.size)) return EV_LIMIT;
                    size_t mlen = ba.size < bb.size ? ba.size : bb.size;
                    int diff = mlen ? memcmp(ba.data, bb.data, mlen) : 0;
                    int ord = (diff != 0) ? (diff > 0 ? 1 : -1)
                                          : (ba.size > bb.size ? 1 : (ba.size < bb.size ? -1 : 0));
                    int ok = 0;
                    if (cmp == PCMP_GT) ok = (ord > 0);
                    else if (cmp == PCMP_GTE) ok = (ord >= 0);
                    else if (cmp == PCMP_LT) ok = (ord < 0);
                    else ok = (ord <= 0);
                    if (ok) return EV_PASS;
                    *out_code = CODE_RELATED_VALUE_COMPARISON;
                    return EV_FAIL;
                }
            }
            *out_code = CODE_INVALID_RELATED_TYPE;
            return EV_FAIL;
        }
        default:
            return EV_FALLBACK;
    }
}

/* ---- Main NIF Entrypoint: eval_rules_group/6 ---- */

typedef struct {
    int fetched;
    ERL_NIF_TERM val;
    int64_t fetch_cost;
    int64_t text_cost;
} path_cache_entry_t;

static ERL_NIF_TERM eval_rules_group_impl(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    rules_group_t *g = NULL;
    int auth_stage_id = -1;
    int skip_norm = 0;
    ErlNifSInt64 start_rem_in = 0;
    ERL_NIF_TERM values, nfc_cache;
    (void)argc;

    if (!enif_get_resource(env, argv[0], RULES_GROUP_RES_TYPE, (void **)&g)) return ATOM_FALLBACK;
    values = argv[1];
    if (!enif_get_int(env, argv[2], &auth_stage_id)) return ATOM_FALLBACK;
    if (!enif_get_int(env, argv[3], &skip_norm)) return ATOM_FALLBACK;
    if (!enif_get_int64(env, argv[4], &start_rem_in)) return ATOM_FALLBACK;
    nfc_cache = argv[5];

    int64_t start_rem = (int64_t)start_rem_in;
    int64_t rem = start_rem;

    /* 1. Subject value budget (fused with top-level consumed text cost!) */
    int64_t rem_before_val = rem;
    top_entry_t top_entries[32];
    uint32_t top_count = 0;
    int rc = check_root_budget_with_top(env, values, &rem, top_entries, &top_count);
    if (rc == EV_LIMIT) return R_ATOM_LIMIT_EXCEEDED;
    if (rc == EV_FALLBACK) return ATOM_FALLBACK;
    int64_t val_cost = rem_before_val - rem;

    if (g->any_limit_exceeded) return R_ATOM_LIMIT_EXCEEDED;
    if (g->binding_count == 1) {
        if (!spend_work(&rem, g->sum_artifact_costs)) return R_ATOM_LIMIT_EXCEEDED;
    } else {
        if (!spend_work(&rem, (int64_t)g->binding_count * val_cost + g->sum_artifact_costs)) {
            return R_ATOM_LIMIT_EXCEEDED;
        }
    }

    /* 2. Preflight all bindings using stack path cache */
    path_cache_entry_t stack_cache[64];
    path_cache_entry_t *cache = (g->unique_path_count <= 64)
        ? stack_cache
        : (path_cache_entry_t *)enif_alloc(g->unique_path_count * sizeof(path_cache_entry_t));
    if (!cache) return ATOM_FALLBACK;
    if (g->unique_path_count == 1) {
        cache[0].fetched = 0;
    } else {
        memset(cache, 0, g->unique_path_count * sizeof(path_cache_entry_t));
    }

    eval_ctx_t ctx;
    ctx.top = top_entries;
    ctx.top_count = top_count;
    ctx.sum_cache_count = 0;

    for (uint32_t i = 0; i < g->binding_count; i++) {
        const r_binding_t *cb = &g->bindings[i];
        path_cache_entry_t *ce = &cache[cb->path_group_id];
        if (!ce->fetched) {
            int64_t rb = rem;
            rc = fetch_path_c(env, values, &cb->path, &rem, &ce->val);
            if (rc != EV_PASS) goto cleanup_err;
            ce->fetch_cost = rb - rem;
            ce->text_cost = 0;
            int matched_top = 0;
            if (ce->val != MISSING_TERM && (enif_is_list(env, ce->val) || enif_is_map(env, ce->val))) {
                for (uint32_t j = 0; j < top_count; j++) {
                    if (enif_is_identical(ce->val, top_entries[j].val)) {
                        if (top_entries[j].max_bin > RULES_MAX_BYTES) {
                            rc = EV_LIMIT;
                            goto cleanup_err;
                        }
                        ce->text_cost = top_entries[j].text_cost;
                        matched_top = 1;
                        break;
                    }
                }
            }
            if (!matched_top) {
                rc = compute_consumed_text_c(env, ce->val, &ce->text_cost);
                if (rc != EV_PASS) goto cleanup_err;
            }
            ce->fetched = 1;
        } else {
            if (!spend_work(&rem, ce->fetch_cost)) {
                rc = EV_LIMIT;
                goto cleanup_err;
            }
        }

        rc = preflight_with_meta_c(env, g, cb->test_idx, &cb->test_pf, ce->val, ce->text_cost, values, &ctx, &rem);
        if (rc != EV_PASS) goto cleanup_err;

        if (cb->cond_idx >= 0) {
            rc = preflight_with_meta_c(env, g, (uint32_t)cb->cond_idx, &cb->cond_pf, ce->val, ce->text_cost, values, &ctx, &rem);
            if (rc != EV_PASS) goto cleanup_err;
        }
    }

    /* Fast path: all bindings require authority and auth_stage doesn't match -> all pending! */
    if (g->all_require_authority && auth_stage_id != (int)g->uniform_stage_id) {
        if (cache != stack_cache) enif_free(cache);
        return enif_make_tuple2(env, R_ATOM_ALL_PENDING, enif_make_int64(env, start_rem - rem));
    }

    /* 3. Normalize locations (CoW!) */
    norm_loc_res_t stack_nres[32];
    norm_loc_res_t *nres = NULL;
    int values_mutated = 0;
    ERL_NIF_TERM cur_values = values;

    if (g->norm_loc_count > 0 && !skip_norm) {
        nres = (g->norm_loc_count <= 32)
            ? stack_nres
            : (norm_loc_res_t *)enif_alloc(g->norm_loc_count * sizeof(norm_loc_res_t));
        if (!nres) {
            rc = EV_FALLBACK;
            goto cleanup_err;
        }
        ERL_NIF_TERM nfc_needed_stack[32];
        uint32_t nfc_needed_cnt = 0;

        for (uint32_t i = 0; i < g->norm_loc_count; i++) {
            const r_norm_loc_t *loc = &g->norm_locs[i];
            nres[i].status = NORM_RES_OK;
            nres[i].err_msg = NULL;
            nres[i].need_nfc_term = 0;

            if (loc->requires_authority && auth_stage_id != (int)loc->stage_id) {
                continue;
            }
            ERL_NIF_TERM orig_v;
            if ((!values_mutated || !g->any_norm_overlaps_nested) &&
                loc->path_group_id >= 0 && cache[loc->path_group_id].fetched) {
                orig_v = cache[loc->path_group_id].val;
                if (!spend_work(&rem, cache[loc->path_group_id].fetch_cost)) {
                    rc = EV_LIMIT;
                    if (nres != stack_nres) enif_free(nres);
                    goto cleanup_err;
                }
            } else {
                rc = fetch_path_c(env, cur_values, &loc->path, &rem, &orig_v);
                if (rc != EV_PASS) {
                    if (nres != stack_nres) enif_free(nres);
                    goto cleanup_err;
                }
            }
            if (orig_v == MISSING_TERM || enif_is_identical(orig_v, ATOM_NIL)) {
                continue;
            }
            ERL_NIF_TERM norm_v;
            int changed = 0;
            int nrc = run_normalizer_c(env, loc, orig_v, nfc_cache, &rem, &norm_v, &changed, &nres[i]);
            if (nrc == NORM_RES_NEED_NFC) {
                if (nfc_needed_cnt < 32) {
                    nfc_needed_stack[nfc_needed_cnt++] = nres[i].need_nfc_term;
                }
                continue;
            }
            if (nrc == NORM_RES_OK) {
                if (changed) {
                    ERL_NIF_TERM updated;
                    rc = put_path_c(env, cur_values, &loc->path, 0, norm_v, &rem, &updated);
                    if (rc != EV_PASS) {
                        if (nres != stack_nres) enif_free(nres);
                        goto cleanup_err;
                    }
                    cur_values = updated;
                    values_mutated = 1;
                    if (loc->path_group_id >= 0) {
                        cache[loc->path_group_id].val = norm_v;
                    }
                } else {
                    size_t msz = 0;
                    if (enif_is_map(env, cur_values)) {
                        enif_get_map_size(env, cur_values, &msz);
                        if (!spend_work(&rem, (int64_t)msz + 1)) {
                            nres[i].status = NORM_RES_LIMIT;
                            rem = -1;
                        }
                    }
                }
            }
        }

        if (nfc_needed_cnt > 0) {
            ERL_NIF_TERM list = enif_make_list_from_array(env, nfc_needed_stack, nfc_needed_cnt);
            if (nres != stack_nres) enif_free(nres);
            if (cache != stack_cache) enif_free(cache);
            return enif_make_tuple2(env, R_ATOM_NEED_NFC, list);
        }
    }

    /* 4. Evaluate all bindings */
    ERL_NIF_TERM stack_statuses[64];
    ERL_NIF_TERM *statuses = (g->binding_count <= 64)
        ? stack_statuses
        : (ERL_NIF_TERM *)enif_alloc(g->binding_count * sizeof(ERL_NIF_TERM));
    if (!statuses) {
        if (nres && nres != stack_nres) enif_free(nres);
        if (cache != stack_cache) enif_free(cache);
        return ATOM_FALLBACK;
    }

    int all_passed = 1;
    int has_err = 0, has_fail = 0, has_req_obl = 0, all_na = 1, has_obl = 0, has_outcomes = 0;

    for (uint32_t i = 0; i < g->binding_count; i++) {
        const r_binding_t *cb = &g->bindings[i];

        if (cb->requires_authority && auth_stage_id != (int)cb->stage_id) {
            statuses[i] = R_ATOM_PEND;
            all_passed = 0;
            has_obl = 1;
            if (cb->required) has_req_obl = 1;
            all_na = 0;
            continue;
        }

        if (nres != NULL && cb->norm_loc_idx >= 0 && nres[cb->norm_loc_idx].status != NORM_RES_OK) {
            norm_loc_res_t *nr = &nres[cb->norm_loc_idx];
            all_passed = 0;
            all_na = 0;
            has_outcomes = 1;
            if (nr->status == NORM_RES_LIMIT) {
                statuses[i] = enif_make_tuple2(env, R_ATOM_E, R_CODE_ATOMS[CODE_EVALUATION_LIMIT]);
                has_err = 1;
            } else {
                const char *msg = nr->err_msg ? nr->err_msg : "value could not be normalized";
                size_t mlen = strlen(msg);
                ERL_NIF_TERM mbin;
                unsigned char *dst = enif_make_new_binary(env, mlen, &mbin);
                if (mlen) memcpy(dst, msg, mlen);
                statuses[i] = enif_make_tuple3(env, R_ATOM_F, R_CODE_ATOMS[CODE_NORMALIZATION_ERROR], mbin);
                if (cb->required) has_fail = 1;
            }
            continue;
        }

        ERL_NIF_TERM val;
        if (!values_mutated || !g->any_norm_overlaps_nested) {
            path_cache_entry_t *ce = &cache[cb->path_group_id];
            val = ce->val;
            if (g->binding_count > 1 && !spend_work(&rem, ce->fetch_cost)) {
                rc = EV_LIMIT;
                goto cleanup_eval_err;
            }
        } else {
            rc = fetch_path_c(env, cur_values, &cb->path, &rem, &val);
            if (rc != EV_PASS) goto cleanup_eval_err;
        }

        if (cb->cond_idx >= 0) {
            if (!spend_work(&rem, cb->cond_cost + 1)) {
                rc = EV_LIMIT;
                goto cleanup_eval_err;
            }
            uint8_t ccode = 0;
            int crc = eval_node_c(env, g, (uint32_t)cb->cond_idx, val, cur_values, &ctx, &rem, &ccode);
            if (crc == EV_LIMIT || crc == EV_FALLBACK) {
                rc = crc;
                goto cleanup_eval_err;
            }
            if (crc == EV_FAIL) {
                statuses[i] = R_ATOM_NA;
                all_passed = 0;
                has_outcomes = 1;
                continue;
            }
            if (crc == EV_ERROR) {
                statuses[i] = enif_make_tuple2(env, R_ATOM_E, R_CODE_ATOMS[ccode]);
                all_passed = 0;
                has_err = 1;
                all_na = 0;
                has_outcomes = 1;
                continue;
            }
        }

        if (!spend_work(&rem, cb->test_cost + 1)) {
            rc = EV_LIMIT;
            goto cleanup_eval_err;
        }
        uint8_t tcode = 0;
        int trc = eval_node_c(env, g, cb->test_idx, val, cur_values, &ctx, &rem, &tcode);
        if (trc == EV_LIMIT || trc == EV_FALLBACK) {
            rc = trc;
            goto cleanup_eval_err;
        }

        has_outcomes = 1;
        all_na = 0;
        if (trc == EV_PASS) {
            statuses[i] = R_ATOM_P;
        } else if (trc == EV_FAIL) {
            statuses[i] = enif_make_tuple2(env, R_ATOM_F, R_CODE_ATOMS[tcode]);
            all_passed = 0;
            if (cb->required) has_fail = 1;
        } else {
            statuses[i] = enif_make_tuple2(env, R_ATOM_E, R_CODE_ATOMS[tcode]);
            all_passed = 0;
            has_err = 1;
        }
    }

    int64_t spent = start_rem - rem;
    ERL_NIF_TERM ret;
    if (all_passed) {
        ret = enif_make_tuple3(env, R_ATOM_ALL_PASSED, cur_values, enif_make_int64(env, spent));
    } else if (g->binding_count == 1 && !has_obl && has_outcomes && all_na) {
        ret = enif_make_tuple3(env, R_ATOM_SINGLE_NA, cur_values, enif_make_int64(env, spent));
    } else if (g->binding_count == 1 && !has_obl && !has_err && has_outcomes &&
               (enif_is_tuple(env, statuses[0]))) {
        const ERL_NIF_TERM *st_tup;
        int st_ar = 0;
        if (enif_get_tuple(env, statuses[0], &st_ar, &st_tup) && st_ar == 2 &&
            enif_is_identical(st_tup[0], R_ATOM_F)) {
            ERL_NIF_TERM disp = has_fail ? R_ATOM_FAILED : R_ATOM_PASSED;
            ret = enif_make_tuple5(env, R_ATOM_SINGLE_FAIL, disp, cur_values, st_tup[1], enif_make_int64(env, spent));
        } else {
            ERL_NIF_TERM disp = has_fail ? R_ATOM_FAILED : R_ATOM_PASSED;
            ERL_NIF_TERM st_list = enif_make_list_from_array(env, statuses, g->binding_count);
            ret = enif_make_tuple5(env, R_ATOM_OUTCOMES, disp, cur_values, st_list, enif_make_int64(env, spent));
        }
    } else {
        ERL_NIF_TERM disp;
        if (has_err) disp = R_ATOM_ERROR;
        else if (has_fail) disp = R_ATOM_FAILED;
        else if (has_req_obl) disp = R_ATOM_PENDING;
        else if (!has_obl && has_outcomes && all_na) disp = R_ATOM_NOT_APPLICABLE;
        else disp = R_ATOM_PASSED;

        ERL_NIF_TERM st_list = enif_make_list_from_array(env, statuses, g->binding_count);
        ret = enif_make_tuple5(env, R_ATOM_OUTCOMES, disp, cur_values, st_list, enif_make_int64(env, spent));
    }

    if (statuses != stack_statuses) enif_free(statuses);
    if (nres && nres != stack_nres) enif_free(nres);
    if (cache != stack_cache) enif_free(cache);
    return ret;

cleanup_eval_err:
    if (statuses != stack_statuses) enif_free(statuses);
    if (nres && nres != stack_nres) enif_free(nres);
cleanup_err:
    if (cache != stack_cache) enif_free(cache);
    return (rc == EV_LIMIT) ? R_ATOM_LIMIT_EXCEEDED : ATOM_FALLBACK;
}
