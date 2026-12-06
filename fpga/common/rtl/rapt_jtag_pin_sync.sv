// Synchronize an asynchronous 4-wire JTAG interface into the core clock domain.
// Sample TMS and TDI on synchronized rising TCK edges and update TDO on
// synchronized falling TCK edges to satisfy IEEE 1149.1 setup/hold timing.
module rapt_jtag_pin_sync (
    input  logic clk,
    input  logic reset,
    input  logic jtag_tck_i,
    input  logic jtag_tms_i,
    input  logic jtag_tdi_i,
    output logic jtag_tdo_o,
    output logic trst_n,
    output logic tck_en,
    output logic tms,
    output logic tdi,
    input  logic tdo
);
  (* ASYNC_REG = "TRUE" *) logic [2:0] tck_sync_q;
  (* ASYNC_REG = "TRUE" *) logic [1:0] tms_sync_q;
  (* ASYNC_REG = "TRUE" *) logic [1:0] tdi_sync_q;
  logic tdo_out_q;

  wire tck_rise = !tck_sync_q[2] && tck_sync_q[1];
  wire tck_fall = tck_sync_q[2] && !tck_sync_q[1];

  always_ff @(posedge clk) begin
    if (reset) begin
      tck_sync_q <= 3'b111;
      tms_sync_q <= 2'b11;
      tdi_sync_q <= 2'b11;
      tdo_out_q  <= 1'b0;
    end else begin
      tck_sync_q <= {tck_sync_q[1:0], jtag_tck_i};
      tms_sync_q <= {tms_sync_q[0], jtag_tms_i};
      tdi_sync_q <= {tdi_sync_q[0], jtag_tdi_i};
      if (tck_fall) tdo_out_q <= tdo;
    end
  end

  assign trst_n = !reset;
  assign tck_en = !reset && tck_rise;
  assign tms = tms_sync_q[1];
  assign tdi = tdi_sync_q[1];
  assign jtag_tdo_o = tdo_out_q;
endmodule
