`include "rapt.svh"

// Drive the sampled chip TAP, external octal bridge, real hart and memory.
// A second TAP on the same pins supplies independently stalled DMI responses.
module tb_dm_debug_v1;
  localparam int Xlen = `RAPT_XLEN;
  localparam int Words = Xlen / 32;
  localparam logic [31:0] Base = 32'h8000_0000;
  localparam logic [2:0] RegSize = Xlen == 64 ? 3 : 2;
  logic clock = 0, reset = 1, tck = 0, tms = 1, tdi = 0;
  always #5 clock = !clock;
  logic probe = 1, chip_tdo, probe_tdo, probe_oe, probe_req;
  logic [1:0] response = 0;
  logic prev_tck;
  always_ff @(posedge clock) prev_tck <= tck;
  wire tdo = probe ? probe_tdo : chip_tdo;
  sba_top jig (
      .clock,
      .reset,
      .tck,
      .tms,
      .tdi,
      .tdo(chip_tdo),
      .good_trap(),
      .bad_trap()
  );
  rapt_dtm transport (
      .clock,
      .reset,
      .trst_n(!reset),
      .tck_en(tck && !prev_tck),
      .tms,
      .tdi,
      .tdo(probe_tdo),
      .tdo_oe(probe_oe),
      .dmi_req(probe_req),
      .dmi_wr(),
      .dmi_addr(),
      .dmi_wdata(),
      .dmi_rdata(32'h1357_ace0),
      .dmi_resp(response)
  );
  int unsigned issued;
  always_ff @(posedge clock) if (probe_req) issued <= issued + 1;

  `include "jtag_tasks.svh"

  task automatic put(input logic [6:0] addr, input logic [31:0] value);
    logic [31:0] ignored;
    dmi(addr, value, 2, ignored);
  endtask
  task automatic get(input logic [6:0] addr, output logic [31:0] value);
    dmi(addr, 0, 1, value);
  endtask
  task automatic check_dmi(input logic [6:0] addr, input logic [31:0] want, mask);
    logic [31:0] got;
    get(addr, got);
    if ((got & mask) != want)
      $fatal(1, "DMI %h read %h expected %h mask %h", addr, got, want, mask);
  endtask
  task automatic command(input logic [31:0] cmd, input logic [2:0] error_code);
    logic [31:0] status;
    put(7'h17, cmd);
    do get(7'h16, status); while (status[12]);
    if (status[10:8] != error_code)
      $fatal(1, "command %h abstractcs %h expected cmderr %d", cmd, status, error_code);
    if (error_code != 0) put(7'h16, 32'h700);
  endtask
  task automatic reg_put(input logic [15:0] addr, input logic [63:0] value);
    put(4, value[31:0]);
    if (Xlen == 64) put(5, value[63:32]);
    command({8'b0, 1'b0, RegSize, 4'b0011, addr}, 0);
  endtask
  task automatic reg_get(input logic [15:0] addr, output logic [63:0] value);
    command({8'b0, 1'b0, RegSize, 4'b0010, addr}, 0);
    get(4, value[31:0]);
    if (Xlen == 64) get(5, value[63:32]);
    else value[63:32] = 0;
  endtask
  task automatic reg_check(input logic [15:0] addr, input logic [63:0] want, mask);
    logic [63:0] got;
    reg_get(addr, got);
    if ((got & mask) != want)
      $fatal(1, "reg %h read %h expected %h mask %h", addr, got, want, mask);
  endtask
  task automatic mem_address(input logic [63:0] addr);
    put(7'(4 + Words), addr[31:0]);
    if (Xlen == 64) put(7, addr[63:32]);
  endtask
  task automatic write_instruction(input logic [31:0] addr, input logic [31:0] inst);
    // A peer can fetch the boot spin loop before the debugger halts it.
    mem_address(64'(addr));
    put(4, inst);
    command(32'h0221_0000, 0);
  endtask
  task automatic select_halted(input int hart);
    logic [31:0] status;
    put(7'h10, 32'h8000_0001 | (hart << 16));
    do get(7'h11, status); while (!status[9]);
    reg_check(16'hf14, 64'(hart), '1);
  endtask
  task automatic exercise_hart_selection;
    logic [63:0] dcsr, first_time, second_time;
    select_halted(1);
    reg_get(16'h7b0, dcsr);
    reg_put(16'h7b0, dcsr | 'h200);
    // The shared timer keeps advancing until hart zero also requests stoptime.
    reg_get(16'hc01, first_time);
    reg_get(16'hc01, second_time);
    if (first_time == second_time) $fatal(1, "one hart stopped the shared timer");
    reg_put(16'h1005, 'h1234);
    reg_put(16'h340, 'h1250);
    if (rapt_pkg::FpuEnable) reg_put(16'h1025, 'h1260);
    mem_address(Base + 'h9c0);
    put(4, 'h8765);
    command(32'h0221_0000, 0);
    select_halted(0);
    check_dmi(7'h40, 3, 3);
    reg_put(16'h1005, 'h4321);
    reg_put(16'h340, 'h4350);
    if (rapt_pkg::FpuEnable) reg_put(16'h1025, 'h4360);
    mem_address(Base + 'h9c0);
    command(32'h0220_0000, 0);
    check_dmi(4, 'h8765, '1);
    put(4, 'habcd);
    command(32'h0221_0000, 0);
    select_halted(1);
    reg_check(16'h1005, 'h1234, '1);
    reg_check(16'h340, 'h1250, '1);
    if (rapt_pkg::FpuEnable) reg_check(16'h1025, 'h1260, 64'hffff_ffff);
    mem_address(Base + 'h9c0);
    command(32'h0220_0000, 0);
    check_dmi(4, 'habcd, '1);
    select_halted(0);
    reg_check(16'h1005, 'h4321, '1);
    reg_check(16'h340, 'h4350, '1);
    if (rapt_pkg::FpuEnable) reg_check(16'h1025, 'h4360, 64'hffff_ffff);
    $display("PASS: two-hart register isolation and peer memory readback RV%0d", Xlen);
  endtask
  task automatic exercise_transport;
    logic [40:0] scan;
    int before_req;
    idcode();
    shift(1, 5'h05, 5, scan);
    shift(0, 41'h1935, 15, scan);
    if (scan != 41'h326a) $fatal(1, "unknown IR bypass %h", scan);
    for (int code = 2; code <= 3; code++) begin
      response = 2'(code);
      shift(1, 5'h11, 5, scan);
      shift(0, 41'h11, 41, scan);
      before_req = issued;
      shift(0, 41'h11, 41, scan);
      if (scan[1:0] != code || issued != before_req) $fatal(1, "DMI sticky %h", scan);
      shift(1, 5'h10, 5, scan);
      shift(0, code == 2 ? 41'h10000 : 41'h20000, 32, scan);
      if (scan[31:0] != (32'h1071 | (code << 10))) $fatal(1, "DTMCS %h", scan);
      response = 0;
      shift(0, 0, 32, scan);
      if (scan != 'h1071 || probe_oe) $fatal(1, "DTMCS reset or idle TDO OE");
    end
    probe = 0;
    idcode();
  endtask

  task automatic exercise_registers;
    logic [63:0] saved;
    check_dmi(7'h16, 32'h800 | (2 * Words), 32'h80f);
    reg_put(16'h1000, '1);
    reg_check(16'h1000, 0, '1);
    put(4, 32'h101);
    command(32'h002b_1001, 0);
    put(7'h18, 1);
    for (int i = 2; i < 32; i++) put(4, 32'h100 + i);
    put(7'h18, 0);
    for (int i = 1; i < 32; i++) reg_check(16'h1000 + 16'(i), 64'h100 + i, '1);
    if (rapt_pkg::FpuEnable) begin
      for (int i = 0; i < 32; i++) begin
        put(4, 32'hbab0 + i);
        put(5, 32'hface_0000 + i);
        command(32'h0033_1020 + i, 0);
      end
      for (int i = 0; i < 32; i++) begin
        command(32'h0032_1020 + i, 0);
        check_dmi(4, 32'hbab0 + i, '1);
        check_dmi(5, 32'hface_0000 + i, '1);
      end
    end else command(32'h0022_1020, 2);
    reg_put(16'h340, 64'hf00d);
    reg_check(16'h340, 64'hf00d, '1);
    reg_put(16'h141, 64'h801);
    reg_check(16'h141, 64'h800, '1);
    reg_put(16'h302, 8);
    reg_check(16'h302, 8, 8);
    reg_put(16'h302, 0);
    reg_put(16'h303, 'h202);
    reg_put(16'h104, 2);
    reg_check(16'h304, 2, 2);
    reg_put(16'h104, 0);
    reg_put(16'h303, 0);
    reg_put(16'h105, Base + 'h100);
    reg_check(16'h105, Base + 'h100, '1);
    reg_put(16'h140, 'hced);
    reg_check(16'h140, 'hced, '1);
    reg_put(16'h143, 'hbead);
    reg_check(16'h143, 'hbead, '1);
    reg_put(16'h343, 'hcafe);
    reg_check(16'h343, 'hcafe, '1);
    reg_put(16'h106, 7);
    reg_check(16'h106, 7, 7);
    reg_put(16'h306, 7);
    reg_check(16'h306, 7, 7);
    reg_get(16'h100, saved);
    reg_get(16'h142, saved);
    reg_get(16'h144, saved);
    reg_get(16'h180, saved);
    reg_get(16'h30a, saved);
    reg_get(16'h344, saved);
    reg_get(16'hb03, saved);
    reg_put(16'hb03, saved);
    reg_check(16'hb03, saved, '1);
    reg_get(16'h301, saved);
    reg_put(16'h301, 0);
    reg_check(16'h301, saved, '1);
    if (rapt_pkg::VectorEnable) begin
      reg_check(16'hc22, 64'(rapt_pkg::VectorLength / 8), '1);
      command(32'h0023_0c22, 3);
    end else command(32'h0022_0c22, 2);
    command(32'h0022_07ff, 2);
    reg_get(16'h7b0, saved);
    reg_put(16'h7b0, saved | 'h600);
    reg_get(16'hb00, saved);
    reg_check(16'hb00, saved, '1);
    reg_get(16'hc01, saved);
    reg_check(16'hc01, saved, '1);
    command(32'h0023_0c01, 3);
    reg_put(16'hb02, 123);
    reg_check(16'hb02, 123, '1);
  endtask

  task automatic exercise_memory;
    logic [31:0] addr;
    logic [63:0] pattern;
    for (int size = 0; size <= RegSize; size++) begin
      addr = Base + 32'h800 + (size * 16) + (8 - (1 << size));
      pattern = 64'h0123_4567_89ab_cdef >> (64 - (8 << size));
      mem_address(addr);
      put(4, pattern[31:0]);
      if (Xlen == 64) put(5, pattern[63:32]);
      command(32'h0209_0000 | (size << 20), 0);
      check_dmi(7'(4 + Words), addr + (1 << size), '1);
      mem_address(addr);
      put(4, 0);
      command(32'h0208_0000 | (size << 20), 0);
      check_dmi(4, pattern[31:0], '1);
      if (Xlen == 64) check_dmi(5, pattern[63:32], '1);
      check_dmi(7'(4 + Words), addr + (1 << size), '1);
    end
    mem_address(Base + 1);
    command(32'h0228_0000, 5);
    check_dmi(7'(4 + Words), Base + 1, '1);
    command(32'h0280_0000, 2);
    command(32'h0240_0000, 2);
    mem_address(32'h6000_0000);
    command(32'h0228_0000, 5);
    check_dmi(7'(4 + Words), 32'h6000_0000, '1);
  endtask
  task automatic await_halt(input logic [2:0] cause, input logic [31:0] pc);
    logic [31:0] status;
    do get(7'h11, status); while (status[9:8] != 3);
    reg_check(16'h7b0, 64'(cause) << 6, 64'h1c0);
    reg_check(16'h7b1, pc, 64'hffff_ffff);
  endtask
  task automatic trigger_cfg(input bit slot, input logic [31:0] pc, input bit enable);
    reg_put(16'h7a0, slot);
    reg_put(16'h7a2, pc);
    reg_put(16'h7a1, (64'h6 << (Xlen - 4)) | (64'h1 << (Xlen - 5)) | (enable ? 'h105c : 'h1000));
  endtask
  task automatic exercise_cached_view;
    logic [63:0] dcsr;
    write_instruction(Base + 'h280, 32'h00a2_a023);  // sw a0,0(t0)
    write_instruction(Base + 'h284, 32'h0002_a603);  // lw a2,0(t0)
    write_instruction(Base + 'h288, 32'h0010_0073);
    write_instruction(Base + 'h28c, 32'h0002_a583);  // lw a1,0(t0)
    write_instruction(Base + 'h290, 32'h0010_0073);
    reg_get(16'h7b0, dcsr);
    reg_put(16'h7b0, dcsr | 'h8000);
    reg_put(16'h1005, Base + 'h940);
    reg_put(16'h100a, 'h12345);
    reg_put(16'h7b1, Base + 'h280);
    // The load at +284 shares its low address bits with this armed trigger.
    // It must still retire, even when it starts in a younger decode lane.
    trigger_cfg(1, Base + 'h2c4, 1);
    put(7'h10, 32'h4000_0001);
    await_halt(1, Base + 'h288);
    reg_check(16'h100c, 'h12345, '1);
    trigger_cfg(1, 0, 0);
    mem_address(Base + 'h940);
    command(32'h0220_0000, 0);
    check_dmi(4, 'h12345, '1);
    put(4, 'h6789a);
    command(32'h0221_0000, 0);
    reg_put(16'h7b1, Base + 'h28c);
    put(7'h10, 32'h4000_0001);
    await_halt(1, Base + 'h290);
    reg_check(16'h100b, 'h6789a, '1);
    // Patch a previously fetched instruction using Access Memory, then execute it.
    mem_address(Base + 'h28c);
    put(4, 32'h0070_0593);  // addi a1,zero,7
    command(32'h0221_0000, 0);
    reg_put(16'h7b1, Base + 'h28c);
    put(7'h10, 32'h4000_0001);
    await_halt(1, Base + 'h290);
    reg_check(16'h100b, 7, '1);
  endtask
  task automatic exercise_breaks;
    logic [63:0] dcsr;
    int unsigned writes;
    write_instruction(Base, 32'h0050_0513);  // addi a0,zero,5
    write_instruction(Base + 4, 32'h00a2_a023);  // sw a0,0(t0)
    write_instruction(Base + 8, 32'h0015_0513);  // addi a0,a0,1
    write_instruction(Base + 12, 32'h0001_9002);  // c.ebreak, c.nop
    write_instruction(Base + 16, 32'h0010_0073);  // ebreak
    reg_put(16'h1005, 32'h1000_1000);
    reg_get(16'h7b0, dcsr);
    reg_put(16'h7b0, dcsr | 'hb000);
    reg_check(16'h7a4, 64'h40, 64'hffff);
    trigger_cfg(0, Base + 4, 1);
    trigger_cfg(1, Base + 8, 1);
    reg_put(16'h7b1, Base);
    writes = jig.mmio_writes;
    put(7'h10, 32'h4000_0001);
    await_halt(2, Base + 4);
    if (jig.mmio_writes != writes) $fatal(1, "trigger allowed MMIO store");
    reg_check(16'h100a, 5, '1);
    trigger_cfg(0, Base + 4, 0);
    put(7'h10, 32'h4000_0001);
    await_halt(2, Base + 8);
    if (jig.mmio_writes != writes + 1) $fatal(1, "resumed store count");
    reg_check(16'h100a, 5, '1);
    trigger_cfg(1, Base + 8, 0);
    reg_put(16'h7b0, dcsr | 'hb004);
    put(7'h10, 32'h4000_0001);
    await_halt(4, Base + 12);
    reg_check(16'h100a, 6, '1);
    reg_put(16'h7b0, dcsr | 'hb000);
    put(7'h10, 32'h4000_0001);
    await_halt(1, Base + 12);
    reg_put(16'h7b1, Base + 16);
    put(7'h10, 32'h4000_0001);
    await_halt(1, Base + 16);
    reg_put(16'h305, Base + 32);
    reg_put(16'h7b0, dcsr & ~64'hb000);
    trigger_cfg(0, Base + 32, 1);
    put(7'h10, 32'h4000_0001);
    await_halt(2, Base + 32);
    reg_check(16'h342, 3, '1);
    reg_check(16'h341, Base + 16, 64'hffff_ffff);
  endtask

  task automatic exercise_fp_rename;
    logic [63:0] status;
    if (rapt_pkg::FpuEnable) begin
      reg_get(16'h300, status);
      reg_put(16'h300, status | 'h6000);
      reg_get(16'h7b0, status);
      reg_put(16'h7b0, status | 'h8000);
      write_instruction(Base + 'h60, 32'hf003_01d3);  // fmv.w.x f3,t1
      write_instruction(Base + 'h64, 32'h0010_0073);
      write_instruction(Base + 'h68, 32'he001_85d3);  // fmv.x.w a1,f3
      write_instruction(Base + 'h6c, 32'h0010_0073);
      reg_put(16'h1006, 32'h7123_4567);
      reg_put(16'h7b1, Base + 'h60);
      put(7'h10, 32'h4000_0001);
      await_halt(1, Base + 'h64);
      command(32'h0032_1023, 0);
      check_dmi(4, 32'h7123_4567, '1);
      check_dmi(5, '1, '1);
      put(4, 32'h3210_abcd);
      command(32'h0023_1023, 0);
      reg_put(16'h7b1, Base + 'h68);
      put(7'h10, 32'h4000_0001);
      await_halt(1, Base + 'h6c);
      reg_check(16'h100b, 32'h3210_abcd, '1);
    end
  endtask
  task automatic exercise_privileges;
    logic [63:0] dcsr;
    reg_get(16'h7b0, dcsr);
    dcsr &= ~64'hb007;
    reg_put(16'h3b0, 'h3fff_ffff);
    reg_put(16'h3a0, 'h1f);
    // A trigger that enables only M must pass the compressed ebreak in S/U.
    for (int mode = 0; mode <= 1; mode++) begin
      trigger_cfg(0, Base + 12, 1);
      reg_put(16'h7a1, (64'h68 << (Xlen - 8)) | 'h1044);
      reg_put(16'h7b0, dcsr | (1 << (12 + mode)) | mode);
      reg_put(16'h7b1, Base + 12);
      put(7'h10, 32'h4000_0001);
      await_halt(1, Base + 12);
      reg_check(16'h7b0, mode, 3);
      reg_put(16'h7a2, Base + 16);
      reg_put(16'h7a1, (64'h68 << (Xlen - 8)) | 'h1004 | (1 << (3 + mode)));
      reg_put(16'h7b1, Base + 16);
      put(7'h10, 32'h4000_0001);
      await_halt(2, Base + 16);
      trigger_cfg(0, Base + 16, 0);
      put(7'h10, 32'h4000_0001);
      await_halt(1, Base + 16);
      reg_put(16'h7b0, dcsr | mode);
      trigger_cfg(0, Base + 32, 1);
      put(7'h10, 32'h4000_0001);
      await_halt(2, Base + 32);
      reg_check(16'h7b0, 3, 3);
      reg_check(16'h342, 3, '1);
      reg_check(16'h341, Base + 16, 32'hffff_ffff);
    end
    trigger_cfg(0, Base + 32, 0);
    put(7'h10, 32'h4000_0001);
    check_dmi(7'h11, 'hc00, 'hf00);
    command(32'h0220_0000, 4);
    halt_core();
  endtask

  initial begin
    logic [31:0] status;
    repeat (6) @(negedge clock);
    reset = 0;
    exercise_transport();
    halt_core();
    check_dmi(7'h11, 32'ha3, 32'hff);
    sb_write(32'h0010_0808, 0);
    put(7'h10, 32'h0000_000b);
    do get(7'h11, status); while (!status[12]);
    sb_write(Base + 32, 32'h0000_006f);  // SBA while the cluster is reset
    put(7'h10, 1);
    do get(7'h11, status); while (!status[9]);
    reg_check(16'h7b0, 64'h140, 64'h1c0);
    put(7'h10, 32'h1000_0005);
    check_dmi(7'h11, 0, 32'h000c_0000);
    if (jig.dut.u_cluster.NHARTS >= 2) exercise_hart_selection();
    exercise_registers();
    exercise_memory();
    exercise_cached_view();
    exercise_breaks();
    exercise_fp_rename();
    exercise_privileges();
    $display("PASS: Debug v1 sampled JTAG RV%0d", Xlen);
    $finish;
  end
  initial begin
    #100000000;
    $fatal(1, "debug v1 timeout");
  end
endmodule
