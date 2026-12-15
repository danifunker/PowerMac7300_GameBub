// MacPPC7300_cdaudio with its ring of 16 frames, at the CPU's 75 MHz (a frame is
// 1,000,000 clocks). The bench is the drive's channel and frame buffer: each frame
// asked is the next at the bench's playhead, answered after 2 ms, with a
// 150 ms stall (a file switch on the card) every 30 frames. Checked: the
// frames start in playhead order, never more than a frame's time and a bit
// apart once playing; a seek (a new flush generation) plays the new place at
// once; a stop with a frame in flight does not wedge the ring.
#include "VMacPPC7300_cdaudio.h"
#include <cstdio>
#include <cstdint>
#include <vector>

static VMacPPC7300_cdaudio *t;
static uint64_t clk;
static std::vector<int> slot_frame(16, -1);
static int playhead = 0, gen = 1;
static bool pend = false, done_next = false;
static uint64_t pend_at;
static int pend_slot, pend_kind, served = 0;   // kind: 0 TOC, 1 status, 2 frame
static int errors = 0;
static long last_start_clk = -1, max_gap = 0, last_frame = -1;
static int starts = 0;
static bool check_gaps = false, stopped = false;
static const long FR = 1000000;   // a frame's clocks
static uint32_t stall_every = 30, stall_clks = 150 * FR * 75 / 1000;

static void tick() {
	uint32_t ra = t->fr_ra;
	t->a_done = done_next; done_next = false;
	t->clk = 0; t->eval(); t->clk = 1; t->eval();
	clk++;
	t->fr_q = 0;  // the samples' values are not checked, only which frame is read
	t->eval();
	// a frame's first byte read: a frame starts
	if (ra % 2352 == 0 && ra < 16 * 2352) {
		static uint32_t last_ra = 0xFFFFFFFF;
		if (ra != last_ra) {
			int f = slot_frame[ra / 2352];
			if (check_gaps && last_start_clk >= 0) {
				long gap = (long)clk - last_start_clk;
				if (gap > max_gap) max_gap = gap;
				if (gap > FR + FR / 50) { printf("gap of %ld clocks before frame %d at %llu\n", gap, f, (unsigned long long)clk); errors++; }
			}
			if (last_frame >= 0 && f != last_frame + 1) { printf("frame %d after %d at %llu\n", f, last_frame, (unsigned long long)clk); errors++; }
			last_frame = f; last_start_clk = clk; starts++;
		}
		last_ra = ra;
	}
	// the channel
	if (!pend && t->a_req && !t->a_done) {
		pend = true;
		pend_kind = t->a_frame ? 2 : (t->a_lba == 0x7FFF0000u ? 0 : 1);
		pend_slot = t->a_slot;
		uint32_t lat = 2 * FR * 75 / 1000;
		if (pend_kind == 2 && stall_every && served % stall_every == stall_every - 1) lat = stall_clks;
		pend_at = clk + lat;
	}
	if (pend && clk >= pend_at) {
		pend = false;
		if (pend_kind == 0) { t->cap_hdr = 0x4D434441; t->cap_ver = 2; t->cap_flags = 1; }
		else if (pend_kind == 1) { t->cap_hdr = 0x00000000; }
		else {
			if (stopped) { t->pad_ast = 5; t->pad_have = 0; }   // the Main stopped too
			else {
				slot_frame[pend_slot] = playhead++;
				t->pad_ast = 0; t->pad_have = 1; t->pad_gen = gen;
				served++;
			}
		}
		done_next = true;
	}
}

static void run(uint64_t n) { for (uint64_t i = 0; i < n; i++) tick(); }

int main() {
	t = new VMacPPC7300_cdaudio;
	t->cpu_fast = 0; t->mounted = 0; t->reset = 1;
	run(10);
	t->reset = 0; t->mounted = 1;
	run(FR);                            // the TOC's header
	if (!t->toc_ready) { printf("no TOC\n"); errors++; }
	t->fwd_ev = 1; tick(); t->fwd_ev = 0;  // PLAY: the status says playing
	run(15 * FR);
	check_gaps = true;
	run(225 * FR);                       // 3 s: ~7 stalls of 150 ms
	printf("3 s with 150 ms stalls every 30 frames: %d frames started, longest gap %ld clocks (a frame is %ld)\n", starts, max_gap, FR);
	// a seek: the Main's flush generation changes, the playhead moves
	gen++; playhead = 10000;
	check_gaps = false;
	uint64_t seek_at = clk;
	while (last_frame < 10000 && clk - seek_at < 15 * FR) {   // a frame already playing may finish
		int lf = last_frame; tick();
		if (last_frame != lf && last_frame < 10000) last_frame = 9999;
	}
	printf("after a seek: frame %ld started %llu clocks later\n", last_frame, (unsigned long long)(clk - seek_at));
	if (last_frame != 10000 || clk - seek_at > 3 * FR) { printf("  the seek did not play at once\n"); errors++; }
	check_gaps = true; last_start_clk = clk;
	run(75 * FR);
	// a stop with a frame in flight, then PLAY again
	check_gaps = false;
	while (!(pend && pend_kind == 2)) tick();
	stopped = true;
	t->stop_ev = 1; tick(); t->stop_ev = 0;
	int before = last_frame; last_frame = -1;
	run(2 * FR);
	if (last_frame != -1) { printf("frame %ld played after the stop\n", last_frame); errors++; }
	stopped = false;
	t->fwd_ev = 1; tick(); t->fwd_ev = 0;
	uint64_t play_at = clk;
	while (last_frame == -1 && clk - play_at < 30 * FR) tick();
	printf("after a stop and PLAY: frame %ld (stopped after %d) started %llu clocks later\n", last_frame, (int)before, (unsigned long long)(clk - play_at));
	if (last_frame == -1 || clk - play_at > 3 * FR) { printf("  the ring did not start again\n"); errors++; }
	check_gaps = true; last_start_clk = clk; max_gap = 0;
	run(150 * FR);
	printf("2 s more: longest gap %ld clocks\n", max_gap);
	printf("%s: %d error(s)\n", errors ? "FAIL" : "PASS", errors);
	return errors != 0;
}
