// Search over received sequences for the largest stored path metric of the
// K=7 171/133 decoder (masks 0o117/0o155), soft input sign + magnitude 0..3.
//
//   stored_t(s) = M_t(s) - min_s' M_{t-1}(s')      (what the 5-bit memory holds)
//
// Start: state 0 = 0, every other state = C.
//
//   spread_search exh  C T [mags]   exhaustive over all sequences of T symbols
//                                   (mags: bit mask of the magnitudes allowed, default 15 = 0..3)
//   spread_search beam C T W seed   beam search, width W, T symbols, random tie order
//   spread_search rand C T N seed   N random sequences of T symbols (C < 0: from random start
//                                   vectors 0..31, unbounded metrics)
//   spread_search upset K T N seed  5-bit memory that wraps, random start vector (any 0..31, as after
//                                   an upset), then T symbols: K = 0 uniformly random symbols,
//                                   1 = noiseless codeword, 2 = codeword with 10 % of the bits
//                                   inverted at random magnitude. Prints the last symbol at which
//                                   a value wrapped, over N trials.
//
// Prints the largest stored value seen at every symbol, and the largest spread.
#include <cstdio>
#include <cstdlib>
#include <cstdint>
#include <cstring>
#include <vector>
#include <algorithm>
#include <random>

static const int S = 64;
static int lab[32];            // branch label of (p0 = x, b = 0), 2 bits {c0, c1}

static int par(unsigned x) { return __builtin_popcount(x) & 1; }

struct Sym { int s0, m0, s1, m1; };   // sign/magnitude of the two code bits
static std::vector<Sym> alpha;

static void build(int magmask) {
    for (int x = 0; x < 32; x++) {
        unsigned r = (unsigned)x << 1;
        lab[x] = (par(r & 0117) << 1) | par(r & 0155);
    }
    // 7 x 7 distinct received symbols when all magnitudes are allowed (sign of magnitude 0 is irrelevant)
    for (int m0 = 0; m0 <= 3; m0++) for (int s0 = 0; s0 < (m0 ? 2 : 1); s0++)
    for (int m1 = 0; m1 <= 3; m1++) for (int s1 = 0; s1 < (m1 ? 2 : 1); s1++) {
        if (!((magmask >> m0) & 1) || !((magmask >> m1) & 1)) continue;
        alpha.push_back({s0, m0, s1, m1});
    }
}

// one symbol; returns min of the new (unnormalised relative to old min) vector
// in:  m[] relative to anything.  out: n[] = true new metrics (same reference).
static inline void acs(const int *m, int *n, const Sym &y) {
    int cost[4];                       // cost of label l = {c0, c1}
    for (int l = 0; l < 4; l++)
        cost[l] = (((l >> 1) & 1) != y.s0 ? y.m0 : 0) + ((l & 1) != y.s1 ? y.m1 : 0);
    for (int x = 0; x < 32; x++) {
        int c = cost[lab[x]], cb = cost[lab[x] ^ 3];
        int a = m[x], b = m[x + 32];
        n[2 * x]     = std::min(a + c,  b + cb);
        n[2 * x + 1] = std::min(a + cb, b + c);
    }
}

static inline int vmin(const int *m) { int v = m[0]; for (int i = 1; i < S; i++) v = std::min(v, m[i]); return v; }
static inline int vmax(const int *m) { int v = m[0]; for (int i = 1; i < S; i++) v = std::max(v, m[i]); return v; }

static int T;
static std::vector<int> best_stored, best_spread;

static void dfs(const int *m, int t) {
    if (t == T) return;
    int mn = vmin(m);
    int n[S];
    for (const Sym &y : alpha) {
        acs(m, n, y);
        int st = vmax(n) - mn;             // largest stored value of this symbol
        int sp = vmax(n) - vmin(n);
        if (st > best_stored[t + 1]) best_stored[t + 1] = st;
        if (sp > best_spread[t + 1]) best_spread[t + 1] = sp;
        dfs(n, t + 1);
    }
}

int main(int argc, char **argv) {
    if (argc < 4) { fprintf(stderr, "usage\n"); return 1; }
    std::string mode = argv[1];
    int C = atoi(argv[2]);
    T = atoi(argv[3]);
    best_stored.assign(T + 2, 0); best_spread.assign(T + 2, 0);
    int m0[S]; for (int i = 0; i < S; i++) m0[i] = i ? C : 0;
    if (mode == "exh") {
        build(argc > 4 ? atoi(argv[4]) : 15);
        dfs(m0, 0);
    } else if (mode == "beam") {
        build(15);
        int Wd = atoi(argv[4]); unsigned seed = argc > 5 ? atoi(argv[5]) : 1;
        std::mt19937 rng(seed);
        struct Node { int m[S]; int score; };
        std::vector<Node> cur(1), nxt;
        memcpy(cur[0].m, m0, sizeof m0); cur[0].score = 0;
        for (int t = 0; t < T; t++) {
            nxt.clear();
            for (const Node &nd : cur) {
                int mn = vmin(nd.m);
                for (const Sym &y : alpha) {
                    Node c; acs(nd.m, c.m, y);
                    int mx = vmax(c.m), mn2 = vmin(c.m);
                    int st = mx - mn, sp = mx - mn2;
                    if (st > best_stored[t + 1]) best_stored[t + 1] = st;
                    if (sp > best_spread[t + 1]) best_spread[t + 1] = sp;
                    // score: favour large spread and many states near the top
                    long sum = 0; for (int i = 0; i < S; i++) sum += c.m[i] - mn2;
                    c.score = sp * 4096 + (int)sum * 8 + (int)(rng() & 7);
                    for (int i = 0; i < S; i++) c.m[i] -= mn2;
                    nxt.push_back(c);
                }
            }
            if ((int)nxt.size() > Wd) {
                std::nth_element(nxt.begin(), nxt.begin() + Wd, nxt.end(), [](const Node &a, const Node &b) { return a.score > b.score; });
                nxt.resize(Wd);
            }
            cur.swap(nxt);
        }
    } else if (mode == "rand") {
        build(15);
        long N = atol(argv[4]); unsigned seed = argc > 5 ? atoi(argv[5]) : 1;
        std::mt19937 rng(seed);
        // random start vectors 0..31 (C < 0) or the normal start (C >= 0)
        for (long k = 0; k < N; k++) {
            int m[S], n[S];
            if (C < 0) for (int i = 0; i < S; i++) m[i] = rng() & 31; else memcpy(m, m0, sizeof m0);
            for (int t = 0; t < T; t++) {
                int mn = vmin(m);
                // mostly "greedy adversarial": try a few random symbols, keep the one with the largest stored value
                int bst = -1; int keep[S];
                int tries = 1 + (rng() % 6);
                for (int q = 0; q < tries; q++) {
                    acs(m, n, alpha[rng() % alpha.size()]);
                    int st = vmax(n) - mn;
                    if (st > bst) { bst = st; memcpy(keep, n, sizeof n); }
                }
                int sp = vmax(keep) - vmin(keep);
                if (bst > best_stored[t + 1]) best_stored[t + 1] = bst;
                if (sp > best_spread[t + 1]) best_spread[t + 1] = sp;
                int mn2 = vmin(keep);
                for (int i = 0; i < S; i++) m[i] = keep[i] - mn2;
            }
        }
    }
    else if (mode == "upset") {
        build(15);
        long N = atol(argv[4]); unsigned seed = argc > 5 ? atoi(argv[5]) : 1;
        std::mt19937 rng(seed);
        std::vector<long> wraps(T + 2, 0);
        int last = 0; long trials_wrapped = 0;
        for (long k = 0; k < N; k++) {
            int m[S], n[S];
            for (int i = 0; i < S; i++) m[i] = rng() & 31;
            int st = rng() & 63; bool any = false;
            for (int t = 0; t < T; t++) {
                Sym y;
                if (C == 0) y = alpha[rng() % alpha.size()];
                else {
                    int b = rng() & 1; unsigned r = ((unsigned)st << 1) | b; st = r & 63;
                    y = {par(r & 0117), 3, par(r & 0155), 3};
                    if (C == 2) {
                        if (rng() % 10 == 0) { y.s0 ^= 1; y.m0 = rng() & 3; }
                        if (rng() % 10 == 0) { y.s1 ^= 1; y.m1 = rng() & 3; }
                    }
                }
                int mn = vmin(m);
                acs(m, n, y);
                bool w = false;
                for (int i = 0; i < S; i++) { int v = n[i] - mn; if (v > 31) w = true; m[i] = v & 31; }
                if (w) { wraps[t + 1]++; any = true; if (t + 1 > last) last = t + 1; }
            }
            trials_wrapped += any;
        }
        printf("upset kind=%d T=%d N=%ld: trials with a wrap %ld, last symbol with a wrap %d\n", C, T, N, trials_wrapped, last);
        printf("wraps per symbol:"); for (int t = 1; t <= std::min(T, 40); t++) printf(" %ld", wraps[t]); printf("\n");
        return 0;
    }
    printf("%s C=%d T=%d alphabet=%zu\n", mode.c_str(), C, T, alpha.size());
    printf("t      :"); for (int t = 1; t <= T; t++) printf(" %2d", t); printf("\n");
    printf("stored :"); for (int t = 1; t <= T; t++) printf(" %2d", best_stored[t]); printf("\n");
    printf("spread :"); for (int t = 1; t <= T; t++) printf(" %2d", best_spread[t]); printf("\n");
    printf("max stored %d, max spread %d\n", *std::max_element(best_stored.begin(), best_stored.end()), *std::max_element(best_spread.begin(), best_spread.end()));
    return 0;
}
