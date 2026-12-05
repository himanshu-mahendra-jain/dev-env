# Development Environment

An automated, idempotent bootstrap script for provisioning a developer workstation and AI agent harness on Debian, Ubuntu, and Debian-based Linux distributions.

Designed for modern Linux environments running **Debian, Ubuntu, or derivatives**, including **ChromeOS (Crostini)** and **Android pKVM (Android Virtualization Framework)**.

Supports both **`amd64` (x86_64)** and **`arm64` (aarch64)** architectures.

---

## Quick Start

```bash
git clone <repo-url>
cd dev-env
chmod +x setup.sh
./setup.sh
```

> **Note**: The script requires root privileges to configure APT packages and system symlinks. If executed as a standard user, it will automatically prompt for `sudo`. User-space runtimes and caches are cleanly installed under the target user's home directory (`$HOME`).

---

## What's Included

| Component | Description | Installation Source |
|---|---|---|
| **Android SDK & CLI** | Android CLI, Platform-Tools (`adb`, `fastboot`), Build-Tools (`aapt`), Latest Platform, Android Emulator (no system images or virtual devices; `android emulator create <profile>` downloads the image it needs) | Google Android CLI installer |
| **Antigravity CLI** | Google Antigravity CLI (`agy`), updated with `agy update` on every run | Official Google installer |
| **Base Build & System Tools** | `acl` (`setfacl`, for immediate `/dev/kvm` and `/dev/dri` access), `android-sdk-platform-tools-common` (udev device rules for non-root `adb`/`fastboot`), `build-essential`, `ca-certificates`, `curl`, `gpg`, `gpg-agent` (used by `gpg` to import GitHub's commit signing key), `gpgv` (release signature checks), `libnss3` (required by the Android Emulator to start), `mesa-utils` (`eglinfo`, to check GPU acceleration), `unzip`, `zip` | APT repository |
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

- **100% Idempotent**: Safe to run repeatedly. It skips existing components that match the latest version, updates tools that have newer releases available, and maintains existing user settings.
- **Multi-Architecture**: Automatically detects CPU architecture (`amd64` vs `arm64`) and selects architecture-specific binaries for Go and the Android SDK.
- **Privilege Separation**: System-level packages and `/usr/local/bin` symlinks are configured with root privileges, while user configs, Android SDK, and agent environments are installed directly under the invoking user (`$TARGET_HOME`) with proper ownership (`chown`).
- **Modern Environment Integration**:
  - Sets up systemd user environment generators in `~/.config/environment.d/` (`android.conf`, `java.conf`, `local-bin.conf`, `node.conf`).
  - Loads environment configurations dynamically across login and interactive shells (`~/.profile`, `~/.bashrc`, and `~/.zshenv` for Zsh users) through a block between idempotent delimiters. The block reloads in every shell, so PATH survives Debian's `/etc/profile` resetting it in login shells, and drops duplicate PATH entries.
  - Prioritizes security and privilege separation: system-wide toolchains (`go`, `gofmt`) are linked into `/usr/local/bin`, and OpenJDK and Claude Code are APT packages (`/usr/bin/java`, `/usr/bin/claude`), while user-space binaries (`android`, `adb`, `fastboot`, `emulator`, `agy`, `hmj`) remain securely scoped to the user's home and PATH without exposing user-owned binaries to root.
- **System Cleanup**: Removes `vim` if installed (the minimal `vi` from `vim-tiny` is kept), then runs `apt-get autoremove -y` on every run to clear leftover dependencies (e.g. `vim-runtime`, `libsodium23`), including ones left by earlier removals. Note that `autoremove` also removes any other packages APT considers no longer needed; keep one with `sudo apt-mark manual <package>`.
- **GPU Device Access**: Adds the target user to the `render` and `video` groups (when they exist) so GPU-accelerated tools can open `/dev/dri` in sessions without a logind seat, such as ChromeOS Linux, SSH or CI. The current session gets access right away via ACLs; new groups take effect after logging out or fully shutting down the Linux VM.
- **KVM for the Android Emulator**: When hardware virtualization and `/dev/kvm` are available (including nested KVM on ChromeOS Linux), adds the target user to the `kvm` group, grants the current session access via an ACL, and verifies that `/dev/kvm` opens read/write. KVM is used only for Android emulator acceleration, so when it is missing or cannot be opened (e.g. VMs or platforms without nested virtualization) setup continues with a warning and the emulator runs without acceleration.
- **Integrity Verification**: Go archives are checked against their GPG signature, made with Google's Linux package signing key, which is pinned by fingerprint. The Node.js checksum list is GPG-signed by a Node.js releaser; the releaser keys come from the [nodejs/release-keys](https://github.com/nodejs/release-keys) repository on GitHub, so a second origin vouches for them rather than a pinned fingerprint. Claude Code comes from Anthropic's APT repository, which APT checks on every install and update against Anthropic's release signing key, pinned by fingerprint in `/etc/apt/keyrings/claude-code.gpg`. A native Claude Code install (`~/.local/bin/claude` linked into `~/.local/share/claude`) would shadow the package and update itself outside APT, so it is removed; settings in `~/.claude` are kept. OpenJDK comes from the distribution's own APT repository, which APT checks against the archive signing key. The Android CLI, Antigravity CLI and HMJ Agent installers do their own checks (or none) and run as published.
- **GitHub Commit Signing Key**: Imports GitHub's current `web-flow` key into the target user's GPG keyring, pinned by fingerprint, and removes the predecessor that expired in 2024 if an earlier import added it, so `git log --show-signature` and `git verify-commit` can check commits GitHub made, such as merged pull requests.
- **Comprehensive Verification Suite**: Runs end-to-end execution checks on all installed compilers, SDKs, and CLI tools at the conclusion of the setup.

---

## System Requirements

- **Operating System**: Debian, Ubuntu, or any compatible Debian-based distribution (including ChromeOS Crostini `penguin` and Android pKVM Linux Terminal).
- **Architecture**: `amd64` (x86_64) or `arm64` (aarch64).
- **Disk Space**: Minimum **8 GB** available on `/` (required for Android SDK components, the Android Emulator, JDK, and toolchains). Emulator system images and virtual devices are not installed by the script; budget roughly 4 GB per system image and 3–9 GB per virtual device on top.
- **Privileges**: Root access or `sudo` capability.
- **GPU Acceleration on ChromeOS** (optional, used by the Android Emulator): enable `chrome://flags/#crostini-gpu-support`, then fully restart Linux (right-click Terminal → *Shut down Linux*, or restart the Chromebook). On containerless Linux (Baguette), if `/dev/dri` is still missing, start the VM with the GPU from crosh (`Ctrl+Alt+T`): `vmc list`, `vmc stop <vm-name>`, then `vmc start --enable-gpu --vm-type BAGUETTE <vm-name>`. Check with `eglinfo -B -p surfaceless`; an `llvmpipe` renderer means software rendering.

---

## Verification

The script automatically validates all installations before completing. You can also manually verify key components:

```bash
adb version && fastboot --version
agy --version
android --version
emulator -version && emulator -accel-check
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

## License

This project is licensed under the [MIT License](LICENSE).
