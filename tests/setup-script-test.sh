#!/usr/bin/env bash
# Runs setup.sh twice in a new container and checks what it did.
#
# Usage: tests/setup-script-test.sh <image>
#
# <image> is a Debian or Ubuntu image, such as debian:stable. The container
# has the architecture of the machine that runs the test, so the test covers
# arm64 when it runs on an arm64 machine.
#
# The first run pipes the script into "sudo bash", as the README's command
# does. The second run starts the file as a user who is not root, so the
# script has to restart itself with sudo. The checks cover that both runs
# end without an error, that each tool starts in a login shell of that user,
# that every Playwright browser opens a page, that the user owns every file
# in the home directory, and that the second run leaves the shell startup
# files as the first one wrote them.
#
# The setup runs in a container and not on the machine that runs the test,
# because it upgrades every package and changes files in /etc.
#
# Set DOCKER to change the docker command, for example DOCKER="sudo docker".
# Exits 0 when every check passes, 1 otherwise. The container is removed at
# the end.

# check gets most of the functions below as an argument and runs them. The
# linter does not count that as a call and would report each as unused.
# shellcheck disable=SC2329

set -u

image="${1:?usage: $0 <image>}"

read -r -a docker_cmd <<<"${DOCKER:-docker}"
repository="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
container="setup-script-test-$$"
# The output of each setup run is saved here, because the checks after a run
# read it.
work="$(mktemp -d)"
failures=0

readonly SETUP=/repository/setup.sh
readonly LAST_LINE_OF_A_GOOD_RUN="✓ All installations verified successfully"
# The shell startup files that setup changes for a user whose shell is bash.
readonly STARTUP_FILES=(.profile .bashrc)

# The trap removes the container on every exit path, so that a failed run
# does not leave one behind.
trap '"${docker_cmd[@]}" rm --force "$container" >/dev/null 2>&1; rm -rf "$work"' EXIT

as_root() {
    "${docker_cmd[@]}" exec --user root "$container" "$@"
}

# The setup is made for a person who runs it with sudo from their own
# account, so the test runs it the same way, as the user "tester".
as_tester() {
    "${docker_cmd[@]}" exec --user tester --env HOME=/home/tester --workdir /home/tester "$container" "$@"
}

# Runs a command line in a login shell of tester. A login shell reads
# ~/.profile, so the command sees the PATH and the variables that setup
# configures for the user.
in_login_shell() {
    as_tester bash -lc "$1"
}

# check <name> <command...>: run the command and record the result. A failed
# check also prints the last lines the command wrote, to show why it failed,
# and check then returns 1.
check() {
    local name="$1" output
    shift
    if output="$("$@" 2>&1)"; then
        echo "ok    $name"
    else
        echo "FAIL  $name"
        [ -n "$output" ] && tail -n 15 <<<"$output" | sed 's/^/      /'
        failures=$((failures + 1))
        return 1
    fi
}

# run_setup <log> <command line>: run the command line as tester and show its
# output while it runs, because a run takes several minutes and a person who
# watches the test wants to see where it is. The output is also saved in the
# log for the checks. Returns the exit status of the command line.
run_setup() {
    local log="$1" status
    as_tester bash -c "$2" 2>&1 | tee "$log"
    status="${PIPESTATUS[0]}"
    return "$status"
}

# Succeeds when the saved output of a setup run ends with the line that
# setup prints after its own verification of every tool. The line before the
# last one is read, because the last one is a row of "=".
ends_with_the_good_line() {
    tail -n 2 "$1" | head -n 1 | grep -qxF "$LAST_LINE_OF_A_GOOD_RUN"
}

# Prints a checksum line for each shell startup file and each environment
# file that setup writes, so that two states can be compared as text.
startup_state() {
    # The single quotes are intended: the shell in the container has to
    # expand the variables.
    # shellcheck disable=SC2016
    as_tester sh -c 'cd "$HOME" && sha256sum "$@" .config/environment.d/*.conf' sh "${STARTUP_FILES[@]}"
}

# Succeeds when the startup file has exactly one block of setup.
has_one_block() {
    [ "$(as_tester grep -cxF '# >>> dev-env >>>' "/home/tester/$1")" = 1 ] &&
        [ "$(as_tester grep -cxF '# <<< dev-env <<<' "/home/tester/$1")" = 1 ]
}

# Succeeds when root, or any user but tester, owns no file in tester's home
# directory. Setup runs as root and writes into that directory, and a file
# that it leaves to root there is one that the user cannot change.
tester_owns_the_home_directory() {
    local others
    others="$(as_root find /home/tester -xdev ! -user tester -print -quit)" || return 1
    [ -z "$others" ] || {
        echo "not owned by tester: $others"
        return 1
    }
}

echo "== container"
if ! check "a container of $image starts" \
    "${docker_cmd[@]}" run --detach --name "$container" \
    --volume "$repository:/repository:ro" --shm-size=2g \
    "$image" sleep infinity; then
    echo "1 check failed"
    exit 1
fi

# The image has only what a container needs. These commands add what setup
# expects from an installed system: sudo and a user with a home directory.
if ! check "the container gets sudo and the user tester" as_root sh -c '
    export DEBIAN_FRONTEND=noninteractive
    apt-get update &&
        apt-get install -y --no-install-recommends sudo &&
        useradd --create-home --shell /bin/bash tester &&
        echo "tester ALL=(ALL) NOPASSWD: ALL" >/etc/sudoers.d/tester &&
        chmod 0440 /etc/sudoers.d/tester'; then
    echo "1 check failed"
    exit 1
fi

echo "== first run: the script is piped into sudo bash"
run_setup "$work/first-run.log" "sudo bash < $SETUP"
first_status=$?
check "the first run exits with 0" test "$first_status" -eq 0
check "the first run ends with setup's own verification" ends_with_the_good_line "$work/first-run.log"

if [ "$failures" -gt 0 ]; then
    # The later checks would all fail for the same reason and hide it.
    echo "$failures checks failed"
    exit 1
fi

echo "== tools in a login shell of the user"
check "java is OpenJDK 25" in_login_shell 'java -version 2>&1 | grep -q "openjdk version \"25"'
check "javac is OpenJDK 25" in_login_shell 'javac -version 2>&1 | grep -q "^javac 25"'
# The single quotes are intended: the login shell has to expand the variables.
# shellcheck disable=SC2016
check "JAVA_HOME names a directory" in_login_shell 'test -d "$JAVA_HOME"'
# shellcheck disable=SC2016
check "ANDROID_HOME names the SDK with a platform" in_login_shell 'ls "$ANDROID_HOME"/platforms/*/android.jar'
check "the Android CLI starts" in_login_shell 'android --version'
check "adb starts" in_login_shell 'adb version'
check "fastboot starts" in_login_shell 'fastboot --version'
check "Go starts" in_login_shell 'go version && gofmt -h 2>&1 | grep -q usage'
check "Node.js and npm start" in_login_shell 'node --version && npm --version'
check "Git starts" in_login_shell 'git --version'
check "Claude Code starts" in_login_shell 'claude --version'
check "the Antigravity CLI starts" in_login_shell 'agy --version'
check "HMJ Agent starts" in_login_shell 'hmj --version'
check "web-ext starts" in_login_shell 'web-ext --version'
check "Playwright starts" in_login_shell 'playwright --version'

echo "== Playwright browsers"
# The helper prints one result line for each browser. They are shown as they
# are, and one check records whether all of them passed.
browser_output="$(in_login_shell 'node /repository/tests/open-a-page-in-each-playwright-browser.js' 2>&1)"
browser_status=$?
[ -n "$browser_output" ] && echo "$browser_output"
check "every Playwright browser opens a page" test "$browser_status" -eq 0

echo "== files of the user"
check "tester owns every file in the home directory" tester_owns_the_home_directory
for file in "${STARTUP_FILES[@]}"; do
    check "$file has one block of setup" has_one_block "$file"
done
startup_after_first_run="$(startup_state)"

echo "== second run: the file is started by the user"
run_setup "$work/second-run.log" "bash $SETUP"
second_status=$?
check "the second run exits with 0" test "$second_status" -eq 0
check "the second run restarts itself with sudo" grep -qxF "Root privileges required. Re-running with sudo..." "$work/second-run.log"
check "the second run ends with setup's own verification" ends_with_the_good_line "$work/second-run.log"
check "the second run leaves the startup and environment files unchanged" \
    test "$(startup_state)" = "$startup_after_first_run"
check "tester still owns every file in the home directory" tester_owns_the_home_directory

echo
if [ "$failures" -eq 0 ]; then
    echo "all checks passed"
    exit 0
fi
echo "$failures checks failed"
exit 1
