/* verilator lint_off DECLFILENAME */
`ifndef RAPT_IDU_IF_SVH
`define RAPT_IDU_IF_SVH
`include "rapt.svh"
interface idu_rnu_if #(
    parameter int Width = rapt_pkg::DecodeWidth,
    parameter type UopT = rapt_pkg::uop_t,
    parameter int XLEN = `RAPT_XLEN,
    parameter int RLEN = `RAPT_REG_LEN
);
  typedef struct packed {
    UopT uop;
    logic [`RAPT_PC_BITS_OF(XLEN)-1:0] pnpc;
    rapt_pkg::tage_meta_t tage_meta;
    logic [XLEN-1:0] op1;
    logic [XLEN-1:0] op2;
    logic [RLEN-1:0] rs1;
    logic [RLEN-1:0] rs2;
  } slot_t;
  slot_t slot[Width];
  logic valid[Width];
  logic ready[Width];
  logic prior_ghr_msb, prior_phr_msb;
  modport master(output slot, valid, prior_ghr_msb, prior_phr_msb, input ready);
  modport slave(input slot, valid, prior_ghr_msb, prior_phr_msb, output ready);
endinterface
`endif
