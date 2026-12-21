// rapt_sram_blackbox.v
//
// Blackbox declarations for the OpenRAM-compiled cache SRAM macros.
// Read by Yosys / Verilator as port-only stubs so the cache RTL (which
// instantiates these from rapt_sram_1rw under `RAPT_USE_SRAM_MACRO`) can
// elaborate without pulling in the heavy OpenRAM functional Verilog. STA
// gets timing from the matching .lib files produced by OpenRAM.
//
// The RTL instantiates the single-port (1RW) variants: one address/data
// port shared by read and write (csb0 low = selected, web0 low = write,
// web0 high = read).
//
// Data macros use byte-write enables (write_size=8). The 22-bit directory
// macros use a single full-word write enable (write_size=22).

/* verilator lint_off DECLFILENAME */
/* verilator lint_off UNUSEDSIGNAL */

(* blackbox *)
module rapt_openram_1rw_2x32 (
    input wire [15:0] ctrl,
    input wire clk0,
    csb0,
    web0,
    input wire [3:0] wmask0,
    input wire [0:0] addr0,
    input wire [31:0] din0,
    output wire [31:0] dout0
);
endmodule

(* blackbox *)
module rapt_openram_1rw_8x32 (
    input wire [15:0] ctrl,
    input wire clk0,
    csb0,
    web0,
    input wire [3:0] wmask0,
    input wire [2:0] addr0,
    input wire [31:0] din0,
    output wire [31:0] dout0
);
endmodule

(* blackbox *)
module rapt_openram_1rw_32x32 (
    input  wire [15:0] ctrl,
    input  wire        clk0,
    input  wire        csb0,
    input  wire        web0,
    input  wire [3:0]  wmask0,
    input  wire [4:0]  addr0,
    input  wire [31:0] din0,
    output wire [31:0] dout0
);
endmodule

(* blackbox *)
module rapt_openram_1rw_64x32 (
    input wire [15:0] ctrl,
    input wire clk0,
    csb0,
    web0,
    input wire [3:0] wmask0,
    input wire [5:0] addr0,
    input wire [31:0] din0,
    output wire [31:0] dout0
);
endmodule

(* blackbox *)
module rapt_openram_1rw_16x32 (
    input  wire [15:0] ctrl,
    input  wire        clk0,
    input  wire        csb0,
    input  wire        web0,
    input  wire [3:0]  wmask0,
    input  wire [3:0]  addr0,
    input  wire [31:0] din0,
    output wire [31:0] dout0
);
endmodule

(* blackbox *)
module rapt_openram_1rw_16x64 (
    input  wire [15:0] ctrl,
    input  wire        clk0,
    input  wire        csb0,
    input  wire        web0,
    input  wire [7:0]  wmask0,
    input  wire [3:0]  addr0,
    input  wire [63:0] din0,
    output wire [63:0] dout0
);
endmodule

(* blackbox *)
module rapt_openram_1rw_512x32 (
    input wire [15:0] ctrl,
    input wire clk0,
    csb0,
    web0,
    input wire [3:0] wmask0,
    input wire [8:0] addr0,
    input wire [31:0] din0,
    output wire [31:0] dout0
);
endmodule

(* blackbox *)
module rapt_openram_1rw_512x22 (
    input wire [15:0] ctrl,
    input wire clk0,
    csb0,
    web0,
    input wire [0:0] wmask0,
    input wire [8:0] addr0,
    input wire [21:0] din0,
    output wire [21:0] dout0
);
endmodule

(* blackbox *)
module rapt_openram_1rw_1024x22 (
    input wire [15:0] ctrl,
    input wire clk0,
    csb0,
    web0,
    input wire [0:0] wmask0,
    input wire [9:0] addr0,
    input wire [21:0] din0,
    output wire [21:0] dout0
);
endmodule

(* blackbox *)
module rapt_openram_1rw_1024x32 (
    input wire [15:0] ctrl,
    input wire clk0,
    csb0,
    web0,
    input wire [3:0] wmask0,
    input wire [9:0] addr0,
    input wire [31:0] din0,
    output wire [31:0] dout0
);
endmodule

(* blackbox *)
module rapt_openram_1rw_1024x64 (
    input wire [15:0] ctrl,
    input wire clk0,
    csb0,
    web0,
    input wire [7:0] wmask0,
    input wire [9:0] addr0,
    input wire [63:0] din0,
    output wire [63:0] dout0
);
endmodule

(* blackbox *)
module rapt_openram_1rw_2x128 (
    input wire [15:0] ctrl,
    input wire clk0,
    csb0,
    web0,
    input wire [15:0] wmask0,
    input wire [0:0] addr0,
    input wire [127:0] din0,
    output wire [127:0] dout0
);
endmodule

(* blackbox *)
module rapt_openram_1rw_8x128 (
    input wire [15:0] ctrl,
    input wire clk0,
    csb0,
    web0,
    input wire [15:0] wmask0,
    input wire [2:0] addr0,
    input wire [127:0] din0,
    output wire [127:0] dout0
);
endmodule

(* blackbox *)
module rapt_openram_1rw_16x128 (
    input wire [15:0] ctrl,
    input wire clk0,
    csb0,
    web0,
    input wire [15:0] wmask0,
    input wire [3:0] addr0,
    input wire [127:0] din0,
    output wire [127:0] dout0
);
endmodule

(* blackbox *)
module rapt_openram_1rw_32x128 (
    input wire [15:0] ctrl,
    input wire clk0,
    csb0,
    web0,
    input wire [15:0] wmask0,
    input wire [4:0] addr0,
    input wire [127:0] din0,
    output wire [127:0] dout0
);
endmodule

(* blackbox *)
module rapt_openram_1rw_64x128 (
    input wire [15:0] ctrl,
    input wire clk0,
    csb0,
    web0,
    input wire [15:0] wmask0,
    input wire [5:0] addr0,
    input wire [127:0] din0,
    output wire [127:0] dout0
);
endmodule

(* blackbox *)
module rapt_openram_1rw_512x128 (
    input wire [15:0] ctrl,
    input wire clk0,
    csb0,
    web0,
    input wire [15:0] wmask0,
    input wire [8:0] addr0,
    input wire [127:0] din0,
    output wire [127:0] dout0
);
endmodule

(* blackbox *)
module rapt_openram_1rw_1024x128 (
    input wire [15:0] ctrl,
    input wire clk0,
    csb0,
    web0,
    input wire [15:0] wmask0,
    input wire [9:0] addr0,
    input wire [127:0] din0,
    output wire [127:0] dout0
);
endmodule

(* blackbox *)
module rapt_openram_1rw_2048x32 (
    input wire [15:0] ctrl,
    input wire clk0,
    csb0,
    web0,
    input wire [3:0] wmask0,
    input wire [10:0] addr0,
    input wire [31:0] din0,
    output wire [31:0] dout0
);
endmodule

(* blackbox *)
module rapt_openram_1rw_2048x64 (
    input wire [15:0] ctrl,
    input wire clk0,
    csb0,
    web0,
    input wire [7:0] wmask0,
    input wire [10:0] addr0,
    input wire [63:0] din0,
    output wire [63:0] dout0
);
endmodule

(* blackbox *)
module rapt_openram_1rw_4096x64 (
    input wire [15:0] ctrl,
    input wire clk0,
    csb0,
    web0,
    input wire [7:0] wmask0,
    input wire [11:0] addr0,
    input wire [63:0] din0,
    output wire [63:0] dout0
);
endmodule

/* verilator lint_on UNUSEDSIGNAL */
/* verilator lint_on DECLFILENAME */

(* blackbox *)
module rapt_openram_1rw_2x64 (
    input wire [15:0] ctrl,
    input wire clk0,
    csb0,
    web0,
    input wire [7:0] wmask0,
    input wire [0:0] addr0,
    input wire [63:0] din0,
    output wire [63:0] dout0
);
endmodule

(* blackbox *)
module rapt_openram_1rw_4x64 (
    input wire [15:0] ctrl,
    input wire clk0,
    csb0,
    web0,
    input wire [7:0] wmask0,
    input wire [1:0] addr0,
    input wire [63:0] din0,
    output wire [63:0] dout0
);
endmodule

(* blackbox *)
module rapt_openram_1rw_8x64 (
    input wire [15:0] ctrl,
    input wire clk0,
    csb0,
    web0,
    input wire [7:0] wmask0,
    input wire [2:0] addr0,
    input wire [63:0] din0,
    output wire [63:0] dout0
);
endmodule

(* blackbox *)
module rapt_openram_1rw_32x64 (
    input wire [15:0] ctrl,
    input wire clk0,
    csb0,
    web0,
    input wire [7:0] wmask0,
    input wire [4:0] addr0,
    input wire [63:0] din0,
    output wire [63:0] dout0
);
endmodule

(* blackbox *)
module rapt_openram_1rw_64x64 (
    input wire [15:0] ctrl,
    input wire clk0,
    csb0,
    web0,
    input wire [7:0] wmask0,
    input wire [5:0] addr0,
    input wire [63:0] din0,
    output wire [63:0] dout0
);
endmodule

(* blackbox *)
module rapt_openram_1rw_128x64 (
    input wire [15:0] ctrl,
    input wire clk0,
    csb0,
    web0,
    input wire [7:0] wmask0,
    input wire [6:0] addr0,
    input wire [63:0] din0,
    output wire [63:0] dout0
);
endmodule

(* blackbox *)
module rapt_openram_1rw_256x64 (
    input wire [15:0] ctrl,
    input wire clk0,
    csb0,
    web0,
    input wire [7:0] wmask0,
    input wire [7:0] addr0,
    input wire [63:0] din0,
    output wire [63:0] dout0
);
endmodule

(* blackbox *)
module rapt_openram_1rw_512x64 (
    input wire [15:0] ctrl,
    input wire clk0,
    csb0,
    web0,
    input wire [7:0] wmask0,
    input wire [8:0] addr0,
    input wire [63:0] din0,
    output wire [63:0] dout0
);
endmodule

(* blackbox *)
module rapt_openram_2rw_32x64 (
    input wire [15:0] ctrl,
    input wire clk0,
    csb0,
    web0,
    input wire [4:0] addr0,
    input wire [63:0] din0,
    output wire [63:0] dout0,
    input wire clk1,
    csb1,
    web1,
    input wire [4:0] addr1,
    input wire [63:0] din1,
    output wire [63:0] dout1
);
endmodule

(* blackbox *)
module rapt_openram_2rw_1024x18 (
    input wire [15:0] ctrl,
    input wire clk0,
    csb0,
    web0,
    input wire [9:0] addr0,
    input wire [17:0] din0,
    output wire [17:0] dout0,
    input wire clk1,
    csb1,
    web1,
    input wire [9:0] addr1,
    input wire [17:0] din1,
    output wire [17:0] dout1
);
endmodule

(* blackbox *)
module rapt_openram_2rw_512x18 (
    input wire [15:0] ctrl,
    input wire clk0,
    csb0,
    web0,
    input wire [8:0] addr0,
    input wire [17:0] din0,
    output wire [17:0] dout0,
    input wire clk1,
    csb1,
    web1,
    input wire [8:0] addr1,
    input wire [17:0] din1,
    output wire [17:0] dout1
);
endmodule

(* blackbox *)
module rapt_openram_1r1w_32x64 (
    input wire [15:0] ctrl,
    input wire clk0,
    csb0,
    web0,
    input wire [7:0] wmask0,
    input wire [4:0] addr0,
    input wire [63:0] din0,
    input wire clk1,
    csb1,
    input wire [4:0] addr1,
    output wire [63:0] dout1
);
endmodule

(* blackbox *)
module rapt_openram_1r1w_64x64 (
    input wire [15:0] ctrl,
    input wire clk0,
    csb0,
    web0,
    input wire [7:0] wmask0,
    input wire [5:0] addr0,
    input wire [63:0] din0,
    input wire clk1,
    csb1,
    input wire [5:0] addr1,
    output wire [63:0] dout1
);
endmodule

(* blackbox *)
module rapt_openram_1r1w_512x42 (
    input wire [15:0] ctrl,
    input wire clk0,
    csb0,
    web0,
    input wire [0:0] wmask0,
    input wire [8:0] addr0,
    input wire [41:0] din0,
    input wire clk1,
    csb1,
    input wire [8:0] addr1,
    output wire [41:0] dout1
);
endmodule

(* blackbox *)
module rapt_openram_1r1w_1024x42 (
    input wire [15:0] ctrl,
    input wire clk0,
    csb0,
    web0,
    input wire [0:0] wmask0,
    input wire [9:0] addr0,
    input wire [41:0] din0,
    input wire clk1,
    csb1,
    input wire [9:0] addr1,
    output wire [41:0] dout1
);
endmodule

(* blackbox *)
module rapt_openram_1r1w_2048x42 (
    input wire [15:0] ctrl,
    input wire clk0,
    csb0,
    web0,
    input wire [0:0] wmask0,
    input wire [10:0] addr0,
    input wire [41:0] din0,
    input wire clk1,
    csb1,
    input wire [10:0] addr1,
    output wire [41:0] dout1
);
endmodule

(* blackbox *)
module rapt_openram_1r1w_8x64 (
    input wire [15:0] ctrl,
    input wire clk0,
    csb0,
    web0,
    input wire [7:0] wmask0,
    input wire [2:0] addr0,
    input wire [63:0] din0,
    input wire clk1,
    csb1,
    input wire [2:0] addr1,
    output wire [63:0] dout1
);
endmodule

(* blackbox *)
module rapt_openram_1r1w_32x80 (
    input wire [15:0] ctrl,
    input wire clk0,
    csb0,
    web0,
    input wire [9:0] wmask0,
    input wire [4:0] addr0,
    input wire [79:0] din0,
    input wire clk1,
    csb1,
    input wire [4:0] addr1,
    output wire [79:0] dout1
);
endmodule

(* blackbox *)
module rapt_openram_1r1w_128x32 (
    input wire [15:0] ctrl,
    input wire clk0,
    csb0,
    web0,
    input wire [3:0] wmask0,
    input wire [6:0] addr0,
    input wire [31:0] din0,
    input wire clk1,
    csb1,
    input wire [6:0] addr1,
    output wire [31:0] dout1
);
endmodule

(* blackbox *)
module rapt_openram_1r1w_128x48 (
    input wire [15:0] ctrl,
    input wire clk0,
    csb0,
    web0,
    input wire [5:0] wmask0,
    input wire [6:0] addr0,
    input wire [47:0] din0,
    input wire clk1,
    csb1,
    input wire [6:0] addr1,
    output wire [47:0] dout1
);
endmodule

(* blackbox *)
module rapt_openram_1r1w_128x64 (
    input wire [15:0] ctrl,
    input wire clk0,
    csb0,
    web0,
    input wire [7:0] wmask0,
    input wire [6:0] addr0,
    input wire [63:0] din0,
    input wire clk1,
    csb1,
    input wire [6:0] addr1,
    output wire [63:0] dout1
);
endmodule

(* blackbox *)
module rapt_openram_1r1w_256x64 (
    input wire [15:0] ctrl,
    input wire clk0,
    csb0,
    web0,
    input wire [7:0] wmask0,
    input wire [7:0] addr0,
    input wire [63:0] din0,
    input wire clk1,
    csb1,
    input wire [7:0] addr1,
    output wire [63:0] dout1
);
endmodule
