# Kuycon G32X

An Apple Silicon macOS command-line utility for identifying the monitor’s SPI flash and making a verified backup. It reads the full chip twice and compares both passes. The [utility guide](utility/README.txt) covers device selection, backup and recovery.

## Build and test

Install the Xcode Command Line Tools, then run:

```sh
make -C utility
make -C utility test
```

The test suite uses a simulated display, including for command-line subprocesses. The hardware verification report records the tested configuration and backup results. The DDC/CI observations cover brightness and input selection. [Hardware verification](docs/g32x-hardware-results.txt) · [DDC/CI observations](docs/ddc-ci.md)

The optional `local/` directory holds firmware images, raw measurements, vendor materials, release archives and exploratory work. Paths in the archived research are relative to that directory.
