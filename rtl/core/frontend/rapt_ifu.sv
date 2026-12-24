`include "rapt.svh"
`include "rapt_if.svh"
`include "rapt_soc.svh"

// The cache owns cross-word/page assembly of the first instruction. Its fixed
// lookahead window is an input bandwidth limit, NOT a decode/rename slot count.
// This stage walks complete 16/32-bit instructions and holds any unconsumed
// suffix. The first predicted-taken instruction terminates the fetched prefix.
module rapt_ifu #(
    parameter int XLEN  = `RAPT_XLEN,
    parameter int Width = rapt_pkg::DecodeWidth,
    parameter bit ResponseStage = `RAPT_FETCH_RESPONSE_STAGE,
    parameter bit PcIsolation = (`RAPT_BPU_PC_ISOLATION != 0),
    parameter bit WholePacket = 1'b0
) (
    input rapt_pkg::sram_ctrl_t sram_ctrl_i,
    input logic clock,
    cmu_bcast_if.in cmu_bcast,
    rapt_recovery_if.sink recovery,
    ifu_bpu_if.out ifu_bpu,
    ifu_l1i_if.master ifu_l1i,
    ifu_idu_if.master ifu_idu,
    output logic ifu_hazard,
    output logic response_pending_o,
    input logic reset
);
  localparam bit DualBranch = Width >= 4 && `RAPT_FETCH_DUAL_BRANCH != 0;
  localparam bit ExactAux = DualBranch && rapt_pkg::DualConditionalFetch;
  localparam int PcW = `RAPT_PC_BITS_OF(XLEN);
  (* max_fanout = 32 *) logic [PcW-1:1] pc_ifu_q;
  wire [PcW-1:0] pc_ifu = {pc_ifu_q, 1'b0};
  logic [PcW-1:0] nextpc, redirect_pc;
  logic prediction_ready, prediction_taken;
  rapt_pkg::tage_meta_t prediction_meta, saved_meta_q;
  logic [PcW-1:0] prediction_npc;
  rapt_pkg::fetch_slot_t held[Width], fetched[Width];
`ifdef RAPT_FETCH_WIDE
  localparam int WindowHalfwords = 8;
`else
  localparam int WindowHalfwords = 6;
`endif
  localparam int OffsetBits = $clog2(WindowHalfwords + 1);
  localparam int WindowIndexBits = $clog2(WindowHalfwords);
  logic [15:0] halfword[WindowHalfwords];
  logic half_valid[WindowHalfwords];
  localparam int CountBits = (Width > 0) ? $clog2(Width + 1) : 1;
  logic [CountBits-1:0] held_count;
  // Keep combinational indexing/arithmetic wide; narrow only bounded state.
  int unsigned consumed, fetched_count;
  logic redirect_event, recv_ready, stopped;
  logic [31:0] raw[Width], expanded[Width];
  logic [PcW-1:0] candidate_pc[Width];
  int offset[Width+1];
  logic available[Width], is_control[Width], is_serial[Width], is_cond[Width];
  logic [PcW-1:0] sequential[Width];
  logic [PcW-1:0] cond_target[Width], jal_target[Width];
  logic [15:0] branch_delta[Width];
  logic [21:0] jal_delta[Width];
  logic [20:0] jal_imm[Width];
  logic secondary_query;
  localparam int SlotBits = Width > 1 ? $clog2(Width) : 1;
  logic [SlotBits-1:0] secondary_index;
  logic blocked;
  typedef struct packed {
    logic [PcW-1:0] pc;
    logic [31:0] inst_n0, inst_n1, inst_n2;
    logic inst_n1_valid, inst_n2_valid;
`ifdef RAPT_FETCH_WIDE
    logic [31:0] inst_n3, inst_n4;
    logic inst_n3_valid, inst_n4_valid;
`endif
    logic trap;
    logic [XLEN-1:0] cause, tval;
    logic predicted_taken;
    rapt_pkg::tage_meta_t tage_meta;
    logic [PcW-1:0] predicted_npc;
    logic [PcW-1:0] request_npc;
`ifdef RAPT_FETCH_LOOKAHEAD
    logic [PcW-1:0] aux_pc;
`endif
  } fetch_response_t;
  fetch_response_t live_response, response, response_q;
  fetch_response_t response_fifo[2];
  logic response_read_q, response_write_q;
  logic [1:0] response_count_q;
  logic response_valid, response_valid_q;
  logic capture_response, pop_response, response_redirect, response_stop;
  logic response_kill_younger;
  logic [PcW-1:0] request_nextpc;
  always_comb begin
    live_response = '0;
    live_response.pc = pc_ifu;
    live_response.inst_n0 = ifu_l1i.inst_n0;
`ifdef RAPT_FETCH_LOOKAHEAD
    live_response.inst_n1 = ifu_l1i.inst_n1;
    live_response.inst_n2 = ifu_l1i.inst_n2;
    live_response.inst_n1_valid = ifu_l1i.inst_n1_valid;
    live_response.inst_n2_valid = ifu_l1i.inst_n2_valid;
`ifdef RAPT_FETCH_WIDE
    live_response.inst_n3 = ifu_l1i.inst_n3;
    live_response.inst_n4 = ifu_l1i.inst_n4;
    live_response.inst_n3_valid = ifu_l1i.inst_n3_valid;
    live_response.inst_n4_valid = ifu_l1i.inst_n4_valid;
`endif
`endif
    live_response.trap = ifu_l1i.trap;
    live_response.cause = ifu_l1i.cause;
    live_response.tval = ifu_l1i.tval;
    live_response.predicted_taken = prediction_taken;
    live_response.tage_meta = prediction_meta;
    live_response.predicted_npc = prediction_npc;
  end
  assign response_q = response_fifo[response_read_q];
  assign response_valid_q = response_count_q != 0;
  assign response = ResponseStage ? response_q : live_response;
  assign response_valid = ResponseStage ? response_valid_q : ifu_l1i.valid && prediction_ready;
  assign response_pending_o = ResponseStage && response_valid_q;

  logic response_primary_taken, refresh_primary;
  logic [PcW-1:0] response_primary_npc;
`ifdef RAPT_BPU_DIRP_TAGE
`ifdef RAPT_FETCH_LOOKAHEAD
  // Request-side primary prediction can precede the previous packet's history
  // update. At the FIFO head the history belongs to this packet. Reuse the
  // otherwise idle auxiliary port for a first conditional, with the PC already
  // captured in aux_pc_q. Its immediate supplies the target without another BTB
  // lookup. This adds no raw-cache-data -> predictor-address path.
  assign refresh_primary = ResponseStage && response_valid && is_cond[0] && !response.trap;
  assign response_primary_taken = refresh_primary ? ifu_bpu.aux_taken : response.predicted_taken;
  assign response_primary_npc = refresh_primary ? cond_target[0] : response.predicted_npc;
`else
  assign refresh_primary = 1'b0;
  assign response_primary_taken = response.predicted_taken;
  assign response_primary_npc = response.predicted_npc;
`endif
`else
  assign refresh_primary = 1'b0;
  assign response_primary_taken = response.predicted_taken;
  assign response_primary_npc = response.predicted_npc;
`endif

  // Predict only the packet boundary here. In particular, lookahead permission
  // and auxiliary direction must NOT feed this request-address calculation.
  // Recognize control-flow boundaries directly from the first halfword, without
  // decompressing an instruction or computing its target. A not-taken branch
  // can therefore continue without a correction bubble. Unavailable words and
  // taken auxiliary branches are resolved by the registered response stage
  // before any younger response is packed into the instruction stream.
  function automatic logic request_control(input logic [15:0] first);
    case (first[1:0])
      2'b11: return first[6:0] inside {`RAPT_OP_B_TYPE_, `RAPT_OP_JAL___, `RAPT_OP_JALR__};
      2'b01: return first[15:13] inside {3'b101, 3'b110, 3'b111}
          || (XLEN == 32 && first[15:13] == 3'b001);
      2'b10: return first[15:13] == 3'b100 && first[6:2] == 0;
      default: return 1'b0;
    endcase
  endfunction
  function automatic logic request_conditional(input logic [15:0] first);
    case (first[1:0])
      2'b11: return first[6:0] == `RAPT_OP_B_TYPE_;
      2'b01: return first[15:13] inside {3'b110, 3'b111};
      default: return 1'b0;
    endcase
  endfunction
  // A synchronous BTB prediction only belongs to the packet's first PC.
  // Conditional branches have the auxiliary direction predictor and direct
  // jumps derive their target from the immediate, but a later JALR has neither.
  // End the packet before it so the next request can query the BTB at its PC.
  function automatic logic request_indirect(input logic [15:0] first);
    case (first[1:0])
      2'b11: return first[6:0] == `RAPT_OP_JALR__;
      2'b10: return first[15:13] == 3'b100 && first[6:2] == 0;
      default: return 1'b0;
    endcase
  endfunction
  logic [15:0] request_halfword[WindowHalfwords];
  logic [OffsetBits-1:0] request_offset[Width+1];
  logic request_stopped[Width+1];
  logic request_control_seen[Width+1];
  assign request_halfword[0] = live_response.inst_n0[15:0];
  assign request_halfword[1] = live_response.inst_n0[31:16];
  assign request_halfword[2] = pc_ifu[1] ? live_response.inst_n1[31:16]
      : live_response.inst_n1[15:0];
  assign request_halfword[3] = pc_ifu[1] ? live_response.inst_n2[15:0]
      : live_response.inst_n1[31:16];
  assign request_halfword[4] = pc_ifu[1] ? live_response.inst_n2[31:16]
      : live_response.inst_n2[15:0];
`ifdef RAPT_FETCH_WIDE
  assign request_halfword[5] = pc_ifu[1] ? live_response.inst_n3[15:0]
      : live_response.inst_n2[31:16];
  assign request_halfword[6] = pc_ifu[1] ? live_response.inst_n3[31:16]
      : live_response.inst_n3[15:0];
  assign request_halfword[7] = pc_ifu[1] ? live_response.inst_n4[15:0]
      : live_response.inst_n3[31:16];
`else
  assign request_halfword[5] = live_response.inst_n2[31:16];
`endif
`ifdef RAPT_FETCH_LOOKAHEAD
  localparam int RequestHalfwords = WindowHalfwords;
`else
  localparam int RequestHalfwords = 2;
`endif
  assign request_offset[0] = 0;
  assign request_stopped[0] = 1'b0;
  assign request_control_seen[0] = 1'b0;
  for (genvar s = 0; s < Width; s++) begin : g_request_boundary
    wire [OffsetBits-1:0] step = request_offset[s] < OffsetBits'(RequestHalfwords)
        && request_halfword[WindowIndexBits'(request_offset[s])][1:0] != 2'b11
        ? OffsetBits'(1) : OffsetBits'(2);
    wire request_is_control = request_offset[s] < OffsetBits'(RequestHalfwords)
        && request_control(request_halfword[WindowIndexBits'(request_offset[s])]);
    wire request_is_conditional = request_offset[s] < OffsetBits'(RequestHalfwords)
        && request_conditional(request_halfword[WindowIndexBits'(request_offset[s])]);
    // Predict the not-taken prefix through its first conditional, matching the
    // packing stage's single-control budget. The auxiliary predictor resolves
    // a taken non-first branch after the registered response boundary.
    wire split_before_control = request_offset[s] != 0
        && request_offset[s] < OffsetBits'(RequestHalfwords)
        && (request_indirect(request_halfword[WindowIndexBits'(request_offset[s])])
            || (request_control_seen[s] && request_is_control && (!DualBranch || request_is_conditional)));
    assign request_offset[s+1] = !request_stopped[s]
        && request_offset[s] < OffsetBits'(RequestHalfwords)
        && !split_before_control
        && {1'b0, request_offset[s]} + {1'b0, step} <= (OffsetBits+1)'(RequestHalfwords)
        ? request_offset[s] + step : request_offset[s];
    assign request_stopped[s+1] = request_stopped[s]
        || split_before_control || (request_is_control && !request_is_conditional);
    assign request_control_seen[s+1] = request_control_seen[s] || request_is_control;
  end
`ifdef RAPT_FETCH_LOOKAHEAD
  logic [PcW-1:0] aux_pc_live, aux_pc_q;
  // A queried non-first conditional is the first control instruction in the
  // response. Capture its PC alongside the response so the auxiliary table
  // read cannot feed back into its own address through packet packing.
  always_comb begin
    aux_pc_live = pc_ifu;
    for (int s = 1; s < Width; s++) begin
      if (!request_stopped[s] && !request_control_seen[s]
          && request_offset[s] < OffsetBits'(RequestHalfwords)
          && request_conditional(
              request_halfword[WindowIndexBits'(request_offset[s])]
          ))
        aux_pc_live = pc_ifu + PcW'({request_offset[s], 1'b0});
    end
  end
  assign aux_pc_q = response_q.aux_pc;
`endif
  logic successor_hit;
  logic [PcW-1:0] packet_successor;
  if (ResponseStage) begin : g_successor
    // The table reads only the registered request PC. Training starts from a
    // registered response, so no raw cache-data or reverse-ready path feeds
    // the request prediction. A stale hint is corrected by the existing FIFO
    // head check before any younger packet becomes visible.
    rapt_fetch_successor #(
        .XLEN(XLEN)
    ) predictor (
        .clock,
        .reset,
        .invalidate(cmu_bcast.fence_i),
        .query_pc(pc_ifu),
        .hit(successor_hit),
        .successor(packet_successor),
        .train(recv_ready && !response_stop),
        .train_pc(response.pc),
        .train_successor(nextpc)
    );
  end else begin : g_no_successor
    assign successor_hit = 1'b0;
    assign packet_successor = '0;
  end
  assign request_nextpc = prediction_taken ? prediction_npc
      : successor_hit ? packet_successor
      : pc_ifu + PcW'({request_offset[Width], 1'b0});
  // Each packet owns the successor used when it was captured. The live request
  // PC may already be two packets ahead and cannot identify a correction.
  // Detect correction independently of downstream readiness so a stalled head
  // can cancel speculation without creating a ready -> cache-consumed path.
  assign response_kill_younger = ResponseStage && response_valid_q
      && (response_stop || nextpc != response_q.request_npc);
  assign response_redirect = recv_ready && response_kill_younger;
  assign capture_response = ResponseStage && response_count_q < 2
      && !response_kill_younger && !blocked && !redirect_event
      && !reset && ifu_l1i.valid && prediction_ready;
  assign pop_response = ResponseStage && recv_ready;
  always_ff @(posedge clock) begin
    if (reset || redirect_event || response_redirect) begin
      response_count_q <= 0;
      response_read_q <= 0;
      response_write_q <= 0;
    end else begin
      case ({
        capture_response, pop_response
      })
        2'b10: response_count_q <= response_count_q + 1'b1;
        2'b01: response_count_q <= response_count_q - 1'b1;
        default: ;
      endcase
      if (pop_response) response_read_q <= !response_read_q;
      if (capture_response) begin
        response_write_q <= !response_write_q;
        response_fifo[response_write_q] <= live_response;
        response_fifo[response_write_q].request_npc <= request_nextpc;
`ifdef RAPT_FETCH_LOOKAHEAD
        response_fifo[response_write_q].aux_pc <= aux_pc_live;
`endif
      end
    end
  end
  function automatic logic is_zimop(input logic [31:0] inst);
    return inst[6:0] == `RAPT_OP_SYSTEM && inst[14:12] == 3'b100 && inst[31]
        && inst[29:28] == 2'b00 && (inst[25] || inst[24:22] == 3'b111);
  endfunction
  function automatic logic is_inval_order(input logic [31:0] inst);
    // SINVAL.VMA performs a complete translation fence. Its two ordering
    // companions retire as ordinary no-ops and produce no system resume.
    return inst == 32'h18000073 || inst == 32'h18100073;
  endfunction
  function automatic logic csr_continues_fetch(input logic [31:0] inst);
    // VPU-owned CSRs serialize at ROB admission without changing fetch state.
    logic vector_csr, read_only;
    vector_csr = rapt_pkg::VectorEnable && (inst[31:20] inside {
      12'h008, 12'h009, 12'h00a, 12'h00f, 12'hc20, 12'hc21, 12'hc22
    });
    read_only = inst[13] && inst[19:15] == 5'd0;
    return (|inst[13:12]) && (vector_csr || read_only || rapt_pkg::local_trap_csr(inst[31:20]));
  endfunction
  function automatic logic is_cbo_zero(input logic [31:0] inst);
    // CBO.ZERO executes in order through the IOQ/SQ store pipeline; younger
    // loads block on RAPT_CBO_ZERO_WALU without frontend/ROB serialization.
    return inst[31:20] == 12'h004 && inst[14:12] == 3'b010
        && inst[11:7] == 5'd0 && inst[6:0] == `RAPT_OP_FENCE_;
  endfunction
  // Predictor read addresses depend only on the packet PC and instruction bytes.
  // Keep them independent of the direction/metadata carried by the same response.
  wire [PcW-1:0] packet_pc = ResponseStage ? response_q.pc : pc_ifu;
  wire [31:0] packet_word0 = ResponseStage ? response_q.inst_n0 : ifu_l1i.inst_n0;
`ifdef RAPT_FETCH_LOOKAHEAD
  wire [31:0] packet_word1 = ResponseStage ? response_q.inst_n1 : ifu_l1i.inst_n1;
  wire [31:0] packet_word2 = ResponseStage ? response_q.inst_n2 : ifu_l1i.inst_n2;
`ifdef RAPT_FETCH_WIDE
  wire [31:0] packet_word3 = ResponseStage ? response_q.inst_n3 : ifu_l1i.inst_n3;
  wire [15:0] packet_half4 = ResponseStage ? response_q.inst_n4[15:0] : ifu_l1i.inst_n4[15:0];
`endif
`endif
  // The indexed reads above own the instruction payload of both response paths.
  wire unused_response_words = ^{response.inst_n0, response.inst_n1, response.inst_n2};
`ifdef RAPT_FETCH_WIDE
  wire unused_wide_response_words = ^{response.inst_n3, response.inst_n4};
`endif
  assign halfword[0]   = packet_word0[15:0];
  assign halfword[1]   = packet_word0[31:16];
  assign half_valid[0] = response_valid;
`ifdef RAPT_FETCH_LOOKAHEAD
  assign halfword[2]   = packet_pc[1] ? packet_word1[31:16] : packet_word1[15:0];
  assign halfword[3]   = packet_pc[1] ? packet_word2[15:0] : packet_word1[31:16];
  assign halfword[4]   = packet_pc[1] ? packet_word2[31:16] : packet_word2[15:0];
`ifdef RAPT_FETCH_WIDE
  assign halfword[5]   = packet_pc[1] ? packet_word3[15:0] : packet_word2[31:16];
  assign halfword[6]   = packet_pc[1] ? packet_word3[31:16] : packet_word3[15:0];
  assign halfword[7]   = packet_pc[1] ? packet_half4 : packet_word3[31:16];
`else
  assign halfword[5] = packet_word2[31:16];
`endif
  assign half_valid[1] = response_valid && (!packet_pc[1] || response.inst_n1_valid);
  assign half_valid[2] = response.inst_n1_valid;
  assign half_valid[3] = packet_pc[1] ? response.inst_n2_valid : response.inst_n1_valid;
  assign half_valid[4] = response.inst_n2_valid;
`ifdef RAPT_FETCH_WIDE
  assign half_valid[5] = packet_pc[1] ? response.inst_n3_valid : response.inst_n2_valid;
  assign half_valid[6] = response.inst_n3_valid;
  assign half_valid[7] = packet_pc[1] ? response.inst_n4_valid : response.inst_n3_valid;
`else
  assign half_valid[5] = !packet_pc[1] && response.inst_n2_valid;
`endif
`else
  // L1I.valid covers only the first instruction: a compressed first halfword at
  // pc[1]=1 does not wait for the following word that supplies halfword 1.
  assign half_valid[1] = response_valid && !packet_pc[1];
  for (genvar h = 2; h < WindowHalfwords; h++) begin : g_halfword_fill
    assign halfword[h]   = '0;
    assign half_valid[h] = 1'b0;
  end
`endif
  // All upper sums depend only on the response PC. Instruction boundaries
  // and immediates select an upper sum once the low carry/borrow is known.
  localparam int OffsetLow = Width <= 7 ? 5 : $clog2(4 * Width + 1);
  wire [PcW-1:OffsetLow] offset_hi = packet_pc[PcW-1:OffsetLow];
  wire [PcW-1:OffsetLow] offset_inc = offset_hi + 1'b1;
  wire [PcW-1:14] branch_hi = packet_pc[PcW-1:14];
  wire [PcW-1:14] branch_inc = branch_hi + 1'b1;
  wire [PcW-1:14] branch_dec = branch_hi - 1'b1;
  wire [PcW-1:22] jal_hi = packet_pc[PcW-1:22];
  wire [PcW-1:22] jal_inc = jal_hi + 1'b1;
  wire [PcW-1:22] jal_dec = jal_hi - 1'b1;
  logic [PcW-1:0] boundary_pc[Width+1];
  function automatic logic serial_word(input logic [31:0] inst);
    return (inst[6:0] == `RAPT_OP_SYSTEM && !is_zimop(inst) && !is_inval_order(inst) &&
            !csr_continues_fetch(inst)) || (inst[6:0] == `RAPT_OP_FENCE_ && inst[14:12] != 3'b000 &&
                                            !is_cbo_zero(inst)) || inst[6:0] == `RAPT_OP_AMO___;
  endfunction
  // Classify every potential first halfword while the slot boundaries settle.
  logic [WindowHalfwords-1:0] short_half, cond_half, control_half, serial_half;
  logic [WindowHalfwords-1:0] legal_cond_half;
  for (genvar h = 0; h < WindowHalfwords; h++) begin : g_predecode
    wire [15:0] first = halfword[h];
    wire [31:0] full;
    if (h + 1 < WindowHalfwords) begin : g_full_word
      assign full = {halfword[h+1], first};
    end else begin : g_last_half
      assign full = '0;
    end
    wire complete = short_half[h] || h+1 < WindowHalfwords;
    // C.JR x0 is reserved and C.EBREAK serializes instead of redirecting.
    wire jr_zero = first[1:0] == 2'b10 && first[15:13] == 3'b100 && first[11:7] == 0;
    assign short_half[h] = first[1:0] != 2'b11;
    assign cond_half[h] = complete && request_conditional(first);
    // C.BEQZ and C.BNEZ are both legal. For full branches exclude the
    // reserved funct3 values before selecting a slot for the second TAGE read.
    assign legal_cond_half[h] = cond_half[h] && (short_half[h] || first[14:13] != 2'b01);
    assign control_half[h] = complete && request_control(first) && !jr_zero;
    assign serial_half[h] = short_half[h] ? first == 16'h9002 : serial_word(full);
  end
  for (genvar b = 0; b <= Width; b++) begin : g_boundary_pc
    wire [OffsetLow:0] low = {1'b0, packet_pc[OffsetLow-1:0]} + (OffsetLow + 1)'(2 * offset[b]);
    assign boundary_pc[b] = {low[OffsetLow] ? offset_inc : offset_hi, low[OffsetLow-1:0]};
  end
  assign offset[0] = 0;
  logic legal_branch[Width];
  for (genvar s = 0; s < Width; s++) begin : g_boundary
    logic compressed;
    assign compressed = offset[s] < WindowHalfwords && halfword[offset[s]][1:0] != 2'b11;
    assign offset[s+1] = offset[s] + (compressed ? 1 : 2);
    assign raw[s] = offset[s] >= WindowHalfwords ? '0
        : compressed ? {16'b0,halfword[offset[s]]}
        : offset[s]+1 < WindowHalfwords ? {halfword[offset[s]+1],halfword[offset[s]]} : '0;
    logic [31:0] decompressed;
    rapt_idu_decoder_c decompressor (
        .io_cinst(raw[s][15:0]),
        .io_is_rv64(XLEN == 64),
        .io_inst(decompressed)
    );
    assign expanded[s] = compressed ? decompressed : raw[s];
    // L1I.valid guarantees a complete first instruction even on a straddle;
    // later lookahead instructions require every contributing word's validity.
    assign available[s] = s == 0 ? response_valid
        : offset[s+1] <= WindowHalfwords && half_valid[offset[s]]
          && (compressed || half_valid[offset[s]+1]);
    assign candidate_pc[s] = boundary_pc[s];
    assign sequential[s] = boundary_pc[s+1];
    assign is_cond[s] = offset[s] < WindowHalfwords && cond_half[offset[s]];
    assign legal_branch[s] = offset[s] < WindowHalfwords && legal_cond_half[offset[s]];
    `RAPT_SVA_IMPLY(clock, reset, IFU_LEGAL_BRANCH, available[s],
                    legal_branch[s] == (is_cond[s] && expanded[s][14:13] != 2'b01))
    assign is_control[s] = offset[s] < WindowHalfwords && control_half[offset[s]];
    assign is_serial[s] = offset[s] < WindowHalfwords && serial_half[offset[s]];
    wire [12:0] branch_imm = {
      expanded[s][31], expanded[s][7], expanded[s][30:25], expanded[s][11:8], 1'b0
    };
    assign jal_imm[s] = {
      expanded[s][31], expanded[s][19:12], expanded[s][20], expanded[s][30:21], 1'b0
    };
    wire [15:0] byte_offset = 16'(offset[s] << 1);
    assign branch_delta[s] = byte_offset + 16'($signed(branch_imm));
    wire [21:0] jal_delta_full = 22'(byte_offset) + 22'($signed(jal_imm[s]));
    assign jal_delta[s] = jal_delta_full;
    wire [14:0] branch_low = {1'b0, packet_pc[13:0]} + {1'b0, branch_delta[s][13:0]};
    wire [22:0] jal_low = {1'b0, packet_pc[21:0]} + {1'b0, jal_delta_full};
    assign cond_target[s] = {
      branch_delta[s][15] ? (branch_low[14] ? branch_hi : branch_dec)
                          : (branch_low[14] ? branch_inc : branch_hi), branch_low[13:0]
    };
    assign jal_target[s] = {
      jal_delta_full[21] ? (jal_low[22] ? jal_hi : jal_dec)
                         : (jal_low[22] ? jal_inc : jal_hi), jal_low[21:0]
    };
`ifdef RAPT_SVA_ACTIVE
    wire [PcW-1:0] ref_pc = packet_pc + PcW'(2 * offset[s]);
    wire [PcW-1:0] ref_seq = packet_pc + PcW'(2 * offset[s+1]);
    wire [PcW-1:0] ref_branch = ref_pc + PcW'($signed(branch_imm));
    wire [PcW-1:0] ref_jal = ref_pc + PcW'($signed(jal_imm[s]));
    wire check_pc = available[s] && !response.trap;
    `RAPT_SVA_IMPLY(clock, reset, IFU_CANDIDATE_PC_EQUIVALENT, check_pc, candidate_pc[s] == ref_pc)
    `RAPT_SVA_IMPLY(clock, reset, IFU_SEQUENTIAL_EQUIVALENT, check_pc, sequential[s] == ref_seq)
    `RAPT_SVA_IMPLY(clock, reset, IFU_BRANCH_TARGET_EQUIVALENT, check_pc,
                    cond_target[s] == ref_branch)
    `RAPT_SVA_IMPLY(clock, reset, IFU_JAL_TARGET_EQUIVALENT, check_pc, jal_target[s] == ref_jal)
`endif
  end
`ifdef RAPT_SVA_ACTIVE
  for (genvar s = 0; s < Width; s++) begin : g_hint_delta_check
    wire branch_matches = branch_delta[s] == 16'(cond_target[s] - packet_pc);
    wire jal_matches = jal_delta[s] == 22'(fetched[s].pnpc - packet_pc);
    wire direct_jal = (s > 0 || (!response_primary_taken && !response.trap))
        && expanded[s][6:0] == `RAPT_OP_JAL___;
    `RAPT_SVA_IMPLY(clock, reset, IFU_BRANCH_HINT_DELTA, available[s], branch_matches)
    `RAPT_SVA_IMPLY(clock, reset, IFU_JAL_HINT_DELTA, available[s] && direct_jal, jal_matches)
  end
`endif
  // Locate the first conditional after a non-control prefix from bytes alone.
  always_comb begin
    automatic logic prefix = !is_control[0] && !is_serial[0];
    secondary_index = 0;
    for (int s = 1; s < Width; s++) begin
      if (prefix && is_cond[s]) secondary_index = SlotBits'(s);
      prefix &= !is_control[s] && !is_serial[s];
    end
  end
  always_comb begin
    secondary_query = secondary_index != 0 && !response.predicted_taken && !response.trap;
    for (int s = 0; s < Width; s++) if (s <= int'(secondary_index)) secondary_query &= available[s];
  end
`ifdef RAPT_FETCH_LOOKAHEAD
`ifdef RAPT_BPU_DIRP_TAGE
  // The auxiliary tables are already read continuously. Gate their response
  // only with registered FIFO occupancy, not combinational packet decisions.
  // Otherwise synthesis can share mutually masked decode/cancel terms through
  // the returned direction and form a combinational loop across IFU and BPU.
  // History is gated by packet acceptance.
  assign ifu_bpu.aux_query = ResponseStage ? response_valid_q : 1'b1;
`else
  assign ifu_bpu.aux_query = secondary_query;
`endif
  // Positional and loop tables use the registered block PC and the halfword
  // offset. The wide TAGE tables also receive the precomputed branch PC below.
  if (!ResponseStage && Width > 1) begin : g_positional_aux
    assign ifu_bpu.aux_pc = pc_ifu;
    assign ifu_bpu.aux_position = ExactAux && secondary_index == 0
        ? ifu_bpu.request_aux_position : 4'(offset[CountBits'(secondary_index)] - 1);
  end else begin : g_exact_aux
    assign ifu_bpu.aux_pc = ResponseStage ? aux_pc_q : candidate_pc[secondary_index];
    assign ifu_bpu.aux_position = '0;
  end
`else
  // A later conditional still trains from its own row when lookahead is disabled.
  assign ifu_bpu.aux_pc = candidate_pc[secondary_index];
`endif
`ifdef RAPT_FETCH_LOOKAHEAD
  wire [PcW-1:0] hinted_aux_pc = pc_ifu + PcW'({ifu_bpu.request_aux_position, 1'b0}) + PcW'(2);
  if (ExactAux && !ResponseStage && Width > 1) begin : g_aux_fallthrough
    // Only the first conditional after a non-control, non-serial prefix can
    // own this TAGE read. Compute its byte position directly from the packet.
    wire [WindowHalfwords-1:0] open_half = ~(control_half | serial_half);
    wire [WindowHalfwords-1:0] reach[Width];
    assign reach[0] = WindowHalfwords'(1);
    for (genvar s = 1; s < Width; s++) begin : g_prefix
      wire [WindowHalfwords-1:0] pass = reach[s-1] & open_half;
      assign reach[s] = ((pass & short_half) << 1) | ((pass & ~short_half) << 2);
    end
    logic [WindowHalfwords-1:0] first_cond;
    logic [PcW-1:0] branch_pc;
    always_comb begin
      first_cond = '0;
      for (int s = 1; s < Width; s++) first_cond |= reach[s] & cond_half;
      branch_pc = '0;
      for (int h = 1; h < WindowHalfwords; h++)
      branch_pc |= first_cond[h] ? pc_ifu + PcW'(2 * h) : '0;
    end
    assign ifu_bpu.aux_exact_pc = (|first_cond) ? branch_pc : hinted_aux_pc;
  end else begin : g_aux_packet_pc
    assign ifu_bpu.aux_exact_pc = ResponseStage ? aux_pc_q
        : secondary_index != 0 ? candidate_pc[secondary_index] : hinted_aux_pc;
  end
`endif
  rapt_pkg::ras_action_t ras_act[Width];
  logic packet_push, may_push;
  logic [Width-1:0] is_pure_ret, split_indirect;
  wire response_ras_ok = ifu_bpu.ras_valid
      && (!PcIsolation || (ifu_bpu.ras_addr[PcW-1] == response.pc[PcW-1]));
  for (genvar s = 0; s < Width; s++) begin : g_ras_predecode
    assign ras_act[s] = rapt_pkg::ras_action(expanded[s]);
    assign is_pure_ret[s] = expanded[s][6:0] == `RAPT_OP_JALR__
        && ras_act[s].pop && !ras_act[s].push && expanded[s][31:20] == 12'b0;
    assign split_indirect[s] = s != 0 && expanded[s][6:0] == `RAPT_OP_JALR__
        && !(is_pure_ret[s] && response_ras_ok);
  end
  // A full fetch RAS waits for an earlier pushed link to reach decode. In
  // four-wide packets, test for a reachable link on the fallthrough prefix
  // without putting a TAGE read on the cache's response-accept path.
  always_comb begin
    automatic logic prefix = !response.trap;
    may_push = 1'b0;
    for (int s = 0; s < Width; s++) begin
      may_push |= prefix && available[s] && ras_act[s].push && !split_indirect[s];
      prefix &= available[s] && !is_serial[s] && (!is_control[s] || is_cond[s]);
    end
  end
  `RAPT_SVA_IMPLY(clock, reset, IFU_WIDE_RAS_RESERVATION, ExactAux && packet_push, may_push)
  logic split_control[Width], pair_slot[Width];
  logic [SlotBits-1:0] first_cond_index, pair_index;
  logic packed_pair;
  // Decode the query addresses before looking at either answer. Only a
  // fallthrough past a legal first conditional can consume the second read.
  always_comb begin
    automatic logic first_seen, prefix;
    first_seen = 1'b0;
    prefix = 1'b1;
    first_cond_index = '0;
    pair_index = '0;
    for (int s = 0; s < Width; s++) begin
      automatic logic legal_cond = legal_branch[s];
      pair_slot[s] = ExactAux && prefix && first_seen && legal_cond;
      if (pair_slot[s]) pair_index = SlotBits'(s);
      if (prefix && !first_seen && legal_cond) first_cond_index = SlotBits'(s);
      prefix &= !is_serial[s] && (!is_control[s] || (legal_cond && !first_seen));
      first_seen |= legal_cond;
    end
  end
  assign ifu_bpu.first_pc = candidate_pc[first_cond_index][15:1];
  assign ifu_bpu.pair_pc = candidate_pc[pair_index];
  for (genvar s = 0; s < Width; s++) begin : g_control_budget
    assign split_control[s] = is_control[s] && (!DualBranch
        || (is_cond[s] && !(pair_slot[s] && ifu_bpu.pair_ok)));
  end
  always_comb begin
    automatic logic control_seen;
    control_seen = 1'b0;
    stopped = 1'b0;
    response_stop = 1'b0;
    fetched_count = 0;
    packet_push = 1'b0;
    packed_pair = 1'b0;
    nextpc = response.pc;
    for (int s = 0; s < Width; s++) begin
      fetched[s] = '0;
      fetched[s].inst = raw[s];
      fetched[s].pc = candidate_pc[s];
      fetched[s].pnpc = sequential[s];
      fetched[s].tage_meta = response.tage_meta;
      if (s != 0 || refresh_primary) fetched[s].tage_meta = ifu_bpu.aux_meta;
      fetched[s].predicted_taken = is_cond[s] && s == 0 && response_primary_taken;
      if (s == 0 && response_primary_taken) fetched[s].pnpc = response_primary_npc;
`ifdef RAPT_FETCH_LOOKAHEAD
      if (s != 0 && is_cond[s]) begin
        if (ifu_bpu.aux_taken) fetched[s].pnpc = cond_target[s];
        fetched[s].predicted_taken = ifu_bpu.aux_taken;
        fetched[s].auxiliary = 1'b1;
        fetched[s].auxiliary_index = ifu_bpu.aux_index;
      end
`endif
      if (pair_slot[s]) begin
        fetched[s].predicted_taken = ifu_bpu.pair_taken;
        fetched[s].pnpc = ifu_bpu.pair_taken ? cond_target[s] : sequential[s];
        fetched[s].tage_meta = ifu_bpu.pair_meta;
        fetched[s].auxiliary = 1'b0;
      end
      if ((s != 0 || (!response_primary_taken && !response.trap))
          && expanded[s][6:0] == `RAPT_OP_JAL___) begin
        fetched[s].pnpc = jal_target[s];
      end
      if (!(s == 0 && response.trap) && is_pure_ret[s] && response_ras_ok) begin
        fetched[s].pnpc = ifu_bpu.ras_addr;
      end
      fetched[s].trap  = s == 0 && response.trap;
      fetched[s].fetch_tval_plus2 = response.tval == `RAPT_PC_SEXT(XLEN, candidate_pc[s]) + XLEN'(2);
      fetched[s].cause = 6'(response.cause);
      if (!stopped && available[s] && !split_indirect[s] && !(split_control[s] && control_seen)) begin
        fetched_count++;
        packed_pair |= pair_slot[s];
        packet_push |= ras_act[s].push && !(s == 0 && response.trap);
        nextpc = fetched[s].pnpc;
        response_stop |= is_serial[s] || fetched[s].trap;
      end
      stopped |= !available[s] || split_indirect[s] || is_serial[s]
          || (split_control[s] && control_seen)
          || (is_control[s] && (!is_cond[s] || fetched[s].predicted_taken))
          || (s == 0 && (response_primary_taken || response.trap));
      control_seen |= is_control[s];
    end
    fetched[first_cond_index].pair_head = packed_pair;
  end
  always_comb begin
    ifu_bpu.ras_push = 1'b0;
    ifu_bpu.ras_pop = 1'b0;
    ifu_bpu.ras_push_addr = '0;
    for (int s = 0; s < Width; s++) begin
      if (recv_ready && s < fetched_count && !(s == 0 && response.trap)
          && (ras_act[s].push || ras_act[s].pop)) begin
        ifu_bpu.ras_push = ras_act[s].push;
        ifu_bpu.ras_pop = ras_act[s].pop
            && (!PcIsolation || !ifu_bpu.ras_valid
                || (ifu_bpu.ras_addr[PcW-1] == candidate_pc[s][PcW-1]));
        ifu_bpu.ras_push_addr = sequential[s];
      end
    end
  end
  // Clean retirement of an announced recovery owner keeps its target stream.
  // Other flushes retain the immediate prefetch and post-context redirect.
  assign redirect_event = (cmu_bcast.flush_pipe && !recovery.preserve_fetch)
      || (cmu_bcast.flush_redirect && !cmu_bcast.fetch_context_stable)
      || recovery.redirect_valid || ifu_idu.resteer;
  assign redirect_pc = (cmu_bcast.flush_redirect && !cmu_bcast.fetch_context_stable)
      ? cmu_bcast.redirect_pc
      : (cmu_bcast.flush_pipe && !recovery.preserve_fetch) ? cmu_bcast.cpc
      : recovery.redirect_valid ? recovery.target : ifu_idu.resteer_pc;
  for (genvar s = 0; s < Width; s++) begin : g_offer
    assign ifu_idu.slot[s] = held[s];
    assign ifu_idu.valid[s] = s < 32'(held_count) && !redirect_event && !reset;
    if (WholePacket && s > 0) begin : g_packet_contract
      `RAPT_SVA(clock, reset, IFU_PACKET_READY, ifu_idu.ready[s] == ifu_idu.ready[0])
    end
  end
  if (WholePacket) begin : g_packet_accept
    assign consumed = ifu_idu.ready[0] && !redirect_event && !reset ? 32'(held_count) : 0;
  end else begin : g_prefix_accept
    always_comb begin
      consumed = 0;
      for (int s = 0; s < Width; s++)
      if (s == consumed && ifu_idu.valid[s] && ifu_idu.ready[s]) consumed++;
    end
  end
  // Checkpoint history is installed on the redirect edge. Fetch may then
  // fill IFU/FQU while decode waits for precise backend cleanup.
  assign recv_ready = 32'(held_count) == consumed && !blocked && !redirect_event
      && !reset && response_valid && !((ExactAux ? may_push : packet_push) && ifu_bpu.ras_full);
  // A stale primary BTB hit ends the prefix at slot zero. A paired prediction
  // contributes an older fallthrough and the younger conditional in program order.
  logic [Width-1:0] cond_accept_no_aux;
  logic hist_uses_aux, hist_primary_taken, aux_taken;
`ifdef RAPT_FETCH_LOOKAHEAD
  assign aux_taken = ifu_bpu.aux_taken;
`else
  assign aux_taken = 1'b0;
`endif
  always_comb begin
    automatic logic stopped_for_cond;
    stopped_for_cond = 1'b0;
    ifu_bpu.history_pc = '0;
    hist_uses_aux = 1'b0;
    for (int s = 0; s < Width; s++) begin
      cond_accept_no_aux[s] = recv_ready && !stopped_for_cond && available[s] && legal_branch[s]
          && !(s == 0 && response.trap);
      if (cond_accept_no_aux[s]) begin
        ifu_bpu.history_pc = candidate_pc[s][15:1];
        hist_uses_aux = s != 0 || refresh_primary;
      end
      stopped_for_cond |= !available[s] || is_serial[s] || is_control[s]
          || (s == 0 && (response.predicted_taken || response.trap));
    end
    if (recv_ready && packed_pair) ifu_bpu.history_pc = ifu_bpu.pair_pc[15:1];
  end
  assign ifu_bpu.history_valid = |cond_accept_no_aux;
  assign ifu_bpu.history_pc_bit = ifu_bpu.history_pc[1];
  assign hist_primary_taken = cond_accept_no_aux[0] && response.predicted_taken;
  assign ifu_bpu.prior_valid = recv_ready && packed_pair;
  assign ifu_bpu.prior_pc_bit = ifu_bpu.first_pc[1];
  assign ifu_bpu.history_taken = ifu_bpu.prior_valid ? ifu_bpu.pair_taken
      : hist_uses_aux ? aux_taken : hist_primary_taken;
  assign ifu_hazard = blocked;
  // Read the predictor continuously. The query is selected only from the
  // registered fetch PC, predictor response, and packet-successor response.
  // Acceptance and instruction boundaries validate/select the result after
  // the edge; they never gate a predictor RAM read.
  localparam int HintBits = `RAPT_IFU_HINT_BITS;
  localparam int HintTagBits = 8;
  localparam bit HintPcIsolation = (PcW > 32);
  localparam int HintEffTagBits = HintTagBits + int'(HintPcIsolation);
  function automatic logic [HintEffTagBits-1:0] hint_tag_of(input logic [PcW-1:0] pc);
    if (HintPcIsolation) return HintEffTagBits'({pc[PcW-1], pc[HintBits+HintTagBits:HintBits+1]});
    return HintEffTagBits'(pc[HintBits+HintTagBits:HintBits+1]);
  endfunction
  typedef struct packed {
    logic [HintEffTagBits-1:0] tag;
    logic signed [21:0] delta;
    logic [OffsetBits-1:0] length;
    logic [3:0] position;
    // A conditional stores its observed direction in steer. Other packets
    // use steer for a direct target. Both cases share the same signed delta.
    logic conditional, steer, ret;
  } hint_t;
  hint_t hint_q, hint_train, hint_write_q;
  logic hint_write_valid_q;
  logic [HintBits-1:0] hint_write_index_q;
  logic hint_valid_q, query_valid_q, saved_valid_q;
  logic [PcW-1:0] query_pc_q;
  localparam bit RunAhead = `RAPT_FDIP_RUNAHEAD != 0 && `RAPT_L1I_PREFETCH != 0;
  logic [PcW-1:0] saved_successor;
  logic walk;
  logic saved_taken_q;
  logic [OffsetBits-1:0] stride_q;
  // Walk the fallthrough prefix once. The taken candidate shares that prefix
  // through the auxiliary branch itself, then ignores all younger slots.
  logic [OffsetBits-1:0] stride_nt, stride_t;
  logic stop_nt, stop_t;
  always_comb begin
    automatic logic prefix, control_seen, past_aux;
    prefix = 1'b1;
    control_seen = 1'b0;
    past_aux = 1'b0;
    stride_nt = '0;
    stride_t = '0;
    stop_nt = 1'b0;
    stop_t = 1'b0;
    for (int s = 0; s < Width; s++) begin
      prefix &= available[s] && !split_indirect[s] && !(split_control[s] && control_seen);
      if (prefix) begin
        stride_nt = OffsetBits'(offset[s+1]);
        stop_nt = is_serial[s] || fetched[s].trap;
        if (!past_aux) begin
          stride_t = stride_nt;
          stop_t = stop_nt;
        end
      end
      past_aux |= s == 0 ? refresh_primary : fetched[s].auxiliary;
      prefix &= !is_serial[s] && !fetched[s].trap && (!is_control[s] || is_cond[s])
          && !(s == 0 && !refresh_primary && response.predicted_taken);
      control_seen |= is_control[s];
    end
  end
  // Mask the update and hold data independently in each candidate. With a
  // conditional feedback mux, synthesis extracts a common clock enable and
  // moves auxiliary direction onto that enable through the stop logic.
  wire update_stride_nt = recv_ready && !stop_nt;
  wire update_stride_t = recv_ready && !stop_t;
  wire [OffsetBits-1:0] next_stride_nt = (stride_nt & {OffsetBits{update_stride_nt}})
      | (stride_q & {OffsetBits{!update_stride_nt}});
  wire [OffsetBits-1:0] next_stride_t = (stride_t & {OffsetBits{update_stride_t}})
      | (stride_q & {OffsetBits{!update_stride_t}});
  wire [OffsetBits-1:0] next_stride = aux_taken ? next_stride_t : next_stride_nt;
  logic [PcW-1:0] predicted_successor;
  wire [HintBits-1:0] hint_read_index = ifu_bpu.nextpc[HintBits:1]
      ^ ifu_bpu.nextpc[2*HintBits:HintBits+1];
  wire [HintBits-1:0] hint_write_index = response.pc[HintBits:1]
      ^ response.pc[2*HintBits:HintBits+1];
  wire query_match = query_valid_q && query_pc_q == pc_ifu;
  wire request_advance = ResponseStage ? capture_response || response_redirect : recv_ready;
  // Hints may alias or truncate a distant successor. The query-PC check below
  // repairs either case before the corresponding prediction is consumed.
  rapt_ifu_hint_table #(
      .IndexBits(HintBits),
      .DataBits($bits(hint_t))
  ) hints (
      .sram_ctrl_i,
      .clock,
      .clear(reset || cmu_bcast.fence_i),
      .read_index(hint_read_index),
      .read_valid(hint_valid_q),
      .read_data(hint_q),
      .write_valid(hint_write_valid_q),
      .write_index(hint_write_index_q),
      .write_data(hint_write_q)
  );
  assign prediction_ready = saved_valid_q || query_match;
  assign prediction_meta = saved_valid_q ? saved_meta_q : ifu_bpu.tage_meta;
  assign prediction_taken = saved_valid_q ? saved_taken_q : ifu_bpu.taken;
  assign prediction_npc = saved_valid_q ? saved_successor : ifu_bpu.npc;
  logic request_aux_taken;
`ifdef RAPT_FETCH_LOOKAHEAD
  assign ifu_bpu.request_aux_position = hint_q.position;
  assign request_aux_taken = ifu_bpu.request_aux_taken;
`else
  assign request_aux_taken = 1'b0;
`endif
  always_comb begin
    automatic logic prefix, control_seen;
    prefix = 1'b1;
    control_seen = 1'b0;
    hint_train = '0;
    hint_train.tag = hint_tag_of(response.pc);
    // Record the available fallthrough prefix even when the current branch
    // is taken. A cache-line edge may permanently expose fewer than Width
    // instructions; using the maximum window there causes repeated retries.
    for (int s = 0; s < Width; s++) begin
      if (s != 0 && expanded[s][6:0] == `RAPT_OP_JALR__) prefix = 1'b0;
      if (split_control[s] && control_seen) prefix = 1'b0;
      if (prefix && available[s]) hint_train.length = OffsetBits'(offset[s+1]);
      prefix &= available[s] && !is_serial[s] && !fetched[s].trap && (!is_control[s] || is_cond[s]);
      control_seen |= is_control[s];
    end
    hint_train.conditional = secondary_query;
    hint_train.steer = ExactAux && RunAhead && secondary_query && aux_taken;
    hint_train.position = 4'(offset[CountBits'(secondary_index)] - 1);
    hint_train.delta = 22'($signed(branch_delta[secondary_index]));
    for (int s = 0; s < Width; s++) begin
      if (s < fetched_count && expanded[s][6:0] ==
          `RAPT_OP_JAL___
          && !(s == 0 && response.trap)) begin
        hint_train.conditional = 1'b0;
        hint_train.steer = 1'b1;
        hint_train.delta = jal_delta[s];
      end
      if (s < fetched_count && is_pure_ret[s] && !(s == 0 && response.trap)) begin
        hint_train.ret = 1'b1;
      end
    end
    if (ResponseStage) begin
      hint_train.conditional = 1'b0;
      hint_train.steer = 1'b1;
      hint_train.ret = 1'b0;
      hint_train.delta = 22'(nextpc - response.pc);
    end
  end
  // In a demand lookup query_pc_q equals pc_ifu. While a miss holds the
  // demand metadata, the same BTB and packet-hint port can walk later PCs.
  wire [PcW-1:0] hint_pc = RunAhead ? query_pc_q : pc_ifu;
  wire successor_match = hint_valid_q && hint_q.tag == hint_tag_of(hint_pc);
  wire hint_ras_ok = ifu_bpu.ras_valid
      && (!PcIsolation || ifu_bpu.ras_addr[PcW-1] == hint_pc[PcW-1]);
  localparam int SectorBytes = 4 * `RAPT_L1I_REFILL_WORDS;
  wire [PcW-1:0] sequential_hint = hint_pc
      + (successor_match ? PcW'({hint_q.length, 1'b0}) : PcW'({stride_q, 1'b0}));
  wire [PcW-1:0] next_sector = (hint_pc | PcW'(SectorBytes-1)) + 1'b1;
  // Compute the signed target independently of the late auxiliary direction.
  // A full-width add shared with the sequential stride puts the TAGE read
  // ahead of the entire carry chain. Only a wrap changes the upper PC bits.
  localparam int DeltaBits = $bits(hint_q.delta);
  wire [DeltaBits:0] target_lo = {1'b0, hint_pc[DeltaBits-1:0]} + {1'b0, hint_q.delta};
  wire [PcW-DeltaBits-1:0] hint_hi = hint_pc[PcW-1:DeltaBits];
  wire [PcW-DeltaBits-1:0] target_hi = target_lo[DeltaBits] == hint_q.delta[DeltaBits-1]
      ? hint_hi : target_lo[DeltaBits] ? hint_hi + 1'b1 : hint_hi - 1'b1;
  wire [PcW-1:0] hint_target = {target_hi, target_lo[DeltaBits-1:0]};
  `RAPT_SVA_IMPLY(clock, reset, IFU_HINT_SIGNED_TARGET, successor_match,
                  hint_target == hint_pc + PcW'($signed(hint_q.delta)))
  // Exact auxiliary ports stay with the demand bytes. A runahead query
  // can use the direction learned for its own packet in the hint table.
  wire live_aux_direction = hint_q.conditional && !(ExactAux && RunAhead && saved_valid_q);
  wire hint_steer = live_aux_direction ? request_aux_taken : hint_q.steer;
  assign predicted_successor = ifu_bpu.taken ? ifu_bpu.npc
      : successor_match && hint_q.ret && hint_ras_ok ? ifu_bpu.ras_addr
      : successor_match && hint_steer ? hint_target
      : walk && !successor_match ? next_sector : sequential_hint;
  if (RunAhead) begin : g_fdip_walk
    logic [3:0] hops;
    logic [2:0] fallthrough_packets;
    logic query_target_known_q, saved_target_known_q;
    wire stream = &fallthrough_packets;
    wire successor_known = ifu_bpu.taken || successor_match || stream;
    logic leaves_block;
    always_comb begin
      leaves_block = response_stop || response_primary_taken;
      for (int s = 0; s < Width; s++) begin
        leaves_block |= s < fetched_count && is_control[s]
            && (!is_cond[s] || fetched[s].predicted_taken);
      end
    end
    // A cold taken jump provides no evidence about its sequential neighbour.
    // Require a run of fallthrough packets before inventing sequential targets.
    always_ff @(posedge clock) begin
      if (query_match && !saved_valid_q) saved_target_known_q <= successor_known;
      if (reset || redirect_event || !prediction_ready) query_target_known_q <= 1'b0;
      else if (saved_valid_q && !walk) query_target_known_q <= saved_target_known_q;
      else query_target_known_q <= successor_known;
      if (reset || redirect_event || (recv_ready && leaves_block)) fallthrough_packets <= '0;
      else if (recv_ready && !(&fallthrough_packets))
        fallthrough_packets <= fallthrough_packets + 1'b1;
    end
    assign ifu_l1i.fdip_valid = walk && !redirect_event;
    logic [PcW-1:1] saved_q;
    assign walk = saved_valid_q && ifu_l1i.fdip_ready && !hops[3] && !blocked
        && (query_target_known_q || stream);
    assign saved_successor = {saved_q, 1'b0};
    always_ff @(posedge clock) begin
      if (query_match && !saved_valid_q) saved_q <= predicted_successor[PcW-1:1];
      if (reset || redirect_event || request_advance) hops <= '0;
      else if (walk) hops <= successor_known ? hops + 1'b1 : 4'd8;
    end
  end else begin : g_single_target
    assign walk = 1'b0;
    assign ifu_l1i.fdip_valid = 1'b0;
    assign saved_successor = query_pc_q;
  end
  assign ifu_bpu.hold_aux = RunAhead && saved_valid_q;

  assign ifu_l1i.fdip_pc = query_pc_q;
  assign ifu_bpu.nextpc = redirect_event ? redirect_pc
      : !prediction_ready ? pc_ifu : saved_valid_q && !walk ? saved_successor : predicted_successor;
  assign ifu_bpu.pc_update = 1'b1;
  always_ff @(posedge clock) begin
    query_pc_q <= ifu_bpu.nextpc;
    query_valid_q <= 1'b1;
    // Training payload and address cross the same edge; late fetch validity
    // only sets the pending bit. Invalidation cancels both pending generations.
    hint_write_q <= hint_train;
    hint_write_index_q <= hint_write_index;
    hint_write_valid_q <= recv_ready && !response_stop && !reset && !cmu_bcast.fence_i;
    if (packed_pair && ifu_bpu.pair_taken)
      stride_q <= recv_ready ? OffsetBits'(offset[CountBits'(pair_index)+1'b1]) : stride_q;
    else stride_q <= next_stride;
    if (query_match && !saved_valid_q) begin
      saved_valid_q <= 1'b1;
      // Record the demand observation before lending the read port to FDIP.
      saved_taken_q <= ifu_bpu.taken;
      saved_meta_q <= ifu_bpu.tage_meta;
    end
    if (request_advance || redirect_event) saved_valid_q <= 1'b0;
    if (reset) begin
      query_valid_q <= 1'b0;
      saved_valid_q <= 1'b0;
      stride_q <= OffsetBits'(2 * Width);
    end
  end
  assign ifu_l1i.consumed = ResponseStage ? capture_response : recv_ready;
  assign ifu_l1i.cancel = redirect_event || response_kill_younger;
  assign ifu_l1i.pc = pc_ifu;
  assign ifu_l1i.invalid = cmu_bcast.fence_i;
  // Safe speculative L1I read-ahead from registered BPU/hint and FQU-ready
  // state (no cache-data or decode path). L1I accepts speculative read-ahead
  // only when the current PC's SRAM banks are already warmed in IDLE.
  wire ifu_can_advance_reg = !ResponseStage && !saved_valid_q && query_match && !blocked
      && (held_count == 0 || ifu_idu.ready[SlotBits'(held_count - 1'b1)]);
  assign ifu_l1i.prefetch_valid = redirect_event || ifu_can_advance_reg;
  assign ifu_l1i.prefetch_pc = redirect_event ? redirect_pc : predicted_successor;
`ifndef SYNTHESIS
  logic pmu_fetch_fire, pmu_ifu_stall, pmu_ifu_icache_stall, pmu_ifu_empty_stall;
  logic pmu_fetch_response_consume, pmu_fetch_bpu_taken, pmu_fetch_target_steer;
  logic [31:0] pmu_fetch_slots;
  // Compatibility projections for the existing PMU report schema. They are
  // observations of the stream, never functional slot-control signals. All
  // probes sample the same pre-edge state; the simulator reads after the edge.
  logic pmu_fetch_multi_fire, pmu_fetch_first_control, pmu_fetch_aux_conditional;
  logic pmu_fetch_nonfirst_jal_pack, pmu_fetch_nonfirst_cond_pack;
  logic pmu_fetch_n1_unavailable, pmu_fetch_n1_unavailable_unaligned, pmu_fetch_n1_unavailable_l1i;
  logic pmu_fetch_downstream_blocked, pmu_ifu_flush_stall;
  logic
      pmu_ifu_response_after_redirect,
      pmu_ifu_response_after_l1i_gap,
      pmu_ifu_response_bypass_candidate;
`endif
  always_ff @(posedge clock) begin
    if (reset) begin
      pc_ifu_q <= (PcW-1)'(PcW'(`RAPT_PC_INIT) >> 1);
      held_count <= 0;
      blocked <= 1'b0;
`ifndef SYNTHESIS
      pmu_fetch_fire <= 1'b0;
      pmu_fetch_slots <= 0;
      pmu_ifu_stall <= 0;
      pmu_ifu_icache_stall <= 0;
      pmu_ifu_empty_stall <= 0;
      pmu_fetch_response_consume <= 0;
      pmu_fetch_bpu_taken <= 0;
      pmu_fetch_target_steer <= 0;
      pmu_fetch_multi_fire <= '0;
      pmu_fetch_first_control <= '0;
      pmu_fetch_aux_conditional <= '0;
      pmu_fetch_nonfirst_jal_pack <= '0;
      pmu_fetch_nonfirst_cond_pack <= '0;
      pmu_fetch_n1_unavailable <= '0;
      pmu_fetch_n1_unavailable_unaligned <= '0;
      pmu_fetch_n1_unavailable_l1i <= '0;
      pmu_fetch_downstream_blocked <= '0;
      pmu_ifu_flush_stall <= '0;
      pmu_ifu_response_after_redirect <= '0;
      pmu_ifu_response_after_l1i_gap <= '0;
      pmu_ifu_response_bypass_candidate <= '0;
`endif
    end else begin
      // Address generation runs ahead of the response/packing stage. A
      // correction has priority over a speculative next-packet request.
      if (ResponseStage) begin
        if (response_redirect) pc_ifu_q <= nextpc[PcW-1:1];
        else if (capture_response) pc_ifu_q <= request_nextpc[PcW-1:1];
      end
`ifndef SYNTHESIS
      pmu_fetch_multi_fire <= consumed > 1;
      pmu_fetch_first_control <= recv_ready && is_control[0];
      pmu_fetch_aux_conditional <= recv_ready && secondary_query;
      pmu_fetch_nonfirst_jal_pack <= recv_ready && fetched_count > 1
      && expanded[fetched_count-1][6:0] == `RAPT_OP_JAL___;
      pmu_fetch_nonfirst_cond_pack <= recv_ready && secondary_query;
      pmu_fetch_n1_unavailable <= response_valid && !half_valid[2];
      pmu_fetch_n1_unavailable_unaligned <= response_valid && !half_valid[2] && response.pc[1];
      pmu_fetch_n1_unavailable_l1i <= response_valid && !half_valid[2];
      pmu_fetch_downstream_blocked <= held_count != 0 && consumed == 0;
      pmu_ifu_flush_stall <= redirect_event;
      pmu_ifu_response_after_redirect <= redirect_event && ifu_l1i.valid;
      pmu_ifu_response_after_l1i_gap <= recv_ready && held_count == 0;
      pmu_ifu_response_bypass_candidate <= recv_ready && held_count == 0 && !is_control[0];
      pmu_fetch_fire <= consumed != 0;
      pmu_fetch_slots <= consumed;
      pmu_ifu_stall <= held_count == 0 && ifu_idu.ready[0];
      pmu_ifu_icache_stall <= held_count == 0 && !blocked && !response_valid && !ifu_l1i.valid;
      pmu_ifu_empty_stall <= blocked;
      pmu_fetch_response_consume <= recv_ready;
      pmu_fetch_bpu_taken <= recv_ready && response_primary_taken;
      pmu_fetch_target_steer <= recv_ready
          && nextpc != response.pc + PcW'(2 * offset[fetched_count]);
`endif
      if (redirect_event) begin
        pc_ifu_q <= redirect_pc[PcW-1:1];
        held_count <= 0;
        blocked <= 1'b0;
      end else if (recv_ready) begin
        if (!ResponseStage) pc_ifu_q <= nextpc[PcW-1:1];
        held_count <= CountBits'(fetched_count);
        for (int s = 0; s < Width; s++) begin
          if (s < fetched_count && (is_serial[s] || fetched[s].trap)) blocked <= 1'b1;
        end
      end else begin
        held_count <= CountBits'(32'(held_count) - consumed);
      end
    end
  end
  // A free payload bank can sample even a missing/faulted fetch. Only the
  // count above publishes it. Translation/hit/prediction validity therefore
  // cannot fan out to the wide packet register's capture enable.
  always_ff @(posedge clock) begin
    for (int s = 0; s < Width; s++) begin
      if (32'(held_count) == consumed) held[s] <= fetched[s];
      else if (!WholePacket && s + consumed < 32'(held_count)) held[s] <= held[s+consumed];
    end
  end
`ifdef RAPT_SVA_ACTIVE
  logic ref_history_valid, ref_history_taken, ref_history_pc_bit;
  logic [15:1] ref_history_pc;
  always_comb begin
    ref_history_valid = 0;
    ref_history_taken = 0;
    ref_history_pc_bit = 0;
    ref_history_pc = '0;
    for (int s = 0; s < Width; s++)
    if (recv_ready && s < fetched_count && is_cond[s] && !fetched[s].trap
        && !(expanded[s][14:12] inside {3'b010, 3'b011})) begin
      ref_history_valid = 1;
      ref_history_taken = fetched[s].predicted_taken;
      ref_history_pc_bit = fetched[s].pc[1];
      ref_history_pc = fetched[s].pc[15:1];
    end
  end
  wire history_matches = {ifu_bpu.history_valid, ifu_bpu.history_pc_bit, ifu_bpu.history_pc,
                          ifu_bpu.history_taken}
      == {ref_history_valid, ref_history_pc_bit, ref_history_pc, ref_history_taken};
  `RAPT_SVA(clock, reset, IFU_HISTORY_AUX_INDEPENDENT, history_matches)
  wire [OffsetBits-1:0] ref_stride = reset ? OffsetBits'(2 * Width)
      : recv_ready && !response_stop ? OffsetBits'(offset[fetched_count]) : stride_q;
  `RAPT_SVA(clock, reset, IFU_STRIDE_EQUIVALENT, stride_q == $past(ref_stride))
`endif
  if ((Width & (Width + 1)) != 0) begin : g_count_range
    `RAPT_SVA(clock, reset, IFU_RESIDENT_COUNT_BOUND, 32'(held_count) <= Width)
  end
  `RAPT_SVA(clock, reset, IFU_COUNT_BOUNDS, consumed <= 32'(held_count) && fetched_count <= Width)
  `RAPT_SVA_IMPLY(clock, reset, IFU_SAVED_QUERY_CAPTURE, saved_valid_q && !$past(saved_valid_q),
                  saved_successor == $past(predicted_successor))
  `RAPT_SVA_IMPLY(clock, reset, IFU_SAVED_QUERY_HOLD, saved_valid_q && $past(saved_valid_q),
                  $stable(saved_successor))
  `RAPT_SVA_IMPLY(clock, reset, IFU_RECOVERY_NO_RESPONSE_ACCEPT, recovery.redirect_valid,
                  !recv_ready && !ifu_bpu.history_valid)
  `RAPT_SVA_IMPLY(clock, reset, IFU_STABLE_REDIRECT_KEEPS_PC,
                  cmu_bcast.flush_redirect && cmu_bcast.fetch_context_stable && !$past
                  (recovery.preserve_fetch), cmu_bcast.redirect_pc == $past(cmu_bcast.cpc)
                  && pc_ifu == cmu_bcast.redirect_pc && !redirect_event)
  `RAPT_SVA_IMPLY(clock, reset, IFU_RECOVERY_NO_STREAM_OUTPUT, recovery.redirect_valid,
                  !ifu_idu.valid[0])
  `RAPT_SVA_IMPLY(clock, reset, IFU_RESPONSE_NO_WRONG_PACKET, response_redirect,
                  !capture_response && ifu_l1i.cancel)
  `RAPT_SVA_IMPLY(clock, reset, IFU_RESPONSE_NO_OVERWRITE, capture_response, response_count_q < 2)
  `RAPT_SVA(clock, reset, IFU_RESPONSE_COUNT_BOUND, response_count_q <= 2)
  `RAPT_SVA_IMPLY(clock, reset, IFU_RESPONSE_NO_UNDERFLOW, pop_response, response_valid_q)
  `RAPT_SVA_IMPLY(clock, reset, IFU_RESPONSE_FULL_STOPS_CAPTURE, response_count_q == 2,
                  !capture_response)
endmodule
