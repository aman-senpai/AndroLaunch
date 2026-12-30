cmake_minimum_required(VERSION 3.20)
project(AndroLaunchQt LANGUAGES C CXX)

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_POSITION_INDEPENDENT_CODE ON)
set(CMAKE_AUTOMOC ON)

# Native libraries come from the shared pipeline (native/adb + native/engine
# builds). ANDROLAUNCH_NATIVE_DIR points at the staged directory; headers are
# always taken from the repo so the host can never drift from ABI 3.
if(NOT DEFINED ANDROLAUNCH_NATIVE_DIR)
    set(ANDROLAUNCH_NATIVE_DIR "${CMAKE_CURRENT_SOURCE_DIR}/native/linux-x64")
endif()
set(ANDROLAUNCH_REPO_ROOT "${CMAKE_CURRENT_SOURCE_DIR}/../..")

find_package(Qt6 REQUIRED COMPONENTS Core Gui Widgets)
find_package(PkgConfig REQUIRED)
pkg_check_modules(SDL3 REQUIRED IMPORTED_TARGET sdl3)

set(ANDRO_MIRROR_LIB "${ANDROLAUNCH_NATIVE_DIR}/libandro_mirror.so")
set(ANDRO_ADB_LIB "${ANDROLAUNCH_NATIVE_DIR}/libandro_adb.so")
foreach(lib ANDRO_MIRROR_LIB ANDRO_ADB_LIB)
    if(NOT EXISTS "${${lib}}")
        message(FATAL_ERROR
            "${lib} not found at ${${lib}} — build native libs first "
            "(linux/AndroLaunch.Qt/scripts/build-native-linux.sh) or pass "
            "-DANDROLAUNCH_NATIVE_DIR=<dir>. The Qt host never falls back to "
            "an adb/scrcpy executable.")
    endif()
endforeach()

add_executable(andro_launch_qt
    src/main.cpp
    src/mirror_host.cpp
    src/adb_backend.cpp
)

target_include_directories(andro_launch_qt PRIVATE
    "${ANDROLAUNCH_REPO_ROOT}/native/engine/include"
    "${ANDROLAUNCH_REPO_ROOT}/native/adb/include"
    "${CMAKE_CURRENT_SOURCE_DIR}/src"
)

target_link_libraries(andro_launch_qt PRIVATE
    Qt6::Core Qt6::Gui Qt6::Widgets
    PkgConfig::SDL3
    "${ANDRO_MIRROR_LIB}"
    "${ANDRO_ADB_LIB}"
)

# RPATH $ORIGIN so libandro_mirror.so / libandro_adb.so can sit next to the
# executable (flatpak/appimage packaging reuses the same layout).
set_target_properties(andro_launch_qt PROPERTIES
    BUILD_RPATH "$ORIGIN"
    INSTALL_RPATH "$ORIGIN"
)

# Native surface seam: X11 (QWindow::winId) vs Wayland (wl_surface).
# Wayland needs SDL_PROP_WINDOW_CREATE_WAYLAND_WL_SURFACE_POINTER in the
# engine patch (docs/mirror-engine-plan.md §4.3); until that lands the host
# refuses Wayland sessions explicitly instead of a black/black-rendered
# window. See src/mirror_host.cpp MirrorHost::SurfaceKind.
add_compile_definitions(ANDRO_LAUNCH_REQUIRE_X11=1)
