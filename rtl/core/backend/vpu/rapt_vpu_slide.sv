// Combinational slide element routing, independent of VRF geometry and ports.
// Caller validates instruction/group legality, supplies VLMAX for current SEW
// and LMUL, and sign-extends integer scalar data when scalar_select is asserted.
// Upward slides require disjoint source/destination groups. Downward slides may
// alias when the caller processes destination indices in increasing order.
module rapt_vpu_slide #(
    parameter int XLEN = 64,
    parameter int VLEN = 128,
    parameter int IndexBits = $clog2(VLEN)+1
) (
    input logic up,
    single,
    mask_active,
    input logic [IndexBits-1:0] index,
    vl,
    vlmax,
    vstart,
    input logic [XLEN-1:0] offset,
    output logic write_element,
    read_source,
    scalar_select,
    output logic [IndexBits-1:0] source_index
);
  // An offset wider than the index always misses. The extra position bit
  // captures a borrow on slide-up or a carry on slide-down.
  wire offset_high = !single && |offset[XLEN-1:IndexBits];
  wire [IndexBits-1:0] distance = single ? IndexBits'(1) : offset[IndexBits-1:0];
  // Invert the addend and supply carry-in for an upward slide.
  wire [IndexBits:0] addend = up ? ~{1'b0, distance} : {1'b0, distance};
  wire [IndexBits:0] position = {1'b0, index} + addend + (IndexBits+1)'(up);

  always_comb begin
    write_element = mask_active && index >= vstart && index < vl;
    read_source = 0;
    scalar_select = 0;
    source_index = 0;
    if (write_element) begin
      if (single && ((up && index == 0) || (!up && index == vl - 1'b1))) scalar_select = 1;
      else if (offset_high || position[IndexBits]) write_element = !up;
      else if (position[IndexBits-1:0] < vlmax) begin
        read_source = 1;
        source_index = IndexBits'(position);
      end
      // An active downward destination with neither source nor scalar gets 0.
    end
  end
endmodule
