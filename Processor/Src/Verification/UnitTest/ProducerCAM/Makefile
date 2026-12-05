include ../../../Makefiles/Environment.inc.mk

UNIT_NAME = ProducerCAM
TEST_BENCH_MODULE = Test$(UNIT_NAME)
SOURCE_ROOT = ../../../

include $(SOURCE_ROOT)Makefiles/CoreSources.inc.mk
MODULES = Scheduler/ProducerCAM.sv
TEST_MODULES = Verification/UnitTest/ProducerCAM/TestProducerCAM.sv
VLOG_OPTIONS = $(RSD_SRC_CFG) +incdir+$(SOURCE_ROOT) -suppress 2605
VSIM_OPTIONS = -suppress 2605 -suppress 8233

include ../../../Makefiles/UnitTest.inc.mk
