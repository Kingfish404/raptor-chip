// Ordered source reads for IOQ address preparation and integer store operands.
// The entry owns its physical source tags until preparation/retirement. Only
// effective addresses remain in the entry; a small cache holds store operands.
module rapt_ioq_operands #(
    parameter int Entries = 8,
    parameter int Slots = 2,
    parameter int ReadPorts = 1,
    parameter int Xlen = 64,
    parameter int PhysBits = 6,
    parameter int IndexBits = $clog2(Entries),
    parameter int StoreValues = 8,
    parameter bit PointerMasking = 1'b0,
    localparam int PmaModes = PointerMasking ? 8 : 1
) (
    input logic clock,
    input logic reset,
    input logic flush,
    input logic [Entries-1:0] cancel_mask,
    input logic [Entries-1:0] entry_valid,
    input logic [Entries-1:0] is_store,
    input logic [IndexBits-1:0] head,
    input logic retire,
    input logic retire_second,
    input logic alloc_valid[Slots],
    input logic alloc_is_store[Slots],
    input logic [IndexBits-1:0] alloc_index[Slots],
    input logic [1:0][PhysBits-1:0] alloc_sources[Slots],
    input logic alloc_addr_valid[Slots],
    input logic [Xlen-1:0] alloc_addr[Slots],
    input logic alloc_base_ready[Slots],
    input logic [11:0] alloc_immediate[Slots],
    input logic [11:0] immediate[Entries],
    input logic [Entries-1:0] base_ready,
    input logic [Entries-1:0] data_ready,
    input logic [Entries-1:0] base_wake,
    input logic [Entries-1:0] data_wake,
    input logic [Entries-1:0] needs_data,
    input logic relay_valid,
    input logic [IndexBits-1:0] relay_index,
    input logic [Xlen-1:0] relay_addr,
    output logic [PhysBits-1:0] base_source[Entries],
    output logic [PhysBits-1:0] data_source[Entries],
    output logic [PhysBits-1:0] read_address[ReadPorts],
    input logic [Xlen-1:0] read_value[ReadPorts],
    input logic read_valid[ReadPorts],
    output logic [ReadPorts-1:0] agu_valid,
    output logic [IndexBits-1:0] agu_index[ReadPorts],
    output logic [Xlen-1:0] agu_address[ReadPorts],
    output logic [Xlen-1:0] addr_storage[Entries],
    output logic [Xlen-1:0] addr[Entries],
    output logic [Entries-1:0] addr_ready,
    output logic [PmaModes-1:0][Entries-1:0] addr_cacheable,
    output logic [Entries-1:0] prepared,
    output logic [Entries-1:0] stored_prepared_o,
    output logic head_data_ready,
    output logic [Xlen-1:0] head_data
);
  localparam int CacheBits = StoreValues > 1 ? $clog2(StoreValues) : 1;
  wire [IndexBits-1:0] head_plus1 = head == IndexBits'(Entries - 1) ? '0 : head + 1'b1;
  function automatic logic retiring(input logic [IndexBits-1:0] index);
    return (retire && index == head) || (retire_second && index == head_plus1)
        || cancel_mask[index];
  endfunction

  logic [StoreValues-1:0] cache_valid;
  logic [IndexBits-1:0] cache_owner[StoreValues];
  localparam int PortBits = ReadPorts > 1 ? $clog2(ReadPorts) : 1;
  logic [PortBits-1:0] cache_port[StoreValues];
  logic [Entries-1:0] cached;
  logic [ReadPorts-1:0] request_valid, request_addr, request_alloc;
  logic [IndexBits-1:0] request_index[ReadPorts];
  logic [11:0] request_imm[ReadPorts];
  logic [CacheBits-1:0] request_cache[ReadPorts];
  logic [StoreValues-1:0] cache_write;
  logic [IndexBits-1:0] cache_write_owner[StoreValues];
  logic [PortBits-1:0] cache_write_port[StoreValues];

  localparam int AllocationBanks = 1 << $clog2(Slots);
  logic [AllocationBanks-1:0] bank_alloc_valid, bank_addr_valid;
  logic [IndexBits-1:0] bank_alloc_index[AllocationBanks];
  logic [1:0][PhysBits-1:0] bank_sources[AllocationBanks];
  logic [Xlen-1:0] bank_addr[AllocationBanks];
  for (genvar b = 0; b < AllocationBanks; b++) begin : g_allocation_bank
    always_comb begin
      bank_alloc_valid[b] = 1'b0;
      bank_alloc_index[b] = '0;
      bank_sources[b] = '0;
      bank_addr_valid[b] = 1'b0;
      bank_addr[b] = '0;
      for (int s = 0; s < Slots; s++) begin
        if (alloc_valid[s] && int'(alloc_index[s]) % AllocationBanks == b) begin
          bank_alloc_valid[b] = 1'b1;
          bank_alloc_index[b] = alloc_index[s];
          bank_sources[b] = alloc_sources[s];
          bank_addr_valid[b] = alloc_addr_valid[s];
          bank_addr[b] = alloc_addr[s];
        end
      end
    end
  end

  logic [StoreValues-1:0] head_match;
  for (genvar c = 0; c < StoreValues; c++) begin : g_head_match
    assign head_match[c] = cache_valid[c] && cache_owner[c] == head;
  end
  assign head_data_ready = data_source[head] == '0 || (|head_match);
  // Each PRF port owns a single-write data RAM. The eviction directory
  // identifies which copy belongs to the head, so only one word per port
  // crosses the directory and eviction never moves a data word.
  logic [Xlen-1:0] port_head_data[ReadPorts];
  for (genvar p = 0; p < ReadPorts; p++) begin : g_store_data
    logic [Xlen-1:0] values[Entries];
    wire [StoreValues-1:0] from_port;
    for (genvar c = 0; c < StoreValues; c++)
      assign from_port[c] = head_match[c] && cache_port[c] == PortBits'(p);
    always_ff @(posedge clock) begin
      if (request_valid[p] && !request_addr[p] && read_valid[p])
        values[request_index[p]] <= read_value[p];
    end
    assign port_head_data[p] = values[head] & {Xlen{|from_port}};
  end
  always_comb begin
    head_data = '0;
    for (int p = 0; p < ReadPorts; p++) head_data |= port_head_data[p];
  end
  for (genvar e = 0; e < Entries; e++) begin : g_cached
    logic [StoreValues-1:0] matches_entry;
    for (genvar c = 0; c < StoreValues; c++) begin : g_slot
      assign matches_entry[c] = cache_valid[c] && cache_owner[c] == IndexBits'(e);
    end
    assign cached[e] = |matches_entry;
  end

  localparam bit PowerOfTwoEntries = (Entries & (Entries - 1)) == 0;
  localparam logic [IndexBits:0] EntriesWide = (IndexBits + 1)'(Entries);
  localparam logic [IndexBits-1:0] EntriesMod = IndexBits'(Entries);

  function automatic logic [IndexBits-1:0] age_index(input logic [IndexBits-1:0] oldest, offset);
    logic [IndexBits:0] sum;
    logic [IndexBits-1:0] mod_idx;
    sum = {1'b0, oldest} + {1'b0, offset};
    mod_idx = sum >= EntriesWide ? (sum[IndexBits-1:0] - EntriesMod) : sum[IndexBits-1:0];
    return PowerOfTwoEntries ? (oldest + offset) : mod_idx;
  endfunction

  function automatic logic [IndexBits-1:0] entry_age(input logic [IndexBits-1:0] oldest, index);
    logic [IndexBits-1:0] mod_age;
    mod_age = index >= oldest ? (index - oldest) : (index + EntriesMod - oldest);
    return PowerOfTwoEntries ? (index - oldest) : mod_age;
  endfunction

  function automatic logic [Entries-1:0] age_rotate(input logic [IndexBits-1:0] oldest,
                                                    input logic [Entries-1:0] mask);
    return Entries'({mask, mask} >> oldest);
  endfunction

  logic [Entries-1:0] phys_need_addr, phys_need_data;
  for (genvar e = 0; e < Entries; e++) begin : g_phys_need
    logic base_avail, data_avail;
    assign base_avail = base_ready[e] || base_wake[e];
    assign data_avail = data_source[e] != '0 && (data_ready[e] || data_wake[e]);
    assign phys_need_addr[e] = entry_valid[e] && !prepared[e] && base_avail;
    assign phys_need_data[e] = entry_valid[e] && needs_data[e] && !cached[e] && data_avail;
  end

  wire [Entries-1:0] age_need_addr = age_rotate(head, phys_need_addr);
  wire [Entries-1:0] age_need_data = age_rotate(head, phys_need_data);
  wire [Entries-1:0] age_is_store = age_rotate(head, is_store);

  // Rank destinations before port arbitration. Empty slots outrank occupied
  // slots, then younger owners outrank older ones. Padded leaves rank last.
  typedef struct packed {
    logic present;
    logic empty;
    logic [IndexBits-1:0] age;
    logic [CacheBits-1:0] slot;
  } cache_choice_t;
  localparam int Leaves = 1 << $clog2(StoreValues);
  cache_choice_t ranked[ReadPorts];
  // Each subtree passes its best two choices up together. Port 1 can
  // reserve the runner-up without a second walk from the winning slot.
  for (genvar rank = 0; rank < ReadPorts; rank += 2) begin : g_cache_pair
    cache_choice_t best[2*Leaves], second[2*Leaves];
    for (genvar c = 0; c < Leaves; c++) begin : g_leaf
      assign second[Leaves+c] = '0;
      if (c < StoreValues) begin : g_slot
        logic [rank:0] taken;
        assign taken[rank] = 1'b0;
        for (genvar r = 0; r < rank; r++) begin : g_earlier
          assign taken[r] = ranked[r].present && ranked[r].slot == CacheBits'(c);
        end
        assign best[Leaves+c].present = !(|taken);
        assign best[Leaves+c].empty = !cache_valid[c];
        assign best[Leaves+c].age = cache_valid[c] ? entry_age(head, cache_owner[c]) : '0;
        assign best[Leaves+c].slot = CacheBits'(c);
      end else begin : g_padding
        assign best[Leaves+c] = '0;
      end
    end
    for (genvar n = 1; n < Leaves; n++) begin : g_compare
      localparam int Left  = 2 * n;
      localparam int Right = Left + 1;
      wire left_wins = best[Left] > best[Right];
      assign best[n] = left_wins ? best[Left] : best[Right];
      if (rank + 1 < ReadPorts) begin : g_runner_up
        wire cache_choice_t loser = left_wins ? best[Right] : best[Left];
        wire cache_choice_t runner = left_wins ? second[Left] : second[Right];
        assign second[n] = loser > runner ? loser : runner;
      end
    end
    assign ranked[rank] = best[1];
    if (rank + 1 < ReadPorts) begin : g_second
      assign ranked[rank+1] = second[1];
    end
  end

  // Port 0 prefers load addresses. Port 1 prefers head store data, then
  // store addresses. Either port takes remaining resident work before an
  // allocation-edge address. A single port gives head store data priority.
  always_comb begin
    logic [Entries-1:0] age_addr_avail, age_data_rem;
    logic [Slots-1:0] alloc_addr_rem;
    int unsigned data_ports;
    age_addr_avail = age_need_addr;
    age_data_rem = age_need_data;
    for (int s = 0; s < Slots; s++) alloc_addr_rem[s] = alloc_base_ready[s];
    data_ports = 0;
    request_valid = '0;
    request_addr = '0;
    request_alloc = '0;
    for (int p = 0; p < ReadPorts; p++) begin
      cache_choice_t choice;
      automatic logic port_found;
      automatic logic port_is_addr;
      automatic logic port_is_alloc, alloc_accepted;
      automatic logic prefer_store;
      automatic logic [IndexBits-1:0] win_age;
      automatic logic [IndexBits-1:0] resident_idx;
      automatic logic [IndexBits-1:0] win_idx;
      automatic logic [11:0] win_imm;
      automatic logic [PhysBits-1:0] win_alloc_src;
      logic [Entries-1:0] preferred_addr, addr_class, data_class, selected_age, age_class;
      logic [Slots-1:0] preferred_alloc, alloc_class, selected_alloc;
      prefer_store = (ReadPorts >= 2) && (p == 1);
      choice = ranked[data_ports];
      // Select an eligible class before encoding its oldest member. Both
      // preference and fallback see the same availability. The next port
      // considers only the remaining entries.
      preferred_addr = age_addr_avail & (prefer_store ? age_is_store : ~age_is_store);
      addr_class = |preferred_addr ? preferred_addr : age_addr_avail;
      for (int age = 0; age < Entries; age++) begin
        data_class[age] = age_data_rem[age] && choice.present
            && (choice.empty || IndexBits'(age) < choice.age);
      end
      port_is_addr = |addr_class && !((prefer_store || ReadPorts == 1) && data_class[0]);
      age_class = port_is_addr ? addr_class : data_class;
      selected_age = age_class & (~age_class + Entries'(1));
      win_age = '0;
      for (int age = 0; age < Entries; age++) begin
        win_age |= {IndexBits{selected_age[age]}} & IndexBits'(age);
      end
      if (port_is_addr) age_addr_avail &= ~selected_age;
      else age_data_rem &= ~selected_age;

      for (int s = 0; s < Slots; s++) begin
        preferred_alloc[s] = alloc_addr_rem[s] && (alloc_is_store[s] == prefer_store);
      end
      alloc_class = |preferred_alloc ? preferred_alloc : alloc_addr_rem;
      port_is_alloc = !(|age_class) && (|alloc_class);
      selected_alloc = alloc_class & (~alloc_class + Slots'(1));
      if (port_is_alloc) alloc_addr_rem &= ~selected_alloc;
      port_found = (|age_class) || port_is_alloc;
      port_is_addr |= port_is_alloc;
      win_idx = '0;
      win_imm = '0;
      win_alloc_src = '0;
      alloc_accepted = 1'b0;
      for (int s = 0; s < Slots; s++) begin
        if (port_is_alloc && selected_alloc[s]) begin
          alloc_accepted |= alloc_valid[s];
          win_idx |= alloc_index[s];
          win_imm |= alloc_immediate[s];
          win_alloc_src |= alloc_sources[s][0];
        end
      end
      // Read resident sources in parallel with dispatch arbitration. The
      // allocation index never addresses the resident operand table.
      resident_idx = age_index(head, win_age);
      if (!port_is_alloc) win_idx = port_found ? resident_idx : head;
      if (port_found && !port_is_addr) data_ports++;
      request_valid[p] = port_found && (!port_is_alloc || alloc_accepted);
      request_addr[p] = port_found && port_is_addr;
      request_alloc[p] = port_found && port_is_alloc;
      request_index[p] = win_idx;
      request_imm[p] = win_imm;
      request_cache[p] = port_found && !port_is_addr ? choice.slot : '0;
      if (!port_found) begin
        read_address[p] = '0;
      end else if (port_is_alloc) begin
        read_address[p] = win_alloc_src;
      end else if (port_is_addr) begin
        read_address[p] = base_source[resident_idx];
      end else begin
        read_address[p] = data_source[resident_idx];
      end
    end
  end

  // A source read may also name the relay's entry. Bank arbitration gives
  // the relay priority, so query selection never needs late address/data
  // qualification and rejected relays keep wake-edge ordinary preparation.
  // Keep PRF addresses independent of the returned data. Each granted
  // source read writes its reserved cache slot; the bank has no dispatch
  // data inputs and therefore needs no allocation-time wake value mux.
  always_comb begin
    cache_write = '0;
    for (int c = 0; c < StoreValues; c++) begin
      cache_write_owner[c] = '0;
      cache_write_port[c] = '0;
    end
    for (int p = 0; p < ReadPorts; p++) begin
      if (request_valid[p] && !request_addr[p] && read_valid[p]) begin
        cache_write[request_cache[p]] = 1'b1;
        cache_write_owner[request_cache[p]] = request_index[p];
        cache_write_port[request_cache[p]] = PortBits'(p);
      end
    end
  end

  // A grant transfers the PRF value and its owner together. Store values land
  // in the port RAM. Address reads feed next-cycle AGUs.
  typedef struct packed {
    logic [IndexBits-1:0] index;
    logic [11:0] immediate;
    logic [Xlen-1:0] base;
  } address_operand_t;
  address_operand_t operand_q[ReadPorts];
  for (genvar p = 0; p < ReadPorts; p++) begin : g_operand
    assign agu_index[p] = operand_q[p].index;
    wire granted = request_valid[p] && request_addr[p] && read_valid[p];
    wire retired = retiring(request_index[p]);
    wire relayed = relay_valid && relay_index == request_index[p];
    always_ff @(posedge clock) begin
      agu_valid[p] <= !reset && !flush && granted && !retired && !relayed;
      if (granted) begin
        operand_q[p].index <= request_index[p];
        operand_q[p].immediate <= request_alloc[p] ? request_imm[p] : immediate[request_index[p]];
        operand_q[p].base <= read_address[p] == '0 ? '0 : read_value[p];
      end
    end
    assign agu_address[p] = operand_q[p].base + Xlen'($signed(operand_q[p].immediate));
  end
  // Direct per-entry address storage: allows both Load AGU (Port 0) and
  // Store AGU (Port 1) to commit prepared addresses in the same cycle without
  // bank conflicts.
  logic [Xlen-1:0] entry_addr_q[Entries];
  typedef logic [PmaModes-1:0] pma_options_t;
  pma_options_t entry_cacheable_q[Entries];
  // Index by {PMM, sign_extend}. Identical mask modes share a bit in synthesis.
  // Decode once at each producer; the IOQ can select the current mode at use.
  function automatic pma_options_t pma_options(input logic [Xlen-1:0] raw);
    pma_options_t options;
    for (int m = 0; m < PmaModes; m++) begin
      automatic logic [Xlen-1:0] effective;
      effective = Xlen'(rapt_pkg::mask_pointer(64'(raw), 2'(m >> 1), 1'(m)));
      // Pointer masking changes only bits 48 and above. The implemented
      // PMA range decode can be shared whenever it uses only lower bits.
      if (rapt_pkg::PmaAddrW <= 48)
        options[m] = rapt_pkg::addr_upper_valid(
            effective
        ) && rapt_pkg::pma_has_attr(
            rapt_pkg::PmaAddrW'(raw), rapt_pkg::PmaCacheable, 1'b1
        );
      else options[m] = rapt_pkg::addr_cacheable(effective);
    end
    return options;
  endfunction
  // Decode PMA once per address producer. Carry the bit through the same
  // priority mux as its address so simultaneous writes keep identical ownership.
  wire pma_options_t bank_cacheable[AllocationBanks], read_cacheable[ReadPorts];
  wire pma_options_t relay_cacheable = pma_options(relay_addr);
  for (genvar b = 0; b < AllocationBanks; b++) begin : g_bank_pma
    assign bank_cacheable[b] = pma_options(bank_addr[b]);
  end
  for (genvar p = 0; p < ReadPorts; p++) begin : g_read_pma
    assign read_cacheable[p] = pma_options(agu_address[p]);
  end
  for (genvar e = 0; e < Entries; e++) begin : g_address
    logic stored_prepared;
    wire allocating = bank_alloc_valid[e % AllocationBanks]
        && bank_alloc_index[e % AllocationBanks] == IndexBits'(e);
    logic [ReadPorts-1:0] agu_match;
    logic [Xlen-1:0] agu_value;
    pma_options_t agu_cacheable;
    for (genvar p = 0; p < ReadPorts; p++) begin : g_owner
      assign agu_match[p] = entry_valid[e] && agu_valid[p] && operand_q[p].index == IndexBits'(e);
    end
    always_comb begin
      agu_value = '0;
      agu_cacheable = '0;
      for (int p = 0; p < ReadPorts; p++) begin
        agu_value |= agu_address[p] & {Xlen{agu_match[p]}};
        agu_cacheable |= read_cacheable[p] & {PmaModes{agu_match[p]}};
      end
    end
    wire bypass_valid = |agu_match;
    wire relay_write = relay_valid && relay_index == IndexBits'(e);
    wire alloc_write = allocating && bank_addr_valid[e % AllocationBanks] && !relay_write;
    wire agu_write = bypass_valid && !allocating && !relay_write;
    wire entry_write = relay_write || alloc_write || agu_write;
    wire [Xlen-1:0] entry_write_val = (relay_addr & {Xlen{relay_write}})
        | (bank_addr[e % AllocationBanks] & {Xlen{alloc_write}})
        | (agu_value & {Xlen{agu_write}});
    wire pma_options_t entry_cacheable = (relay_cacheable & {PmaModes{relay_write}})
        | (bank_cacheable[e % AllocationBanks] & {PmaModes{alloc_write}})
        | (agu_cacheable & {PmaModes{agu_write}});
    assign stored_prepared_o[e] = stored_prepared;
    assign addr_storage[e] = entry_addr_q[e];
    assign addr[e] = agu_value | (addr_storage[e] & {Xlen{!bypass_valid}});
    assign prepared[e] = bypass_valid || stored_prepared;
    for (genvar m = 0; m < PmaModes; m++) begin : g_pma_mode
      assign addr_cacheable[m][e] = agu_cacheable[m] || (!bypass_valid && entry_cacheable_q[e][m]);
    end
    assign addr_ready[e] = entry_valid[e] && base_ready[e] && prepared[e];
    always_ff @(posedge clock) begin
      if (allocating) begin
        base_source[e] <= bank_sources[e % AllocationBanks][0];
        data_source[e] <= bank_sources[e % AllocationBanks][1];
        stored_prepared <= 1'b0;
      end
      if (entry_write) begin
        entry_addr_q[e] <= entry_write_val;
        entry_cacheable_q[e] <= entry_cacheable;
        stored_prepared <= 1'b1;
      end
      if (reset || flush || retiring(IndexBits'(e))) stored_prepared <= 1'b0;
    end
  end
  for (genvar c = 0; c < StoreValues; c++) begin : g_store_value
    always_ff @(posedge clock) begin
      if (retiring(cache_owner[c])) cache_valid[c] <= 1'b0;
      if (cache_write[c] && !retiring(cache_write_owner[c])) begin
        cache_valid[c] <= 1'b1;
        cache_owner[c] <= cache_write_owner[c];
        cache_port[c] <= cache_write_port[c];
      end
      if (reset || flush) cache_valid[c] <= 1'b0;
    end
  end
endmodule
