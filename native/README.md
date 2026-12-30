# Native integration modules

AndroLaunch is migrating away from spawning `adb` and `scrcpy` command-line
processes. Both are being turned into in-process libraries that the app links
directly:

Migration tracker: [docs/native-integration-status.md](../docs/native-integration-status.md).

| Module | Purpose | Status |
| --- | --- | --- |
| [`adb/`](adb/) | AOSP adb embedded in-process: starts the adb server on a worker thread inside the app process, exposes a C API for devices/shell/forward/reverse/push, never launches an external `adb` executable. | Build + smoke working; macOS app bridge integrated for device discovery/shell (no adb child for that path). Full command surface/removal of legacy paths next. |
| [`engine/`](engine/) | Forked scrcpy 5.0.1 as an in-process C mirror engine rendered into AndroLaunch-owned native surfaces; no scrcpy window and no scrcpy CLI. | Buildable dylib + smoke verified, and integrated into the app's Mirror Window (menu-bar/dashboard actions + `--open-mirror-engine`). Live VideoToolbox video in an app-owned NSWindow with in-process adb; no process-spawn symbols. Async/multi-session is next. |

Design and migration documents:

- [mirror-engine-plan.md](../docs/mirror-engine-plan.md)
- [adb-source-build.md](../docs/adb-source-build.md)
- [spikes/mirror-embedding-poc.md](../docs/spikes/mirror-embedding-poc.md) (feasibility evidence only; not the deliverable)

These modules build native artifacts under `.build-cache/native/` and are not
yet linked into the Xcode app target; the Swift integration layer lands with the
first production cutover. Nothing here calls the packaged `adb`/`scrcpy` tools.
