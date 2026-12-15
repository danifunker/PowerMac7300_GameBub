# Power Macintosh 7300 for the Game Bub: the port

## 1. What it is

| | |
|---|---|
| Machine | The Power Macintosh 7300's board (TNT: Hammerhead memory, Bandit PCI, Grand Central I/O, Control video, Cuda), from the MiSTer core (`../MacPPC7300_MiSTer`) |
| CPU | A PowerPC 603 at 75 MHz (DSPPC603, the Bandai Pippin core's: `../BandaiPippin_MiSTer`), in the 604e's place. No 7300 had a 603: the real ones ran a 604e at 166-200 MHz, which this FPGA cannot. The 7300 ROM runs a 603 (it boots dingusppc's 7300 with a 603's PVR to the Mac OS 7.6.1 Finder) |
| CPU sizes | The 603's 8 KB two-way caches; BTB and indirect target table of 512 entries; no L2 |
| RAM | 8, 16, 24 or 32 MB (the menu, 32 by default), SDRAM chip 1 alone: the CPU's RAM never waits behind the picture |
| VRAM | 4 MB (Control's standard and optional banks), SDRAM chip 0, with the ROM in that chip's top 4 MB (2026-12-13 evening: was RAM and ROM on chip 0, the VRAM alone on chip 1, which left RAM at 24 MB) |
| Picture | 640 x 480 at 60 Hz: the monitor is a VGA one (sense 7, extended 0x17; 2026-12-14: Apple's 13-inch RGB's 66.7 Hz outran the frames' writer and flickered), kept by the core in two frames of its own (the Minimig port's framework patches, as the Pippin port) |
| Disks | A hard disk image (`.hda`, `.img`, `.vhd`), read and written on the SD card; a floppy image (400K, 800K, 720K, 1.44 MB, raw or DiskCopy 4.2), read only; a CD image (CHD through `scripts/chd2cue.sh`, CUE/BIN, ISO, Toast) with its audio. Each is taken at the Mac's start |
| NVRAM | Grand Central's 8 KB NVRAM (Mac OS's PRAM: startup disk, sound, the Monitors and other control panels' settings) kept in `MacPPC7300.nvr` in the core's folder: loaded at each start, saved by the host when the core is left normally (the Mac LC port's way with its PRAM; `gb_nvram.sv`) |
| Input | The pad is the mouse (D-pad or stick moves the pointer, A clicks). A USB keyboard and mouse on the dock with the Minimig port's firmware forks (section 4) |
| Framework | v1.1.0 (`ea5a519`) with the Minimig port's five patches in `patches/framework/`, applied by `tools/patch_framework.sh` |
| Licence | GPL-3.0-or-later: the machine is GPL-2.0-or-later (the 7300 and Pippin cores), the Game Bub layer and the Minimig port's patches GPL-3.0-or-later |
| Repository | https://github.com/danifunker/PowerMac7300_GameBub (1.0.0, 2026-12-14) |

## 2. Where things come from

`scripts/import_ppc7300.py` imports `rtl/ppc7300/`: the machine from the 7300
core and the CPU from the Pippin core, with Vivado's patches (cache RAMs,
tag RAMs, the BTB's metadata) and one for the 603: the system wrapper's
DSPPC604 becomes a DSPPC603 (its two extra debug ports tied off). Do not edit
`rtl/ppc7300/` by hand.

`rtl/gamebub/` is the Game Bub layer, from the Pippin port
(`../BandaiPippin_GameBub`):

| File | |
|---|---|
| `ppc7300_gamebub.sv` | the top: the 7300's system wrapper and everything below |
| `gb_clocks.sv` | 900 MHz VCO: CPU 75, memory 100, SPI 180, the panel 29.03 MHz |
| `gb_host.sv` | the host protocol, the ROM's upload, the settings, the dock's keyboard and mouse registers |
| `gb_maccd.sv` | the disks through the MCU: the hard disk (FileRead, FileWrite, FileFlush), the floppy (FileRead) and the CD (the MiSTer Main's Mac CD layer in logic) |
| `gb_hid.sv` | the dock's keyboard and mouse as the ADB's PS/2 inputs |
| `gb_nvram.sv` | the NVRAM's copy: the host's file in and out, Grand Central's NVRAM loaded before the CPU starts and copied back after the Mac writes it |
| `gb_sdram.sv`, `gb_vram_port.sv` | both SDRAM chips, the VRAM's DDR3 port on chip 1 |
| `gb_fb.sv` | the picture's two frames |
| `gb_pad.sv` | the buttons |

## 3. Checks

- `scripts/lint.sh`: Verilator lint of the whole core.
- `sim/machine/run.sh`: the whole machine under Verilator, in lockstep with
  dingusppc's CPU after every instruction (the Pippin core's bench with the
  7300's memory map). `--rom`, `--ram`, `--max-instr`, `--disk0`, `--cd`,
  `--frame-at N --frame-out FILE`.
- `sim/machine/machref/`: dingusppc's whole 7300, for device-by-device
  comparison (`--machine pm7300 --cpu 750 --pvr 00030100`).
- `sim/maccd` (with the hard disk and floppy), `sim/nvram`, `sim/hid`,
  `sim/vram`, `sim/vidload`, `sim/pad`: the Game Bub layer's benches.

## 4. The dock's keyboard and mouse

The stock Game Bub firmware gives a core gamepads only. The Minimig port's
forks of the handheld and dock firmware (`apolkosnik/gamebub`,
`apolkosnik/dock-firmware`) write a dock keyboard's keys (USB HID usages) and
a mouse's motion and buttons into the core's host registers 0x1030-0x103C;
this core takes the same registers (`gb_hid.sv`). The fork sends them only to
the cores whose IDs it knows (`apolkosnik.Minimig` and its variants), so this
core (`danifunker.PowerMac7300`) needs the fork told of its ID.

## 5. Timing at 75 MHz (2026-12-13)

The first full build missed 75 MHz by 0.83 ns (the CPU clock's worst path
-0.75 ns, 203 endpoints; one SDRAM chip select -0.10 ns). Four changes, all
but the last in `scripts/import_ppc7300.py`'s patches:

| Path | Fix |
|---|---|
| the data cache's tag compare, through its icbi request, to the instruction cache's read address (a fanout of 1,060 LUT RAM address pins) | `patch_cache_icbi`: the request from `S_ICBI` only, a clock later |
| a block RAM's 2.45 ns from clock to data in front of every tag compare (the load's data into WB, the memory unit's and MMU's next state) | `patch_cache_tags`: the tag RAMs in LUT RAM, read into their register as the data RAMs are |
| EX's commit to the BTB's LUT RAM writes | `patch_btb_write_late`: the writes registered, a clock later |
| chip 1's select through an inverter, outside the I/O block | `gb_sdram`: a register for each chip's select |

The second build: all constraints met. CPU clock +0.174 ns, memory clock
+0.146 ns, SDRAM outputs +2.371 ns; 49,776 LUTs (78.5 %), slices 96.4 %,
67 block RAM tiles of 135. The patched CPU runs Mac OS 7.6.1's boot from the
hard disk in lockstep with dingusppc for 400 million instructions (identical).

The 68K emulator's code does not fit the 603's 8 KB instruction cache: in
that run 18 % of the cycles wait for a fetch. With 68 block RAM tiles free, a
larger instruction cache is the next speed-up to try.

The floppy's build (2026-12-13 evening) missed by one path each: the
divider's sticky bit (-0.17 ns) and gb_sdram's `ready` (-0.05 ns, routing).
`patch_fpu_sticky` tests the remainder as an equality beside the last
subtraction (the same value on 5 million operand pairs), and `ready` has a
copy with a fanout limit for the controller's own use. Then: CPU +0.078 ns,
memory +0.252 ns, SPI +0.093 ns; 50,271 LUTs, slices 96.5 %.

The NVRAM's build (19:21): all constraints met. CPU +0.108 ns, memory
+0.241 ns, SPI +0.347 ns; 50,386 LUTs (79.5 %), slices 95.7 %, 69 block RAM
tiles.

The 32 MB layout's build (20:03): all constraints met. CPU +0.355 ns, memory
+0.095 ns; 50,424 LUTs. sim/vram/run_swap.sh checks the controller with this
layout (seeds 1-3).

## 6. The first board days (2026-12-14), 1.0.0

| Problem on the board | Cause and fix |
|---|---|
| Black screen after the chime | The BTB's metadata RAMs had two write ports (the reset sweep and the update), so Vivado built true dual-port RAMs whose reads collide with writes (Synth 8-6430): a false BTB hit sent Open Firmware's FCode evaluator astray. `patch_btb_write_late` writes them through one port. |
| The hard disk not found | The firmware does not answer file commands as the core starts: `gb_maccd` waits MOUNT_DELAY and retries the disk's FileGetSize. A 4 GB image is not found by the firmware; 1 GB is. |
| Flicker | The 13-inch monitor's 30.24 MHz, 66.7 Hz picture outran `gb_fb`'s writer: the core is now a VGA monitor (640 x 480, 60 Hz). |
| The pointer too fast | The D-pad was a stick at full deflection: `gb_pad`'s DPAD_POINTER, with the Mouse speed and Mouse acceleration settings (also for the dock's mouse in `gb_hid`). |
| CD audio cracking while loading | The MCU keeps one file open, and each switch between the disk's and the CD's image costs a close, an open and a seek (the disk's, read-write, walks its FAT chain from the start: no fast seek). The audio goes first on the drive's channel; its frames are a ring of 16 (213 ms, `patch_scsidisk_ring`); `gb_maccd`'s cache is two 32 KB ways (the disk's, the CD's); files.json asks 15,000 KB/s. |

Checks added: `sim/pad` (the D-pad's speeds and acceleration), `sim/cdaudio`
(the ring through 150 ms stalls, a seek, a stop), `sim/machine` `GBMEM=1` /
`GBCD=1` (the machine with the board's memory controller, or with `gb_maccd`
and a model of the firmware's file commands).

The build: CPU +0.219 ns, 95 block RAM tiles of 135.
