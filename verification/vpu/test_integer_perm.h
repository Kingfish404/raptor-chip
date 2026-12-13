#pragma once
static void test_vector_move() {
    const unsigned rb = TEST_VLEN / 8;
    uint64_t cases = 0, invalids = 0;
    for (unsigned n : {1u, 2u, 4u, 8u})
        for (unsigned sew = 0; (8u << sew) <= TEST_ELEN; ++sew)
            for (int lm = -3; lm <= 3; ++lm)
                for (unsigned scenario = 0; scenario < 8; ++scenario) {
                    if (lm < 0 && (8u << sew) > (TEST_ELEN >> -lm))
                        continue;
                    initialize();
                    const auto vl = configure((sew << 3) | (lm & 7) | ((scenario % 4) << 6),
                                              scenario % 2 ? 3 : 0);
                    const unsigned evl = (n * rb) >> sew;
                    const unsigned requested = scenario < 2    ? 0
                                               : scenario == 2 ? 1
                                               : scenario == 3 ? evl - 1
                                               : scenario == 4 ? evl
                                               : scenario == 5 ? evl + 1
                                               : scenario == 6 ? rb / (1u << sew) + 1
                                                               : TEST_VLEN - 1;
                    write_csr(0x008, requested);
                    const unsigned start = (requested & (TEST_VLEN - 1)) << sew;
                    write_csr(0x009, scenario % 2);
                    write_csr(0x00a, scenario % 4);
                    const unsigned src = scenario == 7 ? 32 - n : 16, dst = scenario == 6   ? src
                                                                            : scenario == 7 ? 0
                                                                                            : 8;
                    const auto before = memory;
                    for (unsigned b = start; b < n * rb; ++b)
                        memory.at(dst * rb + b) = before.at(src * rb + b);
                    const auto r = command(integer(0x27, 3, dst, src, n - 1, true));
                    require(!r.trap && !r.rd && r.dirty, "whole move rejected");
                    require(read_csr(0x008) == 0 && read_csr(0xc20) == vl, "whole move VL/vstart");
                    require(read_csr(0x009) == scenario % 2 && read_csr(0x00a) == scenario % 4,
                            "whole move fixed CSR");
                    compare_memory("whole move n=" + std::to_string(n) + " sew=" +
                                   std::to_string(sew) + " scenario=" + std::to_string(scenario));
                    ++cases;
                }
    // Whole-register moves depend on SEW: corrected RVV text requires VILL=0.
    for (unsigned n : {1u, 2u, 4u, 8u}) {
        initialize();
        configure(0x100, 0);
        const auto type = read_csr(0xc21);
        require(type == (uint64_t(1) << (TEST_XLEN - 1)), "move test failed to set vill");
        write_csr(0x008, 1);
        const auto r = command(integer(0x27, 3, 8, 16, n - 1, true));
        require(r.trap && r.cause == 2 && !r.dirty && read_csr(0xc21) == type &&
                    read_csr(0xc20) == 0 && read_csr(0x008) == 1,
                "whole move vill behavior");
        compare_memory("whole move vill");
        ++invalids;
    }
    for (unsigned count = 0; count < 32; ++count)
        for (unsigned mode = 0; mode < 4; ++mode) {
            const bool valid_count = count == 0 || count == 1 || count == 3 || count == 7;
            if (valid_count && (mode == 0 || (count == 0 && mode >= 2)))
                continue;
            initialize();
            configure(0, 0);
            write_csr(0x008, 3);
            const auto insn =
                integer(0x27, 3, mode == 2 ? 9 : 8, mode == 3 ? 17 : 16, count, mode != 1);
            const auto r = command(insn);
            require(r.trap && r.cause == 2 && r.tval == insn && !r.dirty,
                    "reserved whole move accepted");
            require(read_csr(0x008) == 3, "illegal whole move restart");
            compare_memory("illegal whole move");
            ++invalids;
        }
    initialize();
    configure(0, 0);
    write_csr(0x008, 2);
    command(integer(0x27, 3, 8, 16, 7, true), 0, 0, true);
    require(read_csr(0x008) == 2, "cancelled move state");
    compare_memory("cancelled move");
    std::printf("PASS vector_move cases=%llu illegal=%llu\n", (unsigned long long)cases,
                (unsigned long long)invalids);
}

#pragma once
static void test_vector_scalar_move() {
    const unsigned rb = TEST_VLEN / 8;
    uint64_t cases = 0, invalids = 0;
    for (unsigned sew = 0; (8u << sew) <= TEST_ELEN; ++sew)
        for (int lm = -3; lm <= 3; ++lm)
            for (unsigned direction = 0; direction < 2; ++direction)
                for (unsigned scenario = 0; scenario < 10; ++scenario) {
                    const unsigned bits = 8u << sew;
                    if (lm < 0 && bits > (TEST_ELEN >> -lm))
                        continue;
                    initialize();
                    const auto vl = configure((sew << 3) | (lm & 7) | ((scenario % 4) << 6),
                                              scenario % 3 == 0   ? 0
                                              : scenario % 3 == 1 ? 1
                                                                  : TEST_VLEN);
                    const unsigned requested = scenario < 3   ? 0
                                               : scenario < 6 ? 1
                                               : scenario < 8 ? unsigned(vl)
                                                              : TEST_VLEN - 1;
                    write_csr(0x008, requested);
                    const unsigned start = requested & (TEST_VLEN - 1);
                    write_csr(0x009, scenario % 2);
                    write_csr(0x00a, scenario % 4);
                    const unsigned reg = scenario == 0   ? 0
                                         : scenario == 1 ? 31
                                                         : 17,
                                   rd = scenario % 4 == 0 ? 0 : 5;
                    uint64_t v = scenario % 4 == 0   ? UINT64_MAX
                                 : scenario % 4 == 1 ? uint64_t(1) << (bits - 1)
                                 : scenario % 4 == 2 ? uint64_t(1) << (TEST_XLEN - 1)
                                                     : random64();
                    host(true, reg * rb, sew, v);
                    put(reg * rb, 1u << sew, v);
                    const auto source = get(reg * rb, 1u << sew);
                    uint64_t scalar = scenario == 0 ? 0 : scenario % 2 ? UINT64_MAX : random64();
                    if (TEST_XLEN == 32)
                        scalar = uint64_t(int64_t(int32_t(scalar)));
                    // RVV 1.0: vmv.s.x writes element 0 only when vstart == 0 and vl > 0.
                    if (direction && start == 0 && vl > 0)
                        put(reg * rb, 1u << sew, scalar);
                    uint64_t expected = source;
                    if (bits < 64 && (source & (uint64_t(1) << (bits - 1))))
                        expected |= UINT64_MAX << bits;
                    if (TEST_XLEN == 32)
                        expected &= UINT32_MAX;
                    const auto insn = direction
                                          ? integer(0x10, 6, reg, 0, scenario == 0 ? 0 : 1, true)
                                          : integer(0x10, 2, rd, reg, 0, true);
                    const auto r = command(insn, direction ? scalar : 0);
                    require(!r.trap && r.dirty, "scalar move rejected");
                    require(r.rd == (direction ? 0 : rd), "scalar move result register");
                    if (!direction)
                        require(r.value == (rd ? expected : 0), "scalar move sign/width result");
                    require(read_csr(0x008) == 0 && read_csr(0xc20) == vl,
                            "scalar move restart/VL");
                    require(read_csr(0x009) == scenario % 2 && read_csr(0x00a) == scenario % 4,
                            "scalar move fixed CSRs");
                    compare_memory("scalar move direction=" + std::to_string(direction) + " sew=" +
                                   std::to_string(bits) + " scenario=" + std::to_string(scenario));
                    ++cases;
                }
    for (unsigned direction = 0; direction < 2; ++direction)
        for (unsigned mode = 0; mode < 5; ++mode) {
            initialize();
            configure(mode == 0 ? 0x100 : 0, 0);
            write_csr(0x008, 2);
            const auto insn =
                integer(0x10, direction ? 6 : 2, 8, direction ? (mode == 2 ? 1 : 0) : 17,
                        direction ? 1 : (mode == 2 ? 1 : 0), mode != 1);
            if (mode == 3)
                dut.vector_enabled = 0;
            const auto r = command(insn, 0, 0, mode == 4);
            if (mode != 4)
                require(r.trap && r.cause == 2 && r.tval == insn && !r.dirty,
                        "illegal scalar move accepted");
            dut.vector_enabled = 1;
            require(read_csr(0x008) == 2, "illegal/cancelled scalar move restart");
            compare_memory("illegal/cancelled scalar move");
            ++invalids;
        }
    // An XLEN-wide scalar is sign-extended before e64 vector arithmetic.
    if (TEST_ELEN == 64) {
        for (uint64_t scalar : {uint64_t(0), uint64_t(0x7fffffff),
                                uint64_t(0x80000000), uint64_t(0xffffffff)}) {
            initialize();
            require(configure(0x18, 2) == 2, "e64 scalar arithmetic VL");
            const uint64_t source[] = {0x12345678abcdef01ULL, 0xfedcba9876543210ULL};
            const uint64_t extended = TEST_XLEN == 32
                                          ? uint64_t(int64_t(int32_t(scalar))) : scalar;
            for (unsigned i = 0; i < 2; ++i) {
                host(true, 16 * rb + i * 8, 3, source[i]);
                put(16 * rb + i * 8, 8, source[i]);
                put(8 * rb + i * 8, 8, source[i] + extended);
            }
            const auto r = command(integer(0, 4, 8, 16, 1, true), scalar);
            require(!r.trap && r.dirty, "e64 scalar arithmetic rejected");
            compare_memory("e64 scalar sign extension");
            ++cases;
        }
    }
    std::printf("PASS vector_scalar_move cases=%llu negative=%llu\n", (unsigned long long)cases,
                (unsigned long long)invalids);
}

#pragma once
static void test_vector_index() {
    uint64_t cases = 0, wrapped = 0;
    for (unsigned sew = 0; (8u << sew) <= TEST_ELEN; ++sew)
        for (int lm = -3; lm <= 3; ++lm)
            for (unsigned scenario = 0; scenario < 10; ++scenario) {
                if (lm < 0 && (8u << sew) > (TEST_ELEN >> -lm))
                    continue;
                initialize();
                const unsigned vl = configure((sew << 3) | (lm & 7) | ((scenario % 4) << 6),
                                              scenario == 0   ? 0
                                              : scenario == 1 ? 1
                                                              : TEST_VLEN);
                const unsigned start = scenario == 3   ? 1
                                       : scenario == 4 ? vl
                                       : scenario == 5 ? TEST_VLEN - 1
                                                       : 0;
                write_csr(0x008, start);
                write_csr(0x009, scenario % 2);
                write_csr(0x00a, scenario % 4);
                const bool masked = scenario >= 6;
                const unsigned vd = scenario == 2 ? 0 : 8;
                for (unsigned b = 0; b < TEST_VLEN / 8; ++b) {
                    const unsigned m = scenario == 6 ? 0 : scenario == 7 ? 0xff : 0x55;
                    host(true, b, 0, m);
                    put(b, 1, m);
                }
                for (unsigned i = start & (TEST_VLEN - 1); i < vl; ++i) {
                    if (masked && !((memory.at(i / 8) >> (i % 8)) & 1))
                        continue;
                    put(vd * (TEST_VLEN / 8) + (i << sew), 1u << sew, i);
                    if (sew == 0 && i > 255)
                        ++wrapped;
                }
                const auto r = command(integer(0x14, 2, vd, 0, 17, !masked));
                require(!r.trap && !r.rd && r.dirty, "vid rejected");
                require(read_csr(0x008) == 0 && read_csr(0xc20) == vl &&
                            read_csr(0x009) == scenario % 2 && read_csr(0x00a) == scenario % 4,
                        "vid CSRs");
                compare_memory("vid sew=" + std::to_string(sew) + " lm=" + std::to_string(lm) +
                               " scenario=" + std::to_string(scenario));
                ++cases;
            }
    for (unsigned mode = 0; mode < 5; ++mode) {
        initialize();
        configure(mode == 0 ? 0x100 : mode == 1 ? 1 : 0, 4);
        write_csr(0x008, 2);
        const auto insn = integer(0x14, 2,
                                  mode == 1   ? 9
                                  : mode == 2 ? 0
                                              : 8,
                                  mode == 3 ? 1 : 0, 17, mode != 2);
        const auto r = command(insn, 0, 0, mode == 4);
        if (mode != 4)
            require(r.trap && r.cause == 2 && r.tval == insn && !r.dirty, "illegal vid accepted");
        require(read_csr(0x008) == 2, "illegal/cancelled vid restart");
        compare_memory("negative vid");
    }
    if (TEST_VLEN >= 512)
        require(wrapped != 0, "missing e8 index truncation coverage");
    std::printf("PASS vector_index cases=%llu negative=5 wrapped=%llu\n", (unsigned long long)cases,
                (unsigned long long)wrapped);
}

#pragma once
static void test_vector_scan() {
    const unsigned rb = TEST_VLEN / 8;
    uint64_t cases = 0, negative = 0;
    for (unsigned sew = 0; (8u << sew) <= TEST_ELEN; ++sew)
        for (int lm = -3; lm <= 3; ++lm)
            for (unsigned first = 0; first < 2; ++first)
                for (unsigned scenario = 0; scenario < 12; ++scenario) {
                    if (lm < 0 && (8u << sew) > (TEST_ELEN >> -lm))
                        continue;
                    initialize();
                    const unsigned vl = configure((sew << 3) | (lm & 7) | ((scenario % 4) << 6),
                                                  scenario < 2    ? 0
                                                  : scenario == 2 ? 1
                                                  : scenario == 3 ? 7
                                                  : scenario == 4 ? 9
                                                                  : TEST_VLEN);
                    const bool masked = scenario >= 6;
                    const unsigned src = scenario == 7   ? 0
                                         : scenario == 8 ? 31
                                                         : 17,
                                   rd = scenario == 0 ? 0 : 5;
                    for (unsigned b = 0; b < rb; ++b) {
                        const uint8_t m = scenario == 6 ? 0 : scenario == 9 ? 0xff : 0x55;
                        host(true, b, 0, m);
                        put(b, 1, m);
                        const uint8_t v = scenario == 5 || scenario == 6 ? 0xff
                                          : scenario == 8                ? 0
                                          : scenario == 9
                                              ? (b == (vl - 1) / 8 ? 1u << ((vl - 1) % 8) : 0)
                                              : random64();
                        host(true, src * rb + b, 0, v);
                        put(src * rb + b, 1, v);
                    }
                    write_csr(0x009, scenario % 2);
                    write_csr(0x00a, scenario % 4);
                    uint64_t value = first ? (TEST_XLEN == 64 ? UINT64_MAX : UINT32_MAX) : 0;
                    for (unsigned i = 0; i < vl; ++i)
                        if (((memory[src * rb + i / 8] >> (i % 8)) & 1) &&
                            (!masked || ((memory[i / 8] >> (i % 8)) & 1))) {
                            if (first) {
                                value = i;
                                break;
                            }
                            ++value;
                        }
                    const auto r = command(integer(0x10, 2, rd, src, 16 + first, !masked));
                    require(!r.trap && r.dirty && r.rd == rd && r.value == (rd ? value : 0),
                            "mask scalar scan result");
                    require(read_csr(0x008) == 0 && read_csr(0xc20) == vl &&
                                read_csr(0x009) == scenario % 2 && read_csr(0x00a) == scenario % 4,
                            "scan CSR state");
                    compare_memory("scan first=" + std::to_string(first) +
                                   " sew=" + std::to_string(sew) + " lm=" + std::to_string(lm) +
                                   " scenario=" + std::to_string(scenario));
                    ++cases;
                }
    // Every possible first bit, including byte boundaries and the final VL bit.
    initialize();
    configure(3, TEST_VLEN);
    for (unsigned b = 0; b < rb; ++b) {
        host(true, 17 * rb + b, 0, 0);
        put(17 * rb + b, 1, 0);
    }
    for (unsigned i = 0; i < TEST_VLEN; ++i) {
        if (i) {
            host(true, 17 * rb + (i - 1) / 8, 0, 0);
            put(17 * rb + (i - 1) / 8, 1, 0);
        }
        host(true, 17 * rb + i / 8, 0, 1u << (i % 8));
        put(17 * rb + i / 8, 1, 1u << (i % 8));
        auto r = command(integer(0x10, 2, 5, 17, 17, true));
        require(!r.trap && r.value == i, "first bit location");
        r = command(integer(0x10, 2, 5, 17, 16, true));
        require(!r.trap && r.value == 1, "one-hot popcount");
        compare_memory("scan one-hot");
        cases += 2;
    }
    for (unsigned first = 0; first < 2; ++first)
        for (unsigned mode = 0; mode < 6; ++mode) {
            initialize();
            configure(mode == 2 ? 0x100 : 0, mode == 0 ? 0 : 4);
            write_csr(0x008, mode < 2 || mode == 5 ? 1 : 0);
            const auto insn = integer(0x10, 2, 5, 17, mode == 3 ? 18 : 16 + first, true);
            if (mode == 4)
                dut.vector_enabled = 0;
            const auto r = command(insn, 0, 0, mode == 5);
            if (mode != 5)
                require(r.trap && r.cause == 2 && r.tval == insn && !r.dirty && !r.rd,
                        "illegal scan accepted");
            dut.vector_enabled = 1;
            require(read_csr(0x008) == (mode < 2 || mode == 5 ? 1u : 0u), "negative scan restart");
            compare_memory("negative scan");
            ++negative;
        }
    std::printf("PASS vector_scan cases=%llu negative=%llu\n", (unsigned long long)cases,
                (unsigned long long)negative);
}

#pragma once
static void test_vector_prefix() {
    const unsigned rb = TEST_VLEN / 8;
    uint64_t cases = 0, negative = 0;
    auto execute = [&](unsigned op, unsigned vd, unsigned src, bool masked, unsigned vl) {
        const auto before = memory;
        unsigned first = vl;
        for (unsigned i = 0; i < vl; ++i)
            if (((before[src * rb + i / 8] >> (i % 8)) & 1) &&
                (!masked || ((before[i / 8] >> (i % 8)) & 1))) {
                first = i;
                break;
            }
        for (unsigned i = 0; i < vl; ++i) {
            if (masked && !((before[i / 8] >> (i % 8)) & 1))
                continue;
            const bool bit = op == 1 ? i < first : op == 2 ? i == first : i <= first;
            auto &b = memory[vd * rb + i / 8];
            b = (b & ~(1u << (i % 8))) | (unsigned(bit) << (i % 8));
        }
        const auto r = command(integer(0x14, 2, vd, src, op, !masked));
        require(!r.trap && !r.rd && r.dirty, "prefix rejected");
        require(read_csr(0x008) == 0 && read_csr(0xc20) == vl, "prefix restart/VL");
        compare_memory("prefix op=" + std::to_string(op));
        ++cases;
    };
    for (unsigned sew = 0; (8u << sew) <= TEST_ELEN; ++sew)
        for (int lm = -3; lm <= 3; ++lm)
            for (unsigned op = 1; op <= 3; ++op)
                for (unsigned scenario = 0; scenario < 10; ++scenario) {
                    if (lm < 0 && (8u << sew) > (TEST_ELEN >> -lm))
                        continue;
                    initialize();
                    const unsigned vl = configure((sew << 3) | (lm & 7) | ((scenario % 4) << 6),
                                                  scenario == 0   ? 0
                                                  : scenario == 1 ? 1
                                                  : scenario == 2 ? 9
                                                                  : TEST_VLEN);
                    const bool masked = scenario >= 5;
                    const unsigned src = scenario == 7 ? 0 : 17, vd = scenario == 3 ? 0 : 31;
                    for (unsigned b = 0; b < rb; ++b) {
                        const uint8_t mask = scenario == 5 ? 0 : scenario == 6 ? 0xff : 0x55;
                        host(true, b, 0, mask);
                        put(b, 1, mask);
                        const uint8_t value = scenario == 4   ? 0
                                              : scenario == 8 ? 0xff
                                              : scenario == 9
                                                  ? (b == (vl - 1) / 8 ? 1u << ((vl - 1) % 8) : 0)
                                                  : random64();
                        host(true, src * rb + b, 0, value);
                        put(src * rb + b, 1, value);
                    }
                    write_csr(0x009, scenario % 2);
                    write_csr(0x00a, scenario % 4);
                    execute(op, vd, src, masked, vl);
                    require(read_csr(0x009) == scenario % 2 && read_csr(0x00a) == scenario % 4,
                            "prefix fixed CSRs");
                }
    // Walk the first set bit across every byte, including no set bit at all.
    initialize();
    configure(3, TEST_VLEN);
    for (unsigned b = 0; b < rb; ++b) {
        host(true, 17 * rb + b, 0, 0);
        put(17 * rb + b, 1, 0);
    }
    for (unsigned i = 0; i <= TEST_VLEN; ++i) {
        if (i) {
            host(true, 17 * rb + (i - 1) / 8, 0, 0);
            put(17 * rb + (i - 1) / 8, 1, 0);
        }
        if (i < TEST_VLEN) {
            host(true, 17 * rb + i / 8, 0, 1u << (i % 8));
            put(17 * rb + i / 8, 1, 1u << (i % 8));
        }
        for (unsigned op = 1; op <= 3; ++op)
            execute(op, 31, 17, false, TEST_VLEN);
    }
    for (unsigned op = 1; op <= 3; ++op)
        for (unsigned mode = 0; mode < 7; ++mode) {
            initialize();
            configure(mode == 2 ? 0x100 : 0, mode == 0 ? 0 : 4);
            write_csr(0x008, mode < 2 || mode == 6 ? 1 : 0);
            const auto insn = integer(0x14, 2,
                                      mode == 3   ? 17
                                      : mode == 4 ? 0
                                                  : 31,
                                      17, op, mode != 4);
            if (mode == 5)
                dut.vector_enabled = 0;
            const auto r = command(insn, 0, 0, mode == 6);
            if (mode != 6)
                require(r.trap && r.cause == 2 && r.tval == insn && !r.dirty,
                        "illegal prefix accepted");
            dut.vector_enabled = 1;
            require(read_csr(0x008) == (mode < 2 || mode == 6 ? 1u : 0u),
                    "negative prefix restart");
            compare_memory("negative prefix");
            ++negative;
        }
    std::printf("PASS vector_prefix cases=%llu negative=%llu\n", (unsigned long long)cases,
                (unsigned long long)negative);
}

#pragma once
static void test_vector_iota() {
    const unsigned rb = TEST_VLEN / 8;
    uint64_t cases = 0, negative = 0, wrapped = 0;
    for (unsigned sew = 0; (8u << sew) <= TEST_ELEN; ++sew)
        for (int lm = -3; lm <= 3; ++lm)
            for (unsigned scenario = 0; scenario < 12; ++scenario) {
                if (lm < 0 && (8u << sew) > (TEST_ELEN >> -lm))
                    continue;
                initialize();
                const unsigned vl = configure((sew << 3) | (lm & 7) | ((scenario % 4) << 6),
                                              scenario == 0   ? 0
                                              : scenario == 1 ? 1
                                              : scenario == 2 ? 9
                                                              : TEST_VLEN);
                const bool masked = scenario >= 6;
                const unsigned src = scenario == 7   ? 0
                                     : scenario == 8 ? 31
                                                     : 17,
                               vd = scenario == 3 ? 0 : 8;
                for (unsigned b = 0; b < rb; ++b) {
                    const uint8_t mask = scenario == 6 ? 0 : scenario == 9 ? 0xff : 0x55;
                    host(true, b, 0, mask);
                    put(b, 1, mask);
                    const uint8_t value = scenario == 4                    ? 0
                                          : scenario == 5 || scenario == 9 ? 0xff
                                                                           : random64();
                    host(true, src * rb + b, 0, value);
                    put(src * rb + b, 1, value);
                }
                write_csr(0x009, scenario % 2);
                write_csr(0x00a, scenario % 4);
                const auto before = memory;
                // Each expected output independently counts the enabled earlier bits.
                for (unsigned i = 0; i < vl; ++i) {
                    if (masked && !((before[i / 8] >> (i % 8)) & 1))
                        continue;
                    unsigned count = 0;
                    for (unsigned j = 0; j < i; ++j)
                        count += ((before[src * rb + j / 8] >> (j % 8)) & 1) &&
                                 (!masked || ((before[j / 8] >> (j % 8)) & 1));
                    put(vd * rb + (i << sew), 1u << sew, count);
                    if (sew == 0 && count > 255)
                        ++wrapped;
                }
                const auto r = command(integer(0x14, 2, vd, src, 16, !masked));
                require(!r.trap && !r.rd && r.dirty, "iota rejected");
                require(read_csr(0x008) == 0 && read_csr(0xc20) == vl &&
                            read_csr(0x009) == scenario % 2 && read_csr(0x00a) == scenario % 4,
                        "iota CSRs");
                compare_memory("iota sew=" + std::to_string(sew) + " lm=" + std::to_string(lm) +
                               " scenario=" + std::to_string(scenario));
                ++cases;
            }
    for (unsigned mode = 0; mode < 9; ++mode) {
        initialize();
        configure(mode == 2 ? 0x100 : mode == 4 ? 3 : mode == 6 ? 1 : 0, mode == 0 ? 0 : 4);
        write_csr(0x008, mode < 2 || mode == 8 ? 1 : 0);
        const unsigned vd = mode == 3   ? 17
                            : mode == 5 ? 0
                            : mode == 6 ? 9
                                        : 8,
                       src = mode == 4 ? 11 : 17;
        const auto insn = integer(0x14, 2, vd, src, 16, mode != 5);
        if (mode == 7)
            dut.vector_enabled = 0;
        const auto r = command(insn, 0, 0, mode == 8);
        if (mode != 8)
            require(r.trap && r.cause == 2 && r.tval == insn && !r.dirty, "illegal iota accepted");
        dut.vector_enabled = 1;
        require(read_csr(0x008) == (mode < 2 || mode == 8 ? 1u : 0u), "negative iota restart");
        compare_memory("negative iota");
        ++negative;
    }
    if (TEST_VLEN >= 512)
        require(wrapped != 0, "missing iota e8 wrap coverage");
    std::printf("PASS vector_iota cases=%llu negative=%llu wrapped=%llu\n",
                (unsigned long long)cases, (unsigned long long)negative,
                (unsigned long long)wrapped);
}

#pragma once
static void test_vector_compress() {
    const unsigned rb = TEST_VLEN / 8;
    uint64_t cases = 0, negative = 0;
    for (unsigned sew = 0; (8u << sew) <= TEST_ELEN; ++sew)
        for (int lm = -3; lm <= 3; ++lm)
            for (unsigned scenario = 0; scenario < 10; ++scenario) {
                if (lm < 0 && (8u << sew) > (TEST_ELEN >> -lm))
                    continue;
                initialize();
                const unsigned vl = configure((sew << 3) | (lm & 7) | ((scenario % 4) << 6),
                                              scenario == 0   ? 0
                                              : scenario == 1 ? 1
                                              : scenario == 2 ? 9
                                                              : TEST_VLEN);
                const unsigned vd = scenario == 3 ? 0 : 8, src = 16,
                               mask = scenario == 5 ? 0 : 31;
                for (unsigned b = 0; b < rb; ++b) {
                    const uint8_t m = scenario == 6   ? 0
                                      : scenario == 7 ? 0xff
                                      : scenario == 8 ? 0x55
                                                      : random64();
                    host(true, mask * rb + b, 0, m);
                    put(mask * rb + b, 1, m);
                }
                const auto before = memory;
                unsigned target = 0;
                for (unsigned i = 0; i < vl; ++i)
                    if ((before[mask * rb + i / 8] >> (i % 8)) & 1) {
                        for (unsigned b = 0; b < (1u << sew); ++b)
                            memory[vd * rb + (target << sew) + b] =
                                before[src * rb + (i << sew) + b];
                        ++target;
                    }
                write_csr(0x009, scenario % 2);
                write_csr(0x00a, scenario % 4);
                const auto r = command(integer(0x17, 2, vd, src, mask, true));
                require(!r.trap && !r.rd && r.dirty, "compress rejected");
                require(read_csr(0x008) == 0 && read_csr(0xc20) == vl &&
                            read_csr(0x009) == scenario % 2 && read_csr(0x00a) == scenario % 4,
                        "compress CSRs");
                compare_memory("compress sew=" + std::to_string(sew) + " lm=" + std::to_string(lm) +
                               " scenario=" + std::to_string(scenario));
                ++cases;
            }
    for (unsigned mode = 0; mode < 10; ++mode) {
        initialize();
        configure(mode == 2                ? 0x100
                  : mode == 4              ? 3
                  : mode == 6 || mode == 7 ? 1
                                           : 0,
                  mode == 0 ? 0 : 4);
        write_csr(0x008, mode < 2 || mode == 9 ? 1 : 0);
        const auto insn = integer(0x17, 2,
                                  mode == 3   ? 16
                                  : mode == 6 ? 9
                                              : 8,
                                  mode == 7 ? 17 : 16, mode == 4 ? 11 : 31, mode != 5);
        if (mode == 8)
            dut.vector_enabled = 0;
        const auto r = command(insn, 0, 0, mode == 9);
        if (mode != 9)
            require(r.trap && r.cause == 2 && r.tval == insn && !r.dirty,
                    "illegal compress accepted");
        dut.vector_enabled = 1;
        require(read_csr(0x008) == (mode < 2 || mode == 9 ? 1u : 0u), "negative compress restart");
        compare_memory("negative compress");
        ++negative;
    }
    std::printf("PASS vector_compress cases=%llu negative=%llu\n", (unsigned long long)cases,
                (unsigned long long)negative);
}

#pragma once
static void test_vector_slide() {
    const unsigned rb = TEST_VLEN / 8;
    uint64_t cases = 0, negative = 0;
    for (unsigned sew = 0; (8u << sew) <= TEST_ELEN; ++sew)
        for (int lm = -3; lm <= 3; ++lm) {
            if (lm < 0 && (8u << sew) > (TEST_ELEN >> -lm))
                continue;
            const unsigned cap =
                lm >= 0 ? (TEST_VLEN / (8u << sew)) << lm : (TEST_VLEN / (8u << sew)) >> -lm;
            for (unsigned kind = 0; kind < 6; ++kind)
                for (unsigned scenario = 0; scenario < 16; ++scenario) {
                    const bool up = !(kind & 1), single = kind >= 4, imm = kind < 2,
                               masked = scenario >= 6 && scenario < 12;
                    initialize();
                    const unsigned vl = configure((sew << 3) | (lm & 7) | ((scenario % 4) << 6),
                                                  scenario == 0   ? 0
                                                  : scenario == 1 ? 1
                                                  : scenario == 2 ? cap / 2
                                                                  : cap);
                    const unsigned start = scenario == 3   ? 1
                                           : scenario == 5 ? vl
                                           : scenario == 9 ? vl / 2
                                                           : 0;
                    write_csr(0x008, start);
                    write_csr(0x009, scenario % 2);
                    write_csr(0x00a, scenario % 4);
                    const unsigned src = 16, vd = (scenario == 4 || scenario == 15) && !up ? src
                                                  : scenario == 2                          ? 0
                                                                                           : 8;
                    for (unsigned b = 0; b < rb; ++b) {
                        const uint8_t m = scenario == 6 ? 0 : scenario == 7 ? 0xff : 0x55;
                        host(true, b, 0, m);
                        put(b, 1, m);
                    }
                    const uint64_t xmax = TEST_XLEN == 32 ? UINT32_MAX : UINT64_MAX;
                    const uint64_t values[] = {0,
                                               1,
                                               cap - 1,
                                               cap,
                                               1,
                                               31,
                                               32,
                                               255,
                                               256,
                                               xmax,
                                               xmax - 1,
                                               uint64_t(1) << (TEST_XLEN - 1),
                                               uint64_t(1) << (TEST_XLEN - 1),
                                               xmax,
                                               cap + 1,
                                               0};
                    const uint64_t scalar = values[scenario], offset = single ? 1
                                                                       : imm  ? scalar & 31
                                                                              : scalar;
                    const auto before = memory;
                    for (unsigned i = start & (TEST_VLEN - 1); i < vl; ++i) {
                        if (masked && !((before[i / 8] >> (i % 8)) & 1))
                            continue;
                        const bool insert = single && (up ? i == 0 : i + 1 == vl);
                        const __int128 from = __int128(i) + (up ? -1 : 1) * __int128(offset);
                        if (!insert && from < 0)
                            continue;
                        const uint64_t inserted =
                            TEST_XLEN == 32 ? uint64_t(int64_t(int32_t(scalar))) : scalar;
                        for (unsigned b = 0; b < (1u << sew); ++b)
                            memory[vd * rb + (i << sew) + b] =
                                insert       ? uint8_t(inserted >> (b * 8))
                                : from < cap ? before[src * rb + (unsigned(from) << sew) + b]
                                             : 0;
                    }
                    const auto r = command(integer(up ? 0x0e : 0x0f,
                                                   imm      ? 3
                                                   : single ? 6
                                                            : 4,
                                                   vd, src, imm ? scalar & 31 : 3, !masked),
                                           scalar);
                    require(!r.trap && !r.rd && r.dirty, "slide rejected");
                    require(read_csr(0x008) == 0 && read_csr(0xc20) == vl &&
                                read_csr(0x009) == scenario % 2 && read_csr(0x00a) == scenario % 4,
                            "slide CSRs");
                    compare_memory("slide kind=" + std::to_string(kind) +
                                   " sew=" + std::to_string(sew) + " lm=" + std::to_string(lm) +
                                   " scenario=" + std::to_string(scenario));
                    ++cases;
                }
        }
    for (unsigned mode = 0; mode < 10; ++mode) {
        initialize();
        configure(mode == 4 ? 0x100 : mode == 2 || mode == 3 ? 1 : 0, mode == 1 ? 0 : 4);
        write_csr(0x008, 1);
        const unsigned vd = mode < 2 ? 16 : mode == 2 ? 9 : mode == 5 ? 0 : 8;
        const auto insn = integer(mode == 7 ? 0x0f : 0x0e,
                                  mode == 6   ? 0
                                  : mode == 7 ? 2
                                  : mode == 1 ? 6
                                              : 4,
                                  vd, mode == 3 ? 17 : 16, 3, mode != 5);
        if (mode == 8)
            dut.vector_enabled = 0;
        const auto r = command(insn, 1, 0, mode == 9);
        if (mode != 9)
            require(r.trap && r.cause == 2 && r.tval == insn && !r.dirty, "illegal slide accepted");
        dut.vector_enabled = 1;
        require(read_csr(0x008) == 1, "negative slide restart");
        compare_memory("negative slide");
        ++negative;
    }
    std::printf("PASS vector_slide cases=%llu negative=%llu\n", (unsigned long long)cases,
                (unsigned long long)negative);
}

#pragma once
static void test_vector_gather() {
    const unsigned rb = TEST_VLEN / 8;
    uint64_t cases = 0, negative = 0;
    for (unsigned sew = 0; (8u << sew) <= TEST_ELEN; ++sew)
        for (int lm = -3; lm <= 3; ++lm) {
            if (lm < 0 && (8u << sew) > (TEST_ELEN >> -lm))
                continue;
            const unsigned cap =
                lm >= 0 ? (TEST_VLEN / (8u << sew)) << lm : (TEST_VLEN / (8u << sew)) >> -lm;
            for (unsigned kind = 0; kind < 4; ++kind) {
                const bool vector = kind < 2, ei16 = kind == 1, imm = kind == 3;
                const int em = lm + (ei16 ? 1 - int(sew) : 0);
                if (vector && (em < -3 || em > 3))
                    continue;
                const unsigned isize = ei16 ? 1 : sew;
                for (unsigned scenario = 0; scenario < 16; ++scenario) {
                    initialize();
                    const unsigned vl = configure((sew << 3) | (lm & 7) | ((scenario % 4) << 6),
                                                  scenario == 0   ? 0
                                                  : scenario == 1 ? 1
                                                  : scenario == 2 ? cap / 2
                                                                  : cap);
                    const unsigned start = scenario == 3   ? 1
                                           : scenario == 5 ? vl
                                           : scenario == 9 ? vl / 2
                                                           : 0;
                    const bool masked = scenario >= 6 && scenario < 12;
                    const unsigned vd = scenario == 2 ? 0 : 8, src = 16,
                                   idx = scenario == 4 && (!ei16 || sew == 1) ? src
                                         : scenario == 12                     ? 0
                                                                              : 24;
                    const uint64_t xmax = TEST_XLEN == 32 ? UINT32_MAX : UINT64_MAX;
                    const uint64_t values[] = {0,   1,    cap - 1,  cap,
                                               1,   31,   32,       255,
                                               256, xmax, xmax - 1, uint64_t(1) << (TEST_XLEN - 1),
                                               0,   xmax, cap + 1,  0};
                    const uint64_t scalar = values[scenario];
                    if (vector)
                        for (unsigned i = 0; i < cap; ++i) {
                            const uint64_t value = scenario == 13   ? random64()
                                                   : scenario == 14 ? cap - 1 - i
                                                                    : values[(scenario + i) % 16];
                            host(true, idx * rb + (i << isize), isize, value);
                            put(idx * rb + (i << isize), 1u << isize, value);
                        }
                    // A v0 index operand is tested unmasked; preserve its data there.
                    if (idx != 0 || !vector)
                        for (unsigned b = 0; b < rb; ++b) {
                            const uint8_t m = scenario == 6 ? 0 : scenario == 7 ? 0xff : 0x55;
                            host(true, b, 0, m);
                            put(b, 1, m);
                        }
                    write_csr(0x008, start);
                    write_csr(0x009, scenario % 2);
                    write_csr(0x00a, scenario % 4);
                    const auto before = memory;
                    for (unsigned i = start & (TEST_VLEN - 1); i < vl; ++i) {
                        if (masked && !((before[i / 8] >> (i % 8)) & 1))
                            continue;
                        uint64_t from = imm ? scalar & 31 : scalar;
                        if (vector) {
                            from = 0;
                            for (unsigned b = 0; b < (1u << isize); ++b)
                                from |= uint64_t(before[idx * rb + (i << isize) + b]) << (b * 8);
                        }
                        for (unsigned b = 0; b < (1u << sew); ++b)
                            memory[vd * rb + (i << sew) + b] =
                                from < cap ? before[src * rb + (unsigned(from) << sew) + b] : 0;
                    }
                    const auto r = command(integer(ei16 ? 0x0e : 0x0c,
                                                   vector ? 0
                                                   : imm  ? 3
                                                          : 4,
                                                   vd, src,
                                                   vector ? idx
                                                   : imm  ? scalar & 31
                                                          : 3,
                                                   !masked),
                                           scalar);
                    require(!r.trap && !r.rd && r.dirty, "gather rejected");
                    require(read_csr(0x008) == 0 && read_csr(0xc20) == vl &&
                                read_csr(0x009) == scenario % 2 && read_csr(0x00a) == scenario % 4,
                            "gather CSRs");
                    compare_memory("gather kind=" + std::to_string(kind) +
                                   " sew=" + std::to_string(sew) + " lm=" + std::to_string(lm) +
                                   " scenario=" + std::to_string(scenario));
                    ++cases;
                }
            }
        }
    for (unsigned mode = 0; mode < 15; ++mode) {
        initialize();
        configure(mode == 0                             ? 0x100
                  : mode == 3 || mode == 4 || mode == 5 ? 1
                  : mode == 6                           ? 3
                                                        : 0,
                  mode == 2 ? 0 : 4);
        write_csr(0x008, 1);
        const unsigned vd = mode == 1 || mode == 2    ? 16
                            : mode == 3 || mode == 14 ? 9
                            : mode == 8               ? 0
                                                      : 8;
        const unsigned src = mode == 4 ? 17 : 16, idx = mode == 5 || mode == 13   ? 25
                                                        : mode == 7 || mode == 14 ? 8
                                                                                  : 24;
        const auto insn = integer(mode == 6 || mode == 7 || mode >= 13 ? 0x0e : 0x0c,
                                  mode == 9    ? 2
                                  : mode == 10 ? 6
                                               : 0,
                                  vd, src, idx, mode != 8);
        if (mode == 11)
            dut.vector_enabled = 0;
        const auto r = command(insn, 0, 0, mode == 12);
        if (mode != 12)
            require(r.trap && r.cause == 2 && r.tval == insn && !r.dirty,
                    "illegal gather accepted");
        dut.vector_enabled = 1;
        require(read_csr(0x008) == 1, "negative gather restart");
        compare_memory("negative gather");
        ++negative;
    }
    std::printf("PASS vector_gather cases=%llu negative=%llu\n", (unsigned long long)cases,
                (unsigned long long)negative);
}
