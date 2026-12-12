//============================================================================
//
//  DSPPC604 - PowerPC 604-class CPU core
//  Half of one way of a cache's data: four of each line's eight words (the
//  even ones, or the odd ones), written a line's half at a time, read a
//  word at a time
//
//  The write port is a row of four words, one row per set, with a write
//  enable per word (a fill writes all four, a store one). The read port
//  is one word: address {set, word slot}; slot s is bits 32s+31 downward
//  of the row. The RAM then picks the word, so that a read does not bring
//  the whole line out to be chosen from by multiplexers (the slowest part
//  of a load's answer). A read of the row being written gives the old
//  data; DSPPC604_cache forwards the written words itself.
//
//  Quartus 17 does not infer a mixed-width RAM with write enables, so the
//  FPGA build instantiates altsyncram (M10K: 128-bit write with byte
//  enables, 32-bit read); Verilator uses the equivalent model.
//
//============================================================================

module DSPPC604_cache_ram
#(
	parameter int IDXW = 7                   // 128 sets; 8 for 256
)
(
	input  logic            clk,
	input  logic [IDXW+1:0] raddr,           // {set, word slot}
	output logic [31:0]     q,
	input  logic [3:0]      we,              // one per word slot
	input  logic [IDXW-1:0] waddr,
	input  logic [127:0]    d                // slot s in bits 32s+31 downward
);

`ifdef VERILATOR
logic [127:0] ram [1 << IDXW];
always_ff @(posedge clk) begin
	q <= ram[raddr[IDXW+1:2]][32*raddr[1:0] +: 32];
	for (int s = 0; s < 4; s++)
		if (we[s]) ram[waddr][32*s +: 32] <= d[32*s +: 32];
end
`else
// Game Bub (Vivado): the asymmetric simple-dual-port RAM of UG901, a wide
// write as four narrow writes at {waddr, slot}, a narrow registered read.
// Same contents and read-during-write (old data) as MiSTer's altsyncram.
(* ram_style = "block" *) logic [31:0] ram [4 << IDXW];
always_ff @(posedge clk) begin
	for (int s = 0; s < 4; s++)
		if (we[s]) ram[{waddr, s[1:0]}] <= d[32*s +: 32];
end
always_ff @(posedge clk)
	q <= ram[raddr];
`endif

endmodule
