// ============================================================================
// gb_maccd.sv: the Pippin's CD-ROM drive's other half, in logic. On MiSTer
// the ARM's Main program answers it (support/mac/mac_cdrom*.cpp, the Mac SCSI
// family's "optimized" contract); the Game Bub's MCU only reads files, so
// this module does the Main's part and asks the MCU for file bytes.
//
// Pippin_scsidisk (the drive, unchanged from the MiSTer core) asks on the CD's
// slot, 4, of its hps_io block-device port (8-bit, WIDE=0), as of the Main:
//
//   read  lba < 0x4000_0000      data: 512-byte quarters of the data track's
//                                2048-byte sectors (cut out of raw 2352- or
//                                2336-byte sectors, as the image has them)
//   read  0x7FFF_0000 + 0/1      the TOC blob ("MCDA", version 2: Pippin_
//                                cdaudio reads its header)
//   read  0x7E00_0000 + op<<16   the answer to a SCSI command, made from the
//          + a<<8 + b            track table and the player: INQUIRY (12),
//                                MODE SENSE (1A), READ TOC (43, and Apple's
//                                C1), READ SUB-CHANNEL (42), READ Q SUBCODE
//                                (C2), AUDIO STATUS (CC); a, b: CDB bytes
//   read  0x7C00_0000            the next audio frame at the playhead, the
//                                volume applied: 2352 bytes of PCM, then the
//                                player's state, "have" and the flush count
//                                (2352-2357)
//   write 0x7D00_0000 + op<<16   a command for the player: the CDB at 496, a
//                                MODE SELECT's parameter list from 0; FF
//                                after a reset, FE after a bus reset
//
// The answers and the player are mac_cdrom_resp.cpp and mac_cdrom_play.cpp,
// byte for byte (Main_MiSTer d1d3857), including what they do with odd
// arguments. Pippin's rule: a data read leaves the audio playing.
//
// THE IMAGE (from the Mac LC port's gb_blockdev.sv, CD part): files.json's
// file 0 is the selected image; a .cue of the same name (file 5) is parsed
// by gb_cue.sv, its tracks are in the .bin of that name (file 6) or in the
// selected file; without a cue, the selected file is one data track (raw
// sectors if it starts with a CD sync pattern, else 2048-byte ones). The
// image is looked at again each time the Pippin is started (mount_req), and
// slot 4's img_mounted is pulsed with its size (0: no disc).
//
// THE MOUNT'S TIMING. The images are looked at MOUNT_DELAY after mount_req,
// and the hard disk's FileGetSize, if it fails, is asked again HD_TRIES times
// HD_RETRY apart. On the board the hard disk (asked first, in the clock the
// core started) was never presented while the CD, asked two answers later,
// was: the firmware is not yet answering a file command as the core starts
// (the Mac LC port asks only after its ROM's fix-up). An image not selected
// costs the retries' time once, at the start.
//
// FILE BYTES. FileRead (HostV0 core->host commands, through gb_host's
// registers at 0xF000_1000) puts up to 32 KiB from any offset into a way of
// the cache, which gb_host maps at 0x2000_0000: way 0 holds one run of the
// hard disk, way 1 one run of the CD's files or the floppy's. A request
// inside a way's run is served from it, so a stream of reads (data or audio)
// costs one FileRead per 32 KiB. Each switch between the files costs the
// MCU a close, an open and a seek (its FAT layer walks the hard disk's
// cluster chain from the start: read-write files have no fast seek), so
// the runs are long and the disk and the CD do not share one.
//
// THE HARD DISK (the Power Macintosh 7300 port, 2026-12-13): slot 0 (SCSI
// ID 0) is files.json's file 4, read and written on demand, as the Mac LC
// port's gb_blockdev does it. A read is a 512-byte block through the same
// cache (it holds one run of one file: the disk's or the CD's); a write's
// block goes into a sector buffer of its own (gb_host maps it at
// 0x2001_0000) and to the card with FileWrite before the next request is
// looked at, so a later read always sees it; the cache is dropped if it
// holds the disk. FileFlush follows once the disks have been quiet for
// FLUSH_IDLE clocks. File offsets are 41 bits (2 TB). The disk is looked at
// with the CD at each start (mount_req): its size, or no disk.
//
// THE FLOPPY DISK (2026-12-13): files.json's file 2, read only, on the
// 7300's own slot 6 lines (fd_rd, fd_lba, fd_blk_cnt, fd_ack, fd_mounted;
// the buffer's lines shared): one or two 512-byte blocks a request (two for
// a DiskCopy image's sector), through the cache. MacPPC7300_fdblk tells the
// disk's kind from the size given at the mount, looked at with the others at
// each start.
//
// The other slots are never mounted (second disk, Toolbox or changer):
// a request on one is answered with zeros.
//
// SPDX-License-Identifier: GPL-3.0-or-later
// ============================================================================
`default_nettype none

module gb_maccd #(
	parameter integer BUF_AW = 14,            // the cache: 2^BUF_AW words (64 KiB), two ways of half
	parameter integer FLUSH_IDLE = 25_000_000, // the disk quiet this long (0.25 s at 100 MHz): FileFlush
	parameter integer MOUNT_DELAY = 50_000_000, // mount_req to the first FileGetSize (0.5 s)
	parameter integer HD_RETRY = 25_000_000,  // between the hard disk's FileGetSizes (0.25 s)
	parameter integer HD_TRIES = 4            // ... at most this many
)(
	input  wire        clk,
	input  wire        reset,
	input  wire        host_le,               // the host's byte packing (gb_host)
	input  wire        mount_req,             // pulse: look at the image again

	// ---- Pippin_scsidisk's block devices (hps_io, 8 bits) ----
	input  wire [31:0] sd_lba,
	input  wire  [5:0] sd_rd,
	input  wire  [5:0] sd_wr,
	output wire  [5:0] sd_ack,
	output reg  [13:0] sd_buff_addr,
	output reg   [7:0] sd_buff_dout,
	input  wire  [7:0] sd_buff_din,
	output reg         sd_buff_wr,
	output reg   [5:0] img_mounted,

	// ---- the floppy's slot 6 (MacPPC7300_fdblk), the buffer's lines shared ----
	input  wire        fd_rd,
	input  wire [31:0] fd_lba,
	input  wire  [5:0] fd_blk_cnt,
	output wire        fd_ack,
	output reg         fd_mounted,
	output reg  [63:0] img_size,
	output reg         img_readonly,

	// ---- core->host commands (HostV0.commandCore and gb_host's registers) ----
	output reg          cc_request,
	input  wire         cc_done,
	input  wire         cc_error,
	output reg          cc_load,              // pulse: gb_host takes cc_params
	output reg  [191:0] cc_params,            // {p5, p4, p3, p2, p1, opcode}
	input  wire  [95:0] cc_results,

	// ---- the cache, host port (gb_host, 0x2000_0000) ----
	input  wire              buf_en,
	input  wire              buf_we,
	input  wire [BUF_AW:0]   buf_addr,      // bit BUF_AW: the sector buffer (its first 128 words)
	input  wire [31:0]       buf_wdata,
	output wire [31:0]       buf_rdata,

	output wire [31:0] dbg
);

	localparam [15:0] OP_FILE_GET_SIZE = 16'h0400;
	localparam [15:0] OP_FILE_READ     = 16'h0402;
	localparam [15:0] OP_FILE_WRITE    = 16'h0403;
	localparam [15:0] OP_FILE_FLUSH    = 16'h0404;
	localparam [31:0] FILE_CD = 32'd0, FILE_CUE = 32'd5, FILE_BIN = 32'd6, FILE_HD = 32'd4, FILE_FD = 32'd2;
	// The cache's two ways, each a run of one file: way 0 the hard disk's, way 1 the
	// CD's files (its image, the .bin, the .cue) and the floppy's. Apart, a disk
	// read and the CD's audio do not throw each other's bytes out (each would have
	// been a round trip to the MCU: the music stuttered while the Mac loaded).
	localparam [31:0] BUF_HOST    = 32'h2000_0000;
	localparam [31:0] WAY_BYTES   = 32'd4 << (BUF_AW - 1);
	localparam [31:0] WBUF_HOST   = BUF_HOST + (32'd4 << BUF_AW);   // the sector buffer
	localparam [31:0] CACHE_BYTES = WAY_BYTES;                      // a fill: one way
	localparam [31:0] CUE_MAX     = 32'd65536;          // a longer .cue is not one
	// track modes (gb_cue.sv)
	localparam [2:0] M_AUDIO = 3'd0, M1_2352 = 3'd1, M1_2048 = 3'd2,
	                 M2_2352 = 3'd3, M2_2336 = 3'd4;
	// the player's states (mac_cdrom_play.h)
	localparam [1:0] P_IDLE = 2'd0, P_PLAY = 2'd1, P_PAUSE = 2'd2, P_END = 2'd3;

	function [31:0] bswap32(input [31:0] w);
		bswap32 = {w[7:0], w[15:8], w[23:16], w[31:24]};
	endfunction
	function [7:0] bcd(input [7:0] v);               // mac_cd_bin2bcd
		reg [18:0] p;
		reg [4:0]  t;
		reg [7:0]  u;
		begin
			p   = {11'd0, v} * 19'd205;
			t   = p[15:11];
			u   = v - {t[3:0], 3'd0} - {2'd0, t, 1'b0};
			bcd = {t[3:0], u[3:0]};
		end
	endfunction
	function [7:0] bcd2bin(input [7:0] b);           // mac_cd_bcd2bin
		bcd2bin = {b[7:4], 3'd0} + {3'd0, b[7:4], 1'b0} + {4'd0, b[3:0]};
	endfunction
	function [20:0] msf21(input [7:0] m, input [7:0] s, input [7:0] f);   // m*4500 + s*75 + f
		msf21 = {1'b0, m, 12'd0} + {5'd0, m, 8'd0} + {6'd0, m, 7'd0} + {9'd0, m, 4'd0} + {11'd0, m, 2'd0}
		      + {7'd0, s, 6'd0} + {10'd0, s, 3'd0} + {12'd0, s, 1'b0} + {13'd0, s} + {13'd0, f};
	endfunction
	function [19:0] msf_std(input [7:0] m, input [7:0] s, input [7:0] f);  // msf2lba_std
		reg [20:0] v;
		begin
			v       = msf21(m, s, f);
			msf_std = (v >= 21'd150) ? v[19:0] - 20'd150 : 20'd0;
		end
	endfunction
	function [19:0] msf_bcd(input [7:0] m, input [7:0] s, input [7:0] f);  // msf2lba_bcd
		reg [20:0] v;
		begin
			v       = msf21(bcd2bin(m), bcd2bin(s), bcd2bin(f));
			msf_bcd = v[19:0];
		end
	endfunction
	function [11:0] mode_ss(input [2:0] m);           // bytes per sector in the file
		case (m)
			M1_2048: mode_ss = 12'd2048;
			M2_2336: mode_ss = 12'd2336;
			default: mode_ss = 12'd2352;
		endcase
	endfunction
	function [4:0] mode_uoff(input [2:0] m);          // the 2048 user bytes start here
		case (m)
			M1_2352: mode_uoff = 5'd16;
			M2_2352: mode_uoff = 5'd24;
			M2_2336: mode_uoff = 5'd8;
			default: mode_uoff = 5'd0;
		endcase
	endfunction
	// frame * sector size, from shifts: 2352 = 2048+256+32+16, 2336 = 2048+256+32
	function [31:0] frame_off(input [31:0] f, input [2:0] m);
		frame_off = {f[20:0], 11'd0}
		          + ((m == M1_2048) ? 32'd0 : {f[23:0], 8'd0} + {f[26:0], 5'd0})
		          + ((m == M1_2048 || m == M2_2336) ? 32'd0 : {f[27:0], 4'd0});
	endfunction
	// the volume's gain, 32768 * (v / 255)^5 rounded (mac_cd_vol_gain)
	function [16:0] vol_gain(input [7:0] v);
		reg [16:0] g;
		begin
			case (v)
				8'd0: g = 17'd0; 8'd1: g = 17'd0; 8'd2: g = 17'd0; 8'd3: g = 17'd0;
				8'd4: g = 17'd0; 8'd5: g = 17'd0; 8'd6: g = 17'd0; 8'd7: g = 17'd0;
				8'd8: g = 17'd0; 8'd9: g = 17'd0; 8'd10: g = 17'd0; 8'd11: g = 17'd0;
				8'd12: g = 17'd0; 8'd13: g = 17'd0; 8'd14: g = 17'd0; 8'd15: g = 17'd0;
				8'd16: g = 17'd0; 8'd17: g = 17'd0; 8'd18: g = 17'd0; 8'd19: g = 17'd0;
				8'd20: g = 17'd0; 8'd21: g = 17'd0; 8'd22: g = 17'd0; 8'd23: g = 17'd0;
				8'd24: g = 17'd0; 8'd25: g = 17'd0; 8'd26: g = 17'd0; 8'd27: g = 17'd0;
				8'd28: g = 17'd1; 8'd29: g = 17'd1; 8'd30: g = 17'd1; 8'd31: g = 17'd1;
				8'd32: g = 17'd1; 8'd33: g = 17'd1; 8'd34: g = 17'd1; 8'd35: g = 17'd2;
				8'd36: g = 17'd2; 8'd37: g = 17'd2; 8'd38: g = 17'd2; 8'd39: g = 17'd3;
				8'd40: g = 17'd3; 8'd41: g = 17'd4; 8'd42: g = 17'd4; 8'd43: g = 17'd4;
				8'd44: g = 17'd5; 8'd45: g = 17'd6; 8'd46: g = 17'd6; 8'd47: g = 17'd7;
				8'd48: g = 17'd8; 8'd49: g = 17'd9; 8'd50: g = 17'd9; 8'd51: g = 17'd10;
				8'd52: g = 17'd12; 8'd53: g = 17'd13; 8'd54: g = 17'd14; 8'd55: g = 17'd15;
				8'd56: g = 17'd17; 8'd57: g = 17'd18; 8'd58: g = 17'd20; 8'd59: g = 17'd22;
				8'd60: g = 17'd24; 8'd61: g = 17'd26; 8'd62: g = 17'd28; 8'd63: g = 17'd30;
				8'd64: g = 17'd33; 8'd65: g = 17'd35; 8'd66: g = 17'd38; 8'd67: g = 17'd41;
				8'd68: g = 17'd44; 8'd69: g = 17'd48; 8'd70: g = 17'd51; 8'd71: g = 17'd55;
				8'd72: g = 17'd59; 8'd73: g = 17'd63; 8'd74: g = 17'd67; 8'd75: g = 17'd72;
				8'd76: g = 17'd77; 8'd77: g = 17'd82; 8'd78: g = 17'd88; 8'd79: g = 17'd94;
				8'd80: g = 17'd100; 8'd81: g = 17'd106; 8'd82: g = 17'd113; 8'd83: g = 17'd120;
				8'd84: g = 17'd127; 8'd85: g = 17'd135; 8'd86: g = 17'd143; 8'd87: g = 17'd151;
				8'd88: g = 17'd160; 8'd89: g = 17'd170; 8'd90: g = 17'd179; 8'd91: g = 17'd190;
				8'd92: g = 17'd200; 8'd93: g = 17'd211; 8'd94: g = 17'd223; 8'd95: g = 17'd235;
				8'd96: g = 17'd248; 8'd97: g = 17'd261; 8'd98: g = 17'd275; 8'd99: g = 17'd289;
				8'd100: g = 17'd304; 8'd101: g = 17'd319; 8'd102: g = 17'd336; 8'd103: g = 17'd352;
				8'd104: g = 17'd370; 8'd105: g = 17'd388; 8'd106: g = 17'd407; 8'd107: g = 17'd426;
				8'd108: g = 17'd447; 8'd109: g = 17'd468; 8'd110: g = 17'd489; 8'd111: g = 17'd512;
				8'd112: g = 17'd536; 8'd113: g = 17'd560; 8'd114: g = 17'd585; 8'd115: g = 17'd611;
				8'd116: g = 17'd638; 8'd117: g = 17'd666; 8'd118: g = 17'd695; 8'd119: g = 17'd725;
				8'd120: g = 17'd756; 8'd121: g = 17'd788; 8'd122: g = 17'd821; 8'd123: g = 17'd856;
				8'd124: g = 17'd891; 8'd125: g = 17'd927; 8'd126: g = 17'd965; 8'd127: g = 17'd1004;
				8'd128: g = 17'd1044; 8'd129: g = 17'd1086; 8'd130: g = 17'd1128; 8'd131: g = 17'd1172;
				8'd132: g = 17'd1218; 8'd133: g = 17'd1265; 8'd134: g = 17'd1313; 8'd135: g = 17'd1363;
				8'd136: g = 17'd1414; 8'd137: g = 17'd1467; 8'd138: g = 17'd1521; 8'd139: g = 17'd1577;
				8'd140: g = 17'd1635; 8'd141: g = 17'd1694; 8'd142: g = 17'd1755; 8'd143: g = 17'd1817;
				8'd144: g = 17'd1882; 8'd145: g = 17'd1948; 8'd146: g = 17'd2016; 8'd147: g = 17'd2086;
				8'd148: g = 17'd2158; 8'd149: g = 17'd2232; 8'd150: g = 17'd2308; 8'd151: g = 17'd2386;
				8'd152: g = 17'd2466; 8'd153: g = 17'd2548; 8'd154: g = 17'd2632; 8'd155: g = 17'd2719;
				8'd156: g = 17'd2808; 8'd157: g = 17'd2899; 8'd158: g = 17'd2993; 8'd159: g = 17'd3088;
				8'd160: g = 17'd3187; 8'd161: g = 17'd3288; 8'd162: g = 17'd3391; 8'd163: g = 17'd3497;
				8'd164: g = 17'd3606; 8'd165: g = 17'd3717; 8'd166: g = 17'd3831; 8'd167: g = 17'd3948;
				8'd168: g = 17'd4067; 8'd169: g = 17'd4190; 8'd170: g = 17'd4315; 8'd171: g = 17'd4444;
				8'd172: g = 17'd4575; 8'd173: g = 17'd4710; 8'd174: g = 17'd4847; 8'd175: g = 17'd4988;
				8'd176: g = 17'd5132; 8'd177: g = 17'd5280; 8'd178: g = 17'd5431; 8'd179: g = 17'd5585;
				8'd180: g = 17'd5743; 8'd181: g = 17'd5904; 8'd182: g = 17'd6069; 8'd183: g = 17'd6237;
				8'd184: g = 17'd6410; 8'd185: g = 17'd6586; 8'd186: g = 17'd6766; 8'd187: g = 17'd6950;
				8'd188: g = 17'd7137; 8'd189: g = 17'd7329; 8'd190: g = 17'd7525; 8'd191: g = 17'd7725;
				8'd192: g = 17'd7930; 8'd193: g = 17'd8138; 8'd194: g = 17'd8351; 8'd195: g = 17'd8569;
				8'd196: g = 17'd8791; 8'd197: g = 17'd9017; 8'd198: g = 17'd9249; 8'd199: g = 17'd9484;
				8'd200: g = 17'd9725; 8'd201: g = 17'd9971; 8'd202: g = 17'd10221; 8'd203: g = 17'd10477;
				8'd204: g = 17'd10737; 8'd205: g = 17'd11003; 8'd206: g = 17'd11274; 8'd207: g = 17'd11550;
				8'd208: g = 17'd11832; 8'd209: g = 17'd12119; 8'd210: g = 17'd12412; 8'd211: g = 17'd12710;
				8'd212: g = 17'd13015; 8'd213: g = 17'd13324; 8'd214: g = 17'd13640; 8'd215: g = 17'd13962;
				8'd216: g = 17'd14290; 8'd217: g = 17'd14623; 8'd218: g = 17'd14963; 8'd219: g = 17'd15310;
				8'd220: g = 17'd15663; 8'd221: g = 17'd16022; 8'd222: g = 17'd16388; 8'd223: g = 17'd16760;
				8'd224: g = 17'd17139; 8'd225: g = 17'd17525; 8'd226: g = 17'd17918; 8'd227: g = 17'd18318;
				8'd228: g = 17'd18725; 8'd229: g = 17'd19139; 8'd230: g = 17'd19561; 8'd231: g = 17'd19990;
				8'd232: g = 17'd20426; 8'd233: g = 17'd20870; 8'd234: g = 17'd21322; 8'd235: g = 17'd21782;
				8'd236: g = 17'd22249; 8'd237: g = 17'd22724; 8'd238: g = 17'd23208; 8'd239: g = 17'd23699;
				8'd240: g = 17'd24199; 8'd241: g = 17'd24708; 8'd242: g = 17'd25225; 8'd243: g = 17'd25750;
				8'd244: g = 17'd26284; 8'd245: g = 17'd26827; 8'd246: g = 17'd27379; 8'd247: g = 17'd27940;
				8'd248: g = 17'd28511; 8'd249: g = 17'd29090; 8'd250: g = 17'd29679; 8'd251: g = 17'd30277;
				8'd252: g = 17'd30885; 8'd253: g = 17'd31503; 8'd254: g = 17'd32131; 8'd255: g = 17'd32768;
				default: g = 17'd0;
			endcase
			vol_gain = g;
		end
	endfunction
	// INQUIRY: the Sony CDU-8004 the Main answers as (mac_cd_resp_inquiry)
	function [7:0] inq_byte(input [5:0] i);
		case (i)
			6'd0: inq_byte = 8'h05;  6'd1: inq_byte = 8'h80;  6'd2: inq_byte = 8'h02;  6'd3: inq_byte = 8'h02;
			6'd4: inq_byte = 8'h31;
			6'd8: inq_byte = "S";    6'd9: inq_byte = "O";    6'd10: inq_byte = "N";   6'd11: inq_byte = "Y";
			6'd12, 6'd13, 6'd14, 6'd15: inq_byte = " ";
			6'd16: inq_byte = "C";   6'd17: inq_byte = "D";   6'd18: inq_byte = "-";   6'd19: inq_byte = "R";
			6'd20: inq_byte = "O";   6'd21: inq_byte = "M";   6'd22: inq_byte = " ";   6'd23: inq_byte = "C";
			6'd24: inq_byte = "D";   6'd25: inq_byte = "U";   6'd26: inq_byte = "-";   6'd27: inq_byte = "8";
			6'd28: inq_byte = "0";   6'd29: inq_byte = "0";   6'd30: inq_byte = "4";   6'd31: inq_byte = " ";
			6'd32: inq_byte = "1";   6'd33: inq_byte = ".";   6'd34: inq_byte = "9";   6'd35: inq_byte = "a";
			6'd39: inq_byte = 8'hD0; 6'd40: inq_byte = 8'h90; 6'd41: inq_byte = 8'h27; 6'd42: inq_byte = 8'h3E;
			6'd43: inq_byte = 8'h01; 6'd44: inq_byte = 8'h04; 6'd45: inq_byte = 8'h91; 6'd47: inq_byte = 8'h18;
			6'd48: inq_byte = 8'h06; 6'd49: inq_byte = 8'hF0; 6'd50: inq_byte = 8'hFE;
			default: inq_byte = 8'h00;
		endcase
	endfunction
	localparam [8*22-1:0] APPLE = "APPLE COMPUTER, INC   ";

	// ---------------------------------------------------------------------
	// The cache: the host writes (FileRead), this module reads
	// ---------------------------------------------------------------------
	reg  [31:0]       cache_mem [0:(1 << BUF_AW) - 1];
	reg  [BUF_AW-1:0] b_addr;
	reg  [31:0]       b_rdata;
	reg  [31:0]       c_q;
	always @(posedge clk) begin
		if (buf_en && buf_we && !buf_addr[BUF_AW]) cache_mem[buf_addr[BUF_AW-1:0]] <= buf_wdata;
		c_q <= cache_mem[buf_addr[BUF_AW-1:0]];
	end
	always @(posedge clk) b_rdata <= cache_mem[b_addr];
	wire [31:0] b_le32 = host_le ? b_rdata : bswap32(b_rdata);   // file bytes 0..3, byte 0 low

	// the sector buffer: this module writes a block the drive sends, the host reads it (FileWrite)
	reg  [31:0] wbuf_mem [0:127];
	reg  [31:0] w_q;
	reg         wb_we;
	reg  [6:0]  wb_a;
	reg  [31:0] wb_d;
	reg         buf_hi;
	always @(posedge clk) begin
		if (wb_we) wbuf_mem[wb_a] <= wb_d;
		w_q    <= wbuf_mem[buf_addr[6:0]];
		buf_hi <= buf_addr[BUF_AW];
	end
	assign buf_rdata = buf_hi ? w_q : c_q;

	// the hard disk's image
	reg         hd_ok;
	reg  [40:0] hd_size;
	reg         dirty;                // written since the last FileFlush
	reg  [24:0] idle_cnt;
	reg  [31:0] wq;                   // a write's word, file byte 0 low
	// the floppy disk's image
	reg         fd_ok;
	reg  [40:0] fd_size;
	reg  [11:0] wi_last;              // a request's last word: 127, or 255 for two blocks
	// the acknowledges: hps_io's slots 0-5 and the floppy's (slot 6)
	reg  [6:0]  ack7;
	assign sd_ack = ack7[5:0];
	assign fd_ack = ack7[6];

	// ---------------------------------------------------------------------
	// The image: the track table (gb_cue) and how to read it
	// ---------------------------------------------------------------------
	reg         cd_ok;                // a usable image is selected
	reg  [2:0]  cd_file;              // the file the tracks are in
	reg  [31:0] cd_f0_size;           // its size
	reg  [31:0] cue_size, cue_off, cue_len;
	reg  [1:0]  cue_b0;
	reg  [BUF_AW-1:0] cw;
	reg  [31:0] cw_bytes;
	reg  [1:0]  cbj;
	reg         raw_sync;
	reg  [7:0]  raw_modeb;
	reg  [31:0] dv_q;
	reg  [12:0] dv_r;
	reg  [11:0] dv_d;
	reg  [5:0]  dv_n;
	reg  [6:0]  tk;                   // the table entry looked at
	reg         has_audio;
	reg  [31:0] last_secs = 32'd0;    // the last mount's size in 2048-byte sectors (the Main's last_sectors)

	reg         cue_clr, cue_in_v, cue_eof, cue_raw_v, cue_fin_v;
	reg  [7:0]  cue_in_b;
	reg  [2:0]  cue_raw_mode;
	wire        t_ok;
	wire [6:0]  t_n, t_dtrk;
	wire [2:0]  t_last_mode, t_dt_mode, t_mode;
	wire [23:0] t_dt_start, t_dt_end, t_dt_ff1, t_leadout;
	wire [23:0] t_start, t_end, t_synth;
	wire [15:0] t_pregap;

	gb_cue cue (
		.clk (clk), .clr (cue_clr),
		.in_v (cue_in_v), .in_b (cue_in_b), .in_eof (cue_eof),
		.raw_v (cue_raw_v), .raw_mode (cue_raw_mode),
		.fin_v (cue_fin_v), .fin_frames ((dv_q[31:24] != 8'd0) ? 24'hFF_FFFF : dv_q[23:0]),
		.ok (t_ok), .ntracks (t_n), .dtrk (t_dtrk), .last_mode (t_last_mode),
		.dt_mode (t_dt_mode), .dt_start (t_dt_start), .dt_end (t_dt_end), .dt_ff1 (t_dt_ff1),
		.leadout (t_leadout),
		.rd_k (tk), .rd_mode (t_mode), .rd_start (t_start), .rd_end (t_end),
		.rd_synth (t_synth), .rd_pregap (t_pregap)
	);

	wire [7:0]  t_ctrl   = (t_mode == M_AUDIO) ? 8'h10 : 8'h14;     // the entry's control/ADR
	wire [23:0] dt_secs  = t_dt_end - t_dt_start;
	wire [23:0] cd_secs  = (t_dtrk != 7'd0) ? dt_secs : t_leadout;  // what the drive reports
	wire [19:0] lead20   = cd_ok ? t_leadout[19:0] : 20'd0;          // the player's leadout
	wire [6:0]  toc_n    = (cd_ok && t_n != 7'd0) ? t_n : 7'd1;       // clamp_n / toc_n

	// ---------------------------------------------------------------------
	// The player (mac_cd_play)
	// ---------------------------------------------------------------------
	reg  [1:0]  pst;
	reg  [19:0] cur, stop, fetch;
	reg         scan, scan_dir;
	reg  [7:0]  ports [0:3];
	reg  [31:0] flush_gen;
	wire [7:0]  ast     = (pst == P_PLAY) ? 8'h00 : (pst == P_PAUSE) ? 8'h01 : (pst == P_END) ? 8'h03 : 8'h05;
	wire [7:0]  ast_std = (pst == P_PLAY) ? 8'h11 : (pst == P_PAUSE) ? 8'h12 : 8'h13;

	// ---------------------------------------------------------------------
	// MSF
	// ---------------------------------------------------------------------
	reg         msf_go;
	reg  [19:0] msf_v;
	wire        msf_done;
	wire [7:0]  msf_m, msf_s, msf_f;
	gb_msf msf (.clk (clk), .start (msf_go), .v (msf_v), .done (msf_done),
	            .m (msf_m), .s (msf_s), .f (msf_f));

	// ---------------------------------------------------------------------
	// The engine's state
	// ---------------------------------------------------------------------
	localparam [6:0]
		S_IDLE = 7'd0, S_DECODE = 7'd1, S_ENSURE = 7'd2, S_FETCHED = 7'd3, S_BASE = 7'd4, S_END = 7'd5,
		S_CC_ISSUE = 7'd6, S_CC_REQ = 7'd7, S_CC_WAIT = 7'd8, S_CC_DROP = 7'd9,
		// mount
		S_GS = 7'd10, S_GS_DONE = 7'd11, S_CUE_SZ = 7'd12, S_CUE_RD = 7'd13, S_CUE_GOT = 7'd14,
		S_CUE_W = 7'd15, S_CUE_W2 = 7'd16, S_CUE_W3 = 7'd17, S_CUE_B = 7'd18,
		S_CUE_END = 7'd19, S_CUE_END2 = 7'd20, S_CUE_END3 = 7'd21, S_CUE_END4 = 7'd22,
		S_BIN_SZ = 7'd23, S_RAW = 7'd24, S_RAW_GOT = 7'd25, S_RAW_W = 7'd26, S_RAW_W2 = 7'd27,
		S_RAW_W3 = 7'd28, S_RAW_SET = 7'd29, S_DIV_INIT = 7'd30, S_DIV = 7'd31, S_DIV_FIN = 7'd32,
		S_HA0 = 7'd33, S_HA = 7'd34, S_MOUNT = 7'd35, S_CUE_GAP = 7'd77, F_AOFF = 7'd78,
		H_GS_DONE = 7'd79, S_WB = 7'd80, S_FL_DONE = 7'd81, F_GS_DONE = 7'd82, H_WAIT = 7'd83,
		// data and zeros
		D_GO = 7'd36, D_W0 = 7'd37, D_W1 = 7'd38, D_W2 = 7'd39, D_B = 7'd40,
		// audio frames
		F_PLAY = 7'd41, F_CHK = 7'd42, F_SCAN = 7'd43, F_GO = 7'd44, F_W0 = 7'd45, F_W1 = 7'd46,
		F_W2 = 7'd47, F_MUL = 7'd48, F_MUL2 = 7'd49, F_B = 7'd50, F_PAD = 7'd51,
		// generated answers
		G_PRE0 = 7'd52, G_PRE1 = 7'd53, G_PRE2 = 7'd54, G_PRE3 = 7'd55,
		G_POS0 = 7'd56, G_POS1 = 7'd57, G_POS2 = 7'd58, G_POS3 = 7'd59, G_POS4 = 7'd60,
		E_D0 = 7'd61, E_D = 7'd62, E_T = 7'd63, E_M = 7'd64, E_O = 7'd65,
		// writes and the player's commands
		W_A = 7'd66, W_B = 7'd67, W_C = 7'd68,
		C_PRE = 7'd69, C_EXEC = 7'd70, C_TR1 = 7'd71, C_TR2 = 7'd72, C_TR3 = 7'd73, C_TR4 = 7'd74,
		C_FIN = 7'd75, C_APPLY = 7'd76;

	reg  [6:0]  st = S_IDLE;
	reg  [6:0]  cc_ret, q_ret;
	reg  [2:0]  slot;
	reg         is_write;
	reg  [31:0] lba;
	reg         mount_pending = 1'b0;
	reg  [25:0] mount_wait = 26'd0;      // the mount's delay, then a retry's
	reg  [2:0]  hd_try = 3'd0;           // the hard disk's FileGetSizes asked
	reg  [3:0]  wait_cnt;
	reg  [15:0] cnt_rd, cnt_cmd;
	reg  [7:0]  cnt_err;

	reg  [31:0] cc_status, cc_r1, cc_r2;
	wire        cc_ok = (cc_status == 32'd0);

	task automatic issue(input [15:0] op, input [31:0] p1, input [31:0] p2,
	                     input [31:0] p3, input [31:0] p4, input [31:0] p5, input [6:0] ret);
		cc_params <= {p5, p4, p3, p2, p1, {16'd0, op}};
		cc_ret    <= ret;
		st        <= S_CC_ISSUE;
	endtask

	// ---- the cache's runs, a way each ----
	reg  [1:0]  cache_valid;
	reg  [2:0]  cache_file [2];       // the file it holds
	reg  [40:0] cache_off [2];        // the file offset of its first byte
	reg  [15:0] cache_len [2];        // its bytes
	reg  [2:0]  q_file;               // a request: these bytes of this file
	reg  [40:0] q_off;
	reg  [13:0] q_need;
	reg         dz;                   // the request is answered with zeros
	reg  [BUF_AW-1:0] wbase;          // the request's first word in the cache
	reg  [15:0] avail;                // ... and the bytes the cache has from there
	wire        q_way     = q_file != FILE_HD[2:0];
	wire [41:0] q_end     = {1'b0, q_off} + {28'd0, q_need};
	wire [41:0] cache_end = {1'b0, cache_off[q_way]} + {26'd0, cache_len[q_way]};
	wire        cache_hit = cache_valid[q_way] && cache_file[q_way] == q_file && q_off >= cache_off[q_way] && q_end <= cache_end;
	wire [40:0] q_size    = (q_file == FILE_HD[2:0]) ? hd_size : (q_file == FILE_FD[2:0]) ? fd_size : {9'd0, cd_f0_size};
	wire [40:0] f_left    = q_size - q_off;
	wire [31:0] fetch_len = ((f_left > {9'd0, CACHE_BYTES}) ? CACHE_BYTES : f_left[31:0]) & ~32'd3;

	// ---- a data read: the sector's place in the file ----
	wire [31:0] cd_s     = {2'b00, lba[31:2]};                      // the data track's sector
	wire        data_in  = cd_ok && t_dtrk != 7'd0 && cd_s < {8'd0, dt_secs};
	wire [31:0] data_off = frame_off({8'd0, t_dt_ff1} + cd_s, t_dt_mode)
	                     + {27'd0, mode_uoff(t_dt_mode)} + {21'd0, lba[1:0], 9'd0};

	// ---- the transfer ----
	reg  [11:0] wi;                   // the word (data: 0-127, a frame: 0-587)
	reg  [1:0]  bj;                   // its byte
	reg  [31:0] q;                    // the word's bytes, byte 0 low
	reg  [9:0]  bi;                   // a byte counter (pad, writes)

	// ---- audio frames ----
	reg         have;
	reg  [19:0] flba;
	reg  [16:0] gl, gr;
	reg signed [33:0] pl, pr;
	wire signed [15:0] smp_l = q[15:0], smp_r = q[31:16];
	wire signed [15:0] sel_l = (ports[0] == 8'h01) ? smp_l : (ports[0] == 8'h02) ? smp_r : 16'sd0;
	wire signed [15:0] sel_r = (ports[2] == 8'h02) ? smp_r : (ports[2] == 8'h01) ? smp_l : 16'sd0;
	reg  [23:0] a_synth;              // the frame's track's synth (F_SCAN), then its offset (F_AOFF)
	wire [31:0] aud_off = frame_off({12'd0, flba} - {8'd0, a_synth}, M_AUDIO);

	// ---- commands for the player ----
	reg  [7:0]  w_op;                 // the command window's opcode
	reg         w_cmd;                // the write is to the command window
	reg  [7:0]  lst [0:23];           // the block's bytes 0-23 (a MODE SELECT's list)
	reg  [7:0]  cw8 [0:15];           // ... and 496-511 (the CDB)
	reg  [19:0] c_lba, c_std345, c_std678, c_bcd345, c_bcd567;
	reg  [7:0]  c_t;
	reg  [6:0]  tr_trk, tr_trk2;
	reg  [19:0] x_addr, x_next;
	reg  [19:0] t_addr;               // C_EXEC's working address (blocking)
	wire [1:0]  form = cw8[9][7:6];
	wire [7:0]  ms_bd = lst[3];
	wire [4:0]  ms_base = (ms_bd != 8'd0) ? 5'd12 : 5'd4;

	// ---- generated answers ----
	reg         g_blob, g_blk;
	reg  [7:0]  g_op, g_a, g_b;
	reg  [6:0]  g_n, g_nreal, g_w, g_soff;
	reg  [9:0]  g_dlen, g_flen, g_tot, c1_len, c1_base;
	reg  [7:0]  fctrl, lctrl;
	reg  [19:0] p_bs;                 // the playhead's track: its start, number, control
	reg  [6:0]  p_bt;
	reg  [7:0]  p_bc;
	reg  [7:0]  pa_m, pa_s, pa_f, pr_m, pr_s, pr_f;
	reg  [9:0]  gi;                   // the answer's byte
	// gi, worked out (E_D0)
	reg  [8:0]  x4;                   // gi - 4
	reg  [5:0]  x11_r;                // (gi - 4) / 11, the raw TOC's row
	reg  [3:0]  x11_j;                // ... and its byte
	reg  [9:0]  c1_addr;              // READ TOC (C1)'s byte of the table
	reg  [8:0]  t43_x;                // READ TOC (43)'s byte of the table, less 4
	// the byte's description (E_D)
	localparam [3:0] F_C = 4'd0, F_CTRL = 4'd1, F_M = 4'd2, F_S = 4'd3, F_F = 4'd4,
	                 F_BM = 4'd5, F_BS = 4'd6, F_BF = 4'd7,
	                 F_ST0 = 4'd8, F_ST1 = 4'd9, F_ST2 = 4'd10, F_PG0 = 4'd11, F_PG1 = 4'd12;
	reg  [6:0]  d_k;                  // the track
	reg  [2:0]  d_sel;                // MSF of: 1 its start, 2 its start + 150, 3 the leadout, 4 the leadout + 150
	reg  [3:0]  d_f;                  // the byte's form
	reg  [7:0]  d_c;                  // ... a constant
	reg  [7:0]  e_ctrl;
	reg  [23:0] e_start;
	reg  [15:0] e_pg;

	wire [31:0] last_secs_m1 = last_secs - 32'd1;
	wire [9:0]  c1_addr_kx   = (c1_addr - 10'd8) >> 2;
	wire [6:0]  c1_addr_k    = c1_addr_kx[6:0];
	wire [9:0]  c1_raw       = c1_base + gi;

	// ---------------------------------------------------------------------
	// The description of byte gi of the answer
	// ---------------------------------------------------------------------
	reg  [6:0]  n_k;
	reg  [2:0]  n_sel;
	reg  [3:0]  n_f;
	reg  [7:0]  n_c;
	reg  [9:0]  bj10;
	reg  [9:0]  be;
	reg  [6:0]  ka;
	reg  [5:0]  pg;
	reg  [9:0]  mlen;
	always @(*) begin
		n_k   = 7'd0;
		n_sel = 3'd0;
		n_f   = F_C;
		n_c   = 8'h00;
		bj10  = {g_blk, gi[8:0]};
		be    = bj10 - 10'd16;
		ka    = 7'd0;
		pg    = g_a[5:0];
		mlen  = (pg == 6'h30) ? 10'd36 : (pg == 6'h0E) ? 10'd28 : (pg == 6'h2A) ? 10'd38 : 10'd12;
		if (g_blob) begin
			// the TOC blob (mac_cd_build_blob)
			if (cd_ok) begin
				if (bj10 < 10'd16) begin
					case (bj10[3:0])
						4'd0:  n_c = "M";
						4'd1:  n_c = "C";
						4'd2:  n_c = "D";
						4'd3:  n_c = "A";
						4'd4:  n_c = 8'd2;
						4'd5:  n_c = 8'd1;
						4'd6:  n_c = {1'b0, g_n};
						4'd7:  n_c = {1'b0, t_dtrk};
						4'd8:  n_c = t_leadout[7:0];
						4'd9:  n_c = t_leadout[15:8];
						4'd10: n_c = t_leadout[23:16];
						4'd12: n_c = {6'd0, has_audio, t_dtrk != 7'd0};
						default: ;
					endcase
				end else if (be[9:3] < g_n) begin
					n_k = be[9:3];
					case (be[2:0])
						3'd0: n_f = F_CTRL;
						3'd2: n_f = F_ST0;
						3'd3: n_f = F_ST1;
						3'd4: n_f = F_ST2;
						3'd6: n_f = F_PG0;
						3'd7: n_f = F_PG1;
						default: ;
					endcase
				end
			end
		end else begin
			case (g_op)
			8'h12: if (gi < 10'd54) n_c = inq_byte(gi[5:0]);
			8'h1A: begin
				// MODE SENSE (mac_cd_resp_mode_sense): the block descriptor, then the page
				case (gi)
					10'd0:  n_c = mlen[7:0] - 8'd1;
					10'd2:  n_c = 8'h80;
					10'd3:  n_c = 8'd8;
					10'd5:  n_c = last_secs_m1[23:16];
					10'd6:  n_c = last_secs_m1[15:8];
					10'd7:  n_c = last_secs_m1[7:0];
					10'd10: n_c = 8'h08;
					default: ;
				endcase
				if (pg == 6'h30) begin
					if (gi == 10'd12) n_c = 8'h30;
					if (gi >= 10'd14 && gi < 10'd36) n_c = APPLE[8 * (10'd35 - gi) +: 8];
				end else if (pg == 6'h0E) begin
					case (gi)
						10'd12: n_c = 8'h0E;
						10'd13: n_c = 8'h0E;
						10'd14: n_c = 8'h04;
						10'd18: n_c = 8'd75;
						10'd19: n_c = 8'd75;
						10'd20: n_c = ports[0];
						10'd21: n_c = ports[1];
						10'd22: n_c = ports[2];
						10'd23: n_c = ports[3];
						default: ;
					endcase
				end else if (pg == 6'h2A) begin
					case (gi)
						10'd12: n_c = 8'h2A;
						10'd13: n_c = 8'h18;
						10'd16: n_c = 8'h71;
						10'd18: n_c = 8'h28;
						10'd19: n_c = 8'h03;
						10'd22: n_c = 8'h01;
						default: ;
					endcase
				end
			end
			8'hC1: if (cd_ok && gi < c1_len) begin
				// Apple's READ TOC (mac_cd_resp_toc_c1): the 404-byte table from c1_base
				if (c1_addr < 10'd8) begin
					case (c1_addr[2:0])
						3'd0: n_c = 8'h01;
						3'd1: n_c = bcd({1'b0, g_n});
						3'd4: begin n_sel = 3'd3; n_f = F_BM; end
						3'd5: begin n_sel = 3'd3; n_f = F_BS; end
						3'd6: begin n_sel = 3'd3; n_f = F_BF; end
						default: ;
					endcase
				end else begin
					ka  = c1_addr_k;
					n_k = (ka < g_n) ? ka : g_n - 7'd1;
					case (c1_addr[1:0])
						2'd0: n_f = F_CTRL;
						2'd1: begin n_sel = 3'd1; n_f = F_BM; end
						2'd2: begin n_sel = 3'd1; n_f = F_BS; end
						default: begin n_sel = 3'd1; n_f = F_BF; end
					endcase
				end
			end
			8'h43: if (cd_ok) begin
				// READ TOC (mac_cd_resp_toc_43)
				case (g_a[7:6])
				2'd2: if (gi < g_dlen + 10'd2) begin             // raw: A0, A1, A2, then the tracks
					case (gi)
						10'd0: n_c = {6'd0, g_dlen[9:8]};
						10'd1: n_c = g_dlen[7:0];
						10'd2: n_c = 8'h01;
						10'd3: n_c = 8'h01;
						default: begin
							if (x11_j == 4'd0) n_c = 8'h01;
							if (x11_j == 4'd1) n_c = fctrl;
							if (x11_r == 6'd0) begin
								if (x11_j == 4'd3) n_c = 8'hA0;
								if (x11_j == 4'd8) n_c = 8'h01;
							end else if (x11_r == 6'd1) begin
								if (x11_j == 4'd3) n_c = 8'hA1;
								if (x11_j == 4'd8) n_c = bcd({1'b0, g_w});
							end else if (x11_r == 6'd2) begin
								if (x11_j == 4'd3) n_c = 8'hA2;
								if (x11_j == 4'd8)  begin n_sel = 3'd4; n_f = F_BM; end
								if (x11_j == 4'd9)  begin n_sel = 3'd4; n_f = F_BS; end
								if (x11_j == 4'd10) begin n_sel = 3'd4; n_f = F_BF; end
							end else begin
								n_k = {1'b0, x11_r} - 7'd3;
								if (x11_j == 4'd1) n_f = F_CTRL;
								if (x11_j == 4'd3) n_c = {1'b0, n_k} + 8'd1;
								if (x11_j == 4'd8)  begin n_sel = 3'd2; n_f = F_BM; end
								if (x11_j == 4'd9)  begin n_sel = 3'd2; n_f = F_BS; end
								if (x11_j == 4'd10) begin n_sel = 3'd2; n_f = F_BF; end
							end
						end
					endcase
				end
				2'd1: begin                                       // the session: table 2's last 12 bytes
					case (gi)
						10'd1:  n_c = 8'h0A;
						10'd2:  n_c = 8'h01;
						10'd3:  n_c = 8'h01;
						10'd5:  n_c = fctrl;
						10'd6:  n_c = 8'h01;
						10'd9:  begin n_sel = 3'd2; n_f = F_M; end
						10'd10: begin n_sel = 3'd2; n_f = F_S; end
						10'd11: begin n_sel = 3'd2; n_f = F_F; end
						default: ;
					endcase
				end
				default: begin                                    // the tracks from soff, then the leadout
					case (gi)
						10'd0: n_c = {6'd0, g_flen[9:8]};
						10'd1: n_c = g_flen[7:0];
						10'd2: n_c = 8'h01;
						10'd3: n_c = {1'b0, g_n};
						default: if (gi < g_tot) begin
							if (t43_x[8:3] < {1'b0, g_nreal[5:0]}) begin
								n_k = {1'b0, t43_x[8:3]};
								case (t43_x[2:0])
									3'd1: n_f = F_CTRL;
									3'd2: n_c = {2'd0, t43_x[8:3]} + 8'd1;
									3'd5: begin n_sel = 3'd2; n_f = F_M; end
									3'd6: begin n_sel = 3'd2; n_f = F_S; end
									3'd7: begin n_sel = 3'd2; n_f = F_F; end
									default: ;
								endcase
							end else if (t43_x[8:3] == {1'b0, g_nreal[5:0]}) begin
								case (t43_x[2:0])
									3'd1: n_c = lctrl;
									3'd2: n_c = 8'hAA;
									3'd5: begin n_sel = 3'd4; n_f = F_M; end
									3'd6: begin n_sel = 3'd4; n_f = F_S; end
									3'd7: begin n_sel = 3'd4; n_f = F_F; end
									default: ;
								endcase
							end
						end
					endcase
				end
				endcase
			end
			8'h42: begin
				// READ SUB-CHANNEL (mac_cd_resp_subch)
				if (gi == 10'd1) n_c = ast_std;
				if (g_a == 8'h02 || g_a == 8'h03) begin
					if (gi == 10'd3) n_c = 8'd20;
					if (gi == 10'd4) n_c = g_a;
					if (gi == 10'd6 && g_a == 8'h03) n_c = g_b;
				end else begin
					case (gi)
						10'd3:  n_c = 8'd12;
						10'd4:  n_c = 8'h01;
						10'd5:  n_c = p_bc;
						10'd6:  n_c = {1'b0, p_bt} + 8'd1;
						10'd7:  n_c = 8'h01;
						10'd9:  n_c = pa_m;
						10'd10: n_c = pa_s;
						10'd11: n_c = pa_f;
						10'd13: n_c = pr_m;
						10'd14: n_c = pr_s;
						10'd15: n_c = pr_f;
						default: ;
					endcase
				end
			end
			8'hC2: begin
				// READ Q SUBCODE (mac_cd_resp_subq)
				case (gi)
					10'd0: n_c = p_bc;
					10'd1: n_c = bcd({1'b0, p_bt} + 8'd1);
					10'd2: n_c = 8'h01;
					10'd3: n_c = bcd(pr_m);
					10'd4: n_c = bcd(pr_s);
					10'd5: n_c = bcd(pr_f);
					10'd6: n_c = bcd(pa_m);
					10'd7: n_c = bcd(pa_s);
					10'd8: n_c = bcd(pa_f);
					default: ;
				endcase
			end
			8'hCC: begin
				// AUDIO STATUS (mac_cd_resp_astat)
				case (gi)
					10'd0: n_c = (g_a == 8'h01) ? 8'hFF : ast;
					10'd1: n_c = (g_a == 8'h01) ? 8'hFF : 8'h00;
					10'd2: n_c = p_bc;
					10'd3: n_c = bcd(pa_m);
					10'd4: n_c = bcd(pa_s);
					10'd5: n_c = bcd(pa_f);
					default: ;
				endcase
			end
			default: ;
			endcase
		end
	end

	// the MSF's input for a description
	wire [19:0] sel_v = (d_sel == 3'd1) ? t_start[19:0] :
	                    (d_sel == 3'd2) ? t_start[19:0] + 20'd150 :
	                    (d_sel == 3'd3) ? t_leadout[19:0] : t_leadout[19:0] + 20'd150;

	// the byte, from its description
	reg  [7:0] e_byte;
	always @(*) begin
		case (d_f)
			F_CTRL:  e_byte = e_ctrl;
			F_M:     e_byte = msf_m;
			F_S:     e_byte = msf_s;
			F_F:     e_byte = msf_f;
			F_BM:    e_byte = bcd(msf_m);
			F_BS:    e_byte = bcd(msf_s);
			F_BF:    e_byte = bcd(msf_f);
			F_ST0:   e_byte = e_start[7:0];
			F_ST1:   e_byte = e_start[15:8];
			F_ST2:   e_byte = e_start[23:16];
			F_PG0:   e_byte = e_pg[7:0];
			F_PG1:   e_byte = e_pg[15:8];
			default: e_byte = d_c;
		endcase
	end

	// ---------------------------------------------------------------------
	// The engine
	// ---------------------------------------------------------------------
	reg  [2:0] pick;
	reg        pick_v;
	integer k;
	always @(*) begin
		pick_v = 1'b0;
		pick   = 3'd0;
		for (k = 5; k >= 0; k = k - 1)
			if (sd_rd[k] || sd_wr[k]) begin pick_v = 1'b1; pick = k[2:0]; end
		if (!pick_v && fd_rd) begin pick_v = 1'b1; pick = 3'd6; end
	end

	integer i;
	always @(posedge clk) begin
		if (reset) begin
			st            <= S_IDLE;
			ack7          <= 7'd0;
			fd_mounted    <= 1'b0;
			fd_ok         <= 1'b0;
			fd_size       <= 41'd0;
			sd_buff_addr  <= 14'd0;
			sd_buff_wr    <= 1'b0;
			img_mounted   <= 6'd0;
			img_size      <= 64'd0;
			img_readonly  <= 1'b0;
			mount_pending <= 1'b0;
			cc_request    <= 1'b0;
			cc_load       <= 1'b0;
			cd_ok         <= 1'b0;
			cd_file       <= 3'd0;
			cd_f0_size    <= 32'd0;
			has_audio     <= 1'b0;
			cue_clr       <= 1'b0;
			cue_in_v      <= 1'b0;
			cue_eof       <= 1'b0;
			cue_raw_v     <= 1'b0;
			cue_fin_v     <= 1'b0;
			cache_valid   <= 2'b00;
			hd_ok         <= 1'b0;
			hd_size       <= 41'd0;
			dirty         <= 1'b0;
			idle_cnt      <= 25'd0;
			wb_we         <= 1'b0;
			msf_go        <= 1'b0;
			tk            <= 7'd0;
			cnt_rd        <= 16'd0;
			cnt_cmd       <= 16'd0;
			cnt_err       <= 8'd0;
			// the player, as mac_cd_play_init
			pst           <= P_IDLE;
			cur           <= 20'd0;
			stop          <= 20'd0;
			fetch         <= 20'd0;
			scan          <= 1'b0;
			scan_dir      <= 1'b0;
			ports[0]      <= 8'h01;
			ports[1]      <= 8'hFF;
			ports[2]      <= 8'h02;
			ports[3]      <= 8'hFF;
			flush_gen     <= 32'd0;
		end else begin
			img_mounted <= 6'd0;
			fd_mounted  <= 1'b0;
			sd_buff_wr  <= 1'b0;
			cc_load     <= 1'b0;
			wb_we       <= 1'b0;
			cue_clr     <= 1'b0;
			cue_in_v    <= 1'b0;
			cue_eof     <= 1'b0;
			cue_raw_v   <= 1'b0;
			cue_fin_v   <= 1'b0;
			msf_go      <= 1'b0;
			if (mount_wait != 26'd0) mount_wait <= mount_wait - 26'd1;
			if (mount_req) begin
				mount_pending <= 1'b1;
				mount_wait    <= 26'(MOUNT_DELAY);
			end

			case (st)
			S_IDLE: begin
				if (mount_pending && mount_wait == 26'd0 && !mount_req) begin
					mount_pending <= 1'b0;
					hd_try        <= 3'd1;
					cache_valid   <= 2'b00;
					cd_ok         <= 1'b0;
					has_audio     <= 1'b0;
					cue_clr       <= 1'b1;
					hd_ok         <= 1'b0;
					issue(OP_FILE_GET_SIZE, FILE_HD, 0, 0, 0, 0, H_GS_DONE);
				end else if (pick_v) begin
					slot     <= pick;
					is_write <= (pick == 3'd6) ? 1'b0 : !sd_rd[pick];
					lba      <= (pick == 3'd6) ? fd_lba : sd_lba;
					idle_cnt <= 25'd0;
					st       <= S_DECODE;
				end else if (dirty) begin
					// the disk quiet for a while: its writes made safe on the card
					if (idle_cnt == 25'(FLUSH_IDLE)) begin
						idle_cnt <= 25'd0;
						dirty    <= 1'b0;
						issue(OP_FILE_FLUSH, FILE_HD, 0, 0, 0, 0, S_FL_DONE);
					end else
						idle_cnt <= idle_cnt + 25'd1;
				end
			end

			// =============================================================
			// A request
			// =============================================================
			S_DECODE: begin
				dz <= 1'b0;
				wi <= 12'd0;
				wi_last <= 12'd127;
				bj <= 2'd0;
				bi <= 10'd0;
				gi <= 10'd0;
				cnt_rd <= cnt_rd + 16'd1;
				if (is_write) begin
					wq           <= 32'd0;
					w_cmd        <= slot == 3'd4 && lba[31:24] == 8'h7D;
					w_op         <= lba[23:16];
					ack7[slot] <= 1'b1;
					st           <= W_A;
				end else if (slot == 3'd6) begin
					// the floppy: one block, or two (a DiskCopy image's sector), through the cache
					wi_last <= (fd_blk_cnt != 6'd0) ? 12'd255 : 12'd127;
					if (fd_ok && {lba, 9'd0} < fd_size) begin
						q_file <= FILE_FD[2:0];
						q_off  <= {lba, 9'd0};
						q_need <= (fd_blk_cnt != 6'd0) ? 14'd1024 : 14'd512;
						q_ret  <= D_GO;
						st     <= S_ENSURE;
					end else begin
						dz <= 1'b1;
						st <= D_GO;
					end
				end else if (slot == 3'd0) begin
					// the hard disk: one block, through the cache
					if (hd_ok && {lba, 9'd0} < hd_size) begin
						q_file <= FILE_HD[2:0];
						q_off  <= {lba, 9'd0};
						q_need <= 14'd512;
						q_ret  <= D_GO;
						st     <= S_ENSURE;
					end else begin
						dz <= 1'b1;
						st <= D_GO;
					end
				end else if (slot != 3'd4) begin
					dz <= 1'b1;
					st <= D_GO;
				end else if (lba[31:24] == 8'h7E) begin
					g_blob <= 1'b0;
					g_op   <= lba[23:16];
					g_a    <= lba[15:8];
					g_b    <= lba[7:0];
					st     <= G_PRE0;
				end else if (lba == 32'h7C00_0000) begin
					st <= F_PLAY;
				end else if (lba[31:1] == 31'h3FFF_8000) begin
					g_blob <= 1'b1;
					g_blk  <= lba[0];
					g_op   <= 8'h00;
					st     <= G_PRE0;
				end else if (lba[31:30] == 2'b00 && data_in) begin
					q_file <= cd_file;
					q_off  <= {9'd0, data_off};
					q_need <= 14'd512;
					q_ret  <= D_GO;
					st     <= S_ENSURE;
				end else begin
					dz <= 1'b1;                    // past the data, or another window
					st <= D_GO;
				end
			end

			// ---- the bytes q_off .. q_off + q_need into the cache ----
			S_ENSURE: begin
				if (cache_hit)
					st <= S_BASE;
				else if (q_off >= q_size || fetch_len == 32'd0) begin
					dz <= 1'b1;
					st <= q_ret;
				end else begin
					cache_valid[q_way] <= 1'b0;
					issue(OP_FILE_READ, {29'd0, q_file}, q_way ? BUF_HOST + WAY_BYTES : BUF_HOST,
					      q_off[31:0], {23'd0, q_off[40:32]}, fetch_len, S_FETCHED);
				end
			end
			S_FETCHED: begin
				if (cc_ok && cc_r1 != 32'd0) begin
					cache_valid[q_way] <= 1'b1;
					cache_file[q_way]  <= q_file;
					cache_off[q_way]   <= q_off;
					cache_len[q_way]   <= (cc_r1 > CACHE_BYTES) ? CACHE_BYTES[15:0] : cc_r1[15:0];
					st          <= S_BASE;
				end else begin
					cnt_err <= cnt_err + 8'd1;
					dz      <= 1'b1;
					st      <= q_ret;
				end
			end
			S_BASE: begin
				wbase <= {q_way, (BUF_AW-1)'((q_off - cache_off[q_way]) >> 2)};
				avail <= 16'(cache_end - {1'b0, q_off});
				st    <= q_ret;
			end

			// ---- data (or zeros): 128 words ----
			D_GO: begin
				ack7[slot] <= 1'b1;
				st           <= D_W0;
			end
			D_W0: begin
				if (dz || {wi, 2'b00} >= avail) begin
					q  <= 32'd0;
					st <= D_B;
				end else begin
					b_addr <= wbase + BUF_AW'(wi);
					st     <= D_W1;
				end
			end
			D_W1: st <= D_W2;                  // the block RAM takes b_addr
			D_W2: begin q <= b_le32; st <= D_B; end
			D_B: begin
				sd_buff_addr <= {wi, bj};
				sd_buff_dout <= q[{bj, 3'b000} +: 8];
				sd_buff_wr   <= 1'b1;
				bj           <= bj + 2'd1;
				if (bj == 2'd3) begin
					wi <= wi + 12'd1;
					st <= (wi == wi_last) ? S_END : D_W0;
				end
			end

			S_END: begin
				ack7     <= 7'd0;
				wait_cnt <= wait_cnt + 4'd1;
				// a few clocks so the drive sees the ack go before its next request is looked at
				if (wait_cnt == 4'd7)
					st <= (is_write && w_cmd) ? C_PRE :
					      (is_write && slot == 3'd0 && hd_ok && {lba, 9'd0} < hd_size) ? S_WB : S_IDLE;
			end

			// =============================================================
			// The next audio frame (mac_cd_play_frame, then the frame window)
			// =============================================================
			F_PLAY: begin
				have <= 1'b0;
				gl   <= vol_gain(ports[1]);
				gr   <= vol_gain(ports[3]);
				if (pst == P_PLAY && cd_ok && fetch < stop) begin
					have  <= 1'b1;
					flba  <= fetch;
					fetch <= fetch + 20'd1;
					if (scan && scan_dir)
						cur <= (cur > 20'd8) ? cur - 20'd8 : 20'd0;
					else if ({1'b0, cur} + (scan ? 21'd8 : 21'd1) >= {1'b0, stop}) begin
						cur  <= stop;
						pst  <= P_END;
						scan <= 1'b0;
					end else
						cur <= cur + (scan ? 20'd8 : 20'd1);
				end
				tk <= 7'd0;
				st <= F_CHK;
			end
			F_CHK: begin
				if (!have) begin dz <= 1'b1; st <= F_GO; end
				else st <= F_SCAN;
			end
			F_SCAN: begin
				// the audio track the frame is in (audio_frame)
				if (tk < t_n && t_mode == M_AUDIO && {4'd0, flba} >= t_start && {4'd0, flba} < t_end) begin
					a_synth <= t_synth;
					st      <= F_AOFF;
				end else if (tk + 7'd1 >= t_n) begin
					dz <= 1'b1;                    // not in an audio track: silence
					st <= F_GO;
				end else
					tk <= tk + 7'd1;
			end
			F_AOFF: begin
				q_file <= cd_file;
				q_off  <= {9'd0, aud_off};
				q_need <= 14'd2352;
				q_ret  <= F_GO;
				st     <= S_ENSURE;
			end
			F_GO: begin
				ack7[4] <= 1'b1;
				st        <= F_W0;
			end
			F_W0: begin
				if (dz || {wi, 2'b00} >= avail) begin
					q  <= 32'd0;
					st <= F_MUL;
				end else begin
					b_addr <= wbase + BUF_AW'(wi);
					st     <= F_W1;
				end
			end
			F_W1: st <= F_W2;
			F_W2: begin q <= b_le32; st <= F_MUL; end
			F_MUL: begin
				// mac_cd_play_scale: the channels routed, then the volume
				pl <= sel_l * $signed({1'b0, gl});
				pr <= sel_r * $signed({1'b0, gr});
				st <= F_MUL2;
			end
			F_MUL2: begin
				q  <= {pr[30:15], pl[30:15]};
				st <= F_B;
			end
			F_B: begin
				sd_buff_addr <= {wi, bj};
				sd_buff_dout <= q[{bj, 3'b000} +: 8];
				sd_buff_wr   <= 1'b1;
				bj           <= bj + 2'd1;
				if (bj == 2'd3) begin
					if (wi == 12'd587) st <= F_PAD;
					else begin wi <= wi + 12'd1; st <= F_W0; end
				end
			end
			F_PAD: begin
				// 2352: the state, 2353: have, 2354-2357: the flush count
				sd_buff_addr <= 14'd2352 + {4'd0, bi};
				sd_buff_wr   <= 1'b1;
				case (bi[2:0])
					3'd0:    sd_buff_dout <= ast;
					3'd1:    sd_buff_dout <= {7'd0, have};
					3'd2:    sd_buff_dout <= flush_gen[7:0];
					3'd3:    sd_buff_dout <= flush_gen[15:8];
					3'd4:    sd_buff_dout <= flush_gen[23:16];
					default: sd_buff_dout <= flush_gen[31:24];
				endcase
				bi <= bi + 10'd1;
				if (bi == 10'd5) st <= S_END;
			end

			// =============================================================
			// A generated answer: its constants, the playhead, the bytes
			// =============================================================
			G_PRE0: begin
				ack7[4] <= 1'b1;
				g_n       <= toc_n;
				tk        <= 7'd0;
				st        <= G_PRE1;
			end
			G_PRE1: begin
				fctrl   <= t_ctrl;                 // track 1's
				g_nreal <= (g_n > 7'd60) ? 7'd60 : g_n;
				g_w     <= (g_n > 7'd41) ? 7'd41 : g_n;
				st      <= G_PRE2;
			end
			G_PRE2: begin
				tk     <= g_nreal - 7'd1;
				g_dlen <= ({3'd0, g_w} + 10'd3) * 10'd11 + 10'd2;
				g_soff <= (g_b == 8'h00 || g_b == 8'h01) ? 7'd0 :
				          (g_b == 8'hAA || g_b > {1'b0, g_nreal}) ? g_nreal : g_b[6:0] - 7'd1;
				c1_len <= g_a[7] ? 10'd400 : 10'd4;
				begin : c1b
					reg [7:0] trk;
					reg [6:0] k0;
					trk = bcd2bin(g_b);
					k0  = (trk == 8'd0) ? 7'd0 : (trk > 8'd99) ? 7'd98 : trk[6:0] - 7'd1;
					c1_base <= (g_a[7:6] == 2'd1) ? 10'd4 :
					           (g_a[7:6] == 2'd2) ? 10'd8 + {1'b0, k0, 2'b00} : 10'd0;
				end
				st <= G_PRE3;
			end
			G_PRE3: begin
				lctrl  <= t_ctrl;                  // track nreal's
				g_flen <= ({3'd0, g_nreal} - {3'd0, g_soff} + 10'd1) * 10'd8 + 10'd2;
				g_tot  <= ({3'd0, g_nreal} - {3'd0, g_soff} + 10'd1) * 10'd8 + 10'd4;
				st     <= (!g_blob && (g_op == 8'h42 || g_op == 8'hC2 || g_op == 8'hCC)) ? G_POS0 : E_D0;
			end
			// ---- the playhead (mac_cd_play_pos) ----
			G_POS0: begin
				tk   <= 7'd0;
				p_bs <= 20'd0;
				p_bt <= 7'd0;
				p_bc <= 8'h14;
				st   <= cd_ok ? G_POS1 : G_POS2;
			end
			G_POS1: begin
				if (t_start[19:0] <= cur) begin
					p_bs <= t_start[19:0];
					p_bt <= tk;
					p_bc <= t_ctrl;
				end
				if (tk + 7'd1 >= g_n) st <= G_POS2;
				else tk <= tk + 7'd1;
			end
			G_POS2: begin
				msf_v  <= cur;
				msf_go <= 1'b1;
				st     <= G_POS3;
			end
			G_POS3: if (msf_done) begin
				pa_m   <= msf_m;
				pa_s   <= msf_s;
				pa_f   <= msf_f;
				msf_v  <= cur - p_bs;
				msf_go <= 1'b1;
				st     <= G_POS4;
			end
			G_POS4: if (msf_done) begin
				pr_m <= msf_m;
				pr_s <= msf_s;
				pr_f <= msf_f;
				st   <= E_D0;
			end
			// ---- each byte: worked out, described, the table read, the MSF, sent ----
			E_D0: begin
				x4      <= gi[8:0] - 9'd4;
				x11_r   <= 6'((({9'd0, gi[8:0] - 9'd4}) * 18'd373) >> 12);
				c1_addr <= (c1_raw < 10'd404) ? c1_raw : 10'd400 + {8'd0, c1_raw[1:0]};
				t43_x   <= {g_soff[5:0], 3'b000} + gi[8:0] - 9'd4;
				st      <= E_D;
			end
			E_D: begin
				d_k   <= n_k;
				d_sel <= n_sel;
				d_f   <= n_f;
				d_c   <= n_c;
				tk    <= n_k;
				st    <= E_T;
			end
			E_T: begin
				e_ctrl  <= t_ctrl;
				e_start <= t_start;
				e_pg    <= t_pregap;
				if (d_sel != 3'd0) begin
					msf_v  <= sel_v;
					msf_go <= 1'b1;
					st     <= E_M;
				end else
					st <= E_O;
			end
			E_M: if (msf_done) st <= E_O;
			E_O: begin
				sd_buff_addr <= {4'd0, gi};
				sd_buff_dout <= e_byte;
				sd_buff_wr   <= 1'b1;
				gi           <= gi + 10'd1;
				st           <= (gi == 10'd511) ? S_END : E_D0;
			end

			// =============================================================
			// A write: the command window's bytes kept, anything else dropped
			// =============================================================
			W_A: begin
				sd_buff_addr <= {4'd0, bi};
				st           <= W_B;
			end
			W_B: st <= W_C;                    // the drive's sd_buff_din follows the address a clock later
			W_C: begin
				if (bi < 10'd24) lst[bi[4:0]] <= sd_buff_din;
				if (bi >= 10'd496) cw8[bi[3:0]] <= sd_buff_din;
				// the disk's block into the sector buffer, a word at a time, in the host's packing
				wq[{bi[1:0], 3'b000} +: 8] <= sd_buff_din;
				if (bi[1:0] == 2'd3) begin
					wb_we <= 1'b1;
					wb_a  <= bi[8:2];
					wb_d  <= host_le ? {sd_buff_din, wq[23:0]} : bswap32({sd_buff_din, wq[23:0]});
				end
				bi <= bi + 10'd1;
				st <= (bi == 10'd511) ? S_END : W_A;
			end

			// =============================================================
			// The player's commands (mac_cdrom_command, mac_cd_play_command)
			// =============================================================
			C_PRE: begin
				c_lba    <= (cw8[2] != 8'd0 || cw8[3][7:4] != 4'd0) ? 20'hFFFFF : {cw8[3][3:0], cw8[4], cw8[5]};
				c_std345 <= msf_std(cw8[3], cw8[4], cw8[5]);
				c_std678 <= msf_std(cw8[6], cw8[7], cw8[8]);
				c_bcd345 <= msf_bcd(cw8[3], cw8[4], cw8[5]);
				c_bcd567 <= msf_bcd(cw8[5], cw8[6], cw8[7]);
				c_t      <= bcd2bin(cw8[5]);
				g_n      <= toc_n;
				cnt_cmd  <= cnt_cmd + 16'd1;
				st       <= C_EXEC;
			end
			C_EXEC: begin
				st <= S_IDLE;
				case (w_op)
				8'hFF: begin
					pst <= P_IDLE; cur <= 20'd0; stop <= 20'd0; fetch <= 20'd0;
					scan <= 1'b0; scan_dir <= 1'b0; flush_gen <= 32'd0;
					ports[0] <= 8'h01; ports[1] <= 8'hFF; ports[2] <= 8'h02; ports[3] <= 8'hFF;
				end
				8'hFE, 8'h1B, 8'hC0: begin
					if (pst != P_IDLE) begin pst <= P_IDLE; scan <= 1'b0; end
				end
				8'h15: begin
					// MODE SELECT: the audio control page's ports (mode_select)
					if (cw8[4] >= 8'd4 &&
					    (ms_bd == 8'd0 || ({1'b0, ms_bd} + 9'd4 <= {1'b0, cw8[4]} && lst[10] == 8'h08 && lst[11] == 8'h00)) &&
					    {3'd0, ms_base} + 8'd2 <= cw8[4] && lst[ms_base] == 8'h0E) begin
						ports[0] <= lst[ms_base + 5'd8];
						ports[1] <= lst[ms_base + 5'd9];
						ports[2] <= lst[ms_base + 5'd10];
						ports[3] <= lst[ms_base + 5'd11];
					end
				end
				8'h1E, 8'hBB, 8'hCE: ;
				default: begin
					if (cw8[0] != 8'hCD) scan <= 1'b0;
					case (cw8[0])
					8'hCA: begin
						if (cw8[1] == 8'h10) begin if (pst == P_PLAY) pst <= P_PAUSE; end
						else if (pst == P_PAUSE) pst <= P_PLAY;
					end
					8'hCD: begin
						t_addr     = (form == 2'd0) ? c_lba : (form == 2'd1) ? c_std345 : cur;
						cur       <= t_addr;
						fetch     <= t_addr;
						flush_gen <= flush_gen + 32'd1;
						scan      <= 1'b1;
						scan_dir  <= cw8[1][4];
						if (!cw8[1][4] && stop <= t_addr) stop <= lead20;
						pst       <= P_PLAY;
					end
					8'hC8, 8'hC9, 8'hCB: begin
						if (form == 2'd1) begin
							x_addr <= (cw8[0] == 8'hC9) ? c_bcd345 : c_bcd567;
							x_next <= 20'd0;
							st     <= C_FIN;
						end else if (form == 2'd2) begin
							if (c_t == 8'd0) begin
								if (cw8[0] != 8'hCB) pst <= P_IDLE;
							end else begin
								tr_trk  <= (c_t <= 8'd99) ? c_t[6:0] - 7'd1 : 7'd98;
								tr_trk2 <= (c_t < 8'd99) ? c_t[6:0] : 7'd99;
								st      <= C_TR1;
							end
						end else begin
							x_addr <= c_lba;
							x_next <= 20'd0;
							st     <= C_FIN;
						end
					end
					8'h47: begin
						x_addr <= (cw8[3] == 8'hFF && cw8[4] == 8'hFF && cw8[5] == 8'hFF) ? cur : c_std345;
						x_next <= c_std678;
						st     <= C_APPLY;
					end
					8'h48: begin
						if (cw8[4] == 8'd0) pst <= P_IDLE;
						else begin
							tr_trk  <= (cw8[4] <= 8'd99) ? cw8[4][6:0] - 7'd1 : 7'd98;
							tr_trk2 <= (cw8[7] < 8'd99) ? cw8[7][6:0] : 7'd99;
							st      <= C_TR1;
						end
					end
					8'h45, 8'hA5: begin
						t_addr  = (cw8[2] == 8'hFF && cw8[3] == 8'hFF && cw8[4] == 8'hFF && cw8[5] == 8'hFF) ? cur : c_lba;
						x_addr <= t_addr;
						x_next <= t_addr + ((cw8[0] == 8'h45) ? {4'd0, cw8[7], cw8[8]} : {cw8[7][3:0], cw8[8], cw8[9]});
						st     <= C_APPLY;
					end
					8'h4B: begin
						if (cw8[8][0]) begin if (pst == P_PAUSE) pst <= P_PLAY; end
						else if (pst == P_PLAY) pst <= P_PAUSE;
					end
					8'h4E, 8'h01, 8'h0B, 8'h2B: pst <= P_IDLE;
					default: ;
					endcase
				end
				endcase
			end
			// ---- track_range: the track's start and the next one's (or the leadout) ----
			C_TR1: begin
				tk <= (tr_trk < g_n) ? tr_trk : g_n - 7'd1;
				st <= C_TR2;
			end
			C_TR2: begin
				x_addr <= cd_ok ? t_start[19:0] : 20'd0;
				if (tr_trk2 >= g_n) begin
					x_next <= lead20;
					st     <= C_TR4;
				end else begin
					tk <= tr_trk2;
					st <= C_TR3;
				end
			end
			C_TR3: begin
				x_next <= cd_ok ? t_start[19:0] : 20'd0;
				st     <= C_TR4;
			end
			C_TR4: st <= (cw8[0] == 8'h48) ? C_APPLY : C_FIN;
			// ---- C8, C9, CB once the addresses are known ----
			C_FIN: begin
				st <= S_IDLE;
				case (cw8[0])
				8'hCB: begin
					stop <= (form == 2'd2) ? x_next : x_addr;
					if ((pst == P_PLAY || pst == P_PAUSE) && cur >= ((form == 2'd2) ? x_next : x_addr)) pst <= P_IDLE;
				end
				8'hC9: begin
					if (cw8[1][4]) begin
						stop <= x_addr;
						if (cur < x_addr) pst <= P_PLAY;
					end else begin
						cur       <= x_addr;
						fetch     <= x_addr;
						flush_gen <= flush_gen + 32'd1;
						pst       <= P_PLAY;
						if (form == 2'd2 || stop <= x_addr) stop <= lead20;
					end
				end
				default: begin                     // C8
					cur       <= x_addr;
					fetch     <= x_addr;
					flush_gen <= flush_gen + 32'd1;
					if (form == 2'd2) stop <= x_next;
					else if (stop <= x_addr) stop <= lead20;
					pst <= cw8[1][4] ? P_PLAY : P_PAUSE;
				end
				endcase
			end
			// ---- apply_range ----
			C_APPLY: begin
				cur       <= x_addr;
				fetch     <= x_addr;
				flush_gen <= flush_gen + 32'd1;
				if (x_addr != x_next) begin
					stop <= x_next;
					pst  <= (x_addr < x_next) ? P_PLAY : P_IDLE;
				end
				st <= S_IDLE;
			end

			// =============================================================
			// Looking at the image (gb_blockdev's CD mount)
			// =============================================================
			S_GS_DONE: begin
				if (cc_ok && ({cc_r2, cc_r1} != 64'd0)) begin
					// an image is selected: is there a .cue next to it?
					cd_f0_size <= (cc_r2 != 32'd0) ? 32'hFFFF_FFFF : cc_r1;
					issue(OP_FILE_GET_SIZE, FILE_CUE, 0, 0, 0, 0, S_CUE_SZ);
				end else
					st <= S_MOUNT;
			end
			S_CUE_SZ: begin
				cue_size <= cc_r1;
				cue_off  <= 32'd0;
				if (cc_ok && cc_r2 == 32'd0 && cc_r1 >= 32'd4 && cc_r1 <= CUE_MAX)
					st <= S_CUE_RD;
				else
					st <= S_RAW;
			end
			S_CUE_RD: begin
				cw <= '0;
				cache_valid[1] <= 1'b0;            // the cue's bytes go into the CD's way
				if (cue_size - cue_off >= 32'd4) begin
					// whole words only: the host may not deliver a last partial word
					cue_len <= ((cue_size - cue_off) > CACHE_BYTES) ? CACHE_BYTES : ((cue_size - cue_off) & ~32'd3);
					cue_b0  <= 2'd0;
					issue(OP_FILE_READ, FILE_CUE, BUF_HOST + WAY_BYTES, cue_off, 0,
					      ((cue_size - cue_off) > CACHE_BYTES) ? CACHE_BYTES : ((cue_size - cue_off) & ~32'd3), S_CUE_GOT);
				end else if (cue_size != cue_off) begin
					// the last 1..3 bytes: read the file's last whole word
					cue_len <= 32'd4;
					cue_b0  <= 2'd0 - cue_size[1:0];
					issue(OP_FILE_READ, FILE_CUE, BUF_HOST + WAY_BYTES, cue_size - 32'd4, 0, 4, S_CUE_GOT);
				end else
					st <= S_CUE_END;
			end
			S_CUE_GOT: begin
				if (cc_ok && cc_r1 == cue_len) begin
					cue_off <= (cue_len == 32'd4 && cue_b0 != 2'd0) ? cue_size : cue_off + cue_len;
					st      <= S_CUE_W;
				end else begin
					cnt_err <= cnt_err + 8'd1;
					st      <= S_RAW;              // unreadable: no cue
				end
			end
			S_CUE_W: begin
				b_addr <= {1'b1, cw[BUF_AW-2:0]};
				st     <= S_CUE_W2;
			end
			S_CUE_W2: st <= S_CUE_W3;
			S_CUE_W3: begin
				cw_bytes <= b_le32;
				cbj      <= (cw == '0) ? cue_b0 : 2'd0;
				st       <= S_CUE_B;
			end
			S_CUE_B: begin
				// a byte every other clock (gb_cue registers its MSF)
				cue_in_v <= 1'b1;
				cue_in_b <= cw_bytes[{cbj, 3'b000} +: 8];
				cbj      <= cbj + 2'd1;
				if (cbj == 2'd3) begin
					cw <= cw + 1'd1;
					st <= ({{(30-BUF_AW){1'b0}}, cw, 2'b00} + 32'd4 >= cue_len) ? S_CUE_RD : S_CUE_W;
				end else
					st <= S_CUE_GAP;
			end
			S_CUE_GAP: st <= S_CUE_B;
			S_CUE_END:  begin cue_eof <= 1'b1; st <= S_CUE_END2; end
			S_CUE_END2: st <= S_CUE_END3;      // gb_cue acts on the last line, then sets ok
			S_CUE_END3: st <= S_CUE_END4;
			S_CUE_END4: begin
				if (t_ok)
					issue(OP_FILE_GET_SIZE, FILE_BIN, 0, 0, 0, 0, S_BIN_SZ);
				else if (cd_f0_size != cue_size)
					st <= S_RAW;                   // the selected file, without the cue
				else
					st <= S_MOUNT;                 // the cue itself was selected: no disc
			end
			S_BIN_SZ: begin
				// the tracks are in the .bin of the cue's name, or else in the selected file
				if (cc_ok && ({cc_r2, cc_r1} != 64'd0)) begin
					cd_file    <= FILE_BIN[2:0];
					cd_f0_size <= (cc_r2 != 32'd0) ? 32'hFFFF_FFFF : cc_r1;
					st         <= S_DIV_INIT;
				end else if (cd_f0_size != cue_size) begin
					cd_file <= FILE_CD[2:0];
					st      <= S_DIV_INIT;
				end else
					st <= S_MOUNT;
			end
			// ---- without a cue: raw 2352-byte sectors or 2048-byte ones ----
			S_RAW: begin
				cd_file   <= FILE_CD[2:0];
				raw_sync  <= 1'b0;
				raw_modeb <= 8'd0;
				cw        <= '0;
				cache_valid[1] <= 1'b0;
				if (cd_f0_size >= 32'd16)
					issue(OP_FILE_READ, FILE_CD, BUF_HOST + WAY_BYTES, 0, 0, 16, S_RAW_GOT);
				else
					st <= S_RAW_SET;
			end
			S_RAW_GOT: begin
				raw_sync <= cc_ok && cc_r1 == 32'd16;
				st       <= S_RAW_W;
			end
			S_RAW_W: begin
				b_addr <= {1'b1, cw[BUF_AW-2:0]};
				st     <= S_RAW_W2;
			end
			S_RAW_W2: st <= S_RAW_W3;
			S_RAW_W3: begin
				// sync: 00 FF FF FF  FF FF FF FF  FF FF FF 00, then the mode byte at 15
				case (cw[1:0])
					2'd0:    if (b_le32 != 32'hFFFF_FF00) raw_sync <= 1'b0;
					2'd1:    if (b_le32 != 32'hFFFF_FFFF) raw_sync <= 1'b0;
					2'd2:    if (b_le32 != 32'h00FF_FFFF) raw_sync <= 1'b0;
					default: raw_modeb <= b_le32[31:24];
				endcase
				cw <= cw + 1'd1;
				st <= (cw[1:0] == 2'd3) ? S_RAW_SET : S_RAW_W;
			end
			S_RAW_SET: begin
				cue_raw_v    <= 1'b1;
				cue_raw_mode <= !raw_sync ? M1_2048 : (raw_modeb == 8'd2) ? M2_2352 : M1_2352;
				st           <= S_DIV_INIT;
			end
			// ---- the image's frame count closes the table ----
			S_DIV_INIT: begin
				dv_q <= cd_f0_size;
				dv_r <= 13'd0;
				dv_n <= 6'd0;
				dv_d <= mode_ss(cue_raw_v ? cue_raw_mode : t_last_mode);
				st   <= S_DIV;
			end
			S_DIV: begin
				if ({dv_r[11:0], dv_q[31]} >= {1'b0, dv_d}) begin
					dv_r <= {dv_r[11:0], dv_q[31]} - {1'b0, dv_d};
					dv_q <= {dv_q[30:0], 1'b1};
				end else begin
					dv_r <= {dv_r[11:0], dv_q[31]};
					dv_q <= {dv_q[30:0], 1'b0};
				end
				dv_n <= dv_n + 6'd1;
				if (dv_n == 6'd31) st <= S_DIV_FIN;
			end
			S_DIV_FIN: begin
				cue_fin_v <= 1'b1;
				cd_ok     <= 1'b1;
				st        <= S_HA0;
			end
			// ---- an audio track? (the blob's flags) ----
			S_HA0: begin tk <= 7'd0; st <= S_HA; end

			// =============================================================
			// The hard disk: looked at, and a written block to the card
			// =============================================================
			H_GS_DONE: begin
				if (cc_ok && ({cc_r2, cc_r1} >= 64'd512) && cc_r2[31:9] == 23'd0) begin
					hd_ok          <= 1'b1;
					hd_size        <= {cc_r2[8:0], cc_r1[31:9], 9'd0};
					img_mounted[0] <= 1'b1;
					img_size       <= {23'd0, cc_r2[8:0], cc_r1[31:9], 9'd0};
					img_readonly   <= 1'b0;
					issue(OP_FILE_GET_SIZE, FILE_FD, 0, 0, 0, 0, F_GS_DONE);
				end else if (hd_try < 3'(HD_TRIES)) begin
					// not answered yet (or none selected): asked again in a while
					hd_try     <= hd_try + 3'd1;
					mount_wait <= 26'(HD_RETRY);
					st         <= H_WAIT;
				end else
					issue(OP_FILE_GET_SIZE, FILE_FD, 0, 0, 0, 0, F_GS_DONE);
			end
			H_WAIT: if (mount_wait == 26'd0) issue(OP_FILE_GET_SIZE, FILE_HD, 0, 0, 0, 0, H_GS_DONE);
			F_GS_DONE: begin
				fd_ok          <= 1'b0;
				if (cc_ok && cc_r2 == 32'd0 && cc_r1 != 32'd0 && cc_r1 <= 32'd2_097_152) begin
					fd_ok        <= 1'b1;
					fd_size      <= {9'd0, cc_r1};
					fd_mounted   <= 1'b1;
					img_size     <= {32'd0, cc_r1};
					img_readonly <= 1'b1;
				end
				issue(OP_FILE_GET_SIZE, FILE_CD, 0, 0, 0, 0, S_GS_DONE);
			end
			S_WB: begin
				cache_valid[0] <= 1'b0;            // the hard disk's way
				dirty <= 1'b1;
				issue(OP_FILE_WRITE, FILE_HD, WBUF_HOST, {lba[22:0], 9'd0}, {23'd0, lba[31:23]}, 32'd512, S_FL_DONE);
			end
			S_FL_DONE: begin
				if (!cc_ok) cnt_err <= cnt_err + 8'd1;
				st <= S_IDLE;
			end
			S_HA: begin
				if (t_mode == M_AUDIO) has_audio <= 1'b1;
				if (tk + 7'd1 >= t_n) st <= S_MOUNT;
				else tk <= tk + 7'd1;
			end
			// ---- present it (size 0: no disc) ----
			S_MOUNT: begin
				img_mounted[4] <= 1'b1;
				img_size       <= cd_ok ? {29'd0, cd_secs, 11'd0} : 64'd0;
				img_readonly   <= 1'b1;
				if (cd_ok) last_secs <= {8'd0, cd_secs};
				pst            <= P_IDLE;          // mac_cd_play_set_toc
				scan           <= 1'b0;
				st             <= S_IDLE;
			end

			// =============================================================
			// One core->host command
			// =============================================================
			S_CC_ISSUE: begin
				cc_load <= 1'b1;                   // gb_host takes the parameters ...
				st      <= S_CC_REQ;
			end
			S_CC_REQ: begin
				cc_request <= 1'b1;                // ... before the host can see the request
				st         <= S_CC_WAIT;
			end
			S_CC_WAIT: if (cc_done || cc_error) begin
				cc_status  <= cc_error ? 32'hFFFF_FFFF : cc_results[31:0];
				cc_r1      <= cc_results[63:32];
				cc_r2      <= cc_results[95:64];
				cc_request <= 1'b0;
				st         <= S_CC_DROP;
			end
			// the framework clears done/error once request is low; the next
			// request must be a fresh rising edge
			S_CC_DROP: if (!cc_done && !cc_error) st <= cc_ret;

			default: st <= S_IDLE;
			endcase
			if (st != S_END) wait_cnt <= 4'd0;
		end
	end

	// x11_j from x11_r (E_D uses both)
	always @(*) x11_j = 4'(x4 - {x11_r, 3'b000} - {2'd0, x11_r, 1'b0} - {3'd0, x11_r});

	assign dbg = {cnt_err, 1'b0, st, cnt_rd};

endmodule

`default_nettype wire
