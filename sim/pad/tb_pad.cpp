// tb_pad.cpp: gb_pad's combinations, taps and trackball (HOLD_CLKS 100, RAMP_SH 4).
//   sim/pad/run.sh
#include <cstdio>
#include "Vgb_pad.h"
#include "verilated.h"
static Vgb_pad *t;
static int errors = 0;
static void tick(int n = 1) { while (n--) { t->clk = 0; t->eval(); t->clk = 1; t->eval(); } }
static void btn(int st, int se, int l = 0, int r = 0) { t->b_start = st; t->b_select = se; t->b_l = l; t->b_r = r; }
#define EXPECT(c, msg) do { if (!(c)) { printf("FAIL: %s (joystick %04x stick %04x mode %d)\n", msg, t->joystick, t->stick, t->ball_mode); errors++; } } while (0)
static const int CIRCLE = 1 << 10, SQUARE = 1 << 12, DIAMOND = 1 << 11, L = 1 << 8, R = 1 << 9, GREEN = 1 << 4, RIGHT = 1;
int main(int argc, char **argv) {
	Verilated::commandArgs(argc, argv);
	t = new Vgb_pad; tick(5);
	// Start held: nothing for the hold-off, then Circle while held
	btn(1, 0); tick(50); EXPECT(!(t->joystick & CIRCLE), "Start early");
	tick(80); EXPECT(t->joystick & CIRCLE, "Start held");
	btn(0, 0); tick(3); EXPECT(!(t->joystick & CIRCLE), "Start released");
	// a quick Select tap is still sent
	btn(0, 1); tick(10); btn(0, 0); tick(3); EXPECT(t->joystick & SQUARE, "Select tap sent");
	tick(120); EXPECT(!(t->joystick & SQUARE), "Select tap ends");
	// Start then Select within the hold-off: trackball mode, no Circle or Square at any point
	int stray = 0;
	btn(1, 0); for (int i = 0; i < 30; i++) { tick(); stray |= t->joystick & (CIRCLE | SQUARE); }
	btn(1, 1); for (int i = 0; i < 300; i++) { tick(); stray |= t->joystick & (CIRCLE | SQUARE); }
	btn(0, 1); for (int i = 0; i < 300; i++) { tick(); stray |= t->joystick & (CIRCLE | SQUARE); }
	btn(0, 0); tick(5);
	EXPECT(!stray, "no stray Circle/Square on the combination");
	EXPECT(t->ball_mode, "trackball mode on");
	// trackball: the D-pad moves the stick, not the D-pad bits; speed ramps
	t->b_right = 1; tick(3);
	EXPECT(!(t->joystick & RIGHT) && (t->stick & 0xFF) == 40, "trackball right, slow");
	tick(16 * 60);
	EXPECT((t->stick & 0xFF) == 126, "trackball right, full speed");
	t->b_right = 0; tick(2); t->b_up = 1; tick(3);
	EXPECT(((t->stick >> 8) & 0xFF) == (uint8_t)(-40) && (t->stick & 0xFF) == 0, "trackball up");
	t->b_up = 0; t->b_a = 1; tick(3); EXPECT(t->joystick & GREEN, "A is Green (the click)"); t->b_a = 0;
	// off again
	btn(1, 1); tick(5); btn(0, 0); tick(5);
	EXPECT(!t->ball_mode, "trackball mode off");
	t->b_right = 1; tick(3); EXPECT((t->joystick & RIGHT) && t->stick == 0, "D-pad again"); t->b_right = 0;
	// L, R, and both: Diamond only
	btn(0, 0, 1, 0); tick(3); EXPECT((t->joystick & (L | R | DIAMOND)) == L, "L");
	btn(0, 0, 1, 1); tick(3); EXPECT((t->joystick & (L | R | DIAMOND)) == DIAMOND, "L+R is Diamond");
	btn(0, 0, 0, 0); tick(3); EXPECT((t->joystick & (L | R | DIAMOND)) == 0, "released");
	printf("%s: %d error(s)\n", errors ? "FAIL" : "PASS", errors);
	delete t; return errors != 0;
}
