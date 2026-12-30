# Sly's Script Repository

Welcome to Sly's Script Repository! This collection is dedicated to sharing my favorite scripts for both Windows and Linux platforms. It includes a wide range of tools and utilities designed to enhance productivity and automate routine tasks.

## Included Languages and Technologies
- AutoHotkey
- Batch
- PowerShell
- Python 3
- Shell / Bash
- Visual Basic / VBS
- Windows Registry
- XML

### Supported Operating Systems
Each installer below lists the systems it supports. Most use apt, so they run on Debian, Ubuntu and their derivatives.

### Purpose of This Repository
The goals behind creating and maintaining this repository are:
1. To share my collection of custom scripts with the wider community.
2. To provide a publicly available resource that others might find helpful.
3. To inspire improvements and new ways of thinking about coding tasks, enhancing the efficiency and functionality of the scripts.
4. To offer a centralized location for users to quickly find and utilize the scripts they need.

## Featured Scripts and Installations

### Linux Build Menu
A menu that runs several of the installers below: 7-Zip, CMake/Ninja/Meson/Go, ImageMagick, FFmpeg, GParted, the Bash function picker and the offline package downloader, plus switching APT to US mirrors.
```bash
bash <(curl -fsSL https://build-menu.optimizethis.net)
```

### Install [Arch Linux](https://archlinux.org/) with GNOME
Installs Arch Linux, the GNOME desktop and the graphics driver from the Arch USB stick. The first restart opens the GNOME login screen.
- **Before you start:** it erases one whole disk, which you choose and confirm. It needs a 64-bit UEFI computer and an internet connection. The [guide](Bash/arch-linux/install-arch-os/INSTALL.md) covers Wi-Fi and what to do if something goes wrong.
```bash
curl -fsSLo arch.sh https://arch.optimizethis.net && bash arch.sh
```

### Install [GCC](https://ftp.gnu.org/gnu/gcc/?C=M;O=D) Latest Version
Builds the newest stable GCC from its signed GNU release, tuned for the PC it runs on. Needs Python 3.9 or newer and asks for `sudo` when a step requires it.
- **Supported OS:** Debian, Ubuntu, Fedora, RHEL and its rebuilds, openSUSE, Arch Linux and their derivatives.
```bash
curl -LSso install_gcc.py https://gcc.optimizethis.net
python3 install_gcc.py
# or to choose the release series
python3 install_gcc.py --major 15
```

### Install Latest [Clang](https://github.com/llvm/llvm-project) Release
Builds the latest LLVM Clang release from source. Run it as your normal user; it asks for `sudo` when it installs packages. `--list` shows the releases and `-v` picks one.
- **Supported OS:** Debian, Ubuntu and their derivatives.
```bash
curl -LSso build-clang.sh https://build-clang.optimizethis.net
bash build-clang.sh
```

### Install Latest [7-Zip](https://7-zip.org/) Version
Installs the newest official 7-Zip release as `/usr/local/bin/7z`. `--beta` prefers a beta release.
- **Supported OS:** Debian, Ubuntu, Fedora, RHEL and its rebuilds, Arch Linux, openSUSE and macOS.
```bash
curl -LSso 7zip-installer.sh https://raw.githubusercontent.com/slyfox1186/script-repo/main/Bash/installer-scripts/slyfox1186-scripts/7zip-installer.sh
bash 7zip-installer.sh
```

### Install [ImageMagick 7](https://github.com/imagemagick/imagemagick)
Builds the latest ImageMagick release and its delegate libraries from source, tuned for the PC it runs on.
- **Supported OS:** Debian 12/13 and Ubuntu 22.04/24.04/26.04 (x86_64).
```bash
git clone https://github.com/slyfox1186/imagemagick-build-script.git
cd imagemagick-build-script || exit 1
python3 build-magick.py --build
```

### Compile [FFmpeg](https://ffmpeg.org/) from Source
Compile the latest FFmpeg updates and optionally include the CUDA SDK Toolkit for hardware acceleration.
- **With GPL and non-free libraries.**
- **Supported OS:** Debian 12 and 13, Ubuntu 22.04, 24.04 and 26.04.
```bash
git clone https://github.com/slyfox1186/ffmpeg-build-script.git
cd ffmpeg-build-script || exit 1
python3 build-ffmpeg.py --build --enable-gpl-and-non-free --latest
```

### Install [OpenSSL](https://openssl-library.org/source/) Latest Version
Builds any OpenSSL release from 3.0.0 onward, tuned for the PC it runs on.
- **Supported OS:** Debian, Ubuntu, Linux Mint, Fedora, RHEL and its rebuilds, Arch Linux, CachyOS and openSUSE.
```bash
curl -LSso build-openssl.sh https://ossl.optimizethis.net
bash build-openssl.sh
# or to set the version
bash build-openssl.sh -v 3.5.10
```

### Install Essential Build Tools: [CMake](https://gitlab.kitware.com/cmake/cmake), [Ninja](https://github.com/ninja-build/ninja), [Meson](https://github.com/mesonbuild/meson), and [Golang](https://go.dev/dl/)
Installs or updates all four to their latest releases, checking each download against its published checksum or signature. `--check` shows what is out of date and `--uninstall` removes them again.
- **Supported OS:** Debian, Ubuntu and their derivatives.
```bash
curl -LSso build-tools.sh https://build-tools.optimizethis.net
sudo bash build-tools.sh
```

### Install [Aria2](https://github.com/aria2/aria2) with Enhanced Configurations
Builds the newest aria2 release from source with security hardening and raises its per-server connection limit from 16 to 128, so `aria2c -x 128` can open up to 128 connections to one server.
- **Supported OS:** Debian, Ubuntu and their derivatives.
```bash
bash <(curl -fsSL https://aria2.optimizethis.net)
```

### Add Ready-Made Bash Functions
Pick from 13 categories of about 180 Bash functions, such as archives, file search, disk usage, networking and FFmpeg shortcuts. It adds only the categories you choose, backs up your files first and leaves the rest of your setup alone. Afterwards, `funcs WORD` finds a function by name or purpose, and `--remove` undoes the install.
- **Supported OS:** Debian, Ubuntu and Arch Linux. Other systems get every category except package management.
```bash
bash <(curl -fsSL https://user-scripts.optimizethis.net)
```

### Install Adobe's [Source Fonts](https://github.com/adobe-fonts/)
Installs Source Sans 3, Source Serif 4 and the coding font Source Code Pro from Adobe's releases. Most distributions do not package all three. They go into your account without `sudo`; add `--system` for every user, or `--remove` to take them out.
- **Supported OS:** Any Linux desktop with curl, tar and fontconfig.
```bash
bash <(curl -fsSL https://adobe-fonts.optimizethis.net)
```

### Install Packages on a Machine Without Internet
Downloads packages and every dependency an offline machine is missing, using that machine's own package list, so `apt` installs them there without a network. Run it on a machine with the same release as the offline one.
- **Supported OS:** Debian, Ubuntu and their derivatives.
```bash
# 1. On the offline machine, copy its package list to a USB drive
cp /var/lib/dpkg/status /media/usb/
# 2. On a machine with internet, download what the offline machine needs
bash <(curl -fsSL https://download.optimizethis.net) --status /media/usb/status -o /media/usb/debs vlc
# 3. Back on the offline machine
cd /media/usb/debs && sudo apt install ./*.deb
```

### Build the Latest [WSL2](https://github.com/microsoft/WSL2-Linux-Kernel) Kernel
Builds Microsoft's newest WSL2 kernel from source, with CAN bus support added, and produces the kernel image and modules file that `.wslconfig` points to. Run it as your normal user; it uses `sudo` only to install build packages. The [project page](https://github.com/slyfox1186/wsl2-kernel-build-script) shows how to switch WSL to the new kernel.
- **Supported OS:** Ubuntu or Debian in WSL2 on x86_64, with 20 GB free.
```bash
git clone https://github.com/slyfox1186/wsl2-kernel-build-script.git
cd wsl2-kernel-build-script || exit 1
bash build-kernel.sh
```

### Install GParted with Full File System Support
Installs GParted and every file system tool it can use (btrfs, exFAT, F2FS, NTFS, XFS, LUKS, LVM and more) that your release offers, skipping any it lacks. `--list` previews the result.
- **Supported OS:** Debian, Ubuntu and their derivatives.
```bash
bash <(curl -fsSL https://gparted.optimizethis.net)
```

## Contributing
Contributions are always welcome! Whether it's adding new scripts, improving existing ones, or reporting issues, your feedback helps make this repository more valuable for everyone.

Thank you for exploring Sly's Script Repository. Happy scripting!

---

For more information and updates, follow me on [GitHub](https://github.com/slyfox1186).
