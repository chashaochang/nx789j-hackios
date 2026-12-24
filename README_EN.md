# NX789J · RedMagic 10 Pro

[中文](README.md) · [Source inventory](SOURCES.json) · [Notices](NOTICE.md)

This local review candidate contains selected SM8750 drivers, user-space controls, camera interfaces, Iris video code, and host tests for iOS 26.6.2. Redistribution review is pending. No installation image is provided. Do not flash these sources. The historical mount path can format an existing volume or accept a volume larger than its partition.

Run `python3 -B scripts/check_host.py` with Python 3.11, Clang 17, ASan and UBSan on Linux. Set NX789J_RGB_REF_DIR for the optional local RGB comparison. For fan and replay tests, install GCC and both compilers' TSan runtimes, then run `python3 -B scripts/check_host.py --fan --v76 "$V76"` with a local [v76 tree](https://github.com/GIT-LINCC/nx789j-hakios-ios26/tree/2399474bf91ca7bde0b535b628e609440dfd3cf6). Host tests do not establish on-device compatibility.

The [experimental directory](experimental/README.md) contains a manual, offline 114 GiB storage simulation excluded from default builds. [NativeMetal.lock](NativeMetal.lock) pins the companion GPU repository. Firmware, private calibration data, vendor libraries, artwork, SDKs and complete image build inputs are excluded. Include provenance and test conditions with contributions. Keep device identifiers and private logs out of issue reports.

The 7ab8276 snapshot includes W21 power and W21b audio changes. The current replay covers 30 of 33 differing paths. Six power files already include their patch. Voice audio runs host groups 1, 2, 4 and 5 only. The external ath12k build and on-device wireless transfers are outside this test.

## Build selected user-space components on Linux

Use the UniXNU Linux toolchain under `/opt/unixnu-linux`, `/usr/bin/ld64.lld`, Python 3.11 and file. Set NX789J_SDK and NX789J_LDID to the absolute paths of your SDK directory and ldid executable. Run `python3 -B scripts/build_selected.py out/components` with a fresh output directory. This builds six groups and checks Mach-O signature commands and dependencies. The fan and RGB Control Center bundles require ControlCenterUIKit. To include the controller app and game utility, append `--assets "$ARTWORK"` with the eight RGBA PNGs listed in the [asset table](README.md). No installer or device connection is used.
