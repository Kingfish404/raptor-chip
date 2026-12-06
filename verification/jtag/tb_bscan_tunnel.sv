module tb_bscan_tunnel;
  logic clk = 0, reset = 1, trst_n, tck_en, tms, tdi, tdo, req, wr;
  logic [6:0] addr;
  logic [31:0] wdata;
  always #1 clk = !clk;
  rapt_bscan_tunnel tunnel (.*);
  rapt_dtm transport (
      .clock(clk),
      .reset,
      .trst_n,
      .tck_en,
      .tms,
      .tdi,
      .tdo,
      .tdo_oe(),
      .dmi_req(req),
      .dmi_wr(wr),
      .dmi_addr(addr),
      .dmi_wdata(wdata),
      .dmi_resp(2'b0),
      .dmi_rdata(32'h55aa_0123)
  );
  int reads, writes;
  always_ff @(posedge clk) begin
    if (req) begin
      if (addr != 7'h11) $fatal(1, "wrong DMI address");
      if (wr) begin
        if (wdata != 32'hdead_beef) $fatal(1, "wrong DMI data");
        writes <= writes + 1;
      end else reads <= reads + 1;
    end
  end
  task automatic tick;
    #129;
    tunnel.user4.TCK = 1;
    #131;
    tunnel.user4.TCK = 0;
  endtask
  task automatic scan(input bit dr, input int bits, input logic [40:0] data,
                      output logic [40:0] reply);
    logic [52:0] packet, sampled;
    int trailer;
    trailer = 3 + bits + int'(dr);
    packet = (53'(data) << 3) | (53'(bits) << trailer) | (53'(dr) << (trailer + 7));
    sampled = 0;
    tunnel.user4.CAPTURE = 1;
    tick();
    tunnel.user4.CAPTURE = 0;
    tunnel.user4.SHIFT = 1;
    for (int i = 0; i < trailer + 8; i++) begin
      tunnel.user4.TDI = packet[i];
      sampled[i] = tunnel.user4.TDO;
      tick();
    end
    tunnel.user4.SHIFT = 0;
    tunnel.user4.UPDATE = 1;
    tick();
    tunnel.user4.UPDATE = 0;
    tick();
    reply = 41'(sampled >> 4);
  endtask
  initial begin
    logic [40:0] reply;
    tunnel.user4.SEL = 1;
    tunnel.user4.RESET = 1;
    tick();
    tunnel.user4.RESET = 0;
    reset = 0;
    repeat (3) tick();
    scan(1, 32, 0, reply);
    if (reply[31:0] != 32'h10001913) $fatal(1, "tunneled IDCODE %h", reply);
    scan(0, 5, 5'h10, reply);
    scan(1, 32, 0, reply);
    if (reply[31:0] != 32'h1071) $fatal(1, "tunneled DTMCS %h", reply);
    scan(0, 5, 5'h11, reply);
    scan(1, 41, {7'h11, 32'hdead_beef, 2'd2}, reply);
    scan(1, 41, {7'h11, 32'b0, 2'd1}, reply);
    scan(1, 41, 0, reply);
    if (reads != 1 || writes != 1 || reply != {7'h11, 32'h55aa_0123, 2'b0})
      $fatal(1, "tunneled DMI %h reads=%0d writes=%0d", reply, reads, writes);
    $display("PASS: USER4 DATA_REGISTER tunnel");
    $finish;
  end
endmodule
