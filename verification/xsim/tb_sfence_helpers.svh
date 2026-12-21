// Shared VPN conversion and full-flush driver for L1/L2 selective tests.
typedef logic [35:0] vpn_t;
function automatic logic [XLEN-1:12] tag(input vpn_t vpn);
  if (sv48) return (XLEN - 12)'($signed(vpn));
  return XLEN == 64 ? (XLEN - 12)'($signed(27'(vpn))) : (XLEN - 12)'(vpn);
endfunction
task automatic check_ppn_width(input vpn_t vpn, input int level, input logic [XLEN-1:10] ppn);
  bit overflow;
  overflow = level == 4 && (vpn[26:0] >> (`RAPT_PADDR_BITS - 12)) != 0;
  check(rapt_pkg::tlb_ppn_fits(ppn) == !overflow, "incorrect terapage PA overflow verdict");
endtask
// Exercise both VA halves with a payload inside the implemented PA range.
function automatic logic [XLEN-1:10] test_ppn(input vpn_t vpn, input int level);
  // A zero-based terapage supplies all 27 subpage bits, including bits
  // beyond the platform PA width. The requester must see them to fault.
  if (level == 4) return (XLEN - 10)'(vpn[26:0]);
  return (XLEN - 10)'((`RAPT_PADDR_BITS - 12)'('h80000 + vpn));
endfunction
// PBMT comes from the leaf PTE and is shared by every subpage.
function automatic logic [1:0] test_pbmt(input vpn_t vpn, input int level);
  int shift;
  shift = level == 4 ? 27 : level == 3 ? 4 : level * (XLEN == 64 ? 9 : 10);
  return 2'((vpn >> shift) % 3);
endfunction
task automatic clear_all;
  @(negedge clock);
  flush = 1;
  tick();
  @(negedge clock);
  flush = 0;
endtask

// Independent page-size oracle for both local and shared translation caches.
function automatic bit expect_survive(input vpn_t vpn, input int asid, input bit global_bit,
                                      input int level, input bit all_vpn, input bit all_asid,
                                      input vpn_t fence_page, input int target_asid);
  int shift;
  vpn_t vpn_mask;
  vpn_mask = sv48 ? '1 : XLEN == 64 ? 36'h7ffffff : 36'hfffff;
  shift = level == 4 ? 27 : level == 3 ? 4 : level * (XLEN == 64 ? 9 : 10);
  return (!all_asid && (global_bit || asid != target_asid))
      || (!all_vpn && (((vpn ^ fence_page) & vpn_mask) >> shift) != 0);
endfunction
