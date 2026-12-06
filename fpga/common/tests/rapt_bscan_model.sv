// Behavioral USER4 port. The test drives the same Capture/Shift/Update edges
// that the FPGA primitive produces after the board TAP selects USER4.
module BSCANE2 #(
    parameter int JTAG_CHAIN = 0
) (
    output logic TCK,
    CAPTURE,
    SHIFT,
    UPDATE,
    SEL,
    TDI,
    RESET,
    DRCK,
    RUNTEST,
    TMS,
    input logic TDO
);
  initial if (JTAG_CHAIN != 4) $fatal(1, "wrong USER chain");
endmodule

module BUFG (
    input logic I,
    output logic O
);
  assign O = I;
endmodule
