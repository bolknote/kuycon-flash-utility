# Kuycon G32X

Back up a connected Kuycon G32X or update it with a compatible image from an Apple Silicon Mac.

```sh
./utility/build/g32x-dump
./utility/build/g32x-flash plan candidate.bin
./utility/build/g32x-flash candidate.bin
```

The reader saves a verified backup and its JSON report in the current directory. The writer asks once before entering ISP, identifies the write protocol from the connected chip, makes its own verified backup and preserves settings. Hardware testing covers flash reads and SFDP identification. Erase, programming and rollback have been exercised on simulated devices. [Utility guide](utility/README.txt)

## Build and test

Install the Xcode Command Line Tools, then run:

```sh
make -C utility
make -C utility test
```

The test suite uses a simulated display, including for command-line subprocesses. The hardware verification report records the tested configuration and backup results. The DDC/CI observations cover brightness and input selection. [Hardware verification](docs/g32x-hardware-results.txt) · [DDC/CI observations](docs/ddc-ci.md)

The optional `local/` directory holds firmware images, raw measurements, vendor materials, release archives and exploratory work. Paths in the archived research are relative to that directory.
