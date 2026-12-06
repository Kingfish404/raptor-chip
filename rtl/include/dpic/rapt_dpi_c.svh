`ifndef RAPT_DPI_C_SVH
`define RAPT_DPI_C_SVH

`define RAPT_DPI_C_NPC_EXU_EBREAK npc_exu_ebreak();
`define RAPT_DPI_C_NPC_DIFFTEST_SKIP_REF npc_difftest_skip_ref();
`define RAPT_DPI_C_NPC_GET_EXT_IRQ_VECTOR(rval) npc_consume_ext_irq_vector(rval)
`define RAPT_DPI_C_MEM_RANDOM_DELAY(rval) rval = npc_mem_random_delay()
`define RAPT_DPI_C_MEM_READ_LATENCY(rval) rval = npc_mem_read_latency()
`define RAPT_DPI_C_MEM_WRITE_LATENCY(rval) rval = npc_mem_write_latency()
`define RAPT_DPI_C_MEM_WRITE_OUTSTANDING(rval) rval = npc_mem_write_outstanding()
`define RAPT_DPI_C_NPC_DIFFTEST_MEM_DIFF(waddr, wdata, wstrb, prefix) \
    npc_difftest_mem_diff(waddr, wdata, wstrb, prefix);

`define RAPT_DPI_C_PMEM_READ(pm_raddr, pm_rsize, pm_rdata) pmem_read(pm_raddr, pm_rsize, pm_rdata)
`define RAPT_DPI_C_PMEM_WRITE(pm_waddr, pm_wdata, pm_wmask) pmem_write(pm_waddr, pm_wdata, pm_wmask)


`define RAPT_ASSERT(cond, msg) \
    if (!(cond)) begin \
       $display("ASSERTION FAILED: %s", msg); \
    //    npc_exu_ebreak();\
    //    npc_illegal_inst();\
    end

`define USE_DPI_C 1

`endif
