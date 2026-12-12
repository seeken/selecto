#![allow(clippy::missing_safety_doc)]

use core::slice;

pub const KIND_NIL: u8 = 0;
pub const KIND_INT: u8 = 1;
pub const KIND_FLOAT: u8 = 2;

pub const OP_PERCENT_OF_TOTAL: i32 = 1;
pub const OP_PERCENT_CHANGE: i32 = 2;
pub const OP_PERCENTAGE_POINT_CHANGE: i32 = 3;
pub const OP_INDEX_TO_FIRST: i32 = 4;
pub const OP_CUMULATIVE: i32 = 5;
pub const OP_MOVING_AVERAGE: i32 = 6;
pub const OP_EXPONENTIAL_MOVING_AVERAGE: i32 = 7;
pub const OP_MIN_MAX: i32 = 8;
pub const OP_Z_SCORE: i32 = 9;

#[repr(C)]
pub struct OpSpec {
    pub code: i32,
    pub param: f64,
}

const MAX_WINDOW: usize = 365;

fn moving_average_int_van_herk(
    ivals: &[i64],
    kinds: &[u8],
    window: usize,
    out_f: &mut [f64],
    out_k: &mut [u8],
) {
    let n = ivals.len();
    if n == 0 || window > MAX_WINDOW {
        return;
    }
    let mut prev_suffix_sum = [0i128; MAX_WINDOW];
    let mut prev_suffix_cnt = [0u32; MAX_WINDOW];

    let mut b = 0usize;
    while b < n {
        let end = (b + window).min(n);
        let blk_len = end - b;
        let mut p_sum = 0i128;
        let mut p_cnt = 0u32;

        for k in 0..blk_len {
            let idx = b + k;
            if kinds[idx] != KIND_NIL {
                p_sum += ivals[idx] as i128;
                p_cnt += 1;
                let (total, cnt) = if b == 0 || k + 1 == window {
                    (p_sum, p_cnt)
                } else {
                    (prev_suffix_sum[k + 1] + p_sum, prev_suffix_cnt[k + 1] + p_cnt)
                };
                out_k[idx] = KIND_FLOAT;
                out_f[idx] = (total as f64) / (cnt as f64);
            } else {
                out_k[idx] = KIND_NIL;
                out_f[idx] = 0.0;
            }
        }

        if end < n {
            let mut s_sum = 0i128;
            let mut s_cnt = 0u32;
            for k in (0..blk_len).rev() {
                let idx = b + k;
                if kinds[idx] != KIND_NIL {
                    s_sum += ivals[idx] as i128;
                    s_cnt += 1;
                }
                prev_suffix_sum[k] = s_sum;
                prev_suffix_cnt[k] = s_cnt;
            }
        }
        b = end;
    }
}

fn moving_average_float_van_herk(
    fvals: &[f64],
    kinds: &[u8],
    window: usize,
    out_f: &mut [f64],
    out_k: &mut [u8],
) {
    let n = fvals.len();
    if n == 0 || window > MAX_WINDOW {
        return;
    }
    let mut prev_suffix_sum = [0.0f64; MAX_WINDOW];
    let mut prev_suffix_cnt = [0u32; MAX_WINDOW];

    let mut b = 0usize;
    while b < n {
        let end = (b + window).min(n);
        let blk_len = end - b;
        let mut p_sum = 0.0f64;
        let mut p_cnt = 0u32;

        for k in 0..blk_len {
            let idx = b + k;
            if kinds[idx] != KIND_NIL {
                p_sum += fvals[idx];
                p_cnt += 1;
                let (total, cnt) = if b == 0 || k + 1 == window {
                    (p_sum, p_cnt)
                } else {
                    (prev_suffix_sum[k + 1] + p_sum, prev_suffix_cnt[k + 1] + p_cnt)
                };
                out_k[idx] = KIND_FLOAT;
                out_f[idx] = total / (cnt as f64);
            } else {
                out_k[idx] = KIND_NIL;
                out_f[idx] = 0.0;
            }
        }

        if end < n {
            let mut s_sum = 0.0f64;
            let mut s_cnt = 0u32;
            for k in (0..blk_len).rev() {
                let idx = b + k;
                if kinds[idx] != KIND_NIL {
                    s_sum += fvals[idx];
                    s_cnt += 1;
                }
                prev_suffix_sum[k] = s_sum;
                prev_suffix_cnt[k] = s_cnt;
            }
        }
        b = end;
    }
}

fn moving_average_float_exact_ltr(
    fvals: &[f64],
    kinds: &[u8],
    window: usize,
    out_f: &mut [f64],
    out_k: &mut [u8],
) {
    let n = fvals.len();
    for i in 0..n {
        if kinds[i] == KIND_NIL {
            out_k[i] = KIND_NIL;
            out_f[i] = 0.0;
            continue;
        }
        let start = (i + 1).saturating_sub(window);
        let mut sum = 0.0f64;
        let mut cnt = 0usize;
        for j in start..=i {
            if kinds[j] != KIND_NIL {
                sum += fvals[j];
                cnt += 1;
            }
        }
        if cnt > 0 {
            out_k[i] = KIND_FLOAT;
            out_f[i] = sum / (cnt as f64);
        } else {
            out_k[i] = KIND_NIL;
            out_f[i] = 0.0;
        }
    }
}

/// Runs the ordered analytics ops in-place over `(cur_f, cur_i, kinds)`.
///
/// On entry:
/// - `kinds[idx]` is `KIND_NIL`, `KIND_INT`, or `KIND_FLOAT`.
/// - For `KIND_INT`, `cur_i[idx]` holds the exact `i64` and `cur_f[idx]` holds `cur_i[idx] as f64`.
/// - For `KIND_FLOAT`, `cur_f[idx]` holds the exact `f64`.
///
/// On exit (when `n_ops > 0`):
/// - Every non-nil element has `kinds[idx] == KIND_FLOAT` and its value in `cur_f[idx]`.
///
/// Returns `1` on success, `0` on invalid op/parameter.
#[no_mangle]
pub unsafe extern "C" fn selecto_rust_analytics_run(
    n: usize,
    cur_f_ptr: *mut f64,
    cur_i_ptr: *mut i64,
    kinds_ptr: *mut u8,
    scratch_f_ptr: *mut f64,
    scratch_k_ptr: *mut u8,
    n_ops: usize,
    ops_ptr: *const OpSpec,
) -> i32 {
    if n == 0 || n_ops == 0 {
        return 1;
    }
    if cur_f_ptr.is_null()
        || cur_i_ptr.is_null()
        || kinds_ptr.is_null()
        || scratch_f_ptr.is_null()
        || scratch_k_ptr.is_null()
        || ops_ptr.is_null()
    {
        return 0;
    }

    let cur_f = slice::from_raw_parts_mut(cur_f_ptr, n);
    let cur_i = slice::from_raw_parts_mut(cur_i_ptr, n);
    let kinds = slice::from_raw_parts_mut(kinds_ptr, n);
    let scratch_f = slice::from_raw_parts_mut(scratch_f_ptr, n);
    let scratch_k = slice::from_raw_parts_mut(scratch_k_ptr, n);
    let ops = slice::from_raw_parts(ops_ptr, n_ops);

    let mut all_int = kinds.iter().all(|&k| k != KIND_FLOAT);

    for op in ops {
        match op.code {
            OP_PERCENT_OF_TOTAL => {
                let total: f64 = if all_int {
                    let mut s = 0i128;
                    for i in 0..n {
                        if kinds[i] != KIND_NIL {
                            s += cur_i[i] as i128;
                        }
                    }
                    s as f64
                } else {
                    let mut s = 0.0f64;
                    for i in 0..n {
                        if kinds[i] != KIND_NIL {
                            s += cur_f[i];
                        }
                    }
                    s
                };
                if total == 0.0 {
                    kinds.fill(KIND_NIL);
                } else {
                    for i in 0..n {
                        if kinds[i] != KIND_NIL {
                            cur_f[i] = (cur_f[i] / total) * 100.0;
                            kinds[i] = KIND_FLOAT;
                        }
                    }
                }
                all_int = false;
            }
            OP_PERCENT_CHANGE => {
                scratch_k[0] = KIND_NIL;
                scratch_f[0] = 0.0;
                for i in 1..n {
                    if kinds[i] == KIND_NIL || kinds[i - 1] == KIND_NIL || cur_f[i - 1] == 0.0 {
                        scratch_k[i] = KIND_NIL;
                        scratch_f[i] = 0.0;
                    } else {
                        scratch_k[i] = KIND_FLOAT;
                        scratch_f[i] = ((cur_f[i] - cur_f[i - 1]) / cur_f[i - 1]) * 100.0;
                    }
                }
                cur_f.copy_from_slice(scratch_f);
                kinds.copy_from_slice(scratch_k);
                all_int = false;
            }
            OP_PERCENTAGE_POINT_CHANGE => {
                scratch_k[0] = KIND_NIL;
                scratch_f[0] = 0.0;
                for i in 1..n {
                    if kinds[i] == KIND_NIL || kinds[i - 1] == KIND_NIL {
                        scratch_k[i] = KIND_NIL;
                        scratch_f[i] = 0.0;
                    } else {
                        scratch_k[i] = KIND_FLOAT;
                        scratch_f[i] = cur_f[i] - cur_f[i - 1];
                    }
                }
                cur_f.copy_from_slice(scratch_f);
                kinds.copy_from_slice(scratch_k);
                all_int = false;
            }
            OP_INDEX_TO_FIRST => {
                let mut baseline = None;
                for i in 0..n {
                    if kinds[i] != KIND_NIL && cur_f[i] != 0.0 {
                        baseline = Some(cur_f[i]);
                        break;
                    }
                }
                match baseline {
                    None => kinds.fill(KIND_NIL),
                    Some(base) => {
                        for i in 0..n {
                            if kinds[i] != KIND_NIL {
                                cur_f[i] = (cur_f[i] / base) * 100.0;
                                kinds[i] = KIND_FLOAT;
                            }
                        }
                    }
                }
                all_int = false;
            }
            OP_CUMULATIVE => {
                let mut running = 0.0f64;
                for i in 0..n {
                    if kinds[i] != KIND_NIL {
                        running += cur_f[i];
                        cur_f[i] = running;
                        kinds[i] = KIND_FLOAT;
                    }
                }
                all_int = false;
            }
            OP_MOVING_AVERAGE => {
                let window = op.param as usize;
                if window < 2 {
                    return 0;
                }
                if all_int {
                    moving_average_int_van_herk(cur_i, kinds, window, scratch_f, scratch_k);
                } else if n <= 512 || window <= 32 {
                    moving_average_float_exact_ltr(cur_f, kinds, window, scratch_f, scratch_k);
                } else {
                    moving_average_float_van_herk(cur_f, kinds, window, scratch_f, scratch_k);
                }
                cur_f.copy_from_slice(scratch_f);
                kinds.copy_from_slice(scratch_k);
                all_int = false;
            }
            OP_EXPONENTIAL_MOVING_AVERAGE => {
                let alpha = op.param;
                let one_minus = 1.0 - alpha;
                let mut prev: Option<f64> = None;
                for i in 0..n {
                    if kinds[i] != KIND_NIL {
                        let next = match prev {
                            None => cur_f[i],
                            Some(p) => alpha * cur_f[i] + one_minus * p,
                        };
                        prev = Some(next);
                        cur_f[i] = next;
                        kinds[i] = KIND_FLOAT;
                    }
                }
                all_int = false;
            }
            OP_MIN_MAX => {
                let mut min_v = f64::INFINITY;
                let mut max_v = f64::NEG_INFINITY;
                let mut found = false;
                for i in 0..n {
                    if kinds[i] != KIND_NIL {
                        let v = cur_f[i];
                        if !found {
                            min_v = v;
                            max_v = v;
                            found = true;
                        } else {
                            if v < min_v {
                                min_v = v;
                            }
                            if v > max_v {
                                max_v = v;
                            }
                        }
                    }
                }
                if !found || max_v == min_v {
                    kinds.fill(KIND_NIL);
                } else {
                    let span = max_v - min_v;
                    for i in 0..n {
                        if kinds[i] != KIND_NIL {
                            cur_f[i] = ((cur_f[i] - min_v) / span) * 100.0;
                            kinds[i] = KIND_FLOAT;
                        }
                    }
                }
                all_int = false;
            }
            OP_Z_SCORE => {
                let mut sum = 0.0f64;
                let mut cnt = 0usize;
                for i in 0..n {
                    if kinds[i] != KIND_NIL {
                        sum += cur_f[i];
                        cnt += 1;
                    }
                }
                if cnt == 0 {
                    kinds.fill(KIND_NIL);
                } else {
                    let mean = sum / (cnt as f64);
                    let mut var_sum = 0.0f64;
                    for i in 0..n {
                        if kinds[i] != KIND_NIL {
                            let d = cur_f[i] - mean;
                            var_sum += d * d;
                        }
                    }
                    let dev = (var_sum / (cnt as f64)).sqrt();
                    if dev == 0.0 {
                        kinds.fill(KIND_NIL);
                    } else {
                        for i in 0..n {
                            if kinds[i] != KIND_NIL {
                                cur_f[i] = (cur_f[i] - mean) / dev;
                                kinds[i] = KIND_FLOAT;
                            }
                        }
                    }
                }
                all_int = false;
            }
            _ => return 0,
        }
    }

    1
}

const FLAG_NEEDS_QUOTE: u8 = 1;
const FLAG_HAS_QUOTE: u8 = 2;
const FLAG_FORMULA_LEAD: u8 = 4;
const FLAG_FALLBACK: u8 = 0x80;

#[inline]
fn is_unicode_white_space(ch: char) -> bool {
    matches!(
        ch,
        '\t' | '\n'
            | '\x0b'
            | '\x0c'
            | '\r'
            | ' '
            | '\u{0085}'
            | '\u{00A0}'
            | '\u{1680}'
            | '\u{2000}'..='\u{200A}'
            | '\u{2028}'
            | '\u{2029}'
            | '\u{202F}'
            | '\u{205F}'
            | '\u{3000}'
    )
}

#[inline]
fn formula_lead_utf8(bytes: &[u8]) -> Option<bool> {
    if bytes.is_empty() {
        return Some(false);
    }
    let first = bytes[0];
    if first == b'\t' || first == b'\r' || first == b'\n' {
        return Some(true);
    }
    if first > 0x20 && first < 0x80 {
        return Some(first == b'=' || first == b'+' || first == b'-' || first == b'@');
    }
    // Skip leading ASCII whitespace bytes first; if we hit non-ASCII, decode as UTF-8.
    let mut i = 0usize;
    while i < bytes.len() {
        let b = bytes[i];
        if b == b' ' || b == b'\t' || b == b'\n' || b == 0x0b || b == 0x0c || b == b'\r' {
            i += 1;
            continue;
        }
        if b < 0x80 {
            return Some(b == b'=' || b == b'+' || b == b'-' || b == b'@');
        }
        let s = core::str::from_utf8(&bytes[i..]).ok()?;
        for ch in s.chars() {
            if is_unicode_white_space(ch) {
                continue;
            }
            return Some(ch == '=' || ch == '+' || ch == '-' || ch == '@');
        }
        return Some(false);
    }
    Some(false)
}

/// Scans a UTF-8 cell slice and returns a bitmask of quoting & formula flags:
/// bit 0 = needs_quote, bit 1 = has_quote, bit 2 = formula_lead, bit 7 = fallback (invalid UTF-8).
#[no_mangle]
pub unsafe extern "C" fn selecto_rust_delimited_scan(
    ptr: *const u8,
    len: usize,
    sep: u8,
) -> u8 {
    if len == 0 {
        return 0;
    }
    if ptr.is_null() {
        return FLAG_FALLBACK;
    }
    let bytes = slice::from_raw_parts(ptr, len);
    let mut flags: u8 = 0;
    let mut non_ascii = false;

    for &b in bytes {
        if b == b'"' {
            flags |= FLAG_NEEDS_QUOTE | FLAG_HAS_QUOTE;
        } else if b == sep || b == b'\t' || b == b'\r' || b == b'\n' {
            flags |= FLAG_NEEDS_QUOTE;
        } else if b >= 0x80 {
            flags |= FLAG_NEEDS_QUOTE;
            non_ascii = true;
        }
    }

    if non_ascii && core::str::from_utf8(bytes).is_err() {
        return FLAG_FALLBACK;
    }

    match formula_lead_utf8(bytes) {
        Some(true) => flags |= FLAG_FORMULA_LEAD,
        Some(false) => {}
        None => return FLAG_FALLBACK,
    }

    flags
}

/// Formats a signed 64-bit integer into `out` (caller must provide >= 24 bytes).
/// Returns number of bytes written.
#[no_mangle]
pub unsafe extern "C" fn selecto_rust_format_i64(val: i64, out: *mut u8) -> usize {
    if out.is_null() {
        return 0;
    }
    let dst = slice::from_raw_parts_mut(out, 24);
    let mut tmp = [0u8; 20];
    let mut pos = 20usize;
    let neg = val < 0;
    let mut u: u64 = if neg {
        val.wrapping_neg() as u64
    } else {
        val as u64
    };
    if u == 0 {
        pos -= 1;
        tmp[pos] = b'0';
    } else {
        while u > 0 {
            pos -= 1;
            tmp[pos] = b'0' + (u % 10) as u8;
            u /= 10;
        }
    }
    let mut out_len = 0usize;
    if neg {
        dst[out_len] = b'-';
        out_len += 1;
    }
    let digits = 20 - pos;
    dst[out_len..out_len + digits].copy_from_slice(&tmp[pos..20]);
    out_len + digits
}

const HEX_LOWER: &[u8; 16] = b"0123456789abcdef";

/// Encodes a canonical JSON string literal (with surrounding quotes) into `dst`.
/// Returns bytes written, `-1` on invalid UTF-8, or `-2` if `dst_cap` is insufficient.
#[no_mangle]
pub unsafe extern "C" fn selecto_rust_json_escape_string(
    src: *const u8,
    src_len: usize,
    dst: *mut u8,
    dst_cap: usize,
) -> isize {
    if dst.is_null() || dst_cap < 2 {
        return -2;
    }
    let input = if src_len == 0 {
        &[][..]
    } else if src.is_null() {
        return -1;
    } else {
        slice::from_raw_parts(src, src_len)
    };
    // Validate UTF-8 if any non-ASCII byte appears.
    if input.iter().any(|&b| b >= 0x80) && core::str::from_utf8(input).is_err() {
        return -1;
    }
    let out = slice::from_raw_parts_mut(dst, dst_cap);
    let mut w = 0usize;
    out[w] = b'"';
    w += 1;

    let mut i = 0usize;
    while i < input.len() {
        let start = i;
        while i < input.len() {
            let b = input[i];
            if b == b'"' || b == b'\\' || b < 0x20 {
                break;
            }
            i += 1;
        }
        if i > start {
            let chunk = i - start;
            if w + chunk + 1 > dst_cap {
                return -2;
            }
            out[w..w + chunk].copy_from_slice(&input[start..i]);
            w += chunk;
        }
        if i < input.len() {
            let b = input[i];
            i += 1;
            let esc: &[u8] = match b {
                b'"' => b"\\\"",
                b'\\' => b"\\\\",
                0x08 => b"\\b",
                0x09 => b"\\t",
                0x0a => b"\\n",
                0x0c => b"\\f",
                0x0d => b"\\r",
                _ => {
                    if w + 7 > dst_cap {
                        return -2;
                    }
                    out[w] = b'\\';
                    out[w + 1] = b'u';
                    out[w + 2] = b'0';
                    out[w + 3] = b'0';
                    out[w + 4] = HEX_LOWER[(b >> 4) as usize];
                    out[w + 5] = HEX_LOWER[(b & 0x0f) as usize];
                    w += 6;
                    continue;
                }
            };
            if w + esc.len() + 1 > dst_cap {
                return -2;
            }
            out[w..w + esc.len()].copy_from_slice(esc);
            w += esc.len();
        }
    }
    if w + 1 > dst_cap {
        return -2;
    }
    out[w] = b'"';
    w += 1;
    w as isize
}
