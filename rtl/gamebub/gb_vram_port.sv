// ============================================================================
// gb_vram_port.sv: Taos's VRAM, the machine's DDR3 port (MiSTer's DDRAM:
// Avalon bursts of 64-bit beats), on the SDRAM controller's memory port
// (gb_sdram's port A: 32-byte lines, several to a request).
//
// On MiSTer the Pippin keeps its 1 MB of VRAM in DDR3 at byte 3000_0000
// (Pippin_taosvideo DDR_BASE). Here it is SDRAM chip 1: VBASE + (ddr_addr -
// DDR_BASE) * 8. Only Taos uses the VRAM, both for the CPU's accesses and for
// the scan-out, so the bytes only have to come back as they went in. A beat's
// byte i (bits 8i+7..8i, be[i]) is the SDRAM's byte at offset + i.
//
// The port, as Pippin_taosvideo drives it (it holds a command against busy):
//   - write: we with the address, the count and the first beat; then a beat
//     with each we that busy lets through. The writes are posted: each
//     beat goes into a slot of WQ 32-byte lines (its data in a block RAM,
//     its byte enables beside it) as it comes, one a clock, so Taos answers
//     the CPU a few clocks after its line came. The slots go to the SDRAM
//     oldest first, a run of consecutive lines in one row as one request
//     (one ACTIVE, the WRITEs back to back with DQM). Busy holds a write
//     while every slot is taken;
//   - read: rd with the address and a count; the beats come back in order,
//     one per dout_ready. The burst's lines are asked for as runs within a
//     row (up to MAXR lines each), ahead of the posted writes (but after any
//     to the line a CPU read wants), and each line's beats are given as it
//     comes. Busy is high for the burst.
//
// The CPU's requests (gb_sdram's port B) go first unless every slot
// is taken (m_pri): the CPU waits for its lines, the posted writes do not.
// sim/vidload measures it all against a model of MiSTer's memory.
//
// Up to 2026-12-12 every line was its own request and a write waited for
// the SDRAM (sim/vidload: the CPU's frame-buffer stores at 81 MB/s with an
// 8-bit picture shown, 62 with a 16-bit one, MiSTer's model 180).
//
// SPDX-License-Identifier: GPL-3.0-or-later
// ============================================================================
`default_nettype none

module gb_vram_port #(
	parameter logic [28:0] DDR_BASE = 29'h0600_0000,   // in 64-bit beats (byte 3000_0000)
	parameter logic [26:0] VBASE    = 27'h400_0000,     // SDRAM byte offset: chip 1 (rank 1)
	parameter int          WQ       = 8,                // posted line slots (a power of two, 2-16)
	parameter int          MAXR     = 4,                // lines in one read request (1-15)
	parameter int          MAXW     = 4,                // lines in one write request (1-15, at most WQ)
	parameter bit          PRI_READ = 1'b0              // a read request goes before the CPU's
)(
	input  wire          clk,
	input  wire          reset,

	// the machine's DDR3 port
	output logic         ddr_busy,
	input  wire   [7:0]  ddr_burstcnt,
	input  wire  [28:0]  ddr_addr,
	output logic [63:0]  ddr_dout,
	output logic         ddr_dout_ready,
	input  wire          ddr_rd,
	input  wire  [63:0]  ddr_din,
	input  wire   [7:0]  ddr_be,
	input  wire          ddr_we,

	// the memory port (req held until ack)
	output logic         m_req,
	output logic         m_we,
	output logic         m_line,
	output logic [26:2]  m_addr,
	output logic  [3:0]  m_be,
	output logic  [3:0]  m_nl,           // lines in the request
	output logic         m_pri,          // the request should go before the CPU's
	output logic [31:0]  m_lbe,          // a line write's byte enables (bit j: bits 8j+7..8j)
	output logic [255:0] m_wdata,
	input  wire          m_ack,
	input  wire  [255:0] m_rdata,
	input  wire          m_lvalid,       // a line read is on m_rdata
	input  wire          m_wtake         // the line on m_wdata and m_lbe is taken
);

	localparam int SW = $clog2(WQ);

	function automatic [31:0] sw(input [31:0] x);
		sw = {x[7:0], x[15:8], x[23:16], x[31:24]};
	endfunction
	function automatic [3:0] swbe(input [3:0] b);
		swbe = {b[0], b[1], b[2], b[3]};
	endfunction
	// a beat's byte enables in its line's mask: beat j is words 2j and 2j+1 (word 0 in bits 255:224)
	function automatic [31:0] bmask(input [1:0] j, input [7:0] be);
		bmask = {swbe(be[3:0]), swbe(be[7:4]), 24'd0} >> (8 * j);
	endfunction

	wire [26:3] beat_a = VBASE[26:3] + 24'(ddr_addr - DDR_BASE);

	// ---------------------------------------------------------------------
	// The write slots
	// ---------------------------------------------------------------------
	logic [SW-1:0] w_put;            // the slot being filled, or the next to be
	logic [SW-1:0] w_get;            // the oldest slot not yet written
	logic [SW:0]   w_used;           // slots taken: filling, waiting, being written
	logic [SW:0]   w_wait;           // slots filled and not yet in a request
	logic          w_open;           // the slot at w_put has beats and more may come
	logic          w_burst;          // a write burst is under way
	logic [26:3]   w_a;              // its next beat's address
	logic [7:0]    w_n;              // its beats still to come
	logic [21:0]   s_line [WQ];      // a slot's line (byte offset bits 26-5)
	logic [31:0]   s_mask [WQ];      // its byte enables
	logic [WQ-1:0] s_chain;          // its line follows the slot before's, in the same 1 KB row
	(* ram_style = "block" *) logic [63:0] wram [4 * WQ];

	logic          r_act;            // a read burst is being served

	wire         w_full = w_used == (SW+1)'(WQ);
	assign       ddr_busy = r_act || (!w_open && w_full);

	wire         take_w = ddr_we && !ddr_busy;
	wire         take_r = ddr_rd && !ddr_busy && !w_burst;
	wire [26:3]  ba     = w_burst ? w_a : beat_a;
	wire [7:0]   nrem   = (w_burst ? w_n : ddr_burstcnt) - 8'd1;
	wire [1:0]   bj     = ba[4:3];
	wire         w_end  = (bj == 2'd3) || (nrem == 8'd0);       // the slot is done with this beat
	wire [21:0]  prev_l = s_line[SW'(w_put - 1'b1)];

	always_ff @(posedge clk)
		if (take_w) wram[{w_put, bj}] <= ddr_din;

	always_ff @(posedge clk) begin
		if (take_w) begin
			if (!w_open) begin
				s_line[w_put]  <= ba[26:5];
				s_chain[w_put] <= (ba[26:5] == prev_l + 22'd1) && (ba[9:5] != 5'd0);
				s_mask[w_put]  <= bmask(bj, ddr_be);
			end
			else s_mask[w_put] <= s_mask[w_put] | bmask(bj, ddr_be);
			w_a     <= ba + 24'd1;
			w_n     <= nrem;
			w_burst <= nrem != 8'd0;
			w_open  <= !w_end;
			if (w_end) w_put <= w_put + 1'b1;
		end
		if (reset) begin
			w_put   <= '0;
			w_open  <= 1'b0;
			w_burst <= 1'b0;
		end
	end

	// ---------------------------------------------------------------------
	// The memory side: the slots' runs, the reads' runs
	// ---------------------------------------------------------------------
	typedef enum logic [1:0] { M_IDLE, M_WASM, M_WREQ, M_RREQ } mst_t;
	mst_t          mst;
	logic [3:0]    mw_k;             // the write request's lines
	logic [3:0]    mw_left;          // its lines still to be put on m_wdata

	// a run: the oldest waiting slot and those after it that follow on
	logic [3:0]    wk;
	always_comb begin
		logic stop;
		wk   = 4'd1;
		stop = 1'b0;
		for (int i = 1; i < MAXW; i++) begin
			if (!stop && (SW+1)'(i) < w_wait && s_chain[SW'(w_get + SW'(i))]) wk = wk + 4'd1;
			else stop = 1'b1;
		end
	end

	// a slot's line onto m_wdata: its four beats out of the block RAM
	logic [SW-1:0] a_slot;
	logic          a_run, a_v;
	logic [1:0]    a_i, a_vj;
	logic [63:0]   wq;
	wire           a_done = a_v && a_vj == 2'd3;
	always_ff @(posedge clk) wq <= wram[{a_slot, a_i}];

	// the read burst
	logic [21:0]   r_l;              // the next line to ask for
	logic [6:0]    r_left;           // lines still to ask for
	logic [7:0]    r_n;              // beats still to give
	logic [1:0]    r_j0;             // the first beat's place in its line
	logic          r_first;          // the first line is still to come
	logic          r_scan;           // a burst of more than four beats: the scan-out's
	wire  [5:0]    r_row  = 6'd32 - {1'b0, r_l[4:0]};          // lines left in the row
	// (a short read, the CPU's, a line at a time: each is checked against the posted writes)
	wire  [6:0]    r_max  = r_scan ? 7'(MAXR) : 7'd1;
	wire  [6:0]    r_k0   = (r_left < r_max) ? r_left : r_max;
	wire  [3:0]    r_k    = 4'((r_k0 < {1'b0, r_row}) ? r_k0 : {1'b0, r_row});
	logic [255:0]  lbuf;
	logic          d_go;
	logic [1:0]    d_j;
	wire  [31:0]   lw0 = lbuf[255 - 64 * d_j -: 32];
	wire  [31:0]   lw1 = lbuf[223 - 64 * d_j -: 32];

	// a read goes before the posted writes unless one of them is to its line
	// (the CPU's reads, one line); the scan-out's runs do not wait for them (a
	// line being written while the beam reads it may show the older bytes
	// for that frame, as on any frame buffer)
	logic          r_hit;
	always_comb begin
		r_hit = 1'b0;
		for (int i = 0; i < WQ; i++)
			if ((SW+1)'(i) < w_used && s_line[SW'(w_get + SW'(i))] == r_l) r_hit = 1'b1;
	end
	wire           r_go    = r_act && r_left != 7'd0 && (r_scan || !r_hit);
	wire           w_issue = (mst == M_IDLE) && (w_wait != '0) && !r_go;
	wire           w_free  = (mst == M_WREQ) && m_ack;

	always_ff @(posedge clk) begin
		ddr_dout_ready <= 1'b0;

		// the counts: a slot taken by a first beat, filled, put in a request, written
		w_used <= w_used + ((take_w && !w_open) ? (SW+1)'(1) : '0) - (w_free ? (SW+1)'(mw_k) : '0);
		w_wait <= w_wait + ((take_w && w_end) ? (SW+1)'(1) : '0) - (w_issue ? (SW+1)'(wk) : '0);

		// the assembly of a line onto m_wdata
		a_v  <= a_run;
		a_vj <= a_i;
		if (a_run) begin
			a_i <= a_i + 2'd1;
			if (a_i == 2'd3) a_run <= 1'b0;
		end
		if (a_v) begin
			m_wdata[255 - 64 * a_vj -: 32] <= sw(wq[31:0]);
			m_wdata[223 - 64 * a_vj -: 32] <= sw(wq[63:32]);
		end

		case (mst)
		M_IDLE: begin
			if (r_go) begin
				m_req   <= 1'b1;
				m_we    <= 1'b0;
				m_line  <= 1'b1;
				m_addr  <= {r_l, 3'b000};
				m_nl    <= r_k;
				m_lbe   <= 32'hFFFF_FFFF;
				r_l     <= r_l + 22'(r_k);
				r_left  <= r_left - 7'(r_k);
				mst     <= M_RREQ;
			end
			else if (w_issue) begin
				mw_k    <= wk;
				mw_left <= wk - 4'd1;
				a_slot  <= w_get;
				a_i     <= 2'd0;
				a_run   <= 1'b1;
				m_we    <= 1'b1;
				m_line  <= 1'b1;
				m_addr  <= {s_line[w_get], 3'b000};
				m_nl    <= wk;
				m_lbe   <= s_mask[w_get];
				mst     <= M_WASM;
			end
		end
		M_WASM: if (a_done) begin
			m_req <= 1'b1;
			mst   <= M_WREQ;
		end
		M_WREQ: begin
			// the controller has the line on m_wdata: the next of the run, if any
			if (m_wtake && mw_left != 4'd0) begin
				a_slot  <= a_slot + 1'b1;
				a_i     <= 2'd0;
				a_run   <= 1'b1;
				m_lbe   <= s_mask[SW'(a_slot + 1'b1)];
				mw_left <= mw_left - 4'd1;
			end
			if (m_ack) begin
				m_req <= 1'b0;
				w_get <= w_get + SW'(mw_k);
				mst   <= M_IDLE;
			end
		end
		M_RREQ: if (m_ack) begin
			m_req <= 1'b0;
			mst   <= M_IDLE;
		end
		default: mst <= M_IDLE;
		endcase

		// a read burst: taken, its lines given as they come
		if (take_r) begin
			r_act   <= 1'b1;
			r_l     <= beat_a[26:5];
			r_left  <= 7'((9'(beat_a[4:3]) + 9'(ddr_burstcnt) - 9'd1) >> 2) + 7'd1;
			r_n     <= ddr_burstcnt;
			r_j0    <= beat_a[4:3];
			r_first <= 1'b1;
			r_scan  <= ddr_burstcnt > 8'd4;
		end
		if (m_lvalid && mst == M_RREQ) begin
			lbuf    <= m_rdata;
			d_j     <= r_first ? r_j0 : 2'd0;
			r_first <= 1'b0;
			d_go    <= 1'b1;
		end
		else if (d_go) begin
			ddr_dout       <= {sw(lw1), sw(lw0)};
			ddr_dout_ready <= 1'b1;
			d_j <= d_j + 2'd1;
			r_n <= r_n - 8'd1;
			if (d_j == 2'd3 || r_n == 8'd1) d_go <= 1'b0;
			if (r_n == 8'd1) r_act <= 1'b0;
		end

		if (reset) begin
			mst            <= M_IDLE;
			m_req          <= 1'b0;
			w_get          <= '0;
			w_used         <= '0;
			w_wait         <= '0;
			a_run          <= 1'b0;
			a_v            <= 1'b0;
			r_act          <= 1'b0;
			d_go           <= 1'b0;
			ddr_dout_ready <= 1'b0;
		end
	end

	assign m_be = 4'hF;
	// a read goes first (PRI_READ), a write when every slot is taken
	assign m_pri = (PRI_READ && !m_we) || w_full;

endmodule

`default_nettype wire
