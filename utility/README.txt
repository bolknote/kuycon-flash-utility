g32x-dump and g32x-flash — Kuycon G32X firmware tools for macOS

This command-line tool checks ISP access, identifies the SPI NOR flash and backs up its entire main address space. The tested G32X returned JEDEC ID C2 20 15, identifying the Macronix MX25 family and a capacity of 2,097,152 bytes. The ID alone does not identify the chip revision.

The tool uses the private macOS IOAVService API. The binary targets macOS 13 and later on Intel and Apple Silicon. Monitor access on Intel is untested. Hardware verification used an M3 Max running macOS 27.2.1. The 7-bit ISP address was 0x4A.

Using the release

Run the reader in the directory where you want to keep the backup.

  ./g32x-dump

It selects a single G32X and creates a new G32X-backup-*.bin file and a matching .bin.json report. To set the filename or run an individual diagnostic, use the existing subcommands.

  ./g32x-dump dump --output G32X-backup.bin
  ./g32x-dump list
  ./g32x-dump probe --report probe.json
  ./g32x-dump id --report id.json

list enumerates external IOAV displays and their EDIDs. probe reads register 6F three times to check that the answer is stable. It does not enter ISP. id and dump temporarily enter ISP. The picture or menus may disappear or stop updating until the controller restarts. On exit, the tool checks that the ISP bit cleared. If macOS recreates the connection during restart, the tool reopens it using the physical connection path and EDID.

The tool prevents automatic computer and display sleep during the session. Keep the display powered and connected until ISP exit finishes. If another monitor-control application interferes, close it before the next attempt.

Both tools require a valid EDID with manufacturer KUY, product ID 12838 and the exact name Kuycon G32X or G32X (case insensitive). When multiple G32X monitors are connected, use the current service_id from list. Specifying --service keeps the same model checks. Commands that can enter ISP or reset the controller also require the connector's IORegistry path for reconnection. Reconnection or restart can change the service_id.

  ./g32x-dump dump --service 0x123456789 --output G32X-backup.bin

Backup verification

dump reads the JEDEC ID three times. Recognized families are Winbond EF40xx, Macronix C220xx and GigaDevice C840xx with density codes 0x13 through 0x18. The G32X requires at least 2 MiB. An unknown ID or capacity stops the backup. The supplied image size is never used to guess the chip capacity.

Before reading the array, the tool checks the capacity from the JEDEC ID against the SFDP basic parameter table. An unreadable or damaged header, an unreadable basic table or a conflicting or invalid density stops the backup. A complete header of all 00 or all FF bytes allows a JEDEC-only backup for older chips. A failure reading a later vendor table is recorded separately and preserves the capacity check.

The reader checks the first 256 bytes with single-byte and block reads. By default it then reads the entire array once in blocks and once byte by byte. With --chunk 1 the bytewise pass comes first and the reference pass uses two-byte transfers. The reference pass restarts the FIFO at shifted addresses and compares every byte with the first pass saved on disk. Both hashes and the G32X and RTD2738 firmware markers are checked before publication.

For a faster diagnostic capture, use --fast. With the default chunk size the two full passes use 128-byte and 64-byte blocks. A FIFO fault affecting both block sizes can survive this comparison. A successful capture then records two_full_reads_identical=true, dump_verified=false and backup_verification_method=two_block_sizes. With chunk sizes 1 through 3, --fast still uses a full bytewise pass and the usual bytewise_and_block verification. backup_read_chunks records both transfer sizes.

  G32X-backup.bin       Verified main flash address space, including settings and calibration
  G32X-backup.bin.json  Chip ID, capacity, hashes, verification, SFDP tables when readable, and ISP exit status

Output files use mode 0600. Existing files are never overwritten. Until verification succeeds, the backup uses the .partial suffix. On cancellation, failure or missing markers, the tool keeps every byte it wrote and removes an empty .partial file. The JSON report records the reason when it can be written. The image excludes separate OTP areas and status registers.

Choose distinct names for the dump, report, their .partial files and the trace. Both tools reserve REPORT.partial at startup. At completion they sync recovery diagnostics there, then publish the final JSON from a separate synced file using an exclusive rename or hard link. If publication fails after the diagnostics were synced, stderr gives the path to REPORT.partial. Its operation_exit_code records the operation result before publication. Its exit_code matches the process exit status and success is false. A force-kill can leave an empty or incomplete .partial, or a temporary file in the report directory. Use the final report when present and a fresh report name on retry.

Options

  --chunk 128          Block size in bytes, 1–256 (default 128)
  --fast               Use two full block reads for a quicker diagnostic capture
  --delay-us 200       Delay before each I2C transaction, 0–100000 microseconds
  --trace trace.jsonl  Optional transaction log with the first 16 packet bytes
  --report file.json   Override the JSON report path

The default bytewise pass over 2 MiB uses 2,097,152 individual byte transfers. Wall-clock time depends on the transport and --delay-us. A FIFO failure stops the read because the pointer may already have advanced. A new session can use a fresh filename.

Both tools accept --trace for commands that communicate with the display. If the trace cannot be saved in full, the tool finishes ISP cleanup, records trace_error and returns 6 unless another error takes precedence.

Cancellation and recovery

Ctrl+C, SIGTERM and SIGHUP cancel a pending confirmation, an active read, list output or an offline plan. Cancellation returns exit status 130 and records the outcome in the requested JSON report. If the session entered ISP, the tool attempts to leave it. A signal received after dump publication or during cleanup is recorded as interrupted_during_cleanup and preserves the completed operation's result. An unconfirmed ISP exit takes precedence with status 7. SIGKILL, power loss and a process crash bypass that cleanup. For a monitor confirmed to be in ISP, run:

  ./g32x-dump recover

recover sends a reset only after checking register 6F. A normal id or dump session refuses to join an already active ISP session. If normal mode cannot be confirmed after reconnecting, the tool returns an error. The monitor can then be power-cycled.

The read protocol uses ISP/SPI control-register writes and controller reset. Flash erase, program, WREN, status-register write and unprotect operations are excluded. FIFO port 70 is read-only. src/rtk_read.c restricts controller writes and the CLI has no arbitrary-write command.

Building and testing

Install Xcode Command Line Tools, then run from the utility source directory:

  make
  ./build/g32x-dump --help
  make test

The tools report the version from utility/VERSION in --version, --help and the tool_version field of JSON reports. Builds from a Git checkout append the abbreviated commit ID after a plus sign.

The binaries run without Python. The test suite uses Python 3 and a simulated monitor. It covers address boundaries, FIFO offsets, two full 2 MiB passes, file publication, locking, timeouts, cancellation and reset. The CLI tests exercise the same command entry point in a subprocess using the simulated inventory and transport.

Exit status

  0  Success
  2  Invalid arguments
  3  Display selection or passive access failed
  4  ISP entry or identification failed
  5  Read or verification failed
  6  File operation or delivery of required command output failed
  7  Return to normal mode was not confirmed
  130  Cancelled; ISP exit attempted

A verified backup can exist with exit status 7. The JSON report records backup verification and display recovery separately. After reset, last_transport_error may retain a NACK or a disconnected old channel. reset_confirmed=true means a subsequent read on the reidentified display confirmed normal mode.

The tools finish ISP cleanup and publish the requested report before printing final diagnostics. A closed output pipe on list, probe, id, status or plan returns status 6. A completed backup, update or reset keeps its result if its final notice cannot be displayed.

Planning a firmware update

Choose a compatible G32X firmware image. Preview the changes or run the update.

  ./g32x-flash plan candidate.bin
  ./g32x-flash candidate.bin

The writer identifies the connected display and asks for confirmation in Terminal before entering ISP. For unattended use, supply --confirm-flash. The full verified backup and .bin.flash.json report get unique names in the current directory. The existing flash --image syntax, --backup, --report and --service are still available.

Both live commands read the chip's JEDEC ID and SFDP. On the captured G32X, JEDEC C2 20 15, REMS C2 14, RES 14 and both SFDP 1.0 tables match the supported Macronix write protocol. The uniform erase command 20h covers 4096 bytes. The Macronix table reports a 2.3–3.6 V range and no software reset. The command set agrees with the documented MX25V1606F write operations. The report identifies the protocol and its source. When a different chip gives ambiguous evidence, the tool can still back up and plan. An update that requires erasing flash then needs an independently identified part supported by --chip-model. Conflicting live data stops the update.

Both live commands compare a full block read with a full bytewise read before calculating changes. A mismatch stops the operation and identifies the first differing address. To avoid the time needed for these reads, plan from existing files without opening a display connection.

  ./g32x-flash plan candidate.bin --from-dump backup.bin

The planner checks both backup.bin.json and backup.bin.flash.json when present. Each must match the backup hash and capacity. The planner uses their SFDP data to calculate exact erase offsets. An optional --status-report supplies a cross-check. The planner compares each pair of reports for EDID, JEDEC ID, recorded connector paths when available, and overlapping SFDP bytes. A conflict stops the plan. Two monitors can share an EDID and JEDEC ID, and a different monitor can occupy the same connector. If the backup lacks its own geometry, the planner gives 4 KiB and 64 KiB estimates unless an independently known chip marking supplies the size.

A legacy backup report containing just the basic parameter table can establish the erase size for planning. Selecting a live SFDP-capable Macronix write profile requires the matching vendor table as well. Each supplied report is checked independently for contradictory SFDP data. status_metadata_consistent replaces status_identity_matched and records whether the available backup and status metadata agreed. An offline plan from a completed fast capture reports source_dump_verified=false and may inherit a block-read error from that capture.

The default plan preserves settings bank 1A. Use --overwrite-settings to include that bank in the update. Each --preserve-range offset:length must fit inside the candidate image and align to 4 KiB boundaries. Invalid ranges stop the command before display selection. sectors_changed counts differing logical 4 KiB sectors after preservation. When the physical geometry is known, erase_offsets lists byte offsets, erase_unit_bytes gives the size of each unit and erase_bytes_planned is the total for the forward write.

Both plan and flash include bank_comparison in their JSON reports. Each row in banks gives the zero-based bank index, length_bytes and three byte counts. raw_differing_bytes compares the current contents with the input file. preserved_differing_bytes counts differences covered by the settings or custom preserve ranges. effective_differing_bytes counts differences in the resulting target. The same fields at the top of bank_comparison give totals. Each bank spans 65,536 bytes, with a shorter final row for a partial bank. The erase totals account for the entire physical units that contain changes.

image_sum32 is the unsigned sum of every byte in the raw input file, modulo 2^32. rcdtool_big_bin_checksum formats it as two uppercase four-digit hex groups, high word first. This matches RCDTool's four-byte Big Bin CheckSum with trailing FF bytes included and reserved ranges counted (ucBigBinCheckSumByteCount=4, bFileLenIncludeFF=1, bCheckSumCareReserve=0). image_sum16 is the low word. Use image_sha256 to identify the complete candidate.

To cross-check a raw backup saved by Read Total and Save Total in RCDTool's Flash panel, use captures from the same physical monitor with the same stored settings. For the tested 2 MiB part, each file should contain 2,097,152 bytes. Compare the complete files, including bank 1A.

  wc -c mac-backup.bin windows-backup.bin
  shasum -a 256 mac-backup.bin windows-backup.bin
  cmp mac-backup.bin windows-backup.bin

cmp exits successfully when every byte and the lengths match. For a bank breakdown, run g32x-flash plan windows-backup.bin --from-dump mac-backup.bin and inspect the raw differences.

The writer checks G32X firmware markers and reads back the published backup before it can accept an unchanged image. When an update is needed it reconfirms the chip profile, checks ISP mode before and after each erase, updates whole changed erase units and restores the saved protection settings. Both a write and a rollback require a full block read and a full bytewise read to verify the resulting image before restart.

The supported Winbond and GigaDevice profiles use volatile status writes for the temporary unlock. Verification includes the lock and complement bits in the second status register. After an interruption, the writer waits for the flash to finish its current operation before restoring protection or checking chip identity for rollback. If protection cannot be verified, it keeps the controller in ISP.

On cancellation or a write/verification error, the writer restores potentially touched erase units from the backup. If readback disagrees for one unit, it records the failed unit, checks ISP mode, idle state and chip identity, restores any individual lock, and continues with the other touched units. A transport error, a timeout, a failed lock restoration or a changed identity stops further array operations. A controller restart requires a verified image and verified protection.

After an unverified rollback, keep the device powered and retain the backup and JSON report for service recovery. The report includes the count and first offset of local rollback mismatches and lists any retained recovery guards. Both utilities store their device locks and recovery guards in /private/tmp regardless of TMPDIR. Before allowing a reset, they check the guards for both the connector and the monitor's EDID.

The empty lock files are readable across login accounts so both utilities can take the same exclusive lock. A local user with access to the shared directory can deliberately hold a lock or create a guard that prevents a session from starting.

Chip geometry references

Macronix MX25V1606F and MX25V16066 command sets, page programming and status register layout
https://www.macronix.com/Lists/ApplicationNote/Attachments/2129/AN0834V2-The%20Comparison%20of%20Macronix%20MX25V16066_MX25L1606E_25V1635F%20and%20MX25V1606F.pdf
https://www.macronix.com/Lists/Datasheet/Attachments/9028/MX25V1606F%2C%202.5V%2C%2016Mb%2C%20v1.1.pdf
https://www.macronix.com/Lists/Datasheet/Attachments/9062/MX25V16066%2C%202.5V%2C%2016Mb%2C%20v1.5.pdf

Macronix comparison of MX25L1605 and MX25L1605D
https://www.macronix.com/Lists/TechDoc/Attachments/8881/PCN19_3V%201605D%20SPI.pdf

Winbond W25Q16DV, W25Q16JV and GigaDevice GD25Q16C data sheets
https://content.arduino.cc/assets/Winbond_w25q16dv.pdf
https://robu-prod-media.s3.ap-south-1.amazonaws.com/uploads/2025/02/Winbond-W25Q16JVSSIQ-datasheet.pdf
https://uploadcdn.oneyac.com/attachments/files/brand_pdf/gigadevice/DS-00086-GD25Q16C-Rev3.0.pdf

Protocol and ABI references

The supplied G32X_20250818_0x4D6E.bin contains the flash identification driver at 860768B0, the FF60–FF7F map and reset through FFEE. The ISP entry and read packets were compared with Comm.dll and WinIspPlugIn.dll from the Realtek engine distributed by MSI.
https://download.msi.com/archive/frm_exe/monitor/FW-MAG-271QPX-QD-OLED-E2_MAG-321UP-QD-OLED_v1.0.6.zip

The direct ISP path was also checked in RCDTool 1.5.0.0, PlugIn_ISP.dll 1.2.10.0 (SHA-256 fedbc34632785569c4b86f23bb874d7e6896ae47e3a2d248d8aa437db9ccb586). The following offsets are relative virtual addresses within that DLL.

- At 0x16910 the page loop stages aligned 256-byte pages and skips all-FF pages. The direct branch at 0x16B9A sets the address before the FIFO transfer, waits for FIFO ready and waits for program completion after launch. The short transfer at 0x16F51 encodes length minus one. The macOS writer also splits transfers at page boundaries when its transport chunk is smaller.
- At 0x166CA the direct sector erase selects opcode 20h and polls the controller's erase command until it completes. At 0x10E76 the status write checks the profile's register count, sends one status byte for the two matching Macronix profiles, then polls for controller completion at 0x1149D. Our writer also waits for the NOR status write to finish and restores the protection bits it originally read.
- At 0x35204 the Big Bin CheckSum routine sums the selected file bytes. The four-byte display at 0x35260 splits the result into high and low words.
- Both MX25L1606_E and MX25V1606F in FlashSet.dat have ID C2 20 15 and one status byte. The reported erase size and automatic write profile on our G32X come from its SFDP capture. The rcdtool model tests cover delayed and stalled completion, the address and length at FIFO load, and restoration of a partially protected initial state. Physical programming and rollback remain untested.

IOAVService ABI and EDID enumeration
https://github.com/waydabber/m1ddc
https://github.com/wine-mirror/wine/blob/master/dlls/winemac.drv/cocoa_display.m

SPI NOR identifiers and capacities
https://github.com/flashrom/flashrom/blob/main/include/flashchips.h
https://github.com/flashrom/flashrom/blob/main/flashchips/macronix.c
https://github.com/flashrom/flashrom/blob/main/flashchips/winbond.c
https://github.com/flashrom/flashrom/blob/main/flashchips/gigadevice.c

The utility is an independent implementation. The release package contains the utility and its sources, documentation and test records.
