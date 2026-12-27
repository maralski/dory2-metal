// Copyright 2026 Peter Marelas
// SPDX-License-Identifier: Apache-2.0
/// The GPU programs, in Metal's language. They are compiled when the model is loaded, so building the package needs no Metal toolchain.
///
/// A call works on `S` tokens; one SIMD group (32 threads that run in step, its "lanes") takes `T` of them. The values of the tokens of
/// a call lie side by side, four values each: value c of token t is at [(c / 4 * S + t) * 4 + c % 4]. What goes into a matrix is stored in
/// 16 bits. Both save the GPU's cache, and that is what makes a call with 8 tokens hardly slower than one with a single token.
///
/// Sizes that never change for Dory2.0-4B are written into the code: 3072 values per token, 96 value heads x 32 and 8 key heads x 64 in
/// a gated-delta layer, 24 query heads and 8 key/value heads x 128 in an attention layer, 12288 neurons in an MLP.
let kernelSource = """
#include <metal_stdlib>
using namespace metal;
#define ALL _Pragma("clang loop unroll(full)") for

constant uint T [[function_constant(0)]];          // tokens a SIMD group works on, 1 to 8; in `blocks`, tokens a threadgroup works on, 32 or 64
constant uint S [[function_constant(1)]];          // tokens in the call
constant uint R [[function_constant(2)]];          // rows of the matrix a SIMD group works on, 1 to 8
constant bool GATE [[function_constant(3)]];       // multiply each result by its gate
constant uint KIND [[function_constant(4)]];       // where the results of a matrix go:
constant bool STREAM = KIND == 0;                  //   added to the stream, or to 0 if FRESH
constant bool INPUT = KIND == 1;                   //   with the normalised stream added, to the input of a layer's main matrices
constant bool NEURONS = KIND == 2;                 //   max(result, 0)^2, to the neurons of an MLP: [neuron * S + token], and a bit per token that says if it is active
constant bool SCORES = KIND == 3;                  //   one row per token
constant bool DELTA = KIND == 4;                   //   3072 results one row per token, the others to the ring of a gated-delta layer
constant bool ATTENTION = KIND == 5;               //   3072 results one row per token, the others to the keys and values of an attention layer
constant bool ADAPTER = KIND == 6, JOINED = KIND == 7;     //   to the narrow middle of an adapter; added to the input of a layer's main matrices
constant bool FRESH [[function_constant(5)]];
constant uint M [[function_constant(6)]];          // tokens a gated-delta layer goes through at once, 1 to 8
constant bool FOUR [[function_constant(7)]];       // the weights have 4 bits, with a scale for every 32
constant bool PAIR = DELTA || ATTENTION, FOUR2 = PAIR && FOUR;      // two matrices in one go
constant bool WHOLE = !INPUT && !ADAPTER && !JOINED, SHORT = !WHOLE || ATTENTION;
constant uint ROW = 11648, RING = 48;              // numbers per token in the ring of a gated-delta layer, tokens in the ring
constant bool LONG = S > 32, LONGDELTA = LONG && DELTA;    // a call with more tokens than the ring has room for: they get a buffer of their own, `call`, and only the last go to the ring, too

struct Shape { uint columns, rows, split, position; };       // `split`: rows of the first matrix of a pair

struct Out { device float* y; device half* h; device float* more; device const float* gate, * stream, * factor, * gain, * shift; device float* call; };

static uint place(uint c, uint t) { return ((c >> 2) * S + t) * 4 + (c & 3); }

static void store(float a, uint row, uint t, Out o, constant Shape& s) {
    if (GATE) a *= o.gate[row];
    if (STREAM) { const uint at = place(row, t); o.y[at] = FRESH ? a : o.y[at] + a; }
    if (INPUT) { const uint at = place(row, t); o.h[at] = half(a + o.stream[at] * o.factor[t] * o.gain[row] + o.shift[row]); }
    if (ADAPTER) o.h[place(row, t)] = half(a);
    if (JOINED) { const uint at = place(row, t); o.h[at] = half(float(o.h[at]) + a); }
    if (NEURONS) { a = max(a, 0.0f); o.y[row * S + t] = a * a; }
    if (SCORES) o.y[t * s.rows + row] = a;
    if (PAIR && row < 3072) o.y[t * 3072 + row] = a;
    if (LONGDELTA && row >= 3072) o.call[t * ROW + row - 3072] = a;
    if (DELTA && row >= 3072 && (!LONG || t + 16 >= S)) o.more[(s.position + t) % RING * ROW + row - 3072] = a;
    if (ATTENTION && row >= 3072) o.h[(s.position + t) * 2048 + row - 3072] = half(a);
}

// ---------------------------------------------------------------- matrix x tokens, up to 8 tokens per SIMD group
// The weights are read once and used for all T tokens. A SIMD group takes R rows; its lanes share the columns. Weights are used as
// fractions of the largest one, 127 (or 8); so products and sums of 4 of them fit into 16 bits, which takes less power than 32. All
// further sums have 32 bits.
kernel void matrix(device const char4* w1 [[buffer(0)]], device const float* scale1 [[buffer(1)]], device const char4* w2 [[buffer(11), function_constant(PAIR)]], device const float* scale2 [[buffer(12), function_constant(PAIR)]],
                   device const half4* x [[buffer(2)]], device float* y [[buffer(3), function_constant(WHOLE)]], device half* h [[buffer(4), function_constant(SHORT)]], device float* more [[buffer(13), function_constant(DELTA)]], device uchar* flags [[buffer(14), function_constant(NEURONS)]], device const half* blocks1 [[buffer(15), function_constant(FOUR)]], device const half* blocks2 [[buffer(16), function_constant(FOUR2)]],
                   device const float* gate [[buffer(5), function_constant(GATE)]], device const float* stream [[buffer(6), function_constant(INPUT)]],
                   device const float* factor [[buffer(7), function_constant(INPUT)]], device const float* gain [[buffer(8), function_constant(INPUT)]],
                   device const float* shift [[buffer(9), function_constant(INPUT)]], constant Shape& s [[buffer(10)]],
                   uint2 group [[threadgroup_position_in_grid]], uint sg [[simdgroup_index_in_threadgroup]], uint sgs [[simdgroups_per_threadgroup]],
                   uint lane [[thread_index_in_simdgroup]]) {
    const uint first = (group.x * sgs + sg) * R, n = s.columns / 4, t0 = group.y * T;
    const bool second = PAIR && first >= s.split; const uint local = second ? first - s.split : first;
    device const char4* p = (second ? w2 : w1) + ulong(local) * n;
    device const float* scale = (second ? scale2 : scale1) + local;
    float sum[8][8];
    ALL (uint r = 0; r < R; r++) ALL (uint t = 0; t < T; t++) sum[r][t] = 0;
    if (FOUR) {                                  // a lane takes 8 weights at once: even ones in the lower halves of 4 bytes, odd ones in the upper halves
        device const uint* q = (device const uint*)(second ? w2 : w1) + ulong(local) * (n / 2); device const half* f = (second ? blocks2 : blocks1) + local * (n / 8);
        for (uint i = lane; i < n / 2; i += 32) {
            half4 even[8], odd[8]; float g[8];
            ALL (uint r = 0; r < R; r++) { const uint c = q[r * (n / 2) + i] ^ 0x88888888u; even[r] = half4(as_type<uchar4>(c & 0x0F0F0F0Fu)) * 0.125h - 1; odd[r] = half4(as_type<uchar4>(c >> 4 & 0x0F0F0F0Fu)) * 0.125h - 1; g[r] = f[r * (n / 8) + i / 4]; }
            ALL (uint t = 0; t < T; t++) {
                const half4 a = x[i * 2 * S + t0 + t], b = x[(i * 2 + 1) * S + t0 + t], e = half4(a.xz, b.xz), o = half4(a.yw, b.yw);
                ALL (uint r = 0; r < R; r++) sum[r][t] += g[r] * float(dot(even[r], e) + dot(odd[r], o));
            }
        }
    } else for (uint i = lane; i < n; i += 32) {
        half4 c[8];
        ALL (uint r = 0; r < R; r++) c[r] = unpack_snorm4x8_to_half(as_type<uint>(p[r * n + i]));
        ALL (uint t = 0; t < T; t++) { const half4 a = x[i * S + t0 + t]; ALL (uint r = 0; r < R; r++) sum[r][t] += float(dot(c[r], a)); }
    }
    const Out o = {y, h, more, gate, stream, factor, gain, shift, nullptr};
    ALL (uint r = 0; r < R; r++) {
        uint active = 0;
        ALL (uint t = 0; t < T; t++) {
            const float a = simd_sum(sum[r][t]) * (FOUR ? 8 : 127); active |= uint(a > 0) << t;
            if (lane == (r * T + t) % 32) store(a * scale[r], first + r, t0 + t, o, s);
        }
        if (NEURONS && lane == r) flags[t0 / 8 * 12288 + first + r] = uchar(active << t0 % 8);
    }
}

// ---------------------------------------------------------------- the same for 32 or 64 of many tokens, in blocks of 32 rows x T tokens x 64 columns
// Fetching the weights takes longer than using them, so as many tokens as fit share them. Threadgroup memory holds weights and inputs in 16 bits, which
// is exact and quicker to load; only 4-bit weights, which are multiplied by their scale here, need 32. A lane holds two numbers of an 8 x 8 matrix:
// (row, column) and (row, column + 1). Metal does not document which, but Apple's own MLX library relies on the same order.
#define HELD(m) reinterpret_cast<thread float2&>((m).thread_elements())
constant uint GROUPS = T > 32 ? 8 : 4, MINE = 32 / GROUPS;     // SIMD groups in a threadgroup, rows that each of them stores
kernel void blocks(device const char4* w1 [[buffer(0)]], device const float* scale1 [[buffer(1)]], device const char4* w2 [[buffer(11), function_constant(PAIR)]], device const float* scale2 [[buffer(12), function_constant(PAIR)]],
                   device const half4* x [[buffer(2)]], device float* y [[buffer(3), function_constant(WHOLE)]], device half* h [[buffer(4), function_constant(SHORT)]], device float* more [[buffer(13), function_constant(DELTA)]], device uchar* flags [[buffer(14), function_constant(NEURONS)]], device const half* blocks1 [[buffer(15), function_constant(FOUR)]], device const half* blocks2 [[buffer(16), function_constant(FOUR2)]],
                   device const float* gate [[buffer(5), function_constant(GATE)]], device float* call [[buffer(17), function_constant(LONGDELTA)]], constant Shape& s [[buffer(10)]],
                     threadgroup float4* W [[threadgroup(0)]], threadgroup half4* X [[threadgroup(1)]],
                   uint2 group [[threadgroup_position_in_grid]], uint sg [[simdgroup_index_in_threadgroup]], uint lane [[thread_index_in_simdgroup]]) {
    const uint first = group.x * 32, t0 = group.y * T, n = s.columns / 4, rows = (sg & 1) * 16, tokens = (sg >> 1) * 16;
    const bool second = PAIR && first >= s.split; const uint local = second ? first - s.split : first;
    device const char4* p = (second ? w2 : w1) + ulong(local) * n;
    device const float* scale = (second ? scale2 : scale1) + local;
    const uint row = (lane >> 1 & 3) + (lane >> 4) * 4, column = (lane & 1) * 2 + (lane >> 3 & 1) * 4;
    simdgroup_float8x8 sum[2][2] = {{simdgroup_float8x8(0), simdgroup_float8x8(0)}, {simdgroup_float8x8(0), simdgroup_float8x8(0)}};
    for (uint c = 0; c < n; c += 16) {
        threadgroup_barrier(mem_flags::mem_threadgroup);
        for (uint e = sg * 32 + lane; e < 512; e += GROUPS * 32) {                               // 32 rows x 16 times 4 columns
            const uint a = e / 16, b = e % 16;
            if (FOUR) {
                const uint q = ((device const ushort*)(second ? w2 : w1))[(ulong(local) + a) * n + c + b];
                W[e] = (float4((uint4(q, q >> 4, q >> 8, q >> 12) & 15) ^ 8) - 8) * float((second ? blocks2 : blocks1)[(local + a) * (n / 8) + (c + b) / 8]);
            } else ((threadgroup half4*)W)[e] = half4(p[a * n + c + b]);
        }
        for (uint e = sg * 32 + lane; e < T * 16; e += GROUPS * 32) X[e] = x[(c + e % 16) * S + t0 + e / 16];
        threadgroup_barrier(mem_flags::mem_threadgroup);
        ALL (uint k = 0; k < 8; k++) {
            simdgroup_float8x8 a[2], b[2];
            ALL (uint i = 0; i < 2; i++) {
                const uint at = (rows + 8 * i + row) * 64 + 8 * k + column;
                HELD(a[i]) = FOUR ? float2(((threadgroup const float*)W)[at], ((threadgroup const float*)W)[at + 1]) : float2(((threadgroup const half*)W)[at], ((threadgroup const half*)W)[at + 1]);
                threadgroup const half* z = (threadgroup const half*)X + (tokens + 8 * i + column) * 64 + 8 * k + row; HELD(b[i]) = float2(z[0], z[64]);
            }
            ALL (uint i = 0; i < 2; i++) ALL (uint j = 0; j < 2; j++) simdgroup_multiply_accumulate(sum[i][j], a[i], b[j], sum[i][j]);
        }
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    ALL (uint i = 0; i < 2; i++) ALL (uint j = 0; j < 2; j++) simdgroup_store(sum[i][j], (threadgroup float*)W + (rows + 8 * i) * T + tokens + 8 * j, T);
    threadgroup_barrier(mem_flags::mem_threadgroup);
    const Out o = {y, h, more, gate, nullptr, nullptr, nullptr, nullptr, call};
    ALL (uint i = 0; i < MINE; i++) ALL (uint u = 0; u < T; u += 32) {
        const uint r = sg * MINE + i; const float a = ((threadgroup const float*)W)[r * T + u + lane];
        store(a * scale[r], first + r, t0 + u + lane, o, s);
        if (NEURONS) { const uint active = uint(simd_vote::vote_t(simd_ballot(a > 0))); if (lane < 4) flags[((t0 + u) / 8 + lane) * 12288 + first + r] = uchar(active >> lane * 8); }
    }
}

// ---------------------------------------------------------------- normalisation, and the first half of a layer's adapter
// Entry of a layer in the loop or output stage. The stream x is normalised, scaled and shifted, h = x / rms(x) * gain + shift, and goes
// through the adapter's first matrix (256 x 3072). The rms can be taken out of the sum, so all of this happens in one pass over x.
// So small a matrix spends its time waiting for memory, so each lane fetches 16 weights at once.
kernel void enter(device const uint4* w [[buffer(0)]], device const float* scale [[buffer(1)]], device const float4* x [[buffer(2)]], device half* y [[buffer(4)]],
                  device const float* gate [[buffer(5)]], device float* factor [[buffer(7)]], device const float4* gain [[buffer(8)]], device const float4* shift [[buffer(9)]],
                  uint2 group [[threadgroup_position_in_grid]], uint sg [[simdgroup_index_in_threadgroup]], uint sgs [[simdgroups_per_threadgroup]], uint lane [[thread_index_in_simdgroup]]) {
    const uint first = (group.x * sgs + sg) * R, t0 = group.y * T;
    device const uint4* p = w + first * 192;
    float sum[8][8], fixed[8], square[8];
    ALL (uint r = 0; r < R; r++) { fixed[r] = 0; ALL (uint t = 0; t < T; t++) sum[r][t] = 0; }
    ALL (uint t = 0; t < T; t++) square[t] = 0;
    for (uint i = lane; i < 192; i += 32) {
        uint4 c[8]; ALL (uint r = 0; r < R; r++) c[r] = p[r * 192 + i];
        ALL (uint k = 0; k < 4; k++) {
            float4 d[8]; const float4 g = gain[i * 4 + k], b = shift[i * 4 + k];
            ALL (uint r = 0; r < R; r++) { d[r] = float4(as_type<char4>(c[r][k])); fixed[r] += dot(d[r], b); }
            ALL (uint t = 0; t < T; t++) { float4 a = x[(i * 4 + k) * S + t0 + t]; square[t] += dot(a, a); a *= g; ALL (uint r = 0; r < R; r++) sum[r][t] += dot(d[r], a); }
        }
    }
    float f[8];
    ALL (uint t = 0; t < T; t++) { f[t] = rsqrt(simd_sum(square[t]) / 3072 + 1e-5f); if (first == 0 && lane == t) factor[t0 + t] = f[t]; }
    ALL (uint r = 0; r < R; r++) {
        const float b = simd_sum(fixed[r]);
        ALL (uint t = 0; t < T; t++) { const float a = simd_sum(sum[r][t]); if (lane == t) y[place(first + r, t0 + t)] = half((a * f[t] + b) * scale[first + r] * gate[first + r]); }
    }
}

// h = x / rms(x) * gain, for the input stage and the end of the model, and with + shift (INPUT) for the other layers in calls of 32 tokens or more, where
// the adapter's matrices are cheaper on their own. One threadgroup of 8 SIMD groups per token.
kernel void norm(device const float4* x [[buffer(2)]], device half4* y [[buffer(4)]], device const float4* gain [[buffer(8)]], device const float4* shift [[buffer(9), function_constant(INPUT)]], threadgroup float* part [[threadgroup(0)]],
                 uint t [[threadgroup_position_in_grid]], uint sg [[simdgroup_index_in_threadgroup]], uint i [[thread_index_in_threadgroup]]) {
    float4 v[3]; float a = 0;
    ALL (uint e = 0; e < 3; e++) { v[e] = x[(e * 256 + i) * S + t]; a += dot(v[e], v[e]); }
    a = simd_sum(a); if (i % 32 == 0) part[sg] = a;
    threadgroup_barrier(mem_flags::mem_threadgroup);
    a = 0; ALL (uint g = 0; g < 8; g++) a += part[g];
    a = rsqrt(a / 3072 + 1e-5f);
    ALL (uint e = 0; e < 3; e++) { const uint c = e * 256 + i; v[e] *= a * gain[c]; if (INPUT) v[e] += shift[c]; y[c * S + t] = half4(v[e]); }
}

// Entry of a loop. With s = state + first: h = s * seam4 + s / rms(s) * seam0 + seam1 + first * seam2. `sum` = s goes to the update matrix.
kernel void loop_entry(device const float4* state [[buffer(0)]], device const float4* first [[buffer(1)]], device float4* y [[buffer(3)]], device half4* sum [[buffer(4)]],
                       device const float4* seam [[buffer(8)]], threadgroup float* part [[threadgroup(0)]],
                       uint t [[threadgroup_position_in_grid]], uint sg [[simdgroup_index_in_threadgroup]], uint i [[thread_index_in_threadgroup]]) {
    float4 f[3], s[3]; float a = 0;
    ALL (uint e = 0; e < 3; e++) { const uint at = (e * 256 + i) * S + t; f[e] = first[at]; s[e] = state[at] + f[e]; sum[at] = half4(s[e]); a += dot(s[e], s[e]); }
    a = simd_sum(a); if (i % 32 == 0) part[sg] = a;
    threadgroup_barrier(mem_flags::mem_threadgroup);
    a = 0; ALL (uint g = 0; g < 8; g++) a += part[g];
    a = rsqrt(a / 3072 + 1e-5f);
    ALL (uint e = 0; e < 3; e++) { const uint c = e * 256 + i; y[c * S + t] = s[e] * seam[4 * 768 + c] + s[e] * a * seam[c] + seam[768 + c] + f[e] * seam[2 * 768 + c]; }
}

// Exit of a loop: state + sigmoid(update + bias) * seam3 * (h - state)
kernel void loop_exit(device const float4* state [[buffer(0)]], device const float4* h [[buffer(1)]], device const float4* update [[buffer(2)]], device float4* y [[buffer(3)]],
                      device const float4* bias [[buffer(5)]], device const float4* seam [[buffer(8)]], uint2 at [[thread_position_in_grid]]) {
    const uint e = at.x * S + at.y; const float4 s = state[e];
    y[e] = s + seam[3 * 768 + at.x] / (1 + exp(-update[e] - bias[at.x])) * (h[e] - s);
}

// ---------------------------------------------------------------- gated delta
// The memory of a value head is a table of 64 numbers x 32 columns. Each token lets it fade, corrects it in three steps, so that the keys
// k0 k1 k2 lead to the values v0 v1 v2, and reads it with the query q. The inputs of the last tokens are kept in a ring: [v0 v1 v2 |
// k0 k1 k2 | q | b (how much to correct) | a (how much to fade)] per token. `again` tokens before the call were only guesses when they
// were read and are gone through once more, now that they are known. `sure` tokens of this call are known to be right; the table is kept
// as it is after those. A round takes up to M tokens at once: what each token reads is worked out from the table before the round and from
// the corrections of the tokens before it, so the table is read and written once per round, as products of 8 x 8 matrices.
constant uint K = 9216, B = 11264, A = 11552, BLOCKS = (M + 1) / 2;
struct Delta { uint position, again, sure; };
// The inputs of token i of the call; those of the tokens before it (i < 0) are in the ring.
static device const float* row_of(device const float* ring, device const float* call, uint position, int i) {
    return LONG && i >= 0 ? call + uint(i) * ROW : ring + (position + RING + i) % RING * ROW;
}

static float softplus(float x) {         // log(1 + e^x), exact for very negative x too
    const float u = exp(-fabs(x)), t = u / (2 + u), q = t * t;
    return max(x, 0.0f) + 2 * t * (1 + q * (1 / 3.0f + q * (1 / 5.0f + q * (1 / 7.0f + q / 9))));
}
template <typename F> static F silu(F x) { return x / (1 + exp(-x)); }

// One threadgroup per value head; each of its 4 SIMD groups has 8 columns, and lanes 8p to 8p + 7 have the rows of tokens 2p and 2p + 1.
kernel void delta(device const float* before [[buffer(0)]], device float* table [[buffer(1)]], device float* y [[buffer(3)]], device const float* inputs [[buffer(13)]],
                  device const float* taps [[buffer(6)]], device const float* rate [[buffer(7)]], device const float* bias [[buffer(8)]], device const float* call [[buffer(17), function_constant(LONG)]], constant Delta& d [[buffer(10)]],
                  threadgroup float* keys [[threadgroup(0)]], threadgroup float* rows [[threadgroup(1)]], threadgroup float* gram [[threadgroup(2)]], threadgroup float* values [[threadgroup(3)]],
                  uint h [[threadgroup_position_in_grid]], uint sg [[simdgroup_index_in_threadgroup]], uint lane [[thread_index_in_simdgroup]]) {
    const uint head = h / 12, known = d.again + d.sure, total = d.again + S, column = sg * 8 + lane % 8, part = lane / 8;
    for (uint start = 0, count; start < total; start += count) {
        count = total - start <= M ? total - start : min(M, known - start);
        const uint right = start < known ? min(count, known - start) : 0;                       // tokens of this round that are known to be right
        const int base = int(start) - int(d.again);                                              // the first one's place in the call
        // each SIMD group makes one of the vectors k0 k1 k2 q of every token, and every fourth row of the values
        ALL (uint m = 0; m < M; m++) {
            float2 k = 0; float v = 0; const uint o = K + sg * 512 + head * 64 + lane, u = sg * 3072 + h * 32 + lane;
            if (m < count) {
                ALL (uint j = 0; j < 4; j++) {                                                  // each channel looks at the last 4 tokens
                    device const float* c = taps + j * 11264; device const float* in = row_of(inputs, call, d.position, base + int(m + j) - 3);
                    k += float2(c[o] * in[o], c[o + 32] * in[o + 32]); if (sg < 3) v += c[u] * in[u];
                }
                k = silu(k); k *= rsqrt(simd_sum(dot(k, k)) + 1e-6f) * (sg == 3 ? 0.125f : 1.0f);
            }
            keys[(m * 4 + sg) * 64 + lane] = k.x; keys[(m * 4 + sg) * 64 + 32 + lane] = k.y;
            if (M == 1) { keys[(4 + sg) * 64 + lane] = 0; keys[(4 + sg) * 64 + 32 + lane] = 0; }
            if (sg < 3) values[(m * 3 + sg) * 32 + lane] = silu(v);
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
        // rows = keys x table, gram = keys x keys
        device const float* from = (start ? (device const float*)table : before) + h * 2048 + sg * 8; device float* to = table + h * 2048 + sg * 8;
        {
            simdgroup_float8x8 sum[4]; ALL (uint i = 0; i < BLOCKS; i++) sum[i] = simdgroup_float8x8(0);
            ALL (uint r = 0; r < 8; r++) {
                simdgroup_float8x8 t; simdgroup_load(t, from + r * 256, 32);
                ALL (uint i = 0; i < BLOCKS; i++) { simdgroup_float8x8 k; simdgroup_load(k, keys + i * 512 + r * 8, 64); simdgroup_multiply_accumulate(sum[i], k, t, sum[i]); }
            }
            ALL (uint i = 0; i < BLOCKS; i++) simdgroup_store(sum[i], rows + i * 256 + sg * 8, 32);
        }
        uint pair = 0;
        ALL (uint i = 0; i < BLOCKS; i++) ALL (uint j = 0; j <= i; j++) if (pair++ % 4 == sg) {
            simdgroup_float8x8 sum = simdgroup_float8x8(0);
            ALL (uint r = 0; r < 8; r++) { simdgroup_float8x8 a, b; simdgroup_load(a, keys + i * 512 + r * 8, 64); simdgroup_load(b, keys + j * 512 + r * 8, 64, ulong2(0), true); simdgroup_multiply_accumulate(sum, a, b, sum); }
            simdgroup_store(sum, gram + i * 256 + j * 8, 32);
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
        // token by token: how much each step corrects, and what that does to the rows that come later
        float p[8]; const bool used = part < BLOCKS; ALL (uint i = 0; i < 8; i++) p[i] = used ? rows[(part * 8 + i) * 32 + column] : 0;
        threadgroup const float4* g = (threadgroup const float4*)gram + part * 64; float fade[8], all = 1; float3 wrong[2] = {0, 0};
        ALL (uint m = 0; m < M; m++) {
            fade[m] = 1; if (m >= count) continue;
            device const float* in = row_of(inputs, call, d.position, base + int(m)); const uint i = m % 2 * 4;
            const float3 b = 1 / (1 + exp(-float3(in[B + h], in[B + 96 + h], in[B + 192 + h])));
            const float f = exp(rate[h] * softplus(in[A + h] + bias[h])); fade[m] = f; if (m < right) all *= f;
            float3 e = 0;
            if (part == m / 2) {
                const float4 g1 = g[(i + 1) * 8 + m], g2 = g[(i + 2) * 8 + m];                  // k1.k0; k2.k0, k2.k1
                e.x = b.x * (values[m * 96 + column] - p[i] * f); e.y = b.y * (values[m * 96 + 32 + column] - p[i + 1] * f - g1.x * e.x); e.z = b.z * (values[m * 96 + 64 + column] - p[i + 2] * f - g2.x * e.x - g2.y * e.y);
                wrong[m % 2] = e;
            }
            e = simd_shuffle(e, m / 2 * 8 + lane % 8);
            if (used) ALL (uint n = 0; n < 8; n++) p[n] = p[n] * f + dot(g[n * 8 + m].xyz, e);
            if (part == m / 2 && start + m >= d.again) y[(start + m - d.again) * 3072 + h * 32 + column] = p[i + 3];
        }
        if (right == 0) break;
        float after = 1;                                                                        // how much the known tokens after m make its correction fade
        ALL (uint n = 0; n < M; n++) {
            const uint m = M - 1 - n;
            if (part == m / 2) { ALL (uint i = 0; i < 3; i++) rows[(4 * m + i) * 32 + column] = m < right ? wrong[m % 2][i] * after : 0; rows[(4 * m + 3) * 32 + column] = 0; }
            if (m < right) after *= fade[m];
        }
        if (M == 1 && part == 0) ALL (uint i = 4; i < 8; i++) rows[i * 32 + column] = 0;
        threadgroup_barrier(mem_flags::mem_threadgroup);
        const simdgroup_float8x8 shrink = simdgroup_float8x8(all);                              // table = table * fade + keys^T x corrections
        simdgroup_float8x8 e[4]; ALL (uint i = 0; i < BLOCKS; i++) simdgroup_load(e[i], rows + i * 256 + sg * 8, 32);
        ALL (uint r = 0; r < 8; r++) {
            simdgroup_float8x8 t; simdgroup_load(t, from + r * 256, 32); t = t * shrink;
            ALL (uint i = 0; i < BLOCKS; i++) { simdgroup_float8x8 k; simdgroup_load(k, keys + i * 512 + r * 8, 64, ulong2(0), true); simdgroup_multiply_accumulate(t, k, e[i], t); }
            simdgroup_store(t, to + r * 256, 32);
        }
        threadgroup_barrier(mem_flags::mem_threadgroup | mem_flags::mem_device);
    }
}

// What was read from the tables, times silu(z), brought to rms 1 for each key head and scaled: the input of the last matrix
kernel void finish(device const float4* x [[buffer(3)]], device const float4* z [[buffer(5)]], device const float4* gain [[buffer(9)]], device half4* y [[buffer(4)]], uint2 at [[threadgroup_position_in_grid]], uint lane [[thread_index_in_simdgroup]]) {
    float4 v[3]; float a = 0;
    ALL (uint e = 0; e < 3; e++) { const uint i = at.y * 768 + at.x * 96 + e * 32 + lane; v[e] = x[i] * silu(z[i]); a += dot(v[e], v[e]); }
    a = rsqrt(simd_sum(a) / 384 + 1e-5f);
    ALL (uint e = 0; e < 3; e++) { const uint i = at.x * 96 + e * 32 + lane; y[i * S + at.y] = half4(v[e] * a * gain[i]); }
}

// ---------------------------------------------------------------- attention
// One threadgroup per query head and token; 16 SIMD groups share the tokens read so far. cache[token] = 8 keys, then 8 values, of 128 each.
kernel void attention(device const float4* q [[buffer(0)]], device const half4* cache [[buffer(1)]], device half4* y [[buffer(4)]], constant uint& seen [[buffer(10)]],
                      threadgroup float4* part [[threadgroup(0)]], threadgroup float2* total [[threadgroup(1)]],
                      uint2 group [[threadgroup_position_in_grid]], uint sg [[simdgroup_index_in_threadgroup]], uint lane [[thread_index_in_simdgroup]]) {
    const uint n = seen + group.y + 1;
    device const half4* k = cache + group.x / 3 * 32 + lane; device const half4* v = k + 256;
    const float4 a = q[group.y * 768 + group.x * 32 + lane] * 0.08838834764831845f;              // 1 / sqrt(128)
    float top = -1e30f, sum = 0; float4 out = 0;
    for (uint p = sg; p < n; p += 16) {                                                          // softmax with a running maximum
        const float s = simd_sum(dot(a, float4(k[p * 512]))), m = max(top, s), f = exp(top - m), e = exp(s - m);
        out = out * f + e * float4(v[p * 512]); sum = sum * f + e; top = m;
    }
    part[sg * 32 + lane] = out; if (lane == 0) total[sg] = float2(top, sum);
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (sg) return;
    top = -1e30f; ALL (uint i = 0; i < 16; i++) top = max(top, total[i].x);
    sum = 0; out = 0; ALL (uint i = 0; i < 16; i++) { const float f = exp(total[i].x - top); sum += f * total[i].y; out += f * part[i * 32 + lane]; }
    y[(group.x * 32 + lane) * S + group.y] = half4(out / sum);
}

// The same for 3 or more tokens, 8 at a time, as products of 8 x 8 matrices: that takes a fraction of the arithmetic. One threadgroup per
// query head and 8 tokens; each of its 8 SIMD groups goes through 8 tokens of the text at a time. See HELD above.
static float2 largest(float2 x, uint lane) { x = max(x, simd_shuffle(x, lane ^ 2)); x = max(x, simd_shuffle(x, lane ^ 4)); return max(x, simd_shuffle(x, lane ^ 16)); }      // over the rows of a column
static float2 added(float2 x, uint lane) { x += simd_shuffle(x, lane ^ 2); x += simd_shuffle(x, lane ^ 4); return x + simd_shuffle(x, lane ^ 16); }
kernel void attention8(device const float* q [[buffer(0)]], device const half* cache [[buffer(1)]], device half* y [[buffer(4)]], constant uint& seen [[buffer(10)]],
                       threadgroup half2* part [[threadgroup(0)]], threadgroup float2* total [[threadgroup(1)]],
                       uint2 group [[threadgroup_position_in_grid]], uint sg [[simdgroup_index_in_threadgroup]], uint lane [[thread_index_in_simdgroup]]) {
    const uint t0 = group.y * 8, row = (lane >> 1 & 3) + (lane >> 4) * 4, column = (lane & 1) * 2 + (lane >> 3 & 1) * 4;
    device const half* k = cache + group.x / 3 * 128; device const half* v = k + 1024;
    simdgroup_float8x8 a[16], out[16];                                                           // 8 of the 128 numbers x 8 tokens
    ALL (uint i = 0; i < 16; i++) {
        device const float* x = q + t0 * 3072 + group.x * 128 + i * 8 + row;
        HELD(a[i]) = float2(x[column * 3072], x[(column + 1) * 3072]) * 0.08838834764831845f; HELD(out[i]) = 0;
    }
    float2 top = -1e30f, sum = 0; const int2 sees = int(seen + t0 + column) - int(row) + int2(0, 1);
    for (uint p = sg * 8; p < seen + min(t0 + 8, S); p += 64) {
        simdgroup_float8x8 s = simdgroup_float8x8(0), c;                                         // 8 tokens of the text x 8 tokens
        ALL (uint i = 0; i < 16; i++) { HELD(c) = float2(*(device const half2*)(k + (p + row) * 2048 + i * 8 + column)); simdgroup_multiply_accumulate(s, c, a[i], s); }
        float2 e = select(HELD(s), float2(-2e30f), int2(p) > sees);                                 // far below `top`, so that exp gives 0; fast maths does not promise that for infinity
        const float2 m = max(top, largest(e, lane)), f = exp(top - m);
        e = exp(e - m); top = m; sum = sum * f + e; HELD(s) = e;
        ALL (uint i = 0; i < 16; i++) {
            device const half* x = v + p * 2048 + i * 8 + row; HELD(c) = float2(x[column * 2048], x[(column + 1) * 2048]);
            HELD(out[i]) *= f; simdgroup_multiply_accumulate(out[i], c, s, out[i]);
        }
    }
    sum = added(sum, lane);
    if (row == 0) { total[sg * 8 + column] = float2(top.x, sum.x); total[sg * 8 + column + 1] = float2(top.y, sum.y); }
    ALL (uint i = 0; i < 16; i++) part[(sg * 16 + i) * 32 + lane] = half2(select(HELD(out[i]) / sum, float2(0), sum == 0));
    threadgroup_barrier(mem_flags::mem_threadgroup);
    float2 most = -1e30f, all = 0, w[8];
    ALL (uint g = 0; g < 8; g++) most = max(most, float2(total[g * 8 + column].x, total[g * 8 + column + 1].x));
    ALL (uint g = 0; g < 8; g++) { const float2 a = total[g * 8 + column], b = total[g * 8 + column + 1]; w[g] = exp(float2(a.x, b.x) - most) * float2(a.y, b.y); all += w[g]; }
    for (uint i = sg * 2; i < sg * 2 + 2; i++) {
        float2 r = 0; ALL (uint g = 0; g < 8; g++) r += w[g] * float2(part[(g * 16 + i) * 32 + lane]);
        r /= all; const uint c = group.x * 128 + i * 8 + row;
        ALL (uint j = 0; j < 2; j++) if (t0 + column + j < S) y[place(c, t0 + column + j)] = half(r[j]);
    }
}

// ---------------------------------------------------------------- MLP, second matrix
// Only one neuron in seven is active for a token; the others contribute exactly 0. The matrix is stored by neuron, so that only the rows
// of the active ones are read. First a list of them for each group of T tokens, in order, one threadgroup per list:
kernel void gather(device const uint4* flags [[buffer(2)]], device ushort* list [[buffer(3)]], device uint* count [[buffer(4)]], threadgroup uint* totals [[threadgroup(0)]],
                   uint g [[threadgroup_position_in_grid]], uint sg [[simdgroup_index_in_threadgroup]], uint lane [[thread_index_in_simdgroup]]) {
    const uint word = sg * 32 + lane, at = g * T / 8 * 768 + word * 2;                           // a lane looks at 32 neurons, a byte each
    uint4 half1 = flags[at] >> g * T % 8 & ((1 << T) - 1) * 0x01010101u, half2 = flags[at + 1] >> g * T % 8 & ((1 << T) - 1) * 0x01010101u;
    half1 |= half1 >> 4; half1 |= half1 >> 2; half1 |= half1 >> 1; half2 |= half2 >> 4; half2 |= half2 >> 2; half2 |= half2 >> 1;
    half1 = ((half1 & 0x01010101u) * 0x01020408u >> 24) & 15; half2 = ((half2 & 0x01010101u) * 0x01020408u >> 24) & 15;      // one bit per neuron
    uint mask = half1.x | half1.y << 4 | half1.z << 8 | half1.w << 12 | half2.x << 16 | half2.y << 20 | half2.z << 24 | half2.w << 28;
    const uint n = popcount(mask), all = simd_sum(n); uint to = simd_prefix_exclusive_sum(n);
    if (lane == 0) totals[sg] = all;
    threadgroup_barrier(mem_flags::mem_threadgroup);
    ALL (uint i = 0; i < 12; i++) if (i < sg) to += totals[i];
    for (; mask; mask &= mask - 1) list[g * 12288 + to++] = ushort(word * 32 + ctz(mask));
    if (word == 383) count[g] = to;
}
// Then the sum. A threadgroup makes 128 results for T tokens; its SIMD groups share the list and take 4 neurons at a time.
kernel void active(device const char4* w [[buffer(0)]], device const float4* scale [[buffer(1)]], device const float* x [[buffer(2)]], device float4* y [[buffer(3)]],
                   device const ushort* list [[buffer(4)]], device const uint* count [[buffer(6)]], device const float4* gate [[buffer(5), function_constant(GATE)]], threadgroup float4* part [[threadgroup(0)]],
                   uint2 group [[threadgroup_position_in_grid]], uint sg [[simdgroup_index_in_threadgroup]], uint sgs [[simdgroups_per_threadgroup]], uint lane [[thread_index_in_simdgroup]]) {
    const uint n = count[group.y], t0 = group.y * T, at = group.x * 32 + lane; list += group.y * 12288;
    float4 sum[2]; ALL (uint t = 0; t < T; t++) sum[t] = 0;
    for (uint e = sg * 4; e < n; e += sgs * 4) {
        float4 c[4]; float a[4][2];
        ALL (uint u = 0; u < 4; u++) {
            const uint i = list[min(e + u, n - 1)]; c[u] = float4(w[i * 768 + at]);
            ALL (uint t = 0; t < T; t++) a[u][t] = e + u < n ? x[i * S + t0 + t] : 0;
        }
        ALL (uint u = 0; u < 4; u++) ALL (uint t = 0; t < T; t++) sum[t] += a[u][t] * c[u];
    }
    ALL (uint t = 0; t < T; t++) part[(sg * T + t) * 32 + lane] = sum[t];
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (sg >= T) return;                                                                         // SIMD group t adds up the parts of token t
    float4 a = 0; for (uint i = 0; i < sgs; i++) a += part[(i * T + sg) * 32 + lane];
    a *= scale[at]; if (GATE) a *= gate[at];
    y[at * S + t0 + sg] += a;
}

// ---------------------------------------------------------------- done once, while loading
// 8-bit weights -> 4-bit ones with a scale for every 32, for drafts. Of 40 ways to round 32 weights it takes the one that comes closest.
kernel void coarse(device const char* w [[buffer(0)]], device uchar* y [[buffer(3)]], device half* blocks [[buffer(15)]], uint block [[threadgroup_position_in_grid]], uint lane [[thread_index_in_simdgroup]]) {
    const float a = w[ulong(block) * 32 + lane], top = max(simd_max(abs(a)), 1.0f); float best = -1, scale = 1, q = 0;
    for (int i = 0; i < 40; i++) {
        const float s = (i % 2 ? -1 : 1) * (6.5f + 0.25f * (i / 2)) / top, r = clamp(rint(a * s), -8.0f, 7.0f), ar = simd_sum(a * r), rr = simd_sum(r * r), good = rr > 0 ? ar * ar / rr : 0;
        if (good > best) { best = good; scale = rr > 0 ? ar / rr : 1; q = r; }
    }
    const uint mine = uint(int(q)) & 15, next = simd_shuffle(mine, lane ^ 1);
    if (lane % 2 == 0) y[ulong(block) * 16 + lane / 2] = uchar(mine | next << 4);
    if (lane == 0) blocks[block] = half(scale);
}
"""
