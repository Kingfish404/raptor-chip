// KU15P 4 GiB DDR4 native SoC address-map constants for directed verification.
package rapt_fpga_map_pkg;
  localparam longint unsigned RomBase = 64'h2000_0000;
  localparam longint unsigned RomBytes = 64'h0001_0000;
  localparam longint unsigned SramBase = 64'h0f00_0000;
  localparam longint unsigned SramBytes = 64'h0000_2000;
  localparam longint unsigned UartBase = 64'h1000_0000;
  localparam longint unsigned UartBytes = 64'h0000_0100;
  localparam longint unsigned BlitterBase = 64'h1000_b000;
  localparam longint unsigned BlitterBytes = 64'h0000_1000;
  localparam longint unsigned VblkBase = 64'h1000_c000;
  localparam longint unsigned VblkBytes = 64'h0000_1000;
  localparam longint unsigned RamBase = 64'h8000_0000;
  localparam longint unsigned DdrBytes = 64'h1_0000_0000;
endpackage
