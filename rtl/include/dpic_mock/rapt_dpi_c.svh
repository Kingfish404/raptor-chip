`ifndef RAPT_DPI_C_SVH
`define RAPT_DPI_C_SVH

`define RAPT_DPI_C_NPC_EXU_EBREAK begin end
`define RAPT_DPI_C_NPC_DIFFTEST_SKIP_REF begin end
`define RAPT_DPI_C_NPC_GET_EXT_IRQ_VECTOR(rval) begin rval = '0; end
`define RAPT_DPI_C_MEM_RANDOM_DELAY(rval) begin rval = '0; end
`define RAPT_DPI_C_MEM_READ_LATENCY(rval) begin rval = '0; end
`define RAPT_DPI_C_MEM_WRITE_LATENCY(rval) begin rval = '0; end
`define RAPT_DPI_C_MEM_WRITE_OUTSTANDING(rval) begin rval = 1; end
`define RAPT_DPI_C_NPC_DIFFTEST_MEM_DIFF(awaddr, wdata, wstrb, prefix) begin end

`define RAPT_DPI_C_PMEM_READ(pm_raddr, pm_rsize, pm_rdata) begin end
`define RAPT_DPI_C_PMEM_WRITE(pm_waddr, pm_wdata, pm_wmask) begin end


`define RAPT_ASSERT(cond, msg) begin end

`endif
