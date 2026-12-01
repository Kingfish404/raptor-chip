`include "rapt.svh"
`include "rapt_if.svh"

module tb_l1i_mapping_epoch #(
    parameter bit L2Tlb = 0,
    parameter bit InvalidateCache = 1
);
  localparam int PcWTest = `RAPT_PC_BITS_OF(`RAPT_XLEN);
  localparam int Levels  = `RAPT_XLEN == 64 ? 3 : 2;
  `include "tb_l1i_epoch_tasks.svh"

  task automatic new_root_result(input bit spaced_data);
    bit saw_refill, saw_instruction, take_ar, send_r;
    int outstanding, accepted, returned;
    begin
      for (int n = 0; n < Levels; n++) begin
        wait_for_ptw_request("new root walk did not restart");
        if (n == 0)
          check(l1i_bus.araddr == XLEN'('h80010000) + XLEN'(XLEN == 64 ? 8 : 'h400),
                "new translation used old page-table root");
        accept_ptw_request();
        return_ptw_pte(
            n==Levels-1 ? (XLEN'('h81000000)>>2)|XLEN'('h4b)
                                  : (XLEN'('h80030000)>>2)|XLEN'(1));
      end
      saw_refill = 0;
      repeat (30) begin
        #1;
        check(!ifu_l1i.trap, "cancelled PTE error escaped into new fetch");
        if (l1i_bus.arvalid && !l1i_bus.ar_ptw) begin
          check(l1i_bus.araddr == XLEN'('h81000000), "new fetch used stale physical mapping");
          saw_refill = 1;
          break;
        end
        tick(1);
      end
      check(saw_refill, "new mapped fetch did not reach refill");
      outstanding=0;
      accepted=0;
      returned=0;
      saw_instruction=0;
      // Complete the new refill through the real cache SRAM. Each address
      // handshake represents one 32-bit word, with its RV64 lane duplicated.
      for (int cycle = 0; cycle < 100; cycle++) begin
        take_ar = l1i_bus.arvalid;
        if (take_ar)
          check(
              !l1i_bus.ar_ptw && !l1i_bus.arburst
            && l1i_bus.araddr>=XLEN'('h81000000) && l1i_bus.araddr<XLEN'('h81000040),
              "new refill escaped the replacement physical line");
        send_r=outstanding>0 && (!spaced_data || cycle%4==0);
        l1i_bus.rready=1;
        l1i_bus.rvalid=send_r;
        l1i_bus.rdata=XLEN==64 ? XLEN'(64'h00200513_00200513) : XLEN'(32'h00200513);
        tick(1);
        outstanding += int'(take_ar) - int'(send_r);
        accepted += int'(take_ar);
        returned += int'(send_r);
        if (ifu_l1i.valid) begin
          check(!ifu_l1i.trap && ifu_l1i.inst_n0 == 32'h00200513,
                "replacement did not deliver the new instruction");
          saw_instruction = 1;
        end
      end
      l1i_bus.rready=0;
      l1i_bus.rvalid=0;
      check(saw_instruction && accepted > 0 && returned == accepted && outstanding == 0,
            "replacement instruction/refill did not finish");
    end
  endtask

  task automatic mapping_epoch(input int depth, input bit delayed, input int payload,
                               input bit spaced_data);
    logic [XLEN-1:0] old_pte;
    begin
      reset = 1;
      init_inputs();
      ifu_l1i.pc = XLEN'('h40000000);
      tick(4);
      reset = 0;
      tick(1);
      for (int n = 0; n < depth; n++) begin
        wait_for_ptw_request("old walk did not reach ancestor");
        accept_ptw_request();
        return_ptw_pte((XLEN'('h80020000) >> 2) | XLEN'('h21));
      end
      wait_for_ptw_request("old walk did not reach cancellation level");
      accept_ptw_request();
      csr_bcast.satp_ppn='h80010;
      cmu_bcast.fence_time=1;
      cmu_bcast.sfence_valid = 1;
      cmu_bcast.flush_pipe=1;
      if (delayed) begin
        tick(1);
        cmu_bcast.fence_time=0;
        cmu_bcast.sfence_valid = 0;
        cmu_bcast.flush_pipe=0;
        repeat (3) begin
          check(!l1i_bus.arvalid && !ifu_l1i.valid, "new translation overtook old PTE response");
          tick(1);
        end
      end
      case (payload)
        0:old_pte=(XLEN'('h80000000)>>2)|XLEN'('h6b);
        1:old_pte='0;
        default:old_pte=(XLEN'('h80020000)>>2)|XLEN'('h21);
      endcase
      l1i_bus.ptw_rerr = payload == 3;
      return_ptw_pte(old_pte);
      l1i_bus.ptw_rerr=0;
      cmu_bcast.fence_time=0;
      cmu_bcast.sfence_valid = 0;
      cmu_bcast.flush_pipe=0;
      check(!ifu_l1i.valid && !dut.tlb_hit, "old PTE became a new-epoch translation/result");
      new_root_result(spaced_data);
      $display("PASS MAPPING EPOCH XLEN=%0d depth=%0d delayed=%0d payload=%0d spaced_data=%0d",
               XLEN, depth, delayed, payload, spaced_data);
    end
  endtask
  task automatic data_epoch(input bit old_error, input bit delayed, input bit spaced_data);
    bit saw_old_request;
    begin
      reset = 1;
      init_inputs();
      ifu_l1i.pc = XLEN'('h40000000);
      tick(4);
      reset = 0;
      tick(1);
      wait_for_ptw_request("old mapping did not start");
      accept_ptw_request();
      return_ptw_pte((XLEN'('h80000000) >> 2) | XLEN'('h4b));
      saw_old_request = 0;
      repeat (30) begin
        #1;
        if (l1i_bus.arvalid && !l1i_bus.ar_ptw) begin
          check(l1i_bus.araddr == XLEN'('h80000000) && !l1i_bus.arburst,
                "old mapping did not request its own data word");
          saw_old_request = 1;
          break;
        end
        tick(1);
      end
      check(saw_old_request, "old data request was not staged");
      l1i_bus.rready = 1;
      tick(1);
      l1i_bus.rready=0;
      csr_bcast.satp_ppn='h80010;
      cmu_bcast.fence_time=1;
      cmu_bcast.sfence_valid = 1;
      cmu_bcast.flush_pipe=1;
      ifu_l1i.invalid=InvalidateCache;
      if (delayed) begin
        tick(1);
        cmu_bcast.fence_time=0;
        cmu_bcast.sfence_valid = 0;
        cmu_bcast.flush_pipe=0;
        ifu_l1i.invalid=0;
        repeat (3) begin
          check(!l1i_bus.arvalid && !ifu_l1i.valid, "new mapping overtook old data response");
          tick(1);
        end
      end
      l1i_bus.rdata=XLEN==64 ? XLEN'(64'h00100513_00100513) : XLEN'(32'h00100513);
      l1i_bus.rvalid=1;
      l1i_bus.rerr=old_error;
      tick(1);
      l1i_bus.rvalid=0;
      l1i_bus.rerr=0;
      cmu_bcast.fence_time=0;
      cmu_bcast.sfence_valid = 0;
      cmu_bcast.flush_pipe=0;
      ifu_l1i.invalid=0;
      check(!ifu_l1i.valid, "cancelled data escaped as new instruction or exception");
      new_root_result(spaced_data);
      $display("PASS DATA EPOCH XLEN=%0d old_error=%0d delayed=%0d spaced_data=%0d", XLEN,
               old_error, delayed, spaced_data);
    end
  endtask

  task automatic fill_fetch(input int vpn, input int owner, input bit global_bit);
    ifu_l1i.pc = PcWTest'(vpn << 12);
    csr_bcast.satp_asid = 9'(owner);
    cmu_bcast.flush_pipe = 0;
    wait_for_ptw_request("micro-TLB test did not walk");
    accept_ptw_request();
    return_ptw_pte((XLEN'('h80000000) >> 2) | (global_bit ? XLEN'('h6b) : XLEN'('h4b)));
    for (int n = 0; n < 32 && !dut.itlb_fill_valid; n++) tick(1);
    check(dut.itlb_fill_valid, "walk did not produce an ITLB fill");
    tick(1);
    check(dut.tlb_hit && dut.l1_tlb_hit, "micro-TLB missed on the backing fill edge");
    cmu_bcast.flush_pipe = 1;
    tick(1);
  endtask

  task automatic probe_fetch(input int vpn, input int owner, input bit expected);
    ifu_l1i.pc = PcWTest'(vpn << 12);
    csr_bcast.satp_asid = 9'(owner);
    #1;
    check(dut.tlb_hit == expected && dut.l1_tlb_hit == expected,
          "ITLB/micro-TLB survivor mismatch");
  endtask

  task automatic selective_fetch;
    int parent, child;
    reset = 1;
    init_inputs();
    tick(3);
    reset = 0;
    parent = $urandom_range(1, 255);
    child = parent + 256;
    fill_fetch('h100, parent, 0);
    fill_fetch('h40100, parent, 0);
    fill_fetch('h40200, child, 0);
    fill_fetch('h40300, child, 1);
    cmu_bcast.sfence_all_vpn = 1;
    cmu_bcast.sfence_all_asid = 0;
    cmu_bcast.sfence_valid = 1;
    cmu_bcast.sfence_asid = 9'(child);
    tick(1);
    cmu_bcast.sfence_valid = 0;
    probe_fetch('h100, parent, 1);
    probe_fetch('h40100, parent, 1);
    probe_fetch('h40200, child, 0);
    probe_fetch('h40300, parent, 1);
    cmu_bcast.sfence_all_vpn = 0;
    cmu_bcast.sfence_vpn = 'h40101;
    cmu_bcast.sfence_asid = 9'(parent);
    cmu_bcast.sfence_valid = 1;
    tick(1);
    cmu_bcast.sfence_valid = 0;
    probe_fetch('h100, parent, 1);
    probe_fetch('h40100, parent, 0);
    probe_fetch('h40300, parent, 1);

    // A live ASID change during a delayed I walk must discard its result.
    ifu_l1i.pc = PcWTest'('h40500000);
    cmu_bcast.flush_pipe = 0;
    wait_for_ptw_request("context change test did not walk");
    accept_ptw_request();
    csr_bcast.satp_asid = 9'(child);
    tick(1);
    return_ptw_pte((XLEN'('h80000000) >> 2) | XLEN'('h4b));
    cmu_bcast.flush_pipe = 1;
    tick(3);
    probe_fetch('h40500, child, 0);
    probe_fetch('h40500, parent, 0);
  endtask

  initial begin
    if (`RAPT_SFENCE_SELECTIVE && `RAPT_ITLB_ENTRIES > 4) selective_fetch();
    for (int depth = 0; depth < Levels; depth++)
    for (int delayed = 0; delayed < 2; delayed++)
    for (int payload = 0; payload < 4; payload++)
    for (int spaced = 0; spaced < 2; spaced++)
    mapping_epoch(depth, 1'(delayed), payload, 1'(spaced));
    for (int old_error = 0; old_error < 2; old_error++)
    for (int delayed = 0; delayed < 2; delayed++)
    for (int spaced = 0; spaced < 2; spaced++) data_epoch(1'(old_error), 1'(delayed), 1'(spaced));
    $display(
        "PASS: integrated L1I mapping epoch, old PTE drain, new root and delivered instruction XLEN=%0d",
        XLEN);
    $finish;
  end
endmodule
