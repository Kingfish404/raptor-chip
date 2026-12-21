/**
 * rapt_sram_1rw - Single-port SRAM behavioral model (1 shared Read/Write port)
 *
 * Standard single-port SRAM wrapper for cache data/tag arrays. One address
 * port is time-shared between reads and writes; the parent must arbitrate.
 * This matches real foundry single-port SRAM macros and FPGA simple-dual/
 * single-port Block RAM, and replaces the legacy 1R1W wrapper so that the
 * design ports cleanly onto the smallest real macros.
 *
 * Timing contract (matches real macros AND BRAM inference):
 *   - Write: mem[addr] updated on posedge clock when wen=1.
 *   - Read : rdata registered on posedge clock when en && !wen, i.e. valid
 *     the cycle AFTER the address was presented. When en is low or a write
 *     is performed, rdata holds its previous value.
 *   - The shared port performs either a read or a write in one cycle. Parents
 *     that need write-to-read forwarding must implement an explicit bypass.
 *
 * To use real SRAM macros, define RAPT_USE_SRAM_MACRO and select the
 * pre-characterised OpenRAM single-port macro by (DEPTH, DATA_WIDTH).
 *
 * Parameters:
 *   ADDR_WIDTH - Address width (depth = 2^ADDR_WIDTH)
 *   DATA_WIDTH - Data width in bits
 */
/* verilator lint_off WIDTHEXPAND */
module rapt_sram_1rw #(
    parameter int ADDR_WIDTH = 7,
    parameter int DATA_WIDTH = 32,
    parameter int INST_ID    = 0,  // Compatibility parameter; instance API is stable
    parameter bit USE_BWE = 0,  // Enable byte write enables
    parameter bit PREFER_URAM = 0  // Hint FPGA UltraRAM for large 64b+ banks
) (
    input  rapt_pkg::sram_ctrl_t                    sram_ctrl_i,
    input  logic                  clock,
    input  logic                  en,    // chip-select for the shared port
    input  logic                  wen,   // 1 = write, 0 = read
    input  logic [ADDR_WIDTH-1:0] addr,
    output logic [DATA_WIDTH-1:0] rdata,
    input  logic [DATA_WIDTH-1:0] wdata,
    // Byte write enables (when USE_BWE=1)
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [DATA_WIDTH/8-1:0] bwe
    /* verilator lint_on UNUSEDSIGNAL */
);
  localparam int DEPTH = 2 ** ADDR_WIDTH;

`ifdef RAPT_USE_SRAM_MACRO
  // ============================================================
  // OpenRAM-generated single-port (1RW) SRAM macro instantiation
  // ============================================================
  // Selects a pre-characterised OpenRAM macro by (DEPTH, DATA_WIDTH) so
  // that Yosys reads only a blackbox stub and OpenSTA gets timing from
  // the OpenRAM-produced Liberty file. Macros are generated under
  //   $(RAPTOR_HOME)/sim/sram/build/<PLATFORM>/macro/
  // and registered as blackboxes in
  //   $(RAPTOR_HOME)/sim/sram/wrappers/rapt_sram_blackbox.v
  //
  // A single shared port performs a read or a write. Output holds on writes
  // and while disabled, as specified by the functional macro contract.
  // ============================================================
  generate
    if (DEPTH == 2 && DATA_WIDTH == 32) begin : g_2x32
      rapt_openram_1rw_2x32 u_sram (
          .ctrl  (sram_ctrl_i),
          .clk0(clock),
          .csb0(~en),
          .web0(~wen),
          .wmask0(USE_BWE ? bwe : {(DATA_WIDTH/8){1'b1}}),
          .addr0(addr),
          .din0(wdata),
          .dout0(rdata)
      );
    end else if (DEPTH == 8 && DATA_WIDTH == 32) begin : g_8x32
      rapt_openram_1rw_8x32 u_sram (
          .ctrl  (sram_ctrl_i),
          .clk0(clock),
          .csb0(~en),
          .web0(~wen),
          .wmask0(USE_BWE ? bwe : {(DATA_WIDTH/8){1'b1}}),
          .addr0(addr),
          .din0(wdata),
          .dout0(rdata)
      );
    end else if (DEPTH == 32 && DATA_WIDTH == 32) begin : g_32x32
      rapt_openram_1rw_32x32 u_sram (
          .ctrl  (sram_ctrl_i),
          .clk0(clock),
          .csb0(~en),
          .web0(~wen),
          .wmask0(USE_BWE ? bwe : {(DATA_WIDTH/8){1'b1}}),
          .addr0(addr),
          .din0(wdata),
          .dout0(rdata)
      );
    end else if (DEPTH == 64 && DATA_WIDTH == 32) begin : g_64x32
      rapt_openram_1rw_64x32 u_sram (
          .ctrl  (sram_ctrl_i),
          .clk0(clock),
          .csb0(~en),
          .web0(~wen),
          .wmask0(USE_BWE ? bwe : {(DATA_WIDTH/8){1'b1}}),
          .addr0(addr),
          .din0(wdata),
          .dout0(rdata)
      );
    end else if (DEPTH == 16 && DATA_WIDTH == 32) begin : g_16x32
      rapt_openram_1rw_16x32 u_sram (
          .ctrl  (sram_ctrl_i),
          .clk0(clock),
          .csb0(~en),
          .web0(~wen),
          .wmask0(USE_BWE ? bwe : {(DATA_WIDTH/8){1'b1}}),
          .addr0(addr),
          .din0(wdata),
          .dout0(rdata)
      );
    end else if (DEPTH == 16 && DATA_WIDTH == 64) begin : g_16x64
      rapt_openram_1rw_16x64 u_sram (
          .ctrl  (sram_ctrl_i),
          .clk0(clock),
          .csb0(~en),
          .web0(~wen),
          .wmask0(USE_BWE ? bwe : {(DATA_WIDTH/8){1'b1}}),
          .addr0(addr),
          .din0(wdata),
          .dout0(rdata)
      );
    end else if (DEPTH == 2 && DATA_WIDTH == 64) begin : g_2x64
      rapt_openram_1rw_2x64 u_sram (
          .ctrl  (sram_ctrl_i),
          .clk0(clock),
          .csb0(~en),
          .web0(~wen),
          .wmask0(USE_BWE ? bwe : {(DATA_WIDTH/8){1'b1}}),
          .addr0(addr),
          .din0(wdata),
          .dout0(rdata)
      );
    end else if (DEPTH == 4 && DATA_WIDTH == 64) begin : g_4x64
      rapt_openram_1rw_4x64 u_sram (
          .ctrl  (sram_ctrl_i),
          .clk0(clock),
          .csb0(~en),
          .web0(~wen),
          .wmask0(USE_BWE ? bwe : {(DATA_WIDTH/8){1'b1}}),
          .addr0(addr),
          .din0(wdata),
          .dout0(rdata)
      );
    end else if (DEPTH == 8 && DATA_WIDTH == 64) begin : g_8x64
      rapt_openram_1rw_8x64 u_sram (
          .ctrl  (sram_ctrl_i),
          .clk0(clock),
          .csb0(~en),
          .web0(~wen),
          .wmask0(USE_BWE ? bwe : {(DATA_WIDTH/8){1'b1}}),
          .addr0(addr),
          .din0(wdata),
          .dout0(rdata)
      );
    end else if (DEPTH == 32 && DATA_WIDTH == 64) begin : g_32x64
      rapt_openram_1rw_32x64 u_sram (
          .ctrl  (sram_ctrl_i),
          .clk0(clock),
          .csb0(~en),
          .web0(~wen),
          .wmask0(USE_BWE ? bwe : {(DATA_WIDTH/8){1'b1}}),
          .addr0(addr),
          .din0(wdata),
          .dout0(rdata)
      );
    end else if (DEPTH == 64 && DATA_WIDTH == 64) begin : g_64x64
      rapt_openram_1rw_64x64 u_sram (
          .ctrl  (sram_ctrl_i),
          .clk0(clock),
          .csb0(~en),
          .web0(~wen),
          .wmask0(USE_BWE ? bwe : {(DATA_WIDTH/8){1'b1}}),
          .addr0(addr),
          .din0(wdata),
          .dout0(rdata)
      );
    end else if (DEPTH == 128 && DATA_WIDTH == 64) begin : g_128x64
      rapt_openram_1rw_128x64 u_sram (
          .ctrl  (sram_ctrl_i),
          .clk0(clock),
          .csb0(~en),
          .web0(~wen),
          .wmask0(USE_BWE ? bwe : {(DATA_WIDTH/8){1'b1}}),
          .addr0(addr),
          .din0(wdata),
          .dout0(rdata)
      );
    end else if (DEPTH == 256 && DATA_WIDTH == 64) begin : g_256x64
      rapt_openram_1rw_256x64 u_sram (
          .ctrl  (sram_ctrl_i),
          .clk0(clock),
          .csb0(~en),
          .web0(~wen),
          .wmask0(USE_BWE ? bwe : {(DATA_WIDTH/8){1'b1}}),
          .addr0(addr),
          .din0(wdata),
          .dout0(rdata)
      );
    end else if (DEPTH == 512 && DATA_WIDTH == 64) begin : g_512x64
      rapt_openram_1rw_512x64 u_sram (
          .ctrl  (sram_ctrl_i),
          .clk0(clock),
          .csb0(~en),
          .web0(~wen),
          .wmask0(USE_BWE ? bwe : {(DATA_WIDTH/8){1'b1}}),
          .addr0(addr),
          .din0(wdata),
          .dout0(rdata)
      );
    end else if (DEPTH == 512 && DATA_WIDTH == 32) begin : g_512x32
      rapt_openram_1rw_512x32 u_sram (
          .ctrl  (sram_ctrl_i),
          .clk0(clock),
          .csb0(~en),
          .web0(~wen),
          .wmask0(USE_BWE ? bwe : {(DATA_WIDTH/8){1'b1}}),
          .addr0(addr),
          .din0(wdata),
          .dout0(rdata)
      );
    end else if (DEPTH == 512 && DATA_WIDTH == 22 && !USE_BWE) begin : g_512x22
      rapt_openram_1rw_512x22 u_sram (
          .ctrl(sram_ctrl_i),
          .clk0(clock),
          .csb0(~en),
          .web0(~wen),
          .wmask0(1'b1),
          .addr0(addr),
          .din0(wdata),
          .dout0(rdata)
      );
    end else if (DEPTH == 1024 && DATA_WIDTH == 22) begin : g_1024x22
      if (USE_BWE) begin : g_unsupported_bwe
        rapt_unsupported_sram_shape #(
            .DEPTH(DEPTH),
            .DATA_WIDTH(DATA_WIDTH),
            .USE_BWE(USE_BWE)
        ) u_unsupported_sram_shape ();
        assign rdata = 'x;
      end else begin : g_full_word
        // The directory stores one 22-bit BOOM metadata entry per word.
        rapt_openram_1rw_1024x22 u_sram (
            .ctrl  (sram_ctrl_i),
            .clk0(clock),
            .csb0(~en),
            .web0(~wen),
            .wmask0(1'b1),
            .addr0(addr),
            .din0(wdata),
            .dout0(rdata)
        );
      end
    end else if (DEPTH == 1024 && DATA_WIDTH == 32) begin : g_1024x32
      rapt_openram_1rw_1024x32 u_sram (
          .ctrl  (sram_ctrl_i),
          .clk0(clock),
          .csb0(~en),
          .web0(~wen),
          .wmask0(USE_BWE ? bwe : {(DATA_WIDTH/8){1'b1}}),
          .addr0(addr),
          .din0(wdata),
          .dout0(rdata)
      );
    end else if (DEPTH == 1024 && DATA_WIDTH == 64) begin : g_1024x64
      rapt_openram_1rw_1024x64 u_sram (
          .ctrl  (sram_ctrl_i),
          .clk0(clock),
          .csb0(~en),
          .web0(~wen),
          .wmask0(USE_BWE ? bwe : {(DATA_WIDTH/8){1'b1}}),
          .addr0(addr),
          .din0(wdata),
          .dout0(rdata)
      );
    end else if (DEPTH == 2 && DATA_WIDTH == 128) begin : g_2x128
      rapt_openram_1rw_2x128 u_sram (
          .ctrl  (sram_ctrl_i),
          .clk0(clock),
          .csb0(~en),
          .web0(~wen),
          .wmask0(USE_BWE ? bwe : {(DATA_WIDTH/8){1'b1}}),
          .addr0(addr),
          .din0(wdata),
          .dout0(rdata)
      );
    end else if (DEPTH == 8 && DATA_WIDTH == 128) begin : g_8x128
      rapt_openram_1rw_8x128 u_sram (
          .ctrl  (sram_ctrl_i),
          .clk0(clock),
          .csb0(~en),
          .web0(~wen),
          .wmask0(USE_BWE ? bwe : {(DATA_WIDTH/8){1'b1}}),
          .addr0(addr),
          .din0(wdata),
          .dout0(rdata)
      );
    end else if (DEPTH == 16 && DATA_WIDTH == 128) begin : g_16x128
      rapt_openram_1rw_16x128 u_sram (
          .ctrl  (sram_ctrl_i),
          .clk0(clock),
          .csb0(~en),
          .web0(~wen),
          .wmask0(USE_BWE ? bwe : {(DATA_WIDTH/8){1'b1}}),
          .addr0(addr),
          .din0(wdata),
          .dout0(rdata)
      );
    end else if (DEPTH == 32 && DATA_WIDTH == 128) begin : g_32x128
      rapt_openram_1rw_32x128 u_sram (
          .ctrl  (sram_ctrl_i),
          .clk0(clock),
          .csb0(~en),
          .web0(~wen),
          .wmask0(USE_BWE ? bwe : {(DATA_WIDTH/8){1'b1}}),
          .addr0(addr),
          .din0(wdata),
          .dout0(rdata)
      );
    end else if (DEPTH == 64 && DATA_WIDTH == 128) begin : g_64x128
      rapt_openram_1rw_64x128 u_sram (
          .ctrl  (sram_ctrl_i),
          .clk0(clock),
          .csb0(~en),
          .web0(~wen),
          .wmask0(USE_BWE ? bwe : {(DATA_WIDTH/8){1'b1}}),
          .addr0(addr),
          .din0(wdata),
          .dout0(rdata)
      );
    end else if (DEPTH == 512 && DATA_WIDTH == 128) begin : g_512x128
      // Quad-banked L1I data of the large preset (512 sets).
      rapt_openram_1rw_512x128 u_sram (
          .ctrl  (sram_ctrl_i),
          .clk0(clock),
          .csb0(~en),
          .web0(~wen),
          .wmask0(USE_BWE ? bwe : {(DATA_WIDTH/8){1'b1}}),
          .addr0(addr),
          .din0(wdata),
          .dout0(rdata)
      );
    end else if (DEPTH == 1024 && DATA_WIDTH == 128) begin : g_1024x128
      // Quad-banked L1I data in the 128 KiB cache presets.
      rapt_openram_1rw_1024x128 u_sram (
          .ctrl  (sram_ctrl_i),
          .clk0(clock),
          .csb0(~en),
          .web0(~wen),
          .wmask0(USE_BWE ? bwe : {(DATA_WIDTH/8){1'b1}}),
          .addr0(addr),
          .din0(wdata),
          .dout0(rdata)
      );
    end else if (DEPTH == 2048 && DATA_WIDTH == 32) begin : g_2048x32
      rapt_openram_1rw_2048x32 u_sram (
          .ctrl  (sram_ctrl_i),
          .clk0(clock),
          .csb0(~en),
          .web0(~wen),
          .wmask0(USE_BWE ? bwe : {(DATA_WIDTH/8){1'b1}}),
          .addr0(addr),
          .din0(wdata),
          .dout0(rdata)
      );
    end else if (DEPTH == 2048 && DATA_WIDTH == 64) begin : g_2048x64
      rapt_openram_1rw_2048x64 u_sram (
          .ctrl  (sram_ctrl_i),
          .clk0(clock),
          .csb0(~en),
          .web0(~wen),
          .wmask0(USE_BWE ? bwe : {(DATA_WIDTH/8){1'b1}}),
          .addr0(addr),
          .din0(wdata),
          .dout0(rdata)
      );
    end else if (DEPTH == 4096 && DATA_WIDTH == 64) begin : g_4096x64
      rapt_openram_1rw_4096x64 u_sram (
          .ctrl  (sram_ctrl_i),
          .clk0(clock),
          .csb0(~en),
          .web0(~wen),
          .wmask0(USE_BWE ? bwe : {(DATA_WIDTH/8){1'b1}}),
          .addr0(addr),
          .din0(wdata),
          .dout0(rdata)
      );
    end else if ((DEPTH == 8192 || DEPTH == 16384) && DATA_WIDTH == 64) begin : g_segmented
      localparam int Segments = DEPTH / 4096;
      localparam int SegmentBits = ADDR_WIDTH - 12;
      logic [SegmentBits-1:0] read_segment;
      logic [63:0] segment_rdata[Segments];
      always_ff @(posedge clock) begin
        if (en && !wen) read_segment <= addr[ADDR_WIDTH-1:12];
      end
      for (genvar segment = 0; segment < Segments; segment++) begin : g_segment
        rapt_openram_1rw_4096x64 u_sram (
            .ctrl  (sram_ctrl_i),
            .clk0(clock),
            .csb0(~(en && addr[ADDR_WIDTH-1:12] == SegmentBits'(segment))),
            .web0(~wen),
            .wmask0(USE_BWE ? bwe : {(DATA_WIDTH/8){1'b1}}),
            .addr0(addr[11:0]),
            .din0(wdata),
            .dout0(segment_rdata[segment])
        );
      end
      assign rdata = segment_rdata[read_segment];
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
  // ============================================================
  // Behavioral model for simulation / Verilator / FPGA BRAM
  // ============================================================
  /* verilator lint_off UNUSEDPARAM */
  localparam int InstanceIdUnused = INST_ID;
  localparam bit PreferUramUnused = PREFER_URAM;
  /* verilator lint_on UNUSEDPARAM */
  wire unused_sram_ctrl = ^sram_ctrl_i;
  // Standard synchronous-read template recognized by FPGA BRAM/URAM and ASIC
  // memory inference flows. Keeping the data register inside the memory
  // process avoids an asynchronous array read after a registered address.
  (* ram_style = PREFER_URAM ? "ultra" : "auto" *) logic [DATA_WIDTH-1:0] mem[DEPTH];
`ifdef FORMAL_L2_FAST_WIPE
  generate
    if (INST_ID >= 400 && INST_ID < 416) begin : g_formal_dir_zero
      initial begin
        for (int idx = 0; idx < DEPTH; idx++) mem[idx] = '0;
      end
    end
  endgenerate
`endif

  generate
    if (USE_BWE) begin : g_write_bwe
      always_ff @(posedge clock) begin
        if (en && wen) begin
          for (int b = 0; b < DATA_WIDTH / 8; b++) begin
            if (bwe[b]) mem[addr][b*8+:8] <= wdata[b*8+:8];
          end
        end
      end
    end else begin : g_write_full
      always_ff @(posedge clock) begin
        if (en && wen) mem[addr] <= wdata;
      end
    end
  endgenerate

  always_ff @(posedge clock) begin
    if (en && !wen) rdata <= mem[addr];
  end
`endif

endmodule
