// ============================================================================
// gb_host.sv: the Game Bub host protocol (HostV0) for the Power Macintosh 7300
// (from the Bandai Pippin port).
//
// From the Mac LC port's gb_host.sv (MacLC_GameBub), cut down: the command
// channel, the settings, the boot ROM streamed into the SDRAM's upload port,
// and for the CD (gb_maccd) the core->host command registers and a window
// onto its cache.
//
// HOST MEMORY MAP (byte addresses, 32-bit accesses)
//   0x0000_0100..0x0000_02FF  settings (SETTINGS below; settings.json)
//   0x0000_0800..0x0000_08FF  read-only status words
//   0x0000_1030..0x0000_103F  a dock keyboard and mouse, as the Minimig port's
//                             firmware forks write them (gb_hid): 1030 mouse
//                             motion {dy, dx}, 1034 its buttons, 1038 a key
//                             (bit 8 pressed, 7:0 the USB HID usage), 103C the
//                             wheel (kept, not used)
//   0x1000_0000 + n           the boot ROM's byte n (files.json: 4 MB), into
//                             SDRAM chip 0's top 4 MB (rom_at)
//   0x2000_0000..0x2000_FFFF  gb_maccd's cache (16384 words, two ways of 32 KB: the hard
//                             disk's, the CD's): FileRead's data
//   0x2001_0000..0x2001_01FF  gb_maccd's sector buffer (128 words): FileWrite's
//   0x3000_0000..0x3000_1FFF  the NVRAM's copy (gb_nvram, file 1): loaded at start,
//                             read back at the core's exit (8 KB)
//   0xF000_0000..0xF000_001C  host->core command opcode, parameters, results
//   0xF000_1000..0xF000_101C  core->host command opcode, parameters, results
//
// FILES (files.json): 0 the CD image, 1 the NVRAM, 2 the floppy, 3 the boot ROM, 4 the hard disk, 5 and
// 6 the CD's .cue and .bin (the selected image's name, files 0's dependents).
//
// FILE BYTE ORDER. The MCU packs four file bytes into each 32-bit word, in an
// order its documentation does not state (the Mac LC port detects it from its
// ROM). Here the ROM's third word decides: every PowerPC Mac ROM, the
// 7300's and the Pippin's included, have 077D (the ROM family) in its bytes 8 and 9
// (dingusppc's romidentity). Words wait in the queue until that word has
// come, then go to the upload port byte by byte, in file order.
//
// SPDX-License-Identifier: GPL-3.0-or-later
// ============================================================================
`default_nettype none

module gb_host #(
	parameter bit HOST_LE_DEFAULT = 1'b1   // if the ROM's word 2 does not say
)(
	input  wire        clk,
	input  wire        reset,

	// ---- framework host memory interface (HostV0.mem) ----
	input  wire        mem_enable,
	input  wire        mem_write,
	input  wire [31:0] mem_address,
	input  wire [31:0] mem_dataWrite,
	output reg  [31:0] mem_dataRead,
	output reg         mem_done,

	// ---- framework host->core command channel ----
	input  wire        cmd_request,
	output wire        cmd_busy,
	output wire        cmd_done,
	output wire        cmd_error,

	// ---- the ROM upload (gb_sdram's upload port) ----
	input  wire  [4:0] rom_at,           // the ROM's 4 MB unit in the SDRAM
	output reg         up_wr = 1'b0,     // one strobe per byte
	output reg  [26:0] up_addr,
	output reg   [7:0] up_data,
	input  wire        up_busy,

	// ---- core->host commands (gb_maccd) ----
	input  wire         cc_load,         // pulse: take cc_params
	input  wire [191:0] cc_params,       // {p5, p4, p3, p2, p1, opcode}
	output wire  [95:0] cc_results,      // 0xF000_1000..08

	// ---- gb_maccd's cache, host port ----
	output wire        buf_en,
	output wire        buf_we,
	output wire [14:0] buf_addr,
	output wire [31:0] buf_wdata,
	input  wire [31:0] buf_rdata,

	// ---- the NVRAM's copy (gb_nvram), host port ----
	output wire        nv_en,
	output wire        nv_we,
	output wire [10:0] nv_addr,
	output wire [31:0] nv_wdata,
	input  wire [31:0] nv_rdata,
	output reg         mount_req = 1'b0, // pulse: the Mac starts, look at the CD
	output reg         host_le = HOST_LE_DEFAULT, // the host's byte packing (from the ROM)

	// ---- machine control ----
	output wire        core_reset,       // hold the machine in reset
	output reg         rom_loaded = 1'b0,
	output wire        act_reset,        // the menu's reset (a pulse, held a while)
	output wire        act_eject,        // the console's eject button (held a while)
	output reg         act_insert = 1'b0,// a toggle: put the last disc back
	output wire  [7:0] ram_mb,           // 5, 13 or 21
	output wire  [2:0] mon_id,           // the console's video switch: NTSC 5, VGA 6, PAL 3
	output wire  [2:0] mouse_speed,      // the dock mouse's speed: 0-5 = 1/4, 1/2, 3/4, 1, 3/2, 2
	output wire        mouse_accel,      // and its acceleration curve on

	// ---- a dock keyboard and mouse (gb_hid): one clock per write ----
	output reg         hid_move = 1'b0,
	output reg  [31:0] hid_motion = 32'd0,  // {dy, dx}
	output reg         hid_btn_wr = 1'b0,
	output reg   [2:0] hid_btn = 3'd0,
	output reg         hid_key_wr = 1'b0,
	output reg   [8:0] hid_key = 9'd0,     // {pressed, usage}

	// ---- status ----
	input  wire [31:0] dbg_cd,
	output wire [31:0] dbg_state
);

	// ---------------------------------------------------------------------
	// Files (files.json) and the ROM's place in the host's map
	// ---------------------------------------------------------------------
	localparam [2:0]  FILE_ROM      = 3'd3;
	localparam [2:0]  FILE_NVRAM    = 3'd1;
	localparam [31:0] ROM_HOST_ADDR = 32'h1000_0000;

	// ---------------------------------------------------------------------
	// HostV0 command opcodes and status codes
	// ---------------------------------------------------------------------
	localparam [15:0] CMD_GET_STATUS     = 16'h0000;
	localparam [15:0] CMD_CORE_RUN       = 16'h0100;
	localparam [15:0] CMD_CORE_HALT      = 16'h0101;
	localparam [15:0] CMD_SETUP_COMPLETE = 16'h0102;
	localparam [15:0] CMD_NOTIFY_FOCUS   = 16'h0200;
	localparam [15:0] CMD_FILE_WR_START  = 16'h0300;
	localparam [15:0] CMD_FILE_WR_END    = 16'h0301;
	localparam [15:0] CMD_FILE_RD_START  = 16'h0302;
	localparam [15:0] CMD_FILE_RD_END    = 16'h0303;

	localparam [31:0] STATUS_SETUP     = 32'd2;
	localparam [31:0] STATUS_CORE_HALT = 32'd3;
	localparam [31:0] STATUS_CORE_RUN  = 32'd4;

	// ---------------------------------------------------------------------
	// SETTINGS (settings.json writes these)
	// ---------------------------------------------------------------------
	localparam [11:0] SET_ACT_RESET = 12'h100;  // action: reset the Mac
	localparam [11:0] SET_ACT_EJECT = 12'h104;  // action: the eject button
	localparam [11:0] SET_ACT_INSERT= 12'h108;  // action: the disc back in
	localparam [11:0] SET_MEMORY    = 12'h200;  // 0: 8 MB, 1: 16 MB, 2: 24 MB, 3: 32 MB
	localparam [11:0] SET_VIDEO     = 12'h204;  // 0: NTSC, 1: VGA, 2: PAL
	localparam [11:0] SET_MSPEED    = 12'h208;  // the mouse's speed (live): 0-5
	localparam [11:0] SET_MACCEL    = 12'h20C;  // the mouse's acceleration (live): 0 off, 1 on

	reg  [31:0] set_memory = 32'd3;
	reg  [31:0] set_video  = 32'd0;
	reg  [31:0] set_mspeed = 32'd3;
	reg  [31:0] set_maccel = 32'd1;
	assign mouse_speed = (set_mspeed > 32'd5) ? 3'd3 : set_mspeed[2:0];
	assign mouse_accel = set_maccel != 32'd0;
	reg  [15:0] act_reset_cnt = 16'd0;
	reg  [23:0] act_eject_cnt = 24'd0;  // 0.17 s: the ROM looks every two ticks

	assign act_reset = act_reset_cnt != 16'd0;
	assign act_eject = act_eject_cnt != 24'd0;
	assign ram_mb    = (set_memory == 32'd3) ? 8'd32 : (set_memory == 32'd2) ? 8'd24 :
	                  (set_memory == 32'd1) ? 8'd16 : 8'd8;
	assign mon_id    = (set_video == 32'd1) ? 3'd6 : (set_video == 32'd2) ? 3'd3 : 3'd5;

	// ---------------------------------------------------------------------
	// Core state
	// ---------------------------------------------------------------------
	reg         setup_done = 1'b0;   // SetupComplete received
	reg         run        = 1'b0;   // CoreRun (vs CoreHalt)
	reg         focus      = 1'b0;
	reg  [31:0] rom_size   = 32'd0;
	reg         order_known = 1'b0;  // the ROM's byte order is settled
	reg         rom_says_le = 1'b0, rom_says_be = 1'b0;
	reg         running_d   = 1'b0;

	assign core_reset = !(run && rom_loaded);

	// ---------------------------------------------------------------------
	// Command channel
	// ---------------------------------------------------------------------
	reg  [31:0] cmd_reg [0:7];       // 0xF000_0000.. opcode/params, then results
	localparam [1:0] CS_IDLE = 2'd0, CS_DONE = 2'd2, CS_ERROR = 2'd3;
	reg  [1:0]  cmd_state = CS_IDLE;
	assign cmd_busy  = 1'b0;
	assign cmd_done  = (cmd_state == CS_DONE);
	assign cmd_error = (cmd_state == CS_ERROR);

	wire [15:0] opcode    = cmd_reg[0][15:0];
	wire [2:0]  arg_id    = cmd_reg[1][2:0];
	wire        arg_id_ok = (cmd_reg[1] < 32'd7);

	// ---------------------------------------------------------------------
	// Host memory: the ROM's words are posted into a queue (block RAM) and
	// the transaction answered at once; the MCU streams at a fixed pace and
	// drops what the core does not take in time (the Mac LC port's notes).
	// ---------------------------------------------------------------------
	wire        is_rom   = (mem_address[31:28] == 4'h1);
	wire        is_buf   = (mem_address[31:17] == 15'h1000);    // 0x2000_0000..0x2001_FFFF
	wire        is_nv    = (mem_address[31:13] == 19'h18000);   // 0x3000_0000..1FFF
	wire        is_cmd   = (mem_address[31:12] == 20'hF0000) && (mem_address[11:5] == 7'd0);
	wire        is_ccmd  = (mem_address[31:12] == 20'hF0001) && (mem_address[11:5] == 7'd0);
	wire        is_local = (mem_address[31:12] == 20'h00000);
	wire        is_hid   = (mem_address[31:4] == 28'h000_0103);   // 0x0000_1030..103F
	reg  [31:0] hid_wheel = 32'd0;
	wire [11:0] loc      = mem_address[11:0];

	localparam integer WQ_AW = 9;    // 512 words
	reg  [53:0]     wq_mem [0:(1 << WQ_AW) - 1];   // {byte offset [21:0], word}
	reg  [53:0]     wq_head;
	reg  [WQ_AW:0]  wq_wp = '0, wq_rp = '0;
	wire            wq_empty = (wq_wp == wq_rp);
	wire            wq_full  = (wq_wp[WQ_AW] != wq_rp[WQ_AW]) &&
	                           (wq_wp[WQ_AW-1:0] == wq_rp[WQ_AW-1:0]);
	wire            wq_push  = !mem_done && mem_enable && is_rom && mem_write && !wq_full && !reset;
	always @(posedge clk) begin
		if (wq_push) wq_mem[wq_wp[WQ_AW-1:0]] <= {mem_address[21:0], mem_dataWrite};
		wq_head <= wq_mem[wq_rp[WQ_AW-1:0]];
	end

	// the upload engine: a word's four bytes, in file order
	reg  [1:0]  up_k = 2'd0;
	reg         up_have = 1'b0, up_load = 1'b0;
	reg  [53:0] up_w;
	wire        drained = wq_empty && !up_have && !up_load;
	wire  [7:0] up_byte = host_le ? up_w[8 * up_k +: 8] : up_w[24 - 8 * up_k +: 8];

	// gb_maccd's cache: block RAM, so a read's data comes the clock after
	// (buf_pend); the MCU touches it only while gb_maccd waits on a FileRead
	reg         buf_pend = 1'b0;
	reg         nv_pend = 1'b0;
	assign nv_en    = mem_enable && !mem_done && !nv_pend && is_nv && !reset;
	assign nv_we    = mem_write;
	assign nv_addr  = mem_address[12:2];
	assign nv_wdata = mem_dataWrite;
	assign buf_en    = mem_enable && !mem_done && !buf_pend && is_buf && !reset;
	assign buf_we    = mem_write;
	assign buf_addr  = mem_address[16:2];
	assign buf_wdata = mem_dataWrite;

	// core->host command registers: gb_maccd loads the opcode and parameters,
	// the MCU reads them and writes the results over them
	reg  [31:0] cc_reg [0:7];
	assign cc_results = {cc_reg[2], cc_reg[1], cc_reg[0]};

	function [31:0] local_read(input [11:0] a);
		case (a)
			SET_MEMORY: local_read = set_memory;
			SET_VIDEO:  local_read = set_video;
			SET_MSPEED: local_read = set_mspeed;
			SET_MACCEL: local_read = set_maccel;
			12'h800:    local_read = 32'h50495031;   // "PIP1"
			12'h804:    local_read = dbg_state;
			12'h808:    local_read = rom_size;
			12'h80C:    local_read = dbg_cd;
			default:    local_read = 32'd0;
		endcase
	endfunction

	integer i;
	always @(posedge clk) begin
		if (reset) begin
			mem_done      <= 1'b0;
			mem_dataRead  <= 32'd0;
			wq_wp         <= '0;
			wq_rp         <= '0;
			up_wr         <= 1'b0;
			up_have       <= 1'b0;
			up_load       <= 1'b0;
			cmd_state     <= CS_IDLE;
			setup_done    <= 1'b0;
			run           <= 1'b0;
			focus         <= 1'b0;
			rom_loaded    <= 1'b0;
			order_known   <= 1'b0;
			host_le       <= HOST_LE_DEFAULT;
			rom_says_le   <= 1'b0;
			rom_says_be   <= 1'b0;
			act_reset_cnt <= 16'd0;
			act_eject_cnt <= 24'd0;
			buf_pend      <= 1'b0;
			mount_req     <= 1'b0;
			running_d     <= 1'b0;
			for (i = 0; i < 8; i = i + 1) cmd_reg[i] <= 32'd0;
			for (i = 0; i < 8; i = i + 1) cc_reg[i]  <= 32'd0;
		end else begin
			mem_done  <= 1'b0;
			up_wr     <= 1'b0;
			buf_pend  <= 1'b0;
			nv_pend   <= 1'b0;
			mount_req <= 1'b0;
			hid_move   <= 1'b0;
			hid_btn_wr <= 1'b0;
			hid_key_wr <= 1'b0;
			if (act_reset_cnt != 16'd0) act_reset_cnt <= act_reset_cnt - 16'd1;
			if (act_eject_cnt != 24'd0) act_eject_cnt <= act_eject_cnt - 24'd1;

			// the Mac starts: look at the CD again (a mount is how the
			// drive learns of its disc, as MiSTer's img_mounted)
			running_d <= !core_reset;
			if (!core_reset && !running_d) mount_req <= 1'b1;

			// the MCU's own writes below win (it writes only once it has seen
			// the request, which comes a clock after the load)
			if (cc_load) begin
				for (i = 0; i < 6; i = i + 1) cc_reg[i] <= cc_params[i*32 +: 32];
				cc_reg[6] <= 32'd0;
				cc_reg[7] <= 32'd0;
			end

			// ---- host memory transactions ----
			// !mem_done: the framework keeps `enable` high for the cycle in
			// which it sees `done`, so that cycle still shows the finished one.
			if (buf_pend) begin
				mem_dataRead <= buf_rdata;
				mem_done     <= 1'b1;
			end else if (nv_pend) begin
				mem_dataRead <= nv_rdata;
				mem_done     <= 1'b1;
			end else if (mem_enable && !mem_done) begin
				if (is_nv) begin
					// nv_en is high this clock: a write is in, a read's data comes next
					if (mem_write) mem_done <= 1'b1;
					else           nv_pend  <= 1'b1;
				end else if (is_buf) begin
					// buf_en is high this clock: a write is in, a read's data comes next
					if (mem_write) mem_done <= 1'b1;
					else           buf_pend <= 1'b1;
				end else if (is_rom) begin
					if (mem_write) begin
						if (!wq_full) begin
							wq_wp    <= wq_wp + 1'd1;
							mem_done <= 1'b1;
							// the ROM's bytes 8..11 settle the byte order
							if (mem_address[21:0] == 22'd8 && !order_known) begin
								rom_says_be <= (mem_dataWrite[31:16] == 16'h077D);
								rom_says_le <= (mem_dataWrite[15:0]  == 16'h7D07);
								host_le     <= (mem_dataWrite[31:16] == 16'h077D) ? 1'b0 :
								               (mem_dataWrite[15:0]  == 16'h7D07) ? 1'b1 : HOST_LE_DEFAULT;
								order_known <= 1'b1;
							end
						end
					end else begin
						mem_dataRead <= 32'd0;          // the ROM is not read back
						mem_done     <= 1'b1;
					end
				end else begin
					if (mem_write) begin
						if (is_cmd)
							cmd_reg[mem_address[4:2]] <= mem_dataWrite;
						else if (is_ccmd)
							cc_reg[mem_address[4:2]] <= mem_dataWrite;
						else if (is_hid) case (mem_address[3:2])
							2'd0: begin hid_motion <= mem_dataWrite;     hid_move   <= 1'b1; end
							2'd1: begin hid_btn    <= mem_dataWrite[2:0]; hid_btn_wr <= 1'b1; end
							2'd2: begin hid_key    <= mem_dataWrite[8:0]; hid_key_wr <= 1'b1; end
							default: hid_wheel <= mem_dataWrite;
						endcase
						else if (is_local) case (loc)
							// actions count only while the Mac runs: settings
							// are also written during setup
							// Restart Mac: the images looked at again too (a hard disk
							// chosen in the menu while the core ran is presented
							// only by a mount; the Mac is starting over anyway)
							SET_ACT_RESET:  if (mem_dataWrite != 0 && !core_reset) begin
								act_reset_cnt <= 16'hFFFF;
								mount_req     <= 1'b1;
							end
							SET_ACT_EJECT:  if (mem_dataWrite != 0 && !core_reset) act_eject_cnt <= 24'd17_000_000;
							SET_ACT_INSERT: if (mem_dataWrite != 0 && !core_reset) act_insert <= ~act_insert;
							SET_MEMORY:    set_memory <= mem_dataWrite;
							SET_VIDEO:     set_video  <= mem_dataWrite;
							SET_MSPEED:    set_mspeed <= mem_dataWrite;
							SET_MACCEL:    set_maccel <= mem_dataWrite;
							default: ;
						endcase
					end else begin
						mem_dataRead <= is_cmd   ? cmd_reg[mem_address[4:2]] :
						                is_ccmd  ? cc_reg[mem_address[4:2]] :
						                is_local ? local_read(loc) :
						                is_hid   ? ((mem_address[3:2] == 2'd0) ? hid_motion :
						                            (mem_address[3:2] == 2'd1) ? {29'd0, hid_btn} :
						                            (mem_address[3:2] == 2'd2) ? {23'd0, hid_key} : hid_wheel) : 32'd0;
					end
					mem_done <= 1'b1;
				end
			end

			// ---- the upload engine ----
			// (wq_head is read the clock after wq_rp moves)
			if (!up_have && !up_load && !wq_empty && order_known) begin
				up_load <= 1'b1;
			end
			else if (up_load) begin
				up_load <= 1'b0;
				up_w    <= wq_head;
				up_k    <= 2'd0;
				up_have <= 1'b1;
				wq_rp   <= wq_rp + 1'd1;
			end
			else if (up_have && !up_busy && !up_wr) begin
				// one byte per strobe; the next waits while a halfword is
				// being written (up_busy)
				up_wr   <= 1'b1;
				up_addr <= {rom_at, up_w[53:34], up_k};
				up_data <= up_byte;
				up_k    <= up_k + 1'd1;
				if (up_k == 2'd3) up_have <= 1'b0;
			end

			// ---- command channel ----
			// a ROM too short to have word 2: the default order, so that its
			// words drain and FileWriteEnd can finish
			if (cmd_request && cmd_state == CS_IDLE && opcode == CMD_FILE_WR_END) order_known <= 1'b1;
			if (cmd_request) begin
				// FileWriteEnd waits until the file is in the SDRAM
				if (cmd_state == CS_IDLE && (drained || opcode != CMD_FILE_WR_END)) begin
					cmd_state  <= CS_DONE;
					cmd_reg[0] <= 32'd0;
					case (opcode)
					CMD_GET_STATUS:
						cmd_reg[0] <= !setup_done ? STATUS_SETUP :
						              run         ? STATUS_CORE_RUN : STATUS_CORE_HALT;
					CMD_SETUP_COMPLETE:
						setup_done <= 1'b1;
					CMD_CORE_RUN:
						run <= 1'b1;
					CMD_CORE_HALT:
						run <= 1'b0;
					CMD_NOTIFY_FOCUS:
						focus <= cmd_reg[1][0];
					CMD_FILE_WR_START:
						if (!arg_id_ok) cmd_state <= CS_ERROR;
						else if (arg_id == FILE_ROM) begin
							rom_loaded  <= 1'b0;
							order_known <= 1'b0;
						end
					CMD_FILE_WR_END:
						if (!arg_id_ok) cmd_state <= CS_ERROR;
						else if (arg_id == FILE_ROM) begin
							rom_size    <= cmd_reg[2];
							rom_loaded  <= 1'b1;
							order_known <= 1'b1;
						end
					CMD_FILE_RD_START:
						if (!arg_id_ok) cmd_state <= CS_ERROR;
						// the NVRAM's 8 KB are read back (gb_nvram keeps its copy current)
						else cmd_reg[0] <= (arg_id == FILE_NVRAM) ? 32'd8192 : 32'd0;
					CMD_FILE_RD_END:
						if (!arg_id_ok) cmd_state <= CS_ERROR;
					default:
						cmd_state <= CS_ERROR;
					endcase
				end
			end else begin
				cmd_state <= CS_IDLE;
			end
		end
	end

	assign dbg_state = {
		16'h5048,                   // "PH" marker
		6'd0,
		focus,                      // [9]
		rom_says_le, rom_says_be,   // [8:7]
		host_le,                    // [6]
		order_known,                // [5]
		!wq_empty,                  // [4]
		rom_loaded,                 // [3]
		run,                        // [2]
		1'b0,                       // [1]
		setup_done                  // [0]
	};

endmodule

`default_nettype wire
