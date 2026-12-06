`include "rapt.svh"
`include "rapt_bpu_dirp_if.svh"

// TAGE direction predictor: bimodal base + 3 tagged tables with geometric
// history lengths. Replaces the gshare PHT for branch direction prediction.
//
// The preset selects the base and tagged table depths. Positional queries
// share banked tag/counter storage. The retiring branch supplies the row
// observations saved at prediction. Writes by intervening older branches
// take priority over those observations when training the same row.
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
    parameter bit PairRead = 1'b0,
    parameter bit PcIsolation = (`RAPT_BPU_PC_ISOLATION != 0)
) (
    `RAPT_BPU_DIRP_PORTS,
    input logic [`RAPT_PC_BITS_OF(XLEN)-1:0] aux_pc,
    input logic [`RAPT_PC_BITS_OF(XLEN)-1:0] pair_pc,
    input logic first_pc_bit,
    hold_aux,
    output rapt_pkg::tage_meta_t pair_meta,
    output logic pair_taken,
    input logic [3:0] aux_position,
    input logic [3:0] request_aux_position,
    input logic [GHR_LEN-1:0] aux_ghr,
    input logic [PHR_LEN-1:0] aux_phr,
    output rapt_pkg::tage_meta_t rd_meta,
    aux_meta,
    input rapt_pkg::tage_meta_t update_meta,
    output logic aux_taken,
    output logic request_aux_taken
);
  wire unused_pair_request = ^{pair_pc, first_pc_bit};
  localparam int PcW = `RAPT_PC_BITS_OF(XLEN);
  /* verilator lint_off UNUSEDSIGNAL */
  /* verilator lint_off UNUSEDPARAM */
  // Synchronous prediction read: address+GHR registered on `ren`; output
  // valid on the next cycle, combinational on the registered state.
  // Commit-time update (one branch per cycle).
  // ---------------- Parameters ----------------
  localparam int BimSize = 1 << BIM_LEN;
  localparam int TabSize = 1 << IDX_LEN;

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

  // Bound older conditionals in the ROB, rename queues, fetch/decode buffers
  // and the two held response packets. Count retirements, never elapsed cycles.
  localparam int InFlight = rapt_pkg::ROBEntries + rapt_pkg::CoreConfig.rename_entries
      + 3 * rapt_pkg::RenameWidth + 4 * rapt_pkg::DecodeWidth + 3;
  localparam int SlotBits = $clog2(InFlight + 1);
  // Slot zero is reused only after every older observation has retired. One
  // epoch bit suffices because this window is shorter than the aging period.
  logic [SlotBits-1:0] slot;
  logic full, epoch;

  // ---------------- Storage ----------------
  // Bimodal base (2-bit saturating counter; MSB = taken)
  logic [1:0] bim_data[BimSize];
  // Valid and useful bits need a bulk clear (reset, fence, u aging). They
  // live in grouped LUTRAM words with one flop per group instead of one flop
  // per entry; each consumer below has its own read port.
  localparam int Positions = AuxPositions > 0 ? AuxPositions : 1;
  localparam int AuxPorts = Positions + int'(PairRead);
  localparam int AuxPortBits = AuxPorts > 1 ? $clog2(AuxPorts) : 1;
  localparam int ValidReads = 1 + AuxPorts;
  logic bim_valid_rd, bim_valid_aux[AuxPorts];
  logic tagged_valid[3][ValidReads], useful[3][ValidReads];
  logic [TagLen3-1:0] read_tag[3][ValidReads];
  logic signed [CtrBits-1:0] read_ctr[3][ValidReads];
  logic [BIM_LEN-1:0] aux_bim_index[AuxPorts];
  logic [IDX_LEN-1:0] aux_t1_index[AuxPorts], aux_t2_index[AuxPorts], aux_t3_index[AuxPorts];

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

  assign hit1 = tagged_valid[0][0] && (read_tag[0][0] == TagLen3'(rd_t1_tag));
  assign hit2 = tagged_valid[1][0] && (read_tag[1][0] == TagLen3'(rd_t2_tag));
  assign hit3 = tagged_valid[2][0] && (read_tag[2][0] == TagLen3'(rd_t3_tag));

  assign bim_taken = bim_valid_rd && bim_data[rd_bim_idx][1];
  assign t1_taken = ~read_ctr[0][0][CtrBits-1];  // sign bit 0 => >=0 => taken
  assign t2_taken = ~read_ctr[1][0][CtrBits-1];
  assign t3_taken = ~read_ctr[2][0][CtrBits-1];

  assign rd_meta.epoch = epoch;
  assign rd_meta.hit = {hit3, hit2, hit1};
  assign rd_meta.ctr = {read_ctr[2][0], read_ctr[1][0], read_ctr[0][0]};
  assign rd_meta.useful = {useful[2][0], useful[1][0], useful[0][0]};
  assign rd_meta.base = bim_valid_rd ? bim_data[rd_bim_idx] : 2'b01;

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
      prov_ctr      = read_ctr[2][0];
      provider_pred = t3_taken;
      alt_pred      = hit2 ? t2_taken : hit1 ? t1_taken : bim_taken;
    end else if (hit2) begin
      prov_ctr      = read_ctr[1][0];
      provider_pred = t2_taken;
      alt_pred      = hit1 ? t1_taken : bim_taken;
    end else if (hit1) begin
      prov_ctr      = read_ctr[0][0];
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
  wire provider_useful = hit3 ? useful[2][0] : hit2 ? useful[1][0] : useful[0][0];
  assign rd_taken = (any_tagged_hit && !provider_useful && provider_weak && (use_alt_ctr >= 0))
                  ? alt_pred : provider_pred;

  if (AuxRead) begin : g_auxiliary_read
    logic port_taken[AuxPorts], saved_taken[AuxPorts];
    rapt_pkg::tage_meta_t port_meta[AuxPorts], saved_meta[AuxPorts];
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
        if (aux_query_match && !hold_aux) begin
          saved_taken <= port_taken;
          saved_meta <= port_meta;
        end
        if (reset || init) saved_taken <= '{default: 1'b0};
      end
    end else begin : g_no_saved_query
      assign saved_taken = port_taken;
      assign saved_meta = port_meta;
    end
    for (genvar k = 0; k < AuxPorts; k++) begin : g_port
      wire [PcW-1:0] port_pc;
      localparam bit AfterFirst = PairRead && k == Positions;
      wire [GHR_LEN-1:0] port_ghr = AfterFirst ? {aux_ghr[GHR_LEN-2:0], 1'b0}
          : AuxPositions > 0 ? r_ghr_q : aux_ghr;
      wire [PHR_LEN-1:0] port_phr = AfterFirst ? {aux_phr[PHR_LEN-2:0], first_pc_bit}
          : AuxPositions > 0 ? r_phr_q : aux_phr;
      if (AfterFirst) begin : g_pair_pc
        assign port_pc = pair_pc;
      end else if (AuxPositions > 0) begin : g_query_pc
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
      // The independent tail reads the rows after the older not-taken edge.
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

      assign aux_hit1 = tagged_valid[0][k+1] && (read_tag[0][k+1] == TagLen3'(aux_rd_t1_tag));
      assign aux_hit2 = tagged_valid[1][k+1] && (read_tag[1][k+1] == TagLen3'(aux_rd_t2_tag));
      assign aux_hit3 = tagged_valid[2][k+1] && (read_tag[2][k+1] == TagLen3'(aux_rd_t3_tag));

      assign port_meta[k].epoch = epoch;
      assign port_meta[k].hit = {aux_hit3, aux_hit2, aux_hit1};
      assign port_meta[k].ctr = {read_ctr[2][k+1], read_ctr[1][k+1], read_ctr[0][k+1]};
      assign port_meta[k].useful = {useful[2][k+1], useful[1][k+1], useful[0][k+1]};
      assign port_meta[k].base = bim_valid_aux[k] ? bim_data[aux_rd_bim_idx] : 2'b01;
      assign aux_bim_taken = bim_valid_aux[k] && bim_data[aux_rd_bim_idx][1];
      assign aux_t1_taken = ~read_ctr[0][k+1][CtrBits-1];  // sign bit 0 => >=0 => taken
      assign aux_t2_taken = ~read_ctr[1][k+1][CtrBits-1];
      assign aux_t3_taken = ~read_ctr[2][k+1][CtrBits-1];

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
          aux_prov_ctr      = read_ctr[2][k+1];
          aux_provider_pred = aux_t3_taken;
          aux_alt_pred      = aux_hit2 ? aux_t2_taken : aux_hit1 ? aux_t1_taken : aux_bim_taken;
        end else if (aux_hit2) begin
          aux_prov_ctr      = read_ctr[1][k+1];
          aux_provider_pred = aux_t2_taken;
          aux_alt_pred      = aux_hit1 ? aux_t1_taken : aux_bim_taken;
        end else if (aux_hit1) begin
          aux_prov_ctr      = read_ctr[0][k+1];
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
      wire aux_useful = aux_hit3 ? useful[2][k+1] : aux_hit2 ? useful[1][k+1] : useful[0][k+1];
      assign aux_provider_weak = !aux_useful && (aux_prov_ctr == 3'sd0 || aux_prov_ctr == -3'sd1);

      logic aux_any_tagged_hit;
      assign aux_any_tagged_hit = aux_hit1 || aux_hit2 || aux_hit3;
      assign port_taken[k] = (aux_any_tagged_hit && aux_provider_weak && (use_alt_ctr >= 0))
                    ? aux_alt_pred : aux_provider_pred;
    end
    logic selected_taken[AuxPorts];
    rapt_pkg::tage_meta_t selected_meta[AuxPorts];
    for (genvar k = 0; k < AuxPorts; k++) begin : g_select_query
      assign selected_meta[k] = AuxPositions > 0 && (hold_aux || !aux_query_match) ? saved_meta[k] : port_meta[k];
      assign selected_taken[k] = AuxPositions > 0 && (hold_aux || !aux_query_match)
          ? saved_taken[k] : port_taken[k];
    end
    if (PairRead) begin : g_pair_direction
      assign pair_meta = port_meta[Positions];
      assign pair_taken = port_taken[Positions];
    end else begin : g_single_direction
      assign pair_meta = '0;
      assign pair_taken = 1'b0;
    end
    assign request_aux_taken = AuxPositions > 0 && int'(request_aux_position) < Positions
        ? (hold_aux ? port_taken[AuxPortBits'(request_aux_position)]
                  : selected_taken[AuxPortBits'(request_aux_position)])
        : (hold_aux ? port_taken[0] : selected_taken[0]);
    assign aux_meta = AuxPositions > 0 && int'(aux_position) < Positions
        ? selected_meta[AuxPortBits'(aux_position)] : selected_meta[0];
    assign aux_taken = AuxPositions > 0 && int'(aux_position) < Positions
        ? selected_taken[AuxPortBits'(aux_position)] : selected_taken[0];
  end else begin : g_no_auxiliary_read
    assign pair_meta = '0;
    assign pair_taken = 1'b0;
    assign aux_meta = '0;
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

  // Training uses the observation that produced this branch's prediction.
  // The architectural PC and pre-branch histories still name the write row.
  rapt_pkg::tage_meta_t train_meta;
  assign train_meta.epoch = epoch;
  assign {up_hit3, up_hit2, up_hit1} = train_meta.hit;
  assign up_provider = up_hit3 ? 2'd3 : up_hit2 ? 2'd2 : up_hit1 ? 2'd1 : 2'd0;
  wire [2:0] up_taken = {~train_meta.ctr[2][2], ~train_meta.ctr[1][2], ~train_meta.ctr[0][2]};
  wire [2:0] up_prov_ctr = up_hit3 ? train_meta.ctr[2]
      : up_hit2 ? train_meta.ctr[1] : train_meta.ctr[0];
  wire up_provider_taken = up_provider == 0 ? train_meta.base[1] : !up_prov_ctr[2];
  wire up_alt_taken = up_hit3 && up_hit2 ? up_taken[1]
      : (up_hit3 || up_hit2) && up_hit1 ? up_taken[0] : train_meta.base[1];
  wire up_provider_weak = up_prov_ctr == 3'b000 || up_prov_ctr == 3'b111;
  wire up_provider_useful = up_hit3 ? train_meta.useful[2]
      : up_hit2 ? train_meta.useful[1] : train_meta.useful[0];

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
  assign alloc_t1_ok = (up_provider < 2'd1) && !train_meta.useful[0];
  assign alloc_t2_ok = (up_provider < 2'd2) && !train_meta.useful[1];
  assign alloc_t3_ok = (up_provider < 2'd3) && !train_meta.useful[2];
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
  wire advance = update_en && !(reset || init);
  always_ff @(posedge clock) begin
    if (reset || init) begin
      slot <= '0;
      full <= 1'b0;
      epoch <= 1'b0;
    end else if (update_en) begin
      slot <= slot + 1'b1;
      if (&slot) full <= 1'b1;
      if (u_clear_pulse) epoch <= !epoch;
    end
  end
  wire base_forward, unused_base_u_hit, unused_base_u;
  logic [1:0] forwarded_base;
  wire [1:0] next_base = bim_update(train_meta.base, update_taken);
  rapt_tage_forward #(
      .IndexBits(BIM_LEN),
      .DataBits(2),
      .SlotBits(SlotBits)
  ) u_base_forward (
      .clock,
      .advance,
      .slot,
      .full,
      .epoch,
      .index(up_bim_idx),
      .write_data_valid(1'b1),
      .write_data(next_base),
      .data_hit(base_forward),
      .data(forwarded_base),
      .write_u_valid(1'b0),
      .write_u(1'b0),
      .u_hit(unused_base_u_hit),
      .u(unused_base_u)
  );
  assign train_meta.base = base_forward ? forwarded_base : update_meta.base;

  always_ff @(posedge clock) begin
    if (!(reset || init) && update_en) begin
      bim_data[up_bim_idx] <= next_base;
    end
  end

  // Resettable table metadata has fixed physical destinations. Decode a
  // single addressed update per table before the per-entry write enables.
  // Only prediction needs externally addressed metadata reads.
  logic bim_read[ValidReads];
  logic [BIM_LEN-1:0] bim_read_index[ValidReads];
  assign bim_read_index[0] = rd_bim_idx;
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
  logic no_allocation;
  assign no_allocation = do_alloc && !(alloc_t1_ok || alloc_t2_ok || alloc_t3_ok);
  // A provider earns usefulness only by beating its actual alternate on a
  // disagreement. A loss makes the entry replaceable again.
  // A branch reads one row in each bank at prediction. Retirement uses that
  // observation, bypassing any writes from older branches to the same row.
  wire [2:0] allocate = {alloc_t3, alloc_t2, alloc_t1};
  logic [IDX_LEN-1:0] write_index[3], query_index[3][ValidReads];
  logic [TagLen3-1:0] write_tag[3];
  assign write_index = '{up_t1_idx, up_t2_idx, up_t3_idx};
  assign write_tag = '{TagLen3'(up_t1_tag), TagLen3'(up_t2_tag), up_t3_tag};
  assign {query_index[2][0], query_index[1][0], query_index[0][0]} =
      {rd_t3_idx, rd_t2_idx, rd_t1_idx};
  for (genvar p = 0; p < AuxPorts; p++) begin : g_aux_index
    assign {query_index[2][p+1], query_index[1][p+1], query_index[0][p+1]} = {
      aux_t3_index[p], aux_t2_index[p], aux_t1_index[p]
    };
  end
  for (genvar b = 0; b < 3; b++) begin : g_tagged
    localparam int TagBits = b == 0 ? TagLen1 : b == 1 ? TagLen2 : TagLen3;
    localparam int PayloadBits = TagBits + CtrBits;
    localparam int RankBits = $bits(up_provider);
    localparam logic [RankBits-1:0] Rank = RankBits'(b + 1);
    wire provider = up_provider == Rank;
    wire train_row = allocate[b] || provider || (!tables_warm && train_meta.hit[b]);
    wire train_useful = provider && up_provider_taken != up_alt_taken;
    wire clear_useful = allocate[b] || (no_allocation && up_provider < Rank);
    wire write_useful = train_useful || clear_useful;
    wire new_useful = !clear_useful && up_provider_taken == update_taken;
    wire [CtrBits-1:0] next_ctr = allocate[b] ? (update_taken ? CtrInitT : CtrInitN)
        : ctr_update(train_meta.ctr[b], update_taken);
    wire [TagBits-1:0] key = TagBits'(write_tag[b]);
    wire [PayloadBits-1:0] new_payload = {key, next_ctr};
    logic [PayloadBits-1:0] payload[ValidReads];
    logic [TagBits-1:0] recent_tag;
    logic [CtrBits-1:0] recent_ctr;
    logic row_hit, useful_hit, recent_useful;
    rapt_tage_forward #(
        .IndexBits(IDX_LEN),
        .DataBits(PayloadBits),
        .SlotBits(SlotBits)
    ) recent (
        .clock,
        .advance,
        .slot,
        .full,
        .epoch,
        .index(write_index[b]),
        .write_data_valid(train_row),
        .write_data(new_payload),
        .data_hit(row_hit),
        .data({recent_tag, recent_ctr}),
        .write_u_valid(write_useful),
        .write_u(new_useful),
        .u_hit(useful_hit),
        .u(recent_useful)
    );
    assign train_meta.hit[b] = row_hit ? recent_tag == key : update_meta.hit[b];
    assign train_meta.ctr[b] = row_hit ? recent_ctr : update_meta.ctr[b];
    assign train_meta.useful[b] = useful_hit ? recent_useful
        : update_meta.useful[b] && update_meta.epoch == epoch;
    rapt_tage_table #(
        .IndexBits(IDX_LEN),
        .DataBits(PayloadBits),
        .ReadPorts(ValidReads),
        .Positional(AuxPositions > 0 && !PairRead)
    ) rows (
        .clock,
        .read_pc(r_pc_q[IDX_LEN:1]),
        .read_index(query_index[b]),
        .read_data(payload),
        .write_valid(advance && train_row),
        .write_index(write_index[b]),
        .write_data(new_payload)
    );
    for (genvar r = 0; r < ValidReads; r++) begin : g_unpack
      assign read_tag[b][r] = TagLen3'(payload[r][PayloadBits-1:CtrBits]);
      assign read_ctr[b][r] = payload[r][CtrBits-1:0];
    end
    rapt_bulk_clear_bits #(
        .Entries(TabSize),
        .ReadPorts(ValidReads)
    ) valid_bits (
        .clock,
        .clear(reset || init),
        .read_index(query_index[b]),
        .read_bit(tagged_valid[b]),
        .write_valid(update_en && allocate[b]),
        .write_index(write_index[b]),
        .write_bit(1'b1)
    );
    rapt_bulk_clear_bits #(
        .Entries(TabSize),
        .ReadPorts(ValidReads)
    ) useful_bits (
        .clock,
        .clear(reset || init || (update_en && u_clear_pulse)),
        .read_index(query_index[b]),
        .read_bit(useful[b]),
        .write_index(write_index[b]),
        .write_valid(update_en && write_useful),
        .write_bit(new_useful)
    );
  end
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

  /* verilator lint_on UNUSEDSIGNAL */
  /* verilator lint_on UNUSEDPARAM */
endmodule
