# Contributing to AppLens

Please test on your own Mac and provide the hardware family, macOS version, clear reproduction steps, and sanitized measurements. Do not attach process lists or data you cannot share.

Build with `bash scripts/build.sh`. The script runs parser, aggregation, timing, and CSV checks. From a logged-in macOS desktop, run the built binary with `--ui-smoke-test` for the live window and interaction smoke test. `--diagnose` reports aggregate coverage without process names.

AppLens deliberately uses read-only resource monitoring. Contributors should preserve the no-network-request/no-admin design and never treat an unavailable counter as zero.
