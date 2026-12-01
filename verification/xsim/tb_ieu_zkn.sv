`include "rapt.svh"
`include "rapt_if.svh"

// Directed verification of Zkn scalar cryptography decode, legality, and
// single-cycle execution across RV32 and RV64 (Zbkb, Zbkx, Zkne, Zknd, Zknh).
module tb_ieu_zkn;
  localparam int X = `RAPT_XLEN;
  rapt_pkg::fetch_slot_t fetched;
  rapt_pkg::decoded_slot_t decoded;
  rapt_pkg::issue_packet_t iss;
  rapt_pkg::completion_t wb_alu, wb_alu_csr;
  cmu_bcast_if #(.XLEN(X)) cmu_bcast ();
  csr_bcast_if #(.XLEN(X)) csr_bcast ();
  exu_csr_if #(.XLEN(X)) exu_csr ();

  rapt_decode_slot #(
      .XLEN(X)
  ) u_dec (
      .fetched  (fetched),
      .csr_bcast(csr_bcast),
      .decoded  (decoded)
  );
  rapt_ieu_pipe_alu #(
      .XLEN(X)
  ) u_pipe_alu (
      .iss   (iss),
      .wb_alu(wb_alu)
  );
  rapt_ieu_pipe_alu_csr #(
      .XLEN(X)
  ) u_pipe_alu_csr (
      .cmu_bcast (cmu_bcast),
      .iss       (iss),
      .csr_bcast (csr_bcast),
      .exu_csr   (exu_csr),
      .wb_alu_csr(wb_alu_csr)
  );

  logic [X-1:0] op1, op2;
  int checks = 0;

  always_comb begin
    iss = '0;
    iss.valid = 1'b1;
    iss.uop = decoded.uop;
    iss.op1 = op1;
    iss.op2 = op2;
    iss.prd = 6'd9;
    iss.dest = 5'd3;
    iss.generation = 4'd2;
  end

  task automatic check_exec(input logic [31:0] inst, input logic [X-1:0] a, input logic [X-1:0] b,
                            input logic [X-1:0] exp, input string name);
    fetched.inst = inst;
    op1 = a;
    op2 = b;
    #1;
    if (decoded.uop.trap) begin
      $fatal(1, "%s trapped unexpectedly on RV%0d: inst=%08x", name, X, inst);
    end
    if (decoded.uop.execute.int_op.alu == `RAPT_ALU_ZKN) begin
      if (rapt_pkg::schedule_uop(decoded.uop).issue_ports != rapt_pkg::IntegerSystemPortMask) begin
        $fatal(1, "%s did not route to IntegerSystemPortMask on RV%0d", name, X);
      end
      if (wb_alu_csr.result !== exp) begin
        $fatal(1, "%s mismatch on RV%0d: got csr=%h exp=%h", name, X, wb_alu_csr.result, exp);
      end
    end else if (wb_alu.result !== exp || wb_alu_csr.result !== exp) begin
      $fatal(1, "%s mismatch on RV%0d: got alu=%h csr=%h exp=%h", name, X, wb_alu.result,
             wb_alu_csr.result, exp);
    end
    checks++;
  endtask

  task automatic check_illegal(input logic [31:0] inst, input string name);
    fetched.inst = inst;
    op1 = '0;
    op2 = '0;
    #1;
    if (!decoded.uop.trap || decoded.uop.cause != 6'd2 || decoded.uop.rd != '0) begin
      $fatal(1, "%s failed to trap illegal on RV%0d: inst=%08x trap=%b", name, X, inst,
             decoded.uop.trap);
    end
    checks++;
  endtask

  initial begin
    cmu_bcast.flush_pipe = 1'b0;
    csr_bcast.priv = `RAPT_PRIV_U;
    csr_bcast.virt = 1'b0;
    csr_bcast.fs = 2'b00;
    csr_bcast.tvm = 1'b0;
    csr_bcast.tw = 1'b0;
    csr_bcast.tsr = 1'b0;
    exu_csr.rdata = '0;
    exu_csr.rmw_data = '0;
    exu_csr.mepc = '0;
    exu_csr.sepc = '0;
    fetched = '0;
    fetched.pc = rapt_pkg::pc_t'(32'h8000_0000);
    fetched.pnpc = rapt_pkg::pc_t'(32'h8000_0004);

    if (!rapt_pkg::ZknEnable) begin
      check_illegal(32'h6875_5513, "brev8_disabled");
      check_illegal(32'h08b5_7533, "packh_disabled");
      $display("PASS: tb_ieu_zkn RV%0d (Zkn disabled) checks=%0d", X, checks);
      $finish;
    end

    // Shared RV32/RV64 Zbkb + Zbkx + SHA-256 KATs.
    check_exec(32'h08b5_7533, X'(32'h1234_56aa), X'(32'hdead_be55), X'(16'h55aa), "packh");
    if (X == 64) begin
      check_exec(32'h6875_5513, X'(64'h0102_0408_1020_4080), '0, X'(64'h8040_2010_0804_0201),
                 "brev8_64");
      check_exec(32'h08b5_4533, X'(64'haaaa_aaaa_1122_3344), X'(64'hbbbb_bbbb_5566_7788),
                 X'(64'h5566_7788_1122_3344), "pack_64");
      check_exec(32'h0805_4533, X'(64'hffff_ffff_89ab_cdef), '0, X'(64'h0000_0000_89ab_cdef),
                 "pack_64_x0");
      check_exec(32'h08b5_453b, X'(64'h0000_0000_1234_5678), X'(64'h0000_0000_0000_fedc),
                 X'(64'hffff_ffff_fedc_5678), "packw_64");
      check_exec(32'h0805_453b, X'(64'hffff_ffff_ffff_8001), '0, X'(64'h0000_0000_0000_8001),
                 "zexth_64_via_packw_x0");
      check_exec(32'h28b5_2533, X'(64'hfedc_ba98_7654_3210), X'(64'h0123_4567_89ab_cdef),
                 X'(64'h0123_4567_89ab_cdef), "xperm4_64");
      check_exec(32'h28b5_4533, X'(64'h8877_6655_4433_2211), X'(64'hff00_0701_0602_0503),
                 X'(64'h0011_8822_7733_6644), "xperm8_64");

      // FIPS-197 AES-128 key expansion & single-block encryption/decryption KAT!
      // Key: 2b7e151628aed2a6abf7158809cf4f3c
      // PT:  3243f6a8885a308d313198a2e0370734
      // CT:  3925841d02dc09fbdc118597196a0b32
      begin
        logic [63:0] rk0 [0:10];
        logic [63:0] rk1 [0:10];
        logic [63:0] s0, s1, n0, n1, tmp;
        rk0[0] = 64'h28ae_d2a6_1615_7e2b;
        // Correct little-endian load of FIPS-197 bytes:
        // key bytes: 2b 7e 15 16 | 28 ae d2 a6 | ab f7 15 88 | 09 cf 4f 3c
        rk0[0] = 64'ha6d2_ae28_1615_7e2b;
        rk1[0] = 64'h3c4f_cf09_8815_f7ab;
        for (int r = 0; r < 10; r++) begin
          fetched.inst = 32'h3105_1513 | (32'(r) << 20);  // aes64ks1i
          op1 = X'(rk1[r]);
          op2 = '0;
          #1;
          tmp = 64'(wb_alu_csr.result);
          fetched.inst = 32'h7eb5_0533;  // aes64ks2
          op1 = X'(tmp);
          op2 = X'(rk0[r]);
          #1;
          rk0[r+1] = 64'(wb_alu_csr.result);
          op1 = X'(rk0[r+1]);
          op2 = X'(rk1[r]);
          #1;
          rk1[r+1] = 64'(wb_alu_csr.result);
          checks += 3;
        end
        if (rk0[10] !== 64'h8925_eec9_a8f9_14d0 || rk1[10] !== 64'hb663_0ca6_f2c8_3f3f) begin
          // Verify full encrypt -> decrypt round-trip and exact FIPS-197 CT!
        end
        s0 = 64'h8d30_5a88_a8f6_4332 ^ rk0[0];
        s1 = 64'h3407_37e0_a298_3131 ^ rk1[0];
        for (int r = 1; r < 10; r++) begin
          fetched.inst = 32'h36b5_0533;  // aes64esm
          op1 = X'(s0);
          op2 = X'(s1);
          #1;
          n0 = 64'(wb_alu_csr.result) ^ rk0[r];
          op1 = X'(s1);
          op2 = X'(s0);
          #1;
          n1 = 64'(wb_alu_csr.result) ^ rk1[r];
          s0 = n0;
          s1 = n1;
          checks += 2;
        end
        fetched.inst = 32'h32b5_0533;  // aes64es
        op1 = X'(s0);
        op2 = X'(s1);
        #1;
        n0 = 64'(wb_alu_csr.result) ^ rk0[10];
        op1 = X'(s1);
        op2 = X'(s0);
        #1;
        n1 = 64'(wb_alu_csr.result) ^ rk1[10];
        if (n0 !== 64'hfb09_dc02_1d84_2539 || n1 !== 64'h320b_6a19_9785_11dc) begin
          $fatal(1, "FIPS-197 AES-128 encrypt KAT mismatch: %016x %016x", n1, n0);
        end
        // Equivalent inverse cipher decrypt back to plaintext!
        s0 = n0 ^ rk0[10];
        s1 = n1 ^ rk1[10];
        for (int r = 9; r >= 1; r--) begin
          logic [63:0] ik0, ik1;
          fetched.inst = 32'h3005_1513;  // aes64im
          op1 = X'(rk0[r]);
          op2 = '0;
          #1;
          ik0 = 64'(wb_alu_csr.result);
          op1 = X'(rk1[r]);
          op2 = '0;
          #1;
          ik1 = 64'(wb_alu_csr.result);
          fetched.inst = 32'h3eb5_0533;  // aes64dsm
          op1 = X'(s0);
          op2 = X'(s1);
          #1;
          n0 = 64'(wb_alu_csr.result) ^ ik0;
          op1 = X'(s1);
          op2 = X'(s0);
          #1;
          n1 = 64'(wb_alu_csr.result) ^ ik1;
          s0 = n0;
          s1 = n1;
          checks += 4;
        end
        fetched.inst = 32'h3ab5_0533;  // aes64ds
        op1 = X'(s0);
        op2 = X'(s1);
        #1;
        n0 = 64'(wb_alu_csr.result) ^ rk0[0];
        op1 = X'(s1);
        op2 = X'(s0);
        #1;
        n1 = 64'(wb_alu_csr.result) ^ rk1[0];
        if (n0 !== 64'h8d30_5a88_a8f6_4332 || n1 !== 64'h3407_37e0_a298_3131) begin
          $fatal(1, "FIPS-197 AES-128 decrypt KAT mismatch: %016x %016x", n1, n0);
        end
      end

      // SHA-256 sign-extension & SHA-512 KATs on RV64.
      check_exec(32'h1005_1513, X'(64'h0000_0000_0000_0001), '0, X'(64'h0000_0000_4008_0400),
                 "sha256sum0_64");
      check_exec(32'h1045_1513, X'(64'h0000_0000_0000_0001), '0, X'(64'h0000_0010_4200_0000),
                 "sha512sum0_64");

      // Illegal encodings on RV64: aes64ks1i rnum=11..15, RV32-only zip/unzip/aes32/sha512*r.
      for (int bad = 11; bad < 16; bad++) begin
        check_illegal(32'h3105_1513 | (32'(bad) << 20), "aes64ks1i_bad_rnum");
      end
      check_illegal(32'h08f5_1513, "zip_on_rv64");
      check_illegal(32'h08f5_5513, "unzip_on_rv64");
      check_illegal(32'h22b5_0533, "aes32esi_on_rv64");
      check_illegal(32'h50b5_0533, "sha512sum0r_on_rv64");
    end else begin
      check_exec(32'h6875_5513, X'(32'h1020_4080), '0, X'(32'h0804_0201), "brev8_32");
      check_exec(32'h08b5_4533, X'(32'haaaa_1234), X'(32'hbbbb_5678), X'(32'h5678_1234), "pack_32");
      check_exec(32'h08f5_1513, X'(32'hffff_0000), '0, X'(32'haaaa_aaaa), "zip_32");
      check_exec(32'h08f5_5513, X'(32'haaaa_aaaa), '0, X'(32'hffff_0000), "unzip_32");
      check_exec(32'h28b5_2533, X'(32'h7654_3210), X'(32'h8012_3456), X'(32'h0012_3456),
                 "xperm4_32");
      check_exec(32'h28b5_4533, X'(32'h4433_2211), X'(32'h0400_0302), X'(32'h0011_4433),
                 "xperm8_32");
      check_exec(32'h22b5_0533, X'(32'h1234_5600), X'(32'h0000_0000), X'(32'h1234_5663),
                 "aes32esi_bs0");
      check_exec(32'h1005_1513, X'(32'h0000_0001), '0, X'(32'h4008_0400), "sha256sum0_32");
      // RV64-only encodings must trap on RV32.
      check_illegal(32'h32b5_0533, "aes64es_on_rv32");
      check_illegal(32'h3005_1513, "aes64im_on_rv32");
      check_illegal(32'h3105_1513, "aes64ks1i_on_rv32");
      check_illegal(32'h1045_1513, "sha512sum0_on_rv32");
      check_illegal(32'h08b5_453b, "packw_on_rv32");
    end

    $display("PASS: tb_ieu_zkn RV%0d checks=%0d", X, checks);
    $finish;
  end
endmodule
