`include "rapt.svh"
`include "rapt_if.svh"

// Access Memory uses the selected hart's physical L1D port after its ROB and
// stores have drained. The DM holds the descriptor until the final response.
module rapt_debug_l1d #(
    parameter int XLEN = `RAPT_XLEN
) (
    input logic clock,
    input logic reset,
    rapt_debug_if.mem_access debug,
    lsu_l1d_if.slave core,
    lsu_l1d_if.master cache
);
  // Only the DM can launch a request, after it checks the physical address
  // width and halts the hart. Capture the PMA verdict with the request so
  // upper-address validation cannot drive L1D tag arbitration in this cycle.
  logic selected, write_q, denied_q;
  logic [1:0] size_q;
  logic [`RAPT_PADDR_BITS-1:0] addr_q;
  logic [XLEN-1:0] wdata_q;
  wire [XLEN-1:0] addr = XLEN'(addr_q);
  wire [7:0] mask = 8'hff >> (8 - (1 << size_q));
  wire unsigned_load = size_q < (XLEN == 64 ? 3 : 2);
  wire [4:0] load_alu = {2'b0, unsigned_load, size_q};

  // The DM keeps mem_valid asserted through completion, including while
  // draining for ndmreset. Never recapture the retiring request on that edge.
  always_ff @(posedge clock) begin
    if (reset || debug.mem_ready) selected <= 1'b0;
    else if (!selected && debug.mem_valid) begin
      selected <= 1'b1;
      write_q  <= debug.mem_write;
      denied_q <= debug.mem_write && !rapt_pkg::addr_writable(debug.mem_addr);
      size_q   <= debug.mem_size;
      addr_q   <= debug.mem_addr[`RAPT_PADDR_BITS-1:0];
      wdata_q  <= debug.mem_wdata;
    end
  end

  assign debug.mem_ready = selected && (denied_q || (write_q ? cache.wready : cache.rready));
  assign debug.mem_rdata = cache.rdata;
  assign debug.mem_error = selected && (denied_q || (write_q ? cache.werr : cache.trap));
  assign cache.rcontext = selected ? '{eff_priv: `RAPT_PRIV_M, default: '0} : core.rcontext;
  assign cache.raddr = selected ? addr : core.raddr;
  assign cache.ralu = selected ? load_alu : core.ralu;
  assign cache.rvalid = selected ? !write_q : core.rvalid;
  assign cache.rorig_size_m1 = selected ? (4'(1) << size_q) - 1'b1 : core.rorig_size_m1;
  assign cache.waddr = selected ? addr : core.waddr;
  assign cache.walu = selected ? mask : core.walu;
  assign cache.wdata = selected ? wdata_q : core.wdata;
  assign cache.wvalid = selected ? write_q && !denied_q : core.wvalid;
  assign cache.rpair = !selected && core.rpair;
  assign cache.wpair = !selected && core.wpair;
  assign cache.wdata_hi = core.wdata_hi;
  assign core.rpair_hit = !selected && cache.rpair_hit;
  assign core.rdata_hi = cache.rdata_hi;
  assign core.wpair_retry = !selected && cache.wpair_retry;
  assign cache.rprobe = !selected && core.rprobe;
  assign cache.rmisaligned = !selected && core.rmisaligned;
  assign cache.rcheck_valid = !selected && core.rcheck_valid;
  assign cache.atomic_lock = !selected && core.atomic_lock;
  assign cache.replay_allowed = !selected && core.replay_allowed;
  assign cache.rvalid_b = !selected && core.rvalid_b;
  assign cache.wzero = !selected && core.wzero;
  assign cache.wmore = !selected && core.wmore;
  assign cache.ordered = selected || core.ordered;
  // Publish debugger stores to shared memory/L2 before acknowledging. This
  // also makes instruction patches visible to L1I after the resume fence.i.
  assign cache.wdebug = selected;
  assign cache.wprecise = selected || core.wprecise;
  assign cache.wpbmt = selected ? '0 : core.wpbmt;
  assign cache.rcheck_offset = core.rcheck_offset;
  assign cache.rcheck_size_m1 = core.rcheck_size_m1;
  assign cache.rpc_hash = core.rpc_hash;
  assign cache.raddr_b = core.raddr_b;
  assign cache.rcontext_b = core.rcontext_b;
  assign cache.ralu_b = core.ralu_b;
  assign core.idle = !selected && cache.idle;
  assign core.rready = !selected && cache.rready;
  assign core.rretry = !selected && cache.rretry;
  assign core.rmiss = !selected && cache.rmiss;
  assign core.wready = !selected && cache.wready;
  assign core.werr = !selected && cache.werr;
  assign core.trap = !selected && cache.trap;
  assign core.rdata = cache.rdata;
  assign core.rdata_b = cache.rdata_b;
  assign core.rready_b = cache.rready_b;
  assign core.rretry_b = cache.rretry_b;
  assign core.cause = cache.cause;
  assign core.difftest_skip = cache.difftest_skip;
  assign core.miss_wake = cache.miss_wake;
  assign core.rnonidempotent = cache.rnonidempotent;
`ifdef RAPT_H_EXTENSION
  assign cache.rguest = !selected && core.rguest;
  assign cache.rexec = !selected && core.rexec;
  assign core.rpbmt = cache.rpbmt;
  assign core.gpaddr = cache.gpaddr;
  assign core.gptw = cache.gptw;
`endif

  `RAPT_SVA_IMPLY(clock, reset, DEBUG_CACHE_EXCLUSIVE, debug.mem_valid,
                  !core.rvalid && !core.rvalid_b && !core.wvalid)
  `RAPT_SVA_IMPLY(clock, reset, DEBUG_CACHE_OWNER, selected,
                  debug.mem_valid && debug.mem_addr == addr && debug.mem_write == write_q)
endmodule
