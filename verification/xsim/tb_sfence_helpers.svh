// Shared VPN conversion and full-flush driver for L1/L2 selective tests.
function automatic logic [XLEN-1:12] tag(input int unsigned vpn);
  return XLEN == 64 ? (XLEN - 12)'($signed(27'(vpn))) : (XLEN - 12)'(vpn);
endfunction
// Exercise both VA halves with a payload inside the implemented PA range.
function automatic logic [XLEN-1:10] test_ppn(input int unsigned vpn);
  return (XLEN - 10)'((`RAPT_PADDR_BITS - 12)'('h80000 + vpn));
endfunction
// PBMT comes from the leaf PTE and is shared by every subpage.
function automatic logic [1:0] test_pbmt(input int unsigned vpn, input int level);
  int shift;
  shift = level == 3 ? 4 : level * (XLEN == 64 ? 9 : 10);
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
function automatic bit expect_survive(input int unsigned vpn, input int asid, input bit global_bit,
                                      input int level, input bit all_vpn, input bit all_asid,
                                      input int unsigned fence_page, input int target_asid);
  int shift;
  int unsigned vpn_mask;
  vpn_mask = XLEN == 64 ? 'h7ffffff : 'hfffff;
  shift = level == 3 ? 4 : level * (XLEN == 64 ? 9 : 10);
  return (!all_asid && (global_bit || asid != target_asid))
      || (!all_vpn && (((vpn ^ fence_page) & vpn_mask) >> shift) != 0);
endfunction
