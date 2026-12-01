`include "rapt.svh"

// Single-cycle scalar cryptography execution unit (Zkn = Zbkb + Zbkc + Zbkx +
// Zkne + Zknd + Zknh). Purely combinational and data-independent (Zkt-safe).
// CLMUL/CLMULH (Zbkc) and ROL/ROR/ANDN/ORN/XNOR/REV8 remain in rapt_ieu_alu/MDQ.
module rapt_ieu_crypto #(
    parameter int XLEN = `RAPT_XLEN
) (
    input  logic [XLEN-1:0] s1,
    input  logic [XLEN-1:0] s2,
    input  logic [    31:0] inst,
    output logic [XLEN-1:0] out_r
);
  function automatic logic [7:0] aes_sbox(input logic [7:0] x);
    case (x)
      8'h00: return 8'h63;
      8'h01: return 8'h7c;
      8'h02: return 8'h77;
      8'h03: return 8'h7b;
      8'h04: return 8'hf2;
      8'h05: return 8'h6b;
      8'h06: return 8'h6f;
      8'h07: return 8'hc5;
      8'h08: return 8'h30;
      8'h09: return 8'h01;
      8'h0a: return 8'h67;
      8'h0b: return 8'h2b;
      8'h0c: return 8'hfe;
      8'h0d: return 8'hd7;
      8'h0e: return 8'hab;
      8'h0f: return 8'h76;
      8'h10: return 8'hca;
      8'h11: return 8'h82;
      8'h12: return 8'hc9;
      8'h13: return 8'h7d;
      8'h14: return 8'hfa;
      8'h15: return 8'h59;
      8'h16: return 8'h47;
      8'h17: return 8'hf0;
      8'h18: return 8'had;
      8'h19: return 8'hd4;
      8'h1a: return 8'ha2;
      8'h1b: return 8'haf;
      8'h1c: return 8'h9c;
      8'h1d: return 8'ha4;
      8'h1e: return 8'h72;
      8'h1f: return 8'hc0;
      8'h20: return 8'hb7;
      8'h21: return 8'hfd;
      8'h22: return 8'h93;
      8'h23: return 8'h26;
      8'h24: return 8'h36;
      8'h25: return 8'h3f;
      8'h26: return 8'hf7;
      8'h27: return 8'hcc;
      8'h28: return 8'h34;
      8'h29: return 8'ha5;
      8'h2a: return 8'he5;
      8'h2b: return 8'hf1;
      8'h2c: return 8'h71;
      8'h2d: return 8'hd8;
      8'h2e: return 8'h31;
      8'h2f: return 8'h15;
      8'h30: return 8'h04;
      8'h31: return 8'hc7;
      8'h32: return 8'h23;
      8'h33: return 8'hc3;
      8'h34: return 8'h18;
      8'h35: return 8'h96;
      8'h36: return 8'h05;
      8'h37: return 8'h9a;
      8'h38: return 8'h07;
      8'h39: return 8'h12;
      8'h3a: return 8'h80;
      8'h3b: return 8'he2;
      8'h3c: return 8'heb;
      8'h3d: return 8'h27;
      8'h3e: return 8'hb2;
      8'h3f: return 8'h75;
      8'h40: return 8'h09;
      8'h41: return 8'h83;
      8'h42: return 8'h2c;
      8'h43: return 8'h1a;
      8'h44: return 8'h1b;
      8'h45: return 8'h6e;
      8'h46: return 8'h5a;
      8'h47: return 8'ha0;
      8'h48: return 8'h52;
      8'h49: return 8'h3b;
      8'h4a: return 8'hd6;
      8'h4b: return 8'hb3;
      8'h4c: return 8'h29;
      8'h4d: return 8'he3;
      8'h4e: return 8'h2f;
      8'h4f: return 8'h84;
      8'h50: return 8'h53;
      8'h51: return 8'hd1;
      8'h52: return 8'h00;
      8'h53: return 8'hed;
      8'h54: return 8'h20;
      8'h55: return 8'hfc;
      8'h56: return 8'hb1;
      8'h57: return 8'h5b;
      8'h58: return 8'h6a;
      8'h59: return 8'hcb;
      8'h5a: return 8'hbe;
      8'h5b: return 8'h39;
      8'h5c: return 8'h4a;
      8'h5d: return 8'h4c;
      8'h5e: return 8'h58;
      8'h5f: return 8'hcf;
      8'h60: return 8'hd0;
      8'h61: return 8'hef;
      8'h62: return 8'haa;
      8'h63: return 8'hfb;
      8'h64: return 8'h43;
      8'h65: return 8'h4d;
      8'h66: return 8'h33;
      8'h67: return 8'h85;
      8'h68: return 8'h45;
      8'h69: return 8'hf9;
      8'h6a: return 8'h02;
      8'h6b: return 8'h7f;
      8'h6c: return 8'h50;
      8'h6d: return 8'h3c;
      8'h6e: return 8'h9f;
      8'h6f: return 8'ha8;
      8'h70: return 8'h51;
      8'h71: return 8'ha3;
      8'h72: return 8'h40;
      8'h73: return 8'h8f;
      8'h74: return 8'h92;
      8'h75: return 8'h9d;
      8'h76: return 8'h38;
      8'h77: return 8'hf5;
      8'h78: return 8'hbc;
      8'h79: return 8'hb6;
      8'h7a: return 8'hda;
      8'h7b: return 8'h21;
      8'h7c: return 8'h10;
      8'h7d: return 8'hff;
      8'h7e: return 8'hf3;
      8'h7f: return 8'hd2;
      8'h80: return 8'hcd;
      8'h81: return 8'h0c;
      8'h82: return 8'h13;
      8'h83: return 8'hec;
      8'h84: return 8'h5f;
      8'h85: return 8'h97;
      8'h86: return 8'h44;
      8'h87: return 8'h17;
      8'h88: return 8'hc4;
      8'h89: return 8'ha7;
      8'h8a: return 8'h7e;
      8'h8b: return 8'h3d;
      8'h8c: return 8'h64;
      8'h8d: return 8'h5d;
      8'h8e: return 8'h19;
      8'h8f: return 8'h73;
      8'h90: return 8'h60;
      8'h91: return 8'h81;
      8'h92: return 8'h4f;
      8'h93: return 8'hdc;
      8'h94: return 8'h22;
      8'h95: return 8'h2a;
      8'h96: return 8'h90;
      8'h97: return 8'h88;
      8'h98: return 8'h46;
      8'h99: return 8'hee;
      8'h9a: return 8'hb8;
      8'h9b: return 8'h14;
      8'h9c: return 8'hde;
      8'h9d: return 8'h5e;
      8'h9e: return 8'h0b;
      8'h9f: return 8'hdb;
      8'ha0: return 8'he0;
      8'ha1: return 8'h32;
      8'ha2: return 8'h3a;
      8'ha3: return 8'h0a;
      8'ha4: return 8'h49;
      8'ha5: return 8'h06;
      8'ha6: return 8'h24;
      8'ha7: return 8'h5c;
      8'ha8: return 8'hc2;
      8'ha9: return 8'hd3;
      8'haa: return 8'hac;
      8'hab: return 8'h62;
      8'hac: return 8'h91;
      8'had: return 8'h95;
      8'hae: return 8'he4;
      8'haf: return 8'h79;
      8'hb0: return 8'he7;
      8'hb1: return 8'hc8;
      8'hb2: return 8'h37;
      8'hb3: return 8'h6d;
      8'hb4: return 8'h8d;
      8'hb5: return 8'hd5;
      8'hb6: return 8'h4e;
      8'hb7: return 8'ha9;
      8'hb8: return 8'h6c;
      8'hb9: return 8'h56;
      8'hba: return 8'hf4;
      8'hbb: return 8'hea;
      8'hbc: return 8'h65;
      8'hbd: return 8'h7a;
      8'hbe: return 8'hae;
      8'hbf: return 8'h08;
      8'hc0: return 8'hba;
      8'hc1: return 8'h78;
      8'hc2: return 8'h25;
      8'hc3: return 8'h2e;
      8'hc4: return 8'h1c;
      8'hc5: return 8'ha6;
      8'hc6: return 8'hb4;
      8'hc7: return 8'hc6;
      8'hc8: return 8'he8;
      8'hc9: return 8'hdd;
      8'hca: return 8'h74;
      8'hcb: return 8'h1f;
      8'hcc: return 8'h4b;
      8'hcd: return 8'hbd;
      8'hce: return 8'h8b;
      8'hcf: return 8'h8a;
      8'hd0: return 8'h70;
      8'hd1: return 8'h3e;
      8'hd2: return 8'hb5;
      8'hd3: return 8'h66;
      8'hd4: return 8'h48;
      8'hd5: return 8'h03;
      8'hd6: return 8'hf6;
      8'hd7: return 8'h0e;
      8'hd8: return 8'h61;
      8'hd9: return 8'h35;
      8'hda: return 8'h57;
      8'hdb: return 8'hb9;
      8'hdc: return 8'h86;
      8'hdd: return 8'hc1;
      8'hde: return 8'h1d;
      8'hdf: return 8'h9e;
      8'he0: return 8'he1;
      8'he1: return 8'hf8;
      8'he2: return 8'h98;
      8'he3: return 8'h11;
      8'he4: return 8'h69;
      8'he5: return 8'hd9;
      8'he6: return 8'h8e;
      8'he7: return 8'h94;
      8'he8: return 8'h9b;
      8'he9: return 8'h1e;
      8'hea: return 8'h87;
      8'heb: return 8'he9;
      8'hec: return 8'hce;
      8'hed: return 8'h55;
      8'hee: return 8'h28;
      8'hef: return 8'hdf;
      8'hf0: return 8'h8c;
      8'hf1: return 8'ha1;
      8'hf2: return 8'h89;
      8'hf3: return 8'h0d;
      8'hf4: return 8'hbf;
      8'hf5: return 8'he6;
      8'hf6: return 8'h42;
      8'hf7: return 8'h68;
      8'hf8: return 8'h41;
      8'hf9: return 8'h99;
      8'hfa: return 8'h2d;
      8'hfb: return 8'h0f;
      8'hfc: return 8'hb0;
      8'hfd: return 8'h54;
      8'hfe: return 8'hbb;
      default: return 8'h16;
    endcase
  endfunction

  function automatic logic [7:0] aes_isbox(input logic [7:0] x);
    case (x)
      8'h00: return 8'h52;
      8'h01: return 8'h09;
      8'h02: return 8'h6a;
      8'h03: return 8'hd5;
      8'h04: return 8'h30;
      8'h05: return 8'h36;
      8'h06: return 8'ha5;
      8'h07: return 8'h38;
      8'h08: return 8'hbf;
      8'h09: return 8'h40;
      8'h0a: return 8'ha3;
      8'h0b: return 8'h9e;
      8'h0c: return 8'h81;
      8'h0d: return 8'hf3;
      8'h0e: return 8'hd7;
      8'h0f: return 8'hfb;
      8'h10: return 8'h7c;
      8'h11: return 8'he3;
      8'h12: return 8'h39;
      8'h13: return 8'h82;
      8'h14: return 8'h9b;
      8'h15: return 8'h2f;
      8'h16: return 8'hff;
      8'h17: return 8'h87;
      8'h18: return 8'h34;
      8'h19: return 8'h8e;
      8'h1a: return 8'h43;
      8'h1b: return 8'h44;
      8'h1c: return 8'hc4;
      8'h1d: return 8'hde;
      8'h1e: return 8'he9;
      8'h1f: return 8'hcb;
      8'h20: return 8'h54;
      8'h21: return 8'h7b;
      8'h22: return 8'h94;
      8'h23: return 8'h32;
      8'h24: return 8'ha6;
      8'h25: return 8'hc2;
      8'h26: return 8'h23;
      8'h27: return 8'h3d;
      8'h28: return 8'hee;
      8'h29: return 8'h4c;
      8'h2a: return 8'h95;
      8'h2b: return 8'h0b;
      8'h2c: return 8'h42;
      8'h2d: return 8'hfa;
      8'h2e: return 8'hc3;
      8'h2f: return 8'h4e;
      8'h30: return 8'h08;
      8'h31: return 8'h2e;
      8'h32: return 8'ha1;
      8'h33: return 8'h66;
      8'h34: return 8'h28;
      8'h35: return 8'hd9;
      8'h36: return 8'h24;
      8'h37: return 8'hb2;
      8'h38: return 8'h76;
      8'h39: return 8'h5b;
      8'h3a: return 8'ha2;
      8'h3b: return 8'h49;
      8'h3c: return 8'h6d;
      8'h3d: return 8'h8b;
      8'h3e: return 8'hd1;
      8'h3f: return 8'h25;
      8'h40: return 8'h72;
      8'h41: return 8'hf8;
      8'h42: return 8'hf6;
      8'h43: return 8'h64;
      8'h44: return 8'h86;
      8'h45: return 8'h68;
      8'h46: return 8'h98;
      8'h47: return 8'h16;
      8'h48: return 8'hd4;
      8'h49: return 8'ha4;
      8'h4a: return 8'h5c;
      8'h4b: return 8'hcc;
      8'h4c: return 8'h5d;
      8'h4d: return 8'h65;
      8'h4e: return 8'hb6;
      8'h4f: return 8'h92;
      8'h50: return 8'h6c;
      8'h51: return 8'h70;
      8'h52: return 8'h48;
      8'h53: return 8'h50;
      8'h54: return 8'hfd;
      8'h55: return 8'hed;
      8'h56: return 8'hb9;
      8'h57: return 8'hda;
      8'h58: return 8'h5e;
      8'h59: return 8'h15;
      8'h5a: return 8'h46;
      8'h5b: return 8'h57;
      8'h5c: return 8'ha7;
      8'h5d: return 8'h8d;
      8'h5e: return 8'h9d;
      8'h5f: return 8'h84;
      8'h60: return 8'h90;
      8'h61: return 8'hd8;
      8'h62: return 8'hab;
      8'h63: return 8'h00;
      8'h64: return 8'h8c;
      8'h65: return 8'hbc;
      8'h66: return 8'hd3;
      8'h67: return 8'h0a;
      8'h68: return 8'hf7;
      8'h69: return 8'he4;
      8'h6a: return 8'h58;
      8'h6b: return 8'h05;
      8'h6c: return 8'hb8;
      8'h6d: return 8'hb3;
      8'h6e: return 8'h45;
      8'h6f: return 8'h06;
      8'h70: return 8'hd0;
      8'h71: return 8'h2c;
      8'h72: return 8'h1e;
      8'h73: return 8'h8f;
      8'h74: return 8'hca;
      8'h75: return 8'h3f;
      8'h76: return 8'h0f;
      8'h77: return 8'h02;
      8'h78: return 8'hc1;
      8'h79: return 8'haf;
      8'h7a: return 8'hbd;
      8'h7b: return 8'h03;
      8'h7c: return 8'h01;
      8'h7d: return 8'h13;
      8'h7e: return 8'h8a;
      8'h7f: return 8'h6b;
      8'h80: return 8'h3a;
      8'h81: return 8'h91;
      8'h82: return 8'h11;
      8'h83: return 8'h41;
      8'h84: return 8'h4f;
      8'h85: return 8'h67;
      8'h86: return 8'hdc;
      8'h87: return 8'hea;
      8'h88: return 8'h97;
      8'h89: return 8'hf2;
      8'h8a: return 8'hcf;
      8'h8b: return 8'hce;
      8'h8c: return 8'hf0;
      8'h8d: return 8'hb4;
      8'h8e: return 8'he6;
      8'h8f: return 8'h73;
      8'h90: return 8'h96;
      8'h91: return 8'hac;
      8'h92: return 8'h74;
      8'h93: return 8'h22;
      8'h94: return 8'he7;
      8'h95: return 8'had;
      8'h96: return 8'h35;
      8'h97: return 8'h85;
      8'h98: return 8'he2;
      8'h99: return 8'hf9;
      8'h9a: return 8'h37;
      8'h9b: return 8'he8;
      8'h9c: return 8'h1c;
      8'h9d: return 8'h75;
      8'h9e: return 8'hdf;
      8'h9f: return 8'h6e;
      8'ha0: return 8'h47;
      8'ha1: return 8'hf1;
      8'ha2: return 8'h1a;
      8'ha3: return 8'h71;
      8'ha4: return 8'h1d;
      8'ha5: return 8'h29;
      8'ha6: return 8'hc5;
      8'ha7: return 8'h89;
      8'ha8: return 8'h6f;
      8'ha9: return 8'hb7;
      8'haa: return 8'h62;
      8'hab: return 8'h0e;
      8'hac: return 8'haa;
      8'had: return 8'h18;
      8'hae: return 8'hbe;
      8'haf: return 8'h1b;
      8'hb0: return 8'hfc;
      8'hb1: return 8'h56;
      8'hb2: return 8'h3e;
      8'hb3: return 8'h4b;
      8'hb4: return 8'hc6;
      8'hb5: return 8'hd2;
      8'hb6: return 8'h79;
      8'hb7: return 8'h20;
      8'hb8: return 8'h9a;
      8'hb9: return 8'hdb;
      8'hba: return 8'hc0;
      8'hbb: return 8'hfe;
      8'hbc: return 8'h78;
      8'hbd: return 8'hcd;
      8'hbe: return 8'h5a;
      8'hbf: return 8'hf4;
      8'hc0: return 8'h1f;
      8'hc1: return 8'hdd;
      8'hc2: return 8'ha8;
      8'hc3: return 8'h33;
      8'hc4: return 8'h88;
      8'hc5: return 8'h07;
      8'hc6: return 8'hc7;
      8'hc7: return 8'h31;
      8'hc8: return 8'hb1;
      8'hc9: return 8'h12;
      8'hca: return 8'h10;
      8'hcb: return 8'h59;
      8'hcc: return 8'h27;
      8'hcd: return 8'h80;
      8'hce: return 8'hec;
      8'hcf: return 8'h5f;
      8'hd0: return 8'h60;
      8'hd1: return 8'h51;
      8'hd2: return 8'h7f;
      8'hd3: return 8'ha9;
      8'hd4: return 8'h19;
      8'hd5: return 8'hb5;
      8'hd6: return 8'h4a;
      8'hd7: return 8'h0d;
      8'hd8: return 8'h2d;
      8'hd9: return 8'he5;
      8'hda: return 8'h7a;
      8'hdb: return 8'h9f;
      8'hdc: return 8'h93;
      8'hdd: return 8'hc9;
      8'hde: return 8'h9c;
      8'hdf: return 8'hef;
      8'he0: return 8'ha0;
      8'he1: return 8'he0;
      8'he2: return 8'h3b;
      8'he3: return 8'h4d;
      8'he4: return 8'hae;
      8'he5: return 8'h2a;
      8'he6: return 8'hf5;
      8'he7: return 8'hb0;
      8'he8: return 8'hc8;
      8'he9: return 8'heb;
      8'hea: return 8'hbb;
      8'heb: return 8'h3c;
      8'hec: return 8'h83;
      8'hed: return 8'h53;
      8'hee: return 8'h99;
      8'hef: return 8'h61;
      8'hf0: return 8'h17;
      8'hf1: return 8'h2b;
      8'hf2: return 8'h04;
      8'hf3: return 8'h7e;
      8'hf4: return 8'hba;
      8'hf5: return 8'h77;
      8'hf6: return 8'hd6;
      8'hf7: return 8'h26;
      8'hf8: return 8'he1;
      8'hf9: return 8'h69;
      8'hfa: return 8'h14;
      8'hfb: return 8'h63;
      8'hfc: return 8'h55;
      8'hfd: return 8'h21;
      8'hfe: return 8'h0c;
      default: return 8'h7d;
    endcase
  endfunction

  function automatic logic [7:0] xtime(input logic [7:0] b);
    return {b[6:0], 1'b0} ^ (b[7] ? 8'h1b : 8'h00);
  endfunction

  function automatic logic [31:0] aes_mix_col(input logic [31:0] col);
    logic [7:0] b0, b1, b2, b3, m2_0, m2_1, m2_2, m2_3;
    logic [7:0] r0, r1, r2, r3;
    b0 = col[7:0];
    b1 = col[15:8];
    b2 = col[23:16];
    b3 = col[31:24];
    m2_0 = xtime(b0);
    m2_1 = xtime(b1);
    m2_2 = xtime(b2);
    m2_3 = xtime(b3);
    r0 = m2_0 ^ m2_1 ^ b1 ^ b2 ^ b3;
    r1 = b0 ^ m2_1 ^ m2_2 ^ b2 ^ b3;
    r2 = b0 ^ b1 ^ m2_2 ^ m2_3 ^ b3;
    r3 = m2_0 ^ b0 ^ b1 ^ b2 ^ m2_3;
    return {r3, r2, r1, r0};
  endfunction

  function automatic logic [31:0] aes_imix_col(input logic [31:0] col);
    logic [7:0] b0, b1, b2, b3;
    logic [7:0] m2_0, m4_0, m8_0, m2_1, m4_1, m8_1;
    logic [7:0] m2_2, m4_2, m8_2, m2_3, m4_3, m8_3;
    logic [7:0] m9_0, m11_0, m13_0, m14_0, m9_1, m11_1, m13_1, m14_1;
    logic [7:0] m9_2, m11_2, m13_2, m14_2, m9_3, m11_3, m13_3, m14_3;
    b0 = col[7:0];
    b1 = col[15:8];
    b2 = col[23:16];
    b3 = col[31:24];
    m2_0 = xtime(b0);
    m4_0 = xtime(m2_0);
    m8_0 = xtime(m4_0);
    m2_1 = xtime(b1);
    m4_1 = xtime(m2_1);
    m8_1 = xtime(m4_1);
    m2_2 = xtime(b2);
    m4_2 = xtime(m2_2);
    m8_2 = xtime(m4_2);
    m2_3 = xtime(b3);
    m4_3 = xtime(m2_3);
    m8_3 = xtime(m4_3);
    m9_0  = m8_0 ^ b0;
    m11_0 = m9_0 ^ m2_0;
    m13_0 = m9_0 ^ m4_0;
    m14_0 = m8_0 ^ m4_0 ^ m2_0;
    m9_1  = m8_1 ^ b1;
    m11_1 = m9_1 ^ m2_1;
    m13_1 = m9_1 ^ m4_1;
    m14_1 = m8_1 ^ m4_1 ^ m2_1;
    m9_2  = m8_2 ^ b2;
    m11_2 = m9_2 ^ m2_2;
    m13_2 = m9_2 ^ m4_2;
    m14_2 = m8_2 ^ m4_2 ^ m2_2;
    m9_3  = m8_3 ^ b3;
    m11_3 = m9_3 ^ m2_3;
    m13_3 = m9_3 ^ m4_3;
    m14_3 = m8_3 ^ m4_3 ^ m2_3;
    return {
      m11_0 ^ m13_1 ^ m9_2 ^ m14_3,
      m13_0 ^ m9_1 ^ m14_2 ^ m11_3,
      m9_0 ^ m14_1 ^ m11_2 ^ m13_3,
      m14_0 ^ m11_1 ^ m13_2 ^ m9_3
    };
  endfunction

  function automatic logic [31:0] ror32(input logic [31:0] v, input int unsigned sh);
    return (v >> sh) | (v << (32 - sh));
  endfunction

  function automatic logic [7:0] aes_rcon(input logic [3:0] rnum);
    case (rnum)
      4'd0: return 8'h01;
      4'd1: return 8'h02;
      4'd2: return 8'h04;
      4'd3: return 8'h08;
      4'd4: return 8'h10;
      4'd5: return 8'h20;
      4'd6: return 8'h40;
      4'd7: return 8'h80;
      4'd8: return 8'h1b;
      4'd9: return 8'h36;
      default: return 8'h00;
    endcase
  endfunction

  logic [6:0] opcode, funct7;
  logic [2:0] funct3;
  logic [4:0] rs2_field;
  assign opcode    = inst[6:0];
  assign funct3    = inst[14:12];
  assign rs2_field = inst[24:20];
  assign funct7    = inst[31:25];

  // Shared bit-manipulation and permutation results (RV32 & RV64).
  logic [XLEN-1:0] brev8_res, xperm4_res, xperm8_res;
  for (genvar b = 0; b < XLEN / 8; b++) begin : g_brev8_byte
    for (genvar i = 0; i < 8; i++) begin : g_brev8_bit
      assign brev8_res[8*b+i] = s1[8*b+(7-i)];
    end
  end
  always_comb begin
    xperm4_res = '0;
    xperm8_res = '0;
    for (int i = 0; i < XLEN / 4; i++) begin
      logic [3:0] idx4;
      idx4 = s2[4*i+:4];
      if (int'(idx4) < (XLEN / 4)) xperm4_res[4*i+:4] = s1[4*int'(idx4)+:4];
    end
    for (int i = 0; i < XLEN / 8; i++) begin
      logic [7:0] idx8;
      idx8 = s2[8*i+:8];
      if (int'(idx8) < (XLEN / 8)) xperm8_res[8*i+:8] = s1[8*int'(idx8)+:8];
    end
  end

  // SHA-256 unary functions (RV32 & RV64; sign-extended from bit 31 on RV64).
  logic [31:0] s1_lo32, sha256_w;
  assign s1_lo32 = s1[31:0];
  always_comb begin
    case (rs2_field[1:0])
      2'd0: sha256_w = ror32(s1_lo32, 2) ^ ror32(s1_lo32, 13) ^ ror32(s1_lo32, 22);
      2'd1: sha256_w = ror32(s1_lo32, 6) ^ ror32(s1_lo32, 11) ^ ror32(s1_lo32, 25);
      2'd2: sha256_w = ror32(s1_lo32, 7) ^ ror32(s1_lo32, 18) ^ (s1_lo32 >> 3);
      default: sha256_w = ror32(s1_lo32, 17) ^ ror32(s1_lo32, 19) ^ (s1_lo32 >> 10);
    endcase
  end

  if (XLEN == 64) begin : g_rv64
    // Share the low 4 forward S-boxes between aes64es/esm and aes64ks1i, and
    // share the 64-bit InvMixColumns network between aes64dsm and aes64im.
    wire is_ks1i = (opcode == 7'h13) && (funct7 == 7'b0011000) && rs2_field[4];
    wire is_aes64im = (opcode == 7'h13) && (funct7 == 7'b0011000) && !rs2_field[4];
    wire [3:0] rnum = inst[23:20];
    wire [31:0] ks1_rot = (rnum == 4'ha) ? s1[63:32] : {s1[39:32], s1[63:40]};
    wire [63:0] sr_enc = {
      s1[31:24], s2[55:48], s2[15:8], s1[39:32], s2[63:56], s2[23:16], s1[47:40], s1[7:0]
    };
    wire [63:0] sr_dec = {
      s2[31:24], s2[55:48], s1[15:8], s1[39:32], s1[63:56], s2[23:16], s2[47:40], s1[7:0]
    };
    wire [63:0] sbox_in = is_ks1i ? {32'b0, ks1_rot} : sr_enc;
    logic [63:0] sbox_out, isbox_out;
    for (genvar b = 0; b < 8; b++) begin : g_sbox64
      assign sbox_out[8*b+:8]  = aes_sbox(sbox_in[8*b+:8]);
      assign isbox_out[8*b+:8] = aes_isbox(sr_dec[8*b+:8]);
    end
    wire [31:0] ks1_word = sbox_out[31:0] ^ {24'b0, aes_rcon(rnum)};
    wire [63:0] mix_out = {aes_mix_col(sbox_out[63:32]), aes_mix_col(sbox_out[31:0])};
    wire [63:0] imix_in = is_aes64im ? s1 : isbox_out;
    wire [63:0] imix_out = {aes_imix_col(imix_in[63:32]), aes_imix_col(imix_in[31:0])};
    wire [31:0] ks2_w0 = s1[63:32] ^ s2[31:0];
    wire [63:0] ks2_out = {ks2_w0 ^ s2[63:32], ks2_w0};

    function automatic logic [63:0] ror64(input logic [63:0] v, input int unsigned sh);
      return (v >> sh) | (v << (64 - sh));
    endfunction

    logic [63:0] sha512_res;
    always_comb begin
      case (rs2_field[1:0])
        2'd0: sha512_res = ror64(s1, 28) ^ ror64(s1, 34) ^ ror64(s1, 39);
        2'd1: sha512_res = ror64(s1, 14) ^ ror64(s1, 18) ^ ror64(s1, 41);
        2'd2: sha512_res = ror64(s1, 1) ^ ror64(s1, 8) ^ (s1 >> 7);
        default: sha512_res = ror64(s1, 19) ^ ror64(s1, 61) ^ (s1 >> 6);
      endcase
    end

    wire [31:0] packw_lo = {s2[15:0], s1[15:0]};
    always_comb begin
      out_r = '0;
      if (opcode == 7'h3b) begin
        // PACKW
        out_r = {{32{packw_lo[31]}}, packw_lo};
      end else if (opcode == 7'h13) begin
        if (funct3 == 3'b101) begin
          out_r = brev8_res;
        end else if (funct7 == 7'b0011000) begin
          out_r = is_ks1i ? {ks1_word, ks1_word} : imix_out;
        end else begin
          out_r = rs2_field[2] ? sha512_res : {{32{sha256_w[31]}}, sha256_w};
        end
      end else begin
        case (funct7)
          7'b0000100: out_r = funct3[0] ? {48'b0, s2[7:0], s1[7:0]} : {s2[31:0], s1[31:0]};
          7'b0010100: out_r = funct3[2] ? xperm8_res : xperm4_res;
          7'b0011001: out_r = sbox_out;
          7'b0011011: out_r = mix_out;
          7'b0011101: out_r = isbox_out;
          7'b0011111: out_r = imix_out;
          7'b0111111: out_r = ks2_out;
          default: out_r = '0;
        endcase
      end
    end
  end else begin : g_rv32
    logic [31:0] zip_res, unzip_res;
    for (genvar i = 0; i < 16; i++) begin : g_zip32
      assign zip_res[2*i]      = s1[i];
      assign zip_res[2*i+1]    = s1[i+16];
      assign unzip_res[i]      = s1[2*i];
      assign unzip_res[i+16]   = s1[2*i+1];
    end

    wire [1:0] bs = inst[31:30];
    wire [7:0] u8 = s2[8*bs+:8];
    wire [7:0] sb_f = aes_sbox(u8);
    wire [7:0] sb_i = aes_isbox(u8);
    wire [31:0] aes32_es_col  = {24'b0, sb_f};
    wire [31:0] aes32_esm_col = aes_mix_col(aes32_es_col);
    wire [31:0] aes32_ds_col  = {24'b0, sb_i};
    wire [31:0] aes32_dsm_col = aes_imix_col(aes32_ds_col);
    logic [31:0] aes32_col, aes32_rot;
    always_comb begin
      case (inst[27:26])
        2'b00: aes32_col = aes32_es_col;
        2'b01: aes32_col = aes32_esm_col;
        2'b10: aes32_col = aes32_ds_col;
        default: aes32_col = aes32_dsm_col;
      endcase
      case (bs)
        2'd0: aes32_rot = aes32_col;
        2'd1: aes32_rot = {aes32_col[23:0], aes32_col[31:24]};
        2'd2: aes32_rot = {aes32_col[15:0], aes32_col[31:16]};
        default: aes32_rot = {aes32_col[7:0], aes32_col[31:8]};
      endcase
    end

    logic [31:0] sha512_rv32;
    always_comb begin
      case (funct7[3:0])
        4'b1000: sha512_rv32 = (s1 << 25) ^ (s1 << 30) ^ (s1 >> 28)
                             ^ (s2 >> 7) ^ (s2 >> 2) ^ (s2 << 4);
        4'b1001: sha512_rv32 = (s1 << 23) ^ (s1 >> 14) ^ (s1 >> 18)
                             ^ (s2 >> 9) ^ (s2 << 18) ^ (s2 << 14);
        4'b1010: sha512_rv32 = (s1 >> 1) ^ (s1 >> 7) ^ (s1 >> 8)
                             ^ (s2 << 31) ^ (s2 << 25) ^ (s2 << 24);
        4'b1110: sha512_rv32 = (s1 >> 1) ^ (s1 >> 7) ^ (s1 >> 8)
                             ^ (s2 << 31) ^ (s2 << 24);
        4'b1011: sha512_rv32 = (s1 << 3) ^ (s1 >> 6) ^ (s1 >> 19)
                             ^ (s2 >> 29) ^ (s2 << 26) ^ (s2 << 13);
        default: sha512_rv32 = (s1 << 3) ^ (s1 >> 6) ^ (s1 >> 19)
                             ^ (s2 >> 29) ^ (s2 << 13);
      endcase
    end

    always_comb begin
      out_r = '0;
      if (opcode == 7'h13) begin
        if (funct3 == 3'b101) begin
          out_r = funct7[5] ? brev8_res : unzip_res;
        end else begin
          out_r = funct7[2] ? zip_res : sha256_w;
        end
      end else if (funct3 == 3'b000) begin
        out_r = inst[29] ? (s1 ^ aes32_rot) : sha512_rv32;
      end else if (funct7 == 7'b0000100) begin
        out_r = funct3[0] ? {16'b0, s2[7:0], s1[7:0]} : {s2[15:0], s1[15:0]};
      end else begin
        out_r = funct3[2] ? xperm8_res : xperm4_res;
      end
    end
  end
endmodule
