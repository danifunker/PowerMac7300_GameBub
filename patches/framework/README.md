# Framework patches

These are the Minimig Game Bub port's framework patches
(`apolkosnik/Minimig_GameBub`, `patches/framework/` at `96a2d95`,
GPL-3.0-or-later), unchanged except for LF line endings. They were written
against framework v1.1.0-beta5 (`3845381`) and apply cleanly to v1.1.0
(`ea5a519`), which differs only in `mill` and `scripts/build_core.py`.

| Patch | What it adds |
|---|---|
| `0001-video-independent-scale` | Scaling each direction separately, fitting all lines to the screen height, a palette option |
| `0002-hdmi-720p` | 1280 x 720 HDMI |
| `0003-external-picture` | A picture of the core's own: the framework names each pixel, and the core answers with its colour 12 clocks later |
| `0004-video-fit-across` | HDMI pictures fitted across 1280 columns |
| `0005-own-frames` | The core keeps both frames itself. The framework builds no frame buffers and only times them |

The Pippin uses `0003` and `0005` for its 640 x 480 picture (`docs/PORT_PLAN.md`
section 4). The others come with the set because those two are written on top
of them.

`tools/patch_framework.sh` (from the same port) applies them to the framework
submodule before a build. It does nothing if they are already applied, and
stops if the framework has other changes.
