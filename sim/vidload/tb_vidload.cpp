// tb_vidload.cpp: how fast the CPU reaches the video memory and its RAM
// while Taos scans out a 640 x 480 picture (NTSC shown progressive, 31.5 kHz
// lines, as on the Game Bub), on the Game Bub's memory (one SDRAM for both)
// or on a model of MiSTer's (the VRAM in DDR3, the RAM alone on the SDRAM).
//
// The CPU's side is modelled at the memory clock: a store stream to the VRAM
// as Pippin_vramwc drains it (whole 32-byte lines, one at a time, the next
// GAP clocks after the answer, the clock crossing's round trip), a copy
// within the VRAM (a line read, then a line write), cache-line reads of
// the RAM, one at a time, GAP clocks apart, and a copy from the RAM to the
// VRAM (--copy: a cache-line read, WORK clocks of the CPU's work, then the
// line stored into the write combiner's four entries, which drain to the
// VRAM as above; the CPU waits while all four are full). Measured over whole frames:
// lines a second each way, the RAM reads' latency, and scan-out lines whose
// fetch was not done in time.
//
//   sim/vidload/run.sh [--mister] [--bpp 8|16] [--vw] [--vcopy] [--mr]
//                      [--copy] [--work W]
//                      [--frames N] [--gap G] [--fbb BYTES] [--lat L]
//
// SPDX-License-Identifier: GPL-3.0-or-later

#include <verilated.h>
#include "Vvidload_top.h"
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <deque>
#include <memory>
#include <random>
#include <string>

#include "../vram/sdram_chip.h"

int main(int argc, char** argv) {
	bool mister = false, vw = false, vcopy = false, mr = false, copy = false;
	int bpp = 8, frames = 3, gap = 12, lat = 24, work = 12;
	unsigned fbb = 0;
	for (int i = 1; i < argc; i++) {
		std::string a = argv[i];
		if (a == "--mister") mister = true;
		else if (a == "--vw") vw = true;
		else if (a == "--vcopy") vcopy = true;
		else if (a == "--mr") mr = true;
		else if (a == "--copy") copy = true;
		else if (a == "--work" && i + 1 < argc) work = std::atoi(argv[++i]);
		else if (a == "--bpp" && i + 1 < argc) bpp = std::atoi(argv[++i]);
		else if (a == "--frames" && i + 1 < argc) frames = std::atoi(argv[++i]);
		else if (a == "--gap" && i + 1 < argc) gap = std::atoi(argv[++i]);
		else if (a == "--fbb" && i + 1 < argc) fbb = (unsigned)std::strtoul(argv[++i], nullptr, 0);
		else if (a == "--lat" && i + 1 < argc) lat = std::atoi(argv[++i]);
	}
	auto ctx = std::make_unique<VerilatedContext>();
	ctx->commandArgs(argc, argv);
	auto dut = std::make_unique<Vvidload_top>(ctx.get());
	std::mt19937 rng(1);
	Chip chip(10.0);

	// Taos's NTSC timing as Mac OS's driver sets it (Pippin_taosvideo's notes), in bits 31-20
	auto setreg = [&](int n, unsigned v) { dut->swatch[n] = v << 20; };
	for (int n = 0; n < 15; n++) dut->swatch[n] = 0;
	setreg(1, 64); setreg(2, 116); setreg(4, 756); setreg(5, 778); setreg(6, 720);
	setreg(8, 6); setreg(10, 34); setreg(11, 514); setreg(13, 520); setreg(14, 525);
	dut->window    = 116u << 12 | 32u;
	dut->fb_base   = fbb << 20;
	dut->row_words = (bpp == 16 ? 1280u : 640u) << 20;
	dut->color16   = bpp == 16;

	// the CPU's VRAM stream and its RAM reads
	struct { bool req = false, we = false; uint32_t addr = 0; int gap = 0; bool rd_next = true; } v;
	uint32_t v_src = 0x60000, v_dst = 0xB0000, v_n = 0;
	struct { bool req = false; uint32_t addr = 0; int gap = 0; long t0 = 0; } m;
	// --copy: the CPU (0 reading a line, 1 working, 2 storing it) and the write combiner's entries
	int cp_st = 0, cp_work = 0, wc_n = 0; long n_copy = 0;

	// MiSTer's DDR3: a read's beats LAT clocks after the command, one a clock; writes one beat a clock
	struct Rd { long at; int left; };
	std::deque<Rd> rq;

	dut->init = 1; dut->clk = 0; dut->eval();
	for (int i = 0; i < 4; i++) { dut->clk = 1; dut->eval(); dut->clk = 0; dut->eval(); }
	dut->init = 0;

	long cyc = 0, sd = 0;
	int vb_edges = 0; bool vb_prev = false, measuring = false;
	long t_start = 0, t_end = 0;
	long n_vw = 0, n_vr = 0, n_mr = 0, m_lat = 0, m_lat_max = 0, late = 0, fetches = 0;
	bool chip_drives = false;
	while (true) {
		// ---- inputs for the next rising edge ----
		bool ok_ready = dut->ready;
		if (ok_ready && !v.req && (vw || vcopy || copy)) {
			if (v.gap > 0) v.gap--;
			else if (!copy || wc_n > 0) {
				v.req = true;
				if (vcopy && v.rd_next) { v.we = false; v.addr = v_src + 32 * (v_n % 9600); }
				else { v.we = true; v.addr = (vcopy ? v_dst : v_src) + 32 * (v_n % 9600); }
			}
		}
		dut->c_req = v.req; dut->c_we = v.we; dut->c_line = 1; dut->c_addr = v.addr >> 2; dut->c_be = 0xFFFFFFFFu;
		for (int k = 0; k < 8; k++) dut->c_wdata[k] = 0x01020304u * (k + 1);
		if (ok_ready && !m.req && mr) {
			if (m.gap > 0) m.gap--;
			else { m.req = true; m.addr = (rng() % (28u << 20)) & ~31u; m.t0 = cyc; }
		}
		if (ok_ready && copy) {
			if (cp_st == 0 && !m.req) { m.req = true; m.addr = (rng() % (28u << 20)) & ~31u; m.t0 = cyc; }
			else if (cp_st == 1) { if (--cp_work <= 0) cp_st = 2; }
			else if (cp_st == 2 && wc_n < 4) { wc_n++; cp_st = 0; if (measuring) n_copy++; }
		}
		dut->b_req = m.req; dut->b_we = 0; dut->b_line = 1; dut->b_addr = m.addr >> 2; dut->b_be = 0xF;
		if (mister) {
			// the command register's value before this edge
			if (dut->x_rd) rq.push_back({cyc + lat, dut->x_burstcnt ? dut->x_burstcnt : 256});
			dut->x_busy = 0;
			dut->x_dout_ready = 0;
			if (!rq.empty() && rq.front().at <= cyc) {
				dut->x_dout_ready = 1;
				dut->x_dout = 0;
				if (--rq.front().left == 0) rq.pop_front();
			}
		}

		// ---- the rising edge ----
		dut->clk = 1; dut->eval(); cyc++;
		if (dut->dq_oe && chip_drives) fail(sd, "the controller and the chip both drive the bus");
		if (v.req && dut->c_ack) {
			if (measuring) { if (v.we) n_vw++; else n_vr++; }
			if (copy) wc_n--;
			if (vcopy) { if (!v.we) v.rd_next = false; else { v.rd_next = true; v_n++; } }
			else v_n++;
			v.req = false; v.gap = gap;
		}
		if (m.req && dut->b_ack) {
			if (measuring) { n_mr++; long l = cyc - m.t0; m_lat += l; if (l > m_lat_max) m_lat_max = l; }
			m.req = false; m.gap = gap;
			if (copy) { cp_st = 1; cp_work = gap + work; }
		}
		if (dut->dbg_fetch && measuring) { fetches++; if (dut->dbg_fpend) late++; }
		bool vb = dut->vblank;
		if (vb && !vb_prev) {
			vb_edges++;
			if (vb_edges == 2) { measuring = true; t_start = cyc; }
			if (vb_edges == 2 + frames) { t_end = cyc; break; }
		}
		vb_prev = vb;
		if (cyc > 100000000L) { std::printf("no picture: vblank never came\n"); return 1; }

		// ---- the SDRAM's rising edge (its clock is the controller's inverted) ----
		dut->clk = 0; dut->eval();
		bool drv; uint16_t dq;
		chip.edge(sd, dut->SDRAM_nCS & 1, dut->SDRAM_nRAS, dut->SDRAM_nCAS, dut->SDRAM_nWE, dut->SDRAM_BA,
		          dut->SDRAM_A, dut->SDRAM_DQMH << 1 | dut->SDRAM_DQML, dut->dq_oe, dut->dq_out, drv, dq);
		chip_drives = drv;
		dut->dq_in = dq;
		dut->eval();
		sd++;
	}
	dut->final();
	double secs = (t_end - t_start) * 10e-9;
	std::printf("%s memory, %d bpp, %d frames (%.2f ms, %.2f Hz), gap %d:\n", mister ? "MiSTer" : "Game Bub", bpp, frames,
		secs * 1e3, frames / secs, gap);
	if (vw || vcopy || copy) std::printf("  VRAM line writes %6.2f MB/s", 32.0 * n_vw / secs / 1e6);
	if (vcopy) std::printf(", line reads %6.2f MB/s", 32.0 * n_vr / secs / 1e6);
	if (vw || vcopy || copy) std::printf("\n");
	if (copy) std::printf("  copy RAM to VRAM %6.2f MB/s\n", 32.0 * n_copy / secs / 1e6);
	if (mr || copy) std::printf("  RAM line reads %6.2f MB/s, latency mean %.1f max %ld clocks\n",
		32.0 * n_mr / secs / 1e6, n_mr ? (double)m_lat / n_mr : 0.0, m_lat_max);
	std::printf("  scan-out lines %ld, late %ld; protocol errors %d\n", fetches, late, errors);
	return (errors || late) ? 1 : 0;
}
