// ============================================================================
// ppc7300_gamebub.sv: the Power Macintosh 7300 for Game Bub, the
// framework-facing top.
//
// chisel/src/PowerMac7300.scala declares the framework interfaces; the
// framework binds them to this module (port names come from that bundle: the
// build prints the template if they ever change). This file wires the Game
// Bub layer (from the Bandai Pippin port) around the machine (rtl/ppc7300/:
// the 7300 core's machine and the Pippin core's PowerPC 603, imported):
//
//   gb_clocks           one MMCM: clk_cpu 75, clk_mem 100 (the system
//                       clock), SPI 180, the panel's clock
//   gb_host             HostV0: commands, settings, the boot ROM into the
//                       SDRAM
//   gb_maccd            the disks' images through the MCU: the hard disk
//                       (read and written), the floppy (read only) and the CD
//                       (the MiSTer Main's Mac CD part: the answers, the
//                       audio player)
//   gb_sdram            both SDRAM chips on their shared bus (two ranks):
//                       chip 0 Control's VRAM and the ROM, chip 1 the RAM;
//                       two ports, one chip's row opened and closed while the
//                       other moves data
//   gb_vram_port        Control's DDR3 port (the VRAM) onto the controller's
//                       port: posted writes, the scan-out read in runs
//   gb_fb               the picture's two 640 x 480 frames, in the SRAM and
//                       block RAM, shown through the framework's external
//                       picture
//   MacPPC7300_system   the 7300 (TNT: Hammerhead, Bandit, Grand Central,
//                       Control, Cuda) around a 603 at 75 MHz
//
// The monitor is the 13-inch RGB (640 x 480), the picture's size. The pad
// is the mouse (the 7300's ADB "stick moves pointer"); a USB keyboard and
// mouse on the dock are the ADB keyboard and mouse (gb_hid; they need the
// Minimig port's firmware forks, which send them).
//
// SPDX-License-Identifier: GPL-3.0-or-later
// ============================================================================
`default_nettype none

module ppc7300_gamebub #(
	parameter int DISPLAY_DIVIDER = 31,
	parameter int BUILD_UNIX_TIME = 0
)(
	input  wire         clock,
	input  wire         reset,
	input  wire         clocks_clockIn50M,
	output logic        clocks_clockOutSystem,
	output logic        clocks_clockOutDisplay,
	output logic        clocks_clockOutSpi,
	output logic        clocks_locked,
	output logic        video_data_r,
	output logic        video_data_g,
	output logic        video_data_b,
	output logic        video_dataEnable,
	output logic        video_vblank,
	output logic        video_hblank,
	input  wire         video_external_clock,
	input  wire         video_external_active,
	input  wire         video_external_hdmi,
	input  wire  [10:0] video_external_x,
	input  wire   [9:0] video_external_y,
	input  wire         video_external_sync,
	input  wire         video_external_frame,
	output logic [23:0] video_external_color,
	output logic        video_external_enable,
	input  wire         video_frames_write,
	input  wire         video_frames_drop,
	output logic signed [15:0] audio_left,
	output logic signed [15:0] audio_right,
	input  wire         host_mem_enable,
	input  wire         host_mem_write,
	output logic        host_mem_done,
	input  wire  [31:0] host_mem_address,
	output logic [31:0] host_mem_dataRead,
	input  wire  [31:0] host_mem_dataWrite,
	input  wire         host_commandHost_request,
	output logic        host_commandHost_busy,
	output logic        host_commandHost_done,
	output logic        host_commandHost_error,
	output logic        host_commandCore_request,
	input  wire         host_commandCore_busy,
	input  wire         host_commandCore_done,
	input  wire         host_commandCore_error,
	input  wire         input_buttons_a,
	input  wire         input_buttons_b,
	input  wire         input_buttons_x,
	input  wire         input_buttons_y,
	input  wire         input_buttons_up,
	input  wire         input_buttons_down,
	input  wire         input_buttons_left,
	input  wire         input_buttons_right,
	input  wire         input_buttons_l,
	input  wire         input_buttons_r,
	input  wire         input_buttons_start,
	input  wire         input_buttons_select,
	output logic        sdram_clock,
	output logic  [1:0] sdram_cke,
	output logic  [1:0] sdram_cs,
	output logic        sdram_ras,
	output logic        sdram_cas,
	output logic        sdram_we,
	output logic  [1:0] sdram_dqm,
	output logic  [1:0] sdram_bank,
	output logic [12:0] sdram_address,
	input  wire  [15:0] sdram_dataIn,
	output logic [15:0] sdram_dataOut,
	output logic        sdram_dataDir,
	output logic        sram_ceN,
	output logic        sram_weN,
	output logic        sram_oeN,
	output logic  [1:0] sram_writeMaskN,
	output logic [17:0] sram_address,
	input  wire  [15:0] sram_dataIn,
	output logic [15:0] sram_dataOut,
	output logic        sram_dataDir
);

	localparam int unsigned CPU_HZ = 75_000_000;

	// ---------------------------------------------------------------------
	// Clocks
	// ---------------------------------------------------------------------
	wire clk_cpu, clk_mem, pll_locked;
	gb_clocks #(.DISPLAY_DIVIDER(DISPLAY_DIVIDER)) clocks (
		.clk_in_50mhz (clocks_clockIn50M),
		.clk_cpu      (clk_cpu),
		.clk_mem      (clk_mem),
		.clk_spi      (clocks_clockOutSpi),
		.clk_display  (clocks_clockOutDisplay),
		.locked       (pll_locked)
	);
	assign clocks_clockOutSystem = clk_mem;
	assign clocks_locked         = pll_locked;
	// `clock` is clk_mem handed back by the framework; logic here uses clk_mem
	// (the same net) and the framework's synchronous `reset`.

	// ---------------------------------------------------------------------
	// Host protocol
	// ---------------------------------------------------------------------
	// The SDRAM (gb_sdram's byte offsets: chip 0 at 0, chip 1 at 0x400_0000, 32 MB each):
	//   chip 0   0x000_0000  Control's VRAM, 4 MB (gb_vram_port VBASE)
	//            0x1C0_0000  the ROM, 4 MB
	//   chip 1   0x400_0000  the RAM, up to 32 MB: its own chip, never behind the picture
	// The machine packs its RAM from offset 0 and puts the ROM at ROM_AT x 4 MB (32 MB);
	// sd_map moves each to its chip (bits only: no adder in front of the controller).
	localparam [4:0] ROM_AT = 5'd8;      // the ROM right above 32 MB of RAM
	function automatic [26:0] sd_map(input [26:0] x);
		sd_map = x[25] ? {2'b00, 3'b111, x[21:0]}     // the ROM: chip 0's top 4 MB
		               : {1'b1, 1'b0, x[24:0]};       // the RAM: chip 1
	endfunction
	wire        core_reset, rom_loaded, act_reset, act_eject, act_insert;
	wire        mount_req, host_le;
	wire        cc_load;
	wire [191:0] cc_params;
	wire  [95:0] cc_results;
	wire        buf_en, buf_we;
	wire [14:0] buf_addr;
	wire [31:0] buf_wdata, buf_rdata, dbg_cd;
	wire  [7:0] host_ram_mb;
	wire  [2:0] host_mon_id;
	wire        up_wr, up_busy;
	wire [26:0] up_addr;
	wire  [7:0] up_data;
	wire [31:0] dbg_host;
	wire        nvh_en, nvh_we, nv_hold;
	wire [10:0] nvh_addr;
	wire [31:0] nvh_wdata, nvh_rdata;
	wire        nv_ld_we, nv_ld_re, nv_ld_rack, nv_wr_cpu;
	wire [12:0] nv_ld_addr;
	wire  [7:0] nv_ld_data, nv_ld_q;
	wire        hid_move, hid_btn_wr, hid_key_wr;
	wire  [2:0] mouse_speed;
	wire        mouse_accel;
	wire [31:0] hid_motion;
	wire  [2:0] hid_btn;
	wire  [8:0] hid_key;

	gb_host host (
		.clk          (clk_mem),
		.reset        (reset),
		.mem_enable   (host_mem_enable),
		.mem_write    (host_mem_write),
		.mem_address  (host_mem_address),
		.mem_dataWrite(host_mem_dataWrite),
		.mem_dataRead (host_mem_dataRead),
		.mem_done     (host_mem_done),
		.cmd_request  (host_commandHost_request),
		.cmd_busy     (host_commandHost_busy),
		.cmd_done     (host_commandHost_done),
		.cmd_error    (host_commandHost_error),
		.rom_at       (ROM_AT),
		.up_wr        (up_wr),
		.up_addr      (up_addr),
		.up_data      (up_data),
		.up_busy      (up_busy),
		.cc_load      (cc_load),
		.cc_params    (cc_params),
		.cc_results   (cc_results),
		.buf_en       (buf_en),
		.buf_we       (buf_we),
		.buf_addr     (buf_addr),
		.buf_wdata    (buf_wdata),
		.buf_rdata    (buf_rdata),
		.nv_en        (nvh_en),
		.nv_we        (nvh_we),
		.nv_addr      (nvh_addr),
		.nv_wdata     (nvh_wdata),
		.nv_rdata     (NV_TRACE ? trc_h_rdata : nvh_rdata),
		.mount_req    (mount_req),
		.host_le      (host_le),
		.core_reset   (core_reset),
		.rom_loaded   (rom_loaded),
		.act_reset    (act_reset),
		.act_eject    (act_eject),
		.act_insert   (act_insert),
		.ram_mb       (host_ram_mb),
		.mon_id       (host_mon_id),
		.mouse_speed  (mouse_speed),
		.mouse_accel  (mouse_accel),
		.hid_move     (hid_move),
		.hid_motion   (hid_motion),
		.hid_btn_wr   (hid_btn_wr),
		.hid_btn      (hid_btn),
		.hid_key_wr   (hid_key_wr),
		.hid_key      (hid_key),
		.dbg_cd       (dbg_cd),
		.dbg_state    (dbg_host)
	);

	// ---------------------------------------------------------------------
	// The disks: the drives' block requests (MacPPC7300_scsidisk, memory
	// clock) answered from the images through the MCU
	// ---------------------------------------------------------------------
	wire [31:0] sd_lba;
	wire  [5:0] sd_rd, sd_wr, sd_ack, sd_blk_cnt, img_mounted;
	wire [13:0] sd_buff_addr;
	wire  [7:0] sd_buff_dout, sd_buff_din;
	wire        sd_buff_wr, img_readonly;
	wire [63:0] img_size;
	wire        fd_rd, fd_ack, fd_mounted;
	wire [31:0] fd_lba;
	wire  [5:0] fd_blk_cnt;

	gb_maccd cd (
		.clk          (clk_mem),
		.reset        (reset),
		.host_le      (host_le),
		.mount_req    (mount_req),
		.sd_lba       (sd_lba),
		.sd_rd        (sd_rd),
		.sd_wr        (sd_wr),
		.sd_ack       (sd_ack),
		.sd_buff_addr (sd_buff_addr),
		.sd_buff_dout (sd_buff_dout),
		.sd_buff_din  (sd_buff_din),
		.sd_buff_wr   (sd_buff_wr),
		.img_mounted  (img_mounted),
		.img_size     (img_size),
		.img_readonly (img_readonly),
		.fd_rd        (fd_rd),
		.fd_lba       (fd_lba),
		.fd_blk_cnt   (fd_blk_cnt),
		.fd_ack       (fd_ack),
		.fd_mounted   (fd_mounted),
		.cc_request   (host_commandCore_request),
		.cc_done      (host_commandCore_done),
		.cc_error     (host_commandCore_error),
		.cc_load      (cc_load),
		.cc_params    (cc_params),
		.cc_results   (cc_results),
		.buf_en       (buf_en),
		.buf_we       (buf_we),
		.buf_addr     (buf_addr),
		.buf_wdata    (buf_wdata),
		.buf_rdata    (buf_rdata),
		.dbg          (dbg_cd)
	);

	// ---------------------------------------------------------------------
	// Reset and the options a running Mac cannot follow (memory clock); as
	// MacPPC7300.sv on MiSTer
	// ---------------------------------------------------------------------
	reg  [1:0] locked_m = 2'b00;
	always @(posedge clk_mem) locked_m <= {locked_m[0], pll_locked};
	wire sdram_init = ~locked_m[1];
	wire sdram_ready;

	wire       power_wake;
	reg  [1:0] wake_m = 2'b00;
	always @(posedge clk_mem) wake_m <= {wake_m[0], power_wake};

	reg cpu_reset_m = 1'b1;
	always @(posedge clk_mem)
		cpu_reset_m <= reset | ~sdram_ready | core_reset | act_reset | wake_m[1] | nv_hold;

	reg  [7:0] ram_mb = 8'd16;
	always @(posedge clk_mem) if (cpu_reset_m) ram_mb <= host_ram_mb;

	// the same, in the CPU's clock
	reg  [2:0] cpu_reset_s = 3'b111;
	reg  [7:0] ram_mb_c [2];
	always @(posedge clk_cpu) begin
		cpu_reset_s <= {cpu_reset_s[1:0], cpu_reset_m};
		ram_mb_c[0] <= ram_mb;
		ram_mb_c[1] <= ram_mb_c[0];
	end
	wire cpu_reset = cpu_reset_s[2];

	// a VGA monitor's AppleSense codes (dingusppc's displayid.cpp, "VGA-SVGA"): Mac OS
	// then picks 640 x 480 at 60 Hz, 25.2 MHz dots (bench: --monitor 1, 31.5 kHz, 60.0 Hz).
	// The 13-inch RGB's (6, 2B: 66.7 Hz, 30.24 MHz dots) came faster than gb_fb's SRAM
	// writer is made for (a word every 8 clocks at most: VGA's), and its picture
	// flickered; VGA's 60 Hz is also the panel's. (Monitors can offer VGA's larger
	// modes, 800 x 600 and up, which this picture does not show.)
	localparam [2:0] MON_STD = 3'd7;
	localparam [5:0] MON_EXT = 6'h17;

	// the clock: seconds since 1904 from the build's time (the host gives
	// the core no wall-clock time), counted in the memory clock and taken
	// in the CPU's once seen the same twice
	reg [26:0] sec_div = 27'd0;
	reg [31:0] mac_secs_m = 32'(BUILD_UNIX_TIME) + 32'd2082844800;
	always @(posedge clk_mem) begin
		sec_div <= (sec_div == 27'd99_999_999) ? 27'd0 : sec_div + 27'd1;
		if (sec_div == 27'd99_999_999) mac_secs_m <= mac_secs_m + 32'd1;
	end
	reg [31:0] mac_secs_s [2];
	reg [31:0] clock_secs = 32'd0;
	always @(posedge clk_cpu) begin
		mac_secs_s[0] <= mac_secs_m;
		mac_secs_s[1] <= mac_secs_s[0];
		if (mac_secs_s[1] == mac_secs_s[0]) clock_secs <= mac_secs_s[1];
	end
	wire clock_ok = clock_secs != 32'd0;

	// ---------------------------------------------------------------------
	// The NVRAM on the SD card (files.json file 1): loaded at each start
	// before the CPU goes, read back by the host at the core's exit
	//
	// NV_TRACE (a debug build): the file gets the CPU's last 1,024 retired
	// instructions instead, frozen 24 after the first DSI (the first one
	// retired in FFF003xx), and the NVRAM is not loaded (zeros). Each record
	// is two words: {pc[31:2], a data access since the last, a register
	// written}, then the register's value if any (a load's: the data read),
	// else the access's physical address (a store's), else 0. The ring's oldest record follows the 24
	// after the DSI.
	// ---------------------------------------------------------------------
	localparam bit NV_TRACE = 1'b0;
	wire [31:0] trc_h_rdata;
	gb_nvram nvram (
		.clk        (clk_mem),
		.core_reset (core_reset),
		.host_le    (host_le),
		.h_en       (nvh_en),
		.h_we       (nvh_we),
		.h_addr     (nvh_addr),
		.h_wdata    (nvh_wdata),
		.h_rdata    (nvh_rdata),
		.hold       (nv_hold),
		.clk_cpu    (clk_cpu),
		.nv_ld_we, .nv_ld_re, .nv_ld_addr, .nv_ld_data, .nv_ld_rack, .nv_ld_q, .nv_wr_cpu
	);

	// ---------------------------------------------------------------------
	// Input: the pad is the mouse (gb_pad's buttons; the 7300's ADB moves
	// the pointer with the D-pad or the stick: no controller, "stick moves
	// pointer")
	// ---------------------------------------------------------------------
	wire [15:0] joystick_0, ball_stick;
	gb_pad #(.DPAD_POINTER(1'b1)) pad (
		.clk      (clk_mem),
		.speed    (mouse_speed),
		.accel    (mouse_accel),
		.b_a      (input_buttons_a),     .b_b     (input_buttons_b),
		.b_x      (input_buttons_x),     .b_y     (input_buttons_y),
		.b_up     (input_buttons_up),    .b_down  (input_buttons_down),
		.b_left   (input_buttons_left),  .b_right (input_buttons_right),
		.b_l      (input_buttons_l),     .b_r     (input_buttons_r),
		.b_start  (input_buttons_start), .b_select(input_buttons_select),
		.joystick (joystick_0),
		.stick    (ball_stick),
		.ball_mode()
	);
	// {stick moves pointer, controller 0 (none), right stick, left stick, buttons}
	wire [51:0] joy  = {1'b1, 3'd0, 16'd0, ball_stick, joystick_0};

	// a keyboard and a mouse on the dock (the firmware forks' reports) as the
	// PS/2 keyboard and mouse MacPPC7300_adb takes from MiSTer's hps_io
	wire [10:0] ps2_key;
	wire [24:0] ps2_mouse;
	gb_hid hid (
		.clk      (clk_mem),
		.reset    (reset),
		.m_move   (hid_move),
		.m_speed  (mouse_speed),
		.m_accel  (mouse_accel),
		.m_dx     (hid_motion[15:0]),
		.m_dy     (hid_motion[31:16]),
		.m_btn_wr (hid_btn_wr),
		.m_btn    (hid_btn),
		.k_wr     (hid_key_wr),
		.k_event  (hid_key),
		.ps2_key  (ps2_key),
		.ps2_mouse(ps2_mouse)
	);

	// ---------------------------------------------------------------------
	// The 7300
	// ---------------------------------------------------------------------
	wire         b_req, b_we, b_line, b_ack;
	wire [31:2]  b_addr;
	wire  [3:0]  b_be;
	wire [255:0] b_wdata, b_rdata;

	wire         ddr_busy, ddr_dout_ready, ddr_rd, ddr_we;
	wire  [7:0]  ddr_burstcnt, ddr_be;
	wire [28:0]  ddr_addr;
	wire [63:0]  ddr_dout, ddr_din;

	wire  [15:0] snd_left, snd_right;
	wire signed [15:0] cd_left, cd_right;

	wire         mac_ce, mac_hs, mac_vs, mac_hblank, mac_vblank;
	wire  [7:0]  mac_r, mac_g, mac_b;
	wire         cpu_held, modem_txd;

	MacPPC7300_system #(
		.CPU_HZ(CPU_HZ), .CPU_HZ_FAST(CPU_HZ), .TB_HZ(12_500_000), .L2_KB(0),
		.TRACE(0), .SOUND_IN_DMA(0), .PERF(0), .SND_TRACE(0),
		.IC_IDXW(7), .DC_IDXW(7), .BTB_BITS(9), .ITT_BITS(9)
	) system (
		.clk(clk_cpu), .cpu_fast(1'b0), .reset(cpu_reset), .cpu_in_reset(cpu_held), .power_wake,
		.reset_pc(32'hFFF00100), .ram_mb(ram_mb_c[1]), .rom_at(ROM_AT), .boot_memtest(MEMTEST), .l2_on(1'b0),

		.clk_b(clk_mem), .reset_b(cpu_reset_m),
		.b_req, .b_we, .b_line, .b_addr, .b_be, .b_wdata, .b_ack, .b_rdata,

		.cpu_req(), .cpu_we(), .cpu_line(), .cpu_addr(), .cpu_be(), .cpu_wdata(),
		.cpu_ack(), .cpu_rdata(), .cpu_irq(), .cpu_tb_tick(),

		.modem_txd, .modem_rxd(1'b1), .modem_cts(1'b0), .modem_rts(), .modem_midi(),
		.snd_left, .snd_right,
		.adc_mode(2'd0), .adc_convst(), .adc_sck(), .adc_sdi(), .adc_sdo(1'b0),

		.nv_ld_we(nv_ld_we & ~NV_TRACE), .nv_ld_re, .nv_ld_addr, .nv_ld_data,
		.nv_ld_rack, .nv_ld_q, .nv_wr_cpu,
		.mon_std(MON_STD), .mon_ext(MON_EXT),
		.ps2_key, .ps2_mouse, .joy,
		.clock_ok, .clock_secs,

		.img_mounted, .img_size, .img_readonly,
		.sd_lba, .sd_rd, .sd_wr, .sd_blk_cnt, .sd_ack,
		.sd_buff_addr, .sd_buff_dout, .sd_buff_din, .sd_buff_wr, .disk_busy(),
		.cd_left, .cd_right,
		.fd_mounted, .fd_lba, .fd_rd, .fd_blk_cnt, .fd_ack,

		.vram_ack(), .vram_we(), .vram_line(), .vram_addr(), .vram_rdata(),
		.dma_wr(), .dma_wr_line(), .dma_wr_addr(), .dma_wr_be(), .dma_wr_data(),

		.net_on(1'b0), .tr_mesh(1'b0),

		.ddr_busy, .ddr_burstcnt, .ddr_addr, .ddr_dout, .ddr_dout_ready,
		.ddr_rd, .ddr_din, .ddr_be, .ddr_we,

		.vid_ce(mac_ce), .vid_r(mac_r), .vid_g(mac_g), .vid_b(mac_b),
		.vid_hs(mac_hs), .vid_vs(mac_vs), .vid_hblank(mac_hblank), .vid_vblank(mac_vblank),

		.dbg_status(mt_status), .dbg_passes(mt_passes), .dbg_errors(mt_errors), .dbg_first(mt_first),
		.trace_valid(dbg_tv), .trace_last(dbg_last), .trace_pc(dbg_pc), .trace_insn(),
		.trace_reg2_we(), .trace_reg2_idx(), .trace_reg2_val(), .trace_fold(), .trace_fold_insn(),
		.trace_reg_we(dbg_rwe), .trace_reg_idx(dbg_ridx), .trace_reg_val(dbg_rval),
		.trace_cr(), .trace_xer(), .trace_lr(), .trace_ctr(), .trace_fpscr(), .trace_msr(dbg_msr),
		.trace_dreq(dbg_dreq), .trace_dwe(dbg_dwe), .trace_dkind(), .trace_daddr(dbg_daddr), .trace_dbe(), .trace_dwdata(dbg_dwdata),
		.perf_cnt()
	);

	// ---------------------------------------------------------------------
	// Memory: the VRAM's port and the CPU's on one SDRAM controller
	// ---------------------------------------------------------------------
	wire         v_req, v_we, v_line, v_ack;
	wire [26:2]  v_addr;
	wire  [3:0]  v_be;
	wire [31:0]  v_lbe;
	wire  [3:0]  v_nl;
	wire         v_pri, v_lvalid, v_wtake;
	wire [255:0] v_wdata;

	gb_vram_port #(.VBASE(27'h000_0000)) vram (
		.clk            (clk_mem),
		.reset          (cpu_reset_m),
		.ddr_busy, .ddr_burstcnt, .ddr_addr, .ddr_dout, .ddr_dout_ready,
		.ddr_rd, .ddr_din, .ddr_be, .ddr_we,
		.m_req          (v_req),
		.m_we           (v_we),
		.m_line         (v_line),
		.m_addr         (v_addr),
		.m_be           (v_be),
		.m_nl           (v_nl),
		.m_pri          (v_pri),
		.m_lbe          (v_lbe),
		.m_wdata        (v_wdata),
		.m_ack          (v_ack),
		.m_rdata        (b_rdata),
		.m_lvalid       (v_lvalid),
		.m_wtake        (v_wtake)
	);

	wire  [1:0] sd_ncs;
	wire        sd_cke;
	wire [26:0] sd_b_full = sd_map({b_addr[26:2], 2'b00});
	wire [26:2] sd_b_addr = sd_b_full[26:2];
	wire        sd_dqml, sd_dqmh;
	wire [15:0] sd_dq_out;
	wire        sd_dq_oe;

	gb_sdram #(.CLK_MHZ(100)) sdram (
		.clk     (clk_mem),
		.init    (sdram_init),
		.ready   (sdram_ready),
		.a_req   (v_req), .a_we (v_we), .a_line (v_line), .a_addr (v_addr), .a_be (v_be), .a_nl (v_nl),
		.a_pri   (v_pri), .a_lbe (v_lbe), .a_wdata (v_wdata), .a_ack (v_ack), .a_lvalid (v_lvalid), .a_wtake (v_wtake),
		.b_req   (b_req), .b_we (b_we), .b_line (b_line), .b_addr (sd_b_addr), .b_be (b_be),
		.b_lbe   (32'hFFFF_FFFF), .b_wdata (b_wdata), .b_ack (b_ack),   // the CPU's lines are whole
		.rdata   (b_rdata),
		.up_wr   (up_wr), .up_addr (sd_map(up_addr)), .up_data (up_data), .up_busy (up_busy),
		.SDRAM_A (sdram_address), .SDRAM_BA (sdram_bank), .SDRAM_nCS (sd_ncs),
		.SDRAM_nRAS (sdram_ras), .SDRAM_nCAS (sdram_cas), .SDRAM_nWE (sdram_we),
		.SDRAM_DQML (sd_dqml), .SDRAM_DQMH (sd_dqmh), .SDRAM_CKE (sd_cke),
		.dq_out  (sd_dq_out), .dq_oe (sd_dq_oe), .dq_in (sdram_dataIn)
	);
	// the two chips are two ranks of one bus, each with its own select (the
	// framework's sdram_cs is the active-low pins), a register each
	assign sdram_cs      = sd_ncs;
	assign sdram_cke     = {sd_cke, sd_cke};
	assign sdram_dqm     = {sd_dqmh, sd_dqml};
	assign sdram_dataOut = sd_dq_out;
	assign sdram_dataDir = sd_dq_oe;

	// the SDRAM's clock: the memory clock inverted, from an output DDR
	// register (Sorgelig's sdram.sv; the MiSTer top's altddio_out)
	ODDR #(
		.DDR_CLK_EDGE("SAME_EDGE"),
		.INIT(1'b0),
		.SRTYPE("SYNC")
	) sdram_clk_oddr (
		.Q (sdram_clock),
		.C (clk_mem),
		.CE(1'b1),
		.D1(1'b0),
		.D2(1'b1),
		.R (1'b0),
		.S (1'b0)
	);

	// ---------------------------------------------------------------------
	// The picture: the stream's timing to the framework, the pixels into the
	// core's own frames
	// ---------------------------------------------------------------------
	wire px_de = mac_ce && !mac_hblank && !mac_vblank;

	// ---- the debug strip (DEBUG_STRIP): six rows of 32 blocks over the picture's top,
	// green a 1, red a 0, highest bit on the left (rows 2-5 latched at the first DSI,
	// all 0 until then):
	//   lines 0-15   the CPU's last retired instruction's address
	//   lines 16-31  the instruction retired before the first DSI (FFF003xx)
	//   lines 32-47  the last data address the CPU asked for before it
	//   lines 48-63  the DSI vector's SPRG3 (the kernel's table)
	//   lines 64-79  the handler address the vector loaded from that table
	//   lines 80-95  31 the CPU held in reset, 30 the SDRAM ready, 29 the NVRAM loading,
	//                28 the core held (host), 27 the ROM loaded, 26 the machine's reset,
	//                25 a block blinking every 64 of the Mac's frames (the picture's
	//                frames reach the panel); the rest 0
	localparam bit DEBUG_STRIP = 1'b0;
	// MEMTEST: the machine boots its memory test (MacPPC7300_bootrom) in place of the
	// ROM, and the strip shows its debug registers instead:
	//   lines 0-15   status (1: writing, 2: reading; EE000vvv: exception vvv taken)
	//   lines 16-31  passes done   32-47 errors   48-63 the first error's address
	//   lines 64-79  the value read there   80-95 the value expected
	//   lines 96-111 the upload's checksum: its bytes as big-endian words (byte k of a
	//                word at bits 31-8k), summed   112-127 the bytes uploaded
	//   lines 128-143 flags
	localparam bit MEMTEST = 1'b0;
	wire [31:0] mt_status, mt_passes, mt_errors, mt_first, dbg_dwdata;
	wire        dbg_dwe;
	// the test's stores of the bad word (F9000010) and the expected one (F9000014)
	reg  [31:0] mt_got = 32'd0, mt_exp = 32'd0;
	always @(posedge clk_cpu)
		if (dbg_dreq && dbg_dwe) begin
			if ({dbg_daddr, 2'b00} == 32'hF900_0010) mt_got <= dbg_dwdata;
			if ({dbg_daddr, 2'b00} == 32'hF900_0014) mt_exp <= dbg_dwdata;
		end
	reg  [31:0] up_sum = 32'd0, up_cnt = 32'd0;
	always @(posedge clk_mem)
		if (up_wr) begin
			up_sum <= up_sum + ({24'd0, up_data} << (5'd24 - {up_addr[1:0], 3'b000}));
			up_cnt <= up_cnt + 32'd1;
		end
	reg  [31:0] mt_m [6][2];
	always @(posedge clk_mem) begin
		mt_m[0][0] <= mt_status; mt_m[1][0] <= mt_passes; mt_m[2][0] <= mt_errors;
		mt_m[3][0] <= mt_first;  mt_m[4][0] <= mt_got;    mt_m[5][0] <= mt_exp;
		for (int i = 0; i < 6; i++) mt_m[i][1] <= mt_m[i][0];
	end
	wire [31:0] dbg_pc, dbg_msr;
	wire        dbg_tv;
	// in the CPU's clock, at the first DSI (the first instruction retired in FFF003xx):
	//   dsi_prev  the last instruction retired before it
	//   dsi_dadr  the last data address the CPU asked for before it
	//   dsi_sprg  what the vector's mfsprg3 r1 (FFF00314) read: the kernel's table
	//   dsi_hnd   what its lwz r1 (FFF00318) loaded from the table: the handler blrl goes to
	wire        dbg_last, dbg_rwe, dbg_dreq;
	wire [6:0]  dbg_ridx;
	wire [63:0] dbg_rval;
	wire [31:2] dbg_daddr;
	reg  [31:0] dsi_prev = 32'd0, dsi_dadr = 32'd0, dsi_sprg = 32'd0, dsi_hnd = 32'd0;
	reg  [31:0] r_prev = 32'd0, r_dadr = 32'd0, r_val = 32'd0;
	reg         dsi_seen = 1'b0, dsi_done = 1'b0;
	wire [31:0] cur_val = (dbg_tv && dbg_rwe && dbg_ridx < 7'd32) ? dbg_rval[31:0] : r_val;
	always @(posedge clk_cpu) begin
		if (dbg_tv && dbg_rwe && dbg_ridx < 7'd32) r_val <= dbg_rval[31:0];
		if (dbg_dreq && !dsi_seen) r_dadr <= {dbg_daddr, 2'b00};
		if (dbg_tv && dbg_last) begin
			if (!dsi_seen && dbg_pc[31:8] == 24'hFFF003) begin
				dsi_seen <= 1'b1;
				dsi_prev <= r_prev;
				dsi_dadr <= r_dadr;
			end
			if (dsi_seen && !dsi_done) begin
				if (dbg_pc == 32'hFFF00314) dsi_sprg <= cur_val;
				if (dbg_pc == 32'hFFF00318) dsi_hnd  <= cur_val;
				if (dbg_pc == 32'hFFF00320) dsi_done <= 1'b1;
			end
			r_prev <= dbg_pc;
		end
	end
	// NV_TRACE's recorder (see the NVRAM above)
	(* ram_style = "block" *) reg [31:0] trc_a [0:1023];   // {pc[31:2], data, register}
	(* ram_style = "block" *) reg [31:0] trc_b [0:1023];   // the address or the value
	reg  [9:0]  trc_wp = 10'd0;
	reg  [4:0]  trc_after = 5'd0;
	reg         trc_dsi = 1'b0, trc_stop = 1'b0;
	reg         trc_d = 1'b0, trc_r = 1'b0;
	reg  [31:0] trc_dadr = 32'd0, trc_rval = 32'd0;
	wire        trc_rnow = dbg_tv && dbg_rwe && dbg_ridx < 7'd32;
	always @(posedge clk_cpu) begin
		if (!trc_stop) begin
			if (dbg_dreq) begin trc_d <= 1'b1; trc_dadr <= {dbg_daddr, 2'b00}; end
			if (trc_rnow) begin trc_r <= 1'b1; trc_rval <= dbg_rval[31:0]; end
			if (dbg_tv && dbg_last) begin
				trc_a[trc_wp] <= {dbg_pc[31:2], trc_d | dbg_dreq, trc_r | trc_rnow};
				trc_b[trc_wp] <= trc_rnow ? dbg_rval[31:0] : trc_r ? trc_rval :
				                 dbg_dreq ? {dbg_daddr, 2'b00} : trc_d ? trc_dadr : 32'd0;
				trc_wp <= trc_wp + 10'd1;
				trc_d  <= 1'b0;
				trc_r  <= 1'b0;
				if (!trc_dsi && dbg_pc[31:8] == 24'hFFF003) trc_dsi <= 1'b1;
				if (trc_dsi) begin
					trc_after <= trc_after + 5'd1;
					if (trc_after == 5'd23) trc_stop <= 1'b1;
				end
			end
		end
	end
	// the host's side: word k of the file is record k/2's word k%2, a clock after the address
	reg  [31:0] trc_qa, trc_qb;
	reg         trc_sel;
	always @(posedge clk_mem) begin
		trc_qa  <= trc_a[nvh_addr[10:1]];
		trc_qb  <= trc_b[nvh_addr[10:1]];
		trc_sel <= nvh_addr[0];
	end
	assign trc_h_rdata = trc_sel ? trc_qb : trc_qa;

	reg  [31:0] dsi_prev_m [2], dsi_dadr_m [2], dsi_sprg_m [2], dsi_hnd_m [2];
	always @(posedge clk_mem) begin
		dsi_prev_m[0] <= dsi_prev; dsi_prev_m[1] <= dsi_prev_m[0];
		dsi_dadr_m[0] <= dsi_dadr; dsi_dadr_m[1] <= dsi_dadr_m[0];
		dsi_sprg_m[0] <= dsi_sprg; dsi_sprg_m[1] <= dsi_sprg_m[0];
		dsi_hnd_m[0]  <= dsi_hnd;  dsi_hnd_m[1]  <= dsi_hnd_m[0];
	end
	reg  [31:0] pc_m [2];
	reg  [9:0]  sx = 10'd0, sy = 10'd0;
	reg         s_hb = 1'b0, s_vb = 1'b0;
	reg  [7:0]  mac_frames = 8'd0;
	reg  [4:0]  cx = 5'd0;           // the pixel within its block (0-19)
	reg  [5:0]  dbg_blk = 6'd0;         // the block (32 and on: past the strip)
	always @(posedge clk_mem) begin
		pc_m[0] <= dbg_pc;
		pc_m[1] <= pc_m[0];
		s_hb <= mac_hblank;
		s_vb <= mac_vblank;
		if (mac_vblank && !s_vb) mac_frames <= mac_frames + 8'd1;
		if (mac_vblank) begin sx <= 10'd0; sy <= 10'd0; cx <= 5'd0; dbg_blk <= 6'd0; end
		else if (mac_hblank) begin
			if (!s_hb) begin sx <= 10'd0; sy <= sy + 10'd1; end
			cx   <= 5'd0;
			dbg_blk <= 6'd0;
		end
		else if (px_de) begin
			sx <= sx + 10'd1;
			if (cx == 5'd19) begin
				cx <= 5'd0;
				if (!dbg_blk[5]) dbg_blk <= dbg_blk + 6'd1;
			end
			else cx <= cx + 5'd1;
		end
	end
	wire [31:0] dbg_flags = {cpu_held, sdram_ready, nv_hold, core_reset, rom_loaded, cpu_reset_m, mac_frames[6], trc_stop, 24'd0};
	wire [4:0]  dbg_cell  = 5'd31 - dbg_blk[4:0];
	wire        dbg_edge  = cx < 5'd2;
	wire        dbg_bit_r = (sy < 10'd16) ? pc_m[1][dbg_cell] : (sy < 10'd32) ? dsi_prev_m[1][dbg_cell] :
	                        (sy < 10'd48) ? dsi_dadr_m[1][dbg_cell] : (sy < 10'd64) ? dsi_sprg_m[1][dbg_cell] :
	                        (sy < 10'd80) ? dsi_hnd_m[1][dbg_cell] : dbg_flags[dbg_cell];
	wire        dbg_bit_t = (sy < 10'd96) ? mt_m[sy[6:4]][1][dbg_cell] : (sy < 10'd112) ? up_sum[dbg_cell] :
	                        (sy < 10'd128) ? up_cnt[dbg_cell] : dbg_flags[dbg_cell];
	wire        dbg_bit   = MEMTEST ? dbg_bit_t : dbg_bit_r;
	wire [23:0] px_out    = (DEBUG_STRIP && sy < (MEMTEST ? 10'd144 : 10'd96) && !dbg_blk[5]) ?
	                        (dbg_edge ? 24'h000000 : dbg_bit ? 24'h00E000 : 24'hE00000) : {mac_r, mac_g, mac_b};
	assign video_dataEnable = px_de;
	assign video_hblank     = mac_hblank;
	assign video_vblank     = mac_vblank;
	assign video_data_r     = 1'b0;
	assign video_data_g     = 1'b0;
	assign video_data_b     = 1'b0;
	assign video_external_enable = 1'b1;

	gb_fb fb (
		.clk            (clk_mem),
		.reset          (reset),
		.px_de          (px_de),
		.px_rgb         (px_out),
		.px_hblank      (mac_hblank),
		.px_vblank      (mac_vblank),
		.wr_frame       (video_frames_write),
		.wr_drop        (video_frames_drop),
		.sram_ceN, .sram_weN, .sram_oeN, .sram_writeMaskN, .sram_address,
		.sram_dataIn, .sram_dataOut, .sram_dataDir,
		.clk_av         (video_external_clock),
		.av_hdmi        (video_external_hdmi),
		.av_sync        (video_external_sync),
		.av_frame       (video_external_frame),
		.av_x           (video_external_x),
		.av_y           (video_external_y),
		.av_color       (video_external_color),
		.dbg_lines      (),
		.dbg_late       (),
		.dbg_overflow   ()
	);

	// ---------------------------------------------------------------------
	// Audio: AWACS and the CD's, mixed and clipped (as on MiSTer)
	// ---------------------------------------------------------------------
	wire signed [17:0] mix_l = $signed({{2{snd_left[15]}}, snd_left})   + $signed({{2{cd_left[15]}}, cd_left});
	wire signed [17:0] mix_r = $signed({{2{snd_right[15]}}, snd_right}) + $signed({{2{cd_right[15]}}, cd_right});
	always @(posedge clk_mem) begin
		audio_left  <= (mix_l > 18'sd32767) ? 16'h7FFF : (mix_l < -18'sd32768) ? 16'h8000 : mix_l[15:0];
		audio_right <= (mix_r > 18'sd32767) ? 16'h7FFF : (mix_r < -18'sd32768) ? 16'h8000 : mix_r[15:0];
	end

endmodule

`default_nettype wire
