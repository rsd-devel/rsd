# クロスコンパイラ環境の設定
include $(dir $(lastword $(MAKEFILE_LIST)))../../Makefiles/Environment.inc.mk
include $(RSD_ROOT)/Processor/Src/Makefiles/GenerateConfig.inc.mk
include $(RSD_ROOT)/Processor/Src/Verification/TestCode/rsd-memory-map.mk

HOST_TYPE = $(shell uname)

# Platform: linux
ifneq (,$(findstring Linux,$(HOST_TYPE)))
RSD_GCC_NATIVE = $(RSD_GCC_PATH)
RSD_ROOT_NATIVE = $(RSD_ROOT)
endif

# Platform: cygwin
ifneq (,$(findstring CYGWIN,$(HOST_TYPE)))
RSD_GCC_NATIVE = $(shell cygpath -u "$$RSD_GCC_PATH")
RSD_ROOT_NATIVE = $(shell cygpath -u "$$RSD_ROOT")
endif

# Expand this only when a recipe uses a cross-tool. Reading an up-to-date build
# must not require the compiler or its environment variables.
RSD_CROSS_TOOL_PREFIX = $(call REQUIRE_ENV,RSD_GCC_PATH RSD_GCC_PREFIX)$(RSD_GCC_NATIVE)/$(RSD_GCC_PREFIX)

include $(RSD_ROOT_NATIVE)/Processor/Src/Makefiles/CoreSources.inc.mk

RSD_TEST_CODE_ROOT = $(RSD_ROOT_NATIVE)/Processor/Src/Verification/TestCode
RSD_TOOL_ROOT      = $(RSD_ROOT_NATIVE)/Processor/Tools
RSD_TEST_TOOL_ROOT = $(RSD_ROOT_NATIVE)/Processor/Tools/TestDriver
RSD_TEST_RUN_OUTPUTS := reg.out.hex serial.out.txt verilator.log vsim.log xsim.log


#
# コンパイラの設定
#
CC = $(RSD_CROSS_TOOL_PREFIX)gcc
AS = $(RSD_CROSS_TOOL_PREFIX)as
LD = $(RSD_CROSS_TOOL_PREFIX)gcc
OBJDUMP = $(RSD_CROSS_TOOL_PREFIX)objdump
OBJCOPY = $(RSD_CROSS_TOOL_PREFIX)objcopy
STRIP = $(RSD_CROSS_TOOL_PREFIX)strip


#
# コンパイルオプションとリンクオプション
#
RSD_TEST_BASE_ARCH = $(if $(filter 1,$(RSD_HAS_FP)),rv32imaf,rv32ima)
RSD_TEST_EXTENSIONS = $(if $(filter 1,$(RSD_HAS_ZBA)),_zba)$(if $(filter 1,$(RSD_HAS_ZICOND)),_zicond)

# Newer toolchains require explicit Zicsr/Zifencei for CSR and fence.i
# instructions, which were previously included in the base I extension.
ARCHFLAGS = \
	-march=$(RSD_TEST_BASE_ARCH)$(RSD_TEST_EXTENSIONS)_zicsr_zifencei \
	-mabi=ilp32

# Ubuntu's GCC packages have no rv32imaf/ilp32 multilib. Link against RV32IM
# libraries, which use the same soft-float ABI and require no C/D extensions.
LIBRARY_ARCHFLAGS = -march=rv32im -mabi=ilp32

CFLAGS = \
	-g \
	-O3 \
	-fno-stack-protector \
	-fno-zero-initialized-in-bss \
	-ffreestanding \
	-fno-builtin \
	-nostdlib \
	-nodefaultlibs \
	-nostartfiles \
	-mstrict-align \
	$(ARCHFLAGS) \
	--specs=picolibc.specs

LDFLAGS= \
	-L$(RSD_ROOT)/Processor/Src/Verification/TestCode \
	-static \
	-nostdlib \
	-nodefaultlibs \
	-nostartfiles \
	$(LIBRARY_ARCHFLAGS) \
	--specs=picolibc.specs

# -nostdlib/-nodefaultlibs disable automatic libc linkage. Leave LIBC empty
# because this configuration does not explicitly link libc with -lc either.
# picolibc.specs supplies the header and library search paths.
# The required GCC runtime libraries and picolibc's math library are linked below.
LIBC =

# Let GCC and picolibc.specs select the libraries for LIBRARY_ARCHFLAGS.
LIBGCC = -lgcc -lgcov -lm



# --------
# RSD 用スタートアップルーチンとリンカスクリプト
#
CRTOBJ = $(RSD_TEST_CODE_ROOT)/rsd-crt.o
CRTASM = $(RSD_TEST_CODE_ROOT)/rsd-crt.s
LDOBJ = $(RSD_TEST_CODE_ROOT)/rsd-loader.o
LDSRC = $(RSD_TEST_CODE_ROOT)/rsd-loader.c
LDSCRIPT = $(RSD_TEST_CODE_ROOT)/rsd-ld.script

# ROM の先頭 0x1000 までに結合するためのダミーの ROM
# 中身が 0 のバイナリを作成する
DUMMY_ROM = $(RSD_TEST_CODE_ROOT)/dummy_rom.bin

# スタートアップルーチンのコンパイル
$(CRTOBJ): $(CRTASM) $(RSD_MEMORY_MAP_OUTPUTS) $(DUMMY_ROM) $(RSD_TEST_CODE_ROOT)/Asm/rsd-asm-macros.h $(RSD_TEST_CODE_ROOT)/Makefile.inc $(RSD_ROOT)/Processor/Src/Makefiles/MicroArch.inc.mk
	$(CC) $(CFLAGS) -MMD -MP -x assembler-with-cpp -o $@ -c $<

$(LDOBJ): $(LDSRC) $(RSD_MEMORY_MAP_OUTPUTS) $(RSD_TEST_CODE_ROOT)/Makefile.inc $(RSD_ROOT)/Processor/Src/Makefiles/MicroArch.inc.mk
	$(CC) $(CFLAGS) -MMD -MP -o $@ -c $<


$(DUMMY_ROM): $(RSD_TEST_CODE_ROOT)/Makefile.inc $(RSD_MEMORY_MAP_OUTPUTS)
	head -c $(ROM_PADDING_SIZE) /dev/zero > $(DUMMY_ROM)

# --------
# テストコードのバイナリ設定

# 生成するバイナリのアドレス
# RAM は ローダでROMから必要なデータをコピーしたり初期化したりするので関係ない
ROM_PADDING_SIZE = $(RSD_ROM_PHYSICAL_BASE)
ROM_START_ADDR = $(RSD_ROM_BASE)
ROM_END_ADDR   = $(RSD_ROM_END)

# END is inclusive; image sizes and objcopy --pad-to use the following address.
ROM_SIZE   = $$(($(RSD_ROM_PHYSICAL_END) + 1))

# BIN_SIZE は ROM+CODE の合計サイズ
BIN_SIZE   = $(ROM_SIZE)

# .text* と .rodata* ，.bss，.dataなどを ROM として取り出すコマンド
# （.text* は，名前が .text から始まるセクションすべて）
# 詳細は ../../rsd-ld.script を参照
ROM_COPY = $(OBJCOPY) \
		-O binary --strip-all --strip-debug \
		--only-section .text* \
		--only-section .rodata* \
		--only-section .srodata* \
		--only-section .eh_frame* \
		--only-section .bss* \
		--only-section .data* \
		--only-section .sbss* \
		--only-section .sdata* \
		--set-start=$(ROM_START_ADDR) \
		--pad-to=$$(($(ROM_END_ADDR) + 1)) \


# --------
# テストコード生成ツール
#

# バイナリファイルを、RSDのシミュレーションで使える形式のhexに変換
BIN_TO_HEX = \
	python3 $(RSD_TEST_TOOL_ROOT)/BinaryToHex.py

HEX_TO_IHEX = \
	python3 $(RSD_TOOL_ROOT)/Hex2IHex/hex2ihex.py


# Track headers used by the shared startup objects.
-include $(CRTOBJ:.o=.d) $(LDOBJ:.o=.d)

# --------
# このファイルをインクルードする Makefile 内でデフォルトターゲットを
# 指定するためにデフォルトターゲットをリセット
.DEFAULT_GOAL =

