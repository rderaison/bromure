# Sourced by build.sh / test.sh: the Swift for Windows toolchain, the Windows
# SDK and the MSVC CRT, found on this machine. Git Bash.
#
# Override any of these by exporting them first:
#   SWIFT_ROOT   %LOCALAPPDATA%\Programs\Swift (winget Swift.Toolchain)
#   VCToolsInstallDir  an MSVC with include\vcruntime.h and lib\x64\msvcrt.lib
#                      (Visual Studio's, or scripts/fetch-msvc-crt.py's)
#   WINDOWS_KITS a Windows Kits\10 (default: the installed SDK's; or
#                scripts/fetch-windows-sdk.py's)
#   BROMURE_TOOLS a scripts/setup-windows-agent.sh tools folder: its tools.env first
if [ -n "${BROMURE_TOOLS:-}" ] && [ -f "$(cygpath -u "$BROMURE_TOOLS")/tools.env" ]; then
  . "$(cygpath -u "$BROMURE_TOOLS")/tools.env"
fi
_win() { cygpath -w "$1"; }
: "${SWIFT_ROOT:=$(cygpath -u "$LOCALAPPDATA")/Programs/Swift}"
_tc=$(ls -d "$SWIFT_ROOT"/Toolchains/*/ 2>/dev/null | sort -V | tail -1)
_rt=$(ls -d "$SWIFT_ROOT"/Runtimes/*/ 2>/dev/null | sort -V | tail -1)
_pl=$(ls -d "$SWIFT_ROOT"/Platforms/*/ 2>/dev/null | sort -V | tail -1)
[ -n "$_tc" ] || { echo "no Swift toolchain under $SWIFT_ROOT (winget install Swift.Toolchain)" >&2; return 1; }
export PATH="${_tc}usr/bin:${_rt}usr/bin:$PATH"
export SDKROOT="$(_win "${_pl}Windows.platform/Developer/SDKs/Windows.sdk")\\"

_kits="${WINDOWS_KITS:+$(cygpath -u "$WINDOWS_KITS")}"
: "${_kits:=/c/Program Files (x86)/Windows Kits/10}"
_sdkv=$(ls "$_kits/Include" 2>/dev/null | grep -E '^10\.' | sort -V | tail -1)
[ -n "$_sdkv" ] || { echo "no Windows SDK under $_kits" >&2; return 1; }
if [ -z "${VCToolsInstallDir:-}" ]; then
  for _m in "/c/Program Files/Microsoft Visual Studio/2022/"*/VC/Tools/MSVC/* \
            "$(cygpath -u "$LOCALAPPDATA")/BromureToolchain/VC/Tools/MSVC/"*; do
    if [ -f "$_m/include/vcruntime.h" ] && [ -f "$_m/lib/x64/msvcrt.lib" ]; then _vc="$_m"; fi
  done
  [ -n "${_vc:-}" ] && VCToolsInstallDir="$(_win "$_vc")\\"
fi
[ -n "${VCToolsInstallDir:-}" ] || { echo "no MSVC CRT (vcruntime.h + msvcrt.lib); run scripts/fetch-msvc-crt.py" >&2; return 1; }
export VCToolsInstallDir
export UniversalCRTSdkDir="$(_win "$_kits")\\" UCRTVersion="$_sdkv"
export WindowsSdkDir="$UniversalCRTSdkDir" WindowsSDKVersion="$_sdkv\\"
_vcu=$(cygpath -u "$VCToolsInstallDir")
_inc=""; for _d in "$_vcu/include" "$_kits/Include/$_sdkv/"{ucrt,um,shared,winrt}; do _inc="$_inc${_inc:+;}$(_win "$_d")"; done
_lib=""; for _d in "$_vcu/lib/x64" "$_kits/Lib/$_sdkv/"{ucrt,um}/x64; do _lib="$_lib${_lib:+;}$(_win "$_d")"; done
export INCLUDE="$_inc" LIB="$_lib"
# Dependency checkouts carry symlinks; git can't make them without rights.
export GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=core.symlinks GIT_CONFIG_VALUE_0=false
# The native build system: Swift Build's C compiles look for Visual Studio
# themselves and ignore INCLUDE. lld: Git Bash's /usr/bin/link shadows MSVC's.
SWIFT_BUILD_FLAGS=(--build-system native -Xswiftc -use-ld=lld)
# A Windows SDK that isn't installed (WINDOWS_KITS: fetch-windows-sdk.py's):
# Swift finds the UCRT and the SDK, for its ucrt/WinSDK modules, only in the
# registry, unless told; the manifests' compiles too (SWIFT_MANIFEST_FLAGS,
# for `swift package` as well).
SWIFT_MANIFEST_FLAGS=()
if [ -n "${WINDOWS_KITS:-}" ]; then
  for _f in -windows-sdk-root "$(_win "$_kits")" -windows-sdk-version "$_sdkv" -visualc-tools-root "$(_win "$_vcu")"; do
    SWIFT_MANIFEST_FLAGS+=(-Xbuild-tools-swiftc "$_f")
    SWIFT_BUILD_FLAGS+=(-Xswiftc "$_f")
  done
  SWIFT_BUILD_FLAGS+=("${SWIFT_MANIFEST_FLAGS[@]}")
fi
