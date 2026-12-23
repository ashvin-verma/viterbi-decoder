// BER model of the K=7 171/133 Viterbi decoder (masks 0o117/0o155 in the
// core's tap order), BPSK on AWGN, best-state traceback.
//
// One noise realisation is decoded by every input format ("config") and at
// every decision depth at once, so differences between formats and depths
// are paired comparisons.
//
// Decision depth D as in the RTL: after the symbol of information bit t has
// been processed, bit t-(D-1) is put out. That takes D-6 survivor rows: the
// decision read from the oldest row is the bit itself.
//
// Configs (-c, comma separated):
//   h            hard decision
//   qN:step      sign + magnitude 0..N (mid-tread, magnitude 0 = erasure):
//                mag = min(N, floor(|y|/step + 1/2)); a disagreeing bit costs mag
//   rL:step      L-level mid-rise (no zero): idx = min(L/2-1, floor(|y|/step)),
//                a disagreeing bit costs 2*idx+1
//   f            unquantised (cost |y|, float metrics, scalar code: slow)
//   q512:0.0078125  stands in for unquantised in the long runs (1025 levels, clips at |y| = 4)
// Punctured positions are erasures (cost 0) in every config.
//
//   vitsim ber  -r RATE -e EBN0[,EBN0..] -n BITS -t THREADS -s SEED -c CONFIGS [-d D1,D2,..] [-x 1]
//                (-x 1: scalar reference decoder instead of the AVX2 one)
//   vitsim start -e EBN0 -n FRAMES -t THREADS -s SEED -q step -C c1,c2,..   (start-up study, q3)
//
// RATE: 12, 23, 34, 56, 78 (CCSDS 131.0-B puncture patterns, as in ccsds_tx.v).
#include <cstdio>
#include <cstdlib>
#include <cstdint>
#include <cstring>
#include <cmath>
#include <string>
#include <vector>
#include <thread>
#include <algorithm>
#include <immintrin.h>

typedef uint64_t u64;

struct Rng {
    u64 s[4];
    static u64 splitmix(u64 &x) { u64 z = (x += 0x9e3779b97f4a7c15ULL); z = (z ^ (z >> 30)) * 0xbf58476d1ce4e5b9ULL; z = (z ^ (z >> 27)) * 0x94d049bb133111ebULL; return z ^ (z >> 31); }
    void seed(u64 x) { for (int i = 0; i < 4; i++) s[i] = splitmix(x); }
    static inline u64 rotl(u64 x, int k) { return (x << k) | (x >> (64 - k)); }
    inline u64 next() {                       // xoshiro256++
        u64 r = rotl(s[0] + s[3], 23) + s[0], t = s[1] << 17;
        s[2] ^= s[0]; s[3] ^= s[1]; s[1] ^= s[2]; s[0] ^= s[3]; s[2] ^= t; s[3] = rotl(s[3], 45);
        return r;
    }
    inline double uni() { return (double)(next() >> 11) * (1.0 / 9007199254740992.0); }
    // Marsaglia polar method: exact normal deviates, two per call
    inline void gauss2(double &a, double &b) {
        double u, v, q;
        do { u = 2.0 * uni() - 1.0; v = 2.0 * uni() - 1.0; q = u * u + v * v; } while (q >= 1.0 || q == 0.0);
        double f = sqrt(-2.0 * log(q) / q);
        a = u * f; b = v * f;
    }
};

static inline int par(unsigned x) { return __builtin_popcount(x) & 1; }
static int LAB[32];
static int g_tie = 0;        // -x: 0 AVX2, 1 scalar, 2 and 3 scalar with the tie rules of the RTL

struct Punct { int period; int c0[8], c1[8]; double rate; };
static Punct get_punct(int r) {
    Punct p; memset(&p, 0, sizeof p);
    switch (r) {
    case 12: p = {1, {1}, {1}, 1.0 / 2}; break;
    case 23: p = {2, {1, 0}, {1, 1}, 2.0 / 3}; break;
    case 34: p = {3, {1, 0, 1}, {1, 1, 0}, 3.0 / 4}; break;
    case 56: p = {5, {1, 0, 1, 0, 1}, {1, 1, 0, 1, 0}, 5.0 / 6}; break;
    case 78: p = {7, {1, 0, 0, 0, 1, 0, 1}, {1, 1, 1, 1, 0, 1, 0}, 7.0 / 8}; break;
    default: fprintf(stderr, "bad rate\n"); exit(1);
    }
    return p;
}

struct Cfg { char type; int n; double step; std::string name; };

static std::vector<std::string> split(const std::string &s, char c) {
    std::vector<std::string> v; size_t a = 0;
    while (true) { size_t b = s.find(c, a); v.push_back(s.substr(a, b - a)); if (b == std::string::npos) break; a = b + 1; }
    return v;
}

static const int RING = 256, RMASK = 255;
static const int NBLK = 20000;          // bits per block for the error-count variance

template <class T> struct Decoder {
    T m[64];
    u64 dec[RING];
    uint8_t ps[RING];
    T maxstored;
    void init() { for (int i = 0; i < 64; i++) m[i] = 0; memset(dec, 0, sizeof dec); memset(ps, 0, sizeof ps); maxstored = 0; }
    // one symbol: cost[l] for label l = {c0, c1}; returns best state
    inline int step(const T *cost, long t, int L) {
        T n[64]; u64 dw = 0;
        T mn = m[0]; for (int i = 1; i < 64; i++) mn = std::min(mn, m[i]);
        for (int x = 0; x < 32; x++) {
            T c = cost[LAB[x]], cb = cost[LAB[x] ^ 3];
            T a = m[x] - mn, b = m[x + 32] - mn;      // stored value = new metric - previous minimum
            T t0 = a + c, t1 = b + cb, u0 = a + cb, u1 = b + c;
            bool d0 = t1 < t0, d1 = u1 < u0;          // predecessor 0 wins ties
            if (g_tie == 2 && par(x)) { d0 = t1 <= t0; d1 = u1 <= u0; }   // RTL, PACK = 2: the even-parity predecessor does
            if (g_tie == 3) d1 = u1 <= u0;            // RTL, PACK = 0: the one whose oldest bit is the new bit
            n[2 * x] = d0 ? t1 : t0; n[2 * x + 1] = d1 ? u1 : u0;
            dw |= ((u64)d0 << (2 * x)) | ((u64)d1 << (2 * x + 1));
        }
        int best = 0; T bm = n[0], mx = n[0];
        for (int i = 0; i < 64; i++) { m[i] = n[i]; if (n[i] < bm) { bm = n[i]; best = i; } if (n[i] > mx) mx = n[i]; }
        if (mx > maxstored) maxstored = mx;
        dec[t & RMASK] = dw;
        // survivor path of the best state, back to where it joins the path of the symbol before
        int s = best; long j = t, lo = std::max(0L, t - L);
        while (j >= lo) {
            if (j != t && ps[j & RMASK] == s) break;
            ps[j & RMASK] = (uint8_t)s;
            int d = (dec[j & RMASK] >> s) & 1;
            s = (s >> 1) | (d << 5); j--;
        }
        return best;
    }
};

// The same decoder on 16-bit metrics with AVX2: 32 butterflies in two vectors.
// Bit-identical decisions and best state (checked against Decoder<int> with -x 1).
static __m256i LMASK[4][2];
static void simd_init() {
    for (int l = 0; l < 4; l++) for (int h = 0; h < 2; h++) {
        alignas(32) int16_t v[16];
        for (int i = 0; i < 16; i++) v[i] = (LAB[h * 16 + i] == l) ? -1 : 0;
        LMASK[l][h] = _mm256_load_si256((const __m256i *)v);
    }
}
struct DecoderS {
    alignas(32) int16_t m[64];
    u64 dec[RING];
    uint8_t ps[RING];
    int maxstored, mn_prev;
    void init() { for (int i = 0; i < 64; i++) m[i] = 0; memset(dec, 0, sizeof dec); memset(ps, 0, sizeof ps); maxstored = 0; mn_prev = 0; }
    inline int step(const int *cost, long t, int L) {
        __m256i C[2], B[2];
        for (int h = 0; h < 2; h++) {
            __m256i c = _mm256_setzero_si256(), b = _mm256_setzero_si256();
            for (int l = 0; l < 4; l++) {
                c = _mm256_or_si256(c, _mm256_and_si256(LMASK[l][h], _mm256_set1_epi16((short)cost[l])));
                b = _mm256_or_si256(b, _mm256_and_si256(LMASK[l][h], _mm256_set1_epi16((short)cost[l ^ 3])));
            }
            C[h] = c; B[h] = b;
        }
        __m256i mn = _mm256_set1_epi16((short)mn_prev);
        __m256i nm[2]; u64 dw = 0;
        for (int h = 0; h < 2; h++) {
            __m256i lo = _mm256_sub_epi16(_mm256_load_si256((const __m256i *)(m + 16 * h)), mn);
            __m256i hi = _mm256_sub_epi16(_mm256_load_si256((const __m256i *)(m + 32 + 16 * h)), mn);
            __m256i t0 = _mm256_add_epi16(lo, C[h]), t1 = _mm256_add_epi16(hi, B[h]);
            __m256i u0 = _mm256_add_epi16(lo, B[h]), u1 = _mm256_add_epi16(hi, C[h]);
            __m256i d0 = _mm256_cmpgt_epi16(t0, t1), d1 = _mm256_cmpgt_epi16(u0, u1);
            __m256i ne = _mm256_min_epi16(t0, t1), no = _mm256_min_epi16(u0, u1);
            __m256i il = _mm256_unpacklo_epi16(ne, no), ih = _mm256_unpackhi_epi16(ne, no);
            // states 32h .. 32h+31
            _mm256_store_si256((__m256i *)(m + 32 * h), _mm256_permute2x128_si256(il, ih, 0x20));
            nm[h] = _mm256_permute2x128_si256(il, ih, 0x31);
            // 16 decisions each, in x order
            __m256i pk = _mm256_permute4x64_epi64(_mm256_packs_epi16(d0, d1), 0xD8);   // [d0 x0..15 | d1 x0..15] as bytes
            unsigned mk = (unsigned)_mm256_movemask_epi8(pk);
            u64 e = _pdep_u64(mk & 0xffff, 0x5555555555555555ULL) | _pdep_u64(mk >> 16, 0xAAAAAAAAAAAAAAAAULL);
            dw |= e << (32 * h);
        }
        // nm[h] holds states 32h+16 .. 32h+31; nm[0] must be stored after both halves have been read
        _mm256_store_si256((__m256i *)(m + 16), nm[0]);
        _mm256_store_si256((__m256i *)(m + 48), nm[1]);
        // first minimum and the maximum
        int best = 0, bm = 0x7fffffff;
        __m256i mx = _mm256_setzero_si256();
        for (int k = 0; k < 8; k++) {
            __m128i v = _mm_load_si128((const __m128i *)(m + 8 * k));
            __m128i p = _mm_minpos_epu16(v);
            int val = _mm_extract_epi16(p, 0), idx = _mm_extract_epi16(p, 1);
            if (val < bm) { bm = val; best = 8 * k + idx; }
        }
        for (int k = 0; k < 4; k++) mx = _mm256_max_epi16(mx, _mm256_load_si256((const __m256i *)(m + 16 * k)));
        __m128i m8 = _mm_max_epi16(_mm256_castsi256_si128(mx), _mm256_extracti128_si256(mx, 1));
        m8 = _mm_max_epi16(m8, _mm_shuffle_epi32(m8, 0x4e)); m8 = _mm_max_epi16(m8, _mm_shuffle_epi32(m8, 0xb1)); m8 = _mm_max_epi16(m8, _mm_shufflelo_epi16(m8, 0xb1));
        int mxv = _mm_extract_epi16(m8, 0);
        if (mxv > maxstored) maxstored = mxv;
        mn_prev = bm;
        dec[t & RMASK] = dw;
        int s = best; long j = t, lo = std::max(0L, t - L);
        while (j >= lo) {
            if (j != t && ps[j & RMASK] == s) break;
            ps[j & RMASK] = (uint8_t)s;
            int d = (dec[j & RMASK] >> s) & 1;
            s = (s >> 1) | (d << 5); j--;
        }
        return best;
    }
};
static int g_scalar = 0;

struct Result { std::vector<double> err, err2; double nbits; std::vector<double> maxstored; double raw_err, raw_n; };

static void run_ber(int rate, double ebn0, long nbits, u64 seed, const std::vector<Cfg> &cfgs, const std::vector<int> &depths, Result &res) {
    Punct P = get_punct(rate);
    double sigma = sqrt(1.0 / (2.0 * P.rate * pow(10.0, ebn0 / 10.0)));
    Rng rng; rng.seed(seed);
    int nc = cfgs.size(), nd = depths.size();
    int Dmax = *std::max_element(depths.begin(), depths.end()), L = Dmax - 6;
    std::vector<Decoder<int> > di(nc); std::vector<Decoder<float> > df(nc); std::vector<DecoderS> dv(nc);
    for (int c = 0; c < nc; c++) { di[c].init(); df[c].init(); dv[c].init(); }
    const bool scalar = g_scalar;
    std::vector<uint8_t> ubuf(RING, 0);
    res.err.assign(nc * nd, 0); res.err2.assign(nc * nd, 0); res.maxstored.assign(nc, 0); res.nbits = 0; res.raw_err = res.raw_n = 0;
    std::vector<long> blk(nc * nd, 0);
    unsigned enc = 0; u64 bits = 0; int nb = 0;
    const long WARM = 400;
    long inblk = 0;
    for (long t = 0; t < nbits + WARM; t++) {
        if (nb == 0) { bits = rng.next(); nb = 64; }
        int u = bits & 1; bits >>= 1; nb--;
        unsigned r = (enc << 1) | u; enc = r & 63;
        int c0 = par(r & 0117), c1 = par(r & 0155);
        ubuf[t & RMASK] = u;
        int ph = t % P.period;
        double g0, g1; rng.gauss2(g0, g1);
        double y0 = P.c0[ph] ? (1 - 2 * c0) + sigma * g0 : 0.0;
        double y1 = P.c1[ph] ? (1 - 2 * c1) + sigma * g1 : 0.0;
        bool e0 = !P.c0[ph], e1 = !P.c1[ph];
        if (t >= WARM) {
            if (!e0) { res.raw_n++; res.raw_err += ((y0 < 0) != (c0 != 0)); }
            if (!e1) { res.raw_n++; res.raw_err += ((y1 < 0) != (c1 != 0)); }
        }
        int s0 = y0 < 0, s1 = y1 < 0;
        double a0 = fabs(y0), a1 = fabs(y1);
        for (int c = 0; c < nc; c++) {
            const Cfg &cf = cfgs[c];
            const uint8_t *ps;
            if (cf.type == 'f') {
                float cost[4];
                for (int l = 0; l < 4; l++) cost[l] = (float)((((l >> 1) & 1) != s0 ? a0 : 0.0) + ((l & 1) != s1 ? a1 : 0.0));
                df[c].step(cost, t, L); ps = df[c].ps;
            } else {
                int m0, m1;
                if (cf.type == 'h') { m0 = e0 ? 0 : 1; m1 = e1 ? 0 : 1; }
                else if (cf.type == 'q') {
                    m0 = e0 ? 0 : std::min(cf.n, (int)(a0 / cf.step + 0.5));
                    m1 = e1 ? 0 : std::min(cf.n, (int)(a1 / cf.step + 0.5));
                } else {
                    m0 = e0 ? 0 : 2 * std::min(cf.n / 2 - 1, (int)(a0 / cf.step)) + 1;
                    m1 = e1 ? 0 : 2 * std::min(cf.n / 2 - 1, (int)(a1 / cf.step)) + 1;
                }
                int cost[4];
                for (int l = 0; l < 4; l++) cost[l] = (((l >> 1) & 1) != s0 ? m0 : 0) + ((l & 1) != s1 ? m1 : 0);
                if (scalar) { di[c].step(cost, t, L); ps = di[c].ps; } else { dv[c].step(cost, t, L); ps = dv[c].ps; }
            }
            if (t >= WARM) {
                for (int k = 0; k < nd; k++) {
                    int D = depths[k];
                    int bit = (ps[(t - (D - 6)) & RMASK] >> 5) & 1;
                    blk[c * nd + k] += (bit != ubuf[(t - D + 1) & RMASK]);
                }
            }
        }
        if (t >= WARM) {
            if (++inblk == NBLK) {
                for (int i = 0; i < nc * nd; i++) { res.err[i] += blk[i]; res.err2[i] += (double)blk[i] * blk[i]; blk[i] = 0; }
                res.nbits += NBLK; inblk = 0;
            }
        }
    }
    for (int c = 0; c < nc; c++) res.maxstored[c] = cfgs[c].type == 'f' ? df[c].maxstored : scalar ? di[c].maxstored : dv[c].maxstored;
}

// Start-up study: frames from encoder state 0, state 0 starts at 0 and the
// others at C (C < 0: infinity). Sign + magnitude 0..3. Whole-frame traceback
// from the best end state; errors counted in information bits 0..7, 8..15,
// 16..31 and 64..127 (the last as the steady-state reference).
struct StartRes { std::vector<double> e; double frames; std::vector<double> maxst; };
static void run_start(double ebn0, long frames, u64 seed, double step, const std::vector<int> &Cs, StartRes &res) {
    const int F = 176;
    double sigma = sqrt(1.0 / pow(10.0, ebn0 / 10.0));
    Rng rng; rng.seed(seed);
    int nc = Cs.size();
    res.e.assign(nc * 4, 0); res.frames = 0; res.maxst.assign(nc, 0);
    std::vector<int> u(F); std::vector<u64> dec(F);
    std::vector<int> c4(F * 4);
    for (long f = 0; f < frames; f++) {
        unsigned enc = 0;
        for (int t = 0; t < F; t++) {
            int b = rng.next() >> 63; u[t] = b;
            unsigned r = (enc << 1) | b; enc = r & 63;
            int c0 = par(r & 0117), c1 = par(r & 0155);
            double g0, g1; rng.gauss2(g0, g1);
            double y0 = (1 - 2 * c0) + sigma * g0, y1 = (1 - 2 * c1) + sigma * g1;
            int s0 = y0 < 0, s1 = y1 < 0;
            int m0 = std::min(3, (int)(fabs(y0) / step + 0.5)), m1 = std::min(3, (int)(fabs(y1) / step + 0.5));
            for (int l = 0; l < 4; l++) c4[t * 4 + l] = (((l >> 1) & 1) != s0 ? m0 : 0) + ((l & 1) != s1 ? m1 : 0);
        }
        for (int ci = 0; ci < nc; ci++) {
            int C = Cs[ci] < 0 ? 100000 : Cs[ci];
            int m[64], n[64];
            for (int i = 0; i < 64; i++) m[i] = i ? C : 0;
            for (int t = 0; t < F; t++) {
                const int *cost = &c4[t * 4]; u64 dw = 0;
                int mn = m[0]; for (int i = 1; i < 64; i++) mn = std::min(mn, m[i]);
                for (int x = 0; x < 32; x++) {
                    int c = cost[LAB[x]], cb = cost[LAB[x] ^ 3];
                    int a = m[x] - mn, b = m[x + 32] - mn;
                    int t0 = a + c, t1 = b + cb, u0 = a + cb, u1 = b + c;
                    bool d0 = t1 < t0, d1 = u1 < u0;
                    n[2 * x] = d0 ? t1 : t0; n[2 * x + 1] = d1 ? u1 : u0;
                    dw |= ((u64)d0 << (2 * x)) | ((u64)d1 << (2 * x + 1));
                }
                dec[t] = dw;
                for (int i = 0; i < 64; i++) { m[i] = n[i]; if (Cs[ci] >= 0 && n[i] > res.maxst[ci]) res.maxst[ci] = n[i]; }
            }
            int s = 0; for (int i = 1; i < 64; i++) if (m[i] < m[s]) s = i;
            for (int t = F - 1; t >= 0; t--) {
                // state s after symbol t: its LSB is information bit t
                int bit = s & 1;
                if (bit != u[t]) {
                    int k = t < 8 ? 0 : t < 16 ? 1 : t < 32 ? 2 : (t >= 64 && t < 128) ? 3 : -1;
                    if (k >= 0) res.e[ci * 4 + k]++;
                }
                int d = (dec[t] >> s) & 1; s = (s >> 1) | (d << 5);
            }
        }
        res.frames++;
    }
}

int main(int argc, char **argv) {
    for (int x = 0; x < 32; x++) { unsigned r = (unsigned)x << 1; LAB[x] = (par(r & 0117) << 1) | par(r & 0155); }
    simd_init();
    if (argc < 2) { fprintf(stderr, "usage: vitsim ber|start ...\n"); return 1; }
    std::string mode = argv[1];
    int rate = 12, threads = 4; long n = 1000000; u64 seed = 1; double step = 0.4;
    std::string es = "4", cs = "h", ds = "16,20,24,28,32,40,48,64,96,128", Cs = "0,22,-1";
    for (int i = 2; i + 1 < argc; i += 2) {
        std::string k = argv[i], v = argv[i + 1];
        if (k == "-r") rate = atoi(v.c_str()); else if (k == "-e") es = v; else if (k == "-n") n = atol(v.c_str());
        else if (k == "-t") threads = atoi(v.c_str()); else if (k == "-s") seed = strtoull(v.c_str(), 0, 10);
        else if (k == "-c") cs = v; else if (k == "-d") ds = v; else if (k == "-q") step = atof(v.c_str()); else if (k == "-C") Cs = v; else if (k == "-x") { g_scalar = atoi(v.c_str()); g_tie = g_scalar; }
    }
    if (mode == "start") {
        std::vector<int> Cv; for (auto &x : split(Cs, ',')) Cv.push_back(atoi(x.c_str()));
        double ebn0 = atof(es.c_str());
        std::vector<StartRes> rs(threads); std::vector<std::thread> th;
        for (int i = 0; i < threads; i++) th.emplace_back(run_start, ebn0, n / threads, seed * 1000003ULL + i * 7919ULL + 17, step, std::cref(Cv), std::ref(rs[i]));
        for (auto &t : th) t.join();
        for (size_t c = 0; c < Cv.size(); c++) {
            double e[4] = {0, 0, 0, 0}, fr = 0, mx = 0;
            for (auto &r : rs) { for (int k = 0; k < 4; k++) e[k] += r.e[c * 4 + k]; fr += r.frames; mx = std::max(mx, r.maxst[c]); }
            printf("START ebn0 %.2f step %.3f C %d frames %.0f err_0_7 %.0f err_8_15 %.0f err_16_31 %.0f err_64_127 %.0f ber_0_7 %.3e ber_8_15 %.3e ber_16_31 %.3e ber_ref %.3e maxstored %.0f\n",
                   ebn0, step, Cv[c], fr, e[0], e[1], e[2], e[3], e[0] / (8 * fr), e[1] / (8 * fr), e[2] / (16 * fr), e[3] / (64 * fr), mx);
        }
        return 0;
    }
    std::vector<Cfg> cfgs;
    for (auto &x : split(cs, ',')) {
        Cfg c; c.name = x; c.type = x[0]; c.n = 0; c.step = 0;
        if (c.type == 'q' || c.type == 'r') { auto p = split(x.substr(1), ':'); c.n = atoi(p[0].c_str()); c.step = atof(p[1].c_str()); }
        cfgs.push_back(c);
    }
    std::vector<int> depths; for (auto &x : split(ds, ',')) depths.push_back(atoi(x.c_str()));
    for (auto &e : split(es, ',')) {
        double ebn0 = atof(e.c_str());
        std::vector<Result> rs(threads); std::vector<std::thread> th;
        for (int i = 0; i < threads; i++)
            th.emplace_back(run_ber, rate, ebn0, n / threads, seed * 1000003ULL + i * 7919ULL + (u64)llround(ebn0 * 1000) * 104729ULL, std::cref(cfgs), std::cref(depths), std::ref(rs[i]));
        for (auto &t : th) t.join();
        double nb = 0, rawe = 0, rawn = 0; for (auto &r : rs) { nb += r.nbits; rawe += r.raw_err; rawn += r.raw_n; }
        double nblk = nb / NBLK;
        printf("RAW rate %d ebn0 %.3f chanbits %.0f raw_ber %.6e\n", rate, ebn0, rawn, rawe / rawn);
        for (size_t c = 0; c < cfgs.size(); c++) {
            double mx = 0; for (auto &r : rs) mx = std::max(mx, r.maxstored[c]);
            for (size_t k = 0; k < depths.size(); k++) {
                double e1 = 0, e2 = 0; for (auto &r : rs) { e1 += r.err[c * depths.size() + k]; e2 += r.err2[c * depths.size() + k]; }
                double mean = e1 / nblk, var = e2 / nblk - mean * mean;
                double relse = e1 > 0 ? sqrt(var / nblk) / mean : 0;
                printf("BER rate %d ebn0 %.3f cfg %s D %d bits %.0f err %.0f ber %.4e relse %.4f maxstored %.3f\n",
                       rate, ebn0, cfgs[c].name.c_str(), depths[k], nb, e1, e1 / nb, relse, mx);
            }
        }
        fflush(stdout);
    }
    return 0;
}
