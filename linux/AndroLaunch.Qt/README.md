# AndroLaunch Qt host (Linux)

Standalone Qt 6 Widgets host for the in-process mirror engine. The product
direction is a standalone Qt/Kirigami app — the Plasma widget cannot host
arbitrary video on Wayland — with the plasmoid as launcher/status only
(see `docs/mirror-engine-plan.md` §3.4).

## Layout

```
CMakeLists.txt         finds Qt6 + SDL3, links the staged native libraries
src/main.cpp           entry point: window + MirrorHost + resize forwarding
src/mirror_host.{h,cpp} session lifecycle, QTimer pump (16 ms), surface seam
src/adb_backend.{h,cpp} engine adb vtable wired to native/adb (in-process)
src/input_map.h        Qt mouse/wheel/key → andro_mirror_input translation
scripts/build-native-linux.sh
scripts/build.sh
scripts/verify-linux.sh
```

## Native surface seam

| Session | Surface | Status |
| --- | --- | --- |
| X11 (`xcb`) | `QWidget::winId()` → `SDL_PROP_WINDOW_CREATE_X11_WINDOW_NUMBER` (set by `native/engine/patches/0001-…`) | v1 path |
| Wayland | needs `SDL_PROP_WINDOW_CREATE_WAYLAND_WL_SURFACE_POINTER` | **not wired** — `MirrorHost::Start` fails with an explicit error instead of a black window |

The engine never creates, shows, hides, resizes or moves the Qt window;
`MirrorHost` forwards widget resizes to `andro_mirror_resize()` in logical
points, and Qt mouse/wheel/key events map to `andro_mirror_send_input()`
(see `src/input_map.h` for the modifier/button/HID tables). SDL gives the
embedded window no Wayland cross-client reparenting — whole-app embedding
only, never embedding into another client's window.

## CLI absence

The host starts the embedded adb server (`andro_adb_server_start`) inside
its own process and backs every engine adb callback with `native/adb`
(`src/adb_backend.cpp`). There is no `adb` or `scrcpy` executable anywhere
on this path; `scripts/verify-linux.sh` fails if one is staged.

## Build

```sh
# 1. build the native libs into linux/AndroLaunch.Qt/native/linux-x64/
linux/AndroLaunch.Qt/scripts/build-native-linux.sh

# 2. configure + build the host
linux/AndroLaunch.Qt/scripts/build.sh

# 3. stage gate
linux/AndroLaunch.Qt/scripts/verify-linux.sh

# 4. run (X11 session; needs a real device + the pinned scrcpy-server jar)
./build/andro_launch_qt --serial <serial> --server <scrcpy-server>
```

## Status

Source-complete CMake/Qt host written against ABI 3 headers; **not compiled
or device-tested in this round** (no build runs were performed — see
`docs/mirror-engine-plan.md` §4.3). Do not claim a working Linux mirror
until `scripts/build-native-linux.sh` + `scripts/build.sh` go green in the
container and the smoke path runs against a real device.
