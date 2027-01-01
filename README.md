# AppLens

<img src="assets/logo.svg" alt="AppLens" width="96">

A small macOS task and resource manager for CPU, memory, disk I/O and network activity. It runs locally and doesn't need a background service or administrator access.

[Download AppLens](https://github.com/refonzy/applens/releases/latest) · [Report a problem](https://github.com/refonzy/applens/issues/new/choose)

## Getting started

Download the Apple Silicon DMG or ZIP, then move `AppLens.app` to Applications. The builds are ad-hoc signed, not notarized. If macOS blocks the download, build it locally instead.

AppLens groups related processes by their app bundle. Switch to Processes for individual PIDs, sort by a resource, or search by app name. Select a row for read/write and receive/send rates. The Performance tab shows recent CPU and memory history. Select a running app to quit it normally or force quit after confirming; AppLens refuses to target itself, protected system apps, other users' processes, or ambiguous app instances. The Settings page controls the refresh interval, network sampling, system processes and compact layout.

## Building

You'll need macOS 13 or later and the Apple Command Line Tools.

```sh
bash scripts/build.sh
open build/v0.2.0/AppLens.app
```

The script builds the application, runs the checks and packages a ZIP and DMG. No external dependencies.

On a logged-in Mac you can run:

```sh
build/v0.2.0/AppLens.app/Contents/MacOS/AppLens --ui-smoke-test
build/v0.2.0/AppLens.app/Contents/MacOS/AppLens --diagnose
```

The build runs 28 automated checks, including process identity, threshold calculations, and action guards. Tested on an M2 MacBook Air; other models still need testing.

## Reading the numbers

| Column | Meaning |
| --- | --- |
| CPU | Counter delta over the sample interval divided by the logical core count; the table displays percent of total CPU capacity. CSV explicitly retains one-core percentages. |
| Memory | Per-process physical footprint, not RSS. The system RAM card estimates active, wired and compressed pages. |
| Disk | Kernel-accounted bytes read and written per second. |
| Network | One-second per-process nettop sample; received and sent bytes. |

A dash means the value is unavailable or not yet sampled; a tilde marks partial coverage of a group. Some macOS processes expose fewer counters. The network sample may include local or loopback traffic and isn't an internet-speed test. Force Quit targets only an explicitly selected regular GUI app instance with matching owner, PID, and launch identity. It may lose unsaved work.

## Resource thresholds

Select an app and click **Set limits**; the Limits tab lists and edits saved rules. CPU thresholds use total CPU capacity and memory thresholds use aggregate physical footprints (MiB). Rules are local, per app bundle and active only while AppLens is sampling. A warning badge shows a limit exceeded; an optional, explicitly enabled policy requests a normal quit after three consecutive over-threshold samples. Normal quit can present a save prompt and may be declined. Automatic force quit is never performed.

These are monitored thresholds, not hard quotas: macOS provides no documented general-purpose API to cap the CPU percentage or RAM of arbitrary already-running apps. Missing values are unknown, not zero; partial totals can establish a threshold breach but cannot guarantee a value is below its threshold. AppLens does not use privileged helpers, invasive process suspension, or undocumented resource controls.

## Privacy

Everything stays on your Mac. AppLens does not collect process arguments, connection endpoints, packet contents or device identifiers. App bundle paths are used locally to group processes, identify app instances and store threshold rules. The CSV is copied when requested; check it before sharing.

MIT licensed. The initial development used AI coding assistance. Contributions and reproducible bug reports are welcome.
