// The VRAM path's bench top: Taos's DDR3 port through gb_vram_port and the
// CPU's port, on gb_sdram's two ports, whose pins go to
// the C++ chip model in tb_vram.cpp. One clock (the memory clock).
//
// SPDX-License-Identifier: GPL-3.0-or-later
module vram_tb_top #(parameter logic [26:0] VBASE = 27'h400_0000)
(
	input  logic         clk,
	input  logic         init,
	output logic         ready,
	// Taos's DDR3 port
	output logic         ddr_busy,
	input  logic  [7:0]  ddr_burstcnt,
	input  logic [28:0]  ddr_addr,
	output logic [63:0]  ddr_dout,
	output logic         ddr_dout_ready,
	input  logic         ddr_rd,
	input  logic [63:0]  ddr_din,
	input  logic  [7:0]  ddr_be,
	input  logic         ddr_we,
	// the CPU's port
	input  logic         b_req, b_we, b_line,
	input  logic [26:2]  b_addr,
	input  logic  [3:0]  b_be,
	input  logic [255:0] b_wdata,
	output logic         b_ack,
	output logic [255:0] b_rdata,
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
	logic         v_req, v_we, v_line, v_ack;
	logic [26:2]  v_addr;
	logic  [3:0]  v_be;
	logic [31:0]  v_lbe;
	logic  [3:0]  v_nl;
	logic         v_lvalid, v_wtake, v_pri;
	logic [255:0] v_wdata;
	gb_vram_port #(.VBASE(VBASE)) vram (
		.clk(clk), .reset(init),
		.ddr_busy, .ddr_burstcnt, .ddr_addr, .ddr_dout, .ddr_dout_ready,
		.ddr_rd, .ddr_din, .ddr_be, .ddr_we,
		.m_req(v_req), .m_we(v_we), .m_line(v_line), .m_addr(v_addr), .m_be(v_be),
		.m_nl(v_nl), .m_pri(v_pri), .m_lbe(v_lbe), .m_wdata(v_wdata), .m_ack(v_ack), .m_rdata(b_rdata),
			.m_lvalid(v_lvalid), .m_wtake(v_wtake)
	);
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
