# Fit check: the 7300 machine on the Game Bub's XC7A100T

`fit.tcl` synthesises, places and routes `MacPPC7300_system` alone
(`fit_top.sv`), out of context, on the Game Bub rev 4's FPGA
(XC7A100T-1CSG324), so the machine's size and clock can be measured before
the Game Bub glue is written. Every input comes from a port and every output
the real core will use goes to one; the test-bench outputs (trace, CPU and
VRAM taps, performance counters) are left open and removed, as on MiSTer.

```powershell
.\syn\fit\run_fit.ps1 lut16 15.0 10.0 1 IC_IDXW=7 DC_IDXW=7 BTB_BITS=9 ITT_BITS=9
```

Arguments: a tag, the CPU and memory clock periods in ns, 1 to place and
route (0 stops after synthesis), then `fit_top` parameters. Reports go to
`build/fit/<tag>/`, the log to `build/fit/<tag>.log`. A run takes about
25 minutes with Vivado 2025.2 on Windows.

## Results (2026-12-11, MiSTer c5a540f, Vivado 2025.2)

Configuration `lut16`: CPU clock 15 ns, memory clock 10 ns, no L2,
16 KB instruction and data caches in LUT RAM, 512-entry BTB and indirect
target table (MiSTer: 64 KB I-cache, 16 KB D-cache, 2048/4096 entries,
128 KB L2). Ethernet, the serial port and every other device still in.

**Post-route utilisation of the machine alone:**

| | Used | XC7A100T | |
|---|---|---|---|
| LUTs | 47,425 (7,356 as LUT RAM) | 63,400 | 75 % |
| Registers | 24,698 | 126,800 | 19 % |
| Block RAM tiles | 32.5 (15 RAMB36 + 35 RAMB18) | 135 | 24 % |
| DSP48 | 25 | 240 | 10 % |

| Block | LUTs | LUT RAM | Regs | RAMB36 | RAMB18 | DSP |
|---|---|---|---|---|---|---|
| CPU (DSPPC604), total | 30,560 | 6,976 | 11,070 | 3 | 26 | 20 |
| of which the FPU | 7,082 | 0 | 1,555 | 0 | 0 | 16 |
| of which the D-cache | 6,914 | 2,822 | 1,188 | 0 | 4 | 0 |
| of which the I-cache | 4,533 | 2,822 | 435 | 0 | 4 | 0 |
| Machine (Grand Central, Cuda, disks, ...) | 15,386 | 36 | 10,624 | 7 | 9 | 2 |
| of which Grand Central | 10,123 | 30 | 5,808 | 3 | 4 | 0 |
| Video scan-out | 766 | 0 | 990 | 4 | 0 | 3 |
| VRAM write combiner | 631 | 328 | 374 | 0 | 0 | 0 |

**With the rest of the core**, sized from the Mac LC port's routed build
(framework, display, SPI, host protocol, on-demand disks with the CD cue
parser, debug UART: about 9,700 LUTs and 99 block RAM tiles, 96 of them the
framework's two 512x384x9 framebuffers), plus an estimated 1,500 LUTs for
the two SDRAM controllers and the VRAM path:

| | Estimate | XC7A100T |
|---|---|---|
| LUTs | ~58,600 | 63,400 (92 %) |
| Block RAM tiles | ~131.5 | 135 (97 %) |

**Timing** (post-route, out of context):

| Clock | Target | Slack | Fmax |
|---|---|---|---|
| CPU and machine | 66.7 MHz | −0.918 ns | ~62.8 MHz |
| Memory | 100 MHz | +0.500 ns | ~105 MHz |

884 of the CPU clock's 893 failing paths start at the FPU's rounding
register (`fpu/rn_q`, 25 to 28 logic levels into the FPSCR and the
completion and BTB write logic). Without them the worst path is −0.249 ns
(a D-cache tag read to the I-cache's LUT-RAM read): about 65 MHz.

### Other configurations

- **MiSTer's RTL as is** builds the caches, their tags and the BTB metadata
  from registers (Vivado infers no RAM from the altsyncram, from a 2-D array
  of structs, or from an array of structs): 400k LUTs and 332k registers.
  The import patches (`scripts/import_ppc7300.py`) fix all three.
- **64 KB block-RAM I-cache with an 8 KB LUT-RAM D-cache** (`ib64d8`):
  42,366 LUTs but 48.5 block RAM tiles, ~147.5 with the framework. Does not
  fit. Xilinx block RAM has no 128-bit write port, so a cache costs 16
  RAMB36 at any size up to 64 KB; at 16 KB LUT RAM is far cheaper.

## Conclusions

1. **The machine fits**, with no L2, 16 KB LUT-RAM L1 caches and smaller
   branch tables. Block RAM is the limit and is nearly all used.
2. **About 60 MHz CPU** once it sits next to the framework, given the
   chip at 90 %+, after fixing the FPU rounding path (MiSTer has an
   `FPU_OPERAND_REG` option; the rounding-to-FPSCR path needs its own
   register stage). MiSTer runs 70 MHz (100 MHz overclocked).
3. **Room to make**, in order of value:
   - Ethernet: MACE, its bridge and its two DMA channels (~1,600 LUTs and a
     block RAM), useless without a network.
   - An 8 KB D-cache (`DC_IDXW=6`): −1,400 LUTs.
   - The serial port's DMA channels, if the modem port is not brought out
     on the PMOD header.
4. **Colour on the panel**: the framework's framebuffers hold 9 bits a pixel
   (3/3/3) at 512x384, and nothing larger fits in block RAM. The Mac can run
   in thousands or millions of colours from the 4 MB VRAM in the second
   SDRAM chip, but the picture reaches the panel dithered to 512 colours.
