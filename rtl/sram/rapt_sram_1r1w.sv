/**
 * rapt_sram_1r1w - Simple-dual-port (SDP) SRAM behavioral model (1R + 1W)
 *
 * One dedicated write port and one dedicated synchronous read port sharing
 * one memory array. Maps natively to FPGA Simple-Dual-Port Block RAM
 * (e.g., UltraScale+ RAMB36E2 SDP with byte write enables) and foundry 1R1W
 * register-file/SRAM macros with zero extra BRAM blocks over 1RW.
 *
 * Timing contract:
 *   - Write: mem[waddr] updated on posedge clock when wen=1 (masked by bwe
 *     when USE_BWE=1).
 *   - Read : rdata registered on posedge clock when ren=1, i.e. valid the
 *     cycle AFTER raddr was presented. When ren is low, rdata holds its
 *     previous value even if the write port writes in the same cycle.
 *   - The caller must avoid same-cycle same-address read and write
 *     (ren && wen && raddr == waddr): cross-port collision behavior is
 *     device-dependent on both FPGA BRAM and SRAM macros.
 *
 * Parameters:
 *   ADDR_WIDTH - Address width (depth = 2^ADDR_WIDTH)
 *   DATA_WIDTH - Data width in bits
 */
/* verilator lint_off WIDTHEXPAND */
module rapt_sram_1r1w #(
    parameter int ADDR_WIDTH  = 5,
    parameter int DATA_WIDTH  = 64,
    parameter int INST_ID     = 0,
    parameter bit USE_BWE     = 0,
    parameter bit PREFER_URAM = 0
) (
    input  rapt_pkg::sram_ctrl_t    sram_ctrl_i,
    input  logic                    clock,
    input  logic                    ren,
    input  logic [ADDR_WIDTH-1:0]   raddr,
    output logic [DATA_WIDTH-1:0]   rdata,
    input  logic                    wen,
    input  logic [ADDR_WIDTH-1:0]   waddr,
    input  logic [DATA_WIDTH-1:0]   wdata,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [DATA_WIDTH/8-1:0] bwe
    /* verilator lint_on UNUSEDSIGNAL */
);
  localparam int DEPTH = 2 ** ADDR_WIDTH;

`ifdef RAPT_USE_SRAM_MACRO
  generate
    if (DEPTH == 32 && DATA_WIDTH == 64) begin : g_32x64
      rapt_openram_1r1w_32x64 u_sram (
          .ctrl  (sram_ctrl_i),
          .clk0  (clock),
          .csb0  (~wen),
          .web0  (~wen),
          .wmask0(USE_BWE ? bwe : {(DATA_WIDTH / 8) {1'b1}}),
          .addr0 (waddr),
          .din0  (wdata),
          .clk1  (clock),
          .csb1  (~ren),
          .addr1 (raddr),
          .dout1 (rdata)
      );
    end else if (DEPTH == 64 && DATA_WIDTH == 64) begin : g_64x64
      rapt_openram_1r1w_64x64 u_sram (
          .ctrl  (sram_ctrl_i),
          .clk0  (clock),
          .csb0  (~wen),
          .web0  (~wen),
          .wmask0(USE_BWE ? bwe : {(DATA_WIDTH / 8) {1'b1}}),
          .addr0 (waddr),
          .din0  (wdata),
          .clk1  (clock),
          .csb1  (~ren),
          .addr1 (raddr),
          .dout1 (rdata)
      );
    end else if (!USE_BWE && DATA_WIDTH >= 40 && DATA_WIDTH <= 42 &&
                 (DEPTH == 512 || DEPTH == 1024 || DEPTH == 2048)) begin : g_full_word
      // The IFU stores 40..42 bits depending on PC and fetch window widths.
      // Use one full-word mask and pad only at the physical macro boundary.
      logic [41:0] macro_data;
      assign rdata = DATA_WIDTH'(macro_data);
      if (DEPTH == 512) begin : g_512x42
        rapt_openram_1r1w_512x42 u_sram (
            .ctrl  (sram_ctrl_i),
            .clk0  (clock),
            .csb0  (~wen),
            .web0  (~wen),
            .wmask0(1'b1),
            .addr0 (waddr),
            .din0  (42'(wdata)),
            .clk1  (clock),
            .csb1  (~ren),
            .addr1 (raddr),
            .dout1 (macro_data)
        );
      end else if (DEPTH == 1024) begin : g_1024x42
        rapt_openram_1r1w_1024x42 u_sram (
            .ctrl  (sram_ctrl_i),
            .clk0  (clock),
            .csb0  (~wen),
            .web0  (~wen),
            .wmask0(1'b1),
            .addr0 (waddr),
            .din0  (42'(wdata)),
            .clk1  (clock),
            .csb1  (~ren),
            .addr1 (raddr),
            .dout1 (macro_data)
        );
      end else begin : g_2048x42
        rapt_openram_1r1w_2048x42 u_sram (
            .ctrl  (sram_ctrl_i),
            .clk0  (clock),
            .csb0  (~wen),
            .web0  (~wen),
            .wmask0(1'b1),
            .addr0 (waddr),
            .din0  (42'(wdata)),
            .clk1  (clock),
            .csb1  (~ren),
            .addr1 (raddr),
            .dout1 (macro_data)
        );
      end
    end else if (DEPTH == 8 && DATA_WIDTH == 64) begin : g_8x64
      rapt_openram_1r1w_8x64 u_sram (
          .ctrl  (sram_ctrl_i),
          .clk0  (clock),
          .csb0  (~wen),
          .web0  (~wen),
          .wmask0(USE_BWE ? bwe : {(DATA_WIDTH / 8) {1'b1}}),
          .addr0 (waddr),
          .din0  (wdata),
          .clk1  (clock),
          .csb1  (~ren),
          .addr1 (raddr),
          .dout1 (rdata)
      );
    end else if (DEPTH == 32 && DATA_WIDTH == 80) begin : g_32x80
      rapt_openram_1r1w_32x80 u_sram (
          .ctrl  (sram_ctrl_i),
          .clk0  (clock),
          .csb0  (~wen),
          .web0  (~wen),
          .wmask0(USE_BWE ? bwe : {(DATA_WIDTH / 8) {1'b1}}),
          .addr0 (waddr),
          .din0  (wdata),
          .clk1  (clock),
          .csb1  (~ren),
          .addr1 (raddr),
          .dout1 (rdata)
      );
    end else if (DEPTH == 128 && DATA_WIDTH == 32) begin : g_128x32
      rapt_openram_1r1w_128x32 u_sram (
          .ctrl  (sram_ctrl_i),
          .clk0  (clock),
          .csb0  (~wen),
          .web0  (~wen),
          .wmask0(USE_BWE ? bwe : {(DATA_WIDTH / 8) {1'b1}}),
          .addr0 (waddr),
          .din0  (wdata),
          .clk1  (clock),
          .csb1  (~ren),
          .addr1 (raddr),
          .dout1 (rdata)
      );
    end else if (DEPTH == 128 && DATA_WIDTH == 48) begin : g_128x48
      rapt_openram_1r1w_128x48 u_sram (
          .ctrl  (sram_ctrl_i),
          .clk0  (clock),
          .csb0  (~wen),
          .web0  (~wen),
          .wmask0(USE_BWE ? bwe : {(DATA_WIDTH / 8) {1'b1}}),
          .addr0 (waddr),
          .din0  (wdata),
          .clk1  (clock),
          .csb1  (~ren),
          .addr1 (raddr),
          .dout1 (rdata)
      );
    end else if (DEPTH == 128 && DATA_WIDTH == 64) begin : g_128x64
      rapt_openram_1r1w_128x64 u_sram (
          .ctrl  (sram_ctrl_i),
          .clk0  (clock),
          .csb0  (~wen),
          .web0  (~wen),
          .wmask0(USE_BWE ? bwe : {(DATA_WIDTH / 8) {1'b1}}),
          .addr0 (waddr),
          .din0  (wdata),
          .clk1  (clock),
          .csb1  (~ren),
          .addr1 (raddr),
          .dout1 (rdata)
      );
    end else if (DEPTH == 256 && DATA_WIDTH == 64) begin : g_256x64
      rapt_openram_1r1w_256x64 u_sram (
          .ctrl  (sram_ctrl_i),
          .clk0  (clock),
          .csb0  (~wen),
          .web0  (~wen),
          .wmask0(USE_BWE ? bwe : {(DATA_WIDTH / 8) {1'b1}}),
          .addr0 (waddr),
          .din0  (wdata),
          .clk1  (clock),
          .csb1  (~ren),
          .addr1 (raddr),
          .dout1 (rdata)
      );
    end else begin : g_unsupported
      rapt_unsupported_sram_shape #(
          .DEPTH(DEPTH),
          .DATA_WIDTH(DATA_WIDTH),
          .USE_BWE(USE_BWE)
      ) u_unsupported_sram_shape ();
      assign rdata = 'x;
    end
  endgenerate
`else
  /* verilator lint_off UNUSEDPARAM */
  localparam int InstanceIdUnused = INST_ID;
  localparam bit PreferUramUnused = PREFER_URAM;
  /* verilator lint_on UNUSEDPARAM */
  wire unused_sram_ctrl = ^sram_ctrl_i;
  (* ram_style = PREFER_URAM ? "ultra" : "auto" *) logic [DATA_WIDTH-1:0] mem[DEPTH];

  generate
    if (USE_BWE) begin : g_write_bwe
      always_ff @(posedge clock) begin
        if (wen) begin
          for (int b = 0; b < DATA_WIDTH / 8; b++) begin
            if (bwe[b]) mem[waddr][b*8+:8] <= wdata[b*8+:8];
          end
        end
      end
    end else begin : g_write_full
      always_ff @(posedge clock) begin
        if (wen) mem[waddr] <= wdata;
      end
    end
  endgenerate

  always_ff @(posedge clock) begin
    if (ren) rdata <= mem[raddr];
  end
`endif

endmodule
