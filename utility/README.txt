g32x-dump 0.1 — Kuycon G32X flash backup for Apple Silicon Macs

This command-line tool checks ISP access, identifies the SPI NOR flash and backs up its entire main address space. The tested G32X returned JEDEC ID C2 20 15, identifying the Macronix MX25L family and a capacity of 2,097,152 bytes. The ID alone does not identify the chip revision.

The tool uses the private macOS IOAVService API. The binary targets macOS 13 and later on Apple Silicon. Hardware verification used an M3 Max running macOS 27.2.1. The 7-bit ISP address was 0x4A.

Using the release

Open Terminal in the extracted package directory.

  ./g32x-dump list
  ./g32x-dump probe --report probe.json
  ./g32x-dump id --report id.json
  ./g32x-dump dump --output G32X-backup.bin

list enumerates external IOAV displays and their EDIDs. probe reads register 6F three times to check that the answer is stable. It does not enter ISP. id and dump temporarily enter ISP. The picture or menus may disappear or stop updating until the controller restarts. On exit, the tool checks that the ISP bit cleared. If macOS recreates the connection during restart, the tool reopens it using the physical connection path and EDID.

The tool prevents automatic computer and display sleep during the session. Keep the display powered and connected until ISP exit finishes. If another monitor-control application interferes, close it before the next attempt.

By default the utility requires one display with a valid EDID, manufacturer KUY and a name containing G32X. When multiple G32X monitors are connected, use the current service_id from list. Reconnection or restart can change this identifier.

  ./g32x-dump dump --service 0x123456789 --output G32X-backup.bin

Backup verification

dump reads the JEDEC ID three times. Recognized families are Winbond EF40xx, Macronix C220xx and GigaDevice C840xx with density codes 0x13 through 0x18. The G32X requires at least 2 MiB. An unknown ID or capacity stops the backup. The supplied image size is never used to guess the chip capacity.

The tool compares byte and block reads of the first 256 bytes, reads the full capacity twice, compares the second pass byte by byte with the first, and calculates both SHA-256 digests. It also checks for the Kuycon G32X and RTD2738 strings to detect consistently incorrect reads. These markers do not authenticate the firmware.

  G32X-backup.bin       Verified main flash address space, including settings and calibration
  G32X-backup.bin.json  Chip ID, capacity, hashes, verification and ISP exit status

Output files use mode 0600. Existing files are never overwritten. Until verification succeeds, the backup uses the .partial suffix. On cancellation, failure or missing markers, the partial data remains available for inspection and the JSON report records the reason. The image excludes separate OTP areas and status registers.

Choose distinct names for the dump, partial file, report and trace. Publication requires an exclusive rename or a hard link on the destination volume. When neither operation is supported, the verified data stays in the .partial file and the tool exits with status 6.

Options

  --chunk 128          Block size in bytes, 1–256 (default 128)
  --delay-us 200       Delay before each I2C transaction, 0–100000 microseconds
  --trace trace.jsonl  Optional transaction log with the first 16 packet bytes
  --report file.json   Override the JSON report path

Two passes over 2 MiB take several minutes. A FIFO failure stops the read because the pointer may already have advanced. A new session can use a fresh filename, smaller blocks and a longer delay.

Cancellation and recovery

Ctrl+C, SIGTERM and SIGHUP stop an active read. If the session entered ISP, the tool attempts to leave it. A signal first received during cleanup is recorded as interrupted_during_cleanup and preserves the operation's result. An unconfirmed ISP exit takes precedence with status 7. SIGKILL, power loss and a process crash bypass that cleanup. For a monitor confirmed to be in ISP, run:

  ./g32x-dump recover

recover sends a reset only after checking register 6F. A normal id or dump session refuses to join an already active ISP session. If normal mode cannot be confirmed after reconnecting, the tool returns an error. The monitor can then be power-cycled.

The read protocol uses ISP/SPI control-register writes and controller reset. Flash erase, program, WREN, status-register write and unprotect operations are excluded. FIFO port 70 is read-only. src/rtk_read.c restricts controller writes and the CLI has no arbitrary-write command.

Building and testing

Install Xcode Command Line Tools, then run from the utility source directory:

  make
  ./build/g32x-dump --help
  make test

The binary runs without Python. The test suite uses Python 3 and a simulated monitor. It covers address boundaries, FIFO offsets, two full 2 MiB passes, file publication, locking, timeouts, cancellation and reset. The CLI tests exercise the same command entry point in a subprocess using the simulated inventory and transport.

Exit status

  0  Success
  2  Invalid arguments
  3  Display selection or passive access failed
  4  ISP entry or identification failed
  5  Read or verification failed
  6  File operation failed
  7  Return to normal mode was not confirmed
  130  Cancelled; ISP exit attempted

A verified backup can exist with exit status 7. The JSON report records backup verification and display recovery separately. After reset, last_transport_error may retain a NACK or a disconnected old channel. reset_confirmed=true means a subsequent read on the reidentified display confirmed normal mode.

Protocol and ABI references

The supplied G32X_20250818_0x4D6E.bin contains the flash identification driver at 860768B0, the FF60–FF7F map and reset through FFEE. The ISP entry and read packets were compared with Comm.dll and WinIspPlugIn.dll from the Realtek engine distributed by MSI.
https://download.msi.com/archive/frm_exe/monitor/FW-MAG-271QPX-QD-OLED-E2_MAG-321UP-QD-OLED_v1.0.6.zip

IOAVService ABI and EDID enumeration
https://github.com/waydabber/m1ddc
https://github.com/wine-mirror/wine/blob/master/dlls/winemac.drv/cocoa_display.m

SPI NOR identifiers and capacities
https://github.com/flashrom/flashrom/blob/main/include/flashchips.h
https://github.com/flashrom/flashrom/blob/main/flashchips/macronix.c
https://github.com/flashrom/flashrom/blob/main/flashchips/winbond.c
https://github.com/flashrom/flashrom/blob/main/flashchips/gigadevice.c

The utility is an independent implementation. The release package contains the utility and its sources, documentation and test records.
