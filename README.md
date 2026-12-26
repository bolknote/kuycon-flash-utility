# Kuycon G32X firmware tools

Two independent command-line tools for macOS. `g32x-dump` backs up the monitor’s main flash. `g32x-flash` can preview a firmware update or write it to a connected G32X.

## What has been tested

Hardware tests used one Kuycon G32X with a Realtek RTD2738 controller, connected over USB-C to an M3 Max Mac running macOS 27.2.1.

| Operation | Physical G32X | Software model |
| --- | --- | --- |
| Identify the flash | Read JEDEC ID `C2 20 15`. The chip’s SFDP table reported 2 MiB of storage and a 4 KiB erase unit. | Checked profile selection and rejection of conflicting chip data. |
| Back up the main flash | An earlier build read all 2 MiB twice with the same block size. The reads matched byte for byte and by SHA-256. The monitor returned to normal mode. | The default backup caught repeatable block-read errors past the initial sample and at the last byte. Tests also cover fast diagnostic captures. |
| Write a firmware update | **Untested** | Preserved the settings bank, detected swapped bytes that passed block verification, stopped on loss of ISP mode and checked that write protection was restored. |
| Roll back a failed write | **Untested** | Restored the remaining sectors after a local defect, stopped further writes on a disconnect or chip change, and withheld restart when either full read failed verification. |

Recovery after a power cut, other G32X hardware revisions and other macOS versions remain unverified. The hardware record includes the backup hash and the flash parameters reported by the tested unit. [Hardware test record](docs/g32x-hardware-results.txt)

Separate DDC/CI tests changed brightness and read the current USB-C input. Switching between two live sources remains untested. [DDC/CI observations](docs/ddc-ci.md)

## Build and test

Download the universal Intel and Apple Silicon binaries from the artifacts of a successful [GitHub Actions build](https://github.com/bolknote/kuycon-flash-utility/actions/workflows/macos.yml). Extract the ZIP, then unpack the enclosed tar.gz. Monitor access on Intel Macs is untested.

The tools target macOS 13 or later and use Apple’s private `IOAVService` interface. Install the Xcode Command Line Tools, then build from the repository root.

```sh
make -C utility
```

The test suite uses Python 3 and a simulated monitor. It runs without a connected display.

```sh
make -C utility test
```

## Back up a monitor

Connect one G32X and choose a new output filename. The tools recognize the tested EDID product ID `12838` from manufacturer `KUY` with the name `Kuycon G32X` or `G32X`. The screen may go blank when the controller enters in-system programming (ISP) mode. Keep the monitor powered and connected until the command finishes.

```sh
./utility/build/g32x-dump dump --output backup.bin
```

Keep `backup.bin.json` alongside `backup.bin`. The report records the backup hash, verification result and whether the monitor returned to normal mode. Running `g32x-dump` without arguments picks a unique filename automatically.

By default, the reader compares a full block read with a full byte-at-a-time read. On a 2 MiB chip the bytewise pass alone takes 2,097,152 transfers. For a quicker diagnostic capture, run `g32x-dump --fast --output capture.bin`. With default settings it reads in 128-byte and 64-byte blocks. A persistent block-read error can affect both passes, so the report records `dump_verified: false` even when their hashes agree.

## Preview an update offline

Obtain a firmware image for your exact G32X hardware revision from your supplier. Replace `candidate.bin` with its path. This command compares the image with the saved backup without connecting to the monitor.

```sh
./utility/build/g32x-flash plan candidate.bin --from-dump backup.bin --report plan.json
```

When the backup’s own report establishes the erase size, `plan.json` lists the offsets and total bytes that the update would erase. For older backups with unknown geometry, the planner gives estimates for 4 KiB and 64 KiB erase units. The plan preserves settings bank `0x1A` by default.

The plan also compares the raw files in 64 KiB banks. On the tested G32X, the supplier image and the backup matched in 31 of 32 banks. All 5,378 differing bytes were in bank `0x1A`. Keeping those settings reduced the planned erase to zero bytes. The image’s RCDTool `Big Bin CheckSum` was `16DB 4D6E`. Use this value to compare the candidate with a Windows report and SHA-256 to identify the complete file.

An offline plan can use a completed fast capture. Its report records `source_dump_verified: false`. If both `backup.bin.json` and `backup.bin.flash.json` exist, the planner checks both and stops if they disagree about the device or flash geometry.

## Write an update (experimental)

A wrong image or an interrupted write can leave the monitor unusable. The following command asks for confirmation in Terminal and saves a fresh, verified backup before erasing flash. Allow time for full block and bytewise reads before the update and again after writing or rolling back. A live preview without `--from-dump` also performs both reads.

```sh
./utility/build/g32x-flash candidate.bin
```

If the writer reports that it cannot verify the image or restore protection, keep the monitor powered and retain the backup and JSON report. [Command and recovery guide](utility/README.txt)

## License and liability

Copyright (c) 2026 Evgeny Stepanischev. The project is distributed under the [MIT License](LICENSE).

Use these tools at your own risk. The software is provided as is, without warranty. To the extent permitted by law, the authors and copyright holders accept no liability for hardware damage, loss of data or other losses arising from its use.
