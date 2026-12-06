// Shared FPGA JTAG transport adapter for native SoC wrappers.
// Selects physical 4-wire JTAG pins (`NATIVE_WITH_JTAG_PINS`), Xilinx BSCAN
// tunneling (`WithJtagDebug`), or a disabled tie-off for the cluster DTM.
module rapt_fpga_jtag_mux #(
    parameter bit WithJtagDebug = 0
) (
    input  logic clk,
    input  logic reset,
`ifdef NATIVE_WITH_JTAG_PINS
    input  logic jtag_tck,
    input  logic jtag_tms,
    input  logic jtag_tdi,
    output logic jtag_tdo,
`endif
    output logic trst_n,
    output logic tck_en,
    output logic tms,
    output logic tdi,
    input  logic tdo
);
`ifdef NATIVE_WITH_JTAG_PINS
  rapt_jtag_pin_sync jtag_sync (
      .clk,
      .reset,
      .jtag_tck_i(jtag_tck),
      .jtag_tms_i(jtag_tms),
      .jtag_tdi_i(jtag_tdi),
      .jtag_tdo_o(jtag_tdo),
      .trst_n,
      .tck_en,
      .tms,
      .tdi,
      .tdo
  );
`else
  if (WithJtagDebug) begin : g_jtag
    rapt_bscan_tunnel tunnel (
        .clk,
        .reset,
        .trst_n,
        .tck_en,
        .tms,
        .tdi,
        .tdo
    );
  end else begin : g_no_jtag
    logic unused_jtag_tdo;
    assign unused_jtag_tdo = &{1'b0, clk, reset, tdo};
    assign trst_n = 1'b0;
    assign tck_en = 1'b1;
    assign tms = 1'b1;
    assign tdi = 1'b0;
  end
`endif
endmodule
