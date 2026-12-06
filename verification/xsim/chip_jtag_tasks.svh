`include "jtag_tasks.svh"

task automatic debug_reset(input logic [1:0] selection, input bit resume_core);
  logic [31:0] status;
  dmi(7'h10, 32'h80000003, 2, status);
  while (!chip.u_chip.u_cluster.ndmreset_active_q) tick();
  sb_read(32'h00100808, status);
  if (status != {14'b0, selection, 14'b0, selection})
    $fatal(1, "Reset did not apply/retain control %h expected %h", status, selection);
  if (chip.u_chip.reset || chip.u_chip.link_reset) $fatal(1, "ndmreset reset the DM/chip domain");
  idcode();
  dmi(7'h10, 32'h80000001, 2, status);
  do dmi(7'h11, 0, 1, status); while ((status & 32'h3300) != 32'h0300);
  sb_read(32'h00100808, status);
  if (status != {14'b0, selection, 14'b0, selection})
    $fatal(1, "Core reset release lost boot control");
  if (resume_core) dmi(7'h10, 32'h40000001, 2, status);
endtask
