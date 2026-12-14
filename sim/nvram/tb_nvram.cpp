// tb_nvram.cpp: gb_nvram against a model of Grand Central's NVRAM port
// (MacPPC7300_gc: nv_ld_we writes a byte; nv_ld_re is answered the clock after
// with nv_ld_rack and the byte). The host loads a file, the core starts (the
// machine held until the NVRAM has it), the Mac writes some bytes, and after
// the idle time the host reads the file back with them. Both host packings.
//   sim/nvram/run.sh
// SPDX-License-Identifier: GPL-3.0-or-later
#include "Vgb_nvram.h"
#include "verilated.h"
#include <cstdio>
#include <cstdint>
#include <random>
static Vgb_nvram *t;
static uint8_t nv[8192];
static int rack_d = 0; static uint8_t q_d = 0;
static void tick(bool le) {
	// the memory clock and the CPU's (here the same rate, unrelated phases)
	t->clk = 1; t->eval(); t->clk = 0; t->eval();
	t->clk_cpu = 1; t->eval();
	// the model, at the CPU clock's edge
	int rack = 0; uint8_t q = 0;
	if (t->nv_ld_we) nv[t->nv_ld_addr] = t->nv_ld_data;
	else if (t->nv_ld_re) { rack = 1; q = nv[t->nv_ld_addr]; }
	t->nv_wr_cpu = 0;
	t->clk_cpu = 0; t->eval();
	t->nv_ld_rack = rack_d; t->nv_ld_q = q_d; rack_d = rack; q_d = q;
	t->eval();
}
int run(bool le) {
	int errors = 0; std::mt19937 g(le ? 1 : 2);
	t = new Vgb_nvram; t->host_le = le; t->core_reset = 1;
	for (int i = 0; i < 10; i++) tick(le);
	uint8_t file[8192]; for (auto &b : file) b = g();
	for (int w = 0; w < 2048; w++) {           // the host's load, in its packing
		uint32_t v = le ? (file[4*w] | file[4*w+1] << 8 | file[4*w+2] << 16 | (uint32_t)file[4*w+3] << 24)
		                : ((uint32_t)file[4*w] << 24 | file[4*w+1] << 16 | file[4*w+2] << 8 | file[4*w+3]);
		t->h_en = 1; t->h_we = 1; t->h_addr = w; t->h_wdata = v; tick(le);
	}
	t->h_en = 0; t->h_we = 0;
	if (!t->hold) { printf("not held before the start\n"); errors++; }
	t->core_reset = 0;
	int clocks = 0;
	while (t->hold && clocks < 100000) { tick(le); clocks++; }
	if (t->hold) { printf("still held\n"); errors++; }
	for (int i = 0; i < 8192; i++) if (nv[i] != file[i]) { if (errors++ < 5) printf("load: byte %d %02x, want %02x\n", i, nv[i], file[i]); }
	// the Mac writes some bytes
	for (int k = 0; k < 40; k++) { int a = g() & 8191; nv[a] = g(); file[a] = nv[a]; t->nv_wr_cpu = 1; tick(le); tick(le); }
	for (int i = 0; i < 20000 + 8192 * 8; i++) tick(le);
	// the host reads it back
	for (int w = 0; w < 2048; w++) {
		t->h_en = 1; t->h_we = 0; t->h_addr = w; tick(le); t->h_en = 0;
		uint32_t v = t->h_rdata;
		for (int k = 0; k < 4; k++) {
			uint8_t b = le ? (v >> (8 * k)) : (v >> (24 - 8 * k));
			if (b != file[4*w+k] && errors++ < 10) printf("save: byte %d %02x, want %02x\n", 4*w+k, b, file[4*w+k]);
		}
	}
	printf("%s: host %s, load held %d clocks, %d error(s)\n", errors ? "FAIL" : "PASS", le ? "LE" : "BE", clocks, errors);
	delete t;
	return errors;
}
int main(int argc, char **argv) { Verilated::commandArgs(argc, argv); return (run(true) + run(false)) ? 1 : 0; }
