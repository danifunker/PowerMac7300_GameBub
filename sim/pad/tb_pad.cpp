// gb_pad with DPAD_POINTER: the stick's size held right, by speed and acceleration
// (RAMP_SH 4 here: a step every 128 clocks with DPAD_POINTER), and the D-pad bits never set.
#include "Vgb_pad.h"
#include <cstdio>
static Vgb_pad *t;
static void tick() { t->clk = 0; t->eval(); t->clk = 1; t->eval(); }
int main() {
	t = new Vgb_pad;
	int errors = 0;
	const int top[6] = {36, 44, 60, 68, 84, 108};
	const int acc_top[6] = {44, 60, 92, 108, 124, 124};
	for (int acc = 0; acc < 2; acc++)
		for (int s = 0; s < 6; s++) {
			t->speed = s; t->accel = acc; t->b_right = 0;
			for (int i = 0; i < 40; i++) tick();
			t->b_right = 1; tick(); tick();
			int first = (signed char)(t->stick & 0xFF);
			for (int i = 0; i < 300; i++) tick();
			int mid = (signed char)(t->stick & 0xFF);
			for (int i = 0; i < 128 * 12; i++) tick();
			int last = (signed char)(t->stick & 0xFF);
			if (t->joystick & 0xF) { printf("D-pad bits set\n"); errors++; }
			int want_first = acc ? 36 : top[s], want_last = acc ? acc_top[s] : top[s];
			int want_mid = acc ? (want_last < 52 ? want_last : 52) : top[s];   // 300 clocks: two steps
			printf("speed %d accel %d: %d, %d, then %d (counts a poll %d, %d, then %d)\n", s, acc, first, mid, last,
			       (first - 24) / 8, (mid - 24) / 8, (last - 24) / 8);
			if (first != want_first || mid != want_mid || last != want_last) {
				printf("  want %d, %d, then %d\n", want_first, want_mid, want_last); errors++; }
			t->b_right = 0;
		}
	printf("%s: %d error(s)\n", errors ? "FAIL" : "PASS", errors);
	return errors != 0;
}
