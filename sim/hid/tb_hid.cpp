// tb_hid.cpp: gb_hid (a dock keyboard and mouse as the ADB's PS/2 inputs).
// Keys: every usage given goes out once, in order, with its set 2 code and
// extended bit, pressed and released; unknown usages are dropped. Mouse:
// the motion given adds up to the motion sent (Y turned up positive), no
// report over 255 counts an axis, and button changes are sent.
//   sim/hid/run.sh
// SPDX-License-Identifier: GPL-3.0-or-later
#include <cstdio>
#include <cstdlib>
#include <vector>
#include "Vgb_hid.h"
#include "verilated.h"

static Vgb_hid *top;
static int errors = 0;
static int k_tog = 0, m_tog = 0;
static std::vector<int> keys;     // {pressed << 9 | ext << 8 | code}
static long sx = 0, sy = 0;
static int last_btn = 0;

static void tick() {
	top->clk = 0; top->eval();
	top->clk = 1; top->eval();
	int kt = (top->ps2_key >> 10) & 1, mt = (top->ps2_mouse >> 24) & 1;
	if (kt != k_tog) { k_tog = kt; keys.push_back(top->ps2_key & 0x3FF); }
	if (mt != m_tog) {
		m_tog = mt;
		int b0 = top->ps2_mouse & 0xFF;
		int x = (top->ps2_mouse >> 8) & 0xFF, y = (top->ps2_mouse >> 16) & 0xFF;
		if (b0 & 0x10) x -= 256;
		if (b0 & 0x20) y -= 256;
		if (!(b0 & 0x08)) { printf("bit 3 clear\n"); errors++; }
		if (x > 255 || x < -255 || y > 255 || y < -255) { printf("report too big\n"); errors++; }
		sx += x; sy -= y; last_btn = b0 & 7;
	}
	top->m_move = 0; top->m_btn_wr = 0; top->k_wr = 0;
}

int main(int argc, char **argv) {
	Verilated::commandArgs(argc, argv);
	top = new Vgb_hid;
	top->reset = 1; for (int i = 0; i < 4; i++) tick(); top->reset = 0;
	// keys: a, left GUI, Up, an unknown usage, released in turn
	int usages[] = {0x04, 0xE3, 0x52, 0x01, 0x28};
	int want[]   = {0x01C, 0x11F, 0x175, -1, 0x05A};
	for (int p = 1; p >= 0; p--)
		for (int u : usages) { top->k_wr = 1; top->k_event = (p << 8) | u; tick(); tick(); }
	for (int i = 0; i < 20 * 200; i++) tick();
	std::vector<int> exp;
	for (int p = 1; p >= 0; p--) for (int w : want) if (w >= 0) exp.push_back((p << 9) | w);
	if (keys != exp) {
		printf("keys: got");  for (int k : keys) printf(" %03X", k);
		printf(", want"); for (int k : exp) printf(" %03X", k); printf("\n"); errors++;
	}
	// mouse: many small moves, some big ones, buttons; at 1x without acceleration
	// (unchanged), then at other speeds with it (the fraction carried: a model's sums)
	static const int speed4[6] = {1, 2, 3, 4, 6, 8};
	auto gain4 = [](int d, bool acc) { int a = d < 0 ? -d : d; return !acc || a <= 3 ? 4 : a <= 8 ? 6 : a <= 16 ? 8 : 12; };
	auto floordiv16 = [](long v) { return v >= 0 ? v / 16 : -((-v + 15) / 16); };
	int cases[][2] = {{3, 0}, {1, 1}, {5, 1}, {0, 0}};
	for (auto &c : cases) {
		top->m_speed = c[0]; top->m_accel = c[1];
		top->reset = 1; tick(); tick(); top->reset = 0;   // the fraction kept from the last case
		sx = sy = 0;
		long tx = 0, ty = 0, ax = 0, ay = 0;
		srand(1);
		for (int i = 0; i < 3000; i++) {
			int dx = (rand() % 41) - 20, dy = (rand() % 41) - 20;
			if (i % 500 == 7) { dx = 900; dy = -1300; }
			top->m_move = 1; top->m_dx = (uint16_t)dx; top->m_dy = (uint16_t)dy;
			ax += (long)dx * speed4[c[0]] * gain4(dx, c[1]);
			ay += (long)dy * speed4[c[0]] * gain4(dy, c[1]);
			long wx = floordiv16(ax), wy = floordiv16(ay);
			tx += wx; ty += wy; ax -= wx * 16; ay -= wy * 16;
			tick();
			if (i == 1000) { top->m_btn_wr = 1; top->m_btn = 1; }
			if (i == 2000) { top->m_btn_wr = 1; top->m_btn = 0; }
			for (int k = 0; k < 37; k++) tick();
		}
		top->m_btn_wr = 1; top->m_btn = 2; tick();
		for (int i = 0; i < 4000; i++) tick();
		if (sx != tx || sy != ty) { printf("motion (speed %d, accel %d): sent %ld,%ld, given %ld,%ld\n", c[0], c[1], sx, sy, tx, ty); errors++; }
		if (last_btn != 2) { printf("buttons: %d\n", last_btn); errors++; }
		top->m_btn_wr = 1; top->m_btn = 0; tick(); for (int i = 0; i < 400; i++) tick();
	}
	printf("%s: %d error(s), %zu keys\n", errors ? "FAIL" : "PASS", errors, keys.size());
	return errors ? 1 : 0;
}
