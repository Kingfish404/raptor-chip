// Mixed FP32/FP64 requests share eight credits, including bubbles for illegal rounding modes.
#include "Vrapt_vpu_fma_multi.h"
#include "verilated.h"
#include <array>
#include <cstdint>
#include <cstdio>
#include <cstdlib>

static Vrapt_vpu_fma_multi dut;
static unsigned sent, received;

static void check(bool ok, const char* what) {
    if (!ok) {
        std::fprintf(stderr, "FAIL %s sent=%u received=%u\n", what, sent, received);
        std::exit(1);
    }
}

static void tick() {
    dut.clock = 1;
    dut.eval();
    dut.clock = 0;
    dut.eval();
}

static void reset() {
    dut.reset = 1;
    dut.req_valid = 0;
    dut.rsp_ready = 0;
    tick();
    dut.reset = 0;
    sent = received = 0;
}

static uint64_t one(unsigned id) {
    return id & 1 ? 0x3ff0000000000000ULL : 0x3f800000;
}

// Multiplication by one preserves every distinct significand. Also inject signaling NaNs
// and illegal requests among ordinary numbers to check flag and precision alignment.
static bool bad_rm(unsigned id) { return id % 9 == 5; }
static bool snan(unsigned id) { return id % 11 == 3; }
static void cycle(bool request, bool consume, bool expect_ready, bool expect_valid) {
    dut.req_valid = request;
    dut.rsp_ready = consume;
    dut.req_double = sent & 1;
    dut.a = snan(sent) ? (dut.req_double ? 0x7ff0000000000001ULL : 0x7f800001)
                       : one(sent) + sent;
    dut.b = one(sent);
    dut.c = 0;
    dut.rm = bad_rm(sent) ? 7 : sent % 5;
    dut.eval();
    check(dut.req_ready == expect_ready, "credit");
    check(dut.rsp_valid == expect_valid, "pipeline latency or lost result");
    if (dut.rsp_valid) {
        const uint64_t nan = received & 1 ? 0x7ff8000000000000ULL : 0x7fc00000;
        const uint64_t value = bad_rm(received) ? 0
                               : snan(received) ? nan : one(received) + received;
        check(dut.result == value && dut.illegal == bad_rm(received), "result order");
        check(dut.flags == (snan(received) && !bad_rm(received) ? 16 : 0), "exception flags");
        if (consume) ++received;
    }
    if (request && dut.req_ready) ++sent;
    tick();
}

int main(int argc, char** argv) {
    Verilated::commandArgs(argc, argv);
    reset();
    for (unsigned i = 0; i < 8; ++i) cycle(true, false, true, false);
    for (unsigned i = 0; i < 20; ++i) cycle(true, false, false, true);
    // Full FIFO, then empty-FIFO forwarding, with no bubbles through either transition.
    for (unsigned i = 0; i < 72; ++i) cycle(true, true, true, true);
    for (unsigned i = 0; i < 8; ++i) cycle(false, true, true, true);
    cycle(false, true, true, false);
    check(sent == 80 && received == sent, "drain");

    reset();
    std::array<unsigned, 8> due{};
    uint32_t random = 0x617264;
    bool held = false;
    for (unsigned t = 0; t < 512 || held || received < sent; ++t) {
        random ^= random << 13;
        random ^= random >> 17;
        random ^= random << 5;
        const bool consume = t >= 512 || (random & 4);
        const bool request = held || (t < 512 && (random & 3));
        const bool valid = received < sent && t >= due[received % 8];
        const bool ready = sent - received < 8 || (valid && consume);
        if (request && ready) due[sent % 8] = t + 8;
        held = request && !ready;
        cycle(request, consume, ready, valid);
    }
    check(sent == received, "randomized drain");

    for (unsigned age = 0; age <= 16; ++age) {
        reset();
        for (unsigned i = 0; i < age; ++i) cycle(true, false, i < 8, i >= 8);
        reset();
        for (unsigned i = 0; i < 10; ++i) cycle(false, true, true, false);
    }
    dut.final();
    std::puts("PASS fma_stream credits=8 consecutive_retires=80 "
              "random_cycles=512 reset_boundaries=17");
}
