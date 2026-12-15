// tb_maccd.cpp: gb_maccd (the Pippin's CD, the MiSTer Main's part in logic)
// against the Main's own code (ref/: mac_cdrom_resp.cpp, mac_cdrom_play.cpp
// from Main_MiSTer d1d3857), byte for byte.
//
// A model of the MCU serves three files from memory (0 the selected image,
// here the .cue; 5 the .cue; 6 the .bin) through FileGetSize and FileRead; a
// model of Pippin_scsidisk asks on slot 4 the way the drive does. Checked:
// the mount's size, the TOC blob (which also checks gb_cue's parse: starts,
// pregaps), every answer window for a spread of CDB bytes, data blocks,
// and a random run of player commands with the answers and audio frames
// after each.
//
//   sim/maccd/run.sh            (Verilator, in WSL)
//
// SPDX-License-Identifier: GPL-3.0-or-later

#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <cstdint>
#include <vector>
#include <string>
#include "Vgb_maccd.h"
#include "verilated.h"
#include "mac_cdrom_resp.h"
#include "mac_cdrom_play.h"

static Vgb_maccd *top;
static uint64_t cyc = 0;
static int errors = 0;
static int host_le = 1;

// ---- the image -------------------------------------------------------------------------------
// track 1 MODE1/2352 data, frames 0-1199 of the file
// track 2 AUDIO, INDEX 00 at 1200, INDEX 01 at 1350, to 2250
// track 3 AUDIO, INDEX 01 at 2250, to 2850
// track 4 AUDIO, PREGAP 00:02:00, INDEX 01 at 2850, to the end (3150)
static const int FILE_FRAMES = 3150;
static std::vector<uint8_t> bin, cue;
static std::vector<uint8_t> hd;     // the hard disk's image (file 4; empty: none selected)
static std::vector<uint8_t> fd;     // the floppy's image (file 2)
static int n_writes = 0, n_flush = 0;
static mac_cd_toc toc;

static void make_image()
{
	bin.resize((size_t)FILE_FRAMES * 2352);
	uint32_t x = 12345;
	for (size_t i = 0; i < bin.size(); i++) { x = x * 1103515245u + 12345u; bin[i] = (uint8_t)(x >> 16); }
	// raw MODE1 sectors for track 1: sync, header, then the user data
	for (int f = 0; f < 1200; f++) {
		uint8_t *s = &bin[(size_t)f * 2352];
		s[0] = 0; memset(s + 1, 0xFF, 10); s[11] = 0;
		s[15] = 1;
	}
	const char *c =
		"REM a test disc\r\n"
		"FILE \"test.bin\" BINARY\r\n"
		"  TRACK 01 MODE1/2352\r\n"
		"    INDEX 01 00:00:00\r\n"
		"  TRACK 02 AUDIO\r\n"
		"    INDEX 00 00:16:00\r\n"
		"    INDEX 01 00:18:00\r\n"
		"  TRACK 03 AUDIO\r\n"
		"    INDEX 01 00:30:00\r\n"
		"  TRACK 04 AUDIO\r\n"
		"    PREGAP 00:02:00\r\n"
		"    INDEX 01 00:38:00\r\n";
	cue.assign(c, c + strlen(c));
	memset(&toc, 0, sizeof(toc));
	toc.n = 4;
	toc.ctrl[0] = 0x14; toc.ctrl[1] = 0x10; toc.ctrl[2] = 0x10; toc.ctrl[3] = 0x10;
	toc.start[0] = 0;   toc.start[1] = 1350; toc.start[2] = 2250; toc.start[3] = 3000;
	toc.pregap[0] = 0;  toc.pregap[1] = 150; toc.pregap[2] = 0;   toc.pregap[3] = 150;
	toc.leadout = 3300;
	toc.data_trk = 0;
}
// the disc's track for a disc LBA, and the file frame (Main: lba + offset)
static int track_file_frame(uint32_t lba, int *file_frame)
{
	static const int st[4] = {0, 1350, 2250, 3000}, en[4] = {1200, 2250, 2850, 3300}, off[4] = {0, 0, 0, -150};
	for (int i = 0; i < 4; i++)
		if ((int)lba >= st[i] && (int)lba < en[i]) { *file_frame = (int)lba + off[i]; return i; }
	return -1;
}

// ---- the clock ----------------------------------------------------------------------------------
static uint32_t drv_wdata_addr = 0;
static uint8_t drv_wbuf[512];
static void host_step();
static void tick()
{
	uint32_t addr_before = top->sd_buff_addr;
	top->clk = 0; top->eval();
	top->clk = 1; top->eval();
	cyc++;
	top->sd_buff_din = drv_wbuf[addr_before & 511];   // the drive's registered read
	host_step();
	top->eval();
}

// ---- the MCU ------------------------------------------------------------------------------------
static enum { H_IDLE, H_WRITE, H_DONE, H_RDBUF } hs = H_IDLE;
static uint32_t wb_i, wb_off, wb_len;
static uint32_t cp[6];
static std::vector<uint32_t> hq;     // words to write into the cache
static size_t hq_i;
static uint32_t hq_base;             // the FileRead's first word in the buffer
static uint32_t res[3];
static int n_reads = 0;
static int hd_fail = 0;              // the hard disk's next FileGetSizes refused (a firmware not yet ready)

static const std::vector<uint8_t> *file_of(uint32_t id)
{
	if (id == 0 || id == 5) return &cue;
	if (id == 6) return &bin;
	if (id == 4 && !hd.empty()) return &hd;
	if (id == 2 && !fd.empty()) return &fd;
	return nullptr;
}
static void host_step()
{
	top->buf_en = 0; top->buf_we = 0;
	if (top->cc_load)
		for (int i = 0; i < 6; i++) cp[i] = top->cc_params[i];
	switch (hs) {
	case H_IDLE:
		if (top->cc_request) {
			uint32_t op = cp[0] & 0xFFFF;
			const std::vector<uint8_t> *f = file_of(cp[1]);
			hq.clear(); hq_i = 0;
			res[0] = res[1] = res[2] = 0;
			if (op == 0x0400 && cp[1] == 4 && hd_fail > 0) { hd_fail--; res[0] = 2; }   // not ready yet
			else if (!f) res[0] = 2;                        // no such file
			else if (op == 0x0400) { res[1] = (uint32_t)f->size(); }
			else if (op == 0x0402) {
				uint64_t off = cp[3] | ((uint64_t)cp[4] << 32);
				uint32_t len = cp[5];
				if (cp[2] != 0x20000000 && cp[2] != 0x20008000) { printf("FileRead to %08x\n", cp[2]); errors++; }
				hq_base = (cp[2] - 0x20000000) / 4;
				uint32_t n = off >= f->size() ? 0 : (uint32_t)std::min<uint64_t>(len, f->size() - off);
				for (uint32_t i = 0; i < n; i += 4) {
					uint8_t b[4] = {0, 0, 0, 0};
					for (int k = 0; k < 4 && i + k < n; k++) b[k] = (*f)[off + i + k];
					uint32_t w = host_le ? (b[0] | b[1] << 8 | b[2] << 16 | (uint32_t)b[3] << 24)
					                     : ((uint32_t)b[0] << 24 | b[1] << 16 | b[2] << 8 | b[3]);
					hq.push_back(w);
				}
				res[1] = n;
				n_reads++;
			} else if (op == 0x0403) {
				// FileWrite: the words from the sector buffer (0x2001_0000), then into the file
				if (cp[2] != 0x20010000) { printf("FileWrite from %08x\n", cp[2]); errors++; }
				wb_off = cp[3]; wb_len = cp[5]; wb_i = 0;
				if (cp[4] != 0 || wb_len != 512) { printf("FileWrite of %u at %08x%08x\n", wb_len, cp[4], cp[3]); errors++; }
				res[1] = wb_len;
				n_writes++;
				hs = H_RDBUF;
				break;
			} else if (op == 0x0404) {
				n_flush++;
			} else res[0] = 1;
			hs = H_WRITE;
		}
		break;
	case H_RDBUF: {
		// a read's word comes a clock after its address
		if (wb_i > 0) {
			uint32_t w = top->buf_rdata, i = (wb_i - 1) * 4;
			uint8_t b[4];
			if (host_le) { b[0] = w; b[1] = w >> 8; b[2] = w >> 16; b[3] = w >> 24; }
			else         { b[0] = w >> 24; b[1] = w >> 16; b[2] = w >> 8; b[3] = w; }
			for (int k = 0; k < 4; k++) if (wb_off + i + k < hd.size()) hd[wb_off + i + k] = b[k];
		}
		if (wb_i < wb_len / 4) {
			top->buf_en = 1; top->buf_we = 0; top->buf_addr = 16384 + wb_i;
			wb_i++;
		} else {
			hq.clear(); hq_i = 0;
			hs = H_WRITE;
		}
		break;
	}
	case H_WRITE:
		if (hq_i < hq.size()) {
			top->buf_en = 1; top->buf_we = 1;
			top->buf_addr = hq_base + (uint32_t)hq_i; top->buf_wdata = hq[hq_i];
			hq_i++;
		} else {
			top->cc_results[0] = res[0]; top->cc_results[1] = res[1]; top->cc_results[2] = res[2];
			top->cc_done = 1;
			hs = H_DONE;
		}
		break;
	case H_DONE:
		if (!top->cc_request) { top->cc_done = 0; hs = H_IDLE; }
		break;
	}
}

// ---- the drive -----------------------------------------------------------------------------------
static uint8_t rbuf[4096];
static bool request(uint32_t lba, bool write, int slot = 4)
{
	memset(rbuf, 0xEE, sizeof(rbuf));
	top->sd_lba = lba;
	if (write) top->sd_wr = 1 << slot; else top->sd_rd = 1 << slot;
	uint64_t t0 = cyc;
	while (!(top->sd_ack & (1 << slot))) { tick(); if (cyc - t0 > 20000000) { printf("no ack for %08x\n", lba); return false; } }
	top->sd_rd = 0; top->sd_wr = 0;
	while (top->sd_ack & (1 << slot)) {
		if (top->sd_buff_wr) rbuf[top->sd_buff_addr & 4095] = top->sd_buff_dout;
		tick();
		if (cyc - t0 > 20000000) { printf("ack stuck for %08x\n", lba); return false; }
	}
	for (int i = 0; i < 4; i++) tick();
	return true;
}
static void check(const char *what, const uint8_t *got, const uint8_t *exp, int n)
{
	for (int i = 0; i < n; i++)
		if (got[i] != exp[i]) {
			if (errors < 40) printf("MISMATCH %s: byte %d is %02x, the Main says %02x\n", what, i, got[i], exp[i]);
			errors++;
			return;
		}
}

// ---- the Main's side, for the expectations --------------------------------------------------------
static mac_cd_play P;
static uint32_t last_sectors = 1200;

static void ref_window(uint32_t lba, uint8_t *buf)
{
	memset(buf, 0, 512);
	uint8_t op = lba >> 16, a = lba >> 8, b = lba;
	mac_cd_pos pos;
	switch (op) {
	case 0x12: mac_cd_resp_inquiry(buf); break;
	case 0x1A: mac_cd_resp_mode_sense(a & 0x3F, last_sectors - 1, P.ports, buf); break;
	case 0x43: mac_cd_resp_toc_43(&toc, a, b, buf); break;
	case 0xC1: mac_cd_resp_toc_c1(&toc, a, b, buf); break;
	case 0x42: mac_cd_play_pos(&P, &pos); mac_cd_resp_subch(&pos, a, b, buf); break;
	case 0xC2: mac_cd_play_pos(&P, &pos); mac_cd_resp_subq(&pos, buf); break;
	case 0xCC: mac_cd_play_pos(&P, &pos); mac_cd_resp_astat(&pos, a, buf); break;
	default: break;
	}
}
static void ref_frame(uint8_t *buf)
{
	memset(buf, 0, 2358);
	uint32_t flba = 0;
	int have = mac_cd_play_frame(&P, &flba);
	int ff;
	if (have && track_file_frame(flba, &ff) > 0) {
		memcpy(buf, &bin[(size_t)ff * 2352], 2352);
		mac_cd_play_scale(&P, (int16_t *)buf, 588);
	}
	buf[2352] = mac_cd_play_ast(&P);
	buf[2353] = (uint8_t)have;
	buf[2354] = P.flush_gen; buf[2355] = P.flush_gen >> 8; buf[2356] = P.flush_gen >> 16; buf[2357] = P.flush_gen >> 24;
}
static void ref_command(uint8_t wop, const uint8_t *blk)
{
	const uint8_t *cdb = blk + 496;
	switch (wop) {
	case 0xFF: mac_cd_play_init(&P); break;
	case 0xFE: mac_cd_play_stop(&P); break;
	case 0x1B: case 0xC0: mac_cd_play_stop(&P); break;
	case 0x15: mac_cd_play_command(&P, cdb, blk, cdb[4]); break;
	case 0x1E: case 0xBB: case 0xCE: break;
	default: mac_cd_play_command(&P, cdb, NULL, 0); break;
	}
}

// ---- the checks -----------------------------------------------------------------------------------
static void check_window(uint32_t lba)
{
	uint8_t exp[512];
	char what[64];
	if (!request(lba, false)) { errors++; return; }
	ref_window(lba, exp);
	snprintf(what, sizeof what, "window %08x", lba);
	check(what, rbuf, exp, 512);
}
static int n_have = 0, n_sound = 0;
static void check_frame(int k)
{
	uint8_t exp[2358];
	char what[64];
	if (!request(0x7C000000, false)) { errors++; return; }
	ref_frame(exp);
	if (exp[2353]) n_have++;
	for (int i = 0; i < 2352; i++) if (exp[i]) { n_sound++; break; }
	snprintf(what, sizeof what, "frame %d (have %d)", k, exp[2353]);
	check(what, rbuf, exp, 2358);
}
static void send_command(uint8_t wop, const uint8_t *blk)
{
	memcpy(drv_wbuf, blk, 512);
	if (!request(0x7D000000 | (uint32_t)wop << 16, true)) { errors++; return; }
	ref_command(wop, blk);
	for (int i = 0; i < 40; i++) tick();     // the command runs after the write
}

static uint32_t rnd_state = 1;
static uint32_t rnd() { rnd_state = rnd_state * 1664525u + 1013904223u; return rnd_state >> 8; }
static uint8_t rbcd(int v) { return mac_cd_bin2bcd((uint8_t)v); }

int main(int argc, char **argv)
{
	Verilated::commandArgs(argc, argv);
	for (int i = 1; i < argc; i++) if (!strcmp(argv[i], "+be")) host_le = 0;
	make_image();
	top = new Vgb_maccd;
	top->host_le = host_le;
	top->reset = 1;
	for (int i = 0; i < 10; i++) tick();
	top->reset = 0;
	mac_cd_play_init(&P);
	P.toc = &toc;

	// ---- the mount ----
	top->mount_req = 1; tick(); top->mount_req = 0;
	uint64_t t0 = cyc;
	bool mounted = false;
	while (cyc - t0 < 5000000) {
		tick();
		if (top->img_mounted & 0x10) {
			mounted = true;
			uint64_t want = 1200ull * 2048;
			if (top->img_size != want || !top->img_readonly) {
				printf("MISMATCH mount: size %llu (want %llu), ro %d\n", (unsigned long long)top->img_size,
				       (unsigned long long)want, top->img_readonly);
				errors++;
			}
			break;
		}
	}
	if (!mounted) { printf("no mount\n"); return 1; }
	printf("mounted after %llu clocks, %d FileReads\n", (unsigned long long)(cyc - t0), n_reads);

	// ---- the blob ----
	{
		uint8_t blob[1024];
		mac_cd_build_blob(&toc, blob);
		request(0x7FFF0000, false); check("blob 0", rbuf, blob, 512);
		request(0x7FFF0001, false); check("blob 1", rbuf, blob + 512, 512);
	}
	// ---- the drive's housekeeping write after a reset ----
	{
		uint8_t blk[512] = {0};
		send_command(0xFF, blk);
	}
	// ---- the fixed answers and the TOCs ----
	check_window(0x7E120000);
	for (int pg : {0x00, 0x01, 0x30, 0x0E, 0x2A, 0x3F, 0x70, 0xAE})
		check_window(0x7E1A0000 | pg << 8);
	for (int a : {0x00, 0x40, 0x80, 0xC0, 0x02, 0x82})
		for (int b : {0x00, 0x01, 0x02, 0x03, 0x04, 0x05, 0x63, 0xAA, 0xFF})
			check_window(0x7E430000 | a << 8 | b);
	for (int a : {0x00, 0x40, 0x80, 0xC0, 0x3F, 0xBF})
		for (int b : {0x00, 0x01, 0x02, 0x03, 0x04, 0x05, 0x99, 0xA0, 0x10})
			check_window(0x7EC10000 | a << 8 | b);
	check_window(0x7E990000);
	check_window(0x7E420100);
	check_window(0x7E420203);
	check_window(0x7E420377);
	check_window(0x7EC20000);
	check_window(0x7ECC0000);
	check_window(0x7ECC0100);
	printf("answers checked (%d errors so far)\n", errors);

	// ---- data ----
	for (int k = 0; k < 120; k++) {
		uint32_t lba = (k < 100) ? (rnd() % 4800) : 4790 + (k - 100);   // the last ones run past the track
		if (k < 30) lba = k;                                              // a stream from the start
		if (!request(lba, false)) { errors++; continue; }
		uint8_t exp[512];
		uint32_t s = lba >> 2;
		if (s < 1200) memcpy(exp, &bin[(size_t)s * 2352 + 16 + (lba & 3) * 512], 512);
		else memset(exp, 0, 512);
		char what[64]; snprintf(what, sizeof what, "data %u", lba);
		check(what, rbuf, exp, 512);
	}
	printf("data checked (%d errors so far, %d FileReads)\n", errors, n_reads);

	// ---- the player: random commands, then the answers and frames ----
	static const uint8_t ops[] = {0xC8, 0xC9, 0xCB, 0xCA, 0xCD, 0x47, 0x48, 0x45, 0xA5, 0x4B, 0x4E, 0x01, 0x15, 0x2B};
	for (int round = 0; round < 1000; round++) {
		uint8_t blk[512];
		for (int i = 0; i < 512; i++) blk[i] = rnd();
		uint8_t *c = blk + 496;
		uint8_t wop;
		uint32_t r = rnd() % 100;
		if (r < 3) wop = 0xFF;
		else if (r < 6) wop = 0xFE;
		else if (r < 8) wop = 0x1B;
		else if (r < 10) wop = 0x1E;
		else {
			uint8_t op = ops[rnd() % sizeof ops];
			wop = op;
			c[0] = op;
			c[1] = (rnd() & 1) ? 0x10 : 0x00;
			c[9] = (uint8_t)((rnd() % 4) << 6);
			int pick = rnd() % 4;
			uint32_t lba = rnd() % 3400;
			if (pick == 0) { c[2] = 0; c[3] = lba >> 16; c[4] = lba >> 8; c[5] = lba; }
			else if (pick == 1) {   // MSF, standard and BCD
				uint8_t m, s, f; mac_cd_lba2msf(lba + 150, &m, &s, &f);
				c[3] = m; c[4] = s; c[5] = f;
				mac_cd_lba2msf(lba + 150 + rnd() % 900, &m, &s, &f);
				c[6] = m; c[7] = s; c[8] = f;
				if (rnd() & 1) { c[3] = rbcd(c[3]); c[4] = rbcd(c[4]); c[5] = rbcd(c[5]); c[6] = rbcd(c[6]); c[7] = rbcd(c[7]); }
			} else if (pick == 2) { // tracks
				c[4] = rnd() % 6; c[5] = rbcd(rnd() % 6); c[7] = rnd() % 6;
			}
			if (op == 0x45 || op == 0xA5) { c[6] = 0; c[7] = 0; c[8] = rnd() % 4; }
			if (op == 0x15) {
				c[4] = (rnd() % 3) ? 20 + rnd() % 8 : rnd() % 30;
				int bd = (rnd() % 3) ? 0 : 8;
				blk[3] = bd;
				if (bd) { blk[10] = 0x08; blk[11] = 0x00; }
				int base = bd ? 12 : 4;
				blk[base] = (rnd() % 4) ? 0x0E : 0x0D;
				blk[base + 8] = 1 + rnd() % 2; blk[base + 10] = 1 + rnd() % 2;
			}
			if (op == 0x4B) c[8] = rnd() & 1;
		}
		send_command(wop, blk);
		check_window(0x7ECC0000);
		if (round % 5 == 0) { check_window(0x7E420100); check_window(0x7EC20000); check_window(0x7E1A0E00); }
		int frames = (round % 4 == 0) ? 12 : 2;
		for (int k = 0; k < frames; k++) check_frame(k);
		if (errors > 30) break;
	}
	printf("player checked (%d errors, %d FileReads, %llu clocks; frames: %d had one, %d with sound)\n",
	       errors, n_reads, (unsigned long long)cyc, n_have, n_sound);

	// another slot: zeros, and the bus stays usable
	request(5, false, 1);
	{ uint8_t z[512] = {0}; check("slot 1", rbuf, z, 512); }

	// ---- the hard disk (slot 0, file 4): mounted at the next start, read, written, read back ----
	{
		hd.resize(3000 * 512 + 100);          // a size that is not whole blocks: the last part is not the disk's
		for (size_t i = 0; i < hd.size(); i++) hd[i] = (uint8_t)(rnd() >> 3);
		std::vector<uint8_t> want = hd;
		hd_fail = 2;                          // its first two FileGetSizes refused: asked again
		top->mount_req = 1; tick(); top->mount_req = 0;
		uint64_t t1 = cyc;
		bool hd_mounted = false;
		while (cyc - t1 < 5000000) {
			tick();
			if (top->img_mounted & 0x01) {
				hd_mounted = true;
				if (top->img_size != 3000ull * 512 || top->img_readonly) {
					printf("MISMATCH hd mount: size %llu, ro %d\n", (unsigned long long)top->img_size, top->img_readonly);
					errors++;
				}
				break;
			}
		}
		if (!hd_mounted) { printf("no hard disk mount\n"); errors++; }
		for (int i = 0; i < 100000; i++) tick();   // the CD's mount after it
		for (int k = 0; k < 300; k++) {
			uint32_t lba = (k < 20) ? k : rnd() % 3010;    // a stream, then anywhere, some past the end
			bool wr = k >= 20 && (rnd() & 3) == 0 && lba < 3000;
			if (wr) {
				for (int i = 0; i < 512; i++) drv_wbuf[i] = (uint8_t)rnd();
				if (!request(lba, true, 0)) { errors++; continue; }
				memcpy(&want[(size_t)lba * 512], drv_wbuf, 512);
				for (int i = 0; i < 40; i++) tick();
			} else {
				if (!request(lba, false, 0)) { errors++; continue; }
				uint8_t exp[512];
				if (lba < 3000) memcpy(exp, &want[(size_t)lba * 512], 512);
				else memset(exp, 0, 512);
				char what[64]; snprintf(what, sizeof what, "hd read %u", lba);
				check(what, rbuf, exp, 512);
			}
			if (errors > 30) break;
		}
		for (int i = 0; i < 30000000 && n_flush == 0; i++) tick();   // quiet: the flush comes
		if (hd != want) { printf("MISMATCH the image after the writes\n"); errors++; }
		if (n_flush == 0) { printf("no FileFlush after the writes\n"); errors++; }
		printf("hard disk checked (%d errors, %d FileWrites, %d flushes)\n", errors, n_writes, n_flush);
	}

	// ---- the floppy (slot 6's own lines, file 2): an 800K image, one or two blocks a read ----
	{
		fd.resize(819200);
		for (size_t i = 0; i < fd.size(); i++) fd[i] = (uint8_t)(rnd() >> 5);
		top->mount_req = 1; tick(); top->mount_req = 0;
		uint64_t t1 = cyc;
		bool fd_m = false;
		while (cyc - t1 < 5000000) {
			tick();
			if (top->fd_mounted) {
				fd_m = true;
				if (top->img_size != 819200 || !top->img_readonly) {
					printf("MISMATCH fd mount: size %llu, ro %d\n", (unsigned long long)top->img_size, top->img_readonly);
					errors++;
				}
				break;
			}
		}
		if (!fd_m) { printf("no floppy mount\n"); errors++; }
		for (int i = 0; i < 100000; i++) tick();
		static uint8_t fb[1024];
		for (int k = 0; k < 120; k++) {
			uint32_t lba = (k < 10) ? k : rnd() % 1610;
			int two = (rnd() & 1);
			memset(fb, 0xEE, sizeof fb);
			top->fd_lba = lba; top->fd_blk_cnt = two; top->fd_rd = 1;
			uint64_t t0 = cyc;
			while (!top->fd_ack) { tick(); if (cyc - t0 > 20000000) break; }
			top->fd_rd = 0;
			if (!top->fd_ack) { printf("no floppy ack for %u\n", lba); errors++; break; }
			while (top->fd_ack) { if (top->sd_buff_wr) fb[top->sd_buff_addr & 1023] = top->sd_buff_dout; tick(); }
			for (int i = 0; i < 20; i++) tick();
			uint8_t exp[1024];
			for (int i = 0; i < 1024; i++) { size_t a = (size_t)lba * 512 + i; exp[i] = a < fd.size() ? fd[a] : 0; }
			char what[64]; snprintf(what, sizeof what, "fd read %u x%d", lba, two + 1);
			check(what, fb, exp, two ? 1024 : 512);
			if (errors > 30) break;
		}
		printf("floppy checked (%d errors)\n", errors);
	}

	printf("%s: %d error(s), host %s\n", errors ? "FAIL" : "PASS", errors, host_le ? "LE" : "BE");
	delete top;
	return errors ? 1 : 0;
}
