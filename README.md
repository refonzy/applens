# AppLens

<img src="assets/logo.svg" alt="AppLens" width="96">

A small macOS app for seeing what your running apps are using: CPU, memory, disk I/O and network activity. It runs locally and doesn't need a background service or administrator access.

[Download AppLens](https://github.com/refonzy/applens/releases/latest) · [Report a problem](https://github.com/refonzy/applens/issues/new/choose)

## Getting started

Download the Apple Silicon DMG or ZIP, then move `AppLens.app` to Applications. The builds are ad-hoc signed, not notarized. If macOS blocks the download, build it locally instead.

AppLens groups related processes by their app bundle. Switch to Processes for individual PIDs, sort by a resource, or search by app name. Select a row for read/write and receive/send rates. The Settings page controls the refresh interval, network sampling, system processes and compact layout.

## Building

You'll need macOS 13 or later and the Apple Command Line Tools.

```sh
bash scripts/build.sh
open build/v0.1.0/AppLens.app
```

The script builds the application, runs the checks and packages a ZIP and DMG. No external dependencies.

On a logged-in Mac you can run:

```sh
build/v0.1.0/AppLens.app/Contents/MacOS/AppLens --ui-smoke-test
build/v0.1.0/AppLens.app/Contents/MacOS/AppLens --diagnose
```

The first release passed 14 automated checks and live tests on an M2 MacBook Air, including the dashboard, settings, CPU/RAM/disk and nettop measurements, filtering, sorting and pause/resume. Other Mac models still need testing.

## Reading the numbers

| Column | Meaning |
| --- | --- |
| CPU | Counter delta over the actual sample interval; 100% is one logical core. |
| Memory | Per-process physical footprint, not RSS. The system RAM card estimates active, wired and compressed pages. |
| Disk | Kernel-accounted bytes read and written per second. |
| Network | One-second per-process nettop sample; received and sent bytes. |

A dash means the value is unavailable or not yet sampled; a tilde marks partial coverage of a group. Some macOS processes expose fewer counters. The network sample may include local or loopback traffic and isn't an internet-speed test. AppLens doesn't terminate processes.

## Privacy

Everything stays on your Mac. AppLens does not collect process arguments, connection endpoints, packet contents or device identifiers. App bundle paths are used locally for grouping only. The CSV is copied when requested; check it before sharing.

MIT licensed. The initial development used AI coding assistance. Contributions and reproducible bug reports are welcome.
