# Install Arch Linux with GNOME

One script installs Arch Linux, the GNOME desktop and the graphics driver, and the first restart opens the GNOME login screen. Keep this page open on your phone while you install.

**The installer erases one whole disk. Copy anything you want to keep to another disk first.** Your other disks are left alone.

You need a 64-bit UEFI computer, an unused disk of 25GB or more, an internet connection, and a USB stick with the [Arch Linux ISO](https://archlinux.org/download/). Turn Secure Boot off in the firmware settings, because the Arch USB stick does not start with it on.

## 1. Start from the USB stick

Restart the computer, open its boot menu (often F8, F11 or F12) and choose the USB stick's **UEFI** entry. Wait for the `root@archiso ~ #` prompt. These two are optional:

```bash
setfont ter-132b      # bigger text
loadkeys de           # your keyboard layout, if it is not US
```

## 2. Connect to the internet

A network cable works by itself. For Wi-Fi, use your own network's name and type its password when asked:

```bash
iwctl device list
iwctl station wlan0 connect "My Network"
```

The first command shows your Wi-Fi device. Replace `wlan0` if yours has another name.

## 3. Run the installer

```bash
curl -fsSLo arch.sh https://raw.githubusercontent.com/slyfox1186/script-repo/main/Bash/arch-linux/install-arch-os/arch-linux-installer.sh
bash arch.sh
```

It asks for your keyboard layout, user name, password, computer name, timezone, and the disk to erase. A review screen then shows every setting. Type a line's number to change it, or type the disk's name to erase that disk and install.

The rest needs no answers. How long it takes depends mostly on your connection, because it downloads about 1.5GB.

## 4. Restart

Press Enter when the installer says it is finished, and take the USB stick out when the screen goes black. Sign in to GNOME with the user name and password you chose. If you connected over Wi-Fi, the new system already knows that network. If it does not connect, choose your network from the menu in the top right corner.

## If something goes wrong

- **The installation stops.** The screen shows the reason. Fix it, often the network, and run `bash arch.sh` again. It remembers your answers except passwords. The full log is `/var/log/arch-installer.log`.
- **The screen stays black after the restart.** Restart, and choose the **recovery** entry in the boot menu. It skips the graphics driver and GNOME and gives you a text login for the same user.
- **The installer starts again after the restart.** The computer is still starting from the USB stick. Take it out and restart.

## What you can change

On the review screen:

- **Boot loader:** systemd-boot is the default. GRUB also looks for other systems on your other disks.
- **Packages:** add any package from the Arch repositories, or remove one with a `-` in front.
- **Partitions:** the EFI and swap sizes, and extra partitions such as `/home`.

Your user is an administrator and can use `sudo` without a password. The root account gets the same password as yours unless you set another with `-r`.

Any answer can be given in advance, and the installer asks for the rest:

```bash
bash arch.sh -u alex -c workstation -t America/New_York -d nvme0n1
bash arch.sh --help
```

Let it ask for passwords. Given as options, they stay in the shell history and show in the process list.

NVIDIA cards from the GTX 16 and RTX 20 series onward get the `nvidia-open` driver. Older NVIDIA cards use the open source nouveau driver.
