#pragma once
static uint64_t fp_bits(int value, unsigned sew) {
    uint64_t bits = 0;
    if (sew == 2) {
        float f = float(value);
        uint32_t x;
        std::memcpy(&x, &f, 4);
        bits = x;
    } else {
        double f = double(value);
        std::memcpy(&bits, &f, 8);
    }
    return bits;
}
// A masked scan must consume the predicate left by the preceding FP write to v0.
static void test_fp_stream_predicate() {
    if (TEST_VLEN != 128 || TEST_ELEN < 32) return;
    constexpr unsigned row_bytes = 16;
    for (unsigned off = 0; off < row_bytes; off += 8)
        host(true, 16 * row_bytes + off, 3, UINT64_MAX);
    const auto scan = [](unsigned operation) {
        const auto result = command(integer(0x10, 2, 5, 16, operation, false));
        require(!result.trap, "masked scan after FP write");
        return result.value;
    };
    configure(0, 16);
    require(!command(integer(0x17, 3, 0, 0, 31, true)).trap, "prime v0 with ones");
    configure(3, 128);
    require(scan(16) == 128, "initial cached predicate");

    for (unsigned lanes : {4u, 1u}) {
        configure(2u << 3, lanes);
        for (unsigned lane = 0; lane < lanes; ++lane) {
            host(true, 8 * row_bytes + 4 * lane, 2, fp_bits(1, 2));
            host(true, 12 * row_bytes + 4 * lane, 2, fp_bits(lanes == 4 ? 1 : 2, 2));
        }
        require(!command(integer(0, 1, 0, 8, 12, true)).trap, "vfadd.vv into v0");
        configure(3, 128);
        // Four 2.0f words each set bit 30. Replacing just word zero with
        // 3.0f sets bit 22 as well, preserving the three disabled words.
        require(scan(17) == (lanes == 4 ? 30u : 22u), "first predicate bit after vfadd");
        require(scan(16) == (lanes == 4 ? 4u : 5u), "predicate population after vfadd");
    }
    std::puts("PASS FP stream full and partial v0 writes followed by masked scans");
}

// Exercise dense rows and partial writes with the same top-level command timing as other suites.
static void test_vector_fp_stream() {
    const unsigned rb = TEST_VLEN / 8;
    unsigned cases = 0;
    for (unsigned sew = 2; (8u << sew) <= TEST_ELEN; ++sew) {
        const unsigned bytes = 1u << sew;
        for (unsigned lm : {2u, 3u}) {
            const unsigned capacity = (rb << lm) / bytes;
            for (unsigned fn : {0x2cu, 0u, 0x24u}) {
                for (unsigned scenario = 0; scenario < 9; ++scenario) {
                    initialize();
                    const unsigned vs2 = scenario == 5 ? 0 : 16;
                    const unsigned vs1 = scenario == 6 ? vs2 : 24;
                    const unsigned vd = scenario == 1 ? vs1 : scenario == 2 ? vs2
                        : scenario == 3 || scenario == 7 ? 0 : 8;
                    const bool masked = scenario == 1 || scenario == 2 || scenario == 4
                        || scenario == 5 || scenario == 7 || scenario == 8;
                    const unsigned start = scenario == 8 ? capacity / 2 + 1 : masked ? 1u : 0u;
                    const unsigned vl = configure((sew << 3) | lm | ((scenario % 4) << 6),
                                                  masked ? capacity - 1 : capacity);
                    for (unsigned reg : {vd, vs2, vs1}) {
                        for (unsigned i = 0; i < capacity; ++i) {
                            const auto value = fp_bits(1 + int((reg + i) % 7), sew);
                            host(true, reg * rb + bytes * i, sew, value);
                            put(reg * rb + bytes * i, bytes, value);
                        }
                    }
                    // With v0 as a source, leave the two overwritten FP32 lanes disabled.
                    // The remaining bytes of v0 are both source data and predicate bits.
                    if (masked) {
                        const uint32_t pattern = scenario == 4 ? 0 : 0xf72d00bc;
                        unsigned count = (capacity + 7) / 8;
                        if (vs2 == 0) count = std::min(count, 8u);
                        for (unsigned b = 0; b < count; ++b) {
                            const uint8_t bits = uint8_t(pattern >> (8 * (b % 4)));
                            host(true, b, 0, bits);
                            put(b, 1, bits);
                        }
                    }
                    write_csr(8, start);
                    const auto r = command(integer(fn, 1, vd, vs2, vs1, !masked));
                    if (masked && vd == 0) {
                        require(r.trap && !r.fp_dirty && !r.fflags, "masked FP destination v0");
                        require(read_csr(8) == start, "illegal FP command changed vstart");
                    } else {
                        require(!r.trap && r.dirty && r.fp_dirty && !r.fflags, "FP stream status");
                        for (unsigned i = start; i < vl; ++i) {
                            if (masked && !((get(i / 8, 1) >> (i % 8)) & 1)) continue;
                            const int a = 1 + int((vs2 + i) % 7);
                            const int b = 1 + int((vs1 + i) % 7);
                            const int c = 1 + int((vd + i) % 7);
                            const int value = fn == 0 ? a + b : fn == 0x24 ? a * b : a * b + c;
                            put(vd * rb + bytes * i, bytes, fp_bits(value, sew));
                        }
                        require(read_csr(8) == 0, "FP stream restart");
                    }
                    compare_memory("FP row stream");
                    if (scenario == 0) {
                        const char* name = fn == 0 ? "vfadd" : fn == 0x24 ? "vfmul" : "vfmacc";
                        std::printf("FP stream %s.vv e%u,m%u vl=%u command_cycles=%llu\n",
                                    name, bytes * 8, 1u << lm, vl,
                                    (unsigned long long)r.latency);
                    }
                    ++cases;
                }
            }
        }
    }
    std::printf("PASS fp_stream cases=%u commands=%llu\n", cases, (unsigned long long)commands);
}

static void test_vector_fp() {
    uint64_t cases = 0, negative = 0;
    const unsigned rb = TEST_VLEN / 8;
    const unsigned funcs[] = {0, 2, 0x24, 0x27, 0x28, 0x29, 0x2a, 0x2b, 0x2c, 0x2d, 0x2e, 0x2f};
    for (unsigned sew = 2; (8u << sew) <= TEST_ELEN; ++sew)
        for (int lm = -3; lm <= 3; ++lm) {
            if (lm < 0 && (8u << sew) > (TEST_ELEN >> -lm))
                continue;
            for (auto fn : funcs)
                for (unsigned form : {1u, 5u})
                    for (unsigned scenario = 0; scenario < 6; ++scenario) {
                        if (fn == 0x27 && form == 1)
                            continue;
                        initialize();
                        const unsigned vl = configure((sew << 3) | (lm & 7) | ((scenario % 4) << 6),
                                                      scenario == 0   ? 0
                                                      : scenario == 1 ? 1
                                                      : scenario == 2 ? 7
                                                                      : TEST_VLEN);
                        const unsigned vd = scenario == 3 ? 16 : 8, src = 16, bs = 24,
                                       start = scenario == 4   ? vl / 2
                                               : scenario == 5 ? vl
                                                               : 0;
                        const bool masked = scenario == 4;
                        const unsigned bytes = 1u << sew;
                        for (unsigned i = 0; i < vl; ++i) {
                            for (unsigned reg : {vd, src, bs}) {
                                const int n = int((reg + i) % 5) + 1;
                                const auto v = fp_bits(n, sew);
                                host(true, reg * rb + i * bytes, sew, v);
                                put(reg * rb + i * bytes, bytes, v);
                            }
                        }
                        const auto before = memory;
                        for (unsigned i = start & (TEST_VLEN - 1); i < vl; ++i) {
                            if (masked && !((before[i / 8] >> (i % 8)) & 1))
                                continue;
                            const int x = int((src + i) % 5) + 1,
                                      y = form == 5 ? -3 : int((bs + i) % 5) + 1,
                                      z = int((vd + i) % 5) + 1;
                            int result = 0;
                            switch (fn) {
                            case 0:
                                result = x + y;
                                break;
                            case 2:
                                result = x - y;
                                break;
                            case 0x24:
                                result = x * y;
                                break;
                            case 0x27:
                                result = y - x;
                                break;
                            case 0x28:
                                result = y * z + x;
                                break;
                            case 0x29:
                                result = -y * z - x;
                                break;
                            case 0x2a:
                                result = y * z - x;
                                break;
                            case 0x2b:
                                result = -y * z + x;
                                break;
                            case 0x2c:
                                result = y * x + z;
                                break;
                            case 0x2d:
                                result = -y * x - z;
                                break;
                            case 0x2e:
                                result = y * x - z;
                                break;
                            case 0x2f:
                                result = -y * x + z;
                                break;
                            }
                            // Exact cancellation may produce -0 under RDN; use RNE for these
                            // integer-valued equations, and test all modes separately below.
                            put(vd * rb + i * bytes, bytes, fp_bits(result, sew));
                        }
                        write_csr(0x008, start);
                        const uint64_t scalar =
                            fp_bits(-3, sew) | (sew == 2 ? 0xffffffff00000000ULL : 0);
                        const auto r =
                            command(integer(fn, form, vd, src, bs, !masked), 0, 0, false, scalar);
                        require(!r.trap && r.dirty && r.fp_dirty && !r.fflags && !r.rd,
                                "FP arithmetic completion");
                        require(read_csr(0x008) == 0, "FP restart clear");
                        compare_memory("FP arithmetic fn=" + std::to_string(fn));
                        ++cases;
                    }
        }
    for (unsigned sew = 2; (8u << sew) <= TEST_ELEN; ++sew)
        for (unsigned kind = 0; kind < 5; ++kind)
            for (unsigned rm = 0; rm < 5; ++rm)
                for (unsigned mode = 0; mode < 4; ++mode) {
                    initialize();
                    configure(sew << 3, 1);
                    const unsigned bytes = 1u << sew;
                    const uint64_t one = fp_bits(1, sew),
                                   inf = sew == 2 ? 0x7f800000ULL : 0x7ff0000000000000ULL;
                    const uint64_t qnan = sew == 2 ? 0x7fc00000ULL : 0x7ff8000000000000ULL;
                    uint64_t a = one, b = 1, out = rm == 3 ? one + 1 : one;
                    unsigned flags = 1, fn = 0;
                    if (kind == 1) {
                        a = inf - 1;
                        b = fp_bits(2, sew);
                        out = rm == 1 || rm == 2 ? inf - 1 : inf;
                        flags = 5;
                        fn = 0x24;
                    }
                    if (kind == 2) {
                        a = 1;
                        b = sew == 2 ? 0x3f000000ULL : 0x3fe0000000000000ULL;
                        out = rm == 3 || rm == 4 ? 1 : 0;
                        flags = 3;
                        fn = 0x24;
                    }
                    if (kind == 3) {
                        a = inf | 1;
                        b = one;
                        out = qnan;
                        flags = 16;
                    }
                    if (kind == 4) {
                        a = one;
                        b = 0;
                        out = qnan;
                        flags = 0;
                    }
                    host(true, 16 * rb, sew, a);
                    put(16 * rb, bytes, a);
                    host(true, 24 * rb, sew, b);
                    put(24 * rb, bytes, b);
                    // Modes suppress the exceptional element through mask, prestart or VL.
                    if (mode == 1) {
                        host(true, 0, 0, 0);
                        put(0, 1, 0);
                    }
                    if (mode == 2)
                        write_csr(0x008, 1);
                    if (mode == 3)
                        configure(sew << 3, 0);
                    if (mode == 0)
                        put(8 * rb, bytes, out);
                    // kind 4 exercises invalid FP32 scalar NaN boxing; for FP64 use qNaN.
                    const uint64_t scalar = sew == 2 ? uint64_t(0x3f800000) : qnan;
                    const auto r = command(integer(fn, kind == 4 ? 5 : 1, 8, 16, 24, mode != 1), 0,
                                           0, false, scalar, rm);
                    require(!r.trap && r.fp_dirty && r.fflags == (mode == 0 ? flags : 0),
                            "FP active flags");
                    compare_memory("FP flags");
                    ++cases;
                }
    for (unsigned mode = 0; mode < 10; ++mode) {
        initialize();
        configure(mode == 0 ? 0x100 : mode == 1 ? 0 : mode == 2 ? 8 : mode == 3 ? 17 : 16, 4);
        write_csr(0x008, 1);
        const auto insn = integer(0, 1, mode == 3 ? 9 : mode == 4 ? 0 : 8, 16, 24, mode != 4);
        const auto r =
            command(insn, 0, 0, mode == 9, 0, mode >= 5 && mode <= 7 ? mode : 0, mode != 8);
        if (mode != 9)
            require(r.trap && r.cause == 2 && !r.fflags && !r.fp_dirty && !r.dirty,
                    "FP illegal completion");
        require(read_csr(0x008) == 1, "FP illegal restart");
        compare_memory("FP illegal");
        ++negative;
    }
    std::printf("PASS vector_fp cases=%llu negative=%llu\n", (unsigned long long)cases,
                (unsigned long long)negative);
}

#pragma once
static void test_vector_fp_mixed() {
    uint64_t cases = 0;
    unsigned unions_seen = 0;
    const unsigned rb = TEST_VLEN / 8;
    for (unsigned sew = 2; (8u << sew) <= TEST_ELEN; ++sew)
        for (unsigned rm = 0; rm < 5; ++rm)
            for (unsigned rotation = 0; rotation < 4; ++rotation)
                for (unsigned scenario = 0; scenario < 8; ++scenario) {
                    initialize();
                    const unsigned bytes = 1u << sew, vd = scenario == 7 ? 16 : 8;
                    const unsigned vl = scenario == 3   ? 2
                                        : scenario == 4 ? 0
                                                        : 8,
                                   start = scenario == 2   ? 6
                                           : scenario == 5 ? 8
                                                           : 0;
                    configure((sew << 3) | 2 | ((scenario % 4) << 6),
                              vl); // LMUL=4 accommodates eight e64 elements at VLEN=128.
                    const uint64_t inf = sew == 2 ? 0x7f800000ULL : 0x7ff0000000000000ULL;
                    const uint64_t qnan = sew == 2 ? 0x7fc00000ULL : 0x7ff8000000000000ULL;
                    const uint64_t half = sew == 2 ? 0x3f000000ULL : 0x3fe0000000000000ULL;
                    const uint64_t lhs[] = {1, inf - 1, inf | 1, fp_bits(2, sew)};
                    const uint64_t rhs[] = {half, fp_bits(2, sew), fp_bits(1, sew),
                                            fp_bits(3, sew)};
                    const uint64_t expected[] = {rm == 3 || rm == 4 ? 1u : 0u,
                                                 rm == 1 || rm == 2 ? inf - 1 : inf, qnan,
                                                 fp_bits(6, sew)};
                    const unsigned exceptions[] = {3, 5, 16, 0};
                    for (unsigned i = 0; i < 8; ++i) {
                        unsigned kind = (i + rotation) % 4;
                        host(true, 16 * rb + i * bytes, sew, lhs[kind]);
                        put(16 * rb + i * bytes, bytes, lhs[kind]);
                        host(true, 24 * rb + i * bytes, sew, rhs[kind]);
                        put(24 * rb + i * bytes, bytes, rhs[kind]);
                    }
                    const bool masked = scenario == 1 || scenario == 6;
                    // Select two exception classes in mode 1; none in mode 6.
                    const unsigned mask = scenario == 1 ? 0x33 : scenario == 6 ? 0 : 0xff;
                    host(true, 0, 0, mask);
                    put(0, 1, mask);
                    write_csr(0x008, start);
                    unsigned expected_flags = 0;
                    for (unsigned i = start; i < vl; ++i) {
                        if (masked && !((mask >> i) & 1))
                            continue;
                        unsigned kind = (i + rotation) % 4;
                        expected_flags |= exceptions[kind];
                        put(vd * rb + i * bytes, bytes, expected[kind]);
                    }
                    auto r = command(integer(0x24, 1, vd, 16, 24, !masked), 0, 0, false, 0, rm);
                    require(!r.trap && r.fp_dirty && r.dirty && r.fflags == expected_flags,
                            "mixed FP flags union");
                    if (expected_flags == 23)
                        ++unions_seen;
                    compare_memory("mixed FP flags");
                    require(read_csr(0x008) == 0, "mixed FP restart");
                    // An exact FP command immediately after every mixture must return a new
                    // zero delta, even if the preceding owner accumulated NV|OF|UF|NX.
                    configure(sew << 3, 1);
                    const uint64_t two = fp_bits(2, sew), three = fp_bits(3, sew),
                                   six = fp_bits(6, sew);
                    host(true, 16 * rb, sew, two);
                    put(16 * rb, bytes, two);
                    host(true, 24 * rb, sew, three);
                    put(24 * rb, bytes, three);
                    put(8 * rb, bytes, six);
                    r = command(integer(0x24, 1, 8, 16, 24, true), 0, 0, false, 0, rm);
                    require(!r.trap && r.fp_dirty && !r.fflags, "FP flags leaked across owners");
                    compare_memory("FP delta reset");
                    cases += 2;
                }
    require(unions_seen != 0, "mixed exception union coverage missing");
    std::printf("PASS vector_fp_mixed cases=%llu full_unions=%u\n", (unsigned long long)cases,
                unions_seen);
}

#pragma once
static void test_vector_fp_divsqrt() {
    uint64_t cases = 0, negative = 0;
    const unsigned rb = TEST_VLEN / 8;
    for (unsigned sew = 2; (8u << sew) <= TEST_ELEN; ++sew)
        for (unsigned op = 0; op < 4; ++op)
            for (unsigned rm = 0; rm < 5; ++rm)
                for (unsigned rotation = 0; rotation < 2; ++rotation)
                    for (unsigned scenario = 0; scenario < 8; ++scenario) {
                        initialize();
                        const unsigned bytes = 1u << sew, vd = scenario == 7 ? 16 : 8;
                        const unsigned vl = scenario == 3   ? 2
                                            : scenario == 4 ? 0
                                                            : 8,
                                       start = scenario == 2   ? 6
                                               : scenario == 5 ? 8
                                                               : 0;
                        configure((sew << 3) | 2 | ((scenario % 4) << 6), vl);
                        const uint64_t inf = sew == 2 ? 0x7f800000ULL : 0x7ff0000000000000ULL;
                        const uint64_t sign = sew == 2 ? 0x80000000ULL : 0x8000000000000000ULL;
                        const uint64_t qnan = sew == 2 ? 0x7fc00000ULL : 0x7ff8000000000000ULL;
                        const uint64_t one = fp_bits(1, sew), two = fp_bits(2, sew),
                                       half = sew == 2 ? 0x3f000000ULL : 0x3fe0000000000000ULL;
                        const uint64_t third =
                            sew == 2 ? (rm == 1 || rm == 2 ? 0x3eaaaaaaULL : 0x3eaaaaabULL)
                                     : (rm == 3 ? 0x3fd5555555555556ULL : 0x3fd5555555555555ULL);
                        const uint64_t root_two =
                            sew == 2 ? (rm == 3 ? 0x3fb504f4ULL : 0x3fb504f3ULL)
                                     : (rm == 1 || rm == 2 ? 0x3ff6a09e667f3bccULL
                                                           : 0x3ff6a09e667f3bcdULL);
                        uint64_t a[] = {fp_bits(6, sew), one, 0, one, 1, inf - 1, sign, inf | 1};
                        uint64_t b[] = {two, 0, 0, fp_bits(3, sew), two, half, two, one};
                        uint64_t out[] = {fp_bits(3, sew),
                                          inf,
                                          qnan,
                                          third,
                                          rm == 3 || rm == 4 ? 1u : 0u,
                                          rm == 1 || rm == 2 ? inf - 1 : inf,
                                          sign,
                                          qnan};
                        unsigned flags[] = {0, 8, 16, 1, 3, 5, 0, 16};
                        if (op == 3) {
                            const uint64_t inputs[] = {fp_bits(4, sew),
                                                       sign | one,
                                                       two,
                                                       sign,
                                                       inf,
                                                       inf | 1,
                                                       sew == 2 ? 0x00800000ULL
                                                                : 0x0010000000000000ULL,
                                                       qnan};
                            const uint64_t outputs[] = {
                                two,
                                qnan,
                                root_two,
                                sign,
                                inf,
                                qnan,
                                sew == 2 ? 0x20000000ULL : 0x2000000000000000ULL,
                                qnan};
                            const unsigned exceptions[] = {0, 16, 1, 0, 0, 16, 0, 0};
                            for (unsigned i = 0; i < 8; ++i) {
                                a[i] = inputs[i];
                                b[i] = qnan;
                                out[i] = outputs[i];
                                flags[i] = exceptions[i];
                            }
                        }
                        // Scalar forms use a fixed 2.0 operand: 6/2 or 2/x, including x=0,
                        // infinities, NaNs and subnormals. Keep their expected results explicit.
                        if (op == 1) {
                            for (unsigned i = 0; i < 8; ++i)
                                b[i] = two;
                            out[0] = fp_bits(3, sew);
                            out[1] = half;
                            out[2] = 0;
                            out[3] = half;
                            out[5] = sew == 2 ? 0x7effffffULL : 0x7fdfffffffffffffULL;
                            flags[1] = flags[2] = flags[3] = flags[5] = 0;
                        }
                        if (op == 2) {
                            const uint64_t inputs[] = {one,  0,          inf,  two,
                                                       sign, sign | one, qnan, inf | 1};
                            const uint64_t outputs[] = {two,        inf,        0,    one,
                                                        sign | inf, sign | two, qnan, qnan};
                            const unsigned exceptions[] = {0, 8, 0, 0, 8, 0, 0, 16};
                            for (unsigned i = 0; i < 8; ++i) {
                                a[i] = inputs[i];
                                out[i] = outputs[i];
                                flags[i] = exceptions[i];
                            }
                        }
                        for (unsigned i = 0; i < 8; ++i) {
                            unsigned k = (i + rotation * 3) % 8;
                            host(true, 16 * rb + i * bytes, sew, a[k]);
                            put(16 * rb + i * bytes, bytes, a[k]);
                            host(true, 24 * rb + i * bytes, sew, b[k]);
                            put(24 * rb + i * bytes, bytes, b[k]);
                        }
                        const bool masked = scenario == 1 || scenario == 6;
                        const unsigned mask = scenario == 1 ? 0x33 : scenario == 6 ? 0 : 0xff;
                        host(true, 0, 0, mask);
                        put(0, 1, mask);
                        write_csr(0x008, start);
                        unsigned expected_flags = 0;
                        for (unsigned i = start; i < vl; ++i) {
                            if (masked && !((mask >> i) & 1))
                                continue;
                            const unsigned k = (i + rotation * 3) % 8;
                            put(vd * rb + i * bytes, bytes, out[k]);
                            expected_flags |= flags[k];
                        }
                        const unsigned fn = op == 3   ? 0x13
                                            : op == 2 ? 0x21
                                                      : 0x20,
                                       form = op == 1 || op == 2 ? 5 : 1;
                        const uint64_t scalar = two | (sew == 2 ? 0xffffffff00000000ULL : 0);
                        auto r = command(integer(fn, form, vd, 16, op == 3 ? 0 : 24, !masked), 0, 0,
                                         false, scalar, rm);
                        require(!r.trap && r.fp_dirty && r.dirty && r.fflags == expected_flags,
                                "FP divide/sqrt flags");
                        compare_memory("FP divide/sqrt op=" + std::to_string(op));
                        require(read_csr(0x008) == 0, "FP divide/sqrt restart");
                        ++cases;
                    }
    // Reserved unary selectors/forms, invalid FRM, disabled FS and cancelled
    // ownership must preserve both vector contents and restart state.
    for (unsigned mode = 0; mode < 8; ++mode) {
        initialize();
        configure(16, 1);
        write_csr(0x008, 1);
        const unsigned fn = mode == 2 ? 0x21 : 0x13, form = mode == 1 ? 5 : 1,
                       vs1 = mode == 0 ? 1 : 0;
        auto r = command(integer(fn, form, 8, 16, vs1, true), 0, 0, mode == 7, 0,
                         mode >= 3 && mode <= 5 ? mode + 2 : 0, mode != 6);
        if (mode != 7)
            require(r.trap && r.cause == 2 && !r.fflags && !r.fp_dirty && !r.dirty,
                    "FP divide/sqrt illegal");
        require(read_csr(0x008) == 1, "FP divide/sqrt illegal restart");
        compare_memory("FP divide/sqrt illegal");
        ++negative;
    }
    std::printf("PASS vector_fp_divsqrt cases=%llu negative=%llu\n", (unsigned long long)cases,
                (unsigned long long)negative);
}

#pragma once
static void test_vector_fp_misc() {
    const unsigned rb = TEST_VLEN / 8;
    uint64_t cases = 0, negative = 0;
    const unsigned functs[] = {4, 6, 8, 9, 10, 0x13, 0x18, 0x1c, 0x1b, 0x19, 0x1d, 0x1f};
    // Ten categorical operands make an oracle independent of RTL comparisons:
    // -inf,-2,-subnormal,-0,+0,+subnormal,+2,+inf,sNaN,qNaN.
    const int rank[] = {-4, -2, -1, 0, 0, 1, 2, 4, 0, 0};
    for (unsigned sew = 2; (8u << sew) <= TEST_ELEN; ++sew)
        for (unsigned op = 0; op < 12; ++op)
            for (unsigned form : {1u, 5u})
                for (unsigned lm : {0u, 2u})
                    for (unsigned scenario = 0; scenario < 9; ++scenario)
                        for (unsigned rotation = 0; rotation < 3; ++rotation) {
                            if ((op == 5 && form != 1) || (op >= 10 && form != 5))
                                continue;
                            initialize();
                            const unsigned bytes = 1u << sew;
                            const unsigned vl = configure((sew << 3) | lm | ((scenario % 4) << 6),
                                                          scenario == 4 ? 0 : TEST_VLEN);
                            const bool pred = op >= 6,
                                       masked = scenario == 1 || scenario == 6 || scenario == 8;
                            const unsigned vd = scenario == 7           ? 16
                                                : scenario == 8 && pred ? 0
                                                                        : 8,
                                           start = scenario == 2   ? vl / 2
                                                   : scenario == 5 ? vl
                                                                   : 0;
                            const uint64_t sign = sew == 2 ? 0x80000000ULL : 0x8000000000000000ULL;
                            const uint64_t inf = sew == 2 ? 0x7f800000ULL : 0x7ff0000000000000ULL;
                            const uint64_t qnan = sew == 2 ? 0x7fc00000ULL : 0x7ff8000000000000ULL;
                            const uint64_t two = fp_bits(2, sew);
                            const uint64_t values[] = {sign | inf, sign | two, sign | 1, sign, 0, 1,
                                                       two,        inf,        inf | 1,  qnan};
                            const unsigned classes[] = {1, 2, 4, 8, 16, 32, 64, 128, 256, 512};
                            for (unsigned i = 0; i < vl; ++i) {
                                unsigned a = (i + rotation * 3) % 10,
                                         b = (i * 3 + rotation + 1) % 10;
                                host(true, 16 * rb + i * bytes, sew, values[a]);
                                put(16 * rb + i * bytes, bytes, values[a]);
                                host(true, 24 * rb + i * bytes, sew, values[b]);
                                put(24 * rb + i * bytes, bytes, values[b]);
                            }
                            for (unsigned i = 0; i < (vl + 7) / 8; ++i) {
                                unsigned m = scenario == 6 ? 0 : 0xa5;
                                host(true, i, 0, m);
                                put(i, 1, m);
                            }
                            write_csr(0x008, start);
                            const auto before = memory;
                            unsigned expected_flags = 0;
                            const unsigned scalar_kind =
                                scenario == 3 ? 9 : (scenario + rotation * 3) % 10;
                            const uint64_t scalar =
                                scenario == 3 && sew == 2
                                    ? uint64_t(0x40000000)
                                    : values[scalar_kind] | (sew == 2 ? 0xffffffff00000000ULL : 0);
                            for (unsigned i = start; i < vl; ++i) {
                                if (masked && !((before[i / 8] >> (i % 8)) & 1))
                                    continue;
                                const unsigned a = (i + rotation * 3) % 10,
                                               b = form == 5 ? scalar_kind
                                                             : (i * 3 + rotation + 1) % 10;
                                const bool na = a >= 8, nb = b >= 8;
                                uint64_t out = 0;
                                if (op <= 1) {
                                    if (a == 8 || b == 8)
                                        expected_flags |= 16;
                                    if (na && nb)
                                        out = qnan;
                                    else if (na)
                                        out = values[b];
                                    else if (nb)
                                        out = values[a];
                                    else if ((a == 3 || a == 4) && (b == 3 || b == 4))
                                        out = op == 0 ? (a == 3 || b == 3 ? sign : 0)
                                                      : (a == 3 && b == 3 ? sign : 0);
                                    else
                                        out = values[op == 0 ? (rank[a] < rank[b] ? a : b)
                                                             : (rank[a] > rank[b] ? a : b)];
                                } else if (op <= 4) {
                                    const bool sa = a <= 3, sb = b <= 3;
                                    out = (values[a] & ~sign) | ((op == 2   ? sb
                                                                  : op == 3 ? !sb
                                                                            : sa != sb)
                                                                     ? sign
                                                                     : 0);
                                } else if (op == 5)
                                    out = classes[a];
                                else {
                                    if ((op <= 7 ? (a == 8 || b == 8) : (na || nb)))
                                        expected_flags |= 16;
                                    if (na || nb)
                                        out = op == 7;
                                    else
                                        switch (op) {
                                        case 6:
                                            out = rank[a] == rank[b];
                                            break;
                                        case 7:
                                            out = rank[a] != rank[b];
                                            break;
                                        case 8:
                                            out = rank[a] < rank[b];
                                            break;
                                        case 9:
                                            out = rank[a] <= rank[b];
                                            break;
                                        case 10:
                                            out = rank[a] > rank[b];
                                            break;
                                        default:
                                            out = rank[a] >= rank[b];
                                            break;
                                        }
                                }
                                if (pred) {
                                    const unsigned addr = vd * rb + i / 8;
                                    memory[addr] =
                                        (memory[addr] & ~(1u << (i % 8))) | (out << (i % 8));
                                } else
                                    put(vd * rb + i * bytes, bytes, out);
                            }
                            auto r = command(
                                integer(functs[op], form, vd, 16, op == 5 ? 16 : 24, !masked), 0, 0,
                                false, scalar, scenario % 5);
                            require(!r.trap && r.fp_dirty && r.dirty && r.fflags == expected_flags,
                                    "FP misc completion");
                            compare_memory("FP misc op=" + std::to_string(op));
                            require(read_csr(0x008) == 0, "FP misc restart");
                            ++cases;
                        }
    for (unsigned mode = 0; mode < 10; ++mode) {
        if (mode >= 5 && mode <= 7)
            continue; // Non-rounding FP misc ops ignore dynamic frm > 4.
        initialize();
        configure(18, 4);
        write_csr(0x008, 1);
        unsigned fn = mode == 0   ? 0x13
                      : mode == 1 ? 0x1d
                      : mode == 2 ? 0x1f
                                  : 0x18,
                 form = 1, vd = 8, vs2 = 16, vs1 = 24;
        if (mode == 0)
            vs1 = 17;
        if (mode == 3)
            vs2 = 17;
        if (mode == 4)
            vd = 17;
        auto r = command(integer(fn, form, vd, vs2, vs1, true), 0, 0, mode == 9, 0,
                         mode >= 5 && mode <= 7 ? mode : 0, mode != 8);
        if (mode != 9)
            require(r.trap && r.cause == 2 && !r.fflags && !r.fp_dirty && !r.dirty,
                    "FP misc illegal");
        require(read_csr(0x008) == 1, "FP misc illegal restart");
        compare_memory("FP misc illegal");
        ++negative;
    }
    std::printf("PASS vector_fp_misc cases=%llu negative=%llu\n", (unsigned long long)cases,
                (unsigned long long)negative);
}

#pragma once
static void test_vector_fp_wide() {
    uint64_t cases = 0, negative = 0;
    const unsigned rb = TEST_VLEN / 8;
    const unsigned funcs[] = {0x30, 0x32, 0x34, 0x36, 0x38, 0x3c, 0x3d, 0x3e, 0x3f};
    if (TEST_ELEN >= 64) {
        for (int lm = -1; lm <= 2; ++lm)
            for (auto fn : funcs)
                for (unsigned form : {1u, 5u})
                    for (unsigned scenario = 0; scenario < 6; ++scenario) {
                        initialize();
                        const bool wa = fn == 0x34 || fn == 0x36, fused = fn >= 0x3c;
                        const unsigned vl = configure(16 | (lm & 7) | ((scenario % 4) << 6),
                                                      scenario == 0   ? 0
                                                      : scenario == 1 ? 1
                                                      : scenario == 2 ? 7
                                                                      : TEST_VLEN);
                        const unsigned vd = 8, dg = lm < 0 ? 1u : 2u << lm,
                                       sg = lm < 0 ? 1u : 1u << lm;
                        const unsigned src = scenario == 3 && !fused && (wa || lm >= 0)
                                                 ? (wa ? vd : vd + dg - sg)
                                                 : 16;
                        const unsigned start = scenario == 4 ? vl / 2 : scenario == 5 ? vl : 0;
                        const bool masked = scenario == 4;
                        for (unsigned i = 0; i < vl; ++i) {
                            const auto z = fp_bits(2, 3);
                            host(true, vd * rb + i * 8, 3, z);
                            put(vd * rb + i * 8, 8, z);
                        }
                        for (unsigned i = 0; i < vl; ++i) {
                            const auto x = fp_bits(int(i % 5) + 1, wa ? 3 : 2),
                                       y = fp_bits(-int(i % 3) - 1, 2);
                            host(true, src * rb + i * (wa ? 8 : 4), wa ? 3 : 2, x);
                            put(src * rb + i * (wa ? 8 : 4), wa ? 8 : 4, x);
                            host(true, 24 * rb + i * 4, 2, y);
                            put(24 * rb + i * 4, 4, y);
                        }
                        const auto before = memory;
                        for (unsigned i = start; i < vl; ++i) {
                            if (masked && !((before[i / 8] >> (i % 8)) & 1))
                                continue;
                            int x = int(i % 5) + 1, y = form == 5 ? -3 : -int(i % 3) - 1, out = 0;
                            switch (fn) {
                            case 0x30:
                            case 0x34:
                                out = x + y;
                                break;
                            case 0x32:
                            case 0x36:
                                out = x - y;
                                break;
                            case 0x38:
                                out = x * y;
                                break;
                            case 0x3c:
                                out = x * y + 2;
                                break;
                            case 0x3d:
                                out = -x * y - 2;
                                break;
                            case 0x3e:
                                out = x * y - 2;
                                break;
                            default:
                                out = -x * y + 2;
                                break;
                            }
                            put(vd * rb + i * 8, 8, fp_bits(out, 3));
                        }
                        write_csr(0x008, start);
                        auto r = command(integer(fn, form, vd, src, 24, !masked), 0, 0, false,
                                         0xffffffffc0400000ULL);
                        require(!r.trap && r.fp_dirty && r.dirty && !r.fflags,
                                "widening FP completion");
                        compare_memory("FP wide fn=" + std::to_string(fn));
                        require(read_csr(0x008) == 0, "wide FP restart");
                        ++cases;
                    }
        // FP64 destination and old addend must survive FP32 source handling. Small
        // FP32 operands combined with an FP64 addend exercise genuine final rounding.
        for (unsigned kind = 0; kind < 4; ++kind)
            for (unsigned rm = 0; rm < 5; ++rm)
                for (unsigned scenario = 0; scenario < 4; ++scenario) {
                    initialize();
                    configure(16, scenario == 3 ? 0 : 1);
                    const uint64_t one = fp_bits(1, 3);
                    uint32_t a = 1, b = 0x3f800000;
                    uint64_t old = one, out = rm == 3 ? one + 1 : one;
                    unsigned flags = 1, fn = 0x3c;
                    if (kind == 1) {
                        a = 0x7f800001;
                        out = 0x7ff8000000000000ULL;
                        flags = 16;
                    }
                    if (kind == 2) {
                        a = 0x7f7fffff;
                        b = 0x7f7fffff;
                        fn = 0x38;
                        out = 0x4fefffffc0000020ULL;
                        flags = 0;
                    }
                    if (kind == 3) {
                        a = 0x3f800000;
                        b = 0;
                        fn = 0x30;
                        out = 0x7ff8000000000000ULL;
                        flags = 0;
                    }
                    host(true, 16 * rb, 2, a);
                    put(16 * rb, 4, a);
                    host(true, 24 * rb, 2, b);
                    put(24 * rb, 4, b);
                    host(true, 8 * rb, 3, old);
                    put(8 * rb, 8, old);
                    host(true, 0, 0, scenario == 1 ? 0 : 255);
                    put(0, 1, scenario == 1 ? 0 : 255);
                    write_csr(0x008, scenario == 2 ? 1 : 0);
                    if (scenario == 0)
                        put(8 * rb, 8, out);
                    auto r = command(integer(fn, kind == 3 ? 5 : 1, 8, 16, 24, scenario != 1), 0, 0,
                                     false, 0x3f800000, rm);
                    require(!r.trap && r.fflags == (scenario == 0 ? flags : 0), "wide FP flags");
                    compare_memory("wide FP flags");
                    ++cases;
                }
    }
    // All widening forms remain recognized-but-illegal in ELEN32. In ELEN64,
    // reject unsupported SEW, oversized EMUL, bad alignment and unsafe overlap.
    for (auto fn : funcs)
        for (unsigned mode = 0; mode < 9; ++mode) {
            initialize();
            configure(mode == 0 ? 24 : mode == 1 ? 8 : mode == 2 ? 19 : 17, 1);
            write_csr(0x008, 1);
            unsigned vd = mode == 3 ? 9 : 8, src = mode == 4 ? 17 : mode == 5 ? 8 : 16;
            // For .w forms, identical source/destination EEW allows same-start overlap;
            // use a source group beginning before the destination to force misalignment.
            if (mode == 5 && (fn == 0x34 || fn == 0x36))
                src = 6;
            auto r = command(integer(fn, 1, vd, src, 24, true), 0, 0, mode == 8, 0,
                             mode == 6 ? 5 : 0, mode != 7);
            if (mode != 8)
                require(r.trap && r.cause == 2 && !r.fflags && !r.fp_dirty && !r.dirty,
                        "wide FP illegal");
            require(read_csr(0x008) == 1, "wide FP illegal restart");
            compare_memory("wide FP illegal");
            ++negative;
        }
    std::printf("PASS vector_fp_wide cases=%llu negative=%llu\n", (unsigned long long)cases,
                (unsigned long long)negative);
}

#pragma once
