#!/bin/sh
# swift test, with no more tests running at once than leaves the Swift
# concurrency pool room to work. Arguments go to `swift test` as given:
#
#   ./scripts/test.sh
#   ./scripts/test.sh --filter StatusHookQueueTests
#
# Swift Testing runs synchronous tests on the cooperative pool, one thread
# per core. Many tests block theirs (a semaphore, a child process, a socket
# read), and with every core's thread taken the async tests' tasks get no
# thread and miss their deadlines, so different tests failed on each
# parallel run. About two thirds of the cores leaves the rest free. Set
# SWT_EXPERIMENTAL_MAXIMUM_PARALLELIZATION_WIDTH yourself to override.
set -eu
cd "$(dirname "$0")/.."
if [ -z "${SWT_EXPERIMENTAL_MAXIMUM_PARALLELIZATION_WIDTH:-}" ]; then
    cores=$(sysctl -n hw.ncpu 2>/dev/null || getconf _NPROCESSORS_ONLN 2>/dev/null || echo 3)
    case "$cores" in ''|*[!0-9]*) cores=3 ;; esac
    width=$((cores * 2 / 3))
    [ "$width" -ge 1 ] || width=1
    SWT_EXPERIMENTAL_MAXIMUM_PARALLELIZATION_WIDTH=$width
    export SWT_EXPERIMENTAL_MAXIMUM_PARALLELIZATION_WIDTH
fi
exec swift test "$@"
