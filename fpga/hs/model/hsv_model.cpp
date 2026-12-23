// hsv_model.cpp -- bit-exact software model of the high-speed K=7 soft-decision
// Viterbi decoder (fpga/hs/rtl/hsv_core.v), with a floating-point AWGN harness.
//
// Code: K=7, CCSDS 171/133. In the tap order of src/expected_bits.v the shift
// register is reg = {state, b} (newest bit at bit 0) and the two code bits are
//     c0 = parity(reg & 0o117)   (C1, generator 171)
//     c1 = parity(reg & 0o155)   (C2, generator 133; NOT inverted in here)
// The state after the step is reg[5:0].
//
// Soft input: 4 bits per code bit, {hard, mag[2:0]}. hard is the more likely
// code bit, mag its confidence 0..7; mag = 0 is an erasure (punctured bit).
// Branch cost of code bit hypothesis c:  (c != hard) ? mag : 0.
//
// Decoder, exactly as the RTL does it:
//  * 64 add-compare-selects per step on W-bit metrics that wrap (modulo
//    arithmetic). Registers hold the two candidates of every state,
//    A[s] = M[s>>1] + bm, B[s] = M[(s>>1)|32] + bm; the decision of state s is
//    d = 1 (take B, predecessor with MSB 1) iff (B - A) mod 2^W >= 2^(W-1),
//    i.e. B < A; a tie takes A.
//  * Decisions of step n go to survivor memory entry n. Blocks of L steps.
//    The bits of block beta (times beta*L .. beta*L+L-1) come from one
//    traceback that starts in state 0 at entry (beta+2)*L-1 and runs down to
//    entry beta*L+6: the decision read at entry e, for e <= (beta+1)*L+5, is
//    the information bit of time e-6.
//
// Modes (see usage()): ber, gen (vectors for the RTL testbench), spread.
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <cmath>
#include <string>
#include <vector>
#include <thread>
#include <atomic>
#include <mutex>

static inline int par(unsigned x) { return __builtin_parity(x); }
static inline int code_of(int p, int b) {          // {c0, c1}
    unsigned r = (unsigned(p) << 1) | unsigned(b);
    return (par(r & 0117) << 1) | par(r & 0155);
}

// ---------------------------------------------------------------- puncturing
// CCSDS 131.0-B table 3-1, as src/ccsds_tx.v: keep mask {C1, C2} per bit time.
static const int PUNC_LEN[5] = {1, 2, 3, 5, 7};
static const int PUNC_MASK[5][7] = {
    {3, 0, 0, 0, 0, 0, 0},
    {3, 1, 0, 0, 0, 0, 0},
    {3, 1, 2, 0, 0, 0, 0},
    {3, 1, 2, 1, 2, 0, 0},
    {3, 1, 1, 1, 2, 1, 2}};
static const double PUNC_RATE[5] = {1.0 / 2, 2.0 / 3, 3.0 / 4, 5.0 / 6, 7.0 / 8};

// ---------------------------------------------------------------- decoder
struct Decoder {
    int W, L;
    unsigned mask, half;
    unsigned A[64], B[64];
    int c0[64], c1[64];              // code of the branch into s from p0 / p1
    std::vector<uint64_t> dec;       // decision vector per step
    // statistics (spread mode)
    long max_absdiff = 0, max_spread = 0;
    bool wide = false;               // metrics not wrapped (reference)

    Decoder(int W_ = 8, int L_ = 124) : W(W_), L(L_) {
        mask = (1u << W) - 1; half = 1u << (W - 1);
        for (int s = 0; s < 64; s++) {
            A[s] = B[s] = 0;
            c0[s] = code_of(s >> 1, s & 1);
            c1[s] = code_of((s >> 1) | 32, s & 1);
        }
    }
    void reset() { for (int s = 0; s < 64; s++) A[s] = B[s] = 0; dec.clear(); }

    // one trellis step; s0, s1 = {hard, mag[2:0]}
    inline uint64_t step(int s0, int s1, bool stats = false) {
        int h0 = s0 >> 3, m0 = s0 & 7, h1 = s1 >> 3, m1 = s1 & 7;
        unsigned bm[4];
        for (int c = 0; c < 4; c++)
            bm[c] = (((c >> 1) != h0) ? m0 : 0) + (((c & 1) != h1) ? m1 : 0);
        unsigned M[64];
        if (!wide) {
            for (int s = 0; s < 64; s++) M[s] = (((B[s] - A[s]) & mask) >= half) ? B[s] : A[s];
        } else {
            for (int s = 0; s < 64; s++) M[s] = (B[s] < A[s]) ? B[s] : A[s];
        }
        uint64_t d = 0;
        long lo = 1L << 60, hi = -1;
        for (int s = 0; s < 64; s++) {
            unsigned a = M[s >> 1] + bm[c0[s]];
            unsigned b = M[(s >> 1) | 32] + bm[c1[s]];
            if (!wide) {
                a &= mask; b &= mask;
                if (((b - a) & mask) >= half) d |= 1ull << s;
            } else {
                if (b < a) d |= 1ull << s;
                if (stats) {
                    long df = labs((long)a - (long)b);
                    if (df > max_absdiff) max_absdiff = df;
                    long m = (b < a) ? b : a;
                    if (m < lo) lo = m;
                    if (m > hi) hi = m;
                }
            }
            A[s] = a; B[s] = b;
        }
        if (wide) {
            if (stats && hi - lo > max_spread) max_spread = hi - lo;
            if (lo > (1 << 20)) for (int s = 0; s < 64; s++) { A[s] -= 1 << 20; B[s] -= 1 << 20; }
        }
        return d;
    }

    // whole stream: sym[2n], sym[2n+1]; returns the bits of all complete blocks
    std::vector<uint8_t> decode(const std::vector<uint8_t>& sym) {
        size_t N = sym.size() / 2;
        dec.resize(N);
        for (size_t n = 0; n < N; n++) dec[n] = step(sym[2 * n], sym[2 * n + 1]);
        return traceback(N);
    }
    std::vector<uint8_t> traceback(size_t N) const {
        long nblk = (long)(N / L) - 2;
        std::vector<uint8_t> out;
        if (nblk <= 0) return out;
        out.resize((size_t)nblk * L);
        for (long beta = 0; beta < nblk; beta++) {
            unsigned st = 0;
            for (long e = (beta + 2) * L - 1; e >= beta * L + 6; e--) {
                unsigned x = (dec[e] >> st) & 1;
                if (e <= (beta + 1) * L + 5) out[e - 6] = (uint8_t)x;
                st = (st >> 1) | (x << 5);
            }
        }
        return out;
    }
};

// ---------------------------------------------------------------- RNG
struct Rng {                         // xoshiro256++
    uint64_t s[4];
    explicit Rng(uint64_t seed) {
        for (int i = 0; i < 4; i++) {            // splitmix64
            uint64_t z = (seed += 0x9E3779B97F4A7C15ull);
            z = (z ^ (z >> 30)) * 0xBF58476D1CE4E5B9ull;
            z = (z ^ (z >> 27)) * 0x94D049BB133111EBull;
            s[i] = z ^ (z >> 31);
        }
    }
    static inline uint64_t rotl(uint64_t x, int k) { return (x << k) | (x >> (64 - k)); }
    inline uint64_t next() {
        uint64_t r = rotl(s[0] + s[3], 23) + s[0], t = s[1] << 17;
        s[2] ^= s[0]; s[3] ^= s[1]; s[1] ^= s[2]; s[0] ^= s[3]; s[2] ^= t; s[3] = rotl(s[3], 45);
        return r;
    }
    inline double uni() { return ((next() >> 11) + 0.5) * (1.0 / 9007199254740992.0); }
    bool have = false; double spare = 0;
    inline double gauss() {
        if (have) { have = false; return spare; }
        double r = std::sqrt(-2.0 * std::log(uni())), t = 6.283185307179586 * uni();
        spare = r * std::sin(t); have = true;
        return r * std::cos(t);
    }
};

// Quantiser. y is the received value for amplitude +1 (bit 0) / -1 (bit 1).
// qmode 4: 15 levels (round, clamp +-7). 3: 8 levels, mags 1,3,5,7. 1: hard.
static inline int quant(double y, double g, int qmode) {
    if (qmode == 4) {
        long q = lround(y * g);
        if (q > 7) q = 7;
        if (q < -7) q = -7;
        return q < 0 ? (8 | (int)(-q)) : (int)q;
    } else if (qmode == 3) {
        long k = (long)std::floor(y * g);
        if (k > 3) k = 3;
        if (k < -4) k = -4;
        return k < 0 ? (8 | (int)(-2 * k - 1)) : (int)(2 * k + 1);
    }
    return y < 0 ? (8 | 7) : 7;
}

struct Chan {
    int rate, qmode; double sigma, g; bool inv2;
    unsigned enc = 0; int ph = 0;
    // encode one bit, puncture, add noise, quantise -> two soft symbols
    inline void sym(int u, Rng& r, uint8_t* out) {
        int c = code_of(enc, u);
        enc = ((enc << 1) | u) & 63;
        int keep = PUNC_MASK[rate][ph];
        if (++ph == PUNC_LEN[rate]) ph = 0;
        int b0 = c >> 1, b1 = (c & 1) ^ (inv2 ? 1 : 0);
        int q0 = quant((b0 ? -1.0 : 1.0) + sigma * r.gauss(), g, qmode);
        int q1 = quant((b1 ? -1.0 : 1.0) + sigma * r.gauss(), g, qmode);
        if (inv2) q1 ^= 8;                           // receiver undoes the inversion
        out[0] = (keep & 2) ? q0 : 0;
        out[1] = (keep & 1) ? q1 : 0;
    }
};


// ---------------------------------------------------------------- hardware test channel
// Bit-exact model of fpga/hs/rtl/hsv_ber_lane.v: the uniform generators, the
// table-driven Box-Muller, the DSP channel and the quantiser.
struct Taus88 {
    uint32_t s1, s2, s3;
    void init(uint32_t seed, uint32_t salt) {
        s1 = (seed ^ salt ^ 0x243F6A88u) | 0x80000000u;
        s2 = (seed ^ salt ^ 0x85A308D3u) | 0x80000000u;
        s3 = (seed ^ salt ^ 0x13198A2Eu) | 0x80000000u;
    }
    uint32_t next() {
        uint32_t o = s1 ^ s2 ^ s3;
        s1 = ((s1 & 0xFFFFFFFEu) << 12) ^ (((s1 << 13) ^ s1) >> 19);
        s2 = ((s2 & 0xFFFFFFF8u) << 4) ^ (((s2 << 2) ^ s2) >> 25);
        s3 = ((s3 & 0xFFFFFFF0u) << 17) ^ (((s3 << 3) ^ s3) >> 11);
        return o;
    }
};
struct Lfsr113 {
    uint32_t z1, z2, z3, z4;
    void init(uint32_t seed, uint32_t salt) {
        z1 = (seed ^ salt ^ 0x03707344u) | 0x80000000u;
        z2 = (seed ^ salt ^ 0xA4093822u) | 0x80000000u;
        z3 = (seed ^ salt ^ 0x299F31D0u) | 0x80000000u;
        z4 = (seed ^ salt ^ 0x082EFA98u) | 0x80000000u;
    }
    uint32_t next() {
        uint32_t o = z1 ^ z2 ^ z3 ^ z4;
        z1 = ((z1 & 0xFFFFFFFEu) << 18) ^ (((z1 << 6) ^ z1) >> 13);
        z2 = ((z2 & 0xFFFFFFF8u) << 2) ^ (((z2 << 2) ^ z2) >> 27);
        z3 = ((z3 & 0xFFFFFFF0u) << 7) ^ (((z3 << 13) ^ z3) >> 21);
        z4 = ((z4 & 0xFFFFFF80u) << 13) ^ (((z4 << 3) ^ z4) >> 12);
        return o;
    }
};
static std::vector<int32_t> g_ftab, g_trig;
static void load_tables(const std::string& dir) {
    auto rd = [&](const char* name, std::vector<int32_t>& v, bool sgn) {
        FILE* f = fopen((dir + "/" + name).c_str(), "r");
        if (!f) { fprintf(stderr, "cannot open %s/%s\n", dir.c_str(), name); exit(1); }
        unsigned x;
        while (fscanf(f, "%x", &x) == 1) v.push_back(sgn && (x & 0x20000) ? (int32_t)x - 0x40000 : (int32_t)x);
        fclose(f);
    };
    rd("hsv_ftab.mem", g_ftab, false);
    rd("hsv_trig.mem", g_trig, true);
    if (g_ftab.size() != 8192 || g_trig.size() != 2048) { fprintf(stderr, "bad table size\n"); exit(1); }
}
struct HwGauss {
    Lfsr113 a, c; Taus88 b;
    void init(uint32_t seed, uint32_t salt) {
        a.init(seed, salt ^ 0x1F83D9ABu); b.init(seed, salt ^ 0x5BE0CD19u); c.init(seed, salt ^ 0xCBBB9D5Du);
    }
    inline void next(int64_t& n0, int64_t& n1) {       // 20 fraction bits
        uint32_t wa = a.next(), wb = b.next(), wc = c.next();
        uint64_t w = ((uint64_t)wa << 32) | wb;
        int e = w ? __builtin_clzll(w) : 63;
        int64_t r = g_ftab[(e << 7) | (wc & 127)];
        unsigned ang = (wc >> 7) & 2047;
        n0 = (g_trig[ang] * r + 256) >> 9;
        n1 = (g_trig[(ang - 512) & 2047] * r + 256) >> 9;
    }
};
// quantiser of the lane: p has 33 fraction bits
static inline int hw_quant(int64_t p, int qmode, int* neg) {
    int q = (int)((p >> 33) & 1023);
    if (q & 512) q -= 1024;
    *neg = q < 0;
    int mag;
    if (qmode == 2) mag = 7;
    else if (qmode == 0) mag = (q > 7 || q < -7) ? 7 : (q < 0 ? -q : q);
    else mag = (q > 3 || q < -4) ? 7 : (q < 0 ? (-2 * q - 1) : (2 * q + 1));
    return (*neg << 3) | mag;
}

static double qfunc(double x) { return 0.5 * std::erfc(x / std::sqrt(2.0)); }
// Union bound on the bit error rate of the (171,133) code, unquantised soft
// decision. Information weight spectrum of the rate-1/2 code, d = 10, 12, ...
static double union_bound(double ebn0_db) {
    static const double c[] = {36, 211, 1404, 11633, 77433, 502690, 3322763, 21292910, 134365911, 843425871};
    double e = std::pow(10.0, ebn0_db / 10.0), s = 0;
    for (int i = 0; i < 10; i++) s += c[i] * qfunc(std::sqrt(2.0 * (10 + 2 * i) * 0.5 * e));
    return s;
}

static void usage() {
    fprintf(stderr,
        "hsv_model ber  <rate 0..4> <qmode 1|3|4> <gain> <L> <ebn0 from> <to> <step> <max bits> <max errs> [threads] [W]\n"
        "hsv_model gen  <outprefix> <lanes> <steps> <rate> <qmode> <gain> <L> <ebn0> <seed>\n"
        "hsv_model spread <steps> <seed>\n"
        "hsv_model hw   <mem dir> <cores> <streams 1|2> <L> <rate> <qmode 0|1|2> <gain> <scale> <seed> <symbols> <noise offset, 23> [marks]\n"
        "               gain/scale: register values (13 fraction bits). Prints cumulative counts per core.\n");
    exit(2);
}

int main(int argc, char** argv) {
    if (argc < 2) usage();
    std::string mode = argv[1];
    if (mode == "ber") {
        if (argc < 11) usage();
        int rate = atoi(argv[2]), qmode = atoi(argv[3]);
        double gain = atof(argv[4]);
        int L = atoi(argv[5]);
        double e0 = atof(argv[6]), e1 = atof(argv[7]), es = atof(argv[8]);
        double maxbits = atof(argv[9]), maxerrs = atof(argv[10]);
        int nthr = argc > 11 ? atoi(argv[11]) : 8;
        int W = argc > 12 ? atoi(argv[12]) : 8;
        printf("# rate %d qmode %d gain %g L %d W %d\n", rate, qmode, gain, L, W);
        printf("# ebn0_db bits errs ber raw_ser raw_theory union_bound_r12\n");
        for (double e = e0; e <= e1 + 1e-9; e += es) {
            double R = PUNC_RATE[rate];
            double sigma = std::sqrt(1.0 / (2.0 * R * std::pow(10.0, e / 10.0)));
            std::atomic<long long> bits(0), errs(0), rawn(0), rawe(0);
            std::atomic<bool> stop(false);
            std::vector<std::thread> th;
            for (int t = 0; t < nthr; t++) th.emplace_back([&, t]() {
                Rng r(0x1234567ull * (t + 1) + (uint64_t)(e * 1000) * 7919ull + rate * 131 + qmode);
                const int N = 1 << 16;
                std::vector<uint8_t> sym(2 * N), src(N);
                Decoder d(W, L);
                while (!stop.load()) {
                    Chan ch{rate, qmode, sigma, gain, rate == 0};
                    d.reset();
                    long long re = 0, rn = 0;
                    for (int n = 0; n < N; n++) {
                        int u = (int)(r.next() >> 63);
                        src[n] = (uint8_t)u;
                        unsigned st = ch.enc;
                        ch.sym(u, r, &sym[2 * n]);
                        int c = code_of(st, u);
                        if (sym[2 * n] & 7)     { rn++; re += ((sym[2 * n] >> 3) != (c >> 1)); }
                        if (sym[2 * n + 1] & 7) { rn++; re += ((sym[2 * n + 1] >> 3) != (c & 1)); }
                    }
                    std::vector<uint8_t> out = d.decode(sym);
                    long long be = 0, bn = 0;
                    for (size_t i = 256; i < out.size(); i++) { bn++; be += (out[i] != src[i]); }
                    bits += bn; errs += be; rawn += rn; rawe += re;
                    if (bits.load() >= maxbits || errs.load() >= maxerrs) stop.store(true);
                }
            });
            for (auto& x : th) x.join();
            double R2 = PUNC_RATE[rate];
            double rawth = qfunc(std::sqrt(2.0 * R2 * std::pow(10.0, e / 10.0)));
            printf("%.2f %lld %lld %.4e %.5e %.5e %.4e\n", e, bits.load(), errs.load(),
                   (double)errs.load() / (double)bits.load(), (double)rawe.load() / (double)rawn.load(),
                   rawth, union_bound(e));
            fflush(stdout);
        }
    } else if (mode == "gen") {
        if (argc < 11) usage();
        std::string pre = argv[2];
        int lanes = atoi(argv[3]); long steps = atol(argv[4]);
        int rate = atoi(argv[5]), qmode = atoi(argv[6]);
        double gain = atof(argv[7]); int L = atoi(argv[8]);
        double e = atof(argv[9]); uint64_t seed = strtoull(argv[10], 0, 0);
        double sigma = std::sqrt(1.0 / (2.0 * PUNC_RATE[rate] * std::pow(10.0, e / 10.0)));
        for (int l = 0; l < lanes; l++) {
            Rng r(seed * 1000003ull + l);
            Chan ch{rate, qmode, sigma, gain, rate == 0};
            std::vector<uint8_t> sym(2 * steps), src(steps);
            for (long n = 0; n < steps; n++) { src[n] = (uint8_t)(r.next() >> 63); ch.sym(src[n], r, &sym[2 * n]); }
            Decoder d(8, L);
            std::vector<uint8_t> out = d.decode(sym);
            long nerr = 0;
            for (size_t i = 0; i < out.size(); i++) nerr += (out[i] != src[i]);
            FILE* f = fopen((pre + "_stim" + std::to_string(l) + ".hex").c_str(), "w");
            for (long n = 0; n < steps; n++) fprintf(f, "%x%x\n", sym[2 * n], sym[2 * n + 1]);
            fclose(f);
            f = fopen((pre + "_exp" + std::to_string(l) + ".hex").c_str(), "w");
            for (size_t i = 0; i < out.size(); i++) fprintf(f, "%d\n", out[i]);
            fclose(f);
            printf("lane %d: %ld steps, %zu decoded bits, %ld bit errors vs source\n", l, steps, out.size(), nerr);
        }
    } else if (mode == "spread") {
        // Wrapped 8-bit metrics against unbounded ones on hostile inputs, and
        // the largest candidate difference / metric spread ever seen.
        if (argc < 4) usage();
        long steps = atol(argv[2]); Rng r(strtoull(argv[3], 0, 0));
        Decoder w(8, 124), ref(8, 124); ref.wide = true;
        long mism = 0; unsigned enc = 0;
        for (long n = 0; n < steps; n++) {
            int kind = (n >> 14) % 4, s0, s1;
            int u = (int)(r.next() >> 63);
            int c = code_of(enc, u); enc = ((enc << 1) | u) & 63;
            uint64_t x = r.next();
            if (kind == 0) { s0 = (int)(x & 15); s1 = (int)((x >> 4) & 15); }            // anything
            else if (kind == 1) { s0 = 7 | (int)((x & 1) << 3); s1 = 7 | (int)((x & 2) << 2); } // full confidence, random
            else if (kind == 2) {                                                         // codeword at full confidence,
                s0 = 7 | ((c >> 1) << 3); s1 = 7 | ((c & 1) << 3);                        // bursts of flips
                if (((x >> 8) & 255) < 24) s0 ^= 8;
                if (((x >> 16) & 255) < 24) s1 ^= 8;
            } else { s0 = (int)(7 - (x & 1)) | ((c >> 1) << 3); s1 = 7 | ((int)((x >> 3) & 1) << 3); }
            uint64_t d1 = w.step(s0, s1), d2 = ref.step(s0, s1, true);
            if (d1 != d2) mism++;
        }
        printf("steps %ld  decision vectors differing (8-bit wrapped vs unbounded): %ld\n", steps, mism);
        printf("largest |A-B| seen: %ld (bound 10*7 = 70, must stay below 128)\n", ref.max_absdiff);
        printf("largest metric spread seen: %ld (bound 8*7 = 56)\n", ref.max_spread);
        return mism != 0;
    } else if (mode == "hw") {
        if (argc < 12) usage();
        load_tables(argv[2]);
        int ncore = atoi(argv[3]), C = atoi(argv[4]), L = atoi(argv[5]);
        int rate = atoi(argv[6]), qmode = atoi(argv[7]);
        int64_t gain = atoll(argv[8]), scale = atoll(argv[9]);
        uint32_t seed = (uint32_t)strtoull(argv[10], 0, 0);
        long nsym = atol(argv[11]);
        int noff = argc > 12 ? atoi(argv[12]) : 23;
        int64_t rnd = (qmode == 0) ? (1ll << 32) : 0;
        int64_t c_pos = rnd + (gain << 20), c_neg = rnd - (gain << 20);
        for (int core = 0; core < ncore; core++) {
            uint32_t salt = 0x9E3779B9u * (uint32_t)(core + 1);
            HwGauss g; g.init(seed, salt);
            int64_t n0, n1;
            for (int i = 0; i < noff; i++) g.next(n0, n1);
            uint32_t prbs = ((seed ^ salt) & 0x7FFFFFFFu) | 1u;
            unsigned enc[2] = {0, 0}; int ph[2] = {0, 0};
            std::vector<uint8_t> src(nsym), sym[2];
            std::vector<long> rawcum(nsym + 1, 0);
            for (long j = 0; j < nsym; j++) {
                int sb = ((prbs >> 30) ^ (prbs >> 27)) & 1;
                prbs = ((prbs << 1) | sb) & 0x7FFFFFFFu;
                int st = j % C;
                int cd = code_of(enc[st], sb);
                enc[st] = ((enc[st] << 1) | sb) & 63;
                int keep = PUNC_MASK[rate][ph[st]];
                if (++ph[st] == PUNC_LEN[rate]) ph[st] = 0;
                g.next(n0, n1);
                int ng0, ng1;
                int q0 = hw_quant(n0 * scale + ((cd >> 1) ? c_neg : c_pos), qmode, &ng0);
                int q1 = hw_quant(n1 * scale + ((cd & 1) ? c_neg : c_pos), qmode, &ng1);
                rawcum[j + 1] = rawcum[j] + (ng0 != (cd >> 1)) + (ng1 != (cd & 1));
                sym[st].push_back((keep & 2) ? q0 : (q0 & 8));
                sym[st].push_back((keep & 1) ? q1 : (q1 & 8));
                src[j] = (uint8_t)sb;
            }
            std::vector<uint8_t> out[2];
            for (int st = 0; st < C; st++) { Decoder d(8, L); out[st] = d.decode(sym[st]); }
            // cumulative decoded-bit errors in source order
            printf("core %d:", core);
            long errs = 0, nb = 0;
            std::vector<long> marks;
            for (int a = 13; a < argc; a++) {              // +n: bits mark, -n: raw errors of the first n symbols
                long mk = atol(argv[a]);
                if (mk >= 0) marks.push_back(mk);
                else if (-mk <= nsym) printf(" raw(%ld sym) %ld;", -mk, rawcum[-mk]);
            }
            size_t mi = 0;
            for (long j = 0; j < nsym; j++) {
                size_t k = j / C;
                if (k >= out[j % C].size()) break;
                errs += (out[j % C][k] != src[j]); nb++;
                while (mi < marks.size() && marks[mi] == nb) { printf(" bits %ld errs %ld raw %ld;", nb, errs, rawcum[nb]); mi++; }
            }
            printf(" all: bits %ld errs %ld; raw(%ld sym) %ld\n", nb, errs, nsym, rawcum[nsym]);
        }
    } else usage();
    return 0;
}
