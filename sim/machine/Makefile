# The lockstep machine bench: the whole 7300 (MacPPC7300_system, the 603 in it)
# under Verilator, running a ROM, compared after every instruction with
# dingusppc's CPU (ref/). From the Bandai Pippin core's verilator/Makefile.
# Run under WSL/Linux through run.sh.
#
#   make BUILD=<dir> REF_LIB=<libdingusref.a> MAINCD_LIB=<libmaincd.a> MAIN_MISTER=<checkout>
#
# The RTL is the imported rtl/ppc7300/, in the import's order
# (scripts/import_ppc7300.txt).

VERILATOR ?= verilator
BUILD     ?= build
REF_LIB   ?=
MAIN_MISTER ?=
MAINCD_LIB  ?=
MACH_GFLAGS ?= -GTRACE=0 -GSOUND_IN_DMA=0 -GBTB_BITS=9 -GITT_BITS=9

HERE  := $(dir $(abspath $(lastword $(MAKEFILE_LIST))))
ROOT  := $(HERE)../../
ORDER := $(shell sed -n '/^order:/,$$p' $(ROOT)scripts/import_ppc7300.txt | tail -n +2 | tr -d ' \r')
SRCS  := $(addprefix $(ROOT)rtl/ppc7300/,$(ORDER))

WARN := -Wno-fatal -Wno-WIDTH -Wno-UNUSED -Wno-DECLFILENAME -Wno-PINCONNECTEMPTY -Wno-CASEINCOMPLETE \
        -Wno-UNOPTFLAT -Wno-MULTIDRIVEN -Wno-SYMRSVDWORD
VJOBS  ?= 4
VFLAGS := --cc --exe --build -j $(VJOBS) $(WARN)

ifneq ($(REF_LIB),)
REF_CFLAGS  := -DWITH_REF -I$(HERE)ref
REF_LDFLAGS := -LDFLAGS "$(REF_LIB)"
MACH_DIR    := $(BUILD)/machine_ref
else
MACH_DIR    := $(BUILD)/machine
endif

all: $(MACH_DIR)/machine_tb

$(MACH_DIR)/machine_tb: $(SRCS) $(HERE)core_main.cpp $(HERE)cdhost.h $(HERE)Makefile $(REF_LIB) $(MAINCD_LIB)
	@mkdir -p $(MACH_DIR)
	@$(VERILATOR) $(VFLAGS) --top-module MacPPC7300_system -GCUDA_FAST_BOOT=1 -GL2_KB=0 $(MACH_GFLAGS) -Mdir $(MACH_DIR) -o machine_tb \
		-CFLAGS "-O2 -std=c++17 -DPPC7300_MACHINE -I$(HERE) -I$(MAIN_MISTER)/support/mac $(REF_CFLAGS)" $(REF_LDFLAGS) \
		-LDFLAGS "$(MAINCD_LIB)" $(SRCS) $(HERE)core_main.cpp \
		> $(MACH_DIR)/build.log 2>&1 || (grep -E -A3 "error|Error" $(MACH_DIR)/build.log | head -60; false)

# gbvid: the same bench with the Game Bub's VRAM path (gb_vram_port, gb_sdram, the SDRAM
# chip model) in place of its DDR3 model, top gbvid_top (gen_gbvid.py): the board's picture path
GB_DIR := $(BUILD)/gbvid
gbvid: $(GB_DIR)/machine_tb

$(GB_DIR)/machine_tb: $(SRCS) $(HERE)core_main.cpp $(HERE)cdhost.h $(HERE)gen_gbvid.py $(HERE)Makefile $(REF_LIB) $(MAINCD_LIB) \
		$(ROOT)rtl/gamebub/gb_vram_port.sv $(ROOT)rtl/gamebub/gb_sdram.sv $(HERE)../vram/sdram_chip.h
	@mkdir -p $(GB_DIR)
	@python3 $(HERE)gen_gbvid.py $(GB_DIR)/gbvid_top.sv >/dev/null
	@sed 's/VMacPPC7300_system/Vgbvid_top/g; s/MacPPC7300_system__DOT__/gbvid_top__DOT__system__DOT__/g' $(HERE)core_main.cpp > $(GB_DIR)/core_main_gb.cpp
	@$(VERILATOR) $(VFLAGS) --top-module gbvid_top -GCUDA_FAST_BOOT=1 -GTRACE=0 -GSOUND_IN_DMA=0 -GBTB_BITS=9 -GITT_BITS=9 -Mdir $(GB_DIR) -o machine_tb \
		-CFLAGS "-O2 -std=c++17 -DPPC7300_MACHINE -DGBVID -I$(HERE) -I$(MAIN_MISTER)/support/mac $(REF_CFLAGS)" $(REF_LDFLAGS) \
		-LDFLAGS "$(MAINCD_LIB)" $(SRCS) $(ROOT)rtl/gamebub/gb_vram_port.sv $(ROOT)rtl/gamebub/gb_sdram.sv $(GB_DIR)/gbvid_top.sv $(GB_DIR)/core_main_gb.cpp \
		> $(GB_DIR)/build.log 2>&1 || (grep -E -A3 "error|Error" $(GB_DIR)/build.log | head -60; false)

# gbmem: gbvid with the CPU's memory port on the board's controller too (gen_gbvid.py --mem)
GM_DIR := $(BUILD)/gbmem
gbmem: $(GM_DIR)/machine_tb

$(GM_DIR)/machine_tb: $(SRCS) $(HERE)core_main.cpp $(HERE)cdhost.h $(HERE)gen_gbvid.py $(HERE)Makefile $(REF_LIB) $(MAINCD_LIB) \
		$(ROOT)rtl/gamebub/gb_vram_port.sv $(ROOT)rtl/gamebub/gb_sdram.sv $(ROOT)rtl/gamebub/gb_nvram.sv $(HERE)../vram/sdram_chip.h
	@mkdir -p $(GM_DIR)
	@python3 $(HERE)gen_gbvid.py $(GM_DIR)/gbvid_top.sv --mem >/dev/null
	@sed 's/VMacPPC7300_system/Vgbvid_top/g; s/MacPPC7300_system__DOT__/gbvid_top__DOT__system__DOT__/g' $(HERE)core_main.cpp > $(GM_DIR)/core_main_gb.cpp
	@$(VERILATOR) $(VFLAGS) --top-module gbvid_top -GCUDA_FAST_BOOT=1 -GTRACE=0 -GSOUND_IN_DMA=0 -GBTB_BITS=9 -GITT_BITS=9 -Mdir $(GM_DIR) -o machine_tb \
		-CFLAGS "-O2 -std=c++17 -DPPC7300_MACHINE -DGBVID -DGBMEM -I$(HERE) -I$(MAIN_MISTER)/support/mac $(REF_CFLAGS)" $(REF_LDFLAGS) \
		-LDFLAGS "$(MAINCD_LIB)" $(SRCS) $(ROOT)rtl/gamebub/gb_vram_port.sv $(ROOT)rtl/gamebub/gb_sdram.sv $(ROOT)rtl/gamebub/gb_nvram.sv $(GM_DIR)/gbvid_top.sv $(GM_DIR)/core_main_gb.cpp \
		> $(GM_DIR)/build.log 2>&1 || (grep -E -A3 "error|Error" $(GM_DIR)/build.log | head -60; false)

# gbcd: the machine with the Game Bub's disk host (gb_maccd) and a model of the firmware
GC_DIR := $(BUILD)/gbcd
gbcd: $(GC_DIR)/machine_tb

$(GC_DIR)/machine_tb: $(SRCS) $(HERE)core_main.cpp $(HERE)cdhost.h $(HERE)gen_gbcd.py $(HERE)Makefile $(REF_LIB) $(MAINCD_LIB) \
		$(ROOT)rtl/gamebub/gb_maccd.sv $(ROOT)rtl/gamebub/gb_cue.sv $(ROOT)rtl/gamebub/gb_msf.sv
	@mkdir -p $(GC_DIR)
	@python3 $(HERE)gen_gbcd.py $(GC_DIR)/gbcd_top.sv >/dev/null
	@sed 's/VMacPPC7300_system/Vgbcd_top/g; s/MacPPC7300_system__DOT__/gbcd_top__DOT__system__DOT__/g' $(HERE)core_main.cpp > $(GC_DIR)/core_main_gb.cpp
	@$(VERILATOR) $(VFLAGS) --top-module gbcd_top -GCUDA_FAST_BOOT=1 -GTRACE=0 -GSOUND_IN_DMA=0 -GBTB_BITS=9 -GITT_BITS=9 -Mdir $(GC_DIR) -o machine_tb \
		-CFLAGS "-O2 -std=c++17 -DPPC7300_MACHINE -DGBCD -I$(HERE) -I$(MAIN_MISTER)/support/mac $(REF_CFLAGS)" $(REF_LDFLAGS) \
		-LDFLAGS "$(MAINCD_LIB)" $(SRCS) $(ROOT)rtl/gamebub/gb_maccd.sv $(ROOT)rtl/gamebub/gb_cue.sv $(ROOT)rtl/gamebub/gb_msf.sv $(GC_DIR)/gbcd_top.sv $(GC_DIR)/core_main_gb.cpp \
		> $(GC_DIR)/build.log 2>&1 || (grep -E -A3 "error|Error" $(GC_DIR)/build.log | head -60; false)

.PHONY: all gbvid gbmem gbcd
