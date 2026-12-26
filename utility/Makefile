CC = xcrun clang
CFLAGS = -O2 -g -std=c11 -Wall -Wextra -Werror -Wconversion -Wno-sign-conversion -mmacosx-version-min=13.0
SANFLAGS = -O1 -fsanitize=address,undefined -fno-omit-frame-pointer
COVFLAGS = -O0 -fprofile-instr-generate -fcoverage-mapping
FRAMEWORKS = -fobjc-arc -framework Foundation -framework IOKit
BUILD = build
VERSION := $(shell cat VERSION)
ifneq ($(wildcard ../.git),)
REVISION := $(shell git rev-parse --short=12 HEAD 2>/dev/null)
endif
CFLAGS += -I$(BUILD)

.PHONY: all test coverage clean FORCE
all: $(BUILD)/g32x-dump $(BUILD)/g32x-flash

$(BUILD):
	mkdir -p $(BUILD)

# Refresh the build ID after a checkout or commit, including incremental builds.
$(BUILD)/g32x_version.h: VERSION FORCE | $(BUILD)
	@printf '%s\n' '#define G32X_VERSION "$(VERSION)$(if $(REVISION),+$(REVISION))"' > $@.tmp
	@if cmp -s $@.tmp $@; then rm -f $@.tmp; else mv $@.tmp $@; fi

$(BUILD)/rtk_sfdp.o: src/rtk_sfdp.c src/rtk_sfdp.h | $(BUILD)
	$(CC) $(CFLAGS) -c src/rtk_sfdp.c -o $@

$(BUILD)/rtk_read.o: src/rtk_read.c src/rtk_read.h src/rtk_sfdp.h | $(BUILD)
	$(CC) $(CFLAGS) -c src/rtk_read.c -o $@

$(BUILD)/rtk_flash.o: src/rtk_flash.c src/rtk_flash.h src/rtk_sfdp.h | $(BUILD)
	$(CC) $(CFLAGS) -c src/rtk_flash.c -o $@

$(BUILD)/g32x-dump: src/main.m src/ioav_host.h src/host_safety.h src/sfdp_report.h src/rtk_read.h $(BUILD)/rtk_read.o $(BUILD)/rtk_sfdp.o
	$(CC) $(CFLAGS) $(FRAMEWORKS) src/main.m $(BUILD)/rtk_read.o $(BUILD)/rtk_sfdp.o -o $@

$(BUILD)/g32x-flash: src/flash_main.m src/ioav_host.h src/host_safety.h src/sfdp_report.h src/rtk_flash.h $(BUILD)/rtk_flash.o $(BUILD)/rtk_sfdp.o
	$(CC) $(CFLAGS) $(FRAMEWORKS) src/flash_main.m $(BUILD)/rtk_flash.o $(BUILD)/rtk_sfdp.o -o $@

$(BUILD)/test_core: tests/test_core.c tests/utest.h src/rtk_read.c src/rtk_read.h src/rtk_sfdp.h src/rtk_sfdp.c | $(BUILD)
	$(CC) $(CFLAGS) $(SANFLAGS) -Isrc -Itests tests/test_core.c src/rtk_sfdp.c -o $@

$(BUILD)/test_main: tests/test_main.m tests/g32x_sfdp_fixture.h src/ioav_host.h src/host_safety.h src/sfdp_report.h tests/utest.h src/main.m src/rtk_read.c src/rtk_read.h src/rtk_sfdp.h src/rtk_sfdp.c | $(BUILD)
	$(CC) $(CFLAGS) $(SANFLAGS) $(FRAMEWORKS) -DG32X_TESTING -Isrc -Itests tests/test_main.m src/rtk_read.c src/rtk_sfdp.c -o $@

$(BUILD)/test_flash: tests/test_flash.c tests/utest.h tests/g32x_sfdp_fixture.h src/rtk_flash.c src/rtk_flash.h src/rtk_sfdp.h src/rtk_sfdp.c | $(BUILD)
	$(CC) $(CFLAGS) $(SANFLAGS) -Isrc -Itests tests/test_flash.c src/rtk_sfdp.c -o $@

$(BUILD)/test_flash_main: tests/test_flash_main.m tests/g32x_sfdp_fixture.h src/ioav_host.h src/host_safety.h src/sfdp_report.h tests/utest.h src/flash_main.m src/rtk_flash.c src/rtk_flash.h src/rtk_sfdp.h src/rtk_sfdp.c | $(BUILD)
	$(CC) $(CFLAGS) $(SANFLAGS) $(FRAMEWORKS) -DG32X_TESTING -Isrc -Itests tests/test_flash_main.m src/rtk_flash.c src/rtk_sfdp.c -o $@

$(BUILD)/test_main $(BUILD)/test_flash_main: tests/cli_host_faults.h
$(BUILD)/g32x-dump $(BUILD)/g32x-flash $(BUILD)/test_main $(BUILD)/test_flash_main: src/cli_stdio.h $(BUILD)/g32x_version.h
$(BUILD)/rtk_read.o $(BUILD)/rtk_flash.o $(BUILD)/test_core $(BUILD)/test_flash $(BUILD)/test_main $(BUILD)/test_flash_main: src/rtk_fifo.h

test: $(BUILD)/g32x-dump $(BUILD)/g32x-flash $(BUILD)/test_core $(BUILD)/test_main $(BUILD)/test_flash $(BUILD)/test_flash_main
	$(BUILD)/test_core
	$(BUILD)/test_main
	$(BUILD)/test_flash
	$(BUILD)/test_flash_main
	python3 -m unittest discover -s tests -p 'test_*.py' -v

coverage: $(BUILD)/g32x-dump $(BUILD)/g32x-flash
	rm -rf $(BUILD)/cov && mkdir -p $(BUILD)/cov
	$(CC) $(CFLAGS) $(COVFLAGS) -Isrc -Itests tests/test_core.c src/rtk_sfdp.c -o $(BUILD)/cov/test_core
	$(CC) $(CFLAGS) $(COVFLAGS) $(FRAMEWORKS) -DG32X_TESTING -Isrc -Itests tests/test_main.m src/rtk_read.c src/rtk_sfdp.c -o $(BUILD)/cov/test_main
	$(CC) $(CFLAGS) $(COVFLAGS) -Isrc -Itests tests/test_flash.c src/rtk_sfdp.c -o $(BUILD)/cov/test_flash
	$(CC) $(CFLAGS) $(COVFLAGS) $(FRAMEWORKS) -DG32X_TESTING -Isrc -Itests tests/test_flash_main.m src/rtk_flash.c src/rtk_sfdp.c -o $(BUILD)/cov/test_flash_main
	LLVM_PROFILE_FILE=$(BUILD)/cov/core.profraw $(BUILD)/cov/test_core
	LLVM_PROFILE_FILE=$(BUILD)/cov/main.profraw $(BUILD)/cov/test_main
	LLVM_PROFILE_FILE=$(BUILD)/cov/flash.profraw $(BUILD)/cov/test_flash
	LLVM_PROFILE_FILE=$(BUILD)/cov/flash_main.profraw $(BUILD)/cov/test_flash_main
	LLVM_PROFILE_FILE=$(BUILD)/cov/cli-%p.profraw G32X_TEST_FLASH_MAIN=$(BUILD)/cov/test_flash_main G32X_TEST_MAIN=$(BUILD)/cov/test_main python3 -m unittest discover -s tests -p 'test_*.py' -v
	xcrun llvm-profdata merge -sparse $(BUILD)/cov/*.profraw -o $(BUILD)/cov/merged.profdata
	xcrun llvm-cov report $(BUILD)/cov/test_core -object $(BUILD)/cov/test_main \
		-object $(BUILD)/cov/test_flash -object $(BUILD)/cov/test_flash_main \
		-instr-profile=$(BUILD)/cov/merged.profdata \
		src/rtk_read.c src/rtk_sfdp.c src/main.m src/rtk_flash.c src/flash_main.m \
		src/host_safety.h src/sfdp_report.h src/ioav_host.h src/cli_stdio.h src/rtk_fifo.h

clean:
	rm -rf $(BUILD)
