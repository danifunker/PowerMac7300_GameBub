// ============================================================================
// gb_clocks.sv: every clock the core uses, from one MMCM.
//
//   50 MHz x 18 = 900 MHz VCO (Artix-7 -1 range: 600..1200 MHz), PFD 50 MHz
//     CLKOUT0  /12  75.00 MHz  clk_cpu      DSPPC603 and the machine (clk)
//     CLKOUT1  /9  100.00 MHz  clk_mem      SDRAM, VRAM, disks, the picture
//                                           (clk_b), and the framework's
//                                           system clock
//     CLKOUT2  /5  180.00 MHz  clk_spi      the MCU's SPI (at least 160 MHz)
//     CLKOUT3  /N              clk_display  the panel (N: PowerMac7300.scala)
//
// (The Pippin port's 800 MHz VCO has no whole divider for 75 MHz; 900 MHz
// gives all four from whole dividers.)
//
// clk_cpu and clk_mem come from the same MMCM, but the machine treats them as
// unrelated: everything between them goes through DSPPC603_memcdc and
// two-register synchronisers (ppc7300.xdc makes them asynchronous groups, as
// MacPPC7300.sdc does on MiSTer).
//
// The display clock's net is named clk_dpi: framework releases before v1.1.0
// matched that name in common.xdc (MacLC_GameBub's note).
//
// SPDX-License-Identifier: GPL-3.0-or-later
// ============================================================================
`default_nettype none

module gb_clocks #(
	parameter integer DISPLAY_DIVIDER = 31
)(
	input  wire clk_in_50mhz,
	output wire clk_cpu,
	output wire clk_mem,
	output wire clk_spi,
	output wire clk_display,
	output wire locked
);

	wire clk_fb, clk_fb_buf;
	wire clk_cpu_u, clk_mem_u, clk_spi_u;
	wire clk_dpi;

	MMCME2_BASE #(
		.BANDWIDTH          ("OPTIMIZED"),
		.CLKIN1_PERIOD      (20.000),
		.DIVCLK_DIVIDE      (1),
		.CLKFBOUT_MULT_F    (18.000),
		.CLKFBOUT_PHASE     (0.0),
		.CLKOUT0_DIVIDE_F   (12.000),
		.CLKOUT1_DIVIDE     (9),
		.CLKOUT2_DIVIDE     (5),
		.CLKOUT3_DIVIDE     (DISPLAY_DIVIDER),
		.CLKOUT0_PHASE      (0.0),
		.CLKOUT1_PHASE      (0.0),
		.CLKOUT2_PHASE      (0.0),
		.CLKOUT3_PHASE      (0.0),
		.CLKOUT0_DUTY_CYCLE (0.5),
		.CLKOUT1_DUTY_CYCLE (0.5),
		.CLKOUT2_DUTY_CYCLE (0.5),
		.CLKOUT3_DUTY_CYCLE (0.5),
		.STARTUP_WAIT       ("FALSE")
	) mmcm (
		.CLKIN1   (clk_in_50mhz),
		.CLKFBIN  (clk_fb_buf),
		.CLKFBOUT (clk_fb),
		.CLKFBOUTB(),
		.CLKOUT0  (clk_cpu_u),
		.CLKOUT0B (),
		.CLKOUT1  (clk_mem_u),
		.CLKOUT1B (),
		.CLKOUT2  (clk_spi_u),
		.CLKOUT2B (),
		.CLKOUT3  (clk_dpi),
		.CLKOUT3B (),
		.CLKOUT4  (),
		.CLKOUT5  (),
		.CLKOUT6  (),
		.LOCKED   (locked),
		.PWRDWN   (1'b0),
		.RST      (1'b0)
	);

	BUFG bufg_fb      (.I(clk_fb),    .O(clk_fb_buf));
	BUFG bufg_cpu     (.I(clk_cpu_u), .O(clk_cpu));
	BUFG bufg_mem     (.I(clk_mem_u), .O(clk_mem));
	BUFG bufg_spi     (.I(clk_spi_u), .O(clk_spi));
	BUFG bufg_display (.I(clk_dpi),   .O(clk_display));

endmodule

`default_nettype wire
