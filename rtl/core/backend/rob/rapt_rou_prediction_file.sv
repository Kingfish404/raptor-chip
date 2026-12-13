`include "rapt.svh"

// Checkpoint-indexed branch prediction storage for ROU control-flow resolution
// and youngest_npc tracking. Uses single-writer distributed RAM banks on FPGA
// when RenameWidth > 1, and a register file on ASIC / reference simulation.
module rapt_rou_prediction_file #(
    parameter int unsigned RenameWidth = rapt_pkg::RenameWidth,
    parameter int unsigned CheckpointEntries = rapt_pkg::BranchCheckpoints,
    parameter int unsigned CheckpointBits = rapt_pkg::index_bits(CheckpointEntries),
    parameter int unsigned PredictionReads = 1,
    parameter int unsigned PcW = `RAPT_PC_BITS_OF(`RAPT_XLEN)
) (
    input logic clock,
    /* verilator lint_off UNUSEDSIGNAL */
    input logic flush_pipe,
    /* verilator lint_on UNUSEDSIGNAL */
    input logic write_en[RenameWidth],
    input logic write_checkpoint_valid[RenameWidth],
    input logic [CheckpointBits-1:0] write_checkpoint[RenameWidth],
    input logic [PcW-1:1] write_pnpc[RenameWidth],
    input logic write_taken[RenameWidth],
    input logic [CheckpointBits-1:0] read_index[PredictionReads],
    output logic [PcW-1:0] prediction[PredictionReads],
`ifndef SYNTHESIS
    output logic [PcW-1:1] predicted_npc_o[CheckpointEntries],
    output logic predicted_taken_o[CheckpointEntries],
`endif
    /* verilator lint_off UNUSEDSIGNAL */
    input logic reset
    /* verilator lint_on UNUSEDSIGNAL */
);
  typedef logic [PcW-1:0] prediction_t;

  if (!(CheckpointEntries > 0)) begin : g_invalid_config_0
    $error("Invalid rapt_rou_prediction_file configuration");
  end

  logic prediction_write[RenameWidth];
  for (genvar s = 0; s < RenameWidth; s++) begin : g_prediction_write
    assign prediction_write[s] = write_en[s] && write_checkpoint_valid[s]
        && int'(write_checkpoint[s]) < CheckpointEntries;
  end

  localparam bit BankPredictions = `RAPT_FPGA_LUTRAM && RenameWidth > 1;
  if (BankPredictions) begin : g_prediction_banks
    // A rename lane owns one write port. Each checkpoint records which lane
    // last wrote it, so each completion reads single-writer distributed RAMs.
    localparam int WriterBits = rapt_pkg::index_bits(RenameWidth);
    logic [WriterBits-1:0] writer[CheckpointEntries];
    prediction_t bank_read[PredictionReads][RenameWidth];
    for (genvar s = 0; s < RenameWidth; s++) begin : g_bank
      prediction_t words[CheckpointEntries];
      always_ff @(posedge clock) begin
        if (prediction_write[s]) words[write_checkpoint[s]] <= {write_pnpc[s], write_taken[s]};
      end
      for (genvar r = 0; r < PredictionReads; r++) begin : g_bank_read
        assign bank_read[r][s] = words[read_index[r]];
      end
    end
    always_ff @(posedge clock) begin
      for (int s = 0; s < RenameWidth; s++)
      if (prediction_write[s]) writer[write_checkpoint[s]] <= WriterBits'(s);
    end
    for (genvar r = 0; r < PredictionReads; r++) begin : g_read
      assign prediction[r] = bank_read[r][writer[read_index[r]]];
    end
  end

  // The ASIC file also supplies the independent reference for FPGA simulations.
`ifdef SYNTHESIS
  localparam bit PredictionFlops = !BankPredictions;
`else
  localparam bit PredictionFlops = 1'b1;
`endif
  logic [PcW-1:1] predicted_npc[CheckpointEntries];
  logic predicted_taken[CheckpointEntries];
  if (PredictionFlops) begin : g_prediction_flops
    always_ff @(posedge clock) begin
      for (int s = 0; s < RenameWidth; s++) begin
        if (prediction_write[s]) begin
          predicted_npc[write_checkpoint[s]] <= write_pnpc[s];
          predicted_taken[write_checkpoint[s]] <= write_taken[s];
        end
      end
    end
  end

`ifndef SYNTHESIS
  for (genvar i = 0; i < CheckpointEntries; i++) begin : g_sim_view
    assign predicted_npc_o[i] = predicted_npc[i];
    assign predicted_taken_o[i] = predicted_taken[i];
  end
`endif

  for (genvar r = 0; r < PredictionReads; r++) begin : g_prediction_read
    wire [CheckpointBits-1:0] id = read_index[r];
    if (!BankPredictions) begin : g_flop_read
      assign prediction[r] = {predicted_npc[id], predicted_taken[id]};
    end
`ifdef RAPT_SVA_ACTIVE
    wire read_matches = prediction[r] === {predicted_npc[id], predicted_taken[id]};
    `RAPT_SVA(clock, reset, ROB_CHECKPOINT_PREDICTION_EQUIVALENT, read_matches)
`endif
  end

  for (genvar s = 0; s < RenameWidth; s++) begin : g_prediction_enqueue_contract
    `RAPT_SVA_IMPLY(clock, reset || flush_pipe, ROB_PREDICTION_ENQUEUE_INDEX,
                    write_en[s] && write_checkpoint_valid[s],
                    int'(write_checkpoint[s]) < CheckpointEntries)
    for (genvar t = s + 1; t < RenameWidth; t++) begin : g_unique
      `RAPT_SVA_IMPLY(
          clock, reset || flush_pipe, ROB_PREDICTION_ENQUEUE_UNIQUE,
          write_en[s] && write_en[t] && write_checkpoint_valid[s] && write_checkpoint_valid[t],
          write_checkpoint[s] != write_checkpoint[t])
    end
  end
endmodule
