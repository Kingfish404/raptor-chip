#pragma once

// Keep the authorization delays and endpoint identical to test_vector_fp_stream.
static void test_fp_latency() {
    const unsigned rb = TEST_VLEN / 8;
    for (unsigned sew : {2u, 3u}) {
        if ((8u << sew) > TEST_ELEN) continue;
        for (unsigned lm : {0u, 2u}) {
            const unsigned vl = configure((sew << 3) | lm, TEST_VLEN);
            for (unsigned i = 0; i < vl; ++i) {
                for (unsigned reg : {8u, 16u, 24u})
                    host(true, reg * rb + (i << sew), sew, fp_bits(1, sew));
            }
            for (unsigned op : {0u, 0x24u, 0x2cu, 1u, 3u, 5u, 7u}) {
                const auto r = command(integer(op, 1, 8, 16, 24, true));
                const int expected = op == 0 || op == 0x2c ? 2 : op == 1 || op == 3 ? vl + 1 : 1;
                require(!r.trap && r.fp_dirty && !r.fflags, "FP latency status");
                require(host(false, 8 * rb, sew, 0) == fp_bits(expected, sew), "FP latency result");
                std::printf("e%u m%u fn=%02x vl=%u command_cycles=%llu\n", 8u << sew,
                            1u << lm, op, vl, (unsigned long long)r.latency);
            }
        }
    }
}
