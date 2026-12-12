#include <erl_nif.h>
#include <math.h>
#include <stdint.h>
#include <stdlib.h>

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

static ERL_NIF_TERM ATOM_OK;
static ERL_NIF_TERM ATOM_NIL;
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

static int load_nif(ErlNifEnv *env, void **priv_data, ERL_NIF_TERM load_info) {
    (void)priv_data;
    (void)load_info;
    ATOM_OK       = enif_make_atom(env, "ok");
    ATOM_NIL      = enif_make_atom(env, "nil");
    ATOM_FALLBACK = enif_make_atom(env, "fallback");
    ATOM_STRUCT   = enif_make_atom(env, "__struct__");
    ATOM_DECIMAL  = enif_make_atom(env, "Elixir.Decimal");
    ATOM_SIGN     = enif_make_atom(env, "sign");
    ATOM_COEF     = enif_make_atom(env, "coef");
    ATOM_EXP      = enif_make_atom(env, "exp");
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

static ErlNifFunc nif_funcs[] = {
    {"run_series",       3, run_series_impl, 0},
    {"run_series_dirty", 3, run_series_impl, ERL_NIF_DIRTY_JOB_CPU_BOUND},
    {"run_column",       4, run_column_impl, 0},
    {"run_column_dirty", 4, run_column_impl, ERL_NIF_DIRTY_JOB_CPU_BOUND}
};

ERL_NIF_INIT(Elixir.Selecto.Analytics.Native, nif_funcs, load_nif, NULL, NULL, NULL)
