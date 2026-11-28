CC = xcrun clang
CFLAGS = -O2 -g -std=c11 -Wall -Wextra -Werror -Wconversion -Wno-sign-conversion -mmacosx-version-min=13.0
BUILD = build

.PHONY: all test clean
all: $(BUILD)/g32x-dump

$(BUILD):
	mkdir -p $(BUILD)

$(BUILD)/rtk_read.o: src/rtk_read.c src/rtk_read.h | $(BUILD)
	$(CC) $(CFLAGS) -c src/rtk_read.c -o $@

$(BUILD)/g32x-dump: src/main.m src/rtk_read.h $(BUILD)/rtk_read.o
	$(CC) $(CFLAGS) -fobjc-arc -framework Foundation -framework IOKit src/main.m $(BUILD)/rtk_read.o -o $@

$(BUILD)/test_core: tests/test_core.c src/rtk_read.c src/rtk_read.h | $(BUILD)
	$(CC) $(CFLAGS) -O1 -fsanitize=address,undefined -fno-omit-frame-pointer -Isrc tests/test_core.c src/rtk_read.c -o $@

test: $(BUILD)/test_core
	$(BUILD)/test_core

clean:
	rm -rf $(BUILD)
