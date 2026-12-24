#include "Vrapt_vpu.h"
#include "verilated.h"
#include <algorithm>
#include <array>
#include <cstdint>
#include <cstring>
#include <cstdio>
#include <cstdlib>
#include <stdexcept>
#include <string>
#ifdef VPU_SPIKE
#include "spike_reference.h"
static std::unique_ptr<SpikeReference> spike;
#endif
#ifndef TEST_OPT_READS
#define TEST_OPT_READS 1
#endif

#ifndef TEST_XLEN
#define TEST_XLEN 64
#define TEST_VLEN 128
#define TEST_ELEN 64
#endif

static Vrapt_vpu dut;
static uint64_t cycles, commands, arithmetic, random_state = 0x243f6a8885a308d3ULL;
static uint64_t execution_cycles;
static uint64_t workload_hash = 14695981039346656037ULL, spike_steps;
static void hash_word(uint64_t value) {
    for (unsigned i = 0; i < 8; ++i) {
        workload_hash = (workload_hash ^ uint8_t(value >> (8*i))) * 1099511628211ULL;
    }
}
static std::array<uint8_t, 32*TEST_VLEN/8> memory{};
static void require(bool ok, const std::string& what) {
    if (!ok) throw std::runtime_error(what + " cycle=" + std::to_string(cycles));
}
static uint64_t random64() {
    random_state ^= random_state << 13;
    random_state ^= random_state >> 7;
    random_state ^= random_state << 17;
    return random_state;
}
static uint64_t xmask() { return TEST_XLEN == 64 ? UINT64_MAX : UINT32_MAX; }
static void eval() { dut.eval(); }
#include "memory_model.h"
static void tick() {
    dut.clock = 0; eval();
    memory_before_tick(); eval();
    if (dut.mem_rsp_valid) {
        require(dut.mem_rsp_ready, "memory response not consumed");
        require(bool(dut.mem_response_dropped) == !bus_finish, "stale response accepted / current response dropped");
    }
    dut.clock = 1; eval();
    memory_after_tick();
    dut.clock = 0; eval();
    ++cycles;
    require(!Verilated::gotFinish(), "unexpected simulation finish");
}
static uint64_t host(bool write, unsigned addr, unsigned size, uint64_t value, unsigned stall = 0) {
    if (write) { hash_word(0x484f5354); hash_word(addr); hash_word(size); hash_word(value); }
    dut.host_valid = 1; dut.host_write = write; dut.host_addr = addr;
    dut.host_size = size; dut.host_wdata = value; dut.host_rsp_ready = 0;
    eval();
    unsigned timeout = 0;
    while (!dut.host_ready) { tick(); require(++timeout < 20, "host request stuck"); }
    tick(); dut.host_valid = 0; eval();
    while (!dut.host_rsp_valid) { tick(); require(++timeout < 40, "host response stuck"); }
    const auto result = uint64_t(dut.host_rdata);
    for (unsigned i = 0; i < stall; ++i) {
        tick();
        require(dut.host_rsp_valid && uint64_t(dut.host_rdata) == result, "host stalled response changed");
    }
    dut.host_rsp_ready = 1; tick(); dut.host_rsp_ready = 0; eval();
#ifdef VPU_SPIKE
    if (write) spike->host_write(addr, size, value);
#endif
    return result;
}
static uint64_t get(unsigned addr, unsigned bytes) {
    uint64_t value = 0;
    for (unsigned b = 0; b < bytes; ++b) value |= uint64_t(memory.at(addr+b)) << (8*b);
    return value;
}
static void put(unsigned addr, unsigned bytes, uint64_t value) {
    for (unsigned b = 0; b < bytes; ++b) memory.at(addr+b) = value >> (8*b);
}
static void initialize() {
    for (unsigned addr = 0; addr < memory.size(); addr += 8) {
        const auto value = random64();
        host(true, addr, 3, value, (addr/8)%3);
        put(addr, 8, value);
    }
}
static void compare_memory(const std::string& context) {
    for (unsigned addr = 0; addr < memory.size(); addr += 8) {
        auto actual = host(false, addr, 3, 0);
        const auto expected = get(addr, 8);
#ifdef VPU_SPIKE
        require(actual == spike->host_read(addr), context + " Spike VRF mismatch at byte=" + std::to_string(addr));
#endif
        if (actual != expected) {
            char text[200];
            std::snprintf(text, sizeof text, "%s VRF byte=%u got=%016llx expected=%016llx", context.c_str(), addr,
                          (unsigned long long)actual, (unsigned long long)expected);
            require(false, text);
        }
    }
}
struct Result { uint64_t value, cause, tval, latency; unsigned rd; bool trap, dirty; unsigned fflags; bool fp_dirty; bool fp_write; uint64_t fp_value; };
static Result command(uint32_t insn, uint64_t rs1 = 0, uint64_t rs2 = 0, bool cancel = false, uint64_t frs1 = 0, unsigned frm = 0, bool fp_enabled = true) {
    hash_word(frs1); hash_word(frm); hash_word(fp_enabled);
    hash_word(insn); hash_word(rs1 & xmask()); hash_word(rs2 & xmask()); hash_word(cancel); hash_word(dut.vector_enabled);
    bus_log.clear(); bus_authorized = false;
    const unsigned tag = (++commands) & 1023;
    const uint64_t start = cycles;
#if TEST_CORE_ADAPTER
    const uint64_t metadata = 0xfeed000000000000ULL ^ commands;
    dut.cmd_metadata = metadata; dut.head_safe = 0;
#endif
    dut.cmd_valid = 1; dut.cmd_insn = insn; dut.cmd_rs1 = rs1; dut.cmd_rs2 = rs2; dut.cmd_tag = tag;
    dut.cmd_frs1 = frs1; dut.cmd_frm = frm; dut.cmd_fp_enabled = fp_enabled;
    dut.rsp_ready = 0; eval();
    require(dut.cmd_ready, "command not ready at idle");
    tick(); dut.cmd_valid = 0;
#if TEST_CORE_ADAPTER
    dut.cmd_metadata = ~metadata;
#endif
    // Change raw inputs after acceptance; the owner must have captured them.
    dut.cmd_insn = ~insn; dut.cmd_rs1 = ~rs1; dut.cmd_rs2 = ~rs2;
    dut.cmd_frs1 = ~frs1; dut.cmd_frm = frm^7; dut.cmd_fp_enabled = !fp_enabled;
    for (unsigned i = 0; i < 3; ++i) {
        tick(); require(dut.busy && !dut.rsp_valid && !dut.host_ready, "command executed before grant");
    }
    dut.authorize_valid = 1; dut.authorize_tag = tag ^ 1;
    eval(); require(!dut.authorize_ready, "wrong generation/slot authorized"); tick();
    dut.authorize_tag = tag;
#if TEST_CORE_ADAPTER
    eval(); require(!dut.authorize_ready && !dut.authorized, "unsafe ROB head authorized");
    tick(); dut.head_safe = 1;
#endif
    if (cancel) {
        dut.kill_valid = 1; dut.kill_tag = tag; eval();
        require(dut.cancelled && !dut.authorize_ready, "kill did not win over grant");
        tick(); dut.kill_valid = 0; dut.authorize_valid = 0; eval();
        require(!dut.busy && !dut.rsp_valid, "cancelled command remained live");
        return {};
    }
    eval(); require(dut.authorize_ready, "matching authorization rejected");
    tick(); bus_authorized = true; dut.authorize_valid = 0;
    dut.kill_valid = fixed_bus_delay < 0; dut.kill_tag = tag; eval();
    require(fixed_bus_delay >= 0 || dut.kill_blocked, "irrevocable command was cancellable");
    tick(); dut.kill_valid = 0; eval();
    const uint64_t issued = cycles;
    while (!dut.rsp_valid) {
        tick(); require(cycles-start < 256*TEST_VLEN+1000, "execution timeout insn=" + std::to_string(insn));
    }
    // The owner samples the registered engine result on the last edge.
    execution_cycles = cycles - issued - 1;
    const Result result{uint64_t(dut.rsp_result), uint64_t(dut.rsp_cause), uint64_t(dut.rsp_tval),
                        cycles-start, unsigned(dut.rsp_rd), bool(dut.rsp_trap), bool(dut.rsp_dirty), unsigned(dut.rsp_fflags), bool(dut.rsp_fp_dirty), bool(dut.rsp_fp_write), uint64_t(dut.rsp_fp_result)};
    require(result.fp_write == (!result.trap && (insn & 0xfe0ff07fu) == 0x42001057u), "FPR write identity");
    require(result.fp_write || result.fp_value == 0, "unused FPR result must be zero");
#ifdef VPU_SPIKE
    const auto ref = spike->step(insn, rs1, rs2, dut.vector_enabled, frs1, frm, fp_enabled);
    require(spike->fflags() == result.fflags, "Spike FP flags mismatch insn="+std::to_string(insn)+" reference="+std::to_string(spike->fflags())+" dut="+std::to_string(result.fflags));
    ++spike_steps;
    require(ref.trap == result.trap, "Spike trap mismatch insn=" + std::to_string(insn)
            + " ref_cause=" + std::to_string(ref.cause) + " ref_tval=" + std::to_string(ref.tval)
            + " dut_trap=" + std::to_string(result.trap));
    if (result.trap) require(ref.cause == result.cause && ref.tval == result.tval,
                             "Spike exception metadata mismatch insn=" + std::to_string(insn));
    else if (result.fp_write) require(ref.fp_value == result.fp_value, "Spike FPR result mismatch");
    else if (result.rd) require(ref.value == result.value,
                                "Spike scalar result mismatch insn=" + std::to_string(insn));
#endif
    require(dut.rsp_tag == tag, "completion identity changed");
#if TEST_CORE_ADAPTER
    require(dut.rsp_metadata == metadata && dut.authorized && !dut.response_dropped,
            "core adapter completion metadata/ownership");
#endif
    for (unsigned i = 0; i < 4; ++i) {
        tick();
#if TEST_CORE_ADAPTER
        require(dut.rsp_metadata == metadata && dut.authorized, "held core adapter metadata");
#endif
        require(dut.rsp_valid && dut.rsp_tag == tag && uint64_t(dut.rsp_result) == result.value
                && bool(dut.rsp_trap) == result.trap && uint64_t(dut.rsp_tval) == result.tval
                && uint64_t(dut.rsp_cause) == result.cause && dut.rsp_rd == result.rd
                && dut.rsp_fflags == result.fflags && bool(dut.rsp_fp_dirty) == result.fp_dirty
                && bool(dut.rsp_fp_write) == result.fp_write && uint64_t(dut.rsp_fp_result) == result.fp_value
                && bool(dut.rsp_dirty) == result.dirty, "completion changed under backpressure");
    }
    dut.rsp_ready = 1; tick(); dut.rsp_ready = 0; eval();
    require(!dut.busy && !bus_pending, "owner released before drain / remained busy");
    bus_authorized = false;
    return result;
}
static uint32_t csr(unsigned addr, unsigned mode, unsigned src = 1, unsigned rd = 1) {
    return (addr << 20) | (src << 15) | (mode << 12) | (rd << 7) | 0x73;
}
static uint64_t read_csr(unsigned addr) {
    auto result = command(csr(addr, 2, 0));
    require(!result.trap && !result.dirty && result.rd == 1, "CSR read failed");
    return result.value;
}
static void write_csr(unsigned addr, uint64_t value) {
    auto result = command(csr(addr, 1), value);
    require(!result.trap && result.dirty, "CSR write failed");
}
static uint64_t configure(unsigned type, uint64_t avl) {
    auto result = command(0x803170d7, avl, type); // vsetvl x1,x2,x3
    require(!result.trap && result.rd == 1 && result.dirty, "vsetvl failed");
    return result.value;
}
static uint32_t integer(unsigned op, unsigned form, unsigned vd, unsigned vs2, unsigned src, bool vm) {
    return (op << 26) | (unsigned(vm) << 25) | (vs2 << 20) | (src << 15) | (form << 12) | (vd << 7) | 0x57;
}
static void test_nemu_diff_vectors(const char* path, bool fp_mode = false) {
    auto* vectors = std::fopen(path, "r");
    require(vectors != nullptr, "cannot open NEMU DiffTest vectors");
    unsigned insn, type, avl, start, seed, rounding;
    unsigned long long scalar;
    unsigned cases = 0;
    while (true) {
        const int parsed = std::fscanf(vectors, "%x %x %x %x %llx %x %x",
                                       &insn, &type, &avl, &start, &scalar, &seed,
                                       &rounding);
        if (parsed == EOF) break;
        require(parsed == 7, "malformed NEMU DiffTest vectors");
        for (unsigned addr = 0; addr < 32 * TEST_VLEN / 8; addr += 8) {
            uint64_t value = 0;
            for (unsigned byte = 0; byte < 8; ++byte) {
                const unsigned index = addr + byte;
                auto seeded = uint8_t(index * 29 + (index / 16) * 37 + seed * 13);
                if (seed == 255 && (index == 8 * 16 || index == 16 * 16)) seeded = 0x80;
                if (seed == 254 && (index == 8 * 16 || index == 8 * 16 + 1)) seeded = 0xff;
                if (seed == 253 && index == 8 * 16) seeded = 0;
                if (seed == 253 && index == 8 * 16 + 1) seeded = 0x80;
                if (seed == 252) {
                    if (index >= 8 * 16 && index < 8 * 16 + 4)
                        seeded = uint8_t(uint32_t(0x7f800001) >> (8 * (index - 8 * 16)));
                    if (index >= 16 * 16 && index < 16 * 16 + 4)
                        seeded = uint8_t(uint32_t(0x3f800000) >> (8 * (index - 16 * 16)));
                    if (index >= 24 * 16 && index < 24 * 16 + 8)
                        seeded = uint8_t(uint64_t(0x3ff0000000000000) >> (8 * (index - 24 * 16)));
                }
                if (seed == 251) {
                    if (index >= 8 * 16 && index < 8 * 16 + 8)
                        seeded = uint8_t(uint64_t(0x3ff0000010000000) >> (8 * (index - 8 * 16)));
                    if (index >= 16 * 16 && index < 16 * 16 + 4)
                        seeded = uint8_t(uint32_t(0x3f800000) >> (8 * (index - 16 * 16)));
                    if (index >= 24 * 16 && index < 24 * 16 + 8)
                        seeded = uint8_t(uint64_t(0x3ff0000000000000) >> (8 * (index - 24 * 16)));
                }
                if (seed >= 247 && seed <= 250 && index >= 8 * 16 && index < 9 * 16) {
                    const uint64_t low = seed == 247 ? 0x8000000100000001ULL
                        : seed == 248 ? 0x7ff0000000000000ULL
                        : seed == 249 ? 0ULL : 0x8000000000000000ULL;
                    const uint64_t high = seed == 247 ? 0x807fffff007fffffULL
                        : seed == 248 ? 0xfff0000000000000ULL
                        : seed == 249 ? 0x8000000000000000ULL : 0xff8000007f800000ULL;
                    const unsigned offset = index - 8 * 16;
                    seeded = uint8_t((offset < 8 ? low : high) >> (8 * (offset % 8)));
                }
                value |= uint64_t(seeded) << (8 * byte);
            }
            host(true, addr, 3, value);
        }
        configure(type, avl);
        write_csr(0x008, start);
        write_csr(0x009, seed == 79);
        write_csr(0x00a, rounding);
        const auto response = fp_mode ? command(insn, 0, 0, false, scalar, rounding)
                                      : command(insn, scalar);
        const auto vl = read_csr(0xc20);
        const auto vtype = read_csr(0xc21);
        const auto vstart = read_csr(0x008);
        const auto vxsat = read_csr(0x009);
        const auto vxrm = read_csr(0x00a);
        const auto vcsr = read_csr(0x00f);
        std::printf("%s %u %llx %llx %u %llx %llx %llx %llx %llx %llx %llx ",
                    fp_mode ? "VPU_NEMU_FP_RESULT" : "VPU_NEMU_RESULT",
                    unsigned(response.trap), (unsigned long long)response.cause,
                    (unsigned long long)response.tval, response.rd,
                    (unsigned long long)response.value, (unsigned long long)vl,
                    (unsigned long long)vtype, (unsigned long long)vstart,
                    (unsigned long long)vxsat, (unsigned long long)vxrm,
                    (unsigned long long)vcsr);
        if (fp_mode)
            std::printf("%u %llx %x ", unsigned(response.fp_write),
                        (unsigned long long)response.fp_value, response.fflags);
        for (unsigned addr = 0; addr < 32 * TEST_VLEN / 8; addr += 8) {
            const auto value = host(false, addr, 3, 0);
            for (unsigned byte = 0; byte < 8; ++byte)
                std::printf("%02x", unsigned(uint8_t(value >> (8 * byte))));
        }
        std::printf("\n");
        ++cases;
    }
    std::fclose(vectors);
    require(cases != 0, "empty NEMU DiffTest vectors");
}
static __int128 signed_element(uint64_t value, unsigned bits) {
    const __int128 wide = value;
    return (value >> (bits-1)) ? wide - (__int128(1) << bits) : wide;
}
static uint64_t reference(unsigned op, unsigned bits, uint64_t a, uint64_t b, bool mask_bit) {
    const uint64_t mask = bits == 64 ? UINT64_MAX : (uint64_t(1) << bits)-1;
    a &= mask; b &= mask;
    const __int128 sa = signed_element(a, bits), sb = signed_element(b, bits);
    uint64_t result;
    switch (op) {
        case 0: result = a+b; break;
        case 2: result = a-b; break;
        case 3: result = b-a; break;
        case 4: result = std::min(a,b); break;
        case 5: result = sa < sb ? a : b; break;
        case 6: result = std::max(a,b); break;
        case 7: result = sa > sb ? a : b; break;
        case 9: result = a & b; break;
        case 10: result = a | b; break;
        case 11: result = a ^ b; break;
        case 23: result = mask_bit ? b : a; break;
        case 37: result = a << (b % bits); break;
        case 40: result = a >> (b % bits); break;
        case 41: result = uint64_t(sa >> (b % bits)); break;
        default: throw std::runtime_error("unknown reference op");
    }
    return result & mask;
}

static void test_predicate_cache() {
    const unsigned reg_bytes = TEST_VLEN / 8;
    uint64_t latency = 0, cases = 0, elements = 0;
    for (unsigned op : {0u, 23u}) {
        for (unsigned pattern = 0; pattern < 4; ++pattern) {
            for (unsigned boundary = 0; boundary < 7; ++boundary) {
                initialize();
                const unsigned vl = configure(2, TEST_VLEN); // e8,m4
                const unsigned starts[] = {0, 1, 7, 8, 15, vl / 2, vl};
                const unsigned start = std::min(starts[boundary], vl);
                write_csr(8, start);
                for (unsigned byte = 0; byte < (vl + 7) / 8; ++byte) {
                    const uint8_t masks[] = {0x00, 0xff, 0xa5, 0x5a};
                    const uint8_t value = masks[(pattern + byte) % 4];
                    host(true, byte, 0, value);
                    put(byte, 1, value);
                }
                const auto before = memory;
                for (unsigned i = start; i < vl; ++i) {
                    const bool active = (before[i / 8] >> (i % 8)) & 1;
                    if (op == 0 && !active) continue;
                    const unsigned a = before[16 * reg_bytes + i];
                    const unsigned b = before[24 * reg_bytes + i];
                    put(8 * reg_bytes + i, 1, reference(op, 8, a, b, active));
                    ++elements;
                }
                const auto result = command(integer(op, 0, 8, 16, 24, false));
                require(!result.trap && result.dirty, "predicate cache instruction rejected");
                require(read_csr(8) == 0, "predicate cache restart not cleared");
                compare_memory("predicate cache");
                latency += result.latency;
                ++cases;
            }
        }
    }
    std::printf("PASS predicate_cache cases=%llu elements=%llu latency=%llu "
                "commands=%llu spike_steps=%llu workload_hash=%016llx\n", (unsigned long long)cases,
                (unsigned long long)elements, (unsigned long long)latency,
                (unsigned long long)commands, (unsigned long long)spike_steps,
                (unsigned long long)workload_hash);
}

static void test_packed_logic() {
    const unsigned reg_bytes = TEST_VLEN / 8;
    const unsigned maximum = std::min(reg_bytes, 16u);
    uint64_t cases = 0, measured_latency = 0, measured_cases = 0;
    const auto check_case = [&](unsigned op, unsigned masked, unsigned vd, unsigned vs1,
                                unsigned lm, unsigned vl, unsigned start) {
        require(configure(lm, vl) == vl, "packed logic VL");
        write_csr(8, start);
        const unsigned actual_start = start & (TEST_VLEN - 1);
        const auto before = memory;
        for (unsigned i = actual_start; i < vl; ++i) {
            if (masked && !((before[i / 8] >> (i % 8)) & 1)) continue;
            const unsigned a = before[16 * reg_bytes + i];
            const unsigned b = before[vs1 * reg_bytes + i];
            put(vd * reg_bytes + i, 1, reference(op, 8, a, b, true));
        }
        const auto result = command(integer(op, 0, vd, 16, vs1, !masked));
        require(!result.trap && result.dirty, "packed logic instruction");
        require(read_csr(8) == 0, "packed logic vstart");
        compare_memory("packed logic");
        if (!masked && lm == 0 && start == 0 && vl == maximum) {
            measured_latency += result.latency;
            ++measured_cases;
        }
        ++cases;
    };
    for (unsigned op : {9u, 10u, 11u}) {
        for (unsigned masked = 0; masked < 2; ++masked) {
            for (unsigned reuse = 0; reuse < 2; ++reuse) {
                for (unsigned vd : {0u, 8u, 16u, 24u}) {
                    if (masked && vd == 0) continue;
                    initialize();
                    const unsigned vs1 = reuse ? 16 : 24;
                    for (unsigned vl = 0; vl <= maximum; ++vl) {
                        for (unsigned start = 0; start <= vl + 1; ++start) {
                            check_case(op, masked, vd, vs1, 0, vl, start);
                        }
                    }
                    for (unsigned lm = 1; lm <= 3; ++lm) {
                        const unsigned limit = reg_bytes << lm;
                        const unsigned lengths[] = {0, 1, 7, 8, 9, 15, 16, 17, 23, 24,
                                                    31, 32, 63, 64, limit - 1, limit};
                        for (unsigned vl : lengths) {
                            if (vl > limit) continue;
                            const unsigned starts[] = {0, 1, 7, 8, 9, 15, 16, 17,
                                                       vl / 2, vl ? vl - 1 : 0, vl, vl + 1};
                            for (unsigned start : starts)
                                check_case(op, masked, vd, vs1, lm, vl, start);
                        }
                    }
                    for (unsigned shift = 1; shift <= 3; ++shift) {
                        if ((8u << shift) > TEST_ELEN) continue;
                        const unsigned lm = 8 - shift;
                        const unsigned limit = reg_bytes >> shift;
                        const unsigned lengths[] = {0, 1, 7, 8, 9, limit - 1, limit};
                        for (unsigned vl : lengths) {
                            if (vl > limit) continue;
                            const unsigned starts[] = {0, 1, 7, 8, vl ? vl - 1 : 0, vl, vl + 1};
                            for (unsigned start : starts)
                                check_case(op, masked, vd, vs1, lm, vl, start);
                        }
                    }
                }
            }
        }
    }
    std::printf("PASS packed_logic cases=%llu measured_cases=%llu latency=%llu "
                "commands=%llu spike_steps=%llu workload_hash=%016llx\n",
                (unsigned long long)cases, (unsigned long long)measured_cases,
                (unsigned long long)measured_latency, (unsigned long long)commands,
                (unsigned long long)spike_steps, (unsigned long long)workload_hash);
}

#include "test_memory.h"
#include "test_integer.h"

#include "test_float.h"

#include "test_platform.h"

// A full row write can seed the predicate cache. A following partial write to
// v0 must invalidate that snapshot before a masked command consumes it.
static void test_row_predicate_writeback() {
    if (TEST_VLEN != 128) return;
    const auto saved_delay = fixed_bus_delay;
    fixed_bus_delay = 1;  // Keep the predicate warm across command handshakes.
    configure(0, 16);
    host(true, 16*16+11, 0, 0x55);
    require(!command(integer(0x0c, 4, 0, 16, 1, true), 11).trap, "gather into v0");

    const auto masked_add = integer(0, 3, 24, 8, 1, false);
    auto check_mask = [&](uint64_t upper) {
        for (unsigned off : {0u, 8u}) {
            host(true, 8*16+off, 3, 0);
            host(true, 24*16+off, 3, 0);
        }
        require(!command(masked_add).trap, "masked add after v0 write");
        require(host(false, 24*16, 3, 0) == UINT64_C(0x0001000100010001), "low predicate");
        require(host(false, 24*16+8, 3, 0) == upper, "high predicate");
    };
    check_mask(UINT64_C(0x0001000100010001));

    configure(0, 2);
    host(true, 16*16, 1, 0xffff);
    host(true, 16*16+2, 1, 0xaa);
    write_csr(0x009, 0);
    write_csr(0x008, 1);
    require(!command(integer(0x2e, 3, 0, 16, 0, true)).trap, "partial clip into v0");
    require(read_csr(0x009) == 0, "prestart clip set vxsat");
    require(read_csr(0x008) == 0, "clip failed to clear vstart");
    configure(0, 16);
    check_mask(UINT64_C(0x0100010001000100));

    // Use both bytes of the updated mask. The downward slide aliases its
    // source and reads lane 12 above vl. The upward slide preserves lane 0.
    for (bool up : {true, false}) {
        const unsigned vd = up ? 24 : 16;
        const unsigned start = up ? 0 : 3;
        for (unsigned i = 0; i < 16; ++i) {
            host(true, 16*16+i, 0, 0x20+i);
            if (up) host(true, vd*16+i, 0, 0x80+i);
        }
        configure(0, 12);
        write_csr(0x008, start);
        require(!command(integer(up ? 0x0e : 0x0f, 3, vd, 16, 1, false)).trap, "masked slide");
        for (unsigned i = 0; i < 16; ++i) {
            const bool active = i >= start && i < 12 && ((0xaa55u >> i) & 1) && (!up || i);
            unsigned expected = (up ? 0x80 : 0x20) + i;
            if (active) expected = up ? 0x20+i-1 : 0x20+i+1;
            require(host(false, vd*16+i, 0, 0) == expected, "masked slide lane " + std::to_string(i));
        }
    }
    fixed_bus_delay = saved_delay;
}

// Make the final byte of the last row the only saturating lane. Exercise
// the packed ALU, the second wide input row, and the high multiplier response.
static void test_row_saturation() {
    if (TEST_VLEN != 128) return;
    for (unsigned op : {0x20u, 0x2eu, 0x27u}) {
        const bool clip = op == 0x2e;
        const bool fraction = op == 0x27;
        const uint64_t operand = fraction ? 0x80 : clip ? 0 : 1;
        const uint64_t input = fraction ? 0x80 : clip ? 0x100 : 0xff;
        const uint32_t insn = integer(op, 4, 8, 16, 1, false);
        initialize();
        for (unsigned i = 0; i < 32; ++i)
            host(true, 16 * 16 + (i << clip), clip, i == 31 ? input : 0);
        for (unsigned mode = 0; mode < 3; ++mode) {
            configure(1, mode == 0 ? 31 : 32);
            host(true, 0, 2, mode == 1 ? 0x7fffffff : 0xffffffff);
            host(true, 8 * 16 + 31, 0, 0x55);
            write_csr(0x009, 0);
            require(!command(insn, operand).trap, "row saturation rejected");
            require(read_csr(0x009) == (mode == 2), "last lane saturation flag");
            const unsigned expected = mode != 2 ? 0x55 : fraction ? 0x7f : 0xff;
            require(host(false, 8 * 16 + 31, 0, 0) == expected, "last lane saturation data");
        }
    }
}

// Measure decode through execution completion at the public command interface.
static void test_row_latency() {
    require(TEST_VLEN == 128 && TEST_ELEN == 64, "row latency geometry");
    auto run = [](const char* name, uint32_t insn, uint64_t base = 0) {
        const auto result = command(insn, base);
        require(!result.trap, name);
        unsigned beats = 0, full = 0;
        for (const auto& r : bus_log) {
            if (r.probe) continue;
            ++beats;
            if (r.size == 3) ++full;
        }
        std::printf("%s exec=%llu command=%llu beats=%u full_beats=%u\n", name,
                    (unsigned long long)execution_cycles, (unsigned long long)result.latency,
                    beats, full);
        return result.value;
    };
    const uint64_t base = data_base + 1;
    for (unsigned delay : {1u, 3u}) {
        fixed_bus_delay = int(delay);
        std::printf("Memory response delay = %u\n", delay);
        for (unsigned mode = 0; mode < 3; ++mode) {
            memory_fixture();
            configure(3, 128);
            for (unsigned i = 0; i < 128; ++i) transfer_expected(mode == 1, 8*16+i, base+i, 1);
            run(mode == 0 ? "vle8" : mode == 1 ? "vse8" : "vle8ff",
                mem_insn(mode == 1, 0, 1, 0, mode == 2 ? 16 : 0), base);
            compare_data("odd base m8");
        }
    }

    // A single match at element 127 forces both scans to visit the entire input.
    for (unsigned i = 0; i < 128; i += 8)
        host(true, 8*16+i, 3, i == 120 ? UINT64_C(3) << 56 : 0);
    run("vmseq.vi", integer(0x18, 3, 0, 8, 3, true));
    require(run("vfirst.m", integer(0x10, 2, 5, 0, 17, true)) == 127, "last match");
    require(run("vcpop.m", integer(0x10, 2, 5, 0, 16, true)) == 1, "one match");
    for (unsigned i = 0; i < 16; i += 8) host(true, 16*16+i, 3, UINT64_MAX);
    require(run("vfirst.m masked cold", integer(0x10, 2, 5, 16, 17, false)) == 127,
            "last active match");
    require(run("vcpop.m masked warm", integer(0x10, 2, 5, 16, 16, false)) == 1,
            "masked count");

    configure(0, 16);
    run("v0 whole row", integer(0x17, 3, 0, 0, 31, true));
    const auto add = integer(0, 0, 24, 8, 16, false);
    run("vadd.vv masked warm", add);
    require(host(false, 24*16, 3, 0) == UINT64_MAX, "full-row predicate");
    host(true, 0, 0, 0x55);
    for (unsigned i = 0; i < 16; i += 8) host(true, 24*16+i, 3, 0);
    run("vadd.vv masked cold", add);
    require(host(false, 24*16, 3, 0) == UINT64_C(0x00ff00ff00ff00ff), "partial v0 write");
    run("vadd.vv masked reloaded", add);
    command(add, 0, 0, true);
    run("vadd.vv masked after flush", add);

    // A partial compare into v0 clears the previously cached predicate.
    run("vmseq.vi partial v0", integer(0x18, 3, 0, 8, 1, true));
    host(true, 24*16, 3, 0);
    run("vadd.vv after partial compare", add);
    require(host(false, 24*16, 3, 0) == 0, "partial compare predicate");

    // Full e8 groups, distinct vector sources and destination. Use the same
    // public command handshake for every case, including scalar-index misses.
    initialize();
    for (unsigned lm : {2u, 3u}) {
        configure(lm, 16u << lm);
        std::printf("e8,m%u\n", 1u << lm);
        run("vsaddu.vv", integer(0x20, 0, 8, 16, 24, true));
        run("vaadd.vv", integer(0x09, 2, 8, 16, 24, true));
        run("vssra.vv", integer(0x2b, 0, 8, 16, 24, true));
        run("vsmul.vv", integer(0x27, 0, 8, 16, 24, true));
        run("vredsum.vs", integer(0, 2, 8, 16, 24, true));
        run("vredmax.vs", integer(7, 2, 8, 16, 24, true));
        run("vslideup.vx", integer(0x0e, 4, 8, 16, 1, true), 19);
        run("vslide1down.vx", integer(0x0f, 6, 8, 16, 1, true), 19);
        run("vmul.vv", integer(0x25, 2, 8, 16, 24, true));
        run("vmacc.vv", integer(0x2d, 2, 8, 16, 24, true));
        if (lm == 2) {
            run("vwmul.vv", integer(0x3b, 2, 8, 16, 24, true));
            run("vwmacc.vv", integer(0x3d, 2, 8, 16, 24, true));
            run("vwadd.vv", integer(0x31, 2, 8, 16, 24, true));
            run("vnclipu.wi", integer(0x2e, 3, 8, 16, 3, true));
        } else {
            run("vrgather.vx", integer(0x0c, 4, 8, 16, 1, true), 111);
            run("vrgather.vx out of range", integer(0x0c, 4, 8, 16, 1, true), 128);
        }
    }
    configure(0, 16);
    run("vslideup.vi 1", integer(0x0e, 3, 8, 16, 1, true));
    run("vslidedown.vi 1", integer(0x0f, 3, 8, 16, 1, true));
    test_row_predicate_writeback();
}

#include "test_fp_latency.h"
#include "test_fp_chain.h"
#ifdef TEST_FP_ORACLE
#include "test_fp_oracle.h"
#endif

int main(int argc, char** argv) {
    Verilated::commandArgs(argc, argv);
    try {
#ifdef VPU_SPIKE
        spike = std::make_unique<SpikeReference>(TEST_XLEN, TEST_VLEN, TEST_ELEN);
#endif
        dut.sram_ctrl_i = 0;  // Safe reset value of the standalone default preset.
        dut.retire_cfg_valid = 0;
        dut.retire_cfg = 0;
        dut.reset = 1; tick(); tick(); dut.reset = 0; dut.vector_enabled = 1; eval();
        if (argc == 2 && std::string(argv[1]) == "--integer-rows") {
            test_row_saturation();
            test_vector_slide();
            test_vector_reduce();
            test_vector_wide();
            test_vector_fixed();
            test_vector_muldiv();
            test_row_predicate_writeback();
            dut.final();
            return 0;
        }
#ifdef TEST_FP_ORACLE
        if (argc == 2 && std::string(argv[1]) == "--fp-oracle") {
            test_fp_oracle();
            dut.final();
            return 0;
        }
#endif
        if (argc == 2 && std::string(argv[1]) == "--fp-chain") {
            test_fp_chain();
            dut.final();
            return 0;
        }
        if (argc == 2 && std::string(argv[1]) == "--fp-latency") {
            test_fp_latency();
            dut.final();
            return 0;
        }
        if (argc == 2 && std::string(argv[1]) == "--row-latency") {
            test_row_latency();
            dut.final();
            return 0;
        }
        if (argc == 3 && std::string(argv[1]) == "--nemu-diff") {
            test_nemu_diff_vectors(argv[2]);
            dut.final();
            return 0;
        }
        if (argc == 3 && std::string(argv[1]) == "--nemu-diff-fp") {
            test_nemu_diff_vectors(argv[2], true);
            dut.final();
            return 0;
        }
        if (argc == 2 && std::string(argv[1]) == "--catalog-matrix") {
            test_vector_catalog_matrix();
            dut.final();
            return 0;
        }
        if (argc == 2 && std::string(argv[1]) == "--indexed-geometry") {
            test_vector_indexed_geometry();
            dut.final();
            return 0;
        }
        if (argc == 2 && std::string(argv[1]) == "--zvkt") {
            test_zvkt();
            dut.final();
            return 0;
        }
        if (argc == 2 && std::string(argv[1]) == "--predicate-cache") {
            test_predicate_cache();
            dut.final();
            return 0;
        }
        if (argc == 2 && std::string(argv[1]) == "--fp-stream") {
            test_vector_fp_stream();
            test_fp_stream_predicate();
            dut.final();
            return 0;
        }
        if (argc == 2 && std::string(argv[1]) == "--packed-logic") {
            test_packed_logic();
            dut.final();
            return 0;
        }
        if (argc == 2 && std::string(argv[1]) == "--predicate-semantics") {
            test_vector_mask();
            test_vector_carry();
            test_vector_prefix();
            test_vector_iota();
            test_vector_compress();
            std::printf("PASS predicate_semantics XLEN=%d VLEN=%d ELEN=%d "
                        "commands=%llu spike_steps=%llu\n", TEST_XLEN, TEST_VLEN, TEST_ELEN,
                        (unsigned long long)commands, (unsigned long long)spike_steps);
            dut.final();
            return 0;
        }
        if (argc == 2 && std::string(argv[1]) == "--memory") {
            test_vector_memory();
#ifndef VPU_SPIKE
            test_vector_probe_failures();
#endif
            std::printf("PASS memory_top XLEN=%d VLEN=%d ELEN=%d commands=%llu "
                        "spike_steps=%llu\n", TEST_XLEN, TEST_VLEN, TEST_ELEN,
                        (unsigned long long)commands, (unsigned long long)spike_steps);
            dut.final();
            return 0;
        }
        if (argc == 2 && std::string(argv[1]) == "--move") {
            test_vector_move();
            std::printf("PASS move_top XLEN=%d VLEN=%d ELEN=%d commands=%llu "
                        "spike_steps=%llu\n", TEST_XLEN, TEST_VLEN, TEST_ELEN,
                        (unsigned long long)commands, (unsigned long long)spike_steps);
            dut.final();
            return 0;
        }
        if (argc == 2 && std::string(argv[1]) == "--geometry-overlap") {
            test_vector_geometry(true);
            std::printf("PASS geometry_overlap_top XLEN=%d VLEN=%d ELEN=%d "
                        "commands=%llu spike_steps=%llu workload_hash=%016llx\n",
                        TEST_XLEN, TEST_VLEN, TEST_ELEN, (unsigned long long)commands,
                        (unsigned long long)spike_steps, (unsigned long long)workload_hash);
            dut.final();
            return 0;
        }
        if(argc==2&&(std::string(argv[1])=="--fp-mixed"||std::string(argv[1])=="--fp-divsqrt"||std::string(argv[1])=="--fp-misc"||std::string(argv[1])=="--fp-wide"||std::string(argv[1])=="--fp-convert"||std::string(argv[1])=="--int-fp"||std::string(argv[1])=="--estimate"||std::string(argv[1])=="--transfer"||std::string(argv[1])=="--fp-reduce"||std::string(argv[1])=="--catalog"||std::string(argv[1])=="--geometry"||std::string(argv[1])=="--encoding"||std::string(argv[1])=="--config-encoding"||std::string(argv[1])=="--memory-encoding"||std::string(argv[1])=="--context"||std::string(argv[1])=="--store-completion")){
            const bool divsqrt=std::string(argv[1])=="--fp-divsqrt";
            const bool misc=std::string(argv[1])=="--fp-misc";
            const bool wide=std::string(argv[1])=="--fp-wide";
            const bool convert=std::string(argv[1])=="--fp-convert";
            const bool intfp=std::string(argv[1])=="--int-fp";
            const bool estimate=std::string(argv[1])=="--estimate";
            const bool store_completion=std::string(argv[1])=="--store-completion";
            const bool context=std::string(argv[1])=="--context";
            const bool memory_encoding=std::string(argv[1])=="--memory-encoding";
            const bool config_encoding=std::string(argv[1])=="--config-encoding";
            const bool catalog=std::string(argv[1])=="--catalog";
            const bool geometry=std::string(argv[1])=="--geometry";
            const bool encoding=std::string(argv[1])=="--encoding";
            const bool fpreduce=std::string(argv[1])=="--fp-reduce";
            const bool transfer=std::string(argv[1])=="--transfer";
            if(catalog)test_vector_catalog();else if(geometry)test_vector_geometry();else if(store_completion)test_vector_store_completion();else if(context)test_vector_context();else if(memory_encoding)test_vector_memory_encoding();else if(config_encoding)test_vector_config_encoding();else if(encoding)test_vector_encoding();else if(fpreduce)test_vector_fp_reduce();else if(transfer)test_vector_transfer();else if(estimate)test_vector_estimate();else if(intfp)test_vector_int_fp();else if(convert)test_vector_fp_convert();else if(wide)test_vector_fp_wide();else if(misc)test_vector_fp_misc();else if(divsqrt)test_vector_fp_divsqrt();else test_vector_fp_mixed();
            std::printf("PASS %s_top XLEN=%d VLEN=%d ELEN=%d commands=%llu spike_steps=%llu workload_hash=%016llx seed=243f6a8885a308d3\n",
                        catalog?"catalog":geometry?"geometry":store_completion?"store_completion":context?"context":memory_encoding?"memory_encoding":config_encoding?"config_encoding":encoding?"encoding":fpreduce?"fp_reduce":transfer?"transfer":estimate?"estimate":intfp?"int_fp":convert?"fp_convert":wide?"fp_wide":misc?"fp_misc":divsqrt?"fp_divsqrt":"fp_mixed",TEST_XLEN,TEST_VLEN,TEST_ELEN,(unsigned long long)commands,(unsigned long long)spike_steps,(unsigned long long)workload_hash);
            dut.final();return 0;
        }
        require(argc==1,"unknown test suite argument");
        initialize(); compare_memory("initialization");
        require(read_csr(0xc22) == TEST_VLEN/8, "VLENB");
        // vsetivli AVL=0 must not be interpreted as rs1=x0's maximum mode.
        auto ivli = command(0xc00070d7);
        require(!ivli.trap && ivli.value == 0 && read_csr(0xc20) == 0, "vsetivli zero");
        auto vli = command(0x000070d7); // vsetvli x1,x0,e8,m1
        require(!vli.trap && vli.value == TEST_VLEN/8, "vsetvli maximum");
        auto keep = command(0x80307057, 0, 9); // vsetvl x0,x0,x3: e16,m2 preserves VLMAX
        require(!keep.trap && read_csr(0xc20) == TEST_VLEN/8 && read_csr(0xc21) == 9, "keep VL ratio");
        auto unsupported = command(0x803170d7, 20, 0x100);
        require(!unsupported.trap && unsupported.value == 0 && read_csr(0xc21) == (uint64_t(1) << (TEST_XLEN-1)), "unsupported VTYPE");
        auto vill_op = command(integer(0,0,8,16,24,true));
        require(vill_op.trap && !vill_op.dirty, "vill arithmetic accepted at VL=0");
        configure(0, TEST_VLEN/8);
        // Exercise all CSR instruction forms, not just the CSR storage leaf.
        write_csr(0x00f, 0);
        auto csr_result = command(csr(0x00f,5,7), UINT64_MAX);
        require(!csr_result.trap && csr_result.value == 0 && read_csr(0x00f) == 7, "CSRRWI");
        csr_result = command(csr(0x00f,7,1));
        require(!csr_result.trap && csr_result.value == 7 && read_csr(0x00f) == 6, "CSRRCI");
        csr_result = command(csr(0x00f,6,1));
        require(!csr_result.trap && csr_result.value == 6 && read_csr(0x00f) == 7, "CSRRSI");
        csr_result = command(csr(0x00f,5,0), UINT64_MAX);
        require(!csr_result.trap && csr_result.value == 7 && read_csr(0x00f) == 0, "CSRRWI zero writes");
        csr_result = command(csr(0x00f,2,1), 7);
        require(!csr_result.trap && csr_result.value == 0 && read_csr(0x00f) == 7, "CSRRS");
        csr_result = command(csr(0x00f,3,1), 3);
        require(!csr_result.trap && csr_result.value == 7 && read_csr(0x00f) == 4, "CSRRC");
        csr_result = command(csr(0x00f,7,0), UINT64_MAX);
        require(!csr_result.trap && !csr_result.dirty && read_csr(0x00f) == 4, "CSRRCI zero suppresses write");
        command(integer(0,0,8,16,24,true),0,0,true);
        compare_memory("cancelled arithmetic");
        command(0xc00070d7,0,0,true);
        require(read_csr(0xc20) == TEST_VLEN/8, "cancelled configuration changed VL");
        dut.vector_enabled = 0;
        auto disabled = command(0x000070d7);
        require(disabled.trap && disabled.cause == 2 && !disabled.dirty, "VS=Off");
        disabled = command(csr(0xc20,2,0));
        require(disabled.trap && disabled.cause == 2 && !disabled.dirty, "VS=Off CSR read");
        dut.vector_enabled = 1;

        const unsigned ops[] = {0,2,3,4,5,6,7,9,10,11,23,37,40,41};
        const unsigned forms[] = {0,3,4};
        uint64_t arithmetic_cycles = 0, active_elements = 0;
        for (unsigned sew = 0; sew < (TEST_ELEN == 64 ? 4u : 3u); ++sew) {
            for (int lm = -3; lm <= 3; ++lm) {
                const unsigned numerator = lm >= 0 ? 1u << lm : 1;
                const unsigned denominator = lm < 0 ? 1u << (-lm) : 1;
                const unsigned bits = 8u << sew, bytes = bits/8;
                if (bits*denominator > TEST_ELEN*numerator) continue;
                const unsigned maximum = TEST_VLEN*numerator/(bits*denominator);
                for (unsigned op : ops) for (unsigned form : forms) {
                    if (op == 3 && form == 0) continue;
                    if ((op == 2 || (op >= 4 && op <= 7)) && form == 3) continue;
                    for (unsigned masked = 0; masked < 2; ++masked) {
                        if ((arithmetic % 64) == 0) initialize();
                        const unsigned type = (sew << 3) | (lm & 7) | ((arithmetic & 3) << 6);
                        const unsigned avl = unsigned(random64() % (maximum+3));
                        const unsigned vl = std::min(avl, maximum);
                        require(configure(type, avl) == vl, "VL configuration mismatch");
                        const unsigned start = unsigned(random64() % (vl+2));
                        write_csr(0x008, start);
                        const unsigned actual_start = start & (TEST_VLEN-1);
                        const unsigned vd = (arithmetic%3 == 0) ? 16 : ((arithmetic%3 == 1) ? 24 : 8);
                        const bool move = op == 23 && !masked;
                        const unsigned vs2 = move ? 0 : 16;
                        const unsigned src = form == 0 ? ((arithmetic%4 == 0) ? 16 : 24) : (form == 3 ? 31 : 1);
                        const uint64_t rs1 = random64() & xmask();
                        uint64_t scalar = TEST_XLEN == 64 ? rs1 : uint64_t(int64_t(int32_t(rs1)));
                        if (form == 3) scalar = (op == 37 || op == 40 || op == 41) ? 31 : UINT64_MAX;
                        // Snapshot all sources before destination updates, independently
                        // of the RTL's sequential read/write traversal.
                        const auto before = memory;
                        const auto source = [&](unsigned base, unsigned index) {
                            uint64_t value = 0;
                            for (unsigned b = 0; b < bytes; ++b)
                                value |= uint64_t(before.at(base*(TEST_VLEN/8)+index*bytes+b)) << (8*b);
                            return value;
                        };
                        for (unsigned i = actual_start; i < vl; ++i) {
                            const bool mask_bit = !masked || ((before.at(i/8) >> (i%8)) & 1);
                            if (masked && !mask_bit && op != 23) continue;
                            const auto a = move ? 0 : source(vs2,i);
                            const auto b = form == 0 ? source(src,i) : scalar;
                            put(vd*(TEST_VLEN/8)+i*bytes, bytes, reference(op,bits,a,b,mask_bit));
                            ++active_elements;
                        }
                        const uint32_t insn = integer(op,form,vd,vs2,src,!masked);
                        const auto result = command(insn,rs1);
                        require(!result.trap && result.rd == 0 && result.dirty, "integer execution trap " + std::to_string(insn));
                        arithmetic_cycles += result.latency;
                        require(read_csr(0x008) == 0, "completion did not clear vstart");
                        compare_memory("op="+std::to_string(op)+" sew="+std::to_string(bits)+" lm="+std::to_string(lm));
                        ++arithmetic;
                    }
                }
            }
        }
        // Illegal instructions must not modify VRF, VL, or restart state.
        configure(3, 16); // e8,m8
        write_csr(0x008, 2);
        const uint32_t illegal[] = {0xffffffff, integer(0,0,9,16,24,true),
            integer(0,0,0,16,24,false), integer(23,0,8,16,24,true),
            integer(2,3,8,16,1,true), csr(0xc20,1), 0x820070d7};
        for (auto insn : illegal) {
            const auto result = command(insn,0);
            require(result.trap && result.cause == 2 && result.tval == insn && !result.dirty,
                    "illegal encoding accepted " + std::to_string(insn));
            require(read_csr(0x008) == 2, "illegal instruction reset vstart");
            compare_memory("illegal instruction");
        }
        test_vector_muldiv();
        test_predicate_cache();
        test_vector_mask();
        test_vector_carry();
        test_vector_wide();
        test_vector_fixed();
        test_row_saturation();
        test_vector_reduce();
        test_vector_move();
        test_vector_scalar_move();
        test_vector_index();
        test_vector_scan();
        test_vector_prefix();
        test_vector_iota();
        test_vector_compress();
        test_vector_slide();
        test_vector_gather();
        test_vector_fp_convert();
        test_vector_int_fp();
        test_vector_estimate();
        test_vector_transfer();
        test_vector_fp_reduce();
        test_vector_fp_wide();
        test_vector_fp_misc();
        test_vector_fp_divsqrt();
        test_vector_fp();
        test_vector_fp_mixed();
        test_vector_memory();
#ifndef VPU_SPIKE
        test_vector_probe_failures();
#endif
        test_fp_stream_predicate();
        test_row_predicate_writeback();
        std::printf("PASS top XLEN=%d VLEN=%d ELEN=%d opt_reads=%d commands=%llu arithmetic=%llu active_elements=%llu command_latency_cycles=%llu total_cycles=%llu spike_steps=%llu workload_hash=%016llx seed=243f6a8885a308d3\n",
                    TEST_XLEN, TEST_VLEN, TEST_ELEN, TEST_OPT_READS, (unsigned long long)commands,
                    (unsigned long long)arithmetic, (unsigned long long)active_elements,
                    (unsigned long long)arithmetic_cycles, (unsigned long long)cycles,
                    (unsigned long long)spike_steps, (unsigned long long)workload_hash);
        dut.final(); return 0;
    } catch (const std::exception& e) {
        std::fprintf(stderr,"FAIL %s\n",e.what()); return 1;
    }
}
