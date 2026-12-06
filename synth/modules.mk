# Friendly module name -> synthesizable SystemVerilog top and clock port.
# Core hierarchy blocks and selected scalable leaves for isolated comparison.
MODULES := core frontend backend memory bpu ifu fqu stream_queue l1i idu rnu \
           rename_checkpoint rou prf fpr dpu dispatch_select dispatch_steer \
           issue_select muldiv_fu ieu feu cmu csr lsu l1d bus axi l2 \
           recovery_pending l2_data_array l2_refill_mshrs l2_subsystem

TOP_recovery_pending := rapt_recovery_pending
TOP_l2_refill_mshrs := rapt_l2_refill_mshrs
TOP_l2_data_array := rapt_l2_data_array

TOP_core := rapt_core
TOP_frontend := rapt_frontend
TOP_backend := rapt_backend_syn_top
TOP_memory := rapt_memory
TOP_bpu  := rapt_bpu
TOP_ifu  := rapt_ifu
TOP_fqu  := rapt_fqu
TOP_stream_queue := rapt_stream_queue
TOP_l1i  := rapt_l1i
TOP_idu  := rapt_idu
TOP_rnu  := rapt_rnu
TOP_rename_checkpoint := rapt_rename_checkpoint
TOP_rou  := rapt_rou
TOP_prf  := rapt_prf
TOP_fpr  := rapt_fpr
TOP_dpu  := rapt_dpu_syn_top
TOP_dispatch_select := rapt_dispatch_select_syn_top
TOP_dispatch_steer := rapt_dispatch_steer_syn_top
TOP_issue_select := rapt_issue_select_syn_top
TOP_muldiv_fu := rapt_ieu_mul
TOP_ieu  := rapt_ieu_syn_top
TOP_feu  := rapt_feu_syn_top
TOP_cmu  := rapt_cmu
TOP_csr  := rapt_csr
TOP_lsu  := rapt_lsu_syn_top
TOP_l1d  := rapt_l1d
TOP_bus  := rapt_bus
TOP_axi  := rapt_axi_master
TOP_l2   := rapt_l2
TOP_l2_subsystem := rapt_l2_subsystem

$(foreach module,$(MODULES),$(eval CLOCK_$(module) := clock))

MODULES += fp_registers l2tlb
TOP_fp_registers := rapt_fp_registers_syn_top
TOP_l2tlb := rapt_l2tlb
CLOCK_fp_registers := clock
CLOCK_l2tlb := clock

# Cluster debug, vector, and uncore/top targets.
MODULES += cluster vpu dtm dm debug_arbiter coherence_hub clint
TOP_cluster := rapt
TOP_vpu := rapt_vpu_core
TOP_dtm := rapt_dtm
TOP_dm := rapt_dm
TOP_debug_arbiter := rapt_debug_arbiter
TOP_coherence_hub := rapt_coherence_hub
TOP_clint := rapt_clint
CLOCK_cluster := clock
CLOCK_vpu := clock
CLOCK_dtm := clock
CLOCK_dm := clock
CLOCK_debug_arbiter := clock
CLOCK_coherence_hub := clock
CLOCK_clint := clock
