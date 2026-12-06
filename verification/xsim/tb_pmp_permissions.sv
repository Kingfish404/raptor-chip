`include "rapt.svh"
`include "rapt_if.svh"

// ---- tb_pmp_permissions ----
module tb_pmp_permissions;
  localparam int X = `RAPT_XLEN;
  localparam int P = `RAPT_PADDR_BITS;
  localparam int A = P - 2;
  localparam int G = `RAPT_PMP_GRANULARITY_LOG2 - 2;
  localparam logic [A-1:0] LowMask = (A'(1) << G) - 1;
  localparam int N = `RAPT_PMP_NUM;
  logic [X-1:0] addr;
  logic [3:0] size_m1;
  logic [1:0] priv;
  logic op_r, op_w, op_x;
  logic [A-1:0] pmp_raw_addr[N], pmp_napot_mask[N];
  logic [N-1:0] pmp_cfg_r, pmp_cfg_w, pmp_cfg_x, pmp_cfg_l;
  logic [N-1:0] pmp_mode_off, pmp_mode_tor, pmp_mode_na4, pmp_mode_napot;
  logic fault, fault_lo_o, fault_read_o, fault_write_o;
  rapt_pmp_permissions #(
      .XLEN(X),
      .PADDR_BITS(P)
  ) dut (
      .*
  );

  int unsigned rng = 32'h504d5039;
  int allow_read = 0, allow_write = 0, deny_read = 0, deny_write = 0;
  function automatic int unsigned random_word();
    rng ^= rng << 13;
    rng ^= rng >> 17;
    rng ^= rng << 5;
    return rng;
  endfunction

  // Independent byte walk: lowest entry overlapping any byte must contain
  // every byte. No endpoint formula, parallel priority encoder or range-start
  // shortcut is shared with the implementation.
  function automatic bit reference_fault(input bit write_access);
    bit any_byte, all_bytes, hit;
    logic [P-1:0] byte_addr;
    logic [A-1:0] word_addr, lower;
    for (int e = 0; e < N; e++) begin
      any_byte = 0;
      all_bytes = 1;
      lower = e == 0 ? '0 : pmp_raw_addr[e-1] & ~LowMask;
      for (int b = 0; b <= int'(size_m1); b++) begin
        byte_addr = P'(addr) + P'(b);
        word_addr = byte_addr[P-1:2];
        hit = (pmp_mode_tor[e] && word_addr >= lower && word_addr < (pmp_raw_addr[e] & ~LowMask))
            || (G == 0 && pmp_mode_na4[e] && word_addr == pmp_raw_addr[e])
            || (pmp_mode_napot[e]
                && (word_addr & ~pmp_napot_mask[e])
                   == (pmp_raw_addr[e] & ~pmp_napot_mask[e]));
        any_byte |= hit;
        all_bytes &= hit;
      end
      if (any_byte) begin
        if (!all_bytes) return 1;
        if (priv == `RAPT_PRIV_M && !pmp_cfg_l[e]) return 0;
        return !(write_access ? pmp_cfg_w[e] : pmp_cfg_r[e]);
      end
    end
    return priv != `RAPT_PRIV_M;
  endfunction

  initial begin
    for (int n = 0; n < 40000; n++) begin
      automatic int selected;
      automatic logic [A-1:0] region;
      pmp_mode_off = 0;
      pmp_mode_tor = 0;
      pmp_mode_na4 = 0;
      pmp_mode_napot = 0;
      pmp_cfg_r = N'(random_word());
      pmp_cfg_w = N'(random_word());
      pmp_cfg_x = N'(random_word());
      pmp_cfg_l = N'(random_word());
      for (int e = 0; e < N; e++) begin
        pmp_raw_addr[e] = A'({random_word(), random_word()});
        // Mix dense overlapping regions and full-width physical addresses.
        if (n % 3 == 0) pmp_raw_addr[e] &= A'(255 << G);
        if (n % 29 == 0) pmp_raw_addr[e] = '1;
        if (n % 31 == 0) pmp_raw_addr[e] = '0;
        pmp_napot_mask[e] = (pmp_raw_addr[e] | (LowMask >> 1))
            ^ ((pmp_raw_addr[e] | (LowMask >> 1)) + A'(1));
        case (random_word() % 4)
          0: pmp_mode_off[e] = 1;
          1: pmp_mode_tor[e] = 1;
          2: if (G == 0) pmp_mode_na4[e] = 1;
             else pmp_mode_off[e] = 1;
          3: pmp_mode_napot[e] = 1;
        endcase
      end
      selected = int'(random_word() % N);
      region = pmp_raw_addr[selected] & ~LowMask;
      if (n % 2 == 0) region &= ~pmp_napot_mask[selected];
      addr = X'({region, 2'b00}) + X'(int'(random_word() % 33) - 16);
      size_m1 = 4'(n % 16);
      priv = 2'(random_word() % 4);
      op_w = (n % 2 == 0);
      op_r = !op_w;
      op_x = 0;
      #1;
      assert (fault_read_o == reference_fault(0))
      else $fatal(1, "PMP R n=%0d", n);
      assert (fault_write_o == reference_fault(1))
      else $fatal(1, "PMP W n=%0d", n);
      assert (fault == (op_w ? fault_write_o : fault_read_o))
      else $fatal(1, "PMP request selection n=%0d", n);
      if (fault_read_o) deny_read++;
      else allow_read++;
      if (fault_write_o) deny_write++;
      else allow_write++;
    end
    assert (allow_read > 100 && allow_write > 100 && deny_read > 100 && deny_write > 100)
    else $fatal(1, "PMP permission coverage");
    $display("PASS: PMP shared range XLEN=%0d read=%0d/%0d write=%0d/%0d", X, allow_read,
             deny_read, allow_write, deny_write);
    $finish;
  end
endmodule

// ---- tb_pmp_shared_equiv ----
`include "rapt.svh"
`include "rapt_if.svh"

// Compare the shared fetch/PTW/slow checker against three independent
// instances of the original permission checker for arbitrary decoded PMP state.
module tb_pmp_shared_equiv;
  localparam int X = `RAPT_XLEN;
  localparam int P = `RAPT_PADDR_BITS;
  localparam int A = P - 2;
  localparam int G = `RAPT_PMP_GRANULARITY_LOG2 - 2;
  localparam int N = `RAPT_PMP_NUM;
  localparam logic [A-1:0] LowMask = (A'(1) << G) - 1;
  csr_bcast_if csr ();
  pmp_state_if pmp ();
  logic [X-1:0] addr[3];
  logic [3:0] shared_size;
  logic [1:0] shared_priv;
  logic shared_read, shared_active, is_c;
  logic fetch_fault, fetch_lo, ptw_fault, shared_fault, shared_read_fault;
  wire selected_fault = shared_read ? shared_read_fault : shared_fault;
  logic [2:0] reference_fault, reference_lo;
  wire reference_fetch = is_c ? reference_lo[0] : reference_fault[0];
  rapt_l1i_access #(
      .Lookahead(1'b0),
      .ShareSlowPath(1'b1)
  ) u_shared (
      .csr_bcast(csr),
      .pmp_state(pmp),
      .shared_check_active(shared_active),
      .shared_check_addr(addr[2]),
      .shared_check_size_m1(shared_size),
      .shared_check_priv(shared_priv),
      .shared_check_read(shared_read),
      .shared_check_fault(shared_fault),
      .shared_check_read_fault(shared_read_fault),
      .pc_ifu(addr[0]),
      .ptw_araddr(addr[1]),
      .lookahead_n1_addr('0),
      .lookahead_n2_addr('0),
      .lookahead_n3_addr('0),
      .lookahead_n4_addr('0),
      .sram_data_ready(1'b1),
      .is_c(is_c),
      .tlb_hit(1'b0),
      .itlb_pte('0),
      .ptw_result_pte('0),
      .pf_fetch_tlb(),
      .pf_fetch_ptw(),
      .pmp_fetch_pmp_fault(fetch_fault),
      .pmp_fetch_fault_lo(fetch_lo),
      .pmp_iptw_fault(ptw_fault),
      .pmp_n1_fetch_fault(),
      .pmp_n2_fetch_fault(),
      .pmp_n3_fetch_fault(),
      .pmp_n4_fetch_fault()
  );
  for (genvar i = 0; i < 3; i++) begin : g_original
    wire read_op = i == 1 || (i == 2 && shared_read);
    rapt_pmp_permissions u_check (
        .addr(addr[i]),
        .size_m1(i == 0 ? 4'd3 : (i == 1 ? 4'(X / 8 - 1) : shared_size)),
        .priv(i == 0 ? csr.priv : (i == 1 ? `RAPT_PRIV_S : shared_priv)),
        .op_r(read_op),
        .op_w(1'b0),
        .op_x(!read_op),
        .pmp_raw_addr(pmp.pmp_raw_addr),
        .pmp_napot_mask(pmp.pmp_napot_mask),
        .pmp_cfg_r(pmp.pmp_cfg_r),
        .pmp_cfg_w(pmp.pmp_cfg_w),
        .pmp_cfg_x(pmp.pmp_cfg_x),
        .pmp_cfg_l(pmp.pmp_cfg_l),
        .pmp_mode_off(pmp.pmp_mode_off),
        .pmp_mode_tor(pmp.pmp_mode_tor),
        .pmp_mode_na4(pmp.pmp_mode_na4),
        .pmp_mode_napot(pmp.pmp_mode_napot),
        .fault(reference_fault[i]),
        .fault_lo_o(reference_lo[i]),
        .fault_read_o(),
        .fault_write_o()
    );
  end
  int unsigned rng = 32'h504d5039;
  function automatic int unsigned random_word();
    rng ^= rng << 13;
    rng ^= rng >> 17;
    rng ^= rng << 5;
    return rng;
  endfunction
  int queries = 0;
  initial begin
    for (int trial = 0; trial < 4096; trial++) begin
      pmp.pmp_cfg_r = N'(random_word());
      pmp.pmp_cfg_w = N'(random_word());
      pmp.pmp_cfg_x = N'(random_word());
      pmp.pmp_cfg_l = N'(random_word());
      for (int e = 0; e < N; e++) begin
        automatic int mode = int'(random_word() % 4);
        pmp.pmp_raw_addr[e] = A'({random_word(), random_word()});
        if (trial % 3 == 0) pmp.pmp_raw_addr[e] &= A'(255 << G);
        if (trial % 17 == 0) pmp.pmp_raw_addr[e] = '0;
        if (trial % 19 == 0) pmp.pmp_raw_addr[e] = '1;
        pmp.pmp_napot_mask[e] = (pmp.pmp_raw_addr[e] | (LowMask >> 1))
            ^ ((pmp.pmp_raw_addr[e] | (LowMask >> 1)) + A'(1));
        pmp.pmp_mode_off[e] = mode == 0 || (G != 0 && mode == 2);
        pmp.pmp_mode_tor[e] = mode == 1;
        pmp.pmp_mode_na4[e] = G == 0 && mode == 2;
        pmp.pmp_mode_napot[e] = mode == 3;
      end
      for (int sample = 0; sample < 48; sample ++) begin
        automatic int owner = sample % 3;
        for (int port_idx = 0; port_idx < 3; port_idx++) begin
          automatic int entry = int'(random_word() % N);
          automatic logic [A-1:0] word_addr = pmp.pmp_raw_addr[entry] & ~LowMask;
          case (sample % 4)
            0: word_addr &= ~pmp.pmp_napot_mask[entry];
            1: word_addr |= pmp.pmp_napot_mask[entry];
            2: word_addr = A'({random_word(), random_word()});
            default: if (trial % 2 == 0) word_addr = '1;
          endcase
          addr[port_idx] = X'({word_addr, 2'b0}) + X'(int'(random_word() % 33) - 16);
        end
        addr[0][0] = 0;
        addr[1] &= ~X'(X / 8 - 1);
        csr.priv = 2'(random_word());
        shared_priv = 2'(random_word());
        shared_size = 4'(sample / 3);
        shared_read = 1'(random_word());
        shared_active = owner == 2;
        is_c = 1'(random_word());
        #1;
        if (owner == 0) begin
          `RAPT_SVA_IMM(PMP_SHARED_FETCH, fetch_fault == reference_fetch)
          `RAPT_SVA_IMM(PMP_SHARED_FETCH_LOW, fetch_lo == reference_lo[0])
        end else if (owner == 1) begin
          automatic
          logic
          expected = reference_fault[1] || !rapt_pkg::addr_ptw_readable(
              addr[1], 4'(X / 8 - 1)
          );
          `RAPT_SVA_IMM(PMP_SHARED_WALK, ptw_fault == expected)
        end else begin
          `RAPT_SVA_IMM(PMP_SHARED_SLOW, selected_fault == reference_fault[2])
        end
        queries++;
      end
    end
`ifdef RAPT_SVA_ACTIVE
    $display("PASS: PMP shared fetch/PTW/slow equivalence XLEN=%0d queries=%0d", X, queries);
`endif
    $finish;
  end
endmodule

// ---- tb_pmp_endpoint ----
module tb_pmp_endpoint;
  localparam int XLEN = `RAPT_XLEN;

  logic clock = 1'b0;
  logic [XLEN-1:0] addr;
  logic [3:0] size_m1;
  logic fault;
  logic fault_lo;
  logic op_r;
  logic op_x;
  logic [1:0] priv;
  pmp_state_if #(.XLEN(XLEN)) pmp_state ();

  rapt_pmp #(
      .XLEN(XLEN)
  ) dut (
      .addr,
      .size_m1,
      .priv,
      .op_r,
      .op_w(1'b0),
      .op_x,
      .pmp_raw_addr(pmp_state.pmp_raw_addr),
      .pmp_napot_mask(pmp_state.pmp_napot_mask),
      .pmp_cfg_r(pmp_state.pmp_cfg_r),
      .pmp_cfg_w(pmp_state.pmp_cfg_w),
      .pmp_cfg_x(pmp_state.pmp_cfg_x),
      .pmp_cfg_l(pmp_state.pmp_cfg_l),
      .pmp_mode_off(pmp_state.pmp_mode_off),
      .pmp_mode_tor(pmp_state.pmp_mode_tor),
      .pmp_mode_na4(pmp_state.pmp_mode_na4),
      .pmp_mode_napot(pmp_state.pmp_mode_napot),
      .fault,
      .fault_lo_o(fault_lo)
  );

  `include "tb_common.svh"

  initial begin
    pmp_state.pmp_raw_addr = '{default: '0};
    pmp_state.pmp_napot_mask = '{default: '0};
    pmp_state.pmp_cfg_r = '0;
    pmp_state.pmp_cfg_w = '0;
    pmp_state.pmp_cfg_x = '0;
    pmp_state.pmp_cfg_l = '0;
    pmp_state.pmp_mode_off = '1;
    pmp_state.pmp_mode_tor = '0;
    pmp_state.pmp_mode_na4 = '0;
    pmp_state.pmp_mode_napot = '0;

    pmp_state.pmp_raw_addr[0] = $bits(pmp_state.pmp_raw_addr[0])'(32'h0000_0400);
    pmp_state.pmp_cfg_r[0] = 1'b1;
    pmp_state.pmp_cfg_x[0] = 1'b1;
    pmp_state.pmp_mode_off[0] = 1'b0;
    pmp_state.pmp_mode_tor[0] = 1'b1;

    pmp_state.pmp_raw_addr[1] = $bits(pmp_state.pmp_raw_addr[1])'(32'h0000_0800);
    pmp_state.pmp_cfg_r[1] = 1'b1;
    pmp_state.pmp_mode_off[1] = 1'b0;
    pmp_state.pmp_mode_tor[1] = 1'b1;

    op_r = 1'b0;
    op_x = 1'b1;
    priv = `RAPT_PRIV_U;
    addr = XLEN'(32'h0000_0ffe);
    size_m1 = 4'd1;
    #1;
    check(!fault, "two-byte fetch was denied before the TOR boundary");

    size_m1 = 4'd3;
    #1;
    check(fault, "four-byte fetch crossing the TOR boundary was allowed");
    check(!fault_lo, "cross-boundary fault was incorrectly attributed to the low endpoint");

    op_r = 1'b1;
    op_x = 1'b0;
    addr = XLEN'(32'h0000_0ffc);
    size_m1 = 4'd3;
    #1;
    check(!fault, "four-byte load within the first TOR entry was denied");

    addr = XLEN'(32'h0000_0ffe);
    #1;
    check(fault, "load spanning two readable TOR entries was allowed");
    check(!fault_lo, "partial-entry data fault was incorrectly attributed to the low endpoint");

    if (`RAPT_PMP_GRANULARITY_LOG2 == 2) begin
      // Readable higher-priority NA4 only covers the high half.
      pmp_state.pmp_mode_tor='0;
      pmp_state.pmp_mode_na4[0]=1;
      pmp_state.pmp_raw_addr[0]='h400;
      pmp_state.pmp_mode_napot[1]=1;
      pmp_state.pmp_raw_addr[1]='1;
      pmp_state.pmp_napot_mask[1]='1;
      op_r=1;
      op_x=0;
      addr='hffc;
      size_m1=7;
      #1;
      check(fault, "higher-priority high-half partial match was ignored");
      // Entry entirely inside a request: neither endpoint belongs to it.
      addr='hffd;
      size_m1=7;
      #1;
      check(fault, "interior NA4 entry was ignored");
      pmp_state.pmp_mode_na4[0]=0;
      pmp_state.pmp_mode_tor[0]=1;
      // TOR entry zero starts at zero. Use entry 1 with entry 0 OFF as base.
      pmp_state.pmp_mode_tor[0]=0;
      pmp_state.pmp_mode_off[0]=1;
      pmp_state.pmp_mode_napot[1]=0;
      pmp_state.pmp_mode_tor[1]=1;
      pmp_state.pmp_raw_addr[1]='h401;
      pmp_state.pmp_mode_off[2]=0;
      pmp_state.pmp_mode_napot[2]=1;
      pmp_state.pmp_raw_addr[2]='1;
      pmp_state.pmp_napot_mask[2]='1;
      pmp_state.pmp_cfg_r[2]=1;
      #1;
      check(fault, "interior TOR entry was ignored");
      // Empty/reversed TOR must not claim overlapping bytes.
      pmp_state.pmp_raw_addr[1] = 'h3ff;
      #1;
      check(!fault, "empty TOR incorrectly matched an access");
      // NAPOT region [0x1000,0x1007] inside a sixteen-byte request.
      pmp_state.pmp_mode_tor[1]=0;
      pmp_state.pmp_mode_napot[1]=1;
      pmp_state.pmp_raw_addr[1]='h401;
      pmp_state.pmp_napot_mask[1]=1;
      addr='hffd;
      size_m1=15;
      #1;
      check(fault, "interior NAPOT entry was ignored");
      // A wrapping request can have both endpoints in TOR while crossing
      // its uncovered top-of-address-space gap.
      pmp_state.pmp_mode_off[0]=0;
      pmp_state.pmp_mode_tor[0]=1;
      pmp_state.pmp_raw_addr[0]='1;
      pmp_state.pmp_mode_tor[1]=0;
      pmp_state.pmp_mode_napot[1]=1;
      pmp_state.pmp_raw_addr[1]='1;
      pmp_state.pmp_napot_mask[1]='1;
      addr=(XLEN'(1)<<`RAPT_PADDR_BITS)-XLEN'(9);
      size_m1=15;
      #1;
      check(fault, "wrapping partial TOR match was allowed");
      pmp_state.pmp_mode_tor[0]=0;
      pmp_state.pmp_mode_off[0]=1;
      #1;
      check(!fault, "full-space NAPOT failed wrapped byte coverage");
      pmp_state.pmp_mode_off = '1;
      pmp_state.pmp_mode_tor = '0;
      pmp_state.pmp_mode_napot = '0;
      pmp_state.pmp_mode_na4 = '0;
      pmp_state.pmp_mode_off[0] = 0;
      pmp_state.pmp_mode_na4[0] = 1;
      pmp_state.pmp_raw_addr[0] = 'h400;
      priv = `RAPT_PRIV_M;
      addr = 'hffd;
      size_m1 = 7;
      #1;
      check(fault, "unlocked interior NA4 entry failed to fault in M-mode");
      check(!fault_lo, "interior NA4 fault was attributed to the low endpoint");
    end else begin
      // A higher-priority page covers only the high end of the request.
      pmp_state.pmp_mode_tor = '0;
      pmp_state.pmp_mode_napot = '0;
      pmp_state.pmp_mode_napot[0] = 1;
      pmp_state.pmp_raw_addr[0] = 'h5ff;
      pmp_state.pmp_napot_mask[0] = 'h3ff;
      pmp_state.pmp_mode_napot[1] = 1;
      pmp_state.pmp_raw_addr[1] = '1;
      pmp_state.pmp_napot_mask[1] = '1;
      addr = 'hffc;
      size_m1 = 7;
      #1;
      check(fault, "higher-priority high-page partial match was ignored");
      check(!fault_lo, "high-page partial match changed low endpoint permission");
      priv = `RAPT_PRIV_M;
      #1;
      check(fault, "unlocked partial page match failed to fault in M-mode");
      // Empty/reversed TOR must never claim the access.
      pmp_state.pmp_mode_napot[0] = 0;
      pmp_state.pmp_mode_tor[1] = 1;
      pmp_state.pmp_mode_napot[1] = 0;
      pmp_state.pmp_raw_addr[0] = 'h800;
      pmp_state.pmp_raw_addr[1] = 'h400;
      #1;
      check(!fault, "empty TOR matched an M-mode access");
      // Physical wrap crosses the top page excluded by a maximal TOR top.
      pmp_state.pmp_mode_tor[0] = 1;
      pmp_state.pmp_raw_addr[0] = '1;
      pmp_state.pmp_mode_tor[1] = 0;
      pmp_state.pmp_mode_napot[1] = 1;
      pmp_state.pmp_raw_addr[1] = '1;
      addr = (XLEN'(1) << `RAPT_PADDR_BITS) - XLEN'(9);
      size_m1 = 15;
      #1;
      check(fault, "wrapping partial TOR match was allowed");
      pmp_state.pmp_mode_tor[0] = 0;
      #1;
      check(!fault, "full-space NAPOT failed wrapped coverage");
    end
    $display("PASS: PMP endpoint-size boundary checks passed");
    $finish;
  end
endmodule

// ---- tb_pmp_page_uniform ----
// rapt_pmp_window_uniform may only claim uniformity when every word in
// [addr_word, addr_word + Words] has the same per-entry match vector. Random
// TOR/NA4/NAPOT configurations are placed around the probe address so region
// edges land inside, at and just outside the window.
module tb_pmp_page_uniform;
  localparam int X = `RAPT_XLEN;
  localparam int P = `RAPT_PADDR_BITS;
  localparam int A = P - 2;
  localparam int G = `RAPT_PMP_GRANULARITY_LOG2 - 2;
  localparam logic [A-1:0] LowMask = (A'(1) << G) - 1;
  localparam int N = `RAPT_PMP_NUM;
  pmp_state_if state ();
  logic [X-1:0] addr;
  logic uniform2, uniform4;
  rapt_pmp_window_uniform #(
      .XLEN(X),
      .Words(1023),
      .AlignedWindow(1'b1)
  ) dut2 (
      .addr(addr),
      .state(state),
      .uniform_o(uniform2)
  );
  rapt_pmp_window_uniform #(
      .XLEN(X),
      .Words(1023)
  ) dut4 (
      .addr(addr),
      .state(state),
      .uniform_o(uniform4)
  );

  int unsigned rng = 32'h57494e44;
  int uniform_cases[2], split_cases[2];
  function automatic int unsigned random_word();
    rng ^= rng << 13;
    rng ^= rng >> 17;
    rng ^= rng << 5;
    return rng;
  endfunction

  function automatic logic [N-1:0] entry_hits(input logic [A-1:0] word_addr);
    logic [A-1:0] lower;
    for (int e = 0; e < N; e++) begin
      lower = e == 0 ? '0 : state.pmp_raw_addr[e-1] & ~LowMask;
      entry_hits[e] = (state.pmp_mode_tor[e] && word_addr >= lower
                    && word_addr < (state.pmp_raw_addr[e] & ~LowMask))
          || (state.pmp_mode_na4[e] && word_addr == state.pmp_raw_addr[e])
          || (state.pmp_mode_napot[e] && (word_addr & ~state.pmp_napot_mask[e])
              == (state.pmp_raw_addr[e] & ~state.pmp_napot_mask[e]));
    end
  endfunction

  function automatic bit window_uniform(input logic [A-1:0] word_addr, input int words);
    for (int w = 1; w <= words; w++) begin
      if (word_addr + A'(w) < word_addr) return 0;
      if (entry_hits(word_addr + A'(w)) != entry_hits(word_addr)) return 0;
    end
    return 1;
  endfunction

  task automatic place_regions(input logic [A-1:0] center);
    logic [A-1:0] previous;
    previous = center - A'(random_word() % 24);
    for (int e = 0; e < N; e++) begin
      automatic int mode = int'(random_word() % 4);
      automatic int span = 1 + int'(random_word() % 6);
      automatic logic [A-1:0] raw = center + A'(int'(random_word() % 24) - 12);
      state.pmp_mode_off[e] = mode == 0 || (G != 0 && mode == 2);
      state.pmp_mode_tor[e] = mode == 1;
      state.pmp_mode_na4[e] = mode == 2 && G == 0;
      state.pmp_mode_napot[e] = mode == 3;
      if (mode == 1) begin
        // Mostly ascending TOR tops, with occasional empty ranges.
        raw = previous + A'(random_word() % 10);
        previous = raw;
      end
      state.pmp_raw_addr[e] = raw & ~LowMask;
      // NAPOT mask is the CSR-decoded run of trailing ones of pmpaddr.
      state.pmp_napot_mask[e] = (A'(1) << (span + G)) - A'(1);
      if (mode == 3)
        state.pmp_raw_addr[e] = (raw & ~state.pmp_napot_mask[e]) | (state.pmp_napot_mask[e] >> 1);
      state.pmp_cfg_r[e] = 1'(random_word());
      state.pmp_cfg_w[e] = 1'(random_word());
      state.pmp_cfg_x[e] = 1'(random_word());
      state.pmp_cfg_l[e] = 1'(random_word());
    end
  endtask

  initial begin
    for (int trial = 0; trial < 20000; trial++) begin
      automatic logic [A-1:0] word_addr = A'({random_word(), random_word()}) & ~A'(1023);
      if (trial % 97 == 0) word_addr = '1 & ~A'(1023);
      place_regions(word_addr + A'(random_word() % 2048));
      addr = X'({word_addr, 2'b0});
      #1;
      if (uniform2 != uniform4)
        $fatal(1, "aligned/generic page uniformity differs trial=%0d addr=%h", trial, addr);
      if (uniform2 && !window_uniform(word_addr, 1023))
        $fatal(1, "unsafe uniform page trial=%0d addr=%h", trial, addr);
      if (uniform2) uniform_cases[0]++;
      else split_cases[0]++;
      addr = addr + X'(4);
      #1;
      if (uniform2) $fatal(1, "aligned window accepted an unaligned base");
    end
    if (uniform_cases[0] < 1000 || (G == 0 && split_cases[0] < 1000))
      $fatal(1, "insufficient coverage");
    $display("PASS: PMP page uniform equivalence XLEN=%0d uniform=%0d split=%0d", X,
             uniform_cases[0], split_cases[0]);
    $finish;
  end
endmodule

// ---- tb_pmp_window_uniform ----
// rapt_pmp_window_uniform may only claim uniformity when every word in
// [addr_word, addr_word + Words] has the same per-entry match vector. Random
// TOR/NA4/NAPOT configurations are placed around the probe address so region
// edges land inside, at and just outside the window.
module tb_pmp_window_uniform;
  localparam int X = `RAPT_XLEN;
  localparam int P = `RAPT_PADDR_BITS;
  localparam int A = P - 2;
  localparam int G = `RAPT_PMP_GRANULARITY_LOG2 - 2;
  localparam logic [A-1:0] LowMask = (A'(1) << G) - 1;
  localparam int N = `RAPT_PMP_NUM;
  pmp_state_if state ();
  logic [X-1:0] addr;
  logic uniform2, uniform4;
  rapt_pmp_window_uniform #(
      .XLEN(X),
      .Words(2)
  ) dut2 (
      .addr(addr),
      .state(state),
      .uniform_o(uniform2)
  );
  rapt_pmp_window_uniform #(
      .XLEN(X),
      .Words(4)
  ) dut4 (
      .addr(addr),
      .state(state),
      .uniform_o(uniform4)
  );

  int unsigned rng = 32'h57494e44;
  int uniform_cases[2], split_cases[2];
  function automatic int unsigned random_word();
    rng ^= rng << 13;
    rng ^= rng >> 17;
    rng ^= rng << 5;
    return rng;
  endfunction

  function automatic logic [N-1:0] entry_hits(input logic [A-1:0] word_addr);
    logic [A-1:0] lower;
    for (int e = 0; e < N; e++) begin
      lower = e == 0 ? '0 : state.pmp_raw_addr[e-1] & ~LowMask;
      entry_hits[e] = (state.pmp_mode_tor[e] && word_addr >= lower
                    && word_addr < (state.pmp_raw_addr[e] & ~LowMask))
          || (state.pmp_mode_na4[e] && word_addr == state.pmp_raw_addr[e])
          || (state.pmp_mode_napot[e] && (word_addr & ~state.pmp_napot_mask[e])
              == (state.pmp_raw_addr[e] & ~state.pmp_napot_mask[e]));
    end
  endfunction

  function automatic bit window_uniform(input logic [A-1:0] word_addr, input int words);
    for (int w = 1; w <= words; w++) begin
      if (word_addr + A'(w) < word_addr) return 0;
      if (entry_hits(word_addr + A'(w)) != entry_hits(word_addr)) return 0;
    end
    return 1;
  endfunction

  task automatic place_regions(input logic [A-1:0] center);
    logic [A-1:0] previous;
    previous = center - A'(random_word() % 24);
    for (int e = 0; e < N; e++) begin
      automatic int mode = int'(random_word() % 4);
      automatic int span = 1 + int'(random_word() % 6);
      automatic logic [A-1:0] raw = center + A'(int'(random_word() % 24) - 12);
      state.pmp_mode_off[e] = mode == 0 || (G != 0 && mode == 2);
      state.pmp_mode_tor[e] = mode == 1;
      state.pmp_mode_na4[e] = mode == 2 && G == 0;
      state.pmp_mode_napot[e] = mode == 3;
      if (mode == 1) begin
        // Mostly ascending TOR tops, with occasional empty ranges.
        raw = previous + A'(random_word() % 10);
        previous = raw;
      end
      state.pmp_raw_addr[e] = raw & ~LowMask;
      // NAPOT mask is the CSR-decoded run of trailing ones of pmpaddr.
      state.pmp_napot_mask[e] = (A'(1) << (span + G)) - A'(1);
      if (mode == 3)
        state.pmp_raw_addr[e] = (raw & ~state.pmp_napot_mask[e]) | (state.pmp_napot_mask[e] >> 1);
      state.pmp_cfg_r[e] = 1'(random_word());
      state.pmp_cfg_w[e] = 1'(random_word());
      state.pmp_cfg_x[e] = 1'(random_word());
      state.pmp_cfg_l[e] = 1'(random_word());
    end
  endtask

  initial begin
    for (int trial = 0; trial < 200000; trial++) begin
      automatic logic [A-1:0] center = A'(random_word()) & ~LowMask;
      automatic logic [A-1:0] word_addr = center + A'(int'(random_word() % 16) - 8);
      if (trial % 97 == 0) word_addr = '1 - A'(random_word() % 6);
      place_regions(center);
      addr = X'({word_addr, 2'(random_word())});
      #1;
      for (int k = 0; k < 2; k++) begin
        automatic int words = k == 0 ? 2 : 4;
        automatic bit claimed = k == 0 ? uniform2 : uniform4;
        automatic bit actual = window_uniform(word_addr, words);
        if (claimed && !actual)
          $fatal(
              1, "trial %0d: window of %0d words at %h claimed uniform", trial, words, word_addr
          );
        if (claimed) uniform_cases[k]++;
        if (!actual) split_cases[k]++;
      end
    end
    if (uniform_cases[0] < 1000 || uniform_cases[1] < 1000 || split_cases[1] < 1000)
      $fatal(
          1,
          "coverage too low: uniform %0d/%0d split %0d",
          uniform_cases[0],
          uniform_cases[1],
          split_cases[1]
      );
    $display("PASS: PMP lookahead window uniformity XLEN=%0d uniform=%0d/%0d split=%0d/%0d", X,
             uniform_cases[0], uniform_cases[1], split_cases[0], split_cases[1]);
    $finish;
  end
endmodule
