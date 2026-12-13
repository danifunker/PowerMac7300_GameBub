// ============================================================================
// gb_fb.sv: the Pippin's picture, two frames of 640 x 480 kept by the core in
// the board's asynchronous SRAM and block RAM, shown through the framework's
// external picture (patches/framework 0003, 0005: ownFrames).
//
// Adapted from the Minimig Game Bub port's gb_fb.sv (apolkosnik/Minimig_GameBub
// 96a2d95, GPL-3.0-or-later): the same SRAM timing, write queue, scan-line
// fetcher and line buffers, for one picture size and 8 bits a pixel.
//
// Why: two frames of 640 x 480 at 8 bits are 4.9 Mbit, more than the FPGA's
// block RAM left beside the machine. Two frames are needed: the handheld's
// panel is scanned in columns of the landscape picture while the Pippin draws
// rows, so one frame written while it is shown would have a diagonal seam.
//
// Pixels: RGB 3-3-2, from the machine's 24-bit colour with a 4 x 4 ordered
// dither (in the writer, which knows each pixel's place). Two pixels make a
// word, the even (left) one in bits 15:8. (A later version keeps Taos's CLUT
// index in 8-bit modes, for exact colour: docs/PORT_PLAN.md section 4.)
//
// Where a word is: q = frame * 153,600 + line * 320 + column / 2.
//   q < 262,144   the SRAM's word q
//   otherwise     block RAM, 45,056 words in three memories of 32,768, 8,192
//                 and 4,096 (Vivado rounds a memory's depth up to a power of
//                 two, and these three add up exactly)
//
// Everything but the screen's side runs in one clock, clk (the memory clock,
// 100 MHz): the pixel stream comes in it, and the SRAM is driven from it as
// the Minimig and 3DO ports drive it, three clocks a word:
//   - every pin from a register in its I/O block, WE from an ODDR, the data
//     bus direction from one register;
//   - write: address, data and byte enables for three clocks, WE low from
//     the middle of the first to the end of the second (15 ns);
//   - read: address with OE low for three clocks, the data taken at the edge
//     that ends them (30 ns after the address leaves its I/O block);
//   - one idle clock (OE high, the FPGA not driving) wherever a write follows
//     a read or a read a write.
// Words in block RAM take the same three clocks, with WE kept high. Writes
// wait in a queue of eight: reads go on until four wait, then all of them are
// written. A word comes every eight clocks at most (VGA's 25.2 MHz dots, two
// to a word), which is a write, a read and their two idle clocks.
//
// Showing (clk_av, the pixel clock of the screen shown): the framework names
// a pixel every clock (av_x, av_y) and takes its colour 12 clocks later
// (VideoV0.externalLatency). Neither screen can be fed from the SRAM pixel by
// pixel, so the scan lines are read ahead into four line buffers (block RAM
// written in clk, read in clk_av):
//   - the panel (av_hdmi low): a scan line is a column of the picture, av_x
//     (0..639), shown on rows av_y 0..479 one to one. A word holds two
//     columns, so the fetcher's scan line is a pair of columns: 480 words;
//   - HDMI (1280 x 720): a scan line is a line of the picture, 320 words,
//     shown 4:3 in the middle: rows y * 2 / 3, columns (x - 160) * 2 / 3 for
//     x in 160..1119, black either side.
// At av_sync (a frame of the screen begins) the frame to show is taken and its
// first four scan lines are fetched. A scan line is fetched once the one four
// before it is no longer needed. Scan line L is in buffer L mod 4.
//
// SPDX-License-Identifier: GPL-3.0-or-later
// ============================================================================
`default_nettype none

module gb_fb
(
	// the pixel stream and the SRAM (clk: the memory clock)
	input  wire        clk,
	input  wire        reset,
	input  wire        px_de,          // a pixel (a strobe of clk)
	input  wire [23:0] px_rgb,         // red 23:16, green 15:8, blue 7:0
	input  wire        px_hblank,
	input  wire        px_vblank,
	input  wire        wr_frame,       // the framework: the frame these pixels belong to
	input  wire        wr_drop,        // and whether they are thrown away

	output wire        sram_ceN,
	output wire        sram_weN,
	output wire        sram_oeN,
	output wire  [1:0] sram_writeMaskN,
	output wire [17:0] sram_address,
	input  wire [15:0] sram_dataIn,
	output wire [15:0] sram_dataOut,
	output wire        sram_dataDir,

	// the framework's external picture (clk_av)
	input  wire        clk_av,
	input  wire        av_hdmi,
	input  wire        av_sync,
	input  wire        av_frame,
	input  wire [10:0] av_x,
	input  wire  [9:0] av_y,
	output reg  [23:0] av_color = 24'd0,

	// observation
	output reg  [15:0] dbg_lines = 16'd0,     // scan lines fetched
	output reg  [15:0] dbg_late = 16'd0,      // scan lines needed before they were fetched
	output reg         dbg_overflow = 1'b0    // a word found the write queue full
);

	localparam int W     = 640;
	localparam int H     = 480;
	localparam int WPL   = W / 2;                 // words a line
	localparam [18:0] FRAME = 19'(WPL * H);       // words from frame 0 to frame 1
	localparam [18:0] SRAM_WORDS = 19'd262144;

	// =======================================================================
	// the pixel stream: where each pixel goes, dithered to 3-3-2
	// =======================================================================
	reg        hb_d = 1'b1;
	reg  [9:0] w_x = 10'd0;          // this pixel's column
	reg  [9:0] w_y = 10'd0;          // this line
	reg [18:0] w_row = 19'd0;        // the line's first word
	reg  [7:0] w_even = 8'd0;        // the pair's first pixel, waiting for the second
	reg        w_push = 1'b0;
	reg [18:0] w_q = 19'd0;
	reg [15:0] w_d = 16'd0;

	// 4 x 4 ordered dither (Bayer), thresholds 0..15
	function automatic [3:0] bayer(input [1:0] x, input [1:0] y);
		case ({y, x})
			4'h0: bayer = 4'd0;  4'h1: bayer = 4'd8;  4'h2: bayer = 4'd2;  4'h3: bayer = 4'd10;
			4'h4: bayer = 4'd12; 4'h5: bayer = 4'd4;  4'h6: bayer = 4'd14; 4'h7: bayer = 4'd6;
			4'h8: bayer = 4'd3;  4'h9: bayer = 4'd11; 4'hA: bayer = 4'd1;  4'hB: bayer = 4'd9;
			4'hC: bayer = 4'd15; 4'hD: bayer = 4'd7;  4'hE: bayer = 4'd13; 4'hF: bayer = 4'd5;
		endcase
	endfunction
	// a component with t (0..15) sixteenths of its step added, then cut to n bits
	function automatic [2:0] dith3(input [7:0] c, input [3:0] t);
		reg [8:0] s;
		s = {1'b0, c} + {4'd0, t, 1'b0};             // step 32: t * 2
		dith3 = s[8] ? 3'd7 : s[7:5];
	endfunction
	function automatic [1:0] dith2(input [7:0] c, input [3:0] t);
		reg [8:0] s;
		s = {1'b0, c} + {3'd0, t, 2'b00};            // step 64: t * 4
		dith2 = s[8] ? 2'd3 : s[7:6];
	endfunction

	wire [3:0] t   = bayer(w_x[1:0], w_y[1:0]);
	wire [7:0] px8 = {dith3(px_rgb[23:16], t), dith3(px_rgb[15:8], t), dith2(px_rgb[7:0], t)};
	wire       w_in = (w_y < 10'(H)) && (w_x < 10'(W));

	always @(posedge clk) begin
		hb_d   <= px_hblank;
		w_push <= 1'b0;
		if (reset || px_vblank) begin
			w_x   <= 10'd0;
			w_y   <= 10'd0;
			w_row <= 19'd0;
		end
		else if (px_hblank) begin
			// a line ends when hblank rises, as the framework counts it
			if (!hb_d && w_x != 10'd0) begin
				w_x   <= 10'd0;
				w_y   <= w_y + 1'd1;
				w_row <= w_row + 19'(WPL);
			end
		end
		else if (px_de) begin
			if (w_in) begin
				if (!w_x[0]) w_even <= px8;
				else if (!wr_drop) begin
					w_q    <= (wr_frame ? FRAME : 19'd0) + w_row + {10'd0, w_x[9:1]};
					w_d    <= {w_even, px8};
					w_push <= 1'b1;
				end
			end
			if (w_x != 10'h3FF) w_x <= w_x + 1'd1;
		end
	end

	// =======================================================================
	// the request from the screen's side (clk_av registers, taken in clk
	// after the toggle; held from one scan line's start to the next)
	// =======================================================================
	reg        q_tgl = 1'b0;
	(* dont_touch = "true" *) reg       q_new = 1'b0;     // a frame of the screen begins
	(* dont_touch = "true" *) reg       q_hdmi = 1'b0;
	(* dont_touch = "true" *) reg       q_frame = 1'b0;
	(* dont_touch = "true" *) reg [8:0] q_need = 9'd0;    // the first scan line still needed

	// =======================================================================
	// the memories and the SRAM pins (clk)
	// =======================================================================
	// write queue: {address, word}
	reg [34:0] fifo [0:7];
	reg  [3:0] f_wp = 4'd0, f_rp = 4'd0;
	wire [3:0] f_level = f_wp - f_rp;
	wire [34:0] f_head = fifo[f_rp[2:0]];
	wire        f_hi   = f_head[34:16] >= SRAM_WORDS;   // the word is in block RAM
	reg        draining = 1'b0;

	// block RAM: the words past the SRAM's 262,144
	reg [15:0] bh0 [0:32767];        // words 262,144 on: the first 32,768,
	reg [15:0] bh1 [0:8191];         // the next 8,192,
	reg [15:0] bh2 [0:4095];         // the last 4,096
	reg        bh_we = 1'b0;
	reg [15:0] bh_wa, bh_ra;         // the word's place past the SRAM (0..45,055)
	reg [15:0] b_wd;
	reg [15:0] bh0_q, bh1_q, bh2_q;
	// (bh_ra as the memories took it)
	reg [15:0] bh_ra1;
	wire [15:0] bh_q = !bh_ra1[15] ? bh0_q : !bh_ra1[13] ? bh1_q : bh2_q;
	reg [14:0] bh0_wa1, bh0_ra1;
	reg [12:0] bh1_wa1, bh1_ra1;
	reg [11:0] bh2_wa1, bh2_ra1;
	reg [15:0] bh0_wd1, bh1_wd1, bh2_wd1;
	reg        bh0_we1 = 1'b0, bh1_we1 = 1'b0, bh2_we1 = 1'b0;
	always @(posedge clk) begin
		bh_ra1  <= bh_ra;
		bh0_wa1 <= bh_wa[14:0];   bh0_ra1 <= bh_ra[14:0];   bh0_wd1 <= b_wd;
		bh1_wa1 <= bh_wa[12:0];   bh1_ra1 <= bh_ra[12:0];   bh1_wd1 <= b_wd;
		bh2_wa1 <= bh_wa[11:0];   bh2_ra1 <= bh_ra[11:0];   bh2_wd1 <= b_wd;
		bh0_we1 <= bh_we && !bh_wa[15];
		bh1_we1 <= bh_we && (bh_wa[15:13] == 3'b100);
		bh2_we1 <= bh_we && (bh_wa[15:12] == 4'b1010);
	end
	always @(posedge clk) begin
		if (bh0_we1) bh0[bh0_wa1] <= bh0_wd1;
		bh0_q <= bh0[bh0_ra1];
	end
	always @(posedge clk) begin
		if (bh1_we1) bh1[bh1_wa1] <= bh1_wd1;
		bh1_q <= bh1[bh1_ra1];
	end
	always @(posedge clk) begin
		if (bh2_we1) bh2[bh2_wa1] <= bh2_wd1;
		bh2_q <= bh2[bh2_ra1];
	end

	// the line buffers: scan line L mod 4, word of the scan line
	reg [15:0] lbuf [0:2047];
	reg        lb_we = 1'b0;
	reg [10:0] lb_wa;
	reg [15:0] lb_wd;
	always @(posedge clk) if (lb_we) lbuf[lb_wa] <= lb_wd;

	// SRAM pins: plan registers, then the registers in the I/O blocks
	reg [17:0] p_addr = 18'd0;
	reg [15:0] p_data = 16'd0;
	reg  [1:0] p_mask = 2'b11;
	reg        p_oe_n = 1'b1, p_dir = 1'b0, p_we1 = 1'b1, p_we2 = 1'b1;

	(* IOB = "TRUE" *) reg [17:0] o_addr = 18'd0;
	(* IOB = "TRUE" *) reg [15:0] o_data = 16'd0;
	(* IOB = "TRUE" *) reg  [1:0] o_mask = 2'b11;
	(* IOB = "TRUE" *) reg        o_oe_n = 1'b1;
	(* IOB = "TRUE" *) reg [15:0] i_data = 16'd0;
	reg        o_dir = 1'b0;
	always @(posedge clk) begin
		o_addr <= p_addr;
		o_data <= p_data;
		o_mask <= p_mask;
		o_oe_n <= p_oe_n;
		o_dir  <= p_dir;
		i_data <= sram_dataIn;
	end
	ODDR #(
		.DDR_CLK_EDGE("SAME_EDGE"),
		.INIT(1'b1),
		.SRTYPE("SYNC")
	) we_oddr (
		.Q (sram_weN),
		.C (clk),
		.CE(1'b1),
		.D1(p_we1),
		.D2(p_we2),
		.R (1'b0),
		.S (1'b0)
	);
	assign sram_ceN        = 1'b0;
	assign sram_oeN        = o_oe_n;
	assign sram_writeMaskN = o_mask;
	assign sram_address    = o_addr;
	assign sram_dataOut    = o_data;
	assign sram_dataDir    = o_dir;

	// the fetcher: scan lines of the frame shown, in order
	(* ASYNC_REG = "TRUE" *) reg [2:0] r_ts = 3'd0;
	reg        g_valid = 1'b0;       // a frame to fetch from
	reg        g_hdmi = 1'b0;
	reg        g_frame = 1'b0;
	reg  [8:0] g_need = 9'd0;
	reg  [8:0] g_line = 9'd0;        // the scan line being fetched
	reg  [8:0] g_k = 9'd0;           // its next word
	reg [18:0] g_a = 19'd0;          // that word in the frame
	reg [18:0] g_rowbase = 19'd0;    // HDMI: the line's first word
	reg        g_setup = 1'b0;       // the next scan line's first address is being made

	wire [8:0] g_lines = g_hdmi ? 9'(H) : 9'(WPL);     // scan lines of a frame
	wire [8:0] g_count = g_hdmi ? 9'(WPL) : 9'(H);     // words of a scan line
	wire       rd_work = g_valid && !g_setup && (g_line < g_lines) &&
	                     ({1'b0, g_line} < {1'b0, g_need} + 10'd4);

	// one word at a time, three clocks each
	localparam [1:0] S_IDLE = 2'd0, S_GAP = 2'd1, S_OP = 2'd2;
	reg  [1:0] st = S_IDLE;
	reg  [1:0] ph = 2'd0;
	reg        cur_wr = 1'b0;        // the word in progress is written to the SRAM
	reg        last_we = 1'b0;       // the bus as the last word left it: 1 written

	wire       boundary = (st != S_OP) || (ph == 2'd2);
	wire       want_wr  = (f_level != 4'd0) && (f_level >= 4'd4 || draining || !rd_work);
	wire       want_rd  = rd_work && !want_wr;
	wire [18:0] rd_q    = g_frame ? g_a + FRAME : g_a;
	wire        rd_hi   = rd_q >= SRAM_WORDS;
	wire [18:0] rd_h    = rd_q - SRAM_WORDS;
	wire [18:0] wr_h    = f_head[34:16] - SRAM_WORDS;

	// a read's way to the line buffer: the block RAM's word held three clocks
	// after it starts, the SRAM's taken five clocks after
	reg  [4:0] due = 5'd0;
	reg [11:0] tag [0:4];            // in block RAM, buffer, word of the scan line
	reg [15:0] hold_bh;

	always @(posedge clk) begin
		reg start_rd;
		start_rd = 1'b0;

		// ---- words from the stream into the queue
		if (w_push) begin
			if (f_level == 4'd8) dbg_overflow <= 1'b1;
			else begin
				fifo[f_wp[2:0]] <= {w_q, w_d};
				f_wp <= f_wp + 1'd1;
			end
		end
		if (f_level >= 4'd4) draining <= 1'b1;
		else if (f_level == 4'd0) draining <= 1'b0;

		// ---- the word in progress
		bh_we <= 1'b0;
		if (g_setup) begin
			g_a     <= g_hdmi ? g_rowbase : {10'd0, g_line};
			g_setup <= 1'b0;
		end

		if (st == S_OP && ph == 2'd0) begin
			ph <= 2'd1;
			if (cur_wr) begin p_we1 <= 1'b0; p_we2 <= 1'b0; end   // low through the second clock
		end
		else if (st == S_OP && ph == 2'd1) begin
			ph <= 2'd2;
			p_we1 <= 1'b1; p_we2 <= 1'b1;                          // up at the start of the third
		end
		else if (boundary) begin
			p_we1 <= 1'b1; p_we2 <= 1'b1;
			if (!want_wr && !want_rd) st <= S_IDLE;
			else if (st != S_GAP && want_wr != last_we) begin
				// the bus turns: nobody drives it for a clock
				st     <= S_GAP;
				p_dir  <= 1'b0;
				p_oe_n <= 1'b1;
				p_mask <= 2'b11;
			end
			else begin
				st      <= S_OP;
				ph      <= 2'd0;
				last_we <= want_wr;
				if (want_wr) begin
					f_rp   <= f_rp + 1'd1;
					cur_wr <= !f_hi;
					p_addr <= f_head[33:16];
					p_data <= f_head[15:0];
					p_mask <= f_hi ? 2'b11 : 2'b00;
					p_dir  <= 1'b1;
					p_oe_n <= 1'b1;
					p_we1  <= 1'b1;
					p_we2  <= f_hi;                // falls in the middle of the first clock
					b_wd   <= f_head[15:0];
					bh_wa  <= wr_h[15:0];
					bh_we  <= f_hi;
				end
				else begin
					cur_wr <= 1'b0;
					p_addr <= rd_q[17:0];
					p_mask <= 2'b00;
					p_dir  <= 1'b0;
					p_oe_n <= 1'b0;
					bh_ra  <= rd_h[15:0];
					start_rd = 1'b1;
					tag[0] <= {rd_hi, g_line[1:0], g_k};
					if (g_k == g_count - 1'd1) begin
						g_k       <= 9'd0;
						g_line    <= g_line + 1'd1;
						g_rowbase <= g_rowbase + 19'(WPL);
						g_setup   <= 1'b1;
						dbg_lines <= dbg_lines + 1'd1;
					end
					else begin
						g_k <= g_k + 1'd1;
						g_a <= g_a + (g_hdmi ? 19'd1 : 19'(WPL));
					end
				end
			end
		end

		// ---- reads on their way
		due <= {due[3:0], start_rd};
		for (int i = 1; i < 5; i++) tag[i] <= tag[i - 1];
		if (due[2]) hold_bh <= bh_q;
		lb_we <= due[4];
		lb_wa <= tag[4][10:0];
		lb_wd <= tag[4][11] ? hold_bh : i_data;

		// ---- the screen's requests
		r_ts <= {r_ts[1:0], q_tgl};
		if (r_ts[2] != r_ts[1]) begin
			if (q_new) begin
				// a frame of the screen: from its first scan line (a read on
				// its way still lands in its buffer, before the new line's)
				g_valid   <= 1'b1;
				g_hdmi    <= q_hdmi;
				g_frame   <= q_frame;
				g_need    <= q_need;
				g_line    <= q_need;
				g_k       <= 9'd0;
				g_a       <= {10'd0, q_need};
				g_rowbase <= 19'd0;
				g_setup   <= 1'b0;
			end
			else begin
				g_need <= q_need;
				if (g_valid && !(g_line > q_need) && ~&dbg_late) dbg_late <= dbg_late + 1'd1;
			end
		end

		if (reset) begin
			st       <= S_IDLE;
			p_oe_n   <= 1'b1;
			p_dir    <= 1'b0;
			p_mask   <= 2'b11;
			p_we1    <= 1'b1;
			p_we2    <= 1'b1;
			last_we  <= 1'b0;
			due      <= 5'd0;
			lb_we    <= 1'b0;
			bh_we    <= 1'b0;
			f_wp     <= 4'd0;
			f_rp     <= 4'd0;
			draining <= 1'b0;
			g_valid  <= 1'b0;
		end
	end

	// =======================================================================
	// the screen (clk_av)
	// =======================================================================
	reg [10:0] x1 = 11'd0;
	reg  [9:0] y1 = 10'd0;
	reg        sync_d = 1'b0;
	reg        a_hdmi = 1'b0;
	reg  [8:0] need = 9'd0;          // the scan line being shown
	reg        q_go = 1'b0;

	// HDMI: the picture's line (y * 2 / 3) and column ((x - 160) * 2 / 3) that
	// the screen's line y1 and column x1 show. 43,691 / 65,536 is 2 / 3 closely
	// enough that the floor is exact for every line and column of the 720p
	// frame.
	reg [25:0] s_prod;
	reg  [8:0] s_line = 9'd0;
	reg        s_ok = 1'b0;
	reg        s_ok1 = 1'b0;

	wire       pcol_ok   = x1 < 11'(W);
	wire       adv_panel = !a_hdmi && pcol_ok && (x1[9:1] == need + 9'd1);
	wire       adv_hdmi  = a_hdmi && s_ok && (s_line == need + 9'd1);

	always @(posedge clk_av) begin
		x1     <= av_x;
		y1     <= av_y;
		sync_d <= av_sync;
		q_go   <= 1'b0;
		if (q_go) q_tgl <= ~q_tgl;

		s_prod <= 26'(y1 * 26'd43691);
		s_ok1  <= (y1 < 10'd720);
		s_line <= s_prod[24:16];
		s_ok   <= s_ok1 && (y1 < 10'd720);

		if (av_sync && !sync_d) begin
			a_hdmi  <= av_hdmi;
			need    <= 9'd0;
			s_ok    <= 1'b0;
			s_ok1   <= 1'b0;
			q_new   <= 1'b1;
			q_hdmi  <= av_hdmi;
			q_frame <= av_frame;
			q_need  <= 9'd0;
			q_go    <= 1'b1;
		end
		else if (!q_go && (adv_panel || adv_hdmi)) begin
			need   <= need + 1'd1;
			q_new  <= 1'b0;
			q_need <= need + 1'd1;
			q_go   <= 1'b1;
		end
	end

	// the pixels: 12 registers from av_x / av_y to av_color
	wire [10:0] hx      = x1 - 11'd160;
	wire [26:0] col_p   = hx * 16'd43691;
	wire  [9:0] col_h   = col_p[25:16];                // (x - 160) * 2 / 3: 0..639
	reg  [10:0] p2_a;
	reg         p2_lo, p2_in;
	reg  [15:0] p3_q, p4_q;
	reg         p3_lo, p4_lo, p3_in, p4_in;
	reg  [23:0] p_c [5:11];
	wire  [7:0] p4_px = p4_lo ? p4_q[7:0] : p4_q[15:8];

	always @(posedge clk_av) begin
		if (a_hdmi) begin
			p2_a  <= {s_line[1:0], col_h[9:1]};
			p2_lo <= col_h[0];
			p2_in <= s_ok && (x1 >= 11'd160) && (x1 < 11'd1120);
		end
		else begin
			p2_a  <= {x1[2:1], y1[8:0]};
			p2_lo <= x1[0];
			p2_in <= pcol_ok && (y1 < 10'(H));
		end
		p3_q  <= lbuf[p2_a];
		p3_lo <= p2_lo;
		p3_in <= p2_in;
		p4_q  <= p3_q;
		p4_lo <= p3_lo;
		p4_in <= p3_in;
		p_c[5] <= !p4_in ? 24'd0 :
		          {p4_px[7:5], p4_px[7:5], p4_px[7:6],
		           p4_px[4:2], p4_px[4:2], p4_px[4:3],
		           p4_px[1:0], p4_px[1:0], p4_px[1:0], p4_px[1:0]};
		for (int i = 6; i < 12; i++) p_c[i] <= p_c[i - 1];
		av_color <= p_c[11];
	end

endmodule

`default_nettype wire
