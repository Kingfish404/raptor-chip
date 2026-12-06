`include "rapt_dpi_c.svh"

`ifdef USE_DPI_C
import "DPI-C" function void npc_exu_ebreak();
import "DPI-C" function void npc_difftest_skip_ref();
import "DPI-C" function void npc_store_error_event(
  input longint unsigned addr,
  input byte unsigned strb
);

// Pull-and-clear pending external-interrupt bitmap from the C++ side.
// Returns a 32-bit pulse vector indexed by IRQ number; the call atomically
// clears the value so each pulse is delivered exactly once (the PLIC gateway
// latches the request as pending). This is the synthesizable
// equivalent of the legacy `*npc.plic_pending |= ...` backdoor; only used by
// sim/rtl/ TB wrappers to drive `ext_irq_i[]` on rapt.sv.
import "DPI-C" function void npc_consume_ext_irq_vector(output int rdata);
import "DPI-C" function int unsigned npc_mem_random_delay();
import "DPI-C" function int unsigned npc_mem_read_latency();
import "DPI-C" function int unsigned npc_mem_write_latency();
import "DPI-C" function int unsigned npc_mem_write_outstanding();

`ifdef RAPT_RV64
import "DPI-C" function void npc_difftest_mem_diff(
  input longint waddr,
  input longint wdata,
  input byte    wstrb,
  input int unsigned prefix
);
import "DPI-C" function void pmem_read(
  input  longint raddr,
  input  byte unsigned rsize,
  output longint rdata
);
import "DPI-C" function void pmem_write(
  input longint waddr,
  input longint wdata,
  input byte    wmask
);
`else
import "DPI-C" function void npc_difftest_mem_diff(
  input int  waddr,
  input int  wdata,
  input byte wstrb,
  input int unsigned prefix
);
import "DPI-C" function void pmem_read(
  input  int raddr,
  input  byte unsigned rsize,
  output int rdata
);
import "DPI-C" function void pmem_write(
  input int  waddr,
  input int  wdata,
  input byte wmask
);
`endif
`endif
