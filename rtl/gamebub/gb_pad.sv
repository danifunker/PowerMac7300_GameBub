// ============================================================================
// gb_pad.sv: the Game Bub's buttons as the Pippin's AppleJack (Pippin_adb's
// joy: MiSTer's joystick_0 bits and the left stick, which is the trackball).
//
//   D-pad          the AppleJack's D-pad, or in trackball mode the trackball
//                  (slow at first, full speed after half a second held)
//   A B X Y        Green Red Blue Yellow (Green is also the trackball's click)
//   L R            the shoulder buttons; both together: Diamond
//   Start Select   Circle Square; both together: trackball mode on or off
//
// Start and Select alone reach the Pippin HOLD_CLKS late (60 ms), so that
// pressing them together never sends a stray Circle or Square; a shorter
// tap is still sent, for HOLD_CLKS. After a combination, neither counts
// again until both are up. L and R go straight through; while both are held,
// only Diamond is pressed.
//
// SPDX-License-Identifier: GPL-3.0-or-later
// ============================================================================
`default_nettype none

module gb_pad #(
	parameter int unsigned HOLD_CLKS = 6_000_000,   // 60 ms at 100 MHz
	parameter int unsigned RAMP_SH   = 20           // the trackball's speed steps every 2^20 clocks (10.5 ms)
)(
	input  wire        clk,
	input  wire        b_a, b_b, b_x, b_y, b_up, b_down, b_left, b_right,
	input  wire        b_l, b_r, b_start, b_select,
	output reg  [15:0] joystick = 16'd0,  // {3'd0, Square, Diamond, Circle, R, L, Yellow, Blue, Red, Green, up, down, left, right}
	output reg  [15:0] stick    = 16'd0,  // the left stick {Y, X}, signed: the trackball
	output reg         ball_mode = 1'b0
);

	// ---- Start and Select ----
	localparam [2:0] C_IDLE = 3'd0, C_WAIT = 3'd1, C_PASS = 3'd2, C_LATCH = 3'd3, C_TAP = 3'd4;
	reg  [2:0]  cs = C_IDLE;
	reg  [22:0] ct = 23'd0;
	reg         w_st = 1'b0, w_se = 1'b0;  // which one started the wait
	reg         o_st = 1'b0, o_se = 1'b0;

	always @(posedge clk) begin
		case (cs)
		C_IDLE: begin
			o_st <= 1'b0;
			o_se <= 1'b0;
			ct   <= 23'd0;
			if (b_start && b_select) begin
				ball_mode <= ~ball_mode;
				cs        <= C_LATCH;
			end else if (b_start || b_select) begin
				w_st <= b_start;
				w_se <= b_select;
				cs   <= C_WAIT;
			end
		end
		C_WAIT: begin
			ct <= ct + 23'd1;
			if (b_start && b_select) begin
				ball_mode <= ~ball_mode;
				cs        <= C_LATCH;
			end else if (!b_start && !b_select) begin
				// a tap: send it now, held as long as the wait
				cs <= C_TAP;
				ct <= 23'd0;
			end else if (ct == 23'(HOLD_CLKS))
				cs <= C_PASS;
		end
		C_PASS: begin
			o_st <= b_start;
			o_se <= b_select;
			if (!b_start && !b_select) cs <= C_IDLE;
		end
		C_LATCH: begin
			o_st <= 1'b0;
			o_se <= 1'b0;
			if (!b_start && !b_select) cs <= C_IDLE;
		end
		C_TAP: begin
			o_st <= w_st;
			o_se <= w_se;
			ct   <= ct + 23'd1;
			if (ct == 23'(HOLD_CLKS)) cs <= C_IDLE;
		end
		default: cs <= C_IDLE;
		endcase
	end
	// ---- the trackball's speed: 40 (2 counts a report) rising to 127 (12) ----
	wire        dir_any = b_up | b_down | b_left | b_right;
	reg  [RAMP_SH-1:0] rdiv = '0;
	reg  [6:0]  mag = 7'd40;
	always @(posedge clk) begin
		if (!ball_mode || !dir_any) begin
			rdiv <= '0;
			mag  <= 7'd40;
		end else begin
			rdiv <= rdiv + 1'd1;
			if (rdiv == '1 && mag < 7'd126) mag <= mag + 7'd2;
		end
	end
	wire [7:0] pos = {1'b0, mag};
	wire [7:0] neg = 8'd0 - {1'b0, mag};

	// ---- the AppleJack ----
	wire both_lr = b_l & b_r;
	always @(posedge clk) begin
		joystick <= {
			3'd0,
			o_se,                       // 12 Square
			both_lr,                    // 11 Diamond
			o_st,                       // 10 Circle
			b_r & ~both_lr,             // 9  R shoulder
			b_l & ~both_lr,             // 8  L shoulder
			b_y,                        // 7  Yellow
			b_x,                        // 6  Blue
			b_b,                        // 5  Red
			b_a,                        // 4  Green
			b_up    & ~ball_mode,       // 3
			b_down  & ~ball_mode,       // 2
			b_left  & ~ball_mode,       // 1
			b_right & ~ball_mode        // 0
		};
		stick[7:0]  <= !ball_mode ? 8'd0 : b_right ? pos : b_left ? neg : 8'd0;   // X: right +
		stick[15:8] <= !ball_mode ? 8'd0 : b_down  ? pos : b_up   ? neg : 8'd0;   // Y: down +
	end

endmodule

`default_nettype wire
