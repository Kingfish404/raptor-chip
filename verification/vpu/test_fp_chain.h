#pragma once

// Drive separate enqueue, ROB authorization and completion handshakes. The
// single-command helper deliberately cannot create these interleavings.
static void test_fp_chain() {
    const auto load = mem_insn(false, 2, 1, 0, 0, true, 16);
    const auto store = mem_insn(true, 2);
    const auto fma = integer(0x2c, 1, 8, 16, 24, true);
    auto enqueue = [](unsigned tag, uint32_t insn, uint64_t addr = 0) {
        dut.cmd_tag = tag;
        dut.cmd_insn = insn;
        dut.cmd_rs1 = addr;
        dut.cmd_rs2 = 0;
        dut.cmd_valid = 1;
        eval();
        require(dut.cmd_ready, "chain queue full");
        tick();
        dut.cmd_valid = 0;
    };
    auto grant = [](unsigned tag) {
        dut.authorize_valid = 1;
        dut.authorize_tag = tag;
        eval();
        require(dut.authorize_ready, "chain grant");
        tick();
        dut.authorize_valid = 0;
        eval();
    };
    auto complete = [](unsigned tag, bool fault = false) {
        unsigned age = 0;
        while (!dut.rsp_valid) {
            tick();
            require(++age < 500, "chain timeout tag=" + std::to_string(tag));
        }
        require(dut.rsp_tag == tag && bool(dut.rsp_trap) == fault && !dut.rsp_fflags,
                "chain completion tag=" + std::to_string(tag));
        dut.rsp_ready = 1;
        tick();
        dut.rsp_ready = 0;
        eval();
    };
    unsigned preview_cycles[4] = {};
    for (unsigned mode = 0; mode < 13; ++mode) {
        // A gap in ROB age disables preview. Modes 11 and 12 repeat modes
        // 3 and 0 with exactly the same instructions and bus latency.
        const unsigned fp_tag = mode >= 11 ? 102 : 101;
        fixed_bus_delay = mode % 4;
        require(configure(18, 16) == 16, "chain VL");
        const bool replay = mode == 4;
        const bool cancel = mode >= 5 && mode <= 8;
        const bool alias = mode == 9;  // Load overwrites the old addend (RAW and WAW).
        const bool empty = mode == 10;  // No destination write, store must still make progress.
        const bool fault = mode == 8;
        const bool store_first = mode == 2;
        const bool early = mode == 1 || store_first || alias;
        if (empty) host(true, 0, 2, 0);
        for (unsigned i = 0; i < 16; ++i) {
            const uint32_t x = fp_bits(i + 1, 2);
            std::memcpy(data_ram.data() + 4*i, &x, 4);
            host(true, 8*16 + 4*i, 2, fp_bits(3, 2));
            host(true, 16*16 + 4*i, 2, (store_first || alias) ? x : 0x7f800001);
            host(true, 24*16 + 4*i, 2, fp_bits(2, 2));
        }
        if (fault) fault_address = data_base + 32;
        bus_authorized = true;
        dut.cmd_fp_enabled = 1;
        dut.cmd_frm = 0;
        dut.cmd_frs1 = 0xffffffff40000000ULL;
        enqueue(100, store_first ? store : alias ? mem_insn(false, 2) : load, data_base);
        grant(100);
        enqueue(fp_tag, replay ? integer(0x2c, 5, 8, 16, 1, true)
                           : empty ? integer(0x2c, 1, 8, 16, 24, false) : fma);
        if (early) grant(fp_tag);
        for (unsigned i = 0; i < 6; ++i) tick();
        if (mode == 1)
            require((dut.vreg_wr_busy & 0xf0f00) == 0xf0f00, "concurrent RAW masks");
        if (!early) require(!(dut.vreg_wr_busy & 0xf00), "speculative FP visible");
        if (mode == 5) {
            dut.kill_valid = 1;
            dut.kill_tag = fp_tag;
            eval();
            require(dut.cancelled && !dut.kill_blocked, "kill speculative FP");
            tick();
            dut.kill_valid = 0;
        }
        // With both grants the younger arithmetic may finish first. Hold
        // whichever source won arbitration and consume each tag once.
        while (!dut.rsp_valid) {
            tick();
            require(cycles < 10000, "chain initial response");
        }
        const bool fp_first = early && dut.rsp_tag == fp_tag;
        if (fp_first) complete(fp_tag);
        complete(100, fault);
        const auto start = cycles;
        if (!early && mode != 5) {
            // Let the results back up while the head grant is withheld.
            for (unsigned i = 0; i < 15; ++i) {
                tick();
                require(!dut.rsp_valid && !dut.authorized, "speculative response");
            }
            if (cancel) {
                dut.flush_spec_valid = mode != 6;
                dut.rewind_valid = mode == 6;
                dut.rewind_owner = 100 & 63;
                dut.rewind_head = 99 & 63;
                eval();
                require(dut.cancelled, "flush or rewind missed FP");
                tick();
                dut.flush_spec_valid = 0;
                dut.rewind_valid = 0;
            } else {
                if (replay) {
                    dut.cmd_frs1 = 0xffffffff40800000ULL;
                    dut.cmd_frm = 3;
                }
                grant(fp_tag);
            }
        }
        if (!cancel) {
            enqueue(fp_tag + 1, store, data_base + 128);
            grant(fp_tag + 1);
            if (!fp_first) complete(fp_tag);
            unsigned elapsed = cycles - start - (early ? 0 : 15);
            if (mode == 0 || mode == 3) preview_cycles[mode] = elapsed;
            // Preview must hide at least the 15 withheld grant cycles, on
            // both the compact lane and the four-lane FP32 datapath.
            if (mode >= 11)
                require(preview_cycles[mode % 4] + 15 <= elapsed, "FP did not run during load");
            complete(fp_tag + 1);
            std::printf("FP chain mode=%u post_load_cycles=%u\n", mode, elapsed);
        }
        require(!dut.busy && !bus_pending && !dut.vreg_wr_busy, "chain drain");
        bus_authorized = false;
        fault_address = UINT64_MAX;
        if (fault) require(read_csr(0x008) == 8, "fault vstart overwritten");
        for (unsigned i = 0; i < 16; ++i) {
            const auto expected = fp_bits(cancel || empty ? 3 : alias ? 3*(i+1)
                                           : 3 + (i+1) * (replay ? 4 : 2), 2);
            require(host(false, 8*16 + 4*i, 2, 0) == expected, "chain destination");
            uint32_t value;
            std::memcpy(&value, data_ram.data() + 128 + 4*i, 4);
            if (!cancel) require(value == expected, "RAW store read stale data");
            std::memcpy(&value, data_ram.data() + 4*i, 4);
            if (store_first) require(value == fp_bits(3, 2), "WAR store read new data");
        }
    }
    std::puts("PASS fp-chain");
}
