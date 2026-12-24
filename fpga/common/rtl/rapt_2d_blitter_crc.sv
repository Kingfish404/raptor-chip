// One packed pixel per step, low byte first. The caller owns the tile accumulator
// and applies the initial and final complements.
module rapt_2d_blitter_crc (
    input  logic [31:0] crc_i,
    input  logic [31:0] pixel_i,
    output logic [31:0] crc_o
);
  always_comb begin
    crc_o = crc_i ^ pixel_i;
    for (int i = 0; i < 32; i++) begin
      crc_o = (crc_o >> 1) ^ ({32{crc_o[0]}} & 32'hedb8_8320);
    end
  end
endmodule
