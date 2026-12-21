# androidcli (or androcli)
![banner](https://raw.githubusercontent.com/rebangkkuser/androidcli/refs/heads/main/assets/androidcli.png)

androidcli is Android on CLI, running on chroot ambients, with a rootfs structure.

## Features
- Home directory in `/android` (`HOME=/android`).
- User is `androidcli` (so `whoami` prints `androidcli`).
- `androidcli stop` unmounts `/proc`, `/sys`, `/dev` and exits the chroot.
- `androidcli status`, `androidcli version`, `androidcli unmount` and `androidcli help`.
- `clim` package manager, toybox applets, Android `getprop`/`setprop`/`logcat` (when present).
- Rootfs works on Android (root) and on Linux/PC via adb + chroot.

## Requirements
- Standard installer (`aclistrap.sh`): Android 10+ (SDK 29+), kernel 4.4+ for APEX,
  and root (`su`) on Android. On a PC/Linux x64 host it needs `adb` and only needs
  `qemu-user-static` when the host architecture differs from the device architecture
  (for example Linux x64 + arm64 device needs `qemu-aarch64-static`; Linux x64 +
  x86_64 device needs no QEMU).
- Legacy installer (`aclistrap-legacy.sh`): any Android version, including devices
  without APEX (Android 9 and older, kernel older than 4.4, and 32-bit devices).
  On PC it also uses `adb` and QEMU only when architectures differ.

## Installing
First, clone this repository on a computer (or on Termux)
```bash
git clone https://github.com/rebangkkuser/androidcli.git
```
Now enter
```bash
cd androidcli
```
Execute the installer
```sh
chmod a+x aclistrap.sh && ./aclistrap.sh
```
For devices without APEX (Android 9 and older, kernel < 4.4, 32-bit), use:
```sh
chmod a+x aclistrap-legacy.sh && ./aclistrap-legacy.sh
```
You can force a mode with `--mode android` or `--mode pc`, reinstall with `--force`,
and remove everything with `--uninstall`.

Start with
```sh
./acli
```
or `startacli`. Inside the chroot, stop and leave with:
```sh
androidcli stop
```
## Important
`aclistrap.sh` supports only Android 10 (SDK 29) or superior with kernel 4.4+ (APEX).
For older devices or devices without APEX, use `aclistrap-legacy.sh`.
---
* Disclaimer 
* We not responsible for bricked devices, dead SD cards, thermonuclear war, 
* or you getting fired because the alarm app failed. Please do some research 
* if you have any concerns about features included in this ROM
* before flashing it! YOU are choosing to make these modifications, and if
* you blame us in any way for what happens to your device, we will laugh at you.
* BOOM! goes the dynamite
