// ============================================================================
// gb_hid.sv: a USB keyboard and a USB or Bluetooth mouse on the Game Bub's
// dock, as the 7300's ADB keyboard and mouse.
//
// The stock firmware gives a core gamepads only. The Minimig Game Bub port's
// firmware forks (apolkosnik/gamebub, apolkosnik/dock-firmware) also write a
// dock keyboard's and mouse's reports into the core's host registers, and
// this core takes them at the same addresses (gb_host):
//
//   0x0000_1030  mouse motion {dy, dx}, signed 16 bit, right and down positive
//   0x0000_1034  mouse buttons: bit 0 left, 1 right, 2 middle
//   0x0000_1038  a key: bits 7:0 its USB HID usage (E0-E7 the modifiers),
//                bit 8 set when pressed, clear when released
//   (0x0000_103C, the wheel, is kept and not used: ADB mice have none)
//
// The fork sends them only to the cores it knows by ID (core.json); for this
// core's it has to be told of it.
//
// They go to MacPPC7300_adb as MiSTer's hps_io gives a PS/2 keyboard and
// mouse (its ps2_key and ps2_mouse, which the ADB devices synchronise):
//
//   ps2_key    [10] toggles an event, [9] pressed, [8] extended (E0), [7:0]
//              the PS/2 set 2 code; a usage with no set 2 code is dropped
//   ps2_mouse  [24] toggles a report, [23:16] Y (up positive), [15:8] X,
//              [7:0] {Y overflow, X overflow, Y sign, X sign, 1, middle,
//              right, left}
//
// Keys wait in a queue of 16 and go a GAP apart, so the ADB side sees each
// toggle; motion is added up between reports (one at most every GAP), each
// report up to 255 counts an axis, the rest kept for the next.
//
// The mouse's motion is scaled first (settings, taking effect at once): each
// USB report's counts an axis times speed (1/4, 1/2, 3/4, 1, 3/2 or 2) times,
// with acceleration on, a gain by the report's size on that axis (1 up to 3
// counts, 3/2 up to 8, 2 up to 16, 3 beyond), in sixteenths, the fraction
// kept for the next report (slow motion is not lost). USB mice count far
// finer than ADB's; Mac OS applies its own curve to what arrives.
//
// SPDX-License-Identifier: GPL-3.0-or-later
// ============================================================================
`default_nettype none

module gb_hid #(
	parameter integer GAP = 100_000             // clocks between events (1 ms at 100 MHz)
)(
	input  wire        clk,
	input  wire        reset,

	// from gb_host: one clock per register write
	input  wire        m_move,                  // 0x1030 written
	input  wire [15:0] m_dx,
	input  wire [15:0] m_dy,
	input  wire        m_btn_wr,                // 0x1034 written
	input  wire  [2:0] m_btn,
	input  wire        k_wr,                    // 0x1038 written
	input  wire  [8:0] k_event,                 // {pressed, usage}
	input  wire  [2:0] m_speed,                 // 0-5: 1/4, 1/2, 3/4, 1, 3/2, 2
	input  wire        m_accel,                 // the gain curve on

	output reg  [10:0] ps2_key = 11'd0,
	output reg  [24:0] ps2_mouse = 25'd0
);

	// ---- USB HID usage -> PS/2 set 2: {valid, extended, code} ----
	function [9:0] set2(input [7:0] u);
		case (u)
			8'h04: set2 = {2'b10, 8'h1C}; 8'h05: set2 = {2'b10, 8'h32}; 8'h06: set2 = {2'b10, 8'h21};
			8'h07: set2 = {2'b10, 8'h23}; 8'h08: set2 = {2'b10, 8'h24}; 8'h09: set2 = {2'b10, 8'h2B};
			8'h0A: set2 = {2'b10, 8'h34}; 8'h0B: set2 = {2'b10, 8'h33}; 8'h0C: set2 = {2'b10, 8'h43};
			8'h0D: set2 = {2'b10, 8'h3B}; 8'h0E: set2 = {2'b10, 8'h42}; 8'h0F: set2 = {2'b10, 8'h4B};
			8'h10: set2 = {2'b10, 8'h3A}; 8'h11: set2 = {2'b10, 8'h31}; 8'h12: set2 = {2'b10, 8'h44};
			8'h13: set2 = {2'b10, 8'h4D}; 8'h14: set2 = {2'b10, 8'h15}; 8'h15: set2 = {2'b10, 8'h2D};
			8'h16: set2 = {2'b10, 8'h1B}; 8'h17: set2 = {2'b10, 8'h2C}; 8'h18: set2 = {2'b10, 8'h3C};
			8'h19: set2 = {2'b10, 8'h2A}; 8'h1A: set2 = {2'b10, 8'h1D}; 8'h1B: set2 = {2'b10, 8'h22};
			8'h1C: set2 = {2'b10, 8'h35}; 8'h1D: set2 = {2'b10, 8'h1A};
			8'h1E: set2 = {2'b10, 8'h16}; 8'h1F: set2 = {2'b10, 8'h1E}; 8'h20: set2 = {2'b10, 8'h26};
			8'h21: set2 = {2'b10, 8'h25}; 8'h22: set2 = {2'b10, 8'h2E}; 8'h23: set2 = {2'b10, 8'h36};
			8'h24: set2 = {2'b10, 8'h3D}; 8'h25: set2 = {2'b10, 8'h3E}; 8'h26: set2 = {2'b10, 8'h46};
			8'h27: set2 = {2'b10, 8'h45};
			8'h28: set2 = {2'b10, 8'h5A};   // Return
			8'h29: set2 = {2'b10, 8'h76};   // Escape
			8'h2A: set2 = {2'b10, 8'h66};   // Backspace (Delete)
			8'h2B: set2 = {2'b10, 8'h0D};   // Tab
			8'h2C: set2 = {2'b10, 8'h29};   // Space
			8'h2D: set2 = {2'b10, 8'h4E}; 8'h2E: set2 = {2'b10, 8'h55}; 8'h2F: set2 = {2'b10, 8'h54};
			8'h30: set2 = {2'b10, 8'h5B}; 8'h31: set2 = {2'b10, 8'h5D}; 8'h32: set2 = {2'b10, 8'h5D};
			8'h33: set2 = {2'b10, 8'h4C}; 8'h34: set2 = {2'b10, 8'h52}; 8'h35: set2 = {2'b10, 8'h0E};
			8'h36: set2 = {2'b10, 8'h41}; 8'h37: set2 = {2'b10, 8'h49}; 8'h38: set2 = {2'b10, 8'h4A};
			8'h39: set2 = {2'b10, 8'h58};   // Caps Lock
			8'h3A: set2 = {2'b10, 8'h05}; 8'h3B: set2 = {2'b10, 8'h06}; 8'h3C: set2 = {2'b10, 8'h04};
			8'h3D: set2 = {2'b10, 8'h0C}; 8'h3E: set2 = {2'b10, 8'h03}; 8'h3F: set2 = {2'b10, 8'h0B};
			8'h40: set2 = {2'b10, 8'h83}; 8'h41: set2 = {2'b10, 8'h0A}; 8'h42: set2 = {2'b10, 8'h01};
			8'h43: set2 = {2'b10, 8'h09}; 8'h44: set2 = {2'b10, 8'h78}; 8'h45: set2 = {2'b10, 8'h07};
			8'h46: set2 = {2'b11, 8'h7C};   // Print Screen
			8'h47: set2 = {2'b10, 8'h7E};   // Scroll Lock
			8'h49: set2 = {2'b11, 8'h70};   // Insert (Help)
			8'h4A: set2 = {2'b11, 8'h6C};   // Home
			8'h4B: set2 = {2'b11, 8'h7D};   // Page Up
			8'h4C: set2 = {2'b11, 8'h71};   // Delete (forward)
			8'h4D: set2 = {2'b11, 8'h69};   // End
			8'h4E: set2 = {2'b11, 8'h7A};   // Page Down
			8'h4F: set2 = {2'b11, 8'h74};   // Right
			8'h50: set2 = {2'b11, 8'h6B};   // Left
			8'h51: set2 = {2'b11, 8'h72};   // Down
			8'h52: set2 = {2'b11, 8'h75};   // Up
			8'h53: set2 = {2'b10, 8'h77};   // Num Lock (Clear)
			8'h54: set2 = {2'b11, 8'h4A};   // keypad /
			8'h55: set2 = {2'b10, 8'h7C}; 8'h56: set2 = {2'b10, 8'h7B}; 8'h57: set2 = {2'b10, 8'h79};
			8'h58: set2 = {2'b11, 8'h5A};   // keypad Enter
			8'h59: set2 = {2'b10, 8'h69}; 8'h5A: set2 = {2'b10, 8'h72}; 8'h5B: set2 = {2'b10, 8'h7A};
			8'h5C: set2 = {2'b10, 8'h6B}; 8'h5D: set2 = {2'b10, 8'h73}; 8'h5E: set2 = {2'b10, 8'h74};
			8'h5F: set2 = {2'b10, 8'h6C}; 8'h60: set2 = {2'b10, 8'h75}; 8'h61: set2 = {2'b10, 8'h7D};
			8'h62: set2 = {2'b10, 8'h70}; 8'h63: set2 = {2'b10, 8'h71};
			8'h64: set2 = {2'b10, 8'h61};   // the ISO key beside left Shift
			8'h65: set2 = {2'b11, 8'h2F};   // Menu (the power key)
			8'h66: set2 = {2'b11, 8'h37};   // Power
			8'h67: set2 = {2'b10, 8'h0F};   // keypad =
			8'h68: set2 = {2'b10, 8'h08}; 8'h69: set2 = {2'b10, 8'h10}; 8'h6A: set2 = {2'b10, 8'h18};   // F13-F15
			8'hE0: set2 = {2'b10, 8'h14};   // left Control
			8'hE1: set2 = {2'b10, 8'h12};   // left Shift
			8'hE2: set2 = {2'b10, 8'h11};   // left Alt (Command, as MacPPC7300_adb maps it)
			8'hE3: set2 = {2'b11, 8'h1F};   // left GUI (Option)
			8'hE4: set2 = {2'b11, 8'h14};   // right Control
			8'hE5: set2 = {2'b10, 8'h59};   // right Shift
			8'hE6: set2 = {2'b11, 8'h11};   // right Alt
			8'hE7: set2 = {2'b11, 8'h27};   // right GUI
			default: set2 = 10'd0;
		endcase
	endfunction

	// ---- the keys' queue ----
	reg  [9:0] kq [0:15];                    // {pressed, extended, code}
	reg  [4:0] kq_w = 5'd0, kq_r = 5'd0;
	wire [9:0] k_map = set2(k_event[7:0]);
	wire       kq_full = (kq_w[4] != kq_r[4]) && (kq_w[3:0] == kq_r[3:0]);

	// ---- the mouse's sums ----
	reg  signed [17:0] sx = 18'sd0, sy = 18'sd0;   // right and down positive
	reg         [2:0]  btn = 3'd0, btn_sent = 3'd0;

	function signed [8:0] clamp9(input signed [17:0] v);
		clamp9 = (v > 18'sd255) ? 9'sd255 : (v < -18'sd255) ? -9'sd255 : v[8:0];
	endfunction
	wire signed [8:0] cx = clamp9(sx);
	wire signed [8:0] cy = clamp9(sy);
	wire signed [8:0] py = -cy;                    // PS/2: up positive

	reg [20:0] gap = 21'd0;

	// ---- the motion scaled: a report's counts x speed x gain, in sixteenths ----
	function [3:0] speed4(input [2:0] s);           // speed in quarters
		case (s)
			3'd0: speed4 = 4'd1;  3'd1: speed4 = 4'd2;  3'd2: speed4 = 4'd3;
			3'd4: speed4 = 4'd6;  3'd5: speed4 = 4'd8;  default: speed4 = 4'd4;
		endcase
	endfunction
	function [3:0] gain4(input signed [15:0] d, input acc);   // gain in quarters
		reg [15:0] a;
		a = d[15] ? -d : d;
		gain4 = !acc ? 4'd4 : (a <= 16'd3) ? 4'd4 : (a <= 16'd8) ? 4'd6 : (a <= 16'd16) ? 4'd8 : 4'd12;
	endfunction
	reg               mv1 = 1'b0;                  // stage 1: the product
	reg  signed [23:0] px1, py1;
	reg  signed [23:0] rx = 24'sd0, ry = 24'sd0;   // the fractions kept (0-15)
	wire signed [23:0] ax = rx + px1, ay = ry + py1;
	wire signed [17:0] dxs = 18'(ax >>> 4), dys = 18'(ay >>> 4);
	// (the factors as 8-bit values: their product, up to 96, kept whole)
	wire [7:0] kx = {4'd0, speed4(m_speed)} * {4'd0, gain4(m_dx, m_accel)};
	wire [7:0] ky = {4'd0, speed4(m_speed)} * {4'd0, gain4(m_dy, m_accel)};
	always @(posedge clk) begin
		mv1 <= m_move;
		px1 <= $signed(m_dx) * $signed({1'b0, kx});
		py1 <= $signed(m_dy) * $signed({1'b0, ky});
		if (reset) begin rx <= 24'sd0; ry <= 24'sd0; end
		else if (mv1) begin rx <= {20'd0, ax[3:0]}; ry <= {20'd0, ay[3:0]}; end
	end

	always @(posedge clk) begin
		if (reset) begin
			kq_w     <= 5'd0;
			kq_r     <= 5'd0;
			sx       <= 18'sd0;
			sy       <= 18'sd0;
			btn      <= 3'd0;
			btn_sent <= 3'd0;
			gap      <= 21'd0;
		end else begin
			if (k_wr && k_map[9] && !kq_full) begin
				kq[kq_w[3:0]] <= {k_event[8], k_map[8:0]};
				kq_w <= kq_w + 5'd1;
			end
			if (m_btn_wr) btn <= m_btn;

			if (gap != 21'd0)
				gap <= gap - 21'd1;
			else if (kq_r != kq_w) begin
				ps2_key <= {~ps2_key[10], kq[kq_r[3:0]]};
				kq_r    <= kq_r + 5'd1;
				gap     <= 21'(GAP);
			end else if (sx != 18'sd0 || sy != 18'sd0 || btn != btn_sent) begin
				ps2_mouse <= {~ps2_mouse[24], py[7:0], cx[7:0],
				              2'b00, py[8], cx[8], 1'b1, btn[2], btn[1], btn[0]};
				btn_sent  <= btn;
				gap       <= 21'(GAP);
			end

			// motion added after the report's own part has come off
			if (gap == 21'd0 && kq_r == kq_w && (sx != 18'sd0 || sy != 18'sd0 || btn != btn_sent)) begin
				sx <= sx - {{9{cx[8]}}, cx} + (mv1 ? dxs : 18'sd0);
				sy <= sy - {{9{cy[8]}}, cy} + (mv1 ? dys : 18'sd0);
			end else if (mv1) begin
				sx <= sx + dxs;
				sy <= sy + dys;
			end
		end
	end

endmodule

`default_nettype wire
