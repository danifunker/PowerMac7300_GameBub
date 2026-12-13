// ============================================================================
// gb_sdram.sv: the Game Bub's SDRAM controller: both chips on their shared
// bus, with two request ports, each chip's rows opened and closed while the
// other moves data.
//
// The board: two 32 MB chips on one bus (address, command, DQ, DQM and the
// clock shared); each has its own chip select. A byte offset maps to rank (the
// chip) off[26], column bit 9 off[25], bank off[24:23], row off[22:10],
// columns 8-0 off[9:1]. Chip 0 holds the RAM, chip 1 Taos's VRAM and the ROM.
//
// Only one chip moves data at a time, but a row opening (ACTIVE, then two
// clocks) or closing (PRECHARGE, then three) needs only the command pins. Each
// port has a request slot of its own, and a slot's row is opened as soon as
// its chip is free, whatever the other slot is doing; so when the two ports'
// requests are on different chips (the CPU's RAM and Taos's VRAM), one's row
// is opened, and the other's closed, while the other moves data. And a CPU
// request with its row open takes the data pins from a VRAM request between
// two of its lines: the VRAM request's row stays open and it carries on
// after, so the CPU never waits for a whole run of VRAM lines (sim/vidload,
// 2026-12-13: the CPU's RAM reads with a 16-bit picture shown 78 -> 83 MB/s;
// cutting into a line's WRITEs as well cost more turnarounds than it saved).
// A request on the chip in use waits for its row to be closed.
//
//   port A   Taos's VRAM (gb_vram_port): up to 15 consecutive lines a
//            request, within one 1 KB row (a_nl, 0 is 1). A read gives each
//            line as it comes (a_lvalid: rdata holds it for that clock), a
//            write takes each line's data and byte mask from a_wdata and
//            a_lbe in turn (a_wtake: the line on them is taken; the next is
//            wanted within 15 clocks).
//   port B   the CPU (DSPPC603_memcdc's b side): a 32-byte line, or one
//            word with byte enables; b_wdata held until the ack. B goes
//            first, unless A says it must (a_pri: Taos's posted writes have
//            filled their slots).
//   upload   the ROM file before the CPU runs, one halfword at a time in B's
//            slot, when B does not ask.
//
// A port holds req until its ack, which comes with a read's last beat in
// rdata (rdata goes to both ports) or with a write's last WRITE; the port lets
// req go for at least a clock before its next request.
//
// The order on the pins, per clock, one command:
//   - a read's READs (two a line, eight clocks apart: sixteen beats a line
//     without a gap) at their clocks;
//   - a read's first READ (or its first after the other slot had the data
//     pins), once they are free: nine clocks after the last READ (a clock
//     between two chips' bursts), three after the last WRITE, the output
//     enable already off;
//   - PRECHARGE (all banks) of a chip whose request is done: ten clocks after
//     its last READ (its burst has left the pins), three after its last WRITE,
//     five after its ACTIVE;
//   - ACTIVE of a slot's row: its chip closed for three clocks (nine after a
//     refresh), and no refresh owed;
//   - a write's WRITEs (single writes, a beat each), one a clock unless an
//     ACTIVE or a PRECHARGE takes the clock: thirteen clocks after the last
//     READ, the output enable up for a clock first.
// The data pins' output enable (one register for sixteen buffers: pippin.xdc
// gives it two clocks) is up only for writes, and never within two clocks of
// a chip driving the pins. A refresh (both chips, one clock apart) waits for
// every row to be closed; no row is opened while one is owed.
//
// Kept from Pippin_sdram (Sorgelig's MiSTer sdram.sv): the power-up sequence,
// the mode word (burst of 8 for reads, single writes, sequential, CAS 2), the
// read capture (dq_q holds a READ's first beat three clocks after it), the
// byte masks on DQM and A12-A11, the upload's halfwords. Until 2026-12-13 this
// was Pippin_sdram with one request at a time (one ACTIVE, the transfer, one
// PRECHARGE) behind an arbiter (gb_mem_arb). sim/vram checks it against a
// model of the chips (every timing, and the data pins between the chips and
// the FPGA), sim/vidload measures it.
//
// Adapted from Sorgelig's MiSTer sdram.sv (2015-2019, GPL-3.0-or-later), by
// way of the Pippin core's Pippin_sdram.
//
// SPDX-License-Identifier: GPL-3.0-or-later
// ============================================================================

module gb_sdram
#(
	parameter int CLK_MHZ = 100                // the memory clock
)
(
	input  logic         clk,
	input  logic         init,                 // run the power-up sequence again
	output logic         ready,                // the power-up sequence is done

	// port A: Taos's VRAM, by byte offset in the module
	input  logic         a_req,
	input  logic         a_we,
	input  logic         a_line,
	input  logic [26:2]  a_addr,
	input  logic [3:0]   a_be,
	input  logic [3:0]   a_nl,                 // a line request's lines, 1-15 (0 is 1), within one 1 KB row
	input  logic         a_pri,                // go before B
	input  logic [31:0]  a_lbe,                // a line write's byte enables (bit j: bits 8j+7..8j)
	input  logic [255:0] a_wdata,
	output logic         a_ack,
	output logic         a_lvalid,             // a line read: rdata holds the next line (one clock)
	output logic         a_wtake,              // a line write: the line on a_wdata and a_lbe is taken

	// port B: the CPU
	input  logic         b_req,
	input  logic         b_we,
	input  logic         b_line,
	input  logic [26:2]  b_addr,
	input  logic [3:0]   b_be,
	input  logic [31:0]  b_lbe,
	input  logic [255:0] b_wdata,
	output logic         b_ack,

	// a line's word 0 (the lowest address) in bits 255-224; a word in 31-0
	output logic [255:0] rdata,

	// the upload, in the same clock
	input  logic         up_wr,                // one strobe per byte
	input  logic [26:0]  up_addr,
	input  logic [7:0]   up_data,
	output logic         up_busy,

	// the chips (the top level makes DQ a tristate bus and SDRAM_CLK)
	output logic [12:0]  SDRAM_A,
	output logic [1:0]   SDRAM_BA,
	output logic [1:0]   SDRAM_nCS,            // the two chips' selects, low selected (a register each, for the I/O blocks)
	output logic         SDRAM_nRAS,
	output logic         SDRAM_nCAS,
	output logic         SDRAM_nWE,
	output logic         SDRAM_DQML,
	output logic         SDRAM_DQMH,
	output logic         SDRAM_CKE,
	output logic [15:0]  dq_out,
	output logic         dq_oe,
	input  logic [15:0]  dq_in
);

// ---- the chip's commands and timings ----------------------------------------------------
localparam logic [2:0] CMD_NOP       = 3'b111;
localparam logic [2:0] CMD_ACTIVE    = 3'b011;
localparam logic [2:0] CMD_READ      = 3'b101;
localparam logic [2:0] CMD_WRITE     = 3'b100;
localparam logic [2:0] CMD_PRECHARGE = 3'b010;
localparam logic [2:0] CMD_REFRESH   = 3'b001;
localparam logic [2:0] CMD_MODE      = 3'b000;

// burst of 8 (011), sequential, CAS latency 2, single-location writes
localparam logic [12:0] MODE = {3'b000, 1'b1, 2'b00, 3'd2, 1'b0, 3'b011};

localparam int STARTUP  = CLK_MHZ * 121;       // 121 us of NOPs (sdram.sv: 12100 at 100 MHz)
localparam int REFRESH  = CLK_MHZ * 78 / 10;   // 7.8 us: 8192 rows in 64 ms

// the waits, each set when its command goes out and counted down a clock at
// a time; the next command waits for zero (so N here is N+1 clocks)
localparam logic [3:0] W_RAS     = 4'd4;      // ACTIVE to PRECHARGE: tRAS, 5 clocks (ACTIVE to READ/WRITE: 2, by the order)
localparam logic [3:0] W_RD_PRE  = 4'd9;      // READ to PRECHARGE: the burst off the pins, 10
localparam logic [3:0] W_WR_PRE  = 4'd2;      // WRITE to PRECHARGE: tWR, 3
localparam logic [3:0] W_RP      = 4'd2;      // PRECHARGE to ACTIVE: tRP, 3
localparam logic [3:0] W_RFC     = 4'd8;      // REFRESH to ACTIVE: 9
localparam logic [3:0] W_RD_RD   = 4'd8;      // READ to another request's READ: 9 (a clock between chips)
localparam logic [3:0] W_RD_WR   = 4'd12;     // READ to WRITE: 13 (the output enable up at 12)
localparam logic [3:0] W_WR_RD   = 4'd2;      // WRITE to READ: 3

logic [2:0]  command;
// ready's copy for the controller's own use: it gates every command, and one register's
// fanout across them missed 100 MHz by its routing (the 75 MHz CPU's build, 2026-12-13)
(* max_fanout = 16 *) logic rdy;
logic        chip, chip_n;           // the chip addressed, and its inverse (chip 1's select)
logic [1:0]  dqm;
assign SDRAM_nCS  = {chip_n, chip};
assign {SDRAM_nRAS, SDRAM_nCAS, SDRAM_nWE} = command;
assign SDRAM_CKE  = 1'b1;
assign {SDRAM_DQMH, SDRAM_DQML} = dqm;

// the input register: the first beat of a burst arrives here three clocks
// after the READ command
logic [15:0] dq_q;
always_ff @(posedge clk) dq_q <= dq_in;

localparam logic [1:0] P_A = 2'd0, P_B = 2'd1, P_U = 2'd2;

// ---- the upload's halfwords -----------------------------------------------------------
logic        up_pend;
logic [26:1] up_hw;
logic [15:0] up_d;
logic [7:0]  up_hi;
logic        take_u;
assign up_busy = up_pend;
always_ff @(posedge clk) begin
	if (take_u) up_pend <= 1'b0;
	if (up_wr) begin
		if (~up_addr[0]) up_hi <= up_data;
		else begin
			up_pend <= 1'b1;
			up_hw   <= up_addr[26:1];
			up_d    <= {up_hi, up_data};
		end
	end
	if (init) up_pend <= 1'b0;
end

// ---- refresh ------------------------------------------------------------------------------
logic [15:0] ref_cnt;
logic        ref_due;                  // a refresh is owed
logic        ref_ph;                   // chip 0 has been refreshed: chip 1 next
logic        do_ref0;
always_ff @(posedge clk) begin
	if (do_ref0) ref_due <= 1'b0;
	if (ref_cnt == 16'(REFRESH - 1)) begin
		ref_cnt <= 16'd0;
		ref_due <= 1'b1;
	end
	else ref_cnt <= ref_cnt + 16'd1;
	if (init) begin
		ref_cnt <= 16'd0;
		ref_due <= 1'b0;
	end
end

// ---- the ports: who asks -------------------------------------------------------------
// busy: its request is taken, not yet answered; done: answered, req not yet
// let go (a req that stays up past its ack is not a new request)
logic a_busy, b_busy, a_done, b_done;
wire  a_pend = a_req & ~a_busy & ~a_done & ~a_ack;
wire  b_pend = b_req & ~b_busy & ~b_done & ~b_ack;

// ---- the slots: 0 port A's request, 1 port B's or an upload halfword --------------------
logic [1:0]  s_v;                      // READs or WRITEs still to issue
logic [1:0]  s_open;                   // ... its row open
logic [1:0]  s_we, s_line;
logic [26:1] s_hw  [2];                // its first halfword
logic [3:0]  s_be  [2];
logic [7:0]  s_n   [2];                // its READs or WRITEs in all
logic [7:0]  s_iss [2];                // ... issued
logic        s1_up;                    // slot 1 holds an upload halfword
logic [15:0] s1_ud;
logic [255:0] r_wd;                    // port A's line being written
logic [31:0] r_lbe;                    // ... its byte enables

// the slot whose READs or WRITEs go out (own), and whether it has just got
// the data pins (fresh: its next READ waits for them to be free)
logic        own_v, own, fresh;
wire         o_we   = s_we[own];
wire         o_line = s_line[own];
wire [26:1]  o_hw   = s_hw[own];
wire [7:0]   o_iss  = s_iss[own];
wire [3:0]   ok     = o_iss[3:0];     // the beat in the line
wire         o_rank = o_hw[26];
wire [1:0]   o_port = own ? (s1_up ? P_U : P_B) : P_A;
logic [3:0]  c_t;                      // clocks since the last READ (1 in its clock)

// ---- the chips and the data pins ------------------------------------------------------
logic [1:0]  rk_open;                  // a row open
logic [1:0]  rk_use;                   // ... and a request still to issue columns in it
logic [3:0]  rk_pw [2];                // until PRECHARGE
logic [3:0]  rk_aw [2];                // until ACTIVE
logic [3:0]  rd_wait, wr_wait;         // until a fresh READ, a WRITE

// ---- the read data: which beats are whose ----------------------------------------------
typedef struct packed {
	logic       v;
	logic [1:0] port;
	logic       line;
	logic       half;                  // the line's second READ (beats 8-15)
	logic       last;                  // the request's last READ
} tag_t;
tag_t        cap0, cap1, cap2, bc;     // a READ's tag, three clocks on; then its burst
logic [2:0]  bc_k;                     // the burst's beat in dq_q

// ---- this clock's command ---------------------------------------------------------------
typedef enum logic [2:0] { X_NONE, X_REF0, X_REF1, X_RD, X_PRE0, X_PRE1, X_ACT, X_WR } cmd_t;
cmd_t x;

wire do_rd    = own_v && !o_we && (fresh ? (rd_wait == 4'd0 && !dq_oe) : c_t == 4'd8);
wire can_wr   = own_v && o_we && wr_wait == 4'd0 && dq_oe;
wire can_pre0 = rk_open[0] && !rk_use[0] && rk_pw[0] == 4'd0;
wire can_pre1 = rk_open[1] && !rk_use[1] && rk_pw[1] == 4'd0;
// a request is taken into its slot, and its row may be opened in the same
// clock (h0, h1: the slot's first halfword, or the port's)
wire take_a = rdy && a_pend;
wire take_b = rdy && b_pend && !s_v[1];
assign take_u = rdy && up_pend && !b_pend && !b_busy && !s_v[1];
wire [26:1] a_hw = {a_addr[26:5], a_line ? 3'b000 : a_addr[4:2], 1'b0};
wire [26:1] b_hw = take_b ? {b_addr[26:5], b_line ? 3'b000 : b_addr[4:2], 1'b0} : up_hw;
wire [26:1] h0   = s_v[0] ? s_hw[0] : a_hw;
wire [26:1] h1   = s_v[1] ? s_hw[1] : b_hw;
wire act0     = ((s_v[0] && !s_open[0]) || take_a) && !rk_open[h0[26]] && rk_aw[h0[26]] == 4'd0;
wire act1     = ((s_v[1] && !s_open[1]) || take_b || take_u) && !rk_open[h1[26]] && rk_aw[h1[26]] == 4'd0;
wire act_s    = act1 && !(act0 && a_pri);                 // the slot opened: B's first
wire [26:1] ha   = act_s ? h1 : h0;
assign do_ref0 = rdy && !ref_ph && ref_due && rk_open == 2'b00 && rk_aw[0] == 4'd0 && rk_aw[1] == 4'd0;

always_comb begin
	if (!rdy)                    x = X_NONE;
	else if (ref_ph)               x = X_REF1;
	else if (do_ref0)              x = X_REF0;
	else if (do_rd)                x = X_RD;
	else if (can_pre0)             x = X_PRE0;
	else if (can_pre1)             x = X_PRE1;
	else if (!ref_due && (act0 || act1)) x = X_ACT;
	else if (can_wr)               x = X_WR;
	else                           x = X_NONE;
end

wire o_last = (x == X_RD || x == X_WR) && o_iss == s_n[own] - 8'd1;   // the owner's last READ or WRITE

// the next owner: B (when its row is open) takes the pins from A between two
// of A's lines (after a line's second READ or sixteenth WRITE, or before its
// first), unless A must go first; otherwise the owner keeps them until its
// last column, then B, then A
wire rdy0  = s_v[0] && s_open[0] && !(own_v && !own && o_last);
wire rdy1  = s_v[1] && s_open[1] && !(own_v &&  own && o_last);
wire a_brk = s_we[0] ? (x == X_WR ? ok == 4'd15 : s_iss[0][3:0] == 4'd0) : (!s_iss[0][0] && x != X_RD);
logic nx_v, nx;
always_comb begin
	if (own_v && !o_last) begin
		nx_v = 1'b1;
		nx   = own || (rdy1 && a_brk && !a_pri);
	end
	else if (rdy1 && !(rdy0 && a_pri)) begin nx_v = 1'b1; nx = 1'b1; end
	else if (rdy0)                     begin nx_v = 1'b1; nx = 1'b0; end
	else                               begin nx_v = 1'b0; nx = 1'b0; end
end


// a WRITE's data and byte masks, {DQMH, DQML}: none for an upload; a line's
// from its byte enables; a word's high halfword (the lower address) first
wire [31:0] o_lbe  = own ? b_lbe : r_lbe;
wire [15:0] o_lhw  = own ? b_wdata[255 - 16 * ok -: 16] : r_wd[255 - 16 * ok -: 16];
wire [15:0] o_whw  = own ? (o_iss[0] ? b_wdata[15:0] : b_wdata[31:16]) : (o_iss[0] ? r_wd[15:0] : r_wd[31:16]);
wire [1:0]  wmask  = (own && s1_up) ? 2'b00 :
                     o_line ? ~{o_lbe[5'd31 - {ok, 1'b0}], o_lbe[5'd30 - {ok, 1'b0}]} :
                     o_iss[0] ? ~s_be[own][1:0] : ~s_be[own][3:2];

// ---- the power-up sequence ----------------------------------------------------------------
logic [7:0]  t;
logic [15:0] st_cnt;
logic        st_go;

always_ff @(posedge clk) begin
	command  <= CMD_NOP;
	dqm      <= 2'b00;
	a_ack    <= 1'b0;
	b_ack    <= 1'b0;
	a_lvalid <= 1'b0;
	a_wtake  <= 1'b0;
	t        <= t + 8'd1;
	if (c_t != 4'd15) c_t <= c_t + 4'd1;
	for (int i = 0; i < 2; i++) begin
		if (rk_pw[i] != 4'd0) rk_pw[i] <= rk_pw[i] - 4'd1;
		if (rk_aw[i] != 4'd0) rk_aw[i] <= rk_aw[i] - 4'd1;
	end
	if (rd_wait != 4'd0) rd_wait <= rd_wait - 4'd1;
	if (wr_wait != 4'd0) wr_wait <= wr_wait - 4'd1;
	cap0 <= '0;
	cap1 <= cap0;
	cap2 <= cap1;
	// up a clock before a WRITE (the next owner's), down after the last
	dq_oe <= rdy && (x == X_WR || (nx_v && s_we[nx] && wr_wait <= 4'd1 && x != X_RD));

	if (a_ack && a_req) a_done <= 1'b1;
	if (!a_req)         a_done <= 1'b0;
	if (b_ack && b_req) b_done <= 1'b1;
	if (!b_req)         b_done <= 1'b0;

	// the power-up sequence of sdram.sv, each command 8 clocks apart, for
	// chip 0 and then chip 1
	if (!rdy) begin
		SDRAM_A  <= 13'h0;
		SDRAM_BA <= 2'b00;
		dqm      <= 2'b11;
		if (!st_go) begin
			t <= 8'd0;
			if (st_cnt == 16'(STARTUP - 1)) st_go <= 1'b1;
			else st_cnt <= st_cnt + 16'd1;
		end
		else case (t)
			8'd0:  begin chip <= 1'b0; chip_n <= ~(1'b0); command <= CMD_PRECHARGE; SDRAM_A[10] <= 1'b1; end
			8'd8:  command <= CMD_REFRESH;
			8'd16: command <= CMD_REFRESH;
			8'd24: begin command <= CMD_MODE; SDRAM_A <= MODE; end
			8'd32: begin chip <= 1'b1; chip_n <= ~(1'b1); command <= CMD_PRECHARGE; SDRAM_A[10] <= 1'b1; end
			8'd40: command <= CMD_REFRESH;
			8'd48: command <= CMD_REFRESH;
			8'd56: begin command <= CMD_MODE; SDRAM_A <= MODE; end
			8'd64: begin ready <= 1'b1; rdy <= 1'b1; end
			default: ;
		endcase
	end

	// ---- the command ----
	case (x)
	X_REF0: begin
		chip     <= 1'b0; chip_n <= ~(1'b0);
		command  <= CMD_REFRESH;
		ref_ph   <= 1'b1;
		rk_aw[0] <= W_RFC;
	end
	X_REF1: begin
		chip     <= 1'b1; chip_n <= ~(1'b1);
		command  <= CMD_REFRESH;
		ref_ph   <= 1'b0;
		rk_aw[1] <= W_RFC;
	end
	X_RD: begin
		// a line's READ k at column 8k of it; a word's at its own column
		chip     <= o_rank; chip_n <= ~(o_rank);
		command  <= CMD_READ;
		SDRAM_BA <= o_hw[24:23];
		SDRAM_A  <= {2'b00, 1'b0, o_hw[25], o_line ? 5'(o_hw[9:5] + o_iss[5:1]) : o_hw[9:5],
		             o_line ? o_iss[0] : o_hw[4], o_hw[3:1]};
		s_iss[own] <= o_iss + 8'd1;
		c_t      <= 4'd1;
		rd_wait  <= W_RD_RD;
		wr_wait  <= W_RD_WR;
		rk_pw[o_rank] <= W_RD_PRE;
		cap0     <= '{v: 1'b1, port: o_port, line: o_line, half: o_iss[0], last: o_last};
	end
	X_PRE0, X_PRE1: begin
		chip        <= x == X_PRE1; chip_n <= ~(x == X_PRE1);
		command     <= CMD_PRECHARGE;
		SDRAM_A[10] <= 1'b1;                       // all banks
		rk_open[x == X_PRE1] <= 1'b0;
		rk_aw[x == X_PRE1]   <= W_RP;
	end
	X_ACT: begin
		chip     <= ha[26]; chip_n <= ~(ha[26]);
		command  <= CMD_ACTIVE;
		SDRAM_BA <= ha[24:23];
		SDRAM_A  <= ha[22:10];
		rk_open[ha[26]] <= 1'b1;
		rk_use[ha[26]]  <= 1'b1;
		rk_pw[ha[26]]   <= W_RAS;
		s_open[act_s] <= 1'b1;
	end
	X_WR: begin
		chip     <= o_rank; chip_n <= ~(o_rank);
		command  <= CMD_WRITE;
		SDRAM_BA <= o_hw[24:23];
		// the byte masks also on A12-A11: the MiSTer SDRAM boards wire the
		// chip's DQMH and DQML to those address lines (as Sorgelig's sdram.sv
		// drives them), and a column command does not use them
		SDRAM_A  <= {wmask, 1'b0, o_hw[25], 9'(o_hw[9:1] + {1'b0, o_iss})};
		dqm      <= wmask;
		dq_out   <= (own && s1_up) ? s1_ud : o_line ? o_lhw : o_whw;
		s_iss[own] <= o_iss + 8'd1;
		rd_wait  <= W_WR_RD;
		wr_wait  <= 4'd0;
		rk_pw[o_rank] <= W_WR_PRE;
		// port A's line's last WRITE: its next line's data and mask
		if (!own && o_line && ok == 4'd15 && !o_last) begin
			r_wd    <= a_wdata;
			r_lbe   <= a_lbe;
			a_wtake <= 1'b1;
		end
		// the last: answered
		if (o_last && o_port == P_A) begin a_ack <= 1'b1; a_busy <= 1'b0; end
		if (o_last && o_port == P_B) begin b_ack <= 1'b1; b_busy <= 1'b0; end
	end
	default: ;
	endcase

	if (o_last) begin
		s_v[own]       <= 1'b0;
		s_open[own]    <= 1'b0;
		rk_use[o_rank] <= 1'b0;
	end

	// ---- the data pins' owner ----
	own_v <= nx_v;
	own   <= nx;
	if (nx_v && (!own_v || nx != own)) fresh <= 1'b1;
	else if (x == X_RD || x == X_WR)   fresh <= 1'b0;

	// ---- requests taken into their slots: a write's first line taken ----
	if (take_a) begin
		s_v[0]    <= 1'b1;
		s_open[0] <= x == X_ACT && !act_s;
		s_we[0]   <= a_we;
		s_line[0] <= a_line;
		s_hw[0]   <= a_hw;
		s_be[0]   <= a_be;
		s_n[0]    <= a_we ? (a_line ? {(a_nl != 4'd0 ? a_nl : 4'd1), 4'b0000} : 8'd2) :
		                    (a_line ? {3'b000, (a_nl != 4'd0 ? a_nl : 4'd1), 1'b0} : 8'd1);
		s_iss[0]  <= 8'd0;
		a_busy    <= 1'b1;
		if (a_we) begin
			r_wd    <= a_wdata;
			r_lbe   <= a_lbe;
			a_wtake <= a_line;
		end
	end
	if (take_b || take_u) begin
		s_v[1]    <= 1'b1;
		s_open[1] <= x == X_ACT && act_s;
		s1_up     <= take_u;
		s1_ud     <= up_d;
		s_we[1]   <= take_u || b_we;
		s_line[1] <= take_b && b_line;
		s_hw[1]   <= b_hw;
		s_be[1]   <= b_be;
		s_n[1]    <= take_u ? 8'd1 : b_we ? (b_line ? 8'd16 : 8'd2) : (b_line ? 8'd2 : 8'd1);
		s_iss[1]  <= 8'd0;
		if (take_b) b_busy <= 1'b1;
	end

	// ---- the read data: each READ's eight beats in dq_q, three clocks on ----
	if (bc.v) begin
		if (bc.line)          rdata[255 - 16 * {bc.half, bc_k} -: 16] <= dq_q;
		else if (bc_k < 3'd2) rdata[31 - 16 * bc_k[0] -: 16]         <= dq_q;
		if (bc.line && bc.half && bc_k == 3'd7 && bc.port == P_A) a_lvalid <= 1'b1;
		if (bc.last && (bc.line ? bc.half && bc_k == 3'd7 : bc_k == 3'd1)) begin
			if (bc.port == P_A) begin a_ack <= 1'b1; a_busy <= 1'b0; end
			if (bc.port == P_B) begin b_ack <= 1'b1; b_busy <= 1'b0; end
		end
		bc_k <= bc_k + 3'd1;
		if (bc_k == 3'd7) bc.v <= 1'b0;
	end
	if (cap2.v) begin
		bc   <= cap2;
		bc_k <= 3'd0;
	end

	if (init) begin
		ready   <= 1'b0;
		rdy     <= 1'b0;
		t       <= 8'd0;
		st_cnt  <= 16'd0;
		st_go   <= 1'b0;
		chip    <= 1'b0; chip_n <= ~(1'b0);
		dqm     <= 2'b11;
		dq_oe   <= 1'b0;
		ref_ph  <= 1'b0;
		s_v     <= 2'b00;
		s_open  <= 2'b00;
		own_v   <= 1'b0;
		fresh   <= 1'b0;
		rk_open <= 2'b00;
		rk_use  <= 2'b00;
		for (int i = 0; i < 2; i++) begin rk_pw[i] <= 4'd0; rk_aw[i] <= 4'd0; end
		rd_wait <= 4'd0;
		wr_wait <= 4'd0;
		cap0    <= '0;
		cap1    <= '0;
		cap2    <= '0;
		bc      <= '0;
		a_busy  <= 1'b0;
		b_busy  <= 1'b0;
		a_done  <= 1'b0;
		b_done  <= 1'b0;
		a_ack   <= 1'b0;
		b_ack   <= 1'b0;
	end
end

endmodule
