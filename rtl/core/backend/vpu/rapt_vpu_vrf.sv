`include "rapt_sva.svh"

// Architectural VRF storage: 32*VLEN bits striped across independent 1R1W
// simple-dual-port banks. Linear word k maps to bank k%Banks and row k/Banks.
// Register layout is byte-stable and independent of SEW/LMUL; the scheduler
// owns addressing. Writes complete at request acceptance and never block on a
// stalled read response. Reads have a one-entry response slot per bank and
// stall for one cycle if the write port targets the same row in the same
// bank, preventing cross-port SRAM address collisions. Reset drops response
// validity; it does not initialize architectural data.
module rapt_vpu_vrf #(
    parameter int VLEN = 128,
    parameter int BankBits = 64,
    parameter int Banks = 2,
    // The dual-pipe arbiter reserves response slots and excludes collisions.
    parameter bit PreArbitrated = 0,
    parameter int RowBits = $clog2(32 * VLEN / BankBits / Banks)
) (
    input  rapt_pkg::sram_ctrl_t                 sram_ctrl_i,
    input  logic                                 clock,
    input  logic                                 reset,
    input  logic [Banks-1:0]                     rd_valid,
    output logic [Banks-1:0]                     rd_ready,
    input  logic [Banks-1:0][RowBits-1:0]        rd_row,
    output logic [Banks-1:0]                     rsp_valid,
    input  logic [Banks-1:0]                     rsp_ready,
    output logic [Banks-1:0][BankBits-1:0]       rsp_rdata,
    input  logic [Banks-1:0]                     wr_valid,
    output logic [Banks-1:0]                     wr_ready,
    input  logic [Banks-1:0][RowBits-1:0]        wr_row,
    input  logic [Banks-1:0][BankBits-1:0]       wr_wdata,
    input  logic [Banks-1:0][BankBits/8-1:0]     wr_be
);
  if (VLEN < 32 || VLEN > 65536 || (VLEN & (VLEN-1)) != 0
      || BankBits < 8 || (BankBits & (BankBits-1)) != 0
      || Banks < 1 || (Banks & (Banks-1)) != 0
      || 32*VLEN % (BankBits*Banks) != 0
      || 32*VLEN/(BankBits*Banks) < 2
      || (1 << RowBits) != 32*VLEN/(BankBits*Banks)) begin : g_bad_config
    initial $fatal(1, "Unsupported VPU VRF geometry");
  end

  for (genvar b = 0; b < Banks; b++) begin : g_bank
    logic wr_fire, raw_hazard, rd_fire;
    // In the dual-pipe connection, keep synchronous reset local to the two
    // SRAM enables. Feeding it back through ready would re-run arbitration,
    // the scoreboard lookup and the full-row address mux on the same edge.
    assign wr_ready[b] = PreArbitrated || !reset;
    assign wr_fire = wr_valid[b] && !reset;
    assign raw_hazard = wr_valid[b] && (rd_row[b] == wr_row[b]);
    assign rd_ready[b] = PreArbitrated
        || (!reset && (!rsp_valid[b] || rsp_ready[b]) && !raw_hazard);
    assign rd_fire = rd_valid[b] && rd_ready[b] && !reset;
    rapt_sram_1r1w #(
        .ADDR_WIDTH(RowBits),
        .DATA_WIDTH(BankBits),
        .USE_BWE(1)
    ) u_sram (
        .sram_ctrl_i(sram_ctrl_i),
        .clock(clock),
        .ren(rd_fire),
        .raddr(rd_row[b]),
        .rdata(rsp_rdata[b]),
        .wen(wr_fire),
        .waddr(wr_row[b]),
        .wdata(wr_wdata[b]),
        .bwe(wr_be[b])
    );
    always_ff @(posedge clock) begin
      if (reset) rsp_valid[b] <= 1'b0;
      else if (!rsp_valid[b] || rsp_ready[b]) rsp_valid[b] <= rd_fire;
    end
    `RAPT_SVA_NEXT(clock, reset, VPU_VRF_RESPONSE_HOLD, rsp_valid[b] && !rsp_ready[b],
                   rsp_valid[b] && $stable(rsp_rdata[b]))
    `RAPT_SVA_IMPLY(clock, reset, VPU_VRF_STALL_EXCLUDES_READ, rsp_valid[b] && !rsp_ready[b],
                    !rd_fire)
    `RAPT_SVA(clock, reset, VPU_VRF_NO_SAME_ADDR_RW,
              !(rd_fire && wr_fire && rd_row[b] == wr_row[b]))
  end
endmodule
