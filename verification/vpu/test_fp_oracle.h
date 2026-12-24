#pragma once
extern "C" {
#include "softfloat.h"
}

// NEMU and Spike sum from the seed left to right. Compare both associations
// independently, rounding and accruing SoftFloat exceptions at every node.
static void test_fp_oracle() {
    require(TEST_VLEN == 128 && TEST_ELEN == 64, "FP oracle geometry");
    unsigned cases = 0, distinct = 0;
    softfloat_detectTininess = softfloat_tininess_afterRounding;
    for (unsigned sew : {2u, 3u}) {
        const bool dbl = sew == 3;
        const uint64_t sign = 1ULL << (dbl ? 63 : 31);
        const uint64_t inf = dbl ? 0x7ff0000000000000ULL : 0x7f800000;
        const uint64_t normal = 1ULL << (dbl ? 52 : 23);
        const uint64_t nan = inf + normal / 2;
        const uint64_t edges[] = {0, sign, 1, sign + 1, normal - 1, normal, inf - 1, inf,
                                  sign + inf, inf + 1, nan + 123, fp_bits(1, sew)};
        auto sample = [&]() {
            uint64_t bits = random64();
            if ((bits & 3) == 0) return edges[random64() % 12];
            return dbl ? bits : uint64_t(uint32_t(bits));
        };
        auto canonical = [&](uint64_t x) { return (x & ~sign) > inf ? nan : x; };
        auto single = [](uint64_t x) { return float32_t{uint32_t(x)}; };
        auto add = [&](uint64_t x, uint64_t y) {
            return canonical(dbl ? f64_add({x}, {y}).v : f32_add(single(x), single(y)).v);
        };
        auto minmax = [&](uint64_t a, uint64_t b, bool maximum) {
            const auto ma = a & ~sign, mb = b & ~sign;
            if ((ma > inf && ma < nan) || (mb > inf && mb < nan))
                softfloat_exceptionFlags |= softfloat_flag_invalid;
            if (ma > inf) return mb > inf ? nan : b;
            if (mb > inf) return a;
            if (!ma && !mb) return maximum ? (a & b) : (a | b);
            const bool less = dbl ? f64_lt_quiet({a}, {b}) : f32_lt_quiet(single(a), single(b));
            return (less == maximum) ? b : a;
        };
        for (unsigned rm = 0; rm < 5; ++rm) for (unsigned lm = 0; lm < 4; ++lm) {
            softfloat_roundingMode = rm;
            const unsigned n = (16 << lm) >> sew;
            for (unsigned trial = 0; trial < 64; ++trial) {
                const unsigned vl = trial < 3 ? n : random64() % (n + 1);
                const uint32_t mask = trial == 1 ? 0 : trial % 4 ? random64() : UINT32_MAX;
                const unsigned policy = (trial / 4) & 3;
                const auto where = " sew=" + std::to_string(sew) + " lm=" + std::to_string(lm)
                    + " rm=" + std::to_string(rm) + " trial=" + std::to_string(trial);
                require(configure((sew << 3) | lm | (policy << 6), vl) == vl, "oracle VL");
                host(true, 0, 2, mask);
                auto active = [&](unsigned i) { return i < vl && ((mask >> i) & 1); };
                std::vector<uint64_t> x(n), y(n), z(n);
                for (unsigned i = 0; i < n; ++i) {
                    x[i] = sample();
                    y[i] = sample();
                    z[i] = sample();
                    if (!trial) {
                        x[i] = i < 2 ? ((inf - 1) ^ (i ? sign : 0)) : 0;
                        y[i] = fp_bits(1, sew);
                    }
                    if (trial == 1) y[i] = inf + 1;
                    host(true, 16*16 + (i << sew), sew, x[i]);
                    host(true, 24*16 + (i << sew), sew, y[i]);
                    host(true, 8*16 + (i << sew), sew, z[i]);
                }
                const uint64_t identity = rm == 2 ? 0 : sign;
                std::vector<uint64_t> level(n, identity);
                bool any = false;
                for (unsigned i = 0; i < n; ++i) if (active(i)) {
                    any = true;
                    level[i] = x[i];
                }
                softfloat_exceptionFlags = 0;
                for (unsigned width = n; width > 1; width >>= 1)
                    for (unsigned i = 0; i < width/2; ++i)
                        level[i] = add(level[2*i], level[2*i+1]);
                const uint64_t tree = any ? add(y[0], level[0]) : y[0];
                const unsigned tree_flags = softfloat_exceptionFlags;
                softfloat_exceptionFlags = 0;
                uint64_t seq = y[0];
                for (unsigned i = 0; i < n; ++i) if (active(i)) seq = add(seq, x[i]);
                distinct += seq != tree || tree_flags != softfloat_exceptionFlags;
                const unsigned seq_flags = softfloat_exceptionFlags;
                auto previous = host(false, 4*16, sew, 0);
                for (unsigned op : {1u, 3u, 5u, 7u}) {
                    auto expected = op == 1 ? tree : seq;
                    unsigned flags = op == 1 ? tree_flags : seq_flags;
                    if (op >= 5) {
                        softfloat_exceptionFlags = 0;
                        expected = y[0];
                        for (unsigned i = 0; i < n; ++i)
                            if (active(i)) expected = minmax(expected, x[i], op == 7);
                        flags = softfloat_exceptionFlags;
                    }
                    const auto r = command(integer(op, 1, 4, 16, 24, mask == UINT32_MAX),
                                           0, 0, false, 0, rm);
                    require(!r.trap && r.fflags == flags, "reduction status " + std::to_string(op) + where);
                    require(host(false, 4*16, sew, 0) == (vl ? expected : previous),
                            "reduction value " + std::to_string(op) + where);
                    ++cases;
                }

                // Rotate through all eight destructive multiply/add variants.
                const unsigned op = 0x28 + trial % 8;
                const unsigned start = trial % 3 == 2 ? random64() % (n + 1) : 0;
                if (start) write_csr(0x008, start);
                softfloat_exceptionFlags = 0;
                for (unsigned i = start; i < n; ++i) if (active(i)) {
                    uint64_t a = y[i] ^ (op & 1 ? sign : 0);
                    uint64_t b = op & 4 ? x[i] : z[i];
                    uint64_t c = (op & 4 ? z[i] : x[i]) ^ ((op ^ (op >> 1)) & 1 ? sign : 0);
                    z[i] = canonical(dbl ? f64_mulAdd({a}, {b}, {c}).v
                                         : f32_mulAdd(single(a), single(b), single(c)).v);
                }
                auto r = command(integer(op, 1, 8, 16, 24, mask == UINT32_MAX), 0, 0, false, 0, rm);
                require(!r.trap && r.fflags == softfloat_exceptionFlags, "FMA flags" + where);
                if (start) require(read_csr(0x008) == 0, "FMA restart" + where);
                for (unsigned i = 0; i < n; ++i) {
                    auto actual = host(false, 8*16 + (i << sew), sew, 0);
                    const bool agnostic = start < vl && i >= start && !active(i)
                        && (policy & (i < vl ? 2 : 1));
                    require(actual == z[i] || (agnostic && actual == (sign | (sign - 1))),
                            "FMA element " + std::to_string(i) + where);
                }
                ++cases;
            }
        }
    }
    require(distinct > 0, "association not exercised");
    std::printf("PASS fp-oracle cases=%u different_associations=%u\n", cases, distinct);
}
