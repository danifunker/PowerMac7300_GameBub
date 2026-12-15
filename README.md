# Power Macintosh 7300 for Game Bub

An FPGA core for the [Game Bub](https://gamebub.net/) that recreates the
**Apple Power Macintosh 7300**'s board with a **PowerPC 603 at 75 MHz**. It
runs Mac OS 7.6.1 to 9.1 and classic Mac games and software from disk images
on the Game Bub's microSD card.

It is a port of the [MiSTer Power Macintosh 7300 core](https://github.com/danifunker/MacPPC7300_MiSTer),
with the CPU of the [MiSTer Apple Pippin core](https://github.com/danifunker/ApplePippin_MiSTer).
A real 7300 had a 604e at 166-200 MHz, which this FPGA cannot run; the 603 at
75 MHz runs the same ROM and Mac OS.

## Features

- **The 7300's board**: Hammerhead memory, Bandit PCI, Grand Central I/O,
  Control video, Cuda, AWACS sound, MESH and 53C94 SCSI, SWIM3 floppy
- **PowerPC 603 at 75 MHz** with an FPU and 8 KB caches
- **8, 16, 24 or 32 MB** of memory
- **640×480** colour display, 4 MB of VRAM
- **Hard disks** up to 2 GB (see below), read and written on the card
- **Floppy disks**: 400K, 800K, 720K and 1.44 MB, raw or DiskCopy 4.2, read only
- **CD-ROM drive** with **CD audio**: `.cue`/`.bin`, `.iso` and `.toast` images
- **Sound**, including the startup chime and CD audio
- **PRAM saved** on the card (startup disk, sound and control panel settings)
- **Mouse** on the D-pad, with speed and acceleration settings; a USB keyboard
  and mouse on the dock with a firmware that sends them (see below)

## What you need

- A **Game Bub rev 4** with firmware **1.1.0 or later**
- A **microSD card** formatted FAT32
- A **Power Macintosh 7300 or 7600 ROM** file (4 MB, the same file MiSTer
  calls `boot0.rom`). The ROM is copyrighted by Apple and is not included.
  See [The ROM](#the-rom) to check that yours is the right one.
- A bootable **hard disk image** with Mac OS 7.6.1 to 9.1, or a bootable
  Mac OS CD image

### The ROM

This core was developed and tested with the Power Macintosh 7300 ROM below.
The 7600's ROM works on the MiSTer core this one comes from, but it hasn't
been tried on the Game Bub.

| | Power Macintosh 7300 (tested) | Power Macintosh 7600 |
|---|---|---|
| ROM version | `077D.34F2` | `077D.28F2` |
| Apple checksum (first 4 bytes) | `960E4BE9` | `9630C68B` |
| Size | 4,194,304 bytes (4 MB) | 4,194,304 bytes (4 MB) |
| CRC32 | `7910cdf9` | `fdad904d` |
| MD5 | `edcf3422d712f61f83c07efc2401cbb8` | `2623a0c438045ea04d2cc67310c97743` |
| SHA-1 | `135532da4beaf1f9cdae202ec146660d9bcb0eba` | `3a436af3f06680d270d1325ed7787a7bb91d978f` |
| SHA-256 | `6cedf1c52666f1f040ec7a78b68c3022d297d253fd488ca08b9688fd529c3aa0` | `098b588dbe12fdfa3d388636e431ccae69cd1c6e984801267b9b2602babbfd22` |

To check a ROM on Windows (PowerShell):

```powershell
Get-FileHash boot0.rom -Algorithm SHA1
```

On Linux: `sha1sum boot0.rom` or `md5sum boot0.rom`. On macOS:
`shasum boot0.rom` or `md5 boot0.rom`.

## Installation

1. Download the latest zip from the
   [Releases](https://github.com/danifunker/PowerMac7300_GameBub/releases) page.
2. Unzip it at the root of the SD card. This creates
   `cores/danifunker.PowerMac7300/`.
3. Copy your ROM into that folder and name it `boot0.rom`.
4. Copy your disk images anywhere on the card, for example a `mac/` folder.
5. On the Game Bub, start **Power Macintosh 7300**.

When the core starts it asks for a hard disk, then a floppy, then a CD. Pick
the ones you want. The disks can't be changed while the Mac is running: leave
the core and start it again to pick others.

## Disk images

| Drive | File types | Notes |
|---|---|---|
| Hard disk | `.hda`, `.img`, `.vhd` | SCSI ID 0. Read and write. |
| Floppy | `.dsk`, `.image`, `.img`, `.dc42` | Read only. |
| CD-ROM | `.cue`, `.bin`, `.iso`, `.toast` | SCSI ID 3. Read only. |

**Hard disks**
- Keep images at **2 GB or smaller**. 1 GB images are known to work; a 4 GB
  image isn't found by the firmware.
- Smaller images load faster: the firmware seeks through the card's file
  table from the start of the image, so a 1 GB image is quicker than a 2 GB one.
- For the best speed, copy images onto a freshly formatted card (FAT32, 64 KB
  clusters), so each image is stored in one piece.

**CD-ROMs**
- Keep the `.cue` and `.bin` together in one folder with the same name
  (`Game.cue` and `Game.bin`), and pick the `.cue`.
- A CHD image can be turned into a `.cue`/`.bin` pair with
  `scripts/chd2cue.sh` from this repository.
- A `.bin` on its own works as a data disc, without CD audio.

## Settings

| Setting | |
|---|---|
| Memory (on restart) | 8, 16, 24 or 32 MB. Takes effect at the next Restart Mac. |
| Mouse speed | 1/4x to 2x, for the D-pad and a dock mouse. Applies at once. |
| Mouse acceleration | On: the D-pad pointer starts slow and speeds up while held. |
| Restart Mac | Restarts the Mac (and looks at the disk images again). |

## Controls

| Button | |
|---|---|
| D-pad | Move the pointer |
| A | Mouse button |

A USB keyboard and mouse on the dock work with the dock firmware forks
`apolkosnik/gamebub` and `apolkosnik/dock-firmware`, once they know this
core's ID (`danifunker.PowerMac7300`).

## Tips

- In the **Monitors** control panel, keep 640×480. Larger sizes don't fit
  the Game Bub's picture.
- The core shows a VGA monitor to the Mac, at 60 Hz.
- To start over with fresh PRAM, delete `MacPPC7300.nvr` from the core's
  folder.

## Building

See [docs/PORT_PLAN.md](docs/PORT_PLAN.md). In short: the Game Bub framework
(v1.1.0) is a submodule, patched by `tools/patch_framework.sh`;
`scripts/import_ppc7300.py` imports the machine and the CPU from the MiSTer
cores into `rtl/ppc7300/`; `scripts/wsl/build.sh` builds the bitstream with
Vivado.

## Licence

GPL-3.0-or-later. The machine and the CPU come from the MiSTer cores
(GPL-2.0-or-later); the Game Bub layer and the framework patches are
GPL-3.0-or-later.
