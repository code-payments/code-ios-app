# Sourced by Scripts/build.sh and Scripts/test.sh.
#
# Runs xcodebuild with its arguments. When stdout is not a terminal (an agent
# or a pipe) and xcsift is installed, the log goes through `xcsift -f toon`,
# which keeps errors, test results, and a warning count and drops the rest: a raw log
# is tens of thousands of tokens that an agent re-reads on every later step.
# Set RAW_XCODEBUILD=1 to get the unfiltered log.
run_xcodebuild() {
    if [[ -t 1 || -n "${RAW_XCODEBUILD:-}" ]] || ! command -v xcsift >/dev/null 2>&1; then
        xcodebuild "$@"
        return
    fi
    set -o pipefail
    xcodebuild "$@" 2>&1 | xcsift -f toon
}

# Runs xcodebuild with the arguments after the first, writing the full log to the first,
# and prints progress as it goes: each target as its build starts, each test as it
# starts and ends, and every error. A cold build runs for most of an hour, and a
# filter that prints only at the end looks hung for all of it.
stream_xcodebuild() {
    local log="$1"
    shift
    set -o pipefail
    xcodebuild "$@" 2>&1 | tee "$log" | awk '
        /\(in target \047[^\047]+\047/ {
            match($0, /\(in target \047[^\047]+\047/)
            target = substr($0, RSTART + 12, RLENGTH - 13)
            if (!(target in seen)) { seen[target] = 1; print "  building " target; fflush() }
            next
        }
        /^Test [Cc]ase \047.*\047 (started|passed|failed|skipped)/ || /^(✔|✘) Test / || /: error: / || /^error: / || /\*\* .* \*\*$/ {
            print; fflush()
        }
    '
}
