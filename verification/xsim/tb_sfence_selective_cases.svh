// Shared public-interface checks for CAM, set-indexed and shared L2 TLBs.
// The including fixture supplies put(), probe(), clear_all(), and fence().
int checked_cases = 0;

task automatic put(input vpn_t vpn, input int owner, input bit global_bit, input int level);
  put_with_maintenance(vpn, owner, global_bit, level, 0, 0);
endtask

task automatic probe(input vpn_t vpn, input int asid, input bit expected, input bit global_bit,
                     input int level);
  probe_page(vpn, asid, expected, global_bit, level, 0);
endtask

task automatic run_sv48_cases;
  vpn_t va, other, sibling;
  sv48 = 1;
  for (int half = 0; half < 2; half++) begin
    // The two VPNs differ only at bit 35. Even a direct-mapped cache must
    // distinguish the opposite canonical halves.
    va = half == 0 ? 36'h2_0008_1234 : 36'hc_0008_1234;
    other = va ^ 36'h8_0000_0000;
    clear_all();
    put(va, 7, 0, 0);
    probe(va, 7, 1, 0, 0);
    probe(other, 7, 0, 0, 0);
    fence(0, 0, other, 7);
    probe(va, 7, 1, 0, 0);
    if (CanKeepSameVpn) put(other, 7, 0, 0);
    fence(0, 0, va, 7);
    probe(va, 7, 0, 0, 0);
    if (CanKeepSameVpn) probe(other, 7, 1, 0, 0);
    checked_cases++;

    clear_all();
    put(va, 7, 0, 4);
    probe(va, 7, 1, 0, 4);
    probe(other, 7, 0, 0, 4);
    // Cross 4 KiB, 2 MiB and 1 GiB boundaries within this single leaf.
    // An out-of-range sibling must preserve its full PPN for the requester.
    for (int b = 0; b < 27; b++) begin
      sibling = va ^ (36'd1 << b);
      probe_page(sibling, 7, 1, 0, 4, 1);
    end
    fence(0, 0, other, 7);
    probe(va, 7, 1, 0, 4);
    fence(0, 0, sibling, 8);
    probe(va, 7, 1, 0, 4);
    fence(0, 0, sibling, 7);
    probe(va, 7, 0, 0, 4);
    // The last sibling exceeds even a 38-bit PA. A direct fill with
    // that resolved PPN must never install a truncated entry.
    put(sibling, 7, 0, 4);
    probe(sibling, 7, 0, 0, 4);
    probe(va, 7, 0, 0, 4);
    checked_cases++;
  end
  sv48 = 0;
endtask

task automatic populate_mask_case;
  clear_all();
  put(0, 0, 0, 0);
  put(1, 7, 0, 0);
  put(2, 7, 1, 0);
  put(3, 8, 0, 0);
endtask

task automatic run_selective_cases;
  int target_asid, resident_asid;
  bit expected, global_bit;
  vpn_t base, span, target_vpn;
  for (int all_vpn = 0; all_vpn < 2; all_vpn++) begin
    for (int all_asid = 0; all_asid < 2; all_asid++) begin
      for (int v = 0; v < 4; v++) begin
        for (int a = 0; a < 3; a++) begin
          target_vpn  = v == 3 ? 4 : vpn_t'(v);
          target_asid = a == 0 ? 0 : a == 1 ? 7 : 9;
          populate_mask_case();
          for (int n = 0; n < 4; n++) begin
            resident_asid = n == 0 ? 0 : n == 3 ? 8 : 7;
            probe(vpn_t'(n), resident_asid, 1, n == 2, 0);
          end
          fence(1'(all_vpn), 1'(all_asid), target_vpn, 9'(target_asid));
          for (int n = 0; n < 4; n++) begin
            resident_asid = n == 0 ? 0 : n == 3 ? 8 : 7;
            global_bit = n == 2;
            expected = expect_survive(vpn_t'(n), resident_asid, global_bit, 0, 1'(all_vpn),
                                      1'(all_asid), target_vpn, target_asid);
            probe(vpn_t'(n), resident_asid, expected, global_bit, 0);
            if (global_bit) probe(vpn_t'(n), 500, expected, 1, 0);
          end
          checked_cases++;
        end
      end
    end
  end

  if (CanKeepSameVpn) begin
    clear_all();
    put(5, 7, 0, 0);
    put(5, 8, 0, 0);
    fence(0, 0, 5, 7);
    probe(5, 7, 0, 0, 0);
    probe(5, 8, expect_survive(5, 8, 0, 0, 0, 0, 5, 7), 0, 0);
    checked_cases++;
  end

  // Supplied VA need not equal any cached 4 KiB fragment of the leaf.
  for (int level = 1; level <= (XLEN == 64 ? 3 : 1); level++) begin
    span = level == 3 ? 16 : 1 << (XLEN == 64 ? 9 * level : 10);
    base = 'h40000;
    clear_all();
    put(base + 1, 7, 0, level);
    put(base + 2, 7, 0, level);
    put(base + span + 3, 7, 0, level);
    fence(0, 0, base + 7, 7);
    probe(base + 1, 7, 0, 0, level);
    probe(base + 2, 7, 0, 0, level);
    probe(base + span + 3, 7, expect_survive(base + span + 3, 7, 0, level, 0, 0, base + 7, 7), 0,
          level);
    checked_cases++;

    clear_all();
    put(base + 1, 7, 1, level);
    put(base + 2, 7, 1, level);
    fence(0, 0, base + 7, 7);
    probe_page(base + 1, 500, expect_survive(base + 1, 7, 1, level, 0, 0, base + 7, 7), 1, level,
               1);
    probe(base + 2, 500, expect_survive(base + 2, 7, 1, level, 0, 0, base + 7, 7), 1, level);
    fence(0, 1, base + 7, 0);
    probe(base + 1, 500, 0, 1, level);
    probe(base + 2, 500, 0, 1, level);
    checked_cases++;

    // Duplicate refresh must replace the leaf level along with its payload.
    clear_all();
    put(base + 1, 7, 0, level);
    put(base + 1, 7, 0, 0);
    fence(0, 0, base + 7, 7);
    probe(base + 1, 7, expect_survive(base + 1, 7, 0, 0, 0, 0, base + 7, 7), 0, 0);
    put(base + 1, 7, 0, level);
    fence(0, 0, base + 7, 7);
    probe(base + 1, 7, 0, 0, level);
    checked_cases++;
  end

  clear_all();
  if (XLEN == 32) begin
    put('h12345, 7, 0, 0);
    fence(0, 0, 36'h7f12345, 7);  // RV32 ignores transport VPN bits [35:20].
    probe('h12345, 7, 0, 0, 0);
  end else begin
    put('h7f00405, 7, 0, 0);  // Canonical upper Sv39 half.
    fence(0, 0, 36'($signed(27'h7f00405)), 7);
    probe('h7f00405, 7, 0, 0, 0);
  end
  checked_cases++;

  // Any fence wins a simultaneous fill, even when the fill is unrelated.
  clear_all();
  put(1, 7, 0, 0);
  sfence_all_vpn = 0;
  sfence_all_asid = 0;
  sfence_vpn = 9;
  sfence_asid = 9;
  put_with_maintenance(4, 7, 0, 0, 1, 0);
  probe(1, 7, expect_survive(1, 7, 0, 0, 0, 0, 9, 9), 0, 0);
  probe(4, 7, 0, 0, 0);
  put(4, 7, 0, 0);
  probe(4, 7, 1, 0, 0);
  // The unconditional flush used for PMP changes overrides selective scope.
  put_with_maintenance(5, 7, 0, 0, 1, 1);
  probe(1, 7, 0, 0, 0);
  probe(4, 7, 0, 0, 0);
  probe(5, 7, 0, 0, 0);
  checked_cases++;

  // Same-set parent and child pages with randomized high VPN/ASID bits.
  // The low bits collide in each fixture; direct mapping has only one slot.
  if (CanKeepSameVpn) begin
    repeat (64) begin
      base = vpn_t'($urandom_range(0, 'hffff)) << 1;
      target_asid = $urandom_range(0, 511);
      resident_asid = target_asid ^ 256;
      clear_all();
      put(base, resident_asid, 0, 0);
      put(base + 256, target_asid, 0, 0);
      fence(1'($urandom), 0, base + 256, 9'(target_asid));
      probe(base, resident_asid, 1, 0, 0);
      probe(base + 256, target_asid, 0, 0, 0);
      checked_cases++;
    end
  end

  // A bounded valid vector has no epoch wrap. Repeated fences must never
  // revive an old entry, even when fills are interspersed with invalidations.
  if (BulkInvalidate) begin
    clear_all();
    put(1, 7, 0, 0);
    for (int n = 0; n < 1024; n++) begin
      put(2, 7, 1, 0);
      fence(1, 1, 9, 9);
      probe(1, 7, 0, 0, 0);
      probe(2, 500, 0, 1, 0);
    end
    clear_all();
    put(1, 7, 0, 0);
    for (int n = 0; n < 1024; n++) begin
      put(2, 7, 1, 0);
      fence(1, 0, 9, 9);
      probe(1, 7, 1, 0, 0);
      probe(2, 500, expect_survive(2, 7, 1, 0, 1, 0, 9, 9), 1, 0);
    end
    checked_cases++;
  end
endtask
