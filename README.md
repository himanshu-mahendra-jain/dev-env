# Development Environment

A setup script that turns a Debian, Ubuntu or other Debian-based Linux install into a developer workstation with AI coding agents. It is idempotent: run it again at any time to update what it installed.

It runs on **Debian, Ubuntu, or derivatives**, including **ChromeOS (Crostini)** and **Android pKVM (Android Virtualization Framework)**.

It supports the **`amd64` (x86_64)** and **`arm64` (aarch64)** architectures.

---

## Quick Start

```bash
git clone <repo-url>
cd dev-env
./setup.sh
```

> **Note**: The script needs root privileges to install APT packages and create system symlinks. When a standard user runs it, it restarts itself with `sudo`. Runtimes and caches that belong to the user are installed under the target user's home directory (`$HOME`).

---

## What's Included

| Component | Description | Installation Source |
|---|---|---|
| **Android SDK & CLI** | Android CLI, Platform-Tools (`adb`, `fastboot`), Build-Tools (`aapt`), Latest Platform, Android Emulator (no system images or virtual devices; `android emulator create <profile>` downloads the image it needs). On `arm64`, `adb` and `fastboot` come from APT and the emulator is not installed | Google Android CLI installer |
| **Antigravity CLI** | Google Antigravity CLI (`agy`), updated with `agy update` on every run | Official Google installer |
| **Base Build & System Tools** | `acl` (`setfacl`, for immediate `/dev/kvm` and `/dev/dri` access), `android-sdk-platform-tools-common` (udev rules that let the `plugdev` group use Android devices on USB), `build-essential`, `ca-certificates`, `curl`, `gpg`, `gpg-agent` (used by `gpg` to import GitHub's commit signing key), `gpgv` (release signature checks), `libnss3`, `libpulse0` and `libxkbfile1` (required by the Android Emulator to start), `mesa-utils` (`eglinfo`, to check GPU acceleration), `unzip`, `zip` | APT repository |
| **Claude Code** | Anthropic's agentic coding CLI (`claude`, in `/usr/bin`), updated by `apt-get upgrade` | Anthropic's signed APT repository (`latest` channel) |
| **Firefox web-ext** | Mozilla WebExtension CLI | Global npm package |
| **Git** | Distributed version control system | APT repository |
| **Go** | Latest stable Go compiler & tooling (`go`, `gofmt`) | Official precompiled binary (`go.dev/dl`) with GPG signature verification |
| **HMJ Agent** | Terminal coding agent (`hmj`), installed and updated on every run | [hmj-agent](https://github.com/himanshu-mahendra-jain/hmj-agent) release installer |
| **Node.js & npm** | Latest Node.js runtime & npm package manager | Official precompiled tarball (`nodejs.org/dist`) with GPG-signed SHA-256 verification |
| **OpenJDK** | OpenJDK 25 LTS, headless (`javac`, `java`, in `/usr/bin`), with `JAVA_HOME` set to `/usr/lib/jvm/java-25-openjdk-<arch>`, updated by `apt-get upgrade` | APT repository (`openjdk-25-jdk-headless`) |
| **Playwright** | End-to-end testing framework with Chromium, Firefox & WebKit browser engines | Global npm package (`@playwright/test`) |

---

## Features & Architecture

- **Idempotent**: Safe to run repeatedly. Each run skips components that are already at the latest version, updates the ones that have a newer release, and keeps existing user settings. A package you put on hold with `apt-mark hold` keeps its version. Older Android platforms and Build-Tools stay installed, because a project can need them; delete one with `android sdk remove <package>`, such as `platforms/android-<version>`.
- **Multi-Architecture**: Detects the CPU architecture (`amd64` or `arm64`) and selects the matching Android CLI, Go and Node.js downloads. On any other architecture, setup stops before it changes anything. Google builds the Linux versions of `adb`, `fastboot`, the emulator and the Build-Tools programs (`aapt`, `aapt2`, `zipalign`) for x86-64 only. On `arm64`, setup therefore installs `adb` and `fastboot` from APT and leaves the emulator out; Build-Tools is installed, but those three programs do not run there.
- **Privilege Separation**: Root installs the system packages and the `/usr/local/bin` symlinks. User configs, the Android SDK, and the `agy` and `hmj` CLIs are installed in the invoking user's home (`$TARGET_HOME`) and owned by that user (`chown`).
- **Environment Variables and PATH**:
  - Writes `KEY=VALUE` environment files to `~/.config/environment.d/` (`android.conf`, `java.conf`, `local-bin.conf`, `node.conf`), the directory systemd reads for the user session.
  - Loads those four files, and no others in that directory, in login and interactive shells through a block it adds to `~/.profile`, `~/.bashrc`, and `~/.zshenv` for Zsh users. Marker lines around the block let a later run replace it. The block reloads in every shell, so PATH survives Debian's `/etc/profile` resetting it in login shells, and it drops duplicate PATH entries.
  - Keeps user-owned binaries off root's PATH: system-wide toolchains (`go`, `gofmt`) are linked into `/usr/local/bin`, and OpenJDK and Claude Code are APT packages (`/usr/bin/java`, `/usr/bin/claude`), while user binaries (`android`, `adb`, `fastboot`, `emulator`, `agy`, `hmj`) stay in the user's home and on the user's PATH only.
- **Timezone**: Sets the system timezone to `Asia/Kolkata`.
- **System Cleanup**: Removes `vim` if it is installed and not on hold (the minimal `vi` from `vim-tiny` is kept), then runs `apt-get autoremove -y` on every run to clear leftover dependencies (e.g. `vim-runtime`, `libsodium23`), including ones left by earlier removals. After the last install, `apt-get clean` deletes the package files APT downloaded. A JDK that an earlier version of `setup.sh` unpacked to `/usr/local/jdk-<version>` is removed, because it would hide the APT one. `autoremove` also removes any other package APT considers unneeded; keep one with `sudo apt-mark manual <package>`.
- **GPU and USB Device Access**: Adds the target user to the `render`, `video` and `plugdev` groups (when they exist), so GPU-accelerated tools can open `/dev/dri` and `adb` and `fastboot` can reach Android devices on USB in sessions without a logind seat, such as ChromeOS Linux, SSH or CI. The current session gets access to the GPU right away via ACLs; new groups take effect after logging out or fully shutting down the Linux VM.
- **KVM for the Android Emulator**: When hardware virtualization and `/dev/kvm` are available (including nested KVM on ChromeOS Linux), adds the target user to the `kvm` group, grants the current session access via an ACL, and verifies that `/dev/kvm` opens read/write. KVM is used only for Android emulator acceleration, so when it is missing or cannot be opened (e.g. VMs or platforms without nested virtualization) setup continues with a warning and the emulator runs without acceleration.
- **Integrity Verification**: Go archives are checked against their GPG signature, made with Google's Linux package signing key, which is pinned by fingerprint. The Node.js checksum list is GPG-signed by a Node.js releaser; the releaser keys come from the [nodejs/release-keys](https://github.com/nodejs/release-keys) repository on GitHub, so a second origin vouches for them rather than a pinned fingerprint. Claude Code comes from Anthropic's APT repository, which APT checks on every install and update against Anthropic's release signing key, pinned by fingerprint in `/etc/apt/keyrings/claude-code.gpg`. A native Claude Code install (`~/.local/bin/claude` linked into `~/.local/share/claude`) would shadow the package and update itself outside APT, so it is removed; settings in `~/.claude` are kept. OpenJDK comes from the distribution's own APT repository, which APT checks against the archive signing key. The Android CLI, Antigravity CLI and HMJ Agent installers do their own checks (or none) and run as published.
- **GitHub Commit Signing Key**: Imports GitHub's current `web-flow` key into the target user's GPG keyring, pinned by fingerprint, and removes the predecessor that expired in 2024 if an earlier import added it, so `git log --show-signature` and `git verify-commit` can check commits GitHub made, such as merged pull requests.
- **Final Verification**: At the end of a run, setup executes each installed compiler, SDK and CLI tool to check that it works.

---

## System Requirements

- **Operating System**: Debian, Ubuntu, or any compatible Debian-based distribution (including ChromeOS Crostini `penguin` and Android pKVM Linux Terminal) that has `openjdk-25-jdk-headless` in its APT repositories. Setup checks this before it upgrades the system or installs any of the tools.
- **Architecture**: `amd64` (x86_64) or `arm64` (aarch64).
- **Disk Space**: At least **8 GB** free for the first run: 4 GB on `/` for system packages and toolchains, and 4 GB in the home directory for the Android SDK and the Playwright browsers. Later runs need 3 GB: 1 GB on `/` and 2 GB in the home directory. The script does not install emulator system images or virtual devices; budget roughly 4 GB per system image and 3–9 GB per virtual device on top.
- **Privileges**: Root access or `sudo`.
- **GPU Acceleration on ChromeOS** (optional, used by the Android Emulator): enable `chrome://flags/#crostini-gpu-support`, then fully restart Linux (right-click Terminal → *Shut down Linux*, or restart the Chromebook). On containerless Linux (Baguette), if `/dev/dri` is still missing, start the VM with the GPU from crosh (`Ctrl+Alt+T`): `vmc list`, `vmc stop <vm-name>`, then `vmc start --enable-gpu --vm-type BAGUETTE <vm-name>`. Check with `eglinfo -B -p surfaceless`; an `llvmpipe` renderer means software rendering.

---

## Verification

The script checks every installation before it finishes. To check the main components yourself:

```bash
adb version && fastboot --version
agy --version
android --version
emulator -version && emulator -accel-check   # not installed on arm64
claude --version
eglinfo -B -p surfaceless | grep 'OpenGL core profile renderer'   # llvmpipe = no GPU acceleration
git --version
go version
hmj --version
java -version && javac -version
node --version && npm --version
playwright --version
web-ext --version
```

---

## Tests

`tests/setup-script-test.sh <image>` runs `setup.sh` twice in a new Docker container of a Debian or Ubuntu image, such as `debian:stable`, and checks the result: both runs finish, each tool starts in a login shell of the user, every Playwright browser opens a page, and the second run leaves the shell startup files unchanged. It needs Docker and about 10 GB of free disk space.

A GitHub Actions workflow runs the test on every pull request and once a week, on Debian stable and two Ubuntu LTS releases on `amd64` and on Debian stable on `arm64`. It also lints the scripts with shellcheck.

---

## License

This project is licensed under the [MIT License](LICENSE).
