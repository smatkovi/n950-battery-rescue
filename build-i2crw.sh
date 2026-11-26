#!/bin/sh
# Build bin/i2crw: a static ARMv7 binary that runs in ubiboot's 2.6.32 kernel.
# Needs zig (any C cross compiler with a static libc works the same way).
set -e
cd "$(dirname "$0")"
mkdir -p bin
zig cc -target arm-linux-musleabi -mcpu=cortex_a8 -static -Os -s -o bin/i2crw device/i2crw.c
file bin/i2crw 2>/dev/null || true
