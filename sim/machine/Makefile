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

.PHONY: all
