#!/usr/bin/env bash
# Debug builds and tests without surprise full rebuilds.
#
#   Scripts/swift.sh build [swift build options]    e.g. build --build-tests
#   Scripts/swift.sh test                           build once, then run every test target
#   Scripts/swift.sh test --filter <regex> [...]    build, then run the matching tests only
#
# Why: with only Command Line Tools selected, Swift 6.4's default build system (swiftbuild) picks one of two aliases
# for the same toolchain at random in every process. The alias is part of the SDK stat cache's file name, which is an
# input of every compile, so about half of all `swift build` / `swift test` runs rebuild everything on unchanged code.
# TOOLCHAINS, SDKROOT, DEVELOPER_DIR and --toolchain do not pin it. The native build system does not have the problem.
#
# The native build system links all test targets into one bundle. Running that in one process starts every test at
# once and breaks timing-sensitive ones, so `test` runs one process per target, one after another, as swiftbuild does.
#
# Native is deprecated. Re-check on each toolchain update: run `swift build --build-tests` ten times in a row with
# SWIFT_DEV_DEFAULT_BUILD_SYSTEM=1; if none of them recompiles, delete this script and call swift directly.
# With Xcode selected, or SWIFT_DEV_DEFAULT_BUILD_SYSTEM=1, this passes straight through to swift.
set -euo pipefail

cd "$(dirname "$0")/.."

command="${1:-}"
case "$command" in
  build | test) shift ;;
  *) echo "usage: $0 build|test [swift options]" >&2; exit 2 ;;
esac

flags=()
clt="/Library/Developer/CommandLineTools"
native=0
if [[ -z "${SWIFT_DEV_DEFAULT_BUILD_SYSTEM:-}" && "$(xcode-select -p 2>/dev/null)" == "$clt" ]]; then
  native=1
  testing="$clt/Library/Developer"
  # The same flags for build and test: a different set would itself cause a rebuild.
  flags+=(--build-system native
    -Xswiftc -F -Xswiftc "$testing/Frameworks" -Xlinker -F -Xlinker "$testing/Frameworks"
    -Xlinker -rpath -Xlinker "$testing/Frameworks" -Xlinker -rpath -Xlinker "$testing/usr/lib")
fi

if [[ "$command" == "build" || "$native" == 0 || $# -gt 0 ]]; then
  exec swift "$command" ${flags[@]+"${flags[@]}"} "$@"
fi

swift build "${flags[@]}" --build-tests
failed=()
for dir in Tests/*Tests; do
  target="$(basename "$dir")"
  echo "== $target"
  swift test "${flags[@]}" --skip-build --filter "^$target\\." || failed+=("$target")
done
if [[ ${#failed[@]} -gt 0 ]]; then
  echo "FAILED: ${failed[*]}" >&2
  exit 1
fi
echo "All test targets passed."
