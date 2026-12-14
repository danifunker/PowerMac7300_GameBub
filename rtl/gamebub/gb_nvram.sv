// ============================================================================
// gb_nvram.sv: Grand Central's 8 KB NVRAM (Open Firmware's settings, Mac OS's
// PRAM) kept on the SD card, as the Mac LC port keeps its PRAM: files.json's
// file 1 (MacPPC7300.nvr), loaded by the host into a copy here at the core's
// start and read back from it when the core is left.
//
//   the copy   2048 words of block RAM, two ports: the host's (gb_host,
//              0x3000_0000..0x3000_1FFF, the memory clock) and this module's
//              own (the CPU's clock). Its words are the file's bytes in the
//              host's packing (host_le), as the host wrote them
//   load       each time the core starts (core_reset falls) the copy goes
//              into the NVRAM, a byte a clock through nv_ld_we, before the
//              CPU is let go (hold keeps the machine in reset meanwhile)
//   save       once the CPU has written the NVRAM (nv_wr_cpu) and then left
//              it alone for IDLE clocks, the NVRAM is read back into the
//              copy (nv_ld_re, a byte at a time), so the copy is current
//              when the host reads it at the core's exit
//
// No file (or a new one, zeros) leaves the NVRAM as it starts without this
// module: zeros.
//
// SPDX-License-Identifier: GPL-3.0-or-later
// ============================================================================
`default_nettype none

module gb_nvram #(
	parameter int unsigned IDLE = 37_500_000        // CPU clocks (0.5 s at 75 MHz)
)(
	// the memory clock: the host's port, the core's start
	input  wire         clk,
	input  wire         core_reset,                 // the core is not running: the next start loads
	input  wire         host_le,
	input  wire         h_en,
	input  wire         h_we,
	input  wire  [10:0] h_addr,
	input  wire  [31:0] h_wdata,
	output logic [31:0] h_rdata,
	output wire         hold,                       // keep the machine in reset: the load is not done

	// the CPU's clock: Grand Central's NVRAM port (MacPPC7300_system nv_ld_*)
	input  wire         clk_cpu,
	output logic        nv_ld_we,
	output logic        nv_ld_re,
	output logic [12:0] nv_ld_addr,
	output logic  [7:0] nv_ld_data,
	input  wire         nv_ld_rack,
	input  wire   [7:0] nv_ld_q,
	input  wire         nv_wr_cpu
);

	// ---- the copy ----
	(* ram_style = "block" *) logic [31:0] mem [0:2047];
	logic        b_we;
	logic [10:0] b_addr;
	logic [31:0] b_wdata, b_q;
	always_ff @(posedge clk) begin
		if (h_en && h_we) mem[h_addr] <= h_wdata;
		h_rdata <= mem[h_addr];
	end
	always_ff @(posedge clk_cpu) begin
		if (b_we) mem[b_addr] <= b_wdata;
		b_q <= mem[b_addr];
	end

	// ---- the memory clock's side: a load at each start ----
	// (asked once the core runs; loaded when the CPU's side toggles done_t back)
	logic       loaded = 1'b0, asked = 1'b0, req_t = 1'b0;
	logic [2:0] done_s = 3'b000;
	logic       done_t;                             // (the CPU's side)
	always_ff @(posedge clk) begin
		done_s <= {done_s[1:0], done_t};
		if (core_reset) begin
			loaded <= 1'b0;
			asked  <= 1'b0;
		end
		else if (!loaded) begin
			if (!asked) begin
				req_t <= ~req_t;
				asked <= 1'b1;
			end
			else if (done_s[2] != done_s[1]) loaded <= 1'b1;
		end
	end
	assign hold = ~loaded;

	// ---- the CPU's clock: the load and the saves ----
	logic [2:0]  req_s = 3'b000;
	logic [1:0]  le_s = 2'b11;
	logic        dirty = 1'b0;
	logic [25:0] idle = 26'd0;
	logic [12:0] a;                                 // the NVRAM byte
	logic [31:0] w;
	logic [1:0]  ph;
	typedef enum logic [2:0] {N_IDLE, N_LRD, N_LWAIT, N_LBYTE, N_SRD, N_SWAIT, N_SPUT} n_t;
	n_t st = N_IDLE;
	initial done_t = 1'b0;

	// file byte k of a word, in the host's packing
	function automatic [7:0] byte_of(input [31:0] x, input [1:0] k, input le);
		byte_of = le ? x[8 * k +: 8] : x[24 - 8 * k +: 8];
	endfunction

	always_ff @(posedge clk_cpu) begin
		req_s    <= {req_s[1:0], req_t};
		le_s     <= {le_s[0], host_le};
		nv_ld_we <= 1'b0;
		b_we     <= 1'b0;
		if (nv_wr_cpu) begin dirty <= 1'b1; idle <= 26'd0; end
		else if (dirty && idle != 26'h3FFFFFF) idle <= idle + 26'd1;
		case (st)
			N_IDLE: begin
				if (req_s[2] != req_s[1]) begin             // the load: every word, its bytes in file order
					a      <= 13'd0;
					b_addr <= 11'd0;
					st     <= N_LRD;
				end
				else if (dirty && idle >= 26'(IDLE)) begin  // a save: the NVRAM into the copy
					dirty  <= 1'b0;
					a      <= 13'd0;
					st     <= N_SRD;
				end
			end
			N_LRD:   st <= N_LWAIT;                          // the copy's word comes a clock later
			N_LWAIT: begin w <= b_q; ph <= 2'd0; st <= N_LBYTE; end
			N_LBYTE: begin
				nv_ld_we   <= 1'b1;
				nv_ld_addr <= a;
				nv_ld_data <= byte_of(w, ph, le_s[1]);
				a          <= a + 13'd1;
				ph         <= ph + 2'd1;
				if (ph == 2'd3) begin
					if (a == 13'h1FFF) begin done_t <= ~done_t; st <= N_IDLE; end
					else begin b_addr <= b_addr + 11'd1; st <= N_LRD; end
				end
			end
			N_SRD: begin                                     // a byte asked for, held until answered
				nv_ld_re   <= 1'b1;
				nv_ld_addr <= a;
				st         <= N_SWAIT;
			end
			N_SWAIT: if (nv_ld_rack) begin
				nv_ld_re <= 1'b0;
				if (le_s[1]) w[8 * a[1:0] +: 8] <= nv_ld_q;
				else         w[24 - 8 * a[1:0] +: 8] <= nv_ld_q;
				st <= (a[1:0] == 2'd3) ? N_SPUT : N_SRD;
				a  <= a + 13'd1;
			end
			N_SPUT: begin                                    // the word into the copy
				b_we    <= 1'b1;
				b_addr  <= 11'(a[12:2] - 11'd1);
				b_wdata <= w;
				st      <= (a == 13'd0) ? N_IDLE : N_SRD;
			end
			default: st <= N_IDLE;
		endcase
	end

endmodule

`default_nettype wire
