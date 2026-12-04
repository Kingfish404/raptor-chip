`include "rapt.svh"
`include "rapt_bpu_dirp_if.svh"

// TAGE direction predictor: bimodal base + 3 tagged tables with geometric
// history lengths. Replaces the gshare PHT for branch direction prediction.
//
// Reference: ChampSim/gem5-style TAGE (Seznec & Michaud, JILP 2006) scaled
// down to the default config budget (~6 kbit). Parameters are loosely
// aligned with `sim/gsim/dse-config.json` branch_predictor.tage section,
// scaled down from gem5's reference (5 tables, 9/8/8/8/8 log sizes).
//
// Entry per tagged table: { tag, ctr (signed 3-bit), u (1-bit) }.
// Provider = longest-history tagged table whose tag matches; else bimodal.
// Allocation: on mispredict, allocate an entry in a longer-history table
// with u==0 starting from the next-longer table; if none available within
// the search window, decrement u of all candidates (graceful aging).
//
// Folded history: combinationally XOR the GHR into IDX_LEN / TAG_LEN bits.
// For a 64-bit GHR this collapses to <=6 levels of XOR, which fits in the
// existing single-cycle prediction window.
module rapt_bpu_tage #(
    parameter int XLEN    = `RAPT_XLEN,
    parameter int GHR_LEN = 64,
    parameter int PHR_LEN = 8,
    // DEPTH: unified DIRP knob (bimodal/gshare PHT size). TAGE ignores it
    // and sizes its own bimodal base via BIM_LEN; declared so all DIRP
    // flavors share a single instantiation signature in rapt_bpu.sv.
    /* verilator lint_off UNUSEDPARAM */
    parameter int DEPTH   = `RAPT_PHT_SIZE,
    /* verilator lint_on UNUSEDPARAM */
    parameter int BIM_LEN = `RAPT_TAGE_BIM_BITS,
    parameter int IDX_LEN = `RAPT_TAGE_INDEX_BITS,
    parameter bit AuxRead = 1'b1,
    // Nonzero: aux_pc is the fetch-block PC and every candidate halfword
    // position 1..AuxPositions is looked up; the late decoded aux_position
    // selects the direction instead of steering a table address.
    parameter int AuxPositions = 0,
    parameter bit PcIsolation = (`RAPT_BPU_PC_ISOLATION != 0)
) (
    `RAPT_BPU_DIRP_PORTS,
    input logic [`RAPT_PC_BITS_OF(XLEN)-1:0] aux_pc,
    input logic [3:0] aux_position,
    input logic [3:0] request_aux_position,
    input logic [GHR_LEN-1:0] aux_ghr,
    input logic [PHR_LEN-1:0] aux_phr,
    output logic aux_taken,
    output logic request_aux_taken
);
  localparam int PcW = `RAPT_PC_BITS_OF(XLEN);
  /* verilator lint_off UNUSEDSIGNAL */
  /* verilator lint_off UNUSEDPARAM */
  // Synchronous prediction read: address+GHR registered on `ren`; output
  // valid on the next cycle, combinational on the registered state.
  // Commit-time update (one branch per cycle).
  // ---------------- Parameters ----------------
  localparam int BimSize = 1 << BIM_LEN;  // 256
  localparam int TabSize = 1 << IDX_LEN;  // 128

  // Tagged tables: hash widths, stored tag widths (with optional un-hashed
  // pc[PcW-1] MSB for User/Kernel isolation), and geometric history lengths.
  localparam int HashTagLen1 = 7;
  localparam int HashTagLen2 = 7;
  localparam int HashTagLen3 = 8;
  localparam int TagLen1 = HashTagLen1 + int'(PcIsolation);
  localparam int TagLen2 = HashTagLen2 + int'(PcIsolation);
  localparam int TagLen3 = HashTagLen3 + int'(PcIsolation);
  localparam int ReadPcMsb = BIM_LEN > IDX_LEN + HashTagLen3 ? BIM_LEN : IDX_LEN + HashTagLen3;
  localparam int Hist1 = 5;
  localparam int Hist2 = 18;
  localparam int Hist3 = 64;

  // Signed 3-bit direction counter: range [-4, 3], taken iff ctr >= 0.
  localparam int CtrBits = 3;
  localparam logic signed [CtrBits-1:0] CtrMax = 3'sd3;
  localparam logic signed [CtrBits-1:0] CtrMin = -3'sd4;
  localparam logic signed [CtrBits-1:0] CtrInitT = 3'sd0;  // weakly taken
  localparam logic signed [CtrBits-1:0] CtrInitN = -3'sd1;  // weakly not-taken

  // u-bit graceful aging period: clear u every 2^15=32768 update events so
  // useful long-history entries survive across recurrent outer loops.
  localparam int UResetLog = 15;

  // use_alt_on_na: when the longest matching tagged-table provider has a
  // weakly-correct counter (|ctr| <= WEAK_THR), fall back to the alt-pred
  // (next-shorter tagged hit, else bimodal). UseAltBits is a signed
  // confidence counter; positive means "trust alt over provider for weak".
  localparam int UseAltBits = 4;
  localparam logic signed [UseAltBits-1:0] UseAltMax = 4'sd7;
  localparam logic signed [UseAltBits-1:0] UseAltMin = -4'sd8;

  // ---------------- Storage ----------------
  // Bimodal base (2-bit saturating counter; MSB = taken)
  logic [1:0] bim_data[BimSize];
  // Valid and useful bits need a bulk clear (reset, fence, u aging). They
  // live in grouped LUTRAM words with one flop per group instead of one flop
  // per entry; each consumer below has its own read port.
  localparam int AuxPorts = AuxPositions > 0 ? AuxPositions : 1;
  localparam int AuxPortBits = AuxPorts > 1 ? $clog2(AuxPorts) : 1;
  localparam int ValidReads = 2 + AuxPorts;
  logic bim_valid_rd, bim_valid_aux[AuxPorts], bim_valid_up;
  logic t1_valid_rd, t1_valid_aux[AuxPorts], t1_valid_up, t1_u_up;
  logic t1_u_read[ValidReads];
  logic t2_valid_rd, t2_valid_aux[AuxPorts], t2_valid_up, t2_u_up;
  logic t2_u_read[ValidReads];
  logic t3_valid_rd, t3_valid_aux[AuxPorts], t3_valid_up, t3_u_up;
  logic t3_u_read[ValidReads];
  logic [BIM_LEN-1:0] aux_bim_index[AuxPorts];
  logic [IDX_LEN-1:0] aux_t1_index[AuxPorts], aux_t2_index[AuxPorts], aux_t3_index[AuxPorts];

  // Tagged table 1
  logic [TagLen1-1:0] t1_tag  [TabSize];
  logic signed [CtrBits-1:0] t1_ctr  [TabSize];

  // Tagged table 2
  logic [TagLen2-1:0] t2_tag  [TabSize];
  logic signed [CtrBits-1:0] t2_ctr  [TabSize];

  // Tagged table 3
  logic [TagLen3-1:0] t3_tag  [TabSize];
  logic signed [CtrBits-1:0] t3_ctr  [TabSize];

  // ---------------- Folded-history helpers ----------------
  // Combinationally fold the low `HIST` bits of `ghr` into `W` bits via XOR,
  // with Seznec dual-CSR tag folding (W and W-1) to avoid periodic loop
  // self-cancellation and simultaneous index/tag collisions.
  function automatic logic [IDX_LEN-1:0] fold_h1_idx(input logic [GHR_LEN-1:0] g);
    logic [IDX_LEN-1:0] r;
    r = '0;
    for (int i = 0; i < Hist1; i++) begin
      r[i%IDX_LEN] = r[i%IDX_LEN] ^ g[i];
      r[(i+4)%IDX_LEN] = r[(i+4)%IDX_LEN] ^ g[i];
    end
    return r;
  endfunction
  function automatic logic [HashTagLen1-1:0] fold_h1_tag(input logic [GHR_LEN-1:0] g);
    logic [HashTagLen1-1:0] csr1;
    logic [HashTagLen1-2:0] csr2;
    csr1 = '0;
    csr2 = '0;
    for (int i = 0; i < Hist1; i++) begin
      csr1[i%HashTagLen1] = csr1[i%HashTagLen1] ^ g[i];
      csr2[i%(HashTagLen1-1)] = csr2[i%(HashTagLen1-1)] ^ g[i];
    end
    return csr1 ^ {csr2, 1'b0};
  endfunction
  function automatic logic [IDX_LEN-1:0] fold_h2_idx(input logic [GHR_LEN-1:0] g);
    logic [IDX_LEN-1:0] r;
    r = '0;
    for (int i = 0; i < Hist2; i++) r[i%IDX_LEN] = r[i%IDX_LEN] ^ g[i];
    return r;
  endfunction
  function automatic logic [HashTagLen2-1:0] fold_h2_tag(input logic [GHR_LEN-1:0] g);
    logic [HashTagLen2-1:0] csr1;
    logic [HashTagLen2-2:0] csr2;
    csr1 = '0;
    csr2 = '0;
    for (int i = 0; i < Hist2; i++) begin
      csr1[i%HashTagLen2] = csr1[i%HashTagLen2] ^ g[i];
      csr2[i%(HashTagLen2-1)] = csr2[i%(HashTagLen2-1)] ^ g[i];
    end
    return csr1 ^ {csr2, 1'b0};
  endfunction
  function automatic logic [IDX_LEN-1:0] fold_h3_idx(input logic [GHR_LEN-1:0] g);
    logic [IDX_LEN-1:0] r;
    r = '0;
    for (int i = 0; i < Hist3; i++) r[i%IDX_LEN] = r[i%IDX_LEN] ^ g[i];
    return r;
  endfunction
  function automatic logic [HashTagLen3-1:0] fold_h3_tag(input logic [GHR_LEN-1:0] g);
    logic [HashTagLen3-1:0] csr1;
    logic [HashTagLen3-2:0] csr2;
    csr1 = '0;
    csr2 = '0;
    for (int i = 0; i < Hist3; i++) begin
      csr1[i%HashTagLen3] = csr1[i%HashTagLen3] ^ g[i];
      csr2[i%(HashTagLen3-1)] = csr2[i%(HashTagLen3-1)] ^ g[i];
    end
    return csr1 ^ {csr2, 1'b0};
  endfunction

  // Path-history fold: XOR the PHR bits into a width-W vector. Cheap (<= 8
  // XOR levels). Mixed into both idx and tag of every tagged table.
  function automatic logic [IDX_LEN-1:0] fold_phr_idx(input logic [PHR_LEN-1:0] p);
    logic [IDX_LEN-1:0] r;
    r = '0;
    for (int i = 0; i < PHR_LEN; i++) begin
      r[i%IDX_LEN] = r[i%IDX_LEN] ^ p[i];
      r[(i+5)%IDX_LEN] = r[(i+5)%IDX_LEN] ^ p[i];
    end
    return r;
  endfunction
  function automatic logic [HashTagLen1-1:0] fold_phr_t1_tag(input logic [PHR_LEN-1:0] p);
    logic [HashTagLen1-1:0] r;
    r = '0;
    for (int i = 0; i < PHR_LEN; i++) r[i%HashTagLen1] = r[i%HashTagLen1] ^ p[i];
    return r;
  endfunction
  function automatic logic [HashTagLen2-1:0] fold_phr_t2_tag(input logic [PHR_LEN-1:0] p);
    logic [HashTagLen2-1:0] r;
    r = '0;
    for (int i = 0; i < PHR_LEN; i++) r[i%HashTagLen2] = r[i%HashTagLen2] ^ p[i];
    return r;
  endfunction
  function automatic logic [HashTagLen3-1:0] fold_phr_t3_tag(input logic [PHR_LEN-1:0] p);
    logic [HashTagLen3-1:0] r;
    r = '0;
    for (int i = 0; i < PHR_LEN; i++) r[i%HashTagLen3] = r[i%HashTagLen3] ^ p[i];
    return r;
  endfunction

  // ---------------- Index/Tag derivation ----------------
  // Fold the high PC bits already sampled for the tagged tables. Prediction
  // and retirement use the same bits even when the full PC is available.
  // Mix the virtual page number into the halfword index. When PcIsolation is
  // enabled, pc[PcW-1] hard-partitions bimodal MSB and occupies the un-hashed
  // MSB of T1/T2/T3 tags so GHR/PHR flips can never forge cross-domain hits.
  localparam int PageOffsetBits = 12;
  function automatic logic [BIM_LEN-1:0] bim_idx(input logic [PcW-1:0] pc);
    automatic logic [BIM_LEN-1:0] mixed;
    mixed = pc[BIM_LEN:1] ^ BIM_LEN'(pc[ReadPcMsb:1] >> (PageOffsetBits - 1));
    if (PcIsolation && BIM_LEN > 1) return {pc[PcW-1], mixed[BIM_LEN-2:0]};
    return mixed;
  endfunction
  // Tagged: idx = PC_low(IDX_LEN) XOR folded_ghr XOR folded_phr
  function automatic logic [IDX_LEN-1:0] t1_idx(
      input logic [PcW-1:0] pc, input logic [GHR_LEN-1:0] g, input logic [PHR_LEN-1:0] p);
    return pc[IDX_LEN-1+1:1] ^ fold_h1_idx(g) ^ fold_phr_idx(p);
  endfunction
  function automatic logic [TagLen1-1:0] t1_tag_of(
      input logic [PcW-1:0] pc, input logic [GHR_LEN-1:0] g, input logic [PHR_LEN-1:0] p);
    automatic logic [HashTagLen1-1:0] hash_tag;
    hash_tag = pc[IDX_LEN+HashTagLen1:IDX_LEN+1] ^ fold_h1_tag(g) ^ fold_phr_t1_tag(p);
    if (PcIsolation) return TagLen1'({pc[PcW-1], hash_tag});
    return TagLen1'(hash_tag);
  endfunction
  function automatic logic [IDX_LEN-1:0] t2_idx(
      input logic [PcW-1:0] pc, input logic [GHR_LEN-1:0] g, input logic [PHR_LEN-1:0] p);
    return pc[IDX_LEN-1+1:1] ^ fold_h2_idx(g) ^ fold_phr_idx(p);
  endfunction
  function automatic logic [TagLen2-1:0] t2_tag_of(
      input logic [PcW-1:0] pc, input logic [GHR_LEN-1:0] g, input logic [PHR_LEN-1:0] p);
    automatic logic [HashTagLen2-1:0] hash_tag;
    hash_tag = pc[IDX_LEN+HashTagLen2:IDX_LEN+1] ^ fold_h2_tag(g) ^ fold_phr_t2_tag(p);
    if (PcIsolation) return TagLen2'({pc[PcW-1], hash_tag});
    return TagLen2'(hash_tag);
  endfunction
  function automatic logic [IDX_LEN-1:0] t3_idx(
      input logic [PcW-1:0] pc, input logic [GHR_LEN-1:0] g, input logic [PHR_LEN-1:0] p);
    return pc[IDX_LEN-1+1:1] ^ fold_h3_idx(g) ^ fold_phr_idx(p);
  endfunction
  function automatic logic [TagLen3-1:0] t3_tag_of(
      input logic [PcW-1:0] pc, input logic [GHR_LEN-1:0] g, input logic [PHR_LEN-1:0] p);
    automatic logic [HashTagLen3-1:0] hash_tag;
    hash_tag = pc[IDX_LEN+HashTagLen3:IDX_LEN+1] ^ fold_h3_tag(g) ^ fold_phr_t3_tag(p);
    if (PcIsolation) return TagLen3'({pc[PcW-1], hash_tag});
    return TagLen3'(hash_tag);
  endfunction

  // ---------------- Read path (synchronous) ----------------
  // Register raddr / r_ghr / r_phr on `ren`, then read combinationally next
  // cycle.
  // Only these PC bits participate in the base index or any tagged hash, plus
  // r_pc_hi_q (raddr[PcW-1]) for explicit User/Kernel domain isolation.
  logic [ReadPcMsb:1] r_pc_bits_q;
  logic r_pc_hi_q;
  logic [PcW-1:0] r_pc_q;
  always_comb begin
    r_pc_q = PcW'({r_pc_bits_q, 1'b0});
    if (PcIsolation) r_pc_q[PcW-1] = r_pc_hi_q;
  end
  if (ReadPcMsb >= PcW) begin : g_invalid_read_pc_width
    $error("TAGE PC hash exceeds XLEN");
  end
  logic [GHR_LEN-1:0] r_ghr_q;
  logic [PHR_LEN-1:0] r_phr_q;

  always_ff @(posedge clock) begin
    if (reset || init) begin
      r_pc_bits_q <= '0;
      r_pc_hi_q <= 1'b0;
      r_ghr_q <= '0;
      r_phr_q <= '0;
    end else if (ren) begin
      r_pc_bits_q <= raddr[ReadPcMsb:1];
      r_pc_hi_q <= raddr[PcW-1];
      r_ghr_q <= r_ghr;
      r_phr_q <= r_phr;
    end
  end

  // Combinational prediction from registered state
  logic [BIM_LEN-1:0] rd_bim_idx;
  logic [IDX_LEN-1:0] rd_t1_idx, rd_t2_idx, rd_t3_idx;
  logic [TagLen1-1:0] rd_t1_tag;
  logic [TagLen2-1:0] rd_t2_tag;
  logic [TagLen3-1:0] rd_t3_tag;
  logic hit1, hit2, hit3;
  logic bim_taken, t1_taken, t2_taken, t3_taken;

  assign rd_bim_idx = bim_idx(r_pc_q);
  assign rd_t1_idx = t1_idx(r_pc_q, r_ghr_q, r_phr_q);
  assign rd_t2_idx = t2_idx(r_pc_q, r_ghr_q, r_phr_q);
  assign rd_t3_idx = t3_idx(r_pc_q, r_ghr_q, r_phr_q);
  assign rd_t1_tag = t1_tag_of(r_pc_q, r_ghr_q, r_phr_q);
  assign rd_t2_tag = t2_tag_of(r_pc_q, r_ghr_q, r_phr_q);
  assign rd_t3_tag = t3_tag_of(r_pc_q, r_ghr_q, r_phr_q);

  assign hit1 = t1_valid_rd && (t1_tag[rd_t1_idx] == rd_t1_tag);
  assign hit2 = t2_valid_rd && (t2_tag[rd_t2_idx] == rd_t2_tag);
  assign hit3 = t3_valid_rd && (t3_tag[rd_t3_idx] == rd_t3_tag);

  assign bim_taken = bim_valid_rd && bim_data[rd_bim_idx][1];
  assign t1_taken = ~t1_ctr[rd_t1_idx][CtrBits-1];  // sign bit 0 => >=0 => taken
  assign t2_taken = ~t2_ctr[rd_t2_idx][CtrBits-1];
  assign t3_taken = ~t3_ctr[rd_t3_idx][CtrBits-1];

  // Provider = longest matching table; else bimodal.
  // use_alt_on_na: when provider ctr is weakly correct (|ctr| <= 1, i.e. ctr
  // is 0 or -1 with 3-bit signed encoding) and the global confidence counter
  // says alt has historically been better, return alt-pred.
  logic                         provider_weak;
  logic                         provider_pred;
  logic                         alt_pred;
  logic signed [   CtrBits-1:0] prov_ctr;
  logic signed [UseAltBits-1:0] use_alt_ctr;

  always_comb begin : provider_select
    if (hit3) begin
      prov_ctr      = t3_ctr[rd_t3_idx];
      provider_pred = t3_taken;
      alt_pred      = hit2 ? t2_taken : hit1 ? t1_taken : bim_taken;
    end else if (hit2) begin
      prov_ctr      = t2_ctr[rd_t2_idx];
      provider_pred = t2_taken;
      alt_pred      = hit1 ? t1_taken : bim_taken;
    end else if (hit1) begin
      prov_ctr      = t1_ctr[rd_t1_idx];
      provider_pred = t1_taken;
      alt_pred      = bim_taken;
    end else begin
      prov_ctr      = '0;
      provider_pred = bim_taken;
      alt_pred      = bim_taken;
    end
  end
  // "Weak" = ctr in {-1, 0}. With CtrBits=3 signed, those are the two
  // values closest to the decision boundary (sign bit flip).
  assign provider_weak = (prov_ctr == 3'sd0) || (prov_ctr == -3'sd1);

  logic any_tagged_hit;
  assign any_tagged_hit = hit1 || hit2 || hit3;
  wire provider_useful = hit3 ? t3_u_read[0] : hit2 ? t2_u_read[0] : t1_u_read[0];
  assign rd_taken = (any_tagged_hit && !provider_useful && provider_weak && (use_alt_ctr >= 0))
                  ? alt_pred : provider_pred;

  if (AuxRead) begin : g_auxiliary_read
    logic port_taken[AuxPorts], saved_taken[AuxPorts];
    // The primary request already carries the predicted packet PC and its
    // post-event history. Prepare each positional PC on that edge and use
    // the existing registered query history. No translation, hit, instruction
    // boundary or packet-valid decision enters the auxiliary RAM addresses.
    // When the query runs ahead, retain the held packet's first result.
    // Only hashed PC bits distinguish predictions. Upper-PC aliases have
    // identical table addresses; IFU's full-PC check still owns acceptance.
    wire aux_query_match = (r_pc_bits_q == aux_pc[ReadPcMsb:1])
        && (!PcIsolation || (r_pc_hi_q == aux_pc[PcW-1]));
    if (AuxPositions > 0) begin : g_saved_query
      // The IFU checks the full PC; this port only identifies table aliases.
      wire unused_aux_pc_bits = ^aux_pc;
      always_ff @(posedge clock) begin
        if (aux_query_match) saved_taken <= port_taken;
        if (reset || init) saved_taken <= '{default: 1'b0};
      end
    end else begin : g_no_saved_query
      assign saved_taken = port_taken;
    end
    for (genvar k = 0; k < AuxPorts; k++) begin : g_port
      wire [PcW-1:0] port_pc;
      wire [GHR_LEN-1:0] port_ghr = AuxPositions > 0 ? r_ghr_q : aux_ghr;
      wire [PHR_LEN-1:0] port_phr = AuxPositions > 0 ? r_phr_q : aux_phr;
      if (AuxPositions > 0) begin : g_query_pc
        logic [ReadPcMsb:1] pc_bits_q;
        logic [PcW-1:0] query_port_pc;
        wire [ReadPcMsb:0] next_pc = {raddr[ReadPcMsb:1], 1'b0}
            + (ReadPcMsb + 1)'(2 * (k + 1));
        always_ff @(posedge clock) begin
          if (ren) pc_bits_q <= next_pc[ReadPcMsb:1];
          if (reset || init) pc_bits_q <= ReadPcMsb'(k + 1);
        end
        always_comb begin
          query_port_pc = PcW'({pc_bits_q, 1'b0});
          if (PcIsolation) query_port_pc[PcW-1] = r_pc_hi_q;
        end
        assign port_pc = query_port_pc;
      end else begin : g_response_pc
        assign port_pc = aux_pc;
      end
      // A packet contains at most one conditional branch. The auxiliary
      // position uses the pre-packet fetch history and the same trained tables.
      logic [BIM_LEN-1:0] aux_rd_bim_idx;
      logic [IDX_LEN-1:0] aux_rd_t1_idx, aux_rd_t2_idx, aux_rd_t3_idx;
      logic [TagLen1-1:0] aux_rd_t1_tag;
      logic [TagLen2-1:0] aux_rd_t2_tag;
      logic [TagLen3-1:0] aux_rd_t3_tag;
      logic aux_hit1, aux_hit2, aux_hit3;
      logic aux_bim_taken, aux_t1_taken, aux_t2_taken, aux_t3_taken;

      assign aux_rd_bim_idx = bim_idx(port_pc);
      assign aux_rd_t1_idx = t1_idx(port_pc, port_ghr, port_phr);
      assign aux_rd_t2_idx = t2_idx(port_pc, port_ghr, port_phr);
      assign aux_rd_t3_idx = t3_idx(port_pc, port_ghr, port_phr);
      assign aux_rd_t1_tag = t1_tag_of(port_pc, port_ghr, port_phr);
      assign aux_rd_t2_tag = t2_tag_of(port_pc, port_ghr, port_phr);
      assign aux_rd_t3_tag = t3_tag_of(port_pc, port_ghr, port_phr);
      assign aux_bim_index[k] = aux_rd_bim_idx;
      assign aux_t1_index[k] = aux_rd_t1_idx;
      assign aux_t2_index[k] = aux_rd_t2_idx;
      assign aux_t3_index[k] = aux_rd_t3_idx;

      assign aux_hit1 = t1_valid_aux[k] && (t1_tag[aux_rd_t1_idx] == aux_rd_t1_tag);
      assign aux_hit2 = t2_valid_aux[k] && (t2_tag[aux_rd_t2_idx] == aux_rd_t2_tag);
      assign aux_hit3 = t3_valid_aux[k] && (t3_tag[aux_rd_t3_idx] == aux_rd_t3_tag);

      assign aux_bim_taken = bim_valid_aux[k] && bim_data[aux_rd_bim_idx][1];
      assign aux_t1_taken = ~t1_ctr[aux_rd_t1_idx][CtrBits-1];  // sign bit 0 => >=0 => taken
      assign aux_t2_taken = ~t2_ctr[aux_rd_t2_idx][CtrBits-1];
      assign aux_t3_taken = ~t3_ctr[aux_rd_t3_idx][CtrBits-1];

      // Provider = longest matching table; else bimodal.
      // use_alt_on_na: when provider ctr is weakly correct (|ctr| <= 1, i.e. ctr
      // is 0 or -1 with 3-bit signed encoding) and the global confidence counter
      // says alt has historically been better, return alt-pred.
      logic                         aux_provider_weak;
      logic                         aux_provider_pred;
      logic                         aux_alt_pred;
      logic signed [   CtrBits-1:0] aux_prov_ctr;

      always_comb begin : aux_provider_select
        if (aux_hit3) begin
          aux_prov_ctr      = t3_ctr[aux_rd_t3_idx];
          aux_provider_pred = aux_t3_taken;
          aux_alt_pred      = aux_hit2 ? aux_t2_taken : aux_hit1 ? aux_t1_taken : aux_bim_taken;
        end else if (aux_hit2) begin
          aux_prov_ctr      = t2_ctr[aux_rd_t2_idx];
          aux_provider_pred = aux_t2_taken;
          aux_alt_pred      = aux_hit1 ? aux_t1_taken : aux_bim_taken;
        end else if (aux_hit1) begin
          aux_prov_ctr      = t1_ctr[aux_rd_t1_idx];
          aux_provider_pred = aux_t1_taken;
          aux_alt_pred      = aux_bim_taken;
        end else begin
          aux_prov_ctr      = '0;
          aux_provider_pred = aux_bim_taken;
          aux_alt_pred      = aux_bim_taken;
        end
      end
      // "Weak" = ctr in {-1, 0}. With CtrBits=3 signed, those are the two
      // values closest to the decision boundary (sign bit flip).
      wire aux_useful = aux_hit3 ? t3_u_read[k+1] : aux_hit2 ? t2_u_read[k+1] : t1_u_read[k+1];
      assign aux_provider_weak = !aux_useful && ( (aux_prov_ctr == 3'sd0) || (aux_prov_ctr == -3'sd1));

      logic aux_any_tagged_hit;
      assign aux_any_tagged_hit = aux_hit1 || aux_hit2 || aux_hit3;
      assign port_taken[k] = (aux_any_tagged_hit && aux_provider_weak && (use_alt_ctr >= 0))
                    ? aux_alt_pred : aux_provider_pred;
    end
    logic selected_taken[AuxPorts];
    for (genvar k = 0; k < AuxPorts; k++) begin : g_select_query
      assign selected_taken[k] = AuxPositions > 0 && !aux_query_match
          ? saved_taken[k] : port_taken[k];
    end
    assign request_aux_taken = AuxPositions > 0 && int'(request_aux_position) < AuxPorts
        ? selected_taken[AuxPortBits'(request_aux_position)] : selected_taken[0];
    assign aux_taken = AuxPositions > 0 && int'(aux_position) < AuxPorts
        ? selected_taken[AuxPortBits'(aux_position)] : selected_taken[0];
  end else begin : g_no_auxiliary_read
    assign aux_taken = 1'b0;
    assign request_aux_taken = 1'b0;
    for (genvar k = 0; k < AuxPorts; k++) begin : g_port
      assign aux_bim_index[k] = '0;
      assign aux_t1_index[k] = '0;
      assign aux_t2_index[k] = '0;
      assign aux_t3_index[k] = '0;
    end
  end
  // ---------------- Update path (commit) ----------------
  logic [BIM_LEN-1:0] up_bim_idx;
  logic [IDX_LEN-1:0] up_t1_idx, up_t2_idx, up_t3_idx;
  logic [TagLen1-1:0] up_t1_tag;
  logic [TagLen2-1:0] up_t2_tag;
  logic [TagLen3-1:0] up_t3_tag;
  logic up_hit1, up_hit2, up_hit3;
  logic [1:0] up_provider;  // 0=bim, 1=t1, 2=t2, 3=t3 (provider rank)

  assign up_bim_idx = bim_idx(update_pc);
  assign up_t1_idx = t1_idx(update_pc, update_ghr, update_phr);
  assign up_t2_idx = t2_idx(update_pc, update_ghr, update_phr);
  assign up_t3_idx = t3_idx(update_pc, update_ghr, update_phr);
  assign up_t1_tag = t1_tag_of(update_pc, update_ghr, update_phr);
  assign up_t2_tag = t2_tag_of(update_pc, update_ghr, update_phr);
  assign up_t3_tag = t3_tag_of(update_pc, update_ghr, update_phr);

  assign up_hit1 = t1_valid_up && (t1_tag[up_t1_idx] == up_t1_tag);
  assign up_hit2 = t2_valid_up && (t2_tag[up_t2_idx] == up_t2_tag);
  assign up_hit3 = t3_valid_up && (t3_tag[up_t3_idx] == up_t3_tag);

  assign up_provider = up_hit3 ? 2'd3 : up_hit2 ? 2'd2 : up_hit1 ? 2'd1 : 2'd0;

  // Provider / alt predictions at update side (re-derived; latency-free since
  // it's just XOR + array read with the registered commit signals).
  logic                      up_provider_taken;
  logic                      up_alt_taken;
  logic signed [CtrBits-1:0] up_prov_ctr;
  logic                      up_provider_weak;
  always_comb begin : up_provider_select
    if (up_hit3) begin
      up_prov_ctr = t3_ctr[up_t3_idx];
      up_provider_taken = ~t3_ctr[up_t3_idx][CtrBits-1];
      up_alt_taken      = up_hit2 ? ~t2_ctr[up_t2_idx][CtrBits-1]
                        : up_hit1 ? ~t1_ctr[up_t1_idx][CtrBits-1]
                                  : bim_taken_at_update();
    end else if (up_hit2) begin
      up_prov_ctr       = t2_ctr[up_t2_idx];
      up_provider_taken = ~t2_ctr[up_t2_idx][CtrBits-1];
      up_alt_taken      = up_hit1 ? ~t1_ctr[up_t1_idx][CtrBits-1] : bim_taken_at_update();
    end else if (up_hit1) begin
      up_prov_ctr       = t1_ctr[up_t1_idx];
      up_provider_taken = ~t1_ctr[up_t1_idx][CtrBits-1];
      up_alt_taken      = bim_taken_at_update();
    end else begin
      up_prov_ctr       = '0;
      up_provider_taken = bim_taken_at_update();
      up_alt_taken      = bim_taken_at_update();
    end
  end
  assign up_provider_weak = (up_prov_ctr == 3'sd0) || (up_prov_ctr == -3'sd1);

  wire up_provider_useful = up_hit3 ? t3_u_up : up_hit2 ? t2_u_up : t1_u_up;

  // u-bit aging counter (graceful aging fires periodically AND when allocation
  // fails). Use the unused low bits as a free-running counter.
  logic [UResetLog:0] u_age_cnt;
  logic               u_clear_pulse;
  logic               tables_warm;
  assign u_clear_pulse = u_age_cnt[UResetLog];

  // Saturating update helper for signed counters
  function automatic logic signed [CtrBits-1:0] ctr_update(input logic signed [CtrBits-1:0] c,
                                                           input logic taken);
    if (taken) return (c == CtrMax) ? CtrMax : c + 1;
    else return (c == CtrMin) ? CtrMin : c - 1;
  endfunction

  // Bimodal saturating counter
  function automatic logic [1:0] bim_update(input logic [1:0] c, input logic taken);
    if (taken) return (c == 2'b11) ? 2'b11 : c + 1;
    else return (c == 2'b00) ? 2'b00 : c - 1;
  endfunction

  // Allocation candidates: tables with rank > provider that have u==0.
  // Try smallest-rank candidate first (a common simplification of TAGE
  // policy: ideally random, but smallest-rank works well empirically).
  logic alloc_t1_ok, alloc_t2_ok, alloc_t3_ok;
  logic do_alloc;
  assign alloc_t1_ok = (up_provider < 2'd1) && (t1_u_up == 1'b0);
  assign alloc_t2_ok = (up_provider < 2'd2) && (t2_u_up == 1'b0);
  assign alloc_t3_ok = (up_provider < 2'd3) && (t3_u_up == 1'b0);
  assign do_alloc    = update_en && update_mispred;

  // Keep each table payload on one unreset write port. Valid bits supply
  // reset semantics; allocation initializes a tag/counter before it is read.
  // Skip the shortest candidate 1-in-4 times when a longer table is also free.
  logic alloc_t1, alloc_t2, alloc_t3;
  wire alloc_skip_first = u_age_cnt[1:0] == 2'b11;
  assign alloc_t1 = do_alloc && alloc_t1_ok && !(alloc_skip_first && (alloc_t2_ok || alloc_t3_ok));
  assign alloc_t2 = do_alloc && alloc_t2_ok && !alloc_t1
      && !(!alloc_t1_ok && alloc_skip_first && alloc_t3_ok);
  assign alloc_t3 = do_alloc && alloc_t3_ok && !alloc_t1 && !alloc_t2;
  always_ff @(posedge clock) begin
    if (!(reset || init) && update_en) begin
      bim_data[up_bim_idx] <= bim_update(bim_valid_up ? bim_data[up_bim_idx] : 2'b01, update_taken);
      if (alloc_t1) t1_tag[up_t1_idx] <= up_t1_tag;
      // During cold fill, train all matching counters to seed the alternates.
      // After the first useful-bit aging sweep, preserve shorter histories
      // when a more specific tagged table provides the prediction.
      if (alloc_t1 || (up_hit1 && !tables_warm) || up_provider == 2'd1)
        t1_ctr[up_t1_idx] <= alloc_t1 ? (update_taken ? CtrInitT : CtrInitN) : ctr_update(
            t1_ctr[up_t1_idx], update_taken
        );
      if (alloc_t2) t2_tag[up_t2_idx] <= up_t2_tag;
      if (alloc_t2 || (up_hit2 && !tables_warm) || up_provider == 2'd2)
        t2_ctr[up_t2_idx] <= alloc_t2 ? (update_taken ? CtrInitT : CtrInitN) : ctr_update(
            t2_ctr[up_t2_idx], update_taken
        );
      if (alloc_t3) t3_tag[up_t3_idx] <= up_t3_tag;
      if (alloc_t3 || up_hit3)
        t3_ctr[up_t3_idx] <= alloc_t3 ? (update_taken ? CtrInitT : CtrInitN) : ctr_update(
            t3_ctr[up_t3_idx], update_taken
        );
    end
  end

  // Resettable table metadata has fixed physical destinations. Decode a
  // single addressed update per table before the per-entry write enables.
  // Read ports: primary, auxiliary position(s), update.
  logic bim_read[ValidReads];
  logic [BIM_LEN-1:0] bim_read_index[ValidReads];
  assign bim_read_index[0] = rd_bim_idx;
  assign bim_read_index[ValidReads-1] = up_bim_idx;
  for (genvar k = 0; k < AuxPorts; k++) begin : g_bim_aux
    assign bim_read_index[1+k] = aux_bim_index[k];
    assign bim_valid_aux[k] = bim_read[1+k];
  end
  rapt_bulk_clear_bits #(
      .Entries(BimSize),
      .ReadPorts(ValidReads)
  ) u_bim_valid (
      .clock,
      .clear(reset || init),
      .read_index(bim_read_index),
      .read_bit(bim_read),
      .write_valid(update_en),
      .write_index(up_bim_idx),
      .write_bit(1'b1)
  );
  assign bim_valid_rd = bim_read[0];
  assign bim_valid_up = bim_read[ValidReads-1];
  logic no_allocation;
  assign no_allocation = do_alloc && !(alloc_t1_ok || alloc_t2_ok || alloc_t3_ok);
  // A provider earns usefulness only by beating its actual alternate on a
  // disagreement. A loss makes the entry replaceable again.
  wire train_u1 = up_provider == 2'd1 && up_provider_taken != up_alt_taken;
  wire clear_u1 = alloc_t1 || (no_allocation && up_provider < 2'd1);
  logic t1_valid_read[ValidReads];
  logic [IDX_LEN-1:0] t1_read_index[ValidReads];
  assign t1_read_index[0] = rd_t1_idx;
  assign t1_read_index[ValidReads-1] = up_t1_idx;
  for (genvar k = 0; k < AuxPorts; k++) begin : g_t1_aux
    assign t1_read_index[1+k] = aux_t1_index[k];
    assign t1_valid_aux[k] = t1_valid_read[1+k];
  end
  rapt_bulk_clear_bits #(
      .Entries(TabSize),
      .ReadPorts(ValidReads)
  ) u_t1_valid (
      .clock,
      .clear(reset || init),
      .read_index(t1_read_index),
      .read_bit(t1_valid_read),
      .write_valid(update_en && alloc_t1),
      .write_index(up_t1_idx),
      .write_bit(1'b1)
  );
  rapt_bulk_clear_bits #(
      .Entries(TabSize),
      .ReadPorts(ValidReads)
  ) u_t1_useful (
      .clock,
      .clear(reset || init || (update_en && u_clear_pulse)),
      .read_index(t1_read_index),
      .read_bit(t1_u_read),
      .write_valid(update_en && (train_u1 || clear_u1)),
      .write_index(up_t1_idx),
      .write_bit(!clear_u1 && up_provider_taken == update_taken)
  );
  assign t1_valid_rd = t1_valid_read[0];
  assign t1_valid_up = t1_valid_read[ValidReads-1];
  assign t1_u_up = t1_u_read[ValidReads-1];
  wire train_u2 = up_provider == 2'd2 && up_provider_taken != up_alt_taken;
  wire clear_u2 = alloc_t2 || (no_allocation && up_provider < 2'd2);
  logic t2_valid_read[ValidReads];
  logic [IDX_LEN-1:0] t2_read_index[ValidReads];
  assign t2_read_index[0] = rd_t2_idx;
  assign t2_read_index[ValidReads-1] = up_t2_idx;
  for (genvar k = 0; k < AuxPorts; k++) begin : g_t2_aux
    assign t2_read_index[1+k] = aux_t2_index[k];
    assign t2_valid_aux[k] = t2_valid_read[1+k];
  end
  rapt_bulk_clear_bits #(
      .Entries(TabSize),
      .ReadPorts(ValidReads)
  ) u_t2_valid (
      .clock,
      .clear(reset || init),
      .read_index(t2_read_index),
      .read_bit(t2_valid_read),
      .write_valid(update_en && alloc_t2),
      .write_index(up_t2_idx),
      .write_bit(1'b1)
  );
  rapt_bulk_clear_bits #(
      .Entries(TabSize),
      .ReadPorts(ValidReads)
  ) u_t2_useful (
      .clock,
      .clear(reset || init || (update_en && u_clear_pulse)),
      .read_index(t2_read_index),
      .read_bit(t2_u_read),
      .write_valid(update_en && (train_u2 || clear_u2)),
      .write_index(up_t2_idx),
      .write_bit(!clear_u2 && up_provider_taken == update_taken)
  );
  assign t2_valid_rd = t2_valid_read[0];
  assign t2_valid_up = t2_valid_read[ValidReads-1];
  assign t2_u_up = t2_u_read[ValidReads-1];
  wire train_u3 = up_provider == 2'd3 && up_provider_taken != up_alt_taken;
  wire clear_u3 = alloc_t3 || (no_allocation && up_provider < 2'd3);
  logic t3_valid_read[ValidReads];
  logic [IDX_LEN-1:0] t3_read_index[ValidReads];
  assign t3_read_index[0] = rd_t3_idx;
  assign t3_read_index[ValidReads-1] = up_t3_idx;
  for (genvar k = 0; k < AuxPorts; k++) begin : g_t3_aux
    assign t3_read_index[1+k] = aux_t3_index[k];
    assign t3_valid_aux[k] = t3_valid_read[1+k];
  end
  rapt_bulk_clear_bits #(
      .Entries(TabSize),
      .ReadPorts(ValidReads)
  ) u_t3_valid (
      .clock,
      .clear(reset || init),
      .read_index(t3_read_index),
      .read_bit(t3_valid_read),
      .write_valid(update_en && alloc_t3),
      .write_index(up_t3_idx),
      .write_bit(1'b1)
  );
  rapt_bulk_clear_bits #(
      .Entries(TabSize),
      .ReadPorts(ValidReads)
  ) u_t3_useful (
      .clock,
      .clear(reset || init || (update_en && u_clear_pulse)),
      .read_index(t3_read_index),
      .read_bit(t3_u_read),
      .write_valid(update_en && (train_u3 || clear_u3)),
      .write_index(up_t3_idx),
      .write_bit(!clear_u3 && up_provider_taken == update_taken)
  );
  assign t3_valid_rd = t3_valid_read[0];
  assign t3_valid_up = t3_valid_read[ValidReads-1];
  assign t3_u_up = t3_u_read[ValidReads-1];
  always_ff @(posedge clock) begin
    if (reset || init) begin
      u_age_cnt <= '0;
      tables_warm <= 1'b0;
      use_alt_ctr <= -4'sd1;
    end else if (update_en) begin
      if (u_clear_pulse) tables_warm <= 1'b1;
      u_age_cnt <= u_clear_pulse ? '0 : u_age_cnt + 1'b1;
      if ((up_hit1 || up_hit2 || up_hit3) && up_provider_weak && !up_provider_useful
          && (up_provider_taken != up_alt_taken)) begin
        if (up_alt_taken == update_taken) begin
          if (use_alt_ctr != UseAltMax) use_alt_ctr <= use_alt_ctr + 1;
        end else if (use_alt_ctr != UseAltMin) use_alt_ctr <= use_alt_ctr - 1;
      end
    end
  end

  function automatic logic bim_taken_at_update();
    return bim_valid_up && bim_data[up_bim_idx][1];
  endfunction

  /* verilator lint_on UNUSEDSIGNAL */
  /* verilator lint_on UNUSEDPARAM */
endmodule
