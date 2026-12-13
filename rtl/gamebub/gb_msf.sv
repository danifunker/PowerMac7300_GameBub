// ============================================================================
// gb_msf.sv: a disc address in frames as minutes, seconds and frames, the
// way MiSTer Main's mac_cd_lba2msf (support/mac/mac_cdrom_resp.cpp) does it:
// the address taken to 20 bits; 99 minutes and more read as 99 minutes and
// the rest as seconds (to 7 bits) and frames.
//
// Long division by 4500 and then by 75, one quotient bit a clock: done
// comes 23 clocks after start (start is taken in any state).
//
// SPDX-License-Identifier: GPL-3.0-or-later
// ============================================================================
`default_nettype none

module gb_msf (
	input  wire        clk,
	input  wire        start,
	input  wire [19:0] v,
	output reg         done = 1'b0,
	output reg  [7:0]  m,
	output reg  [7:0]  s,
	output reg  [7:0]  f
);

	localparam [19:0] MIN99 = 20'd445500;    // 99 * 4500

	reg [19:0] r;
	reg [13:0] sq;
	reg [3:0]  b;
	reg [1:0]  ph = 2'd0;                    // 0 idle, 1 minutes, 2 seconds, 3 the frames

	wire [19:0] d_min = 20'd4500 << b;       // b <= 6
	wire [19:0] d_sec = 20'd75 << b;         // b <= 13

	always @(posedge clk) begin
		done <= 1'b0;
		if (start) begin
			sq <= 14'd0;
			if (v >= MIN99) begin
				m  <= 8'd99;
				r  <= v - MIN99;
				b  <= 4'd13;
				ph <= 2'd2;
			end else begin
				m  <= 8'd0;
				r  <= v;
				b  <= 4'd6;
				ph <= 2'd1;
			end
		end else begin
			case (ph)
			2'd1: begin
				if (r >= d_min) begin
					r <= r - d_min;
					m <= m | (8'd1 << b);
				end
				if (b == 4'd0) begin b <= 4'd13; ph <= 2'd2; end
				else b <= b - 4'd1;
			end
			2'd2: begin
				if (r >= d_sec) begin
					r  <= r - d_sec;
					sq <= sq | (14'd1 << b);
				end
				if (b == 4'd0) ph <= 2'd3;
				else b <= b - 4'd1;
			end
			2'd3: begin
				s    <= {1'b0, sq[6:0]};
				f    <= r[7:0];
				done <= 1'b1;
				ph   <= 2'd0;
			end
			default: ;
			endcase
		end
	end

endmodule

`default_nettype wire
