`include "rapt.svh"

// Standalone FPRF with the scalar backend completion topology.
module rapt_fp_registers_syn_top #(
    parameter type UopT = rapt_pkg::uop_t,
    parameter type CompletionT = rapt_pkg::completion_t,
    parameter int Entries = rapt_pkg::CoreConfig.rob_entries,
    parameter int AllocateWidth = rapt_pkg::DispatchWidth,
    parameter int ReadPorts = AllocateWidth,
    parameter int CommitWidth = rapt_pkg::CommitWidth,
    parameter int CompletionPorts = rapt_pkg::CompletionPorts,
    parameter int IndexBits = rapt_pkg::index_bits(Entries),
    parameter int GenerationBits = rapt_pkg::CoreConfig.rob_generation_bits,
    parameter int SourceEntries = rapt_pkg::CoreConfig.operand_spill_entries,
    parameter int SourceBits = rapt_pkg::index_bits(SourceEntries),
    parameter bit StoreSources = 1'b1,
    parameter int Checkpoints = rapt_pkg::CoreConfig.branch_checkpoints,
    parameter int CheckpointBits = rapt_pkg::index_bits(Checkpoints),
    parameter bit FastRewind = 1'b1,
    parameter bit ScalarRs1Port = 0
) (
    input logic clock,
    input logic reset,
    input logic flush,
    input logic allocate_valid[AllocateWidth],
    input UopT allocate_uop[AllocateWidth],
    input logic [IndexBits-1:0] allocate_index[AllocateWidth],
    input logic [GenerationBits-1:0] allocate_generation[AllocateWidth],
    output logic allocate_ready[AllocateWidth],
    output rapt_pkg::fp_sources_t allocate_source[AllocateWidth],
    input logic [SourceBits-1:0] source_allocate_index[AllocateWidth],
    input logic [SourceBits-1:0] source_read_index[AllocateWidth],
    output rapt_pkg::fp_sources_t resident_source[AllocateWidth],
    input logic checkpoint_valid[AllocateWidth],
    input logic [CheckpointBits-1:0] checkpoint_id[AllocateWidth],
    input logic rewind,
    input logic [CheckpointBits-1:0] restore_id,
    input logic [Entries-1:0] younger,
    input rapt_pkg::fp_sources_t read_source[ReadPorts],
    input logic [2:0] read_used[ReadPorts],
    output logic [2:0][63:0] read_value[ReadPorts],
    output rapt_pkg::fp_wait_t [2:0] read_wait[ReadPorts],
    input logic [4:0] scalar_address,
    output logic [63:0] scalar_value,
    input CompletionT completion[CompletionPorts],
    input logic commit_valid[CommitWidth],
    input logic [IndexBits-1:0] commit_index[CommitWidth],
    output logic commit_writer[CommitWidth]
);
  localparam int IntegerPorts = rapt_pkg::CoreConfig.integer_issue_ports;
  rapt_fp_registers #(
      .UopT(UopT),
      .CompletionT(CompletionT),
      .Entries(Entries),
      .AllocateWidth(AllocateWidth),
      .ReadPorts(ReadPorts),
      .CommitWidth(CommitWidth),
      .CompletionPorts(CompletionPorts),
      .IndexBits(IndexBits),
      .GenerationBits(GenerationBits),
      .SourceEntries(SourceEntries),
      .SourceBits(SourceBits),
      .StoreSources(StoreSources),
      .Checkpoints(Checkpoints),
      .CheckpointBits(CheckpointBits),
      .FastRewind(FastRewind),
      .ScalarRs1Port(ScalarRs1Port),
      .WritePorts((32'(1) << (IntegerPorts + 1)) | (32'(1) << (IntegerPorts + 3)))
  ) dut (
      .dbg_sel(1'b0),
      .dbg_we(1'b0),
      .dbg_addr('0),
      .dbg_wdata('0),
      .dbg_rdata(),
      .owner_pr(),
      .*
  );
endmodule
