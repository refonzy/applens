# AppLens

<p><img src="assets/logo.svg" width="96" alt="AppLens icon"></p>

A lightweight native macOS resource monitor for applications and processes. AppLens uses SwiftUI, AppKit, the macOS process accounting interfaces, and short local nettop samples. No dependencies, administrator service, or network requests are required.

## Features

- Measured CPU utilisation, physical memory footprint, disk read/write rates, sampled received/sent network rates.
- Apps and services grouped by outer application bundle, or a detailed process view; search app names, processes, and PIDs.
- Sort each column, pause/resume, choose a refresh interval, include system processes, disable network sampling, and copy a report as CSV.
- Optional compact rows and PID display. Settings are saved locally.

### How to run

[Download the Apple Silicon DMG or ZIP](https://github.com/refonzy/applens/releases/latest). Drag AppLens.app into Applications or extract the ZIP and open it. The app is ad-hoc signed, not notarized. If macOS blocks a downloaded copy, build locally from the source without disabling security protections.

```bash
# Apple Command Line Tools required
bash scripts/build.sh
open build/v0.1.0/AppLens.app
```

The build runs 14 parser, rate, grouping, CSV, PID-reuse and network checks, creates the icon, signs the app locally, and produces both a ZIP and a DMG. Version 0.1.0 was also tested on an M2 Mac: real CPU/memory/disk and nettop samples, dashboard/settings/search/details/sorting, network toggle and pause/resume. On a logged-in desktop, use `build/v0.1.0/AppLens.app/Contents/MacOS/AppLens --ui-smoke-test` for the launch test, or `--diagnose` for aggregate coverage counts without names.

## Measurements and scope

CPU is calculated from two cumulative CPU-time samples, adjusted by the Mach timebase. 100% means one logical core; the system CPU card is normalised across all logical cores. PID reuse resets the rate baseline. The system RAM card is the active + wired + compressor resident page estimate, not Activity Monitor’s exact memory-used number. Per-process memory uses physical footprint (not RSS). Footprints are not additive physical RAM usage; their sum can exceed installed physical RAM. Disk is the change in per-process kernel-accounted disk I/O bytes divided by the actual sample interval. Network is a one-second per-process `nettop -P -L 2 -d` sample, not a continuous capture. Missing network counters are not assumed to be zero. A tilde (~) marks partial coverage when grouping. A dash marks unknown or not yet sampled.

macOS may hide some protected processes' details and the process-accounting interfaces can differ by OS release. Network sample failures are labelled unavailable. Network traffic may include loopback or local traffic; this is not an internet-speed test. Grouping uses the outer application bundle, so standalone processes remain separate. AppLens reads only; no process can be killed by this app.

## Privacy

Nothing is uploaded. No process arguments, file names accessed by processes, packet contents, connections or remote addresses are collected. App bundle paths are used locally only for grouping. The CSV contains process/app names and resource measurements and is copied only on request. Please sanitize before sharing.

MIT licensed. Developed with AI coding assistance; reproducible bug reports welcome.
