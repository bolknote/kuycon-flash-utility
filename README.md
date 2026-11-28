# Kuycon G32X

An Apple Silicon macOS command-line utility for identifying the monitor’s SPI flash and making a verified backup. It reads the full chip twice and compares both passes. The [utility guide](utility/README.txt) covers device selection, backup and recovery.

## Build and test

Install the Xcode Command Line Tools, then run:

```sh
make -C utility
make -C utility test
python3 utility/tests/test_cli.py
```

The protocol and command-line tests run offline. See the [hardware verification report](docs/g32x-hardware-results.txt) for the tested configuration and backup results, and the [DDC/CI observations](docs/ddc-ci.md) for brightness and input selection.
