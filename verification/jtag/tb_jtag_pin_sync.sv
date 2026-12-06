`timescale 1ns / 1ps

module tb_jtag_pin_sync;
  logic clk = 1'b0;
  logic reset = 1'b1;
  always #10 clk = ~clk;  // 50 MHz core clock

  logic pin_tck = 1'b1;
  logic pin_tms = 1'b1;
  logic pin_tdi = 1'b0;
  logic pin_tdo;

  logic trst_n, tck_en, dtm_tms, dtm_tdi, dtm_tdo, dtm_tdo_oe;
  logic        dmi_req;
  logic        dmi_wr;
  logic [ 6:0] dmi_addr;
  logic [31:0] dmi_wdata;
  logic [31:0] dmi_rdata;
  logic [ 1:0] dmi_resp;

  logic [31:0] mock_reg_q;
  always_ff @(posedge clk) begin
    if (reset) mock_reg_q <= 32'h1234_5678;
    else if (dmi_req && dmi_wr && dmi_addr == 7'h10) mock_reg_q <= dmi_wdata;
  end
  assign dmi_rdata = (dmi_addr == 7'h10) ? mock_reg_q : 32'hdead_beef;
  assign dmi_resp  = 2'b00;

  rapt_jtag_pin_sync u_sync (
      .clk(clk),
      .reset(reset),
      .jtag_tck_i(pin_tck),
      .jtag_tms_i(pin_tms),
      .jtag_tdi_i(pin_tdi),
      .jtag_tdo_o(pin_tdo),
      .trst_n(trst_n),
      .tck_en(tck_en),
      .tms(dtm_tms),
      .tdi(dtm_tdi),
      .tdo(dtm_tdo)
  );

  rapt_dtm u_dtm (
      .clock(clk),
      .reset(reset),
      .trst_n(trst_n),
      .tck_en(tck_en),
      .tms(dtm_tms),
      .tdi(dtm_tdi),
      .tdo(dtm_tdo),
      .tdo_oe(dtm_tdo_oe),
      .dmi_req(dmi_req),
      .dmi_wr(dmi_wr),
      .dmi_addr(dmi_addr),
      .dmi_wdata(dmi_wdata),
      .dmi_rdata(dmi_rdata),
      .dmi_resp(dmi_resp)
  );

  int half_tck_ns = 100;  // 5 MHz TCK (10x slower than 50 MHz core)

  task automatic jtag_step(input logic tms_v, input logic tdi_v, output logic tdo_v);
    begin
      pin_tck = 1'b0;
      pin_tms = tms_v;
      pin_tdi = tdi_v;
      #(half_tck_ns);
      pin_tck = 1'b1;
      tdo_v   = pin_tdo;  // Probe samples TDO on rising TCK edge
      #(half_tck_ns);
    end
  endtask

  task automatic jtag_reset_rti;
    logic dummy;
    begin
      for (int i = 0; i < 6; i++) jtag_step(1'b1, 1'b0, dummy);
      jtag_step(1'b0, 1'b0, dummy);  // RTI
    end
  endtask

  task automatic shift_ir(input logic [4:0] ir_in, output logic [4:0] ir_out);
    logic dummy, b;
    begin
      jtag_step(1'b1, 1'b0, dummy);  // SEL_DR
      jtag_step(1'b1, 1'b0, dummy);  // SEL_IR
      jtag_step(1'b0, 1'b0, dummy);  // CAP_IR
      jtag_step(1'b0, 1'b0, dummy);  // SHIFT_IR
      ir_out = '0;
      for (int i = 0; i < 5; i++) begin
        jtag_step(i == 4, ir_in[i], b);
        ir_out[i] = b;
      end
      jtag_step(1'b1, 1'b0, dummy);  // UPD_IR
      jtag_step(1'b0, 1'b0, dummy);  // RTI
    end
  endtask

  task automatic shift_dr(input int width, input logic [40:0] dr_in, output logic [40:0] dr_out);
    logic dummy, b;
    begin
      jtag_step(1'b1, 1'b0, dummy);  // SEL_DR
      jtag_step(1'b0, 1'b0, dummy);  // CAP_DR
      jtag_step(1'b0, 1'b0, dummy);  // SHIFT_DR
      dr_out = '0;
      for (int i = 0; i < width; i++) begin
        jtag_step(i == (width - 1), dr_in[i], b);
        dr_out[i] = b;
      end
      jtag_step(1'b1, 1'b0, dummy);  // UPD_DR
      jtag_step(1'b0, 1'b0, dummy);  // RTI
      jtag_step(1'b0, 1'b0, dummy);  // extra RTI idle cycle
    end
  endtask

  task automatic run_suite(input int half_ns);
    logic [ 4:0] ir_cap;
    logic [40:0] dr_cap;
    begin
      half_tck_ns = half_ns;
      jtag_reset_rti();

      // 1. Default IR is IDCODE
      shift_dr(32, 41'd0, dr_cap);
      if (dr_cap[31:0] !== 32'h1000_1913) begin
        $fatal(1, "IDCODE mismatch (half=%0dns): got=%08x exp=10001913", half_ns, dr_cap[31:0]);
      end

      // 2. DTMCS
      shift_ir(5'h10, ir_cap);
      if (ir_cap !== 5'b00001) begin
        $fatal(1, "IR capture mismatch: got=%05b", ir_cap);
      end
      shift_dr(32, 41'd0, dr_cap);
      if (dr_cap[3:0] !== 4'd1 || dr_cap[9:4] !== 6'd7 || dr_cap[11:10] !== 2'd0) begin
        $fatal(1, "DTMCS mismatch: got=%08x", dr_cap[31:0]);
      end

      // 3. DMI write + read round-trip
      shift_ir(5'h11, ir_cap);
      shift_dr(41, {7'h10, 32'hcafe_babe, 2'd2}, dr_cap);  // write 0x10 = 0xcafe_babe
      shift_dr(41, {7'h10, 32'd0, 2'd1}, dr_cap);  // read 0x10
      shift_dr(41, {7'h00, 32'd0, 2'd0}, dr_cap);  // nop to collect read
      if (dr_cap[1:0] !== 2'd0 || dr_cap[33:2] !== 32'hcafe_babe) begin
        $fatal(1, "DMI readback mismatch: got=%011x", dr_cap);
      end

      // 4. Unknown IR selects 1-bit BYPASS
      shift_ir(5'h0f, ir_cap);
      shift_dr(8, 41'h0000_0000_00a5, dr_cap);
      if (dr_cap[7:0] !== 8'h4a) begin  // 1-bit delay of 0xa5: {a5[6:0], 0} = 0x4a
        $fatal(1, "BYPASS mismatch: got=%02x exp=4a", dr_cap[7:0]);
      end
    end
  endtask

  initial begin
    repeat (10) @(posedge clk);
    reset = 1'b0;
    repeat (5) @(posedge clk);
    run_suite(500);  // 1 MHz TCK (nanoDAP standard speed)
    run_suite(100);  // 5 MHz TCK (stress ratio)
    $display("PASS: tb_jtag_pin_sync (1 MHz + 5 MHz async JTAG)");
    $finish;
  end
endmodule
