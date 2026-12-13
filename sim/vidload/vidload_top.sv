// The video memory's load bench top (tb_vidload.cpp): Taos's picture side
// (Pippin_taosvideo, its real scan-out) with the CPU's VRAM port and the
// CPU's RAM port driven by the C++ side.
//   MISTER = 0: the Game Bub's memory: Taos's DDR3 port through gb_vram_port,
//               the CPU's RAM port beside it, on gb_sdram's two ports (the
//               chip model on the pins);
//   MISTER = 1: MiSTer's: Taos's DDR3 port out to the C++ side's DDR3 model,
//               the CPU's RAM port alone on the SDRAM controller.
//
// SPDX-License-Identifier: GPL-3.0-or-later
module vidload_top #(
	parameter bit MISTER = 1'b0,
	parameter bit PRI_READ = 1'b0,
	parameter int MAXR = 4,
	parameter int MAXW = 4
)(
	input  logic         clk,
	input  logic         init,
	output logic         ready,
	// Taos's registers
	input  logic [479:0] swatch,
	input  logic [23:0]  window,
	input  logic [31:0]  fb_base,
	input  logic [31:0]  row_words,
	input  logic         color16,
	// the CPU's VRAM port (Taos's c_*)
	input  logic         c_req, c_we, c_line,
	input  logic [21:2]  c_addr,
	input  logic [31:0]  c_be,
	input  logic [255:0] c_wdata,
	output logic         c_ack,
	output logic [255:0] c_rdata,
	// the CPU's RAM port
	input  logic         b_req, b_we, b_line,
	input  logic [26:2]  b_addr,
	input  logic  [3:0]  b_be,
	input  logic [255:0] b_wdata,
	output logic         b_ack,
	output logic [255:0] b_rdata,
	// MISTER: Taos's DDR3 port
	input  logic         x_busy,
	output logic  [7:0]  x_burstcnt,
	output logic [28:0]  x_addr,
	input  logic [63:0]  x_dout,
	input  logic         x_dout_ready,
	output logic         x_rd,
	output logic [63:0]  x_din,
	output logic  [7:0]  x_be,
	output logic         x_we,
	// the scan-out's state
	output logic         dbg_fetch,
	output logic         dbg_fpend,
	output logic         vblank,
	// the chip
	output logic [12:0]  SDRAM_A,
	output logic [1:0]   SDRAM_BA,
	output logic [1:0]   SDRAM_nCS,
	output logic         SDRAM_nRAS, SDRAM_nCAS, SDRAM_nWE,
	output logic         SDRAM_DQML, SDRAM_DQMH, SDRAM_CKE,
	output logic [15:0]  dq_out,
	output logic         dq_oe,
	input  logic [15:0]  dq_in
);
	logic         ddr_busy, ddr_dout_ready, ddr_rd, ddr_we;
	logic  [7:0]  ddr_burstcnt, ddr_be;
	logic [28:0]  ddr_addr;
	logic [63:0]  ddr_dout, ddr_din;

	Pippin_taosvideo #(.CLKV_HZ(100_000_000), .STD_DOT(1'b1), .VRAM_CLEAR(1'b0)) tv (
		.clk, .reset(init),
		.c_req, .c_we, .c_line, .c_addr, .c_be, .c_wdata, .c_ack, .c_rdata,
		.ddr_busy, .ddr_burstcnt, .ddr_addr, .ddr_dout, .ddr_dout_ready,
		.ddr_rd, .ddr_din, .ddr_be, .ddr_we,
		.timing_on(1'b1), .swatch, .window, .fb_base, .row_words, .color16,
		.athens_d2(8'd0), .athens_n2(8'd0), .athens_p2(8'd0), .athens_set(1'b0),
		.mon_id(3'd5), .progressive(1'b1), .vbl(), .clut_index(), .clut_rgb(24'd0),
		.ce_pix(), .r(), .g(), .b(), .hs(), .vs(), .hblank(), .vblank, .field(), .interlaced()
	);
	assign dbg_fetch = tv.fetch;
	assign dbg_fpend = tv.f_pend;

	logic         v_req, v_we, v_line, v_ack;
	logic [26:2]  v_addr;
	logic  [3:0]  v_be;
	logic [31:0]  v_lbe;
	logic  [3:0]  v_nl;
	logic         v_lvalid, v_wtake, v_pri;
	logic [255:0] v_wdata;

	if (MISTER) begin : g_mister
		assign ddr_busy       = x_busy;
		assign ddr_dout       = x_dout;
		assign ddr_dout_ready = x_dout_ready;
		assign x_burstcnt = ddr_burstcnt;
		assign x_addr     = ddr_addr;
		assign x_rd       = ddr_rd;
		assign x_din      = ddr_din;
		assign x_be       = ddr_be;
		assign x_we       = ddr_we;
		assign v_req   = 1'b0;
		assign v_we    = 1'b0;
		assign v_line  = 1'b0;
		assign v_addr  = '0;
		assign v_be    = 4'h0;
		assign v_lbe   = 32'h0;
		assign v_nl    = 4'd0;
		assign v_pri   = 1'b0;
		assign v_wdata = '0;
	end
	else begin : g_gamebub
		assign x_burstcnt = 8'd0;
		assign x_addr     = 29'd0;
		assign x_rd       = 1'b0;
		assign x_din      = 64'd0;
		assign x_be       = 8'd0;
		assign x_we       = 1'b0;
		gb_vram_port #(.PRI_READ(PRI_READ), .MAXR(MAXR), .MAXW(MAXW)) vram (
			.clk(clk), .reset(init),
			.ddr_busy, .ddr_burstcnt, .ddr_addr, .ddr_dout, .ddr_dout_ready,
			.ddr_rd, .ddr_din, .ddr_be, .ddr_we,
			.m_req(v_req), .m_we(v_we), .m_line(v_line), .m_addr(v_addr), .m_be(v_be),
			.m_nl(v_nl), .m_pri(v_pri), .m_lbe(v_lbe), .m_wdata(v_wdata), .m_ack(v_ack), .m_rdata(b_rdata),
			.m_lvalid(v_lvalid), .m_wtake(v_wtake)
		);
	end

	gb_sdram #(.CLK_MHZ(100)) sdram (
		.clk, .init, .ready,
		.a_req(v_req), .a_we(v_we), .a_line(v_line), .a_addr(v_addr), .a_be(v_be), .a_nl(v_nl), .a_pri(v_pri), .a_lbe(v_lbe),
		.a_wdata(v_wdata), .a_ack(v_ack), .a_lvalid(v_lvalid), .a_wtake(v_wtake),
		.b_req, .b_we, .b_line, .b_addr, .b_be, .b_lbe(32'hFFFF_FFFF), .b_wdata, .b_ack,
		.rdata(b_rdata),
		.up_wr(1'b0), .up_addr(27'd0), .up_data(8'd0), .up_busy(),
		.SDRAM_A, .SDRAM_BA, .SDRAM_nCS, .SDRAM_nRAS, .SDRAM_nCAS, .SDRAM_nWE,
		.SDRAM_DQML, .SDRAM_DQMH, .SDRAM_CKE, .dq_out, .dq_oe, .dq_in
	);
endmodule
