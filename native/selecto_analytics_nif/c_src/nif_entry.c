#include <erl_nif.h>
#include <math.h>
#include <stddef.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#define KIND_NIL   0
#define KIND_INT   1
#define KIND_FLOAT 2

typedef struct {
    int32_t code;
    double param;
} op_spec_t;

extern int32_t selecto_rust_analytics_run(
    size_t n,
    double *cur_f_ptr,
    int64_t *cur_i_ptr,
    uint8_t *kinds_ptr,
    double *scratch_f_ptr,
    uint8_t *scratch_k_ptr,
    size_t n_ops,
    const op_spec_t *ops_ptr
);

extern uint8_t selecto_rust_delimited_scan(const uint8_t *ptr, size_t len, uint8_t sep);
extern size_t selecto_rust_format_i64(int64_t val, uint8_t *out);
extern ptrdiff_t selecto_rust_json_escape_string(const uint8_t *src, size_t src_len, uint8_t *dst, size_t dst_cap);

static ERL_NIF_TERM ATOM_OK;
static ERL_NIF_TERM ATOM_NIL;
static ERL_NIF_TERM ATOM_TRUE;
static ERL_NIF_TERM ATOM_FALSE;
static ERL_NIF_TERM ATOM_FALLBACK;
static ERL_NIF_TERM ATOM_STRUCT;
static ERL_NIF_TERM ATOM_DECIMAL;
static ERL_NIF_TERM ATOM_SIGN;
static ERL_NIF_TERM ATOM_COEF;
static ERL_NIF_TERM ATOM_EXP;

static const double POW10[23] = {
    1e0,  1e1,  1e2,  1e3,  1e4,  1e5,  1e6,  1e7,
    1e8,  1e9,  1e10, 1e11, 1e12, 1e13, 1e14, 1e15,
    1e16, 1e17, 1e18, 1e19, 1e20, 1e21, 1e22
};

static int rules_nif_load(ErlNifEnv *env);

static int load_nif(ErlNifEnv *env, void **priv_data, ERL_NIF_TERM load_info) {
    (void)priv_data;
    (void)load_info;
    ATOM_OK       = enif_make_atom(env, "ok");
    ATOM_NIL      = enif_make_atom(env, "nil");
    ATOM_TRUE     = enif_make_atom(env, "true");
    ATOM_FALSE    = enif_make_atom(env, "false");
    ATOM_FALLBACK = enif_make_atom(env, "fallback");
    ATOM_STRUCT   = enif_make_atom(env, "__struct__");
    ATOM_DECIMAL  = enif_make_atom(env, "Elixir.Decimal");
    ATOM_SIGN     = enif_make_atom(env, "sign");
    ATOM_COEF     = enif_make_atom(env, "coef");
    ATOM_EXP      = enif_make_atom(env, "exp");
    if (rules_nif_load(env) != 0) return -1;
    return 0;
}

static int parse_ops(ErlNifEnv *env, ERL_NIF_TERM list, op_spec_t *ops, size_t max_ops, size_t *out_len) {
    ERL_NIF_TERM head, tail = list;
    size_t n = 0;

    while (enif_get_list_cell(env, tail, &head, &tail)) {
        const ERL_NIF_TERM *tuple;
        int arity = 0;
        int code = 0;
        double param = 0.0;
        ErlNifSInt64 iparam = 0;

        if (n >= max_ops) return 0;
        if (!enif_get_tuple(env, head, &arity, &tuple) || arity != 2) return 0;
        if (!enif_get_int(env, tuple[0], &code)) return 0;
        if (enif_get_double(env, tuple[1], &param)) {
            /* ok */
        } else if (enif_get_int64(env, tuple[1], &iparam)) {
            param = (double)iparam;
        } else {
            return 0;
        }
        ops[n].code = (int32_t)code;
        ops[n].param = param;
        n++;
    }
    if (!enif_is_empty_list(env, tail)) return 0;
    *out_len = n;
    return 1;
}

static int decode_element(
    ErlNifEnv *env,
    ERL_NIF_TERM term,
    double *out_f,
    int64_t *out_i,
    uint8_t *out_k,
    ERL_NIF_TERM *out_raw_term,
    int *converted_decimal
) {
    ErlNifSInt64 iv = 0;
    double dv = 0.0;

    if (enif_is_identical(term, ATOM_NIL)) {
        *out_k = KIND_NIL;
        *out_f = 0.0;
        *out_i = 0;
        if (out_raw_term) *out_raw_term = ATOM_NIL;
        return 1;
    }
    if (enif_get_int64(env, term, &iv)) {
        *out_k = KIND_INT;
        *out_i = (int64_t)iv;
        *out_f = (double)iv;
        if (out_raw_term) *out_raw_term = term;
        return 1;
    }
    if (enif_get_double(env, term, &dv)) {
        if (!isfinite(dv)) return 0;
        *out_k = KIND_FLOAT;
        *out_i = 0;
        *out_f = dv;
        if (out_raw_term) *out_raw_term = term;
        return 1;
    }
    if (enif_is_map(env, term)) {
        ERL_NIF_TERM s_term, sign_term, coef_term, exp_term;
        int sign = 0;
        ErlNifSInt64 coef = 0;
        ErlNifSInt64 exp = 0;
        double val;

        if (!enif_get_map_value(env, term, ATOM_STRUCT, &s_term)) return 0;
        if (!enif_is_identical(s_term, ATOM_DECIMAL)) return 0;
        if (!enif_get_map_value(env, term, ATOM_SIGN, &sign_term)) return 0;
        if (!enif_get_map_value(env, term, ATOM_COEF, &coef_term)) return 0;
        if (!enif_get_map_value(env, term, ATOM_EXP, &exp_term)) return 0;
        if (!enif_get_int(env, sign_term, &sign) || (sign != 1 && sign != -1)) return 0;
        if (!enif_get_int64(env, coef_term, &coef) || coef < 0 || coef > 9007199254740991LL) return 0;
        if (!enif_get_int64(env, exp_term, &exp) || exp < -22 || exp > 22) return 0;

        val = (exp >= 0) ? ((double)coef * POW10[exp]) : ((double)coef / POW10[-exp]);
        if (sign < 0) val = -val;
        if (!isfinite(val)) return 0;

        *out_k = KIND_FLOAT;
        *out_i = 0;
        *out_f = val;
        if (converted_decimal) *converted_decimal = 1;
        if (out_raw_term) *out_raw_term = enif_make_double(env, val);
        return 1;
    }
    return 0;
}

static ERL_NIF_TERM run_series_impl(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    unsigned len_u = 0;
    size_t n = 0;
    size_t n_ops = 0;
    op_spec_t ops[16];
    char *arena = NULL;
    double *cur_f = NULL;
    int64_t *cur_i = NULL;
    double *scratch_f = NULL;
    ERL_NIF_TERM *terms = NULL;
    uint8_t *kinds = NULL;
    uint8_t *scratch_k = NULL;
    ERL_NIF_TERM head, tail;
    size_t i;
    int converted_decimal = 0;
    ERL_NIF_TERM raw_list, out_list;

    (void)argc;
    if (!enif_get_uint(env, argv[1], &len_u)) return ATOM_FALLBACK;
    if (!parse_ops(env, argv[2], ops, 16, &n_ops)) return ATOM_FALLBACK;
    n = (size_t)len_u;

    if (n == 0) {
        ERL_NIF_TERM empty = enif_make_list(env, 0);
        return enif_make_tuple3(env, ATOM_OK, empty, empty);
    }

    {
        size_t bytes = n * (sizeof(double) + sizeof(int64_t) + sizeof(double) + sizeof(ERL_NIF_TERM) + 2);
        arena = (char *)enif_alloc(bytes);
        if (!arena) return ATOM_FALLBACK;
        cur_f = (double *)arena;
        cur_i = (int64_t *)(cur_f + n);
        scratch_f = (double *)(cur_i + n);
        terms = (ERL_NIF_TERM *)(scratch_f + n);
        kinds = (uint8_t *)(terms + n);
        scratch_k = kinds + n;
    }

    tail = argv[0];
    for (i = 0; i < n; i++) {
        if (!enif_get_list_cell(env, tail, &head, &tail)) goto fallback;
        if (!decode_element(env, head, &cur_f[i], &cur_i[i], &kinds[i], NULL, &converted_decimal))
            goto fallback;
    }
    if (!enif_is_empty_list(env, tail)) goto fallback;

    if (converted_decimal) {
        for (i = 0; i < n; i++) {
            if (kinds[i] == KIND_NIL) {
                terms[i] = ATOM_NIL;
            } else if (kinds[i] == KIND_INT) {
                terms[i] = enif_make_int64(env, cur_i[i]);
            } else {
                terms[i] = enif_make_double(env, cur_f[i]);
            }
        }
        raw_list = enif_make_list_from_array(env, terms, (unsigned)n);
    } else {
        raw_list = argv[0];
    }

    if (n_ops == 0) {
        enif_free(arena);
        return enif_make_tuple3(env, ATOM_OK, raw_list, raw_list);
    }

    if (!selecto_rust_analytics_run(n, cur_f, cur_i, kinds, scratch_f, scratch_k, n_ops, ops))
        goto fallback;

    for (i = 0; i < n; i++) {
        terms[i] = (kinds[i] == KIND_NIL) ? ATOM_NIL : enif_make_double(env, cur_f[i]);
    }
    out_list = enif_make_list_from_array(env, terms, (unsigned)n);

    enif_free(arena);
    return enif_make_tuple3(env, ATOM_OK, raw_list, out_list);

fallback:
    if (arena) enif_free(arena);
    return ATOM_FALLBACK;
}

static ERL_NIF_TERM run_column_impl(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    unsigned len_u = 0;
    int col_index = 0;
    size_t n = 0;
    size_t n_ops = 0;
    op_spec_t ops[16];
    char *arena = NULL;
    double *cur_f = NULL;
    int64_t *cur_i = NULL;
    double *scratch_f = NULL;
    ERL_NIF_TERM *terms = NULL;
    uint8_t *kinds = NULL;
    uint8_t *scratch_k = NULL;
    ERL_NIF_TERM row_head, row_tail;
    size_t i;
    ERL_NIF_TERM raw_list, out_list;

    (void)argc;
    if (!enif_get_uint(env, argv[1], &len_u)) return ATOM_FALLBACK;
    if (!enif_get_int(env, argv[2], &col_index) || col_index < 0) return ATOM_FALLBACK;
    if (!parse_ops(env, argv[3], ops, 16, &n_ops)) return ATOM_FALLBACK;
    n = (size_t)len_u;

    if (n == 0) {
        ERL_NIF_TERM empty = enif_make_list(env, 0);
        return enif_make_tuple3(env, ATOM_OK, empty, empty);
    }

    {
        size_t bytes = n * (sizeof(double) + sizeof(int64_t) + sizeof(double) + sizeof(ERL_NIF_TERM) + 2);
        arena = (char *)enif_alloc(bytes);
        if (!arena) return ATOM_FALLBACK;
        cur_f = (double *)arena;
        cur_i = (int64_t *)(cur_f + n);
        scratch_f = (double *)(cur_i + n);
        terms = (ERL_NIF_TERM *)(scratch_f + n);
        kinds = (uint8_t *)(terms + n);
        scratch_k = kinds + n;
    }

    row_tail = argv[0];
    for (i = 0; i < n; i++) {
        ERL_NIF_TERM cell_head, cell_tail, raw_cell;
        int c;
        if (!enif_get_list_cell(env, row_tail, &row_head, &row_tail)) goto fallback;
        cell_tail = row_head;
        cell_head = ATOM_NIL;
        for (c = 0; c <= col_index; c++) {
            if (!enif_get_list_cell(env, cell_tail, &cell_head, &cell_tail)) {
                cell_head = ATOM_NIL;
                break;
            }
        }
        if (!decode_element(env, cell_head, &cur_f[i], &cur_i[i], &kinds[i], &raw_cell, NULL))
            goto fallback;
        terms[i] = raw_cell;
    }
    if (!enif_is_empty_list(env, row_tail)) goto fallback;

    raw_list = enif_make_list_from_array(env, terms, (unsigned)n);

    if (n_ops == 0) {
        enif_free(arena);
        return enif_make_tuple3(env, ATOM_OK, raw_list, raw_list);
    }

    if (!selecto_rust_analytics_run(n, cur_f, cur_i, kinds, scratch_f, scratch_k, n_ops, ops))
        goto fallback;

    for (i = 0; i < n; i++) {
        terms[i] = (kinds[i] == KIND_NIL) ? ATOM_NIL : enif_make_double(env, cur_f[i]);
    }
    out_list = enif_make_list_from_array(env, terms, (unsigned)n);

    enif_free(arena);
    return enif_make_tuple3(env, ATOM_OK, raw_list, out_list);

fallback:
    if (arena) enif_free(arena);
    return ATOM_FALLBACK;
}

#define FLAG_NEEDS_QUOTE  1
#define FLAG_HAS_QUOTE    2
#define FLAG_FORMULA_LEAD 4
#define FLAG_NON_ASCII    0x40
#define FLAG_FALLBACK     0x80

typedef struct {
    ErlNifBinary bin;
    size_t len;
    int allocated;
} bin_writer_t;

typedef struct {
    uint8_t *data;
    size_t len;
    size_t cap;
} scratch_buf_t;

static const char DIGIT_PAIRS[201] =
    "00010203040506070809"
    "10111213141516171819"
    "20212223242526272829"
    "30313233343536373839"
    "40414243444546474849"
    "50515253545556575859"
    "60616263646566676869"
    "70717273747576777879"
    "80818283848586878889"
    "90919293949596979899";

static const char HEX_LOWER_C[17] = "0123456789abcdef";

static inline size_t format_i64_inline(int64_t val, uint8_t *out) {
    uint64_t u;
    uint8_t *p = out;
    if (val >= 0 && val < 100000) {
        uint32_t v = (uint32_t)val;
        if (v < 10) {
            out[0] = (uint8_t)('0' + v);
            return 1;
        }
        if (v < 100) {
            const char *d = DIGIT_PAIRS + v * 2;
            out[0] = (uint8_t)d[0];
            out[1] = (uint8_t)d[1];
            return 2;
        }
        if (v < 1000) {
            uint32_t q = v / 100;
            uint32_t r = v - q * 100;
            const char *d = DIGIT_PAIRS + r * 2;
            out[0] = (uint8_t)('0' + q);
            out[1] = (uint8_t)d[0];
            out[2] = (uint8_t)d[1];
            return 3;
        }
        if (v < 10000) {
            uint32_t q = v / 100;
            uint32_t r = v - q * 100;
            const char *d1 = DIGIT_PAIRS + q * 2;
            const char *d2 = DIGIT_PAIRS + r * 2;
            out[0] = (uint8_t)d1[0];
            out[1] = (uint8_t)d1[1];
            out[2] = (uint8_t)d2[0];
            out[3] = (uint8_t)d2[1];
            return 4;
        }
        {
            uint32_t q1 = v / 10000;
            uint32_t rem = v - q1 * 10000;
            uint32_t q2 = rem / 100;
            uint32_t r = rem - q2 * 100;
            const char *d2 = DIGIT_PAIRS + q2 * 2;
            const char *d3 = DIGIT_PAIRS + r * 2;
            out[0] = (uint8_t)('0' + q1);
            out[1] = (uint8_t)d2[0];
            out[2] = (uint8_t)d2[1];
            out[3] = (uint8_t)d3[0];
            out[4] = (uint8_t)d3[1];
            return 5;
        }
    }
    if (val < 0) {
        *p++ = '-';
        u = (uint64_t)(-(val + 1)) + 1ULL;
    } else {
        u = (uint64_t)val;
    }
    {
        uint8_t tmp[24];
        size_t pos = sizeof(tmp);
        while (u >= 100ULL) {
            uint64_t q = u / 100ULL;
            uint32_t r = (uint32_t)(u - q * 100ULL);
            const char *d = DIGIT_PAIRS + r * 2;
            pos -= 2;
            tmp[pos] = (uint8_t)d[0];
            tmp[pos + 1] = (uint8_t)d[1];
            u = q;
        }
        if (u >= 10ULL) {
            const char *d = DIGIT_PAIRS + (uint32_t)u * 2;
            pos -= 2;
            tmp[pos] = (uint8_t)d[0];
            tmp[pos + 1] = (uint8_t)d[1];
        } else {
            tmp[--pos] = (uint8_t)('0' + (uint32_t)u);
        }
        {
            size_t digits = sizeof(tmp) - pos;
            memcpy(p, tmp + pos, digits);
            return (size_t)(p - out) + digits;
        }
    }
}

static int is_valid_utf8_slow(const uint8_t *s, size_t len) {
    size_t i = 0;
    while (i < len) {
        while (i + 8 <= len) {
            uint64_t w;
            memcpy(&w, s + i, 8);
            if (w & 0x8080808080808080ULL) break;
            i += 8;
        }
        if (i >= len) break;
        uint8_t b0 = s[i];
        if (b0 < 0x80) {
            i++;
        } else if (b0 >= 0xC2 && b0 <= 0xDF) {
            if (i + 1 >= len || (s[i + 1] & 0xC0) != 0x80) return 0;
            i += 2;
        } else if (b0 == 0xE0) {
            if (i + 2 >= len || s[i + 1] < 0xA0 || s[i + 1] > 0xBF || (s[i + 2] & 0xC0) != 0x80) return 0;
            i += 3;
        } else if ((b0 >= 0xE1 && b0 <= 0xEC) || (b0 >= 0xEE && b0 <= 0xEF)) {
            if (i + 2 >= len || (s[i + 1] & 0xC0) != 0x80 || (s[i + 2] & 0xC0) != 0x80) return 0;
            i += 3;
        } else if (b0 == 0xED) {
            if (i + 2 >= len || s[i + 1] < 0x80 || s[i + 1] > 0x9F || (s[i + 2] & 0xC0) != 0x80) return 0;
            i += 3;
        } else if (b0 == 0xF0) {
            if (i + 3 >= len || s[i + 1] < 0x90 || s[i + 1] > 0xBF || (s[i + 2] & 0xC0) != 0x80 || (s[i + 3] & 0xC0) != 0x80) return 0;
            i += 4;
        } else if (b0 >= 0xF1 && b0 <= 0xF3) {
            if (i + 3 >= len || (s[i + 1] & 0xC0) != 0x80 || (s[i + 2] & 0xC0) != 0x80 || (s[i + 3] & 0xC0) != 0x80) return 0;
            i += 4;
        } else if (b0 == 0xF4) {
            if (i + 3 >= len || s[i + 1] < 0x80 || s[i + 1] > 0x8F || (s[i + 2] & 0xC0) != 0x80 || (s[i + 3] & 0xC0) != 0x80) return 0;
            i += 4;
        } else {
            return 0;
        }
    }
    return 1;
}

static uint8_t formula_lead_slow(const uint8_t *s, size_t len) {
    size_t i = 0;
    while (i < len) {
        uint8_t b = s[i];
        if (b == ' ' || b == '\t' || b == '\n' || b == 0x0B || b == 0x0C || b == '\r') {
            i++;
            continue;
        }
        if (b < 0x80) {
            return (b == '=' || b == '+' || b == '-' || b == '@') ? FLAG_FORMULA_LEAD : 0;
        }
        /* Decode valid UTF-8 codepoint (already validated by caller). */
        uint32_t cp = 0;
        size_t adv = 1;
        if (b < 0xE0) {
            if (i + 1 >= len) return FLAG_FALLBACK;
            cp = ((uint32_t)(b & 0x1F) << 6) | (uint32_t)(s[i + 1] & 0x3F);
            adv = 2;
        } else if (b < 0xF0) {
            if (i + 2 >= len) return FLAG_FALLBACK;
            cp = ((uint32_t)(b & 0x0F) << 12) | ((uint32_t)(s[i + 1] & 0x3F) << 6) | (uint32_t)(s[i + 2] & 0x3F);
            adv = 3;
        } else {
            if (i + 3 >= len) return FLAG_FALLBACK;
            cp = ((uint32_t)(b & 0x07) << 18) | ((uint32_t)(s[i + 1] & 0x3F) << 12) | ((uint32_t)(s[i + 2] & 0x3F) << 6) | (uint32_t)(s[i + 3] & 0x3F);
            adv = 4;
        }
        if (cp == 0x0085 || cp == 0x00A0 || cp == 0x1680 ||
            (cp >= 0x2000 && cp <= 0x200A) || cp == 0x2028 ||
            cp == 0x2029 || cp == 0x202F || cp == 0x205F || cp == 0x3000) {
            i += adv;
            continue;
        }
        return 0;
    }
    return 0;
}

static inline uint8_t delimited_scan_inline(const uint8_t *data, size_t len, const uint8_t scan_tbl[256]) {
    uint8_t flags = 0;
    size_t i = 0;
    uint8_t first;

    if (len == 0) return 0;
    while (i + 4 <= len) {
        flags |= scan_tbl[data[i]] | scan_tbl[data[i + 1]] |
                 scan_tbl[data[i + 2]] | scan_tbl[data[i + 3]];
        i += 4;
    }
    while (i < len) {
        flags |= scan_tbl[data[i++]];
    }
    if (__builtin_expect((flags & FLAG_NON_ASCII) != 0, 0)) {
        if (!is_valid_utf8_slow(data, len)) return FLAG_FALLBACK;
    }
    first = data[0];
    if (__builtin_expect(first > 0x20 && first < 0x80, 1)) {
        if (__builtin_expect(first == '=' || first == '+' || first == '-' || first == '@', 0)) {
            flags |= FLAG_FORMULA_LEAD;
        }
    } else if (first == '\t' || first == '\r' || first == '\n') {
        flags |= FLAG_FORMULA_LEAD;
    } else if (first == ' ' || first == 0x0B || first == 0x0C || first >= 0x80) {
        flags |= formula_lead_slow(data, len);
    }
    return flags;
}

static int bw_init(bin_writer_t *w, size_t initial_cap) {
    if (initial_cap < 256) initial_cap = 256;
    if (!enif_alloc_binary(initial_cap, &w->bin)) {
        w->allocated = 0;
        return 0;
    }
    w->len = 0;
    w->allocated = 1;
    return 1;
}

static void bw_free(bin_writer_t *w) {
    if (w->allocated) {
        enif_release_binary(&w->bin);
        w->allocated = 0;
    }
}

static int bw_ensure(bin_writer_t *w, size_t extra) {
    size_t needed = w->len + extra;
    size_t next_cap;
    if (needed <= w->bin.size) return 1;
    next_cap = w->bin.size * 2;
    if (next_cap < needed) next_cap = needed;
    return enif_realloc_binary(&w->bin, next_cap);
}

static inline int bw_byte(bin_writer_t *w, uint8_t b) {
    if (w->len >= w->bin.size && !bw_ensure(w, 1)) return 0;
    w->bin.data[w->len++] = b;
    return 1;
}

static inline int bw_bytes(bin_writer_t *w, const uint8_t *src, size_t n) {
    if (n == 0) return 1;
    if (w->len + n > w->bin.size && !bw_ensure(w, n)) return 0;
    memcpy(w->bin.data + w->len, src, n);
    w->len += n;
    return 1;
}

static int sb_ensure(scratch_buf_t *s, size_t extra) {
    size_t needed = s->len + extra;
    size_t next_cap;
    uint8_t *next;
    if (needed <= s->cap) return 1;
    next_cap = s->cap ? s->cap * 2 : 256;
    if (next_cap < needed) next_cap = needed;
    next = (uint8_t *)enif_realloc(s->data, next_cap);
    if (!next) return 0;
    s->data = next;
    s->cap = next_cap;
    return 1;
}

static inline int sb_byte(scratch_buf_t *s, uint8_t b) {
    if (s->len >= s->cap && !sb_ensure(s, 1)) return 0;
    s->data[s->len++] = b;
    return 1;
}

static inline int sb_bytes(scratch_buf_t *s, const uint8_t *src, size_t n) {
    if (n == 0) return 1;
    if (s->len + n > s->cap && !sb_ensure(s, n)) return 0;
    memcpy(s->data + s->len, src, n);
    s->len += n;
    return 1;
}

typedef struct {
    ErlNifBinary key;
    ERL_NIF_TERM val;
} map_entry_t;

static inline int cmp_map_entry_inline(const map_entry_t *ea, const map_entry_t *eb) {
    size_t min_len = ea->key.size < eb->key.size ? ea->key.size : eb->key.size;
    int diff = min_len ? memcmp(ea->key.data, eb->key.data, min_len) : 0;
    if (diff != 0) return diff;
    if (ea->key.size < eb->key.size) return -1;
    if (ea->key.size > eb->key.size) return 1;
    return 0;
}

static int cmp_map_entry(const void *a, const void *b) {
    return cmp_map_entry_inline((const map_entry_t *)a, (const map_entry_t *)b);
}

/* Write a JSON string literal directly into `dst` (with surrounding `"`).
 * When `csv_double_quotes` is non-zero, emits `""` for every `"` in the JSON
 * output (so it can be embedded directly inside a CSV-quoted cell without a
 * second pass). Caller must ensure `dst` has at least `src_len * 6 + 4` bytes.
 * Returns bytes written, or -1 on invalid UTF-8.
 */
/* 0 = safe printable ASCII, 1 = escape needed (<0x20, '"', '\\'), 2 = non-ASCII (>=0x80) */
static const uint8_t JSON_ESC_TBL[256] = {
    1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1, 1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,
    0,0,1,0,0,0,0,0,0,0,0,0,0,0,0,0, 0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,
    0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0, 0,0,0,0,0,0,0,0,0,0,0,0,1,0,0,0,
    0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0, 0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,
    2,2,2,2,2,2,2,2,2,2,2,2,2,2,2,2, 2,2,2,2,2,2,2,2,2,2,2,2,2,2,2,2,
    2,2,2,2,2,2,2,2,2,2,2,2,2,2,2,2, 2,2,2,2,2,2,2,2,2,2,2,2,2,2,2,2,
    2,2,2,2,2,2,2,2,2,2,2,2,2,2,2,2, 2,2,2,2,2,2,2,2,2,2,2,2,2,2,2,2,
    2,2,2,2,2,2,2,2,2,2,2,2,2,2,2,2, 2,2,2,2,2,2,2,2,2,2,2,2,2,2,2,2
};

static inline ptrdiff_t json_escape_string_inline(
    const uint8_t *src,
    size_t src_len,
    uint8_t *dst,
    int csv_double_quotes
) {
    size_t i = 0;
    uint8_t *w = dst;
    int has_non_ascii = 0;

    *w++ = '"';
    if (csv_double_quotes) *w++ = '"';

    while (i + 4 <= src_len) {
        if (__builtin_expect(
                (JSON_ESC_TBL[src[i]] | JSON_ESC_TBL[src[i + 1]] |
                 JSON_ESC_TBL[src[i + 2]] | JSON_ESC_TBL[src[i + 3]]) == 0,
                1)) {
            memcpy(w, src + i, 4);
            w += 4;
            i += 4;
        } else {
            break;
        }
    }
    while (i < src_len) {
        uint8_t b = src[i];
        uint8_t cls = JSON_ESC_TBL[b];
        if (__builtin_expect(cls == 0, 1)) {
            *w++ = b;
            i++;
        } else if (cls == 2) {
            has_non_ascii = 1;
            *w++ = b;
            i++;
        } else {
            i++;
            if (b == '"') {
                *w++ = '\\';
                *w++ = '"';
                if (csv_double_quotes) *w++ = '"';
            } else if (b == '\\') {
                *w++ = '\\';
                *w++ = '\\';
            } else if (b == '\b') {
                *w++ = '\\'; *w++ = 'b';
            } else if (b == '\t') {
                *w++ = '\\'; *w++ = 't';
            } else if (b == '\n') {
                *w++ = '\\'; *w++ = 'n';
            } else if (b == '\f') {
                *w++ = '\\'; *w++ = 'f';
            } else if (b == '\r') {
                *w++ = '\\'; *w++ = 'r';
            } else {
                *w++ = '\\';
                *w++ = 'u';
                *w++ = '0';
                *w++ = '0';
                *w++ = (uint8_t)HEX_LOWER_C[b >> 4];
                *w++ = (uint8_t)HEX_LOWER_C[b & 0x0F];
            }
        }
    }

    if (__builtin_expect(has_non_ascii, 0) && !is_valid_utf8_slow(src, src_len)) {
        return -1;
    }

    *w++ = '"';
    if (csv_double_quotes) *w++ = '"';
    return (ptrdiff_t)(w - dst);
}

static int write_json_csv_quoted(ErlNifEnv *env, ERL_NIF_TERM term, bin_writer_t *w, int depth) {
    ErlNifSInt64 iv;
    ErlNifBinary bin;

    if (__builtin_expect(depth > 32, 0)) return 0;

    switch (enif_term_type(env, term)) {
        case ERL_NIF_TERM_TYPE_BITSTRING:
            if (!enif_inspect_binary(env, term, &bin)) return 0;
            {
                size_t need = bin.size * 6 + 4;
                ptrdiff_t written;
                if (__builtin_expect(w->len + need > w->bin.size, 0) && !bw_ensure(w, need)) return 0;
                written = json_escape_string_inline(bin.data, bin.size, w->bin.data + w->len, 1);
                if (written < 0) return 0;
                w->len += (size_t)written;
                return 1;
            }
        case ERL_NIF_TERM_TYPE_INTEGER:
            if (!enif_get_int64(env, term, &iv)) return 0;
            if (__builtin_expect(w->len + 24 > w->bin.size, 0) && !bw_ensure(w, 24)) return 0;
            w->len += format_i64_inline((int64_t)iv, w->bin.data + w->len);
            return 1;
        case ERL_NIF_TERM_TYPE_ATOM:
            if (term == ATOM_TRUE) return bw_bytes(w, (const uint8_t *)"true", 4);
            if (term == ATOM_FALSE) return bw_bytes(w, (const uint8_t *)"false", 5);
            if (term == ATOM_NIL) return bw_bytes(w, (const uint8_t *)"null", 4);
            return 0;
        case ERL_NIF_TERM_TYPE_LIST: {
            ERL_NIF_TERM head, tail = term;
            int first = 1;
            if (!bw_byte(w, '[')) return 0;
            while (enif_get_list_cell(env, tail, &head, &tail)) {
                if (!first && !bw_byte(w, ',')) return 0;
                first = 0;
                if (!write_json_csv_quoted(env, head, w, depth + 1)) return 0;
            }
            if (!enif_is_empty_list(env, tail)) return 0;
            return bw_byte(w, ']');
        }
        case ERL_NIF_TERM_TYPE_MAP: {
            size_t map_sz = 0;
            ErlNifMapIterator iter;
            ERL_NIF_TERM k, v;

            if (!enif_get_map_size(env, term, &map_sz)) return 0;
            if (map_sz == 0) return bw_bytes(w, (const uint8_t *)"{}", 2);

            if (map_sz == 1) {
                if (!enif_map_iterator_create(env, term, &iter, ERL_NIF_MAP_ITERATOR_FIRST)) return 0;
                if (!enif_map_iterator_get_pair(env, &iter, &k, &v) || !enif_inspect_binary(env, k, &bin)) {
                    enif_map_iterator_destroy(env, &iter);
                    return 0;
                }
                enif_map_iterator_destroy(env, &iter);
                {
                    size_t need = bin.size * 6 + 6;
                    ptrdiff_t written;
                    if (__builtin_expect(w->len + need > w->bin.size, 0) && !bw_ensure(w, need)) return 0;
                    w->bin.data[w->len++] = '{';
                    written = json_escape_string_inline(bin.data, bin.size, w->bin.data + w->len, 1);
                    if (written < 0) return 0;
                    w->len += (size_t)written;
                    w->bin.data[w->len++] = ':';
                }
                if (!write_json_csv_quoted(env, v, w, depth + 1)) return 0;
                return bw_byte(w, '}');
            }

            if (map_sz == 2) {
                map_entry_t e[2];
                size_t idx = 0;
                if (!enif_map_iterator_create(env, term, &iter, ERL_NIF_MAP_ITERATOR_FIRST)) return 0;
                while (enif_map_iterator_get_pair(env, &iter, &k, &v)) {
                    if (idx >= 2 || !enif_inspect_binary(env, k, &e[idx].key)) {
                        enif_map_iterator_destroy(env, &iter);
                        return 0;
                    }
                    e[idx].val = v;
                    idx++;
                    enif_map_iterator_next(env, &iter);
                }
                enif_map_iterator_destroy(env, &iter);
                if (idx != 2) return 0;
                if (cmp_map_entry_inline(&e[0], &e[1]) > 0) {
                    map_entry_t tmp = e[0];
                    e[0] = e[1];
                    e[1] = tmp;
                }
                if (!bw_byte(w, '{')) return 0;
                for (idx = 0; idx < 2; idx++) {
                    size_t need = e[idx].key.size * 6 + 6;
                    ptrdiff_t written;
                    if (__builtin_expect(w->len + need > w->bin.size, 0) && !bw_ensure(w, need)) return 0;
                    if (idx > 0) w->bin.data[w->len++] = ',';
                    written = json_escape_string_inline(e[idx].key.data, e[idx].key.size, w->bin.data + w->len, 1);
                    if (written < 0) return 0;
                    w->len += (size_t)written;
                    w->bin.data[w->len++] = ':';
                    if (!write_json_csv_quoted(env, e[idx].val, w, depth + 1)) return 0;
                }
                return bw_byte(w, '}');
            }

            {
                map_entry_t stack_entries[16];
                map_entry_t *entries = (map_sz <= 16) ? stack_entries : (map_entry_t *)enif_alloc(map_sz * sizeof(map_entry_t));
                size_t idx = 0;
                int ok = 1;
                if (!entries) return 0;
                if (!enif_map_iterator_create(env, term, &iter, ERL_NIF_MAP_ITERATOR_FIRST)) {
                    if (entries != stack_entries) enif_free(entries);
                    return 0;
                }
                while (enif_map_iterator_get_pair(env, &iter, &k, &v)) {
                    if (idx >= map_sz || !enif_inspect_binary(env, k, &entries[idx].key)) {
                        ok = 0;
                        break;
                    }
                    entries[idx].val = v;
                    idx++;
                    enif_map_iterator_next(env, &iter);
                }
                enif_map_iterator_destroy(env, &iter);
                if (ok && idx == map_sz) {
                    if (map_sz <= 16) {
                        size_t i, j;
                        for (i = 1; i < map_sz; i++) {
                            map_entry_t cur = entries[i];
                            j = i;
                            while (j > 0 && cmp_map_entry_inline(&entries[j - 1], &cur) > 0) {
                                entries[j] = entries[j - 1];
                                j--;
                            }
                            entries[j] = cur;
                        }
                    } else {
                        qsort(entries, map_sz, sizeof(map_entry_t), cmp_map_entry);
                    }
                    if (!bw_byte(w, '{')) ok = 0;
                    for (idx = 0; ok && idx < map_sz; idx++) {
                        size_t need = entries[idx].key.size * 6 + 6;
                        ptrdiff_t written;
                        if (__builtin_expect(w->len + need > w->bin.size, 0) && !bw_ensure(w, need)) { ok = 0; break; }
                        if (idx > 0) w->bin.data[w->len++] = ',';
                        written = json_escape_string_inline(entries[idx].key.data, entries[idx].key.size, w->bin.data + w->len, 1);
                        if (written < 0) { ok = 0; break; }
                        w->len += (size_t)written;
                        w->bin.data[w->len++] = ':';
                        if (!write_json_csv_quoted(env, entries[idx].val, w, depth + 1)) { ok = 0; break; }
                    }
                    if (ok && !bw_byte(w, '}')) ok = 0;
                } else {
                    ok = 0;
                }
                if (entries != stack_entries) enif_free(entries);
                return ok;
            }
        }
        default:
            return 0;
    }
}

static int write_nested_json(ErlNifEnv *env, ERL_NIF_TERM term, scratch_buf_t *sb, int depth) {
    ErlNifSInt64 iv;
    ErlNifBinary bin;

    if (depth > 32) return 0;
    if (enif_is_identical(term, ATOM_NIL)) {
        return sb_bytes(sb, (const uint8_t *)"null", 4);
    }
    if (enif_is_identical(term, ATOM_TRUE)) {
        return sb_bytes(sb, (const uint8_t *)"true", 4);
    }
    if (enif_is_identical(term, ATOM_FALSE)) {
        return sb_bytes(sb, (const uint8_t *)"false", 5);
    }
    if (enif_get_int64(env, term, &iv)) {
        if (!sb_ensure(sb, 24)) return 0;
        sb->len += format_i64_inline((int64_t)iv, sb->data + sb->len);
        return 1;
    }
    if (enif_inspect_binary(env, term, &bin)) {
        size_t need = bin.size * 6 + 4;
        ptrdiff_t written;
        if (!sb_ensure(sb, need)) return 0;
        written = json_escape_string_inline(bin.data, bin.size, sb->data + sb->len, 0);
        if (written < 0) return 0;
        sb->len += (size_t)written;
        return 1;
    }
    if (enif_is_list(env, term)) {
        ERL_NIF_TERM head, tail = term;
        int first = 1;
        if (!sb_byte(sb, '[')) return 0;
        while (enif_get_list_cell(env, tail, &head, &tail)) {
            if (!first && !sb_byte(sb, ',')) return 0;
            first = 0;
            if (!write_nested_json(env, head, sb, depth + 1)) return 0;
        }
        if (!enif_is_empty_list(env, tail)) return 0;
        return sb_byte(sb, ']');
    }
    if (enif_is_map(env, term)) {
        size_t map_sz = 0;
        ErlNifMapIterator iter;
        ERL_NIF_TERM k, v;

        if (!enif_get_map_size(env, term, &map_sz)) return 0;
        if (map_sz == 0) return sb_bytes(sb, (const uint8_t *)"{}", 2);

        if (map_sz == 1) {
            if (!enif_map_iterator_create(env, term, &iter, ERL_NIF_MAP_ITERATOR_FIRST)) return 0;
            if (!enif_map_iterator_get_pair(env, &iter, &k, &v) || !enif_inspect_binary(env, k, &bin)) {
                enif_map_iterator_destroy(env, &iter);
                return 0;
            }
            enif_map_iterator_destroy(env, &iter);
            if (!sb_byte(sb, '{')) return 0;
            {
                size_t need = bin.size * 6 + 4;
                ptrdiff_t written;
                if (!sb_ensure(sb, need)) return 0;
                written = json_escape_string_inline(bin.data, bin.size, sb->data + sb->len, 0);
                if (written < 0) return 0;
                sb->len += (size_t)written;
            }
            if (!sb_byte(sb, ':')) return 0;
            if (!write_nested_json(env, v, sb, depth + 1)) return 0;
            return sb_byte(sb, '}');
        }

        if (map_sz == 2) {
            map_entry_t e[2];
            size_t idx = 0;
            if (!enif_map_iterator_create(env, term, &iter, ERL_NIF_MAP_ITERATOR_FIRST)) return 0;
            while (enif_map_iterator_get_pair(env, &iter, &k, &v)) {
                if (idx >= 2 || !enif_inspect_binary(env, k, &e[idx].key)) {
                    enif_map_iterator_destroy(env, &iter);
                    return 0;
                }
                e[idx].val = v;
                idx++;
                enif_map_iterator_next(env, &iter);
            }
            enif_map_iterator_destroy(env, &iter);
            if (idx != 2) return 0;
            if (cmp_map_entry_inline(&e[0], &e[1]) > 0) {
                map_entry_t tmp = e[0];
                e[0] = e[1];
                e[1] = tmp;
            }
            if (!sb_byte(sb, '{')) return 0;
            for (idx = 0; idx < 2; idx++) {
                size_t need = e[idx].key.size * 6 + 4;
                ptrdiff_t written;
                if (idx > 0 && !sb_byte(sb, ',')) return 0;
                if (!sb_ensure(sb, need)) return 0;
                written = json_escape_string_inline(e[idx].key.data, e[idx].key.size, sb->data + sb->len, 0);
                if (written < 0) return 0;
                sb->len += (size_t)written;
                if (!sb_byte(sb, ':')) return 0;
                if (!write_nested_json(env, e[idx].val, sb, depth + 1)) return 0;
            }
            return sb_byte(sb, '}');
        }

        {
            map_entry_t stack_entries[16];
            map_entry_t *entries = (map_sz <= 16) ? stack_entries : (map_entry_t *)enif_alloc(map_sz * sizeof(map_entry_t));
            size_t idx = 0;
            int ok = 1;
            if (!entries) return 0;
            if (!enif_map_iterator_create(env, term, &iter, ERL_NIF_MAP_ITERATOR_FIRST)) {
                if (entries != stack_entries) enif_free(entries);
                return 0;
            }
            while (enif_map_iterator_get_pair(env, &iter, &k, &v)) {
                if (idx >= map_sz || !enif_inspect_binary(env, k, &entries[idx].key)) {
                    ok = 0;
                    break;
                }
                entries[idx].val = v;
                idx++;
                enif_map_iterator_next(env, &iter);
            }
            enif_map_iterator_destroy(env, &iter);
            if (ok && idx == map_sz) {
                qsort(entries, map_sz, sizeof(map_entry_t), cmp_map_entry);
                if (!sb_byte(sb, '{')) ok = 0;
                for (idx = 0; ok && idx < map_sz; idx++) {
                    size_t need = entries[idx].key.size * 6 + 4;
                    ptrdiff_t written;
                    if (idx > 0 && !sb_byte(sb, ',')) { ok = 0; break; }
                    if (!sb_ensure(sb, need)) { ok = 0; break; }
                    written = json_escape_string_inline(entries[idx].key.data, entries[idx].key.size, sb->data + sb->len, 0);
                    if (written < 0) { ok = 0; break; }
                    sb->len += (size_t)written;
                    if (!sb_byte(sb, ':')) { ok = 0; break; }
                    if (!write_nested_json(env, entries[idx].val, sb, depth + 1)) { ok = 0; break; }
                }
                if (ok && !sb_byte(sb, '}')) ok = 0;
            } else {
                ok = 0;
            }
            if (entries != stack_entries) enif_free(entries);
            return ok;
        }
    }
    return 0;
}

static inline int write_delimited_bytes(bin_writer_t *w, const uint8_t *data, size_t len, const uint8_t scan_tbl[256]) {
    uint8_t flags;
    if (len == 0) return 1;
    flags = delimited_scan_inline(data, len, scan_tbl);
    if (flags & FLAG_FALLBACK) return 0;

    if ((flags & FLAG_NEEDS_QUOTE) == 0) {
        size_t extra = len + ((flags & FLAG_FORMULA_LEAD) ? 1 : 0);
        if (w->len + extra > w->bin.size && !bw_ensure(w, extra)) return 0;
        if (flags & FLAG_FORMULA_LEAD) w->bin.data[w->len++] = '\'';
        memcpy(w->bin.data + w->len, data, len);
        w->len += len;
        return 1;
    }

    if ((flags & FLAG_HAS_QUOTE) == 0) {
        size_t extra = len + 2 + ((flags & FLAG_FORMULA_LEAD) ? 1 : 0);
        if (w->len + extra > w->bin.size && !bw_ensure(w, extra)) return 0;
        w->bin.data[w->len++] = '"';
        if (flags & FLAG_FORMULA_LEAD) w->bin.data[w->len++] = '\'';
        memcpy(w->bin.data + w->len, data, len);
        w->len += len;
        w->bin.data[w->len++] = '"';
        return 1;
    }

    if (w->len + len * 2 + 3 > w->bin.size && !bw_ensure(w, len * 2 + 3)) return 0;
    {
        uint8_t *dst = w->bin.data + w->len;
        *dst++ = '"';
        if (flags & FLAG_FORMULA_LEAD) *dst++ = '\'';
        if (len <= 64) {
            for (size_t i = 0; i < len; i++) {
                uint8_t b = data[i];
                *dst++ = b;
                if (b == '"') *dst++ = '"';
            }
        } else {
            const uint8_t *p = data;
            const uint8_t *end = data + len;
            while (p < end) {
                const uint8_t *q = (const uint8_t *)memchr(p, '"', (size_t)(end - p));
                if (!q) {
                    size_t rem = (size_t)(end - p);
                    memcpy(dst, p, rem);
                    dst += rem;
                    break;
                }
                if (q > p) {
                    size_t chunk = (size_t)(q - p);
                    memcpy(dst, p, chunk);
                    dst += chunk;
                }
                *dst++ = '"';
                *dst++ = '"';
                p = q + 1;
            }
        }
        *dst++ = '"';
        w->len = (size_t)(dst - w->bin.data);
    }
    return 1;
}

static inline int write_delimited_cell(
    ErlNifEnv *env,
    bin_writer_t *w,
    scratch_buf_t *sb,
    ERL_NIF_TERM cell,
    uint8_t sep,
    const uint8_t scan_tbl[256]
) {
    ErlNifBinary bin;
    ErlNifSInt64 iv;

    if (cell == ATOM_NIL) return 1;
    if (cell == ATOM_TRUE) return bw_bytes(w, (const uint8_t *)"true", 4);
    if (cell == ATOM_FALSE) return bw_bytes(w, (const uint8_t *)"false", 5);

    switch (enif_term_type(env, cell)) {
        case ERL_NIF_TERM_TYPE_BITSTRING:
            if (!enif_inspect_binary(env, cell, &bin)) return 0;
            return write_delimited_bytes(w, bin.data, bin.size, scan_tbl);

        case ERL_NIF_TERM_TYPE_INTEGER:
            if (!enif_get_int64(env, cell, &iv)) return 0;
            if (__builtin_expect(w->len + 25 > w->bin.size, 0) && !bw_ensure(w, 25)) return 0;
            if (iv < 0) w->bin.data[w->len++] = '\'';
            w->len += format_i64_inline((int64_t)iv, w->bin.data + w->len);
            return 1;

        case ERL_NIF_TERM_TYPE_ATOM:
            if (cell == ATOM_NIL) return 1;
            if (cell == ATOM_TRUE) return bw_bytes(w, (const uint8_t *)"true", 4);
            if (cell == ATOM_FALSE) return bw_bytes(w, (const uint8_t *)"false", 5);
            return 0;

        case ERL_NIF_TERM_TYPE_MAP: {
            size_t map_sz = 0;
            if (!enif_get_map_size(env, cell, &map_sz)) return 0;
            if (map_sz == 0) {
                return bw_bytes(w, (const uint8_t *)"{}", 2);
            }
            if (!bw_byte(w, '"')) return 0;
            if (!write_json_csv_quoted(env, cell, w, 0)) return 0;
            return bw_byte(w, '"');
        }

        case ERL_NIF_TERM_TYPE_LIST: {
            ERL_NIF_TERM first_el, rest_el;
            if (!enif_get_list_cell(env, cell, &first_el, &rest_el)) {
                return bw_bytes(w, (const uint8_t *)"[]", 2);
            }
            int guaranteed_quoted = 0;
            if (sep == ',' && !enif_is_empty_list(env, rest_el)) {
                guaranteed_quoted = 1;
            } else {
                ErlNifTermType ft = enif_term_type(env, first_el);
                if (ft == ERL_NIF_TERM_TYPE_BITSTRING) {
                    guaranteed_quoted = 1;
                } else if (ft == ERL_NIF_TERM_TYPE_MAP) {
                    size_t msz = 0;
                    if (enif_get_map_size(env, first_el, &msz) && msz > 0) guaranteed_quoted = 1;
                }
            }
            if (guaranteed_quoted) {
                if (!bw_bytes(w, (const uint8_t *)"\"[", 2)) return 0;
                if (!write_json_csv_quoted(env, first_el, w, 1)) return 0;
                while (enif_get_list_cell(env, rest_el, &first_el, &rest_el)) {
                    if (!bw_byte(w, ',')) return 0;
                    if (!write_json_csv_quoted(env, first_el, w, 1)) return 0;
                }
                if (!enif_is_empty_list(env, rest_el)) return 0;
                return bw_bytes(w, (const uint8_t *)"]\"", 2);
            }
            sb->len = 0;
            if (!write_nested_json(env, cell, sb, 0)) return 0;
            return write_delimited_bytes(w, sb->data, sb->len, scan_tbl);
        }

        default:
            return 0;
    }
}

static void delimited_scan_table(uint8_t scan_tbl[256], uint8_t sep) {
    memset(scan_tbl, 0, 128);
    memset(scan_tbl + 128, FLAG_NEEDS_QUOTE | FLAG_NON_ASCII, 128);
    scan_tbl[sep] = FLAG_NEEDS_QUOTE;
    scan_tbl['\t'] = FLAG_NEEDS_QUOTE;
    scan_tbl['\r'] = FLAG_NEEDS_QUOTE;
    scan_tbl['\n'] = FLAG_NEEDS_QUOTE;
    scan_tbl['"'] = FLAG_NEEDS_QUOTE | FLAG_HAS_QUOTE;
}

static ERL_NIF_TERM encode_delimited_impl(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    unsigned col_count = 0;
    unsigned row_count = 0;
    unsigned sep_u = 0;
    uint8_t sep;
    uint8_t scan_tbl[256];
    bin_writer_t out = {{0}, 0, 0};
    scratch_buf_t scratch = {NULL, 0, 0};
    ERL_NIF_TERM head, tail;
    unsigned c = 0;
    size_t est_bytes;

    (void)argc;
    if (!enif_get_uint(env, argv[2], &col_count) || col_count == 0) return ATOM_FALLBACK;
    if (!enif_get_uint(env, argv[3], &row_count)) return ATOM_FALLBACK;
    if (!enif_get_uint(env, argv[4], &sep_u) || sep_u > 127) return ATOM_FALLBACK;
    sep = (uint8_t)sep_u;

    delimited_scan_table(scan_tbl, sep);

    {
        size_t per_row = (size_t)col_count * 12;
        if (per_row < 32) per_row = 32;
        est_bytes = (size_t)row_count * per_row + 256;
        if (est_bytes > 64 * 1024 * 1024) est_bytes = 64 * 1024 * 1024;
    }
    if (!bw_init(&out, est_bytes)) return ATOM_FALLBACK;

    /* Encode headers */
    tail = argv[0];
    while (enif_get_list_cell(env, tail, &head, &tail)) {
        ErlNifBinary hbin;
        if (c >= col_count) goto fallback;
        if (c > 0 && !bw_byte(&out, sep)) goto fallback;
        if (!enif_inspect_binary(env, head, &hbin)) goto fallback;
        if (!write_delimited_bytes(&out, hbin.data, hbin.size, scan_tbl)) goto fallback;
        c++;
    }
    if (!enif_is_empty_list(env, tail) || c != col_count) goto fallback;
    if (!bw_bytes(&out, (const uint8_t *)"\r\n", 2)) goto fallback;

    /* Encode rows */
    tail = argv[1];
    while (enif_get_list_cell(env, tail, &head, &tail)) {
        ERL_NIF_TERM cell_head, cell_tail = head;
        c = 0;
        while (enif_get_list_cell(env, cell_tail, &cell_head, &cell_tail)) {
            if (c >= col_count) goto fallback;
            if (c > 0 && !bw_byte(&out, sep)) goto fallback;
            if (!write_delimited_cell(env, &out, &scratch, cell_head, sep, scan_tbl)) goto fallback;
            c++;
        }
        if (!enif_is_empty_list(env, cell_tail) || c != col_count) goto fallback;
        if (!bw_bytes(&out, (const uint8_t *)"\r\n", 2)) goto fallback;
    }
    if (!enif_is_empty_list(env, tail)) goto fallback;

    if (scratch.data) enif_free(scratch.data);
    if (!enif_realloc_binary(&out.bin, out.len)) {
        bw_free(&out);
        return ATOM_FALLBACK;
    }
    out.allocated = 0;
    return enif_make_tuple2(env, ATOM_OK, enif_make_binary(env, &out.bin));

fallback:
    if (scratch.data) enif_free(scratch.data);
    bw_free(&out);
    return ATOM_FALLBACK;
}

/*
 * encode_delimited_chunk(Rows, ColCount, Sep, MaxBytes) -> {ok, Chunk, Rest} | fallback
 *
 * Streaming chunk encoder: encodes body rows (no header) from the head of
 * Rows, each terminated by CRLF, until at least MaxBytes are written or the
 * list ends, and returns the unconsumed tail of the same list. Nothing is
 * copied or allocated on the caller's heap, so walking a large row list chunk
 * by chunk costs no more than one encode_delimited/5 call. Cell rules are
 * exactly those of encode_delimited/5.
 */
static ERL_NIF_TERM encode_delimited_chunk_impl(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    unsigned col_count = 0;
    unsigned sep_u = 0;
    unsigned long max_bytes = 0;
    uint8_t sep;
    uint8_t scan_tbl[256];
    bin_writer_t out = {{0}, 0, 0};
    scratch_buf_t scratch = {NULL, 0, 0};
    ERL_NIF_TERM head, next, tail;
    size_t est_bytes;

    (void)argc;
    if (!enif_get_uint(env, argv[1], &col_count) || col_count == 0) return ATOM_FALLBACK;
    if (!enif_get_uint(env, argv[2], &sep_u) || sep_u > 127) return ATOM_FALLBACK;
    if (!enif_get_ulong(env, argv[3], &max_bytes) || max_bytes == 0) return ATOM_FALLBACK;
    sep = (uint8_t)sep_u;
    delimited_scan_table(scan_tbl, sep);

    est_bytes = (size_t)max_bytes + 512;
    if (est_bytes > 64 * 1024 * 1024) est_bytes = 64 * 1024 * 1024;
    if (!bw_init(&out, est_bytes)) return ATOM_FALLBACK;

    tail = argv[0];
    while (out.len < (size_t)max_bytes) {
        ERL_NIF_TERM cell_head, cell_tail;
        unsigned c = 0;

        if (!enif_get_list_cell(env, tail, &head, &next)) {
            if (!enif_is_empty_list(env, tail)) goto fallback;
            break;
        }

        cell_tail = head;
        while (enif_get_list_cell(env, cell_tail, &cell_head, &cell_tail)) {
            if (c >= col_count) goto fallback;
            if (c > 0 && !bw_byte(&out, sep)) goto fallback;
            if (!write_delimited_cell(env, &out, &scratch, cell_head, sep, scan_tbl)) goto fallback;
            c++;
        }
        if (!enif_is_empty_list(env, cell_tail) || c != col_count) goto fallback;
        if (!bw_bytes(&out, (const uint8_t *)"\r\n", 2)) goto fallback;
        tail = next;
    }

    if (scratch.data) enif_free(scratch.data);
    out.allocated = 0;
    if (out.bin.size - out.len <= 2048) {
        ERL_NIF_TERM full_bin = enif_make_binary(env, &out.bin);
        ERL_NIF_TERM slice = (out.len == out.bin.size)
            ? full_bin
            : enif_make_sub_binary(env, full_bin, 0, out.len);
        return enif_make_tuple3(env, ATOM_OK, slice, tail);
    }
    if (!enif_realloc_binary(&out.bin, out.len)) {
        enif_release_binary(&out.bin);
        return ATOM_FALLBACK;
    }
    return enif_make_tuple3(env, ATOM_OK, enif_make_binary(env, &out.bin), tail);

fallback:
    if (scratch.data) enif_free(scratch.data);
    bw_free(&out);
    return ATOM_FALLBACK;
}

#include "rules_nif.c"

static ErlNifFunc nif_funcs[] = {
    {"run_series",             3, run_series_impl,       0},
    {"run_series_dirty",       3, run_series_impl,       ERL_NIF_DIRTY_JOB_CPU_BOUND},
    {"run_column",             4, run_column_impl,       0},
    {"run_column_dirty",       4, run_column_impl,       ERL_NIF_DIRTY_JOB_CPU_BOUND},
    {"encode_delimited_nif",   5, encode_delimited_impl, 0},
    {"encode_delimited_dirty", 5, encode_delimited_impl, ERL_NIF_DIRTY_JOB_CPU_BOUND},
    {"encode_delimited_chunk_nif",   4, encode_delimited_chunk_impl, 0},
    {"encode_delimited_chunk_dirty", 4, encode_delimited_chunk_impl, ERL_NIF_DIRTY_JOB_CPU_BOUND},
    {"compile_rules_group_nif", 1, compile_rules_group_impl, 0},
    {"eval_rules_group_nif",    6, eval_rules_group_impl,    0}
};

ERL_NIF_INIT(Elixir.Selecto.Analytics.Native, nif_funcs, load_nif, NULL, NULL, NULL)
