#!/bin/bash

# Bash reads this whole { } group before it runs any of it. When the script is piped
# from curl and the download breaks off, bash therefore reports a syntax error instead
# of running the part that arrived. stdin is /dev/null for the whole group, because in
# a piped run stdin is the script itself, and a command that reads stdin would swallow
# the lines that are still to run.
{
set -euo pipefail

error() {
    echo >&2
    echo "ERROR: $*" >&2
    echo >&2
    exit 1
}

TMP_CLEANUP_PATHS=()
cleanup() {
    if (( ${#TMP_CLEANUP_PATHS[@]} > 0 )); then
        rm -rf "${TMP_CLEANUP_PATHS[@]}"
    fi
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# Writes a binary keyring that contains only the given keys, selected by full
# fingerprint, from a downloaded OpenPGP key file. Any other key in the file is left
# out, and the call fails when a pinned key is missing. Callers use this keyring, never
# the file.
make_pinned_keyring() {
    local key_file="$1" keyring="$2"
    shift 2
    local gnupg_home fingerprint

    gnupg_home="$(mktemp -d /tmp/dev-env-gnupg.XXXXXX)"
    TMP_CLEANUP_PATHS+=("$gnupg_home")

    gpg --homedir "$gnupg_home" --batch --quiet --no-autostart --import "$key_file" 2>/dev/null ||
        return 1

    for fingerprint in "$@"; do
        gpg --homedir "$gnupg_home" --batch --no-autostart --list-keys "$fingerprint" >/dev/null 2>&1 ||
            return 1
    done

    gpg --homedir "$gnupg_home" --batch --no-autostart --yes --output "$keyring" --export "$@" 2>/dev/null &&
        test -s "$keyring"
}

# Downloads a URL to a file. Only HTTPS is allowed, for redirects too, because the
# installer scripts from Google and GitHub that setup runs are not signed. Timeouts and
# temporary server errors are retried. --max-time ends an attempt whose server accepts
# the connection and then sends nothing, which --connect-timeout does not cover. Ten
# minutes is enough for the largest download, the Go archive, on a slow line.
fetch() {
    local url="$1" file="$2"

    curl -fsSL --proto '=https' --connect-timeout 15 --max-time 600 --retry 3 -o "$file" "$url" &&
        test -s "$file"
}

# Succeeds when dpkg reports the package as fully installed, on hold or not. The status
# text is checked because dpkg-query also exits with 0 for a package that was removed
# but still has its configuration files.
package_installed() {
    dpkg-query -W -f='${db:Status-Status} ${db:Status-Eflag}\n' "$1" 2>/dev/null |
        grep -qx "installed ok"
}

# Succeeds when the user has put the package on hold with `apt-mark hold`.
package_held() {
    dpkg-query -W -f='${db:Status-Want}\n' "$1" 2>/dev/null | grep -qx "hold"
}

# Installs the given packages, or updates the ones that are installed. A package that is
# installed and on hold keeps its version: it is left out of the command, because
# apt-get install -y fails when one of its packages is on hold and has an update.
apt_install() {
    local package packages=()

    for package in "$@"; do
        if package_held "$package" && package_installed "$package"; then
            echo "✓ $package is on hold; keeping the installed version"
        else
            packages+=("$package")
        fi
    done

    if (( ${#packages[@]} > 0 )); then
        apt-get install -y "${packages[@]}"
    fi
}

# Succeeds when APT can install the package or already has. The install is simulated
# because apt-cache also lists a package that APT settings exclude, or whose
# dependencies are missing.
package_installable() {
    apt-get install --simulate "$1" >/dev/null 2>&1
}

# ------------------------------------------------------------
# Ensure root privileges
# ------------------------------------------------------------

if [[ "$EUID" -ne 0 ]]; then
    if [[ ! -f "$0" || "$0" =~ ^-?(ba|da|z)?sh$ ]]; then
        error "Root privileges are required. When you pipe the script into bash, run bash with sudo: curl -fsSL <url> | sudo bash"
    fi

    if command -v sudo >/dev/null 2>&1; then
        echo "Root privileges required. Re-running with sudo..."
        SCRIPT_PATH="$(realpath "$0" 2>/dev/null || readlink -f "$0" 2>/dev/null || echo "$0")"
        exec sudo -- bash "$SCRIPT_PATH" "$@"
    else
        error "This script requires root privileges, and sudo is not installed. Run it as root."
    fi
fi

# A root shell opened with plain `su` keeps the calling user's PATH, which on Debian has
# no sbin directories. usermod, runuser and the tools dpkg calls are in those
# directories.
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"

# Commands that run as the target user inherit the current directory. That user may not
# be allowed to read it, as with /root, and tools such as find fail in such a directory.
cd /

# ------------------------------------------------------------
# Check supported operating system
# ------------------------------------------------------------

if [[ ! -f /etc/os-release ]] || ! command -v apt-get >/dev/null 2>&1; then
    error "Unsupported operating system. This script requires Debian or a Debian-based Linux distribution."
fi

# shellcheck disable=SC1091
. /etc/os-release

OS_ID="${ID:-unknown}"
OS_ID_LIKE="${ID_LIKE:-}"

if [[ "$OS_ID" != "debian" && "$OS_ID" != "ubuntu" && "$OS_ID_LIKE" != *"debian"* && "$OS_ID_LIKE" != *"ubuntu"* ]]; then
    error "Unsupported operating system: ${OS_ID:-unknown}. This script requires Debian, Ubuntu, or a compatible derivative."
fi

echo "✓ Supported OS detected: ${PRETTY_NAME:-$OS_ID}"

# ------------------------------------------------------------
# Check supported CPU architecture
# ------------------------------------------------------------

# The Android CLI, Go and Node.js downloads each name the architecture differently.
# All three names are set here, before anything is installed, so that an unsupported
# machine is rejected while it is still unchanged.
#
# Google builds adb, fastboot and the emulator for Linux on x86-64 only.
# SDK_HAS_HOST_TOOLS is 0 where those builds cannot run: adb and fastboot then come from
# APT, and the emulator is not installed.
DPKG_ARCH="$(dpkg --print-architecture)"

case "$DPKG_ARCH" in
    amd64)
        ANDROID_CLI_ARCH="linux_x86_64"
        GO_ARCH="amd64"
        NODE_ARCH="x64"
        SDK_HAS_HOST_TOOLS=1
        ;;
    arm64)
        ANDROID_CLI_ARCH="linux_arm64"
        GO_ARCH="arm64"
        NODE_ARCH="arm64"
        SDK_HAS_HOST_TOOLS=0
        ;;
    *)
        error "Unsupported architecture: $DPKG_ARCH. This script requires amd64 or arm64."
        ;;
esac

echo "✓ Supported architecture detected: $DPKG_ARCH"

# ------------------------------------------------------------
# Detect target user
# ------------------------------------------------------------

TARGET_USER="${SUDO_USER:-$(id -un)}"

TARGET_HOME="$(getent passwd "$TARGET_USER" | cut -d: -f6)"
[[ -n "$TARGET_HOME" && -d "$TARGET_HOME" ]] ||
    error "User '$TARGET_USER' has no home directory${TARGET_HOME:+ at $TARGET_HOME}. Create it, or run setup as another user."

TARGET_GROUP="$(id -gn "$TARGET_USER")"
TARGET_SHELL="$(getent passwd "$TARGET_USER" | cut -d: -f7)"

# runuser keeps root's environment, so the variables that name the user are set here.
run_as_target() {
    local target_env=(env HOME="$TARGET_HOME" USER="$TARGET_USER" LOGNAME="$TARGET_USER")

    if [[ "$TARGET_USER" == "root" ]]; then
        "${target_env[@]}" "$@"
    elif command -v runuser >/dev/null 2>&1; then
        runuser -u "$TARGET_USER" -- "${target_env[@]}" "$@"
    else
        sudo -u "$TARGET_USER" -- "${target_env[@]}" "$@"
    fi
}

# Writes stdin to a file in the target user's ~/.config/environment.d. The block that
# setup adds to the shell startup files loads these files by name and exports their
# variables by name, so a new file or variable has to be added there too.
write_env_conf() {
    # shellcheck disable=SC2016 # The bash that runs as the target user must expand $HOME, so the single quotes are deliberate.
    run_as_target bash -euo pipefail -c '
        mkdir -p "$HOME/.config/environment.d"
        cat > "$HOME/.config/environment.d/$1"
    ' _ "$1"
}

echo "✓ Target user: $TARGET_USER"
echo "✓ Target home: $TARGET_HOME"

# ------------------------------------------------------------
# Check minimum available disk space
# ------------------------------------------------------------

# A first run needs about 4 GB for the system packages, Go and Node.js, and 4 GB in the
# home directory for the Android SDK and the Playwright browsers. A later run needs
# less: only room for the new version of a component next to the one it replaces. Each
# test looks for the first and the last large component that setup installs in that
# place.
SYSTEM_DISK_GB=4
HOME_DISK_GB=4
if [[ -d /usr/lib/jvm/java-25-openjdk-$DPKG_ARCH && -d /usr/local/lib/node_modules/@playwright/test ]]; then
    SYSTEM_DISK_GB=1
fi
if [[ -d "$TARGET_HOME/Android/Sdk/platforms" && -d "$TARGET_HOME/.cache/ms-playwright" ]]; then
    HOME_DISK_GB=2
fi

require_disk_space() {
    local directory="$1" required_gb="$2" available_gb

    available_gb="$(df -k --output=avail "$directory" | awk 'NR == 2 {print int($1 / 1024 / 1024)}')"
    (( available_gb >= required_gb )) ||
        error "Not enough disk space: setup needs about ${required_gb}GB on the disk that has $directory, but only ${available_gb}GB is available."
    echo "✓ Available disk space on $directory: ${available_gb}GB"
}

echo "Checking free disk space..."

if [[ "$(stat -c %d /)" == "$(stat -c %d "$TARGET_HOME")" ]]; then
    require_disk_space / "$((SYSTEM_DISK_GB + HOME_DISK_GB))"
else
    require_disk_space / "$SYSTEM_DISK_GB"
    require_disk_space "$TARGET_HOME" "$HOME_DISK_GB"
fi

# ------------------------------------------------------------
# Basics
# ------------------------------------------------------------

export DEBIAN_FRONTEND=noninteractive

# dpkg keeps a configuration file that was edited on this machine and does not ask about
# it. The variable covers every install below, including the one Playwright runs itself.
export DPKG_FORCE=confold

apt-get update

# On Ubuntu, android-sdk-platform-tools-common and openjdk-25-jdk-headless are in the
# universe repository, which is not enabled on every install.
if [[ "$OS_ID" == "ubuntu" || "$OS_ID_LIKE" == *"ubuntu"* ]]; then
    if ! package_installable android-sdk-platform-tools-common ||
        ! package_installable openjdk-25-jdk-headless; then
        echo "Enabling Ubuntu universe repository..."
        apt-get install -y --no-install-recommends software-properties-common
        add-apt-repository -y universe
        apt-get update
    fi
fi

# Not every release of a supported distribution has OpenJDK 25. This check comes before
# the upgrade, so that setup does not change a system that it cannot finish setting up.
# On Ubuntu, only the universe repository may have been enabled by then.
if ! package_installable openjdk-25-jdk-headless; then
    echo "APT cannot install openjdk-25-jdk-headless:" >&2
    apt-get install --simulate openjdk-25-jdk-headless >&2 || true
    error "Setup needs openjdk-25-jdk-headless, which APT cannot install on ${PRETTY_NAME:-this system}. APT's reason is shown above."
fi

apt-get upgrade -y

TIMEZONE="Asia/Kolkata"

# Some minimal Ubuntu images do not include tzdata, and the timezone cannot be set
# without it.
apt_install tzdata

if [[ -d /run/systemd/system ]] && command -v timedatectl >/dev/null 2>&1; then
    timedatectl set-timezone "$TIMEZONE"
    current_timezone="$(timedatectl show --property=Timezone --value)"
else
    ln -sf "/usr/share/zoneinfo/$TIMEZONE" /etc/localtime
    echo "$TIMEZONE" > /etc/timezone
    current_timezone="$(readlink /etc/localtime)"
    current_timezone="${current_timezone#/usr/share/zoneinfo/}"
fi

[[ -e /etc/localtime && "$current_timezone" == "$TIMEZONE" ]] ||
    error "Failed to set timezone."
echo "✓ Timezone: $TIMEZONE"

PACKAGES=(
    acl
    android-sdk-platform-tools-common
    build-essential
    ca-certificates
    curl
    git
    gpg
    gpg-agent
    gpgv
    mesa-utils
    openjdk-25-jdk-headless
    unzip
    zip
)

if (( SDK_HAS_HOST_TOOLS )); then
    # The Android Emulator does not start without these libraries, and the SDK does not
    # include them.
    PACKAGES+=(libnss3 libpulse0 libxkbfile1)
else
    PACKAGES+=(adb fastboot)
fi

apt_install "${PACKAGES[@]}"

for package in "${PACKAGES[@]}"; do
    package_installed "$package" ||
        error "Package '$package' is not installed."
done

echo "✓ Required packages installed"

if package_installed vim && package_held vim; then
    echo "✓ vim is on hold; keeping it"
elif package_installed vim; then
    apt-get remove -y vim

    if package_installed vim; then
        error "vim is still installed."
    fi

    echo "✓ vim removed"
else
    echo "✓ vim not installed"
fi

# autoremove runs before the OpenJDK section, which purges the configuration files of
# removed openjdk-* packages, because autoremove itself can remove such a package. It
# also removes the dependencies that removing vim left unused.
apt-get autoremove -y

echo "✓ APT autoremove complete"

# A session without a logind seat, such as ChromeOS Linux, gets no access from logind to
# the GPU devices in /dev/dri or to Android devices on USB. The groups that own those
# devices give the target user access instead: render and video own the GPU, and the
# udev rules in android-sdk-platform-tools-common give Android devices to plugdev.
if [[ "$TARGET_USER" != "root" ]]; then
    DEVICE_GROUPS=()
    for group in render video plugdev; do
        getent group "$group" >/dev/null 2>&1 && DEVICE_GROUPS+=("$group")
    done

    DEVICE_GROUPS_ADDED=0
    for group in "${DEVICE_GROUPS[@]}"; do
        if [[ " $(id -nG "$TARGET_USER") " != *" $group "* ]]; then
            usermod -a -G "$group" "$TARGET_USER"
            DEVICE_GROUPS_ADDED=1
        fi
    done

    # The groups only apply to new login sessions; ACLs grant the current session
    # access right away (they last until the /dev/dri nodes are recreated).
    for gpu_node in /dev/dri/card* /dev/dri/renderD*; do
        [[ -c "$gpu_node" ]] || continue
        setfacl -m "u:$TARGET_USER:rw" "$gpu_node" 2>/dev/null || true
    done

    for group in "${DEVICE_GROUPS[@]}"; do
        [[ " $(id -nG "$TARGET_USER") " == *" $group "* ]] ||
            error "User '$TARGET_USER' is not in the '$group' group."
    done

    if (( ${#DEVICE_GROUPS[@]} > 0 )); then
        echo "✓ Device groups: ${DEVICE_GROUPS[*]}"
    fi
    if (( DEVICE_GROUPS_ADDED )); then
        echo "  Added to new groups; the current session has GPU access via ACLs, and the groups apply after logging out, or fully shutting down the Linux VM."
    fi
fi

# ------------------------------------------------------------
# Configure OpenJDK
# ------------------------------------------------------------

# OpenJDK 25 comes from APT (openjdk-25-jdk-headless in PACKAGES) and is
# updated by apt-get upgrade, so java and javac resolve to /usr/bin.

# A JDK that setup.sh unpacked to /usr/local/jdk-<version> has an .installed-from file.
# Its links in /usr/local/bin come before /usr/bin on PATH, and APT does not update it,
# so it is removed. A JDK without that file was not installed by setup and is kept.
for unpacked_jdk in /usr/local/jdk-*; do
    [[ -f "$unpacked_jdk/.installed-from" ]] || continue
    rm -rf "$unpacked_jdk"
    echo "✓ Removed $unpacked_jdk; OpenJDK 25 from APT replaces it"
done
find /usr/local/bin -xtype l -lname '/usr/local/jdk-*' -delete

RESIDUAL_JDK_PACKAGES=()
while IFS= read -r pkg; do
    [[ -n "$pkg" ]] && RESIDUAL_JDK_PACKAGES+=("$pkg")
done < <(dpkg-query -W -f='${Package} ${Status}\n' 'openjdk-*' 2>/dev/null | awk '/deinstall ok config-files/ {print $1}')

if (( ${#RESIDUAL_JDK_PACKAGES[@]} > 0 )); then
    echo "Purging residual OpenJDK packages: ${RESIDUAL_JDK_PACKAGES[*]}..."
    dpkg --purge "${RESIDUAL_JDK_PACKAGES[@]}"
fi

export JAVA_HOME="/usr/lib/jvm/java-25-openjdk-$DPKG_ARCH"

test -x "$JAVA_HOME/bin/java" ||
    error "OpenJDK 25 java binary not found in $JAVA_HOME."

test -x "$JAVA_HOME/bin/javac" ||
    error "OpenJDK 25 javac binary not found in $JAVA_HOME."

# Stops setup when java or javac on PATH is not OpenJDK 25 but another JDK, chosen with
# update-alternatives or installed in a directory that comes before /usr/bin.
require_openjdk_25_on_path() {
    local tool="$1" tool_path version advice

    tool_path="$(command -v "$tool")" ||
        error "$tool is not on PATH."
    version="$("$tool" -version 2>&1)" ||
        error "$tool_path does not run: $version"

    if [[ "$version" != *'version "25'* && "$version" != *"javac 25"* ]]; then
        if [[ "$tool_path" == "/usr/bin/$tool" ]]; then
            advice="Select OpenJDK 25 with: sudo update-alternatives --config $tool"
        else
            advice="Remove $tool_path, so that /usr/bin/$tool is used."
        fi
        error "$tool on PATH is $(realpath "$tool_path"), which is not OpenJDK 25. $advice"
    fi
}

require_openjdk_25_on_path java
require_openjdk_25_on_path javac

write_env_conf java.conf <<< "JAVA_HOME=$JAVA_HOME"

echo "✓ OpenJDK 25 JAVA_HOME configured: $JAVA_HOME"

# ------------------------------------------------------------
# Install Android CLI
# ------------------------------------------------------------

ANDROID_HOME="$TARGET_HOME/Android/Sdk"
ANDROID_CLI="$TARGET_HOME/.local/bin/android"

# Runs the Android CLI as the target user. ANDROID_HOME is passed as an argument to
# env because run_as_target can fall back to sudo, which drops this script's
# environment.
android_cli() {
    run_as_target env ANDROID_HOME="$ANDROID_HOME" "$ANDROID_CLI" "$@"
}

echo "Installing Android CLI for user '$TARGET_USER'..."

ANDROID_CLI_URL="https://dl.google.com/android/cli/latest/${ANDROID_CLI_ARCH}/install.sh"

run_as_target mkdir -p "$ANDROID_HOME"
run_as_target mkdir -p "$TARGET_HOME/.local/bin"

if [[ -x "$ANDROID_CLI" ]]; then
    echo "Checking for Android CLI updates..."
    android_cli update ||
        echo "⚠ Android CLI update failed; keeping the existing version." >&2
else
    echo "Downloading Android CLI..."

    CLI_INSTALLER_TMP="$(mktemp /tmp/android-cli-install.XXXXXX)"
    TMP_CLEANUP_PATHS+=("$CLI_INSTALLER_TMP")
    fetch "$ANDROID_CLI_URL" "$CLI_INSTALLER_TMP" ||
        error "Failed to download Android CLI installer from $ANDROID_CLI_URL."

    chmod 755 "$CLI_INSTALLER_TMP"
    # The installer adds ~/.local/bin to a shell startup file unless PATH already has
    # it. Setup configures PATH for every shell itself, through local-bin.conf.
    run_as_target env PATH="$TARGET_HOME/.local/bin:$PATH" bash "$CLI_INSTALLER_TMP" ||
        error "Android CLI installer script failed."

    rm -f "$CLI_INSTALLER_TMP"
fi

test -x "$ANDROID_CLI" ||
    error "Android CLI installation verification failed."

run_as_target "$ANDROID_CLI" --version >/dev/null ||
    error "Android CLI execution verification failed."

echo "✓ Android CLI installed or updated"

# The Android CLI reads its default options from ~/.androidrc. Only the --sdk option is
# replaced; any other option in the file is the user's own.
# shellcheck disable=SC2016 # The bash that runs as the target user must expand $HOME, so the single quotes are deliberate.
run_as_target bash -euo pipefail -c '
    touch "$HOME/.androidrc"
    other_options="$(sed "/^--sdk[= ]/d" "$HOME/.androidrc")"
    printf "%s\n" ${other_options:+"$other_options"} "--sdk=$1" > "$HOME/.androidrc"
' _ "$ANDROID_HOME" ||
    error "Failed to write $TARGET_HOME/.androidrc."

export ANDROID_HOME="$ANDROID_HOME"

echo "✓ Android SDK location configured: $ANDROID_HOME"

ANDROID_SDK_LIST="$(android_cli sdk list --all 2>/dev/null)" ||
    error "Could not list the Android SDK packages."

# Prints the version of a package from the "Installed" or "Available" section of the
# list. The version is not always the second column: a preview package has its channel,
# such as "beta", in front of it.
sdk_package_version() {
    awk -v section="$1" -v package="$2" '
        /^[^ ].* packages:/ { current = $1 }
        current == section && $1 == package {
            for (i = 2; i <= NF; i++) {
                if ($i ~ /^[0-9]+(\.[0-9]+)+/) { print $i; exit }
            }
        }
    ' <<< "$ANDROID_SDK_LIST"
}

# Installs an SDK package, or updates it when Google has another version of it. The
# second argument is a file, relative to the SDK, that the package provides.
install_sdk_package() {
    local package="$1" provided_file="$ANDROID_HOME/$2"
    local installed_version latest_version

    installed_version="$(sdk_package_version Installed "$package")"
    latest_version="$(sdk_package_version Available "$package")"

    if [[ -n "$latest_version" && "$installed_version" == "$latest_version" && -f "$provided_file" ]]; then
        echo "✓ Android SDK $package ($installed_version) already installed. Skipping."
        return
    fi

    echo "Installing or updating Android SDK $package..."
    if ! android_cli sdk install "$package" || [[ ! -f "$provided_file" ]]; then
        error "Android SDK $package installation failed."
    fi
    echo "✓ Android SDK $package installed"
}

# Only a name that is a plain version number is a stable release. A suffix such as
# -beta or -rc marks a preview, and -ext marks an SDK extension platform.
ANDROID_PLATFORM_PACKAGE="$(
    awk '$1 ~ /^platforms\/android-[0-9]+(\.[0-9]+)?$/ {print $1}' <<< "$ANDROID_SDK_LIST" |
        sort -Vu |
        tail -n 1
)"

ANDROID_BUILD_TOOLS_PACKAGE="$(
    awk '$1 ~ /^build-tools\/[0-9]+\.[0-9]+\.[0-9]+$/ {print $1}' <<< "$ANDROID_SDK_LIST" |
        sort -Vu |
        tail -n 1
)"

[[ -n "$ANDROID_PLATFORM_PACKAGE" ]] ||
    error "Could not determine the latest stable Android platform package."

[[ -n "$ANDROID_BUILD_TOOLS_PACKAGE" ]] ||
    error "Could not determine the latest stable Android build-tools package."

ANDROID_PLATFORM_VERSION="${ANDROID_PLATFORM_PACKAGE#platforms/}"
ANDROID_BUILD_TOOLS_VERSION="${ANDROID_BUILD_TOOLS_PACKAGE#build-tools/}"

install_sdk_package "$ANDROID_PLATFORM_PACKAGE" "platforms/$ANDROID_PLATFORM_VERSION/android.jar"
install_sdk_package "$ANDROID_BUILD_TOOLS_PACKAGE" "build-tools/$ANDROID_BUILD_TOOLS_VERSION/aapt"

if (( SDK_HAS_HOST_TOOLS )); then
    ADB="$ANDROID_HOME/platform-tools/adb"
    FASTBOOT="$ANDROID_HOME/platform-tools/fastboot"
    ANDROID_EMULATOR="$ANDROID_HOME/emulator/emulator"

    install_sdk_package platform-tools platform-tools/adb

    # No system images or virtual devices are installed here; `android emulator create
    # <profile>` downloads the system image it needs when a device is first created.
    install_sdk_package emulator emulator/emulator
else
    ADB=/usr/bin/adb
    FASTBOOT=/usr/bin/fastboot
    ANDROID_EMULATOR=""
    echo "⚠ Google does not build the Android Emulator for Linux on $DPKG_ARCH; it is not installed"
fi

chown -R "$TARGET_USER:$TARGET_GROUP" "$ANDROID_HOME"

run_as_target rm -f "$TARGET_HOME/.config/environment.d/android-cli.conf" "$TARGET_HOME/.config/environment.d/android-platform-tools.conf"

if (( SDK_HAS_HOST_TOOLS )); then
    write_env_conf android.conf <<'EOF'
ANDROID_HOME=$HOME/Android/Sdk
PATH=$HOME/Android/Sdk/emulator:$HOME/Android/Sdk/platform-tools:$PATH
EOF
else
    write_env_conf android.conf <<'EOF'
ANDROID_HOME=$HOME/Android/Sdk
EOF
fi

echo "✓ Android platform-tools and SDK environment configured"

android_version="$(
    android_cli --version
)"

echo "Android CLI:"
echo "$android_version"

run_as_target "$ADB" version >/dev/null ||
    error "ADB execution verification failed."

run_as_target "$FASTBOOT" --version >/dev/null ||
    error "fastboot execution verification failed."

echo "✓ Android CLI verified"
echo "✓ ADB verified"
echo "✓ fastboot verified"

if [[ -n "$ANDROID_EMULATOR" ]]; then
    run_as_target "$ANDROID_EMULATOR" -version >/dev/null ||
        error "Android Emulator execution verification failed."

    echo "✓ Android Emulator verified"
fi

# ------------------------------------------------------------
# Configure KVM access for the Android emulator
# ------------------------------------------------------------

# KVM is used only by the Android emulator in this environment. Without it the
# emulator falls back to slow software emulation and nothing else is affected,
# so any KVM problem is a warning, not an error.
KVM_STATUS="unavailable"
if [[ -z "$ANDROID_EMULATOR" ]]; then
    echo "✓ KVM: not needed without the Android Emulator"
elif ! grep -qE -m1 '(vmx|svm)' /proc/cpuinfo; then
    echo "⚠ KVM: hardware virtualization (VT-x/AMD-V) is not available; the Android emulator will run without acceleration"
elif [[ ! -c /dev/kvm ]]; then
    echo "⚠ KVM: /dev/kvm is missing; the Android emulator will run without acceleration"
else
    KVM_GROUP_ADDED=0
    if [[ "$TARGET_USER" != "root" ]]; then
        if getent group kvm >/dev/null 2>&1 &&
            [[ " $(id -nG "$TARGET_USER") " != *" kvm "* ]]; then
            usermod -a -G kvm "$TARGET_USER"
            KVM_GROUP_ADDED=1
        fi

        # The kvm group only applies to new login sessions; an ACL grants the
        # current session access right away (it lasts until /dev/kvm is recreated).
        setfacl -m "u:$TARGET_USER:rw" /dev/kvm 2>/dev/null || true
    fi

    # The emulator opens /dev/kvm for reading and writing, so the check does the same as
    # the target user.
    if run_as_target bash -c 'exec 3<>/dev/kvm' 2>/dev/null; then
        KVM_STATUS="accessible"
        echo "✓ KVM: /dev/kvm accessible for the Android emulator"
        if (( KVM_GROUP_ADDED )); then
            echo "  Added to the 'kvm' group; it applies to new sessions after logging out, or fully shutting down the Linux VM."
        fi
    else
        echo "⚠ KVM: $TARGET_USER cannot open /dev/kvm; the Android emulator will run without acceleration"
    fi
fi

# ------------------------------------------------------------
# Install Antigravity CLI
# ------------------------------------------------------------

ANTIGRAVITY_CLI="$TARGET_HOME/.local/bin/agy"
ANTIGRAVITY_INSTALLER_URL="https://antigravity.google/cli/install.sh"

echo "Installing Antigravity CLI for user '$TARGET_USER'..."

# The installer refuses to run over an existing binary, so an installed CLI is
# updated with its own `agy update`, which does nothing when it is already current.
if [[ -x "$ANTIGRAVITY_CLI" ]]; then
    echo "Checking for Antigravity CLI updates..."
    run_as_target "$ANTIGRAVITY_CLI" update ||
        echo "⚠ Antigravity CLI update failed; keeping the existing version." >&2
else
    echo "Downloading Antigravity CLI..."

    # The installer is saved to a file and run from there. Piped straight from curl,
    # bash would run whatever part of the script had arrived if the download broke off.
    ANTIGRAVITY_INSTALLER_TMP="$(mktemp /tmp/antigravity-cli-install.XXXXXX)"
    TMP_CLEANUP_PATHS+=("$ANTIGRAVITY_INSTALLER_TMP")
    fetch "$ANTIGRAVITY_INSTALLER_URL" "$ANTIGRAVITY_INSTALLER_TMP" ||
        error "Failed to download Antigravity CLI installer from $ANTIGRAVITY_INSTALLER_URL."

    chmod 644 "$ANTIGRAVITY_INSTALLER_TMP"
    run_as_target bash "$ANTIGRAVITY_INSTALLER_TMP" ||
        error "Antigravity CLI installer script failed."

    rm -f "$ANTIGRAVITY_INSTALLER_TMP"
fi

test -x "$ANTIGRAVITY_CLI" ||
    error "Antigravity CLI installation verification failed."

antigravity_version="$(
    run_as_target "$ANTIGRAVITY_CLI" --version
)"

echo "✓ Antigravity CLI verified: $antigravity_version"

# ------------------------------------------------------------
# Install Claude Code
# ------------------------------------------------------------

# Claude Code is installed from Anthropic's signed APT repository, so APT checks every
# install and every update against Anthropic's release signing key, pinned here by
# fingerprint. The `latest` channel serves each release as it ships, as the native
# installer does. Updates arrive with `apt-get upgrade`, which this script runs on
# every pass.
CLAUDE_CLI="/usr/bin/claude"
CLAUDE_SIGNING_KEY_URL="https://downloads.claude.ai/keys/claude-code.asc"
CLAUDE_SIGNING_KEY_FINGERPRINT="31DDDE24DDFAB679F42D7BD2BAA929FF1A7ECACE"
CLAUDE_APT_KEYRING="/etc/apt/keyrings/claude-code.gpg"
CLAUDE_APT_SOURCE="/etc/apt/sources.list.d/claude-code.list"
CLAUDE_APT_LINE="deb [signed-by=$CLAUDE_APT_KEYRING] https://downloads.claude.ai/claude-code/apt/latest latest main"

echo "Installing Claude Code from Anthropic's signed APT repository..."

CLAUDE_KEY_TMP_DIR="$(mktemp -d /tmp/claude-code-key.XXXXXX)"
TMP_CLEANUP_PATHS+=("$CLAUDE_KEY_TMP_DIR")

fetch "$CLAUDE_SIGNING_KEY_URL" "$CLAUDE_KEY_TMP_DIR/claude-code.asc" ||
    error "Failed to download the Claude Code signing key from $CLAUDE_SIGNING_KEY_URL."

make_pinned_keyring "$CLAUDE_KEY_TMP_DIR/claude-code.asc" "$CLAUDE_KEY_TMP_DIR/claude-code.gpg" \
    "$CLAUDE_SIGNING_KEY_FINGERPRINT" ||
    error "The file at $CLAUDE_SIGNING_KEY_URL does not contain Anthropic's signing key $CLAUDE_SIGNING_KEY_FINGERPRINT."

install -d -m 0755 /etc/apt/keyrings
install -m 0644 "$CLAUDE_KEY_TMP_DIR/claude-code.gpg" "$CLAUDE_APT_KEYRING"
rm -rf "$CLAUDE_KEY_TMP_DIR"

echo "$CLAUDE_APT_LINE" > "$CLAUDE_APT_SOURCE"

# Refresh only the Claude Code repository; the other lists were refreshed at the
# start, and List-Cleanup=0 keeps them.
apt-get update \
    -o Dir::Etc::sourcelist="$CLAUDE_APT_SOURCE" \
    -o Dir::Etc::sourceparts=- \
    -o APT::Get::List-Cleanup=0 ||
    error "apt-get update failed for the Claude Code repository."
apt_install claude-code ||
    error "Failed to install the claude-code package."

package_installed claude-code ||
    error "Package 'claude-code' is not installed."

test -x "$CLAUDE_CLI" ||
    error "Claude Code installation verification failed."

# A native install (launcher ~/.local/bin/claude, versions in ~/.local/share/claude)
# comes first on PATH and would shadow the package, and it updates itself outside APT,
# so it is removed. Settings in ~/.claude and ~/.claude.json are kept. A launcher that
# is not the native installer's symlink is left alone with a warning.
CLAUDE_NATIVE_LAUNCHER="$TARGET_HOME/.local/bin/claude"
CLAUDE_NATIVE_VERSIONS="$TARGET_HOME/.local/share/claude"
if [[ -L "$CLAUDE_NATIVE_LAUNCHER" &&
    "$(readlink "$CLAUDE_NATIVE_LAUNCHER")" == "$CLAUDE_NATIVE_VERSIONS/versions/"* ]]; then
    rm -f "$CLAUDE_NATIVE_LAUNCHER"
    rm -rf "$CLAUDE_NATIVE_VERSIONS"
    echo "✓ Removed the native Claude Code install; /usr/bin/claude replaces it"
elif [[ -e "$CLAUDE_NATIVE_LAUNCHER" || -L "$CLAUDE_NATIVE_LAUNCHER" ]]; then
    echo "⚠ $CLAUDE_NATIVE_LAUNCHER is not the native installer's launcher and shadows /usr/bin/claude; remove it to use the APT package." >&2
fi

claude_version="$(
    run_as_target "$CLAUDE_CLI" --version
)"

echo "✓ Claude Code verified: $claude_version"

write_env_conf local-bin.conf <<'EOF'
PATH=$HOME/.local/bin:$PATH
EOF

echo "✓ User local bin PATH configured"

# ------------------------------------------------------------
# Install HMJ Agent
# ------------------------------------------------------------

HMJ_CLI="$TARGET_HOME/.local/bin/hmj"
HMJ_INSTALLER_URL="https://raw.githubusercontent.com/himanshu-mahendra-jain/hmj-agent/main/install.sh"

echo "Installing or updating HMJ Agent for user '$TARGET_USER'..."

# The installer exits early when the latest release is already installed, so it
# runs on every pass to pick up new releases.
HMJ_INSTALLER_TMP="$(mktemp /tmp/hmj-install.XXXXXX)"
TMP_CLEANUP_PATHS+=("$HMJ_INSTALLER_TMP")

if fetch "$HMJ_INSTALLER_URL" "$HMJ_INSTALLER_TMP" &&
    chmod 644 "$HMJ_INSTALLER_TMP" &&
    run_as_target env PATH="$TARGET_HOME/.local/bin:$PATH" sh "$HMJ_INSTALLER_TMP"; then
    :
elif [[ -x "$HMJ_CLI" ]]; then
    echo "⚠ HMJ Agent update failed; keeping the existing version." >&2
else
    error "HMJ Agent installation failed."
fi

rm -f "$HMJ_INSTALLER_TMP"

test -x "$HMJ_CLI" ||
    error "HMJ Agent installation verification failed."

hmj_version="$(
    run_as_target "$HMJ_CLI" --version
)"

echo "✓ HMJ Agent verified: $hmj_version"

# ------------------------------------------------------------
# Import GitHub's commit signing key
# ------------------------------------------------------------

# GitHub signs the commits it makes on github.com, such as merged pull requests, with
# this key; importing it lets `git log --show-signature` and `git verify-commit` check
# them. It is pinned by fingerprint. The file also contains GitHub's previous key, which
# expired on 2024-01-16; it is left out, and removed from the keyring if an earlier
# manual import (`curl https://github.com/web-flow.gpg | gpg --import`) added it.
GITHUB_SIGNING_KEY_URL="https://github.com/web-flow.gpg"
GITHUB_SIGNING_KEY_FINGERPRINT="968479A1AFF927E37D1A566BB5690EEEBB952194"
GITHUB_EXPIRED_KEY_FINGERPRINT="5DE3E0509C47EA3CF04A42D34AEE18F83AFDEB23"

echo "Importing GitHub's commit signing key for user '$TARGET_USER'..."

GITHUB_KEY_TMP_DIR="$(mktemp -d /tmp/github-web-flow.XXXXXX)"
TMP_CLEANUP_PATHS+=("$GITHUB_KEY_TMP_DIR")

fetch "$GITHUB_SIGNING_KEY_URL" "$GITHUB_KEY_TMP_DIR/web-flow.asc" ||
    error "Failed to download GitHub's commit signing key from $GITHUB_SIGNING_KEY_URL."

make_pinned_keyring "$GITHUB_KEY_TMP_DIR/web-flow.asc" "$GITHUB_KEY_TMP_DIR/web-flow.gpg" \
    "$GITHUB_SIGNING_KEY_FINGERPRINT" ||
    error "The file at $GITHUB_SIGNING_KEY_URL does not contain GitHub's signing key $GITHUB_SIGNING_KEY_FINGERPRINT."

chmod 755 "$GITHUB_KEY_TMP_DIR"
chmod 644 "$GITHUB_KEY_TMP_DIR/web-flow.gpg"
run_as_target gpg --batch --quiet --import "$GITHUB_KEY_TMP_DIR/web-flow.gpg" ||
    error "Failed to import GitHub's commit signing key."

rm -rf "$GITHUB_KEY_TMP_DIR"

run_as_target gpg --batch --list-keys "$GITHUB_SIGNING_KEY_FINGERPRINT" >/dev/null 2>&1 ||
    error "GitHub's commit signing key verification failed."

echo "✓ GitHub commit signing key imported: $GITHUB_SIGNING_KEY_FINGERPRINT"

if run_as_target gpg --batch --list-keys "$GITHUB_EXPIRED_KEY_FINGERPRINT" >/dev/null 2>&1; then
    run_as_target gpg --batch --yes --delete-keys "$GITHUB_EXPIRED_KEY_FINGERPRINT" ||
        error "Failed to remove GitHub's expired signing key $GITHUB_EXPIRED_KEY_FINGERPRINT."
    echo "✓ GitHub's expired signing key removed: $GITHUB_EXPIRED_KEY_FINGERPRINT"
fi

# ------------------------------------------------------------
# Install Go
# ------------------------------------------------------------

GO_VERSION="$(
    curl -fsSL --proto '=https' --connect-timeout 15 --max-time 60 --retry 3 'https://go.dev/VERSION?m=text' 2>/dev/null |
        sed -n '1p' || true
)"

[[ "$GO_VERSION" =~ ^go[0-9]+\.[0-9]+(\.[0-9]+)?$ ]] ||
    error "Could not determine the latest Go version."

GO_VERSION="${GO_VERSION#go}"
GO_ARCHIVE="go${GO_VERSION}.linux-${GO_ARCH}.tar.gz"
GO_URL="https://go.dev/dl/${GO_ARCHIVE}"
GO_SIGNING_KEY_URL="https://dl.google.com/linux/linux_signing_key.pub"
GO_SIGNING_KEY_FINGERPRINT="EB4C1BFD4F042F6DDDCCEC917721F63BD38B4796"

echo "Installing Go ${GO_VERSION}..."

INSTALLED_GO_VERSION=""

if [[ -x /usr/local/go/bin/go ]]; then
    INSTALLED_GO_VERSION="$(
        /usr/local/go/bin/go version 2>&1 |
            awk '{print $3}' || true
    )"
fi

if [[ "$INSTALLED_GO_VERSION" == "go${GO_VERSION}" ]]; then
    echo "✓ Go ${GO_VERSION} already installed. Skipping download."
else
    if [[ -n "$INSTALLED_GO_VERSION" ]]; then
        echo "Updating Go ${INSTALLED_GO_VERSION} → go${GO_VERSION}..."
    else
        echo "Downloading Go ${GO_VERSION}..."
    fi

    GO_TMP_DIR="$(mktemp -d /tmp/go-install.XXXXXX)"
    TMP_CLEANUP_PATHS+=("$GO_TMP_DIR")
    GO_TMP="$GO_TMP_DIR/$GO_ARCHIVE"

    fetch "$GO_URL" "$GO_TMP" ||
        error "Failed to download Go from $GO_URL."

    # Go releases are signed with Google's Linux package signing key. The key is
    # pinned by fingerprint, so a server that swaps the archive cannot swap the key too.
    fetch "$GO_URL.asc" "$GO_TMP_DIR/$GO_ARCHIVE.asc" ||
        error "Failed to download the Go release signature from $GO_URL.asc."
    fetch "$GO_SIGNING_KEY_URL" "$GO_TMP_DIR/google-signing-key.asc" ||
        error "Failed to download Google's signing key from $GO_SIGNING_KEY_URL."
    make_pinned_keyring "$GO_TMP_DIR/google-signing-key.asc" "$GO_TMP_DIR/google-signing-key.gpg" \
        "$GO_SIGNING_KEY_FINGERPRINT" ||
        error "The key at $GO_SIGNING_KEY_URL is not Google's signing key $GO_SIGNING_KEY_FINGERPRINT."

    gpgv --keyring "$GO_TMP_DIR/google-signing-key.gpg" "$GO_TMP_DIR/$GO_ARCHIVE.asc" "$GO_TMP" >/dev/null 2>&1 ||
        error "Go release signature verification failed."

    echo "✓ Go release signature verified"

    # The archive is unpacked beside /usr/local/go and then moved into place. If
    # unpacking stops partway, for example on a full disk, the installed Go still works
    # and the next run tries again.
    GO_STAGING_DIR="$(mktemp -d /usr/local/go-install.XXXXXX)"
    TMP_CLEANUP_PATHS+=("$GO_STAGING_DIR")
    tar -C "$GO_STAGING_DIR" --no-same-owner -xzf "$GO_TMP"
    rm -rf /usr/local/go
    mv "$GO_STAGING_DIR/go" /usr/local/go
    rm -rf "$GO_STAGING_DIR" "$GO_TMP_DIR"

    test -x /usr/local/go/bin/go ||
        error "Go installation verification failed."

    echo "✓ Go ${GO_VERSION} installed"
fi

ln -sf /usr/local/go/bin/go /usr/local/bin/go
ln -sf /usr/local/go/bin/gofmt /usr/local/bin/gofmt

# ------------------------------------------------------------
# Install Node.js + npm
# ------------------------------------------------------------

echo "Installing Node.js..."

# The official checksum list is also where the latest version number is read from. It
# is GPG-signed by a Node.js releaser, whose keys come from the nodejs/release-keys
# repository on GitHub. That is a second origin, so a tampered nodejs.org alone
# cannot pass the check. Version, archive name and checksum are all read from the
# signed text that gpgv writes out.
NODE_DIST_URL="https://nodejs.org/dist/latest"
NODE_RELEASE_KEYS_URL="https://raw.githubusercontent.com/nodejs/release-keys/HEAD/gpg-only-active-keys/pubring.kbx"

NODE_VERIFY_DIR="$(mktemp -d /tmp/node-verify.XXXXXX)"
TMP_CLEANUP_PATHS+=("$NODE_VERIFY_DIR")

fetch "$NODE_DIST_URL/SHASUMS256.txt.asc" "$NODE_VERIFY_DIR/SHASUMS256.txt.asc" ||
    error "Failed to download $NODE_DIST_URL/SHASUMS256.txt.asc."
fetch "$NODE_RELEASE_KEYS_URL" "$NODE_VERIFY_DIR/release-keys.kbx" ||
    error "Failed to download the Node.js release keys from $NODE_RELEASE_KEYS_URL."

gpgv --keyring "$NODE_VERIFY_DIR/release-keys.kbx" \
    --output "$NODE_VERIFY_DIR/SHASUMS256.txt" \
    "$NODE_VERIFY_DIR/SHASUMS256.txt.asc" >/dev/null 2>&1 ||
    error "Node.js release list signature verification failed."

echo "✓ Node.js release list signature verified"

NODE_SHASUMS="$(cat "$NODE_VERIFY_DIR/SHASUMS256.txt")"

NODE_SHASUM_LINE="$(
    grep -E "  node-v[0-9]+\.[0-9]+\.[0-9]+-linux-${NODE_ARCH}\.tar\.gz$" <<< "$NODE_SHASUMS" |
        head -n 1 || true
)"

NODE_SHA256="${NODE_SHASUM_LINE%%  *}"
NODE_ARCHIVE="${NODE_SHASUM_LINE##*  }"
NODE_VERSION="$(sed -n 's/^node-\(v[0-9.]*\)-linux-.*/\1/p' <<< "$NODE_ARCHIVE")"

[[ "$NODE_SHA256" =~ ^[0-9a-f]{64}$ && "$NODE_VERSION" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] ||
    error "Could not determine the latest Node.js release from $NODE_DIST_URL/SHASUMS256.txt."

# The archive comes from the directory of this one version. The "latest" directory moves
# to the next release when it is published, which can happen between two downloads.
NODE_URL="https://nodejs.org/dist/$NODE_VERSION/$NODE_ARCHIVE"

# npm is checked too, because an npm update that was cut short can leave node without a
# working npm, and only a new install repairs that.
INSTALLED_NODE_VERSION=""
if [[ -x /usr/local/bin/node ]] && /usr/local/bin/npm --version >/dev/null 2>&1; then
    INSTALLED_NODE_VERSION="$(/usr/local/bin/node --version 2>/dev/null || true)"
fi

if [[ "$INSTALLED_NODE_VERSION" == "$NODE_VERSION" ]]; then
    echo "✓ Node.js ${NODE_VERSION} already installed. Skipping download."
else
    if [[ -n "$INSTALLED_NODE_VERSION" ]]; then
        echo "Updating Node.js ${INSTALLED_NODE_VERSION} → ${NODE_VERSION}..."
    else
        echo "Downloading Node.js ${NODE_VERSION}..."
    fi

    NODE_TMP_DIR="$(mktemp -d /tmp/node-install.XXXXXX)"
    TMP_CLEANUP_PATHS+=("$NODE_TMP_DIR")
    NODE_TMP="$NODE_TMP_DIR/$NODE_ARCHIVE"

    fetch "$NODE_URL" "$NODE_TMP" ||
        error "Failed to download Node.js from $NODE_URL."

    echo "$NODE_SHA256  $NODE_TMP" | sha256sum --check - >/dev/null 2>&1 ||
        error "Node.js ${NODE_VERSION} SHA256 checksum verification failed."

    echo "✓ Node.js release checksum verified"

    # The archive is unpacked beside the installed files first. If that stops partway,
    # for example on a full disk, the installed Node.js still works. The archive has
    # bin/, include/, lib/ and share/ under one top-level directory, which
    # --strip-components=1 drops.
    NODE_STAGING_DIR="$(mktemp -d /usr/local/node-install.XXXXXX)"
    TMP_CLEANUP_PATHS+=("$NODE_STAGING_DIR")
    tar -C "$NODE_STAGING_DIR" --strip-components=1 --no-same-owner -xzf "$NODE_TMP"
    rm -rf "$NODE_TMP_DIR"

    # The new files are merged into /usr/local, so files that only the old release has
    # would stay behind. This removes the parts that change between releases: the
    # headers, npm, and corepack, which not every release includes, with its command.
    #
    # node is removed first and put in place last. The next run reads the installed
    # version from it, so an install that stops in between is seen as missing and is
    # done again.
    rm -f /usr/local/bin/node /usr/local/bin/corepack
    rm -rf /usr/local/include/node /usr/local/lib/node_modules/npm /usr/local/lib/node_modules/corepack

    # cp -l makes hard links, so this step needs no extra disk space.
    mv "$NODE_STAGING_DIR/bin/node" "$NODE_STAGING_DIR/node"
    cp -al --remove-destination \
        "$NODE_STAGING_DIR/bin" \
        "$NODE_STAGING_DIR/include" \
        "$NODE_STAGING_DIR/lib" \
        "$NODE_STAGING_DIR/share" \
        /usr/local/
    mv "$NODE_STAGING_DIR/node" /usr/local/bin/node
    rm -rf "$NODE_STAGING_DIR"
    hash -r

    [[ "$(/usr/local/bin/node --version 2>/dev/null || true)" == "$NODE_VERSION" ]] ||
        error "Node.js installation verification failed."

    echo "✓ Node.js ${NODE_VERSION} installed"
fi

npm_version="$(npm --version)"

# ------------------------------------------------------------
# Update npm to the latest version
# ------------------------------------------------------------

# Runs npm as root for the global packages. npm keeps every package it downloads in a
# cache, which takes about 150 MB after a first run. Each run downloads only versions
# that are not installed yet, so the cache would never be used again.
NPM_CACHE_DIR="$(mktemp -d /tmp/npm-cache.XXXXXX)"
TMP_CLEANUP_PATHS+=("$NPM_CACHE_DIR")
root_npm() {
    npm --cache "$NPM_CACHE_DIR" "$@"
}

LATEST_NPM_VERSION="$(root_npm view npm version 2>/dev/null || true)"

[[ "$LATEST_NPM_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?$ ]] ||
    error "Could not determine the latest npm version."

if [[ "$npm_version" == "$LATEST_NPM_VERSION" ]]; then
    echo "✓ npm $npm_version is already the latest version. Skipping update."
else
    echo "Updating npm $npm_version → $LATEST_NPM_VERSION..."

    root_npm install --global "npm@$LATEST_NPM_VERSION"

    updated_npm_version="$(npm --version)"

    [[ "$updated_npm_version" == "$LATEST_NPM_VERSION" ]] ||
        error "npm update verification failed: expected $LATEST_NPM_VERSION, got $updated_npm_version."

    echo "✓ npm $LATEST_NPM_VERSION installed"
fi

# NODE_PATH lets require() find the modules that npm installs globally, such as
# @playwright/test, from a script in any directory.
GLOBAL_NODE_MODULES="$(root_npm root -g)"
export NODE_PATH="$GLOBAL_NODE_MODULES${NODE_PATH:+:$NODE_PATH}"

write_env_conf node.conf <<< "NODE_PATH=$GLOBAL_NODE_MODULES"

# ------------------------------------------------------------
# Install Firefox web-ext
# ------------------------------------------------------------

echo "Installing Firefox web-ext globally..."

LATEST_WEB_EXT_VERSION="$(root_npm view web-ext version 2>/dev/null || true)"
INSTALLED_WEB_EXT_VERSION=""
if command -v web-ext >/dev/null 2>&1; then
    INSTALLED_WEB_EXT_VERSION="$(web-ext --version 2>/dev/null || true)"
fi

if [[ -n "$INSTALLED_WEB_EXT_VERSION" && -n "$LATEST_WEB_EXT_VERSION" && "$INSTALLED_WEB_EXT_VERSION" == "$LATEST_WEB_EXT_VERSION" ]]; then
    echo "✓ Firefox web-ext $INSTALLED_WEB_EXT_VERSION is up to date. Skipping update."
else
    if [[ -n "$INSTALLED_WEB_EXT_VERSION" ]]; then
        echo "Updating Firefox web-ext $INSTALLED_WEB_EXT_VERSION → ${LATEST_WEB_EXT_VERSION:-latest}..."
    fi

    if [[ -n "$LATEST_WEB_EXT_VERSION" ]]; then
        root_npm install --global "web-ext@$LATEST_WEB_EXT_VERSION"
    else
        root_npm install --global web-ext
    fi

    command -v web-ext >/dev/null ||
        error "Firefox web-ext installation verification failed."

    web_ext_version="$(web-ext --version)"
    echo "✓ Firefox web-ext $web_ext_version installed globally"
fi

# ------------------------------------------------------------
# Install Playwright
# ------------------------------------------------------------

echo "Installing Playwright globally..."

LATEST_PLAYWRIGHT_VERSION="$(root_npm view @playwright/test version 2>/dev/null || true)"
INSTALLED_PLAYWRIGHT_VERSION=""
if command -v playwright >/dev/null 2>&1; then
    INSTALLED_PLAYWRIGHT_VERSION="$(playwright --version 2>/dev/null | awk '{print $2}' || true)"
fi

PLAYWRIGHT_UPDATED=0
if [[ -n "$INSTALLED_PLAYWRIGHT_VERSION" && -n "$LATEST_PLAYWRIGHT_VERSION" && "$INSTALLED_PLAYWRIGHT_VERSION" == "$LATEST_PLAYWRIGHT_VERSION" ]]; then
    echo "✓ Playwright $INSTALLED_PLAYWRIGHT_VERSION is up to date. Skipping update."
else
    if [[ -n "$INSTALLED_PLAYWRIGHT_VERSION" ]]; then
        echo "Updating Playwright $INSTALLED_PLAYWRIGHT_VERSION → ${LATEST_PLAYWRIGHT_VERSION:-latest}..."
    fi

    if [[ -n "$LATEST_PLAYWRIGHT_VERSION" ]]; then
        root_npm install --global "@playwright/test@$LATEST_PLAYWRIGHT_VERSION"
    else
        root_npm install --global @playwright/test
    fi

    command -v playwright >/dev/null ||
        error "Playwright installation verification failed."

    PLAYWRIGHT_UPDATED=1
    playwright_version="$(playwright --version)"
    echo "✓ Playwright $playwright_version installed globally"
fi

# The dry run exits with an error when a system package is missing. install-deps
# refreshes the APT package lists before it installs anything, which a run that has
# nothing to install does not need.
if playwright install-deps --dry-run >/dev/null 2>&1; then
    echo "✓ Playwright system dependencies already installed. Skipping."
else
    echo "Installing Playwright system dependencies..."
    playwright install-deps
fi

# Playwright adds the file INSTALLATION_COMPLETE to a browser's directory when the
# download has finished, so a directory without it has to be downloaded again.
PLAYWRIGHT_LOCATIONS_COUNT=0
PLAYWRIGHT_BROWSERS_MISSING=0
while IFS= read -r browser_dir; do
    [[ -z "$browser_dir" ]] && continue
    ((PLAYWRIGHT_LOCATIONS_COUNT++)) || true
    if [[ ! -f "$browser_dir/INSTALLATION_COMPLETE" ]]; then
        PLAYWRIGHT_BROWSERS_MISSING=1
        break
    fi
done < <(run_as_target playwright install --dry-run 2>/dev/null | sed -n 's/^ *Install location: *//p')

if (( PLAYWRIGHT_LOCATIONS_COUNT > 0 && PLAYWRIGHT_UPDATED == 0 && PLAYWRIGHT_BROWSERS_MISSING == 0 )); then
    echo "✓ Playwright browser binaries already installed for user '$TARGET_USER'. Skipping."
else
    echo "Installing Playwright browser binaries for user '$TARGET_USER'..."
    run_as_target playwright install
    chown -R "$TARGET_USER:$TARGET_GROUP" "$TARGET_HOME/.cache/ms-playwright" 2>/dev/null || true
fi

# ------------------------------------------------------------
# Empty the APT package cache
# ------------------------------------------------------------

# apt-get keeps every package file it downloads in /var/cache/apt/archives. The cache
# is emptied after the last APT install of the script, so that the Claude Code and
# Playwright dependency downloads are deleted along with the rest.
apt-get clean

echo "✓ APT package cache emptied"

# ------------------------------------------------------------
# Configure permanent environment variables for the target user
# ------------------------------------------------------------

run_as_target bash -euo pipefail -s -- "$TARGET_SHELL" <<'TARGET_USER_SCRIPT' ||
target_shell="$1"

target_files=("$HOME/.profile" "$HOME/.bashrc")
[[ -f "$HOME/.bash_profile" ]] && target_files+=("$HOME/.bash_profile")
[[ -f "$HOME/.bash_login" ]] && target_files+=("$HOME/.bash_login")
if [[ "$target_shell" == *"zsh"* || -f "$HOME/.zshenv" ]]; then
    target_files+=("$HOME/.zshenv")
fi

for startup_file in "${target_files[@]}"; do
    touch "$startup_file"

    # The new version is written to a file beside the old one and then renamed over it,
    # so the startup file is never half written. A startup file is often a symlink into
    # a dotfiles repository; realpath makes the rename replace the link's target and not
    # the link. cp -p gives the new file the permissions of the old one.
    startup_file="$(realpath "$startup_file")"
    new_file="$(mktemp "$startup_file.XXXXXX")"
    trap 'rm -f "$new_file"' EXIT
    cp -p "$startup_file" "$new_file"

    {
        # Prints the file without its dev-env block. Lines after a start marker are kept
        # aside until the end marker arrives, and then dropped. If there is no end
        # marker, they are printed after all, because they can include lines that the
        # user added.
        awk '
            $0 == "# >>> dev-env >>>" { printf "%s", block; block = $0 ORS; in_block = 1; next }
            ! in_block { print; next }
            { block = block $0 ORS }
            $0 == "# <<< dev-env <<<" { block = ""; in_block = 0 }
            END { printf "%s", block }
        ' "$startup_file"

        cat <<'EOF'
# >>> dev-env >>>
# setup.sh from dev-env maintains this block. It loads the environment files that
# setup.sh writes to ~/.config/environment.d, which a shell does not read on its own.
# Other files there are left to systemd: a value that systemd accepts, such as one with
# a space, can be a command to a shell.
if [ -d "$HOME/.config/environment.d" ]; then
    for dev_env_file in android java local-bin node; do
        dev_env_file="$HOME/.config/environment.d/$dev_env_file.conf"
        [ -r "$dev_env_file" ] && . "$dev_env_file"
    done
    unset dev_env_file
    export ANDROID_HOME JAVA_HOME NODE_PATH PATH

    # Reloading prepends PATH entries again; keep only the first occurrence of each
    dev_env_path=
    dev_env_rest="$PATH:"
    while [ -n "$dev_env_rest" ]; do
        dev_env_dir="${dev_env_rest%%:*}"
        dev_env_rest="${dev_env_rest#*:}"
        case ":$dev_env_path:" in
            *":$dev_env_dir:"*) ;;
            *) [ -n "$dev_env_dir" ] && dev_env_path="${dev_env_path:+$dev_env_path:}$dev_env_dir" ;;
        esac
    done
    PATH="$dev_env_path"
    unset dev_env_path dev_env_rest dev_env_dir
fi
# <<< dev-env <<<
EOF
    } > "$new_file"

    mv "$new_file" "$startup_file"

    if [[ "$(grep -cx "# >>> dev-env >>>" "$startup_file")" -gt 1 ]]; then
        echo "⚠ $startup_file has a '# >>> dev-env >>>' line without a matching '# <<< dev-env <<<' line; check that part of the file by hand" >&2
    fi
done
TARGET_USER_SCRIPT
    error "Failed to update the shell startup files."

echo "✓ Permanent environment variables configured"

# ------------------------------------------------------------
# Final verification
# ------------------------------------------------------------

echo
echo "================================"
echo "Verifying installations..."
echo "================================"

echo
echo "Timezone:"
if [[ -d /run/systemd/system ]] && command -v timedatectl >/dev/null 2>&1; then
    timedatectl show --property=Timezone --value
else
    cat /etc/timezone 2>/dev/null || readlink /etc/localtime
fi

echo
echo "KVM (Android emulator acceleration):"
if [[ -z "$ANDROID_EMULATOR" ]]; then
    echo "✓ KVM not needed without the Android Emulator"
elif [[ "$KVM_STATUS" == "accessible" ]] &&
    run_as_target "$ANDROID_EMULATOR" -accel-check >/dev/null 2>&1; then
    echo "✓ KVM verified (Android emulator -accel-check passed)"
elif [[ "$KVM_STATUS" == "accessible" ]]; then
    echo "⚠ /dev/kvm is accessible but Android emulator -accel-check failed; run '$ANDROID_EMULATOR -accel-check' for details"
else
    echo "⚠ KVM unavailable; the Android emulator will run without acceleration"
fi

echo
echo "GPU acceleration:"
# Query OpenGL headlessly as the target user, so the result reflects their render/video
# group access
GPU_INFO="$(run_as_target env -u DISPLAY -u WAYLAND_DISPLAY eglinfo -B -p surfaceless 2>/dev/null)" || true
GPU_RENDERER="$(awk -F': ' '/OpenGL (core profile |ES profile )?renderer/ { print $2; exit }' <<< "$GPU_INFO")"
if [[ -z "$GPU_RENDERER" ]]; then
    echo "⚠ GPU renderer could not be queried; the Android emulator may fall back to software rendering"
elif [[ "$GPU_RENDERER" =~ llvmpipe|softpipe|swrast ]]; then
    echo "$GPU_RENDERER"
    echo "⚠ GPU acceleration unavailable (software rendering); check that $TARGET_USER is in the render/video groups (log out or restart Linux after adding), and on ChromeOS enable chrome://flags/#crostini-gpu-support and fully restart Linux"
else
    echo "$GPU_RENDERER"
    echo "✓ GPU acceleration verified"
fi

echo
echo "Android SDK:"

test -d "$ANDROID_HOME" ||
    error "Android SDK directory not found."

test -d "$ANDROID_HOME/platforms/$ANDROID_PLATFORM_VERSION" ||
    error "Android SDK platform $ANDROID_PLATFORM_VERSION not found."

test -x "$ANDROID_HOME/build-tools/$ANDROID_BUILD_TOOLS_VERSION/aapt" ||
    error "Android SDK build-tools $ANDROID_BUILD_TOOLS_VERSION not found."

test -x "$ANDROID_CLI" ||
    error "Android CLI binary not found."

android_version="$(
    run_as_target "$ANDROID_CLI" --version
)"

adb_version="$(
    run_as_target "$ADB" version
)"

fastboot_version="$(
    run_as_target "$FASTBOOT" --version
)"

echo "Android CLI: $android_version"
echo "$adb_version"
echo "$fastboot_version"

echo "✓ Android CLI verified"
echo "✓ ADB verified"
echo "✓ fastboot verified"

if [[ -n "$ANDROID_EMULATOR" ]]; then
    emulator_version="$(run_as_target "$ANDROID_EMULATOR" -version)"
    echo "${emulator_version%%$'\n'*}"
    echo "✓ Android Emulator verified"
fi

echo "✓ Android SDK platform $ANDROID_PLATFORM_VERSION verified"
echo "✓ Android SDK build-tools $ANDROID_BUILD_TOOLS_VERSION verified"

echo
echo "Antigravity CLI:"
test -x "$ANTIGRAVITY_CLI" ||
    error "Antigravity CLI binary not found."

antigravity_ver="$(
    run_as_target "$ANTIGRAVITY_CLI" --version
)"

echo "$antigravity_ver"
echo "✓ Antigravity CLI verified"

echo
echo "Claude Code:"
test -x "$CLAUDE_CLI" ||
    error "Claude Code binary not found."

claude_ver="$(
    run_as_target "$CLAUDE_CLI" --version
)"

echo "$claude_ver"
echo "✓ Claude Code verified"

echo
echo "Firefox web-ext:"
command -v web-ext >/dev/null ||
    error "Firefox web-ext is not available."
web-ext --version
echo "✓ Firefox web-ext verified globally"

echo
echo "Git:"
command -v git >/dev/null 2>&1 ||
    error "Git is not available."

git_version="$(git --version)"
echo "$git_version"
echo "✓ Git verified"

echo
echo "Go:"
command -v go >/dev/null 2>&1 ||
    error "Go binary not found."
command -v gofmt >/dev/null 2>&1 ||
    error "gofmt binary not found."

go_version="$(go version 2>&1)"
echo "$go_version"
echo "gofmt: verified"
echo "✓ Go verified"

echo
echo "HMJ Agent:"
test -x "$HMJ_CLI" ||
    error "HMJ Agent binary not found."

run_as_target "$HMJ_CLI" --version
echo "✓ HMJ Agent verified"

echo
echo "Node.js:"
node --version
npm --version
echo "✓ Node.js verified"
echo "✓ npm verified"

echo
echo "OpenJDK:"
[[ -n "${JAVA_HOME:-}" && -d "$JAVA_HOME" ]] ||
    error "OpenJDK installation directory not found."

java -version 2>&1
javac -version 2>&1
echo "✓ OpenJDK verified"

echo
echo "Playwright:"
command -v playwright >/dev/null ||
    error "Playwright is not available."
playwright --version
echo "✓ Playwright verified globally"

echo
echo "=========================================="
echo "✓ All installations verified successfully"
echo "=========================================="
} </dev/null
