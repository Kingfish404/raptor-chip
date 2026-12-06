// OpenOCD DATA_REGISTER tunnel on USER4. Each outer scan ends in a seven-bit
// width and a one-bit DR selector. The extra DR clock aligns the returned TDO.
// Request and reply buses stay stable across their toggle handshake. At the
// supported adapter rate (TCK <= clk/128), a complete inner scan plus readback
// fits between successive USER4 Update-DR and Capture-DR edges.
module rapt_bscan_tunnel (
    input logic clk,
    input logic reset,
    output logic trst_n,
    output logic tck_en,
    output logic tms,
    output logic tdi,
    input logic tdo
);
  logic raw_tck, tck, capture, shift, update, selected, outer_tdi, tap_reset;
  logic [52:0] scan;
  BSCANE2 #(
      .JTAG_CHAIN(4)
  ) user4 (
      .TCK(raw_tck),
      .CAPTURE(capture),
      .SHIFT(shift),
      .UPDATE(update),
      .SEL(selected),
      .TDI(outer_tdi),
      .TDO(scan[0]),
      .RESET(tap_reset),
      .DRCK(),
      .RUNTEST(),
      .TMS()
  );

  // Distribute the primitive clock on the global network for scan-chain hold timing.
  BUFG scan_clock (
      .I(raw_tck),
      .O(tck)
  );

  wire clear = reset || tap_reset;
  (* ASYNC_REG = "TRUE" *) logic [1:0] core_reset, scan_reset;
  always_ff @(posedge clk or posedge clear) begin
    if (clear) core_reset <= '1;
    else core_reset <= {core_reset[0], 1'b0};
  end
  always_ff @(posedge tck or posedge clear) begin
    if (clear) scan_reset <= '1;
    else scan_reset <= {scan_reset[0], 1'b0};
  end
  logic request, acknowledge;
  (* ASYNC_REG = "TRUE" *) logic [1:0] sync_req, sync_ack;
  logic [40:0] request_data, reply;
  logic [5:0] request_width;
  logic request_dr;
  always_ff @(posedge tck or posedge scan_reset[1]) begin
    if (scan_reset[1]) begin
      request <= 0;
      sync_ack <= 0;
      scan <= '0;
      request_data <= '0;
      request_width <= '0;
      request_dr <= 0;
    end else begin
      sync_ack <= {sync_ack[0], acknowledge};
      if (selected && capture) scan <= {8'b0, reply, 4'b0};
      if (selected && shift) scan <= {outer_tdi, scan[52:1]};
      if (selected && update && request == sync_ack[1]) begin
        request_dr <= scan[52];
        request_width <= scan[50:45];
        if (!scan[52] && scan[51:45] == 5) begin
          request_data <= 41'(scan[44:40]);
          request <= !request;
        end else if (scan[52]) begin
          case (scan[51:45])
            1: begin
              request_data <= 41'(scan[43]);
              request <= !request;
            end
            32: begin
              request_data <= 41'(scan[43:12]);
              request <= !request;
            end
            41: begin
              request_data <= scan[43:3];
              request <= !request;
            end
            default: ;
          endcase
        end
      end
    end
  end

  typedef enum logic [2:0] {
    Idle,
    SelectDr,
    SelectIr,
    Capture,
    Payload,
    Exit1,
    Update
  } state_t;
  state_t state;
  logic readback, ir_scan;
  logic [5:0] remaining, dr_width;
  logic [40:0] serial;
  always_ff @(posedge clk or posedge core_reset[1]) begin
    if (core_reset[1]) begin
      sync_req <= '0;
      acknowledge <= 0;
      state <= Idle;
      readback <= 0;
      ir_scan <= 0;
      remaining <= 0;
      dr_width <= 32;
      serial <= '0;
      reply <= 41'h1000_1913;
    end else begin
      sync_req <= {sync_req[0], request};
      case (state)
        Idle:
        if (sync_req[1] != acknowledge) begin
          ir_scan <= !request_dr;
          readback <= 0;
          remaining <= request_width;
          serial <= request_data;
          if (!request_dr) begin
            case (request_data[4:0])
              5'h01, 5'h10: dr_width <= 32;
              5'h11: dr_width <= 41;
              default: dr_width <= 1;
            endcase
          end
          state <= SelectDr;
        end
        SelectDr: state <= ir_scan ? SelectIr : Capture;
        SelectIr: state <= Capture;
        Capture: state <= Payload;
        Payload: begin
          serial <= {tdo, serial[40:1]};
          remaining <= remaining - 1'b1;
          if (remaining == 1) state <= Exit1;
        end
        Exit1: state <= Update;
        Update: if (readback) begin
          case (dr_width)
            1: reply <= 41'(serial[40]);
            32: reply <= 41'(serial[40:9]);
            default: reply <= serial;
          endcase
          acknowledge <= sync_req[1];
          state <= Idle;
        end else begin
          readback <= 1;
          ir_scan <= 0;
          serial <= '0;
          remaining <= dr_width;
          state <= SelectDr;
        end
        default: state <= Idle;
      endcase
    end
  end

  // Idle clocks TMS=0, including the transition out of Test-Logic-Reset.
  // SelectDr starts in Select-DR-Scan after the request edge in Idle.
  assign trst_n = !core_reset[1];
  assign tck_en = 1'b1;
  assign tms = (state == Idle && sync_req[1] != acknowledge)
      || (state == SelectDr && ir_scan) || (state == Payload && remaining == 1)
      || state == Exit1 || (state == Update && !readback);
  assign tdi = state == Payload && !readback && serial[0];
endmodule
