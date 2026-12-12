//============================================================================
//
//  fit_top: the 7300 machine alone, for an out-of-context Vivado fit and
//  timing check on the Game Bub's XC7A100T-1 (syn/fit/fit.tcl)
//
//  Every input of MacPPC7300_system comes from a port and every output the
//  Game Bub build will use goes to one, so synthesis keeps exactly the logic
//  the real core will have. The test-bench outputs (the CPU's trace, its
//  memory port, the VRAM and DMA taps, the performance counters) are left
//  open, as the MiSTer top leaves them, and are removed.
//
//  Not here: the framework, the SDRAM controllers, the host protocol, the
//  block devices, the video and audio adapters. Their size is taken from the
//  Mac LC port (syn/fit/README.md).
//
//============================================================================

module fit_top
#(
	parameter int unsigned L2_KB = 0,
	parameter int unsigned CPU_HZ = 65_000_000,
	parameter int          IC_IDXW  = 9,
	parameter int          DC_IDXW  = 7,
	parameter int          BTB_BITS = 11,
	parameter int          ITT_BITS = 12
)
(
	input  logic         clk,             // the CPU and the machine
	input  logic         clk_b,           // memory, VRAM, disks, video scan-out
	input  logic         reset,
	input  logic         reset_b,
	output logic         cpu_in_reset,
	output logic         power_wake,
	input  logic [7:0]   ram_mb,
	input  logic [4:0]   rom_at,
	input  logic         l2_on,

	output logic         b_req, b_we, b_line,
	output logic [31:2]  b_addr,
	output logic [3:0]   b_be,
	output logic [255:0] b_wdata,
	input  logic         b_ack,
	input  logic [255:0] b_rdata,

	output logic         modem_txd,
	input  logic         modem_rxd,
	output logic [15:0]  snd_left, snd_right,

	input  logic         nv_ld_we, nv_ld_re,
	input  logic [12:0]  nv_ld_addr,
	input  logic [7:0]   nv_ld_data,
	output logic         nv_ld_rack,
	output logic [7:0]   nv_ld_q,
	output logic         nv_wr_cpu,

	input  logic [2:0]   mon_std,
	input  logic [5:0]   mon_ext,
	input  logic [10:0]  ps2_key,
	input  logic [24:0]  ps2_mouse,
	input  logic         clock_ok,
	input  logic [31:0]  clock_secs,

	input  logic [5:0]   img_mounted,
	input  logic [63:0]  img_size,
	input  logic         img_readonly,
	output logic [31:0]  sd_lba,
	output logic [5:0]   sd_rd, sd_wr, sd_blk_cnt,
	input  logic [5:0]   sd_ack,
	input  logic [13:0]  sd_buff_addr,
	input  logic [7:0]   sd_buff_dout,
	output logic [7:0]   sd_buff_din,
	input  logic         sd_buff_wr,
	output logic         disk_busy,
	output logic signed [15:0] cd_left, cd_right,
	input  logic         fd_mounted,
	output logic [31:0]  fd_lba,
	output logic         fd_rd,
	output logic [5:0]   fd_blk_cnt,
	input  logic         fd_ack,

	input  logic         ddr_busy,
	output logic [7:0]   ddr_burstcnt,
	output logic [28:0]  ddr_addr,
	input  logic [63:0]  ddr_dout,
	input  logic         ddr_dout_ready,
	output logic         ddr_rd,
	output logic [63:0]  ddr_din,
	output logic [7:0]   ddr_be,
	output logic         ddr_we,

	output logic         vid_ce,
	output logic [7:0]   vid_r, vid_g, vid_b,
	output logic         vid_hs, vid_vs, vid_hblank, vid_vblank
);

MacPPC7300_system #(
	.CPU_HZ(CPU_HZ), .CPU_HZ_FAST(CPU_HZ), .TB_HZ(12_500_000), .L2_KB(L2_KB),
	.TRACE(0), .SOUND_IN_DMA(0), .PERF(0), .SND_TRACE(0),
	.IC_IDXW(IC_IDXW), .DC_IDXW(DC_IDXW), .BTB_BITS(BTB_BITS), .ITT_BITS(ITT_BITS)
) system (
	.clk, .cpu_fast(1'b0), .reset, .cpu_in_reset, .power_wake,
	.reset_pc(32'hFFF00100), .ram_mb, .rom_at, .boot_memtest(1'b0), .l2_on,

	.clk_b, .reset_b,
	.b_req, .b_we, .b_line, .b_addr, .b_be, .b_wdata, .b_ack, .b_rdata,

	.cpu_req(), .cpu_we(), .cpu_line(), .cpu_addr(), .cpu_be(), .cpu_wdata(),
	.cpu_ack(), .cpu_rdata(), .cpu_irq(), .cpu_tb_tick(),

	.modem_txd, .modem_rxd, .modem_cts(1'b0), .modem_rts(), .modem_midi(),
	.snd_left, .snd_right,
	.adc_mode(2'd0), .adc_convst(), .adc_sck(), .adc_sdi(), .adc_sdo(1'b0),

	.nv_ld_we, .nv_ld_re, .nv_ld_addr, .nv_ld_data, .nv_ld_rack, .nv_ld_q, .nv_wr_cpu,
	.mon_std, .mon_ext,
	.ps2_key, .ps2_mouse, .joy(52'd0),
	.clock_ok, .clock_secs,

	.img_mounted, .img_size, .img_readonly,
	.sd_lba, .sd_rd, .sd_wr, .sd_blk_cnt, .sd_ack,
	.sd_buff_addr, .sd_buff_dout, .sd_buff_din, .sd_buff_wr, .disk_busy,
	.cd_left, .cd_right,
	.fd_mounted, .fd_lba, .fd_rd, .fd_blk_cnt, .fd_ack,

	.vram_ack(), .vram_we(), .vram_line(), .vram_addr(), .vram_rdata(),
	.dma_wr(), .dma_wr_line(), .dma_wr_addr(), .dma_wr_be(), .dma_wr_data(),

	.net_on(1'b0), .tr_mesh(1'b0),

	.ddr_busy, .ddr_burstcnt, .ddr_addr, .ddr_dout, .ddr_dout_ready,
	.ddr_rd, .ddr_din, .ddr_be, .ddr_we,

	.vid_ce, .vid_r, .vid_g, .vid_b, .vid_hs, .vid_vs, .vid_hblank, .vid_vblank,

	.dbg_status(), .dbg_passes(), .dbg_errors(), .dbg_first(),
	.trace_valid(), .trace_last(), .trace_pc(), .trace_insn(),
	.trace_reg2_we(), .trace_reg2_idx(), .trace_reg2_val(), .trace_fold(), .trace_fold_insn(),
	.trace_reg_we(), .trace_reg_idx(), .trace_reg_val(),
	.trace_cr(), .trace_xer(), .trace_lr(), .trace_ctr(), .trace_fpscr(), .trace_msr(),
	.trace_dreq(), .trace_dwe(), .trace_dkind(), .trace_daddr(), .trace_dbe(), .trace_dwdata(),
	.perf_cnt()
);

endmodule
