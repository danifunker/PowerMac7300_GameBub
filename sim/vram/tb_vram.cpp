// tb_vram.cpp: the VRAM path (gb_vram_port, gb_sdram with
// its multi-line runs) against a behavioural SDRAM: random bursts on
// Taos's DDR3 port (masked writes of 1-8 beats, the write combiner's whole
// lines, reads up to the scan-out's 128 beats) and random words and lines on
// the CPU's port at the same time. Every read is checked against a copy of
// the memory, the chip's whole contents at the end, and every command
// against the part's timings. A read of more than four beats (the scan-out's)
// may pass the posted writes (gb_vram_port): its bytes may also be ones that
// the last 64 beats written have since replaced. Then the speed of Pippin_vramwc's masked
// line writes alone, in memory clocks per 32-byte line.
//
// The chip model is the MiSTer core's (BandaiPippin_MiSTer verilator/
// sdram_main.cpp, struct Chip), with DQM from the DQM pins.
//
//   sim/vram/run.sh
//
// SPDX-License-Identifier: GPL-3.0-or-later

#include <verilated.h>
#include "Vvram_tb_top.h"
#include <cstdarg>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <memory>
#include <random>
#include <string>
#include <deque>
#include <vector>

#include "sdram_chip.h"

static const uint32_t DDR_BASE = 0x06000000, VBEATS = (1u << 20) / 8;
static uint32_t VBASE = 0x04000000, CBASE = 0;   // --swap: the VRAM on chip 0, the CPU's RAM on chip 1 (the 7300's layout)

int main(int argc, char** argv) {
	long count = 30000;
	unsigned seed = 1;
	for (int i = 1; i < argc; i++) {
		std::string a = argv[i];
		if (a == "--count" && i + 1 < argc) count = std::atol(argv[++i]);
		else if (a == "--seed" && i + 1 < argc) seed = (unsigned)std::strtoul(argv[++i], nullptr, 0);
		else if (a == "--swap") { VBASE = 0; CBASE = 0x04000000; }
	}
	auto ctx = std::make_unique<VerilatedContext>();
	ctx->commandArgs(argc, argv);
	auto dut = std::make_unique<Vvram_tb_top>(ctx.get());
	std::mt19937 rng(seed);
	Chip chip(10.0);
	std::vector<uint8_t> model(SIZE);
	for (uint32_t i = 0; i < SIZE; i++) model[i] = init_byte(i);
	auto rd32 = [&](uint32_t a) {
		return (uint32_t)model[a] << 24 | (uint32_t)model[a + 1] << 16 | (uint32_t)model[a + 2] << 8 | model[a + 3];
	};
	auto wr32 = [&](uint32_t a, uint32_t v, uint32_t be) {
		if (be & 8) model[a] = v >> 24;
		if (be & 4) model[a + 1] = v >> 16;
		if (be & 2) model[a + 2] = v >> 8;
		if (be & 1) model[a + 3] = v;
	};

	// ---- the CPU's port: rank 0, below 32 MB ----
	struct { bool req = false, we = false, line = false; uint32_t addr = 0, be = 0, wdata[8] = {0}, expect[8] = {0}; int gap = 0; } c;
	long c_done = 0, wrong = 0;
	uint32_t hot = (rng() % 400) * 65536;
	auto c_new = [&]() {
		c.we = rng() % 2; c.line = rng() % 2;
		uint32_t addr = (rng() % 2) ? hot + rng() % 65536 : rng() % (28u << 20);
		c.addr = CBASE + (addr & (c.line ? ~31u : ~3u));
		c.be = c.line ? 0xF : (rng() % 15 + 1);
		for (int k = 0; k < 8; k++) c.wdata[k] = rng();
		if (c.line) for (int k = 0; k < 8; k++) { if (c.we) wr32(c.addr + 4 * k, c.wdata[7 - k], 0xF); c.expect[7 - k] = rd32(c.addr + 4 * k); }
		else { if (c.we) wr32(c.addr, c.wdata[0], c.be); c.expect[0] = rd32(c.addr); }
		c.req = true;
	};

	// ---- Taos's port ----
	enum { T_IDLE, T_WR, T_RD } ts = T_IDLE;
	uint32_t t_beat = 0; int t_n = 0, t_i = 0;
	bool phase2 = false;                       // the speed run: the write combiner's lines only
	long v_done = 0, v_bytes = 0, lines2 = 0, t2_start = 0;
	std::vector<uint8_t> t_exp;
	std::deque<std::pair<uint32_t, uint8_t>> recent;   // (offset, the byte before) of the last 64 beats' bytes
	long n_older = 0;
	uint32_t vhot = rng() % (VBEATS - 1024);
	auto beat_off = [&](uint32_t beat) { return VBASE + beat * 8; };

	dut->init = 1; dut->clk = 0; dut->eval();
	for (int i = 0; i < 4; i++) { dut->clk = 1; dut->eval(); dut->clk = 0; dut->eval(); }
	dut->init = 0;

	long cyc = 0, sd = 0, idle = 0, drain = -1, t2_end = 0;
	bool chip_drives = false;
	while (errors < show && idle < 200000) {
		// ---- inputs for the next rising edge ----
		dut->ddr_rd = 0; dut->ddr_we = 0;
		if (dut->ready && !dut->ddr_busy) {
			if (ts == T_IDLE && (phase2 ? lines2 < 4000 : v_done < count)) {
				uint32_t pick = rng() % 8;
				bool wr = phase2 || pick < 5;
				if (wr) {
					// the write combiner's line (4 beats, aligned) or any burst
					bool wc = phase2 || pick < 3;
					t_n = wc ? 4 : 1 + rng() % 8;
					t_beat = (rng() % 2) ? vhot + rng() % 1024 : rng() % (VBEATS - 8);
					if (wc) t_beat &= ~3u;
					ts = T_WR; t_i = 0;
					dut->ddr_addr = DDR_BASE + t_beat; dut->ddr_burstcnt = t_n;
				} else {
					t_n = (pick == 7) ? 128 : 1 + rng() % 16;
					t_beat = (rng() % 2) ? vhot + rng() % 1024 : rng() % (VBEATS - 128);
					ts = T_RD; t_i = 0;
					t_exp.assign(model.begin() + beat_off(t_beat), model.begin() + beat_off(t_beat) + 8 * t_n);
					dut->ddr_addr = DDR_BASE + t_beat; dut->ddr_burstcnt = t_n;
					dut->ddr_rd = 1;
				}
			}
			if (ts == T_WR) {
				uint64_t d = (uint64_t)rng() << 32 | rng();
				uint32_t r = rng() % 8;
				uint8_t be = r < 3 ? 0xFF : r < 4 ? 0x00 : (uint8_t)rng();
				dut->ddr_din = d; dut->ddr_be = be; dut->ddr_we = 1;
				uint32_t off = beat_off(t_beat + t_i);
				for (int k = 0; k < 8; k++) if (be >> k & 1) {
					recent.push_back({off + k, model[off + k]});
					if (recent.size() > 512) recent.pop_front();
					model[off + k] = (uint8_t)(d >> (8 * k));
				}
				if (++t_i == t_n) { ts = T_IDLE; v_done++; v_bytes += 8 * t_n; if (phase2) lines2++; }
			}
		}
		if (!phase2 && !c.req && dut->ready && c_done < count) {
			if (c.gap > 0) c.gap--; else if (rng() % 3 == 0) c_new();
		}
		dut->b_req = c.req; dut->b_we = c.we; dut->b_line = c.line; dut->b_addr = c.addr >> 2; dut->b_be = c.be;
		for (int k = 0; k < 8; k++) dut->b_wdata[k] = c.wdata[k];

		// ---- the controller's rising edge ----
		dut->clk = 1; dut->eval(); cyc++;
		if (dut->dq_oe && chip_drives) fail(sd, "the controller and the chip both drive the bus");
		bool progress = false;
		if (dut->ddr_dout_ready && ts == T_RD) {
			uint64_t got = dut->ddr_dout;
			for (int k = 0; k < 8; k++) {
				uint8_t gb = (uint8_t)(got >> (8 * k));
				bool older = false;
				if (gb != t_exp[8 * t_i + k] && t_n > 4)
					for (auto& r : recent) if (r.first == beat_off(t_beat + t_i) + k && r.second == gb) { older = true; n_older++; break; }
				if (gb != t_exp[8 * t_i + k] && !older) {
					if (wrong++ < show) std::printf("VRAM read of %d beats at beat %u+%d byte %d: want %02X got %02X\n", t_n, t_beat, t_i, k,
						t_exp[8 * t_i + k], (uint8_t)(got >> (8 * k)));
					break;
				}
			}
			if (++t_i == t_n) { ts = T_IDLE; v_done++; }
			progress = true;
		}
		if (c.req && dut->b_ack) {
			int words = c.we ? 0 : c.line ? 8 : 1;
			for (int k = 0; k < words; k++) {
				uint32_t got = dut->b_rdata[c.line ? k : 0];
				if (got != c.expect[c.line ? k : 0] && wrong++ < show)
					std::printf("CPU %s at %08X: word %d want %08X got %08X\n", c.line ? "line" : "word", c.addr, k, c.expect[c.line ? k : 0], got);
			}
			c.req = false; c.gap = 1; c_done++; progress = true;
		}
		if (dut->ddr_we && !dut->ddr_busy) progress = true;
		idle = progress ? 0 : idle + 1;

		// ---- the SDRAM's rising edge (its clock is the controller's inverted) ----
		dut->clk = 0; dut->eval();
		bool drv; uint16_t dq;
		chip.edge(sd, dut->SDRAM_nCS & 1, dut->SDRAM_nRAS, dut->SDRAM_nCAS, dut->SDRAM_nWE, dut->SDRAM_BA,
		          dut->SDRAM_A, dut->SDRAM_DQMH << 1 | dut->SDRAM_DQML, dut->dq_oe, dut->dq_out, drv, dq);
		chip_drives = drv;
		dut->dq_in = dq;
		dut->eval();
		sd++;

		// ---- the speed run, once the mixed traffic is done ----
		if (!phase2 && v_done >= count && c_done >= count && ts == T_IDLE && !c.req) {
			phase2 = true; t2_start = cyc;
		}
		if (phase2 && lines2 >= 4000 && ts == T_IDLE) {
			if (drain < 0) { drain = 400; t2_end = cyc; }   // let the last line reach the chip
			else if (--drain == 0) break;
		}
	}
	long t2 = t2_end - t2_start;
	dut->final();

	long bad = 0;
	for (uint32_t i = 0; i < SIZE / 2; i++) {
		uint32_t off = Chip::offset_of(i);
		uint16_t want = (uint16_t)(model[off] << 8 | model[off + 1]);
		if (chip.mem[i] != want && bad++ < show) std::printf("MEMORY at %08X: want %04X, the chip holds %04X\n", off, want, chip.mem[i]);
	}
	std::printf("VRAM bursts %ld, CPU requests %ld, %ld wrong (%ld scan-out bytes older); protocol errors %d; memory differences %ld\n",
		v_done, c_done, wrong, n_older, errors, bad);
	std::printf("write combiner lines: %ld in %ld clocks, %.1f clocks a 32-byte line (%.0f MB/s at 100 MHz)\n",
		lines2, t2, (double)t2 / (lines2 ? lines2 : 1), lines2 ? 32.0 * lines2 / (t2 * 10e-9) / 1e6 : 0.0);
	bool ok = wrong == 0 && errors == 0 && bad == 0 && idle < 200000 && lines2 >= 4000;
	if (idle >= 200000 && phase2) std::printf("speed run so far: %ld lines in %ld clocks, %.1f a line\n", lines2, cyc - 200000 - t2_start, (double)(cyc - 200000 - t2_start) / (lines2 ? lines2 : 1));
	if (idle >= 200000) std::printf("stuck: no progress for 200000 clocks (CPU req %d we %d line %d addr %08X ack %d; Taos state %d busy %d)\n",
		c.req, c.we, c.line, c.addr, dut->b_ack, (int)ts, dut->ddr_busy);
	std::printf("%s\n", ok ? "RESULT: PASS" : "RESULT: FAIL");
	return ok ? 0 : 1;
}
