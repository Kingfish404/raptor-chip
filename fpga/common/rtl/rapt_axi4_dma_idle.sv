// Inactive AXI4 master for optional DMA engines.
module rapt_axi4_dma_idle (
    axi4_if.master dma
);
  assign dma.arvalid = 1'b0;
  assign dma.araddr  = '0;
  assign dma.arid    = '0;
  assign dma.arlen   = '0;
  assign dma.arsize  = '0;
  assign dma.arburst = '0;
  assign dma.arcache = '0;
  assign dma.rready  = 1'b0;
  assign dma.awvalid = 1'b0;
  assign dma.awaddr  = '0;
  assign dma.awid    = '0;
  assign dma.awlen   = '0;
  assign dma.awsize  = '0;
  assign dma.awburst = '0;
  assign dma.awcache = '0;
  assign dma.wvalid  = 1'b0;
  assign dma.wdata   = '0;
  assign dma.wstrb   = '0;
  assign dma.wlast   = 1'b0;
  assign dma.bready  = 1'b0;
endmodule
