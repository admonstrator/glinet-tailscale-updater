<div align="center">

<img src="images/robbenlogo-glinet-small.webp" width="300" alt="GL.iNet Tailscale Logo" style="border-radius: 10px; margin: 20px 0;">

## Tailscale Updater for GL.iNet Routers

**Update Tailscale on your GL.iNet router with one command**

[![Latest Release](https://img.shields.io/github/v/release/Admonstrator/glinet-tailscale-updater?style=for-the-badge&logo=github&color=blue)](https://github.com/Admonstrator/glinet-tailscale-updater/releases/latest) [![License](https://img.shields.io/github/license/Admonstrator/glinet-tailscale-updater?style=for-the-badge)](LICENSE) [![Stars](https://img.shields.io/github/stars/Admonstrator/glinet-tailscale-updater?style=for-the-badge&logo=github)](https://github.com/Admonstrator/glinet-tailscale-updater/stargazers) [![Forks](https://img.shields.io/github/forks/Admonstrator/glinet-tailscale-updater?style=for-the-badge&logo=github)](https://github.com/Admonstrator/glinet-tailscale-updater/network/members) [![Issues](https://img.shields.io/github/issues/Admonstrator/glinet-tailscale-updater?style=for-the-badge&logo=github)](https://github.com/Admonstrator/glinet-tailscale-updater/issues) [![Last Commit](https://img.shields.io/github/last-commit/Admonstrator/glinet-tailscale-updater?style=for-the-badge&logo=github)](https://github.com/Admonstrator/glinet-tailscale-updater/commits)

---

## 💖 Support the Project

If this tool helps you, you can support its development:

[![GitHub Sponsors](https://img.shields.io/badge/GitHub-Sponsors-EA4AAA?style=for-the-badge&logo=github)](https://github.com/sponsors/admonstrator) [![Buy Me A Coffee](https://img.shields.io/badge/Buy%20Me%20A%20Coffee-FFDD00?style=for-the-badge&logo=buy-me-a-coffee&logoColor=black)](https://buymeacoffee.com/admon) [![Ko-fi](https://img.shields.io/badge/Ko--fi-FF5E5B?style=for-the-badge&logo=ko-fi&logoColor=white)](https://ko-fi.com/admon) [![PayPal](https://img.shields.io/badge/PayPal-00457C?style=for-the-badge&logo=paypal&logoColor=white)](https://paypal.me/aaronviehl)

</div>

---

## 📖 About

This script downloads and installs the latest Tailscale version, in a build made for GL.iNet routers. You only need to run one command.

[Admon](https://forum.gl-inet.com/u/admon/) wrote it for the GL.iNet community. It has been tested on nearly all GL.iNet routers with firmware 4.x.

> 🎖️ **Community project:** part of the [GL.iNet Toolbox](https://github.com/Admonstrator/glinet-toolbox)  
> ⚠️ **Independent:** not affiliated with GL.iNet or Tailscale

---

## ✨ Features

- 🚀 Downloads and installs the latest Tailscale version
- 📦 Uses tiny binaries to save space
- 🧠 Has an uncompressed tiny build for devices with 128 MB RAM (`--no-upx`)
- 🔒 Can enable SSH access to the router through Tailscale (`--ssh`)
- 🎯 Lets you install a specific Tailscale version (`--select-release`)
- 🔧 Changes GL.iNet's scripts so that exit nodes work
- 🛡️ Can bring back the original firmware binaries (`--restore`)
- 🖥️ Updates Tailscale on GL.iNet's KVM devices Comet and Comet Pro

---

## 📋 Requirements

| Requirement | Details |
|-------------|---------|
| **Router** | GL.iNet router with firmware 4.x (including GL-BE9300 Flint 3) |
| **GL.iNet KVM** | Comet (GL-RM1) and Comet Pro (GL-RM10). Community members report that it works on firmware V1.9.1 and 1.10 |
| **Architecture** | arm64, armv7, mips, mipsle, or x86_64 |
| **Free Space** | At least 15 MB (you can skip this check with `--ignore-free-space`) |

> ⚠️ **Turn on Tailscale in the GL.iNet router settings before you run this script.**

---

## 🚀 Quick Start

Run this on your router. You do not need to clone the repository.

```bash
wget -q https://app.gl-i.net/tailscale -O update-tailscale.sh ; sh update-tailscale.sh
```

> ⚠️ **Important:** Do not run this script as a cron job. Run it by hand.

---

## 🎛️ Arguments

`update-tailscale.sh` accepts these arguments:

| Argument | Description |
|----------|-------------|
| `--ignore-free-space` | Skips the free space check. Be careful with this on devices with little storage. |
| `--force` | Skips all confirmation prompts. Use it for unattended installations. |
| `--force-upgrade` | Reinstalls Tailscale even if you already have the latest version. |
| `--restore` | Brings back the original firmware binaries (`/usr/sbin/tailscaled` and `/usr/sbin/tailscale`). ⚠️ Does not restore your Tailscale config. Not available on GL.iNet KVM devices. |
| `--no-upx` | Installs the uncompressed tiny build. Needs about 35 MB of free flash, but uses noticeably less RAM. Recommended for devices with 128 MB RAM. Has no effect with `--no-tiny`. |
| `--no-download` | Only with `--no-tiny`: uses the official archive you saved as `/tmp/tailscale.tar.gz` and does not download it. The tiny build is always downloaded. |
| `--no-tiny` | Installs the full official Tailscale package from [pkgs.tailscale.com](https://pkgs.tailscale.com/stable/) instead of the tiny build. It needs much more space, so we do not recommend it for GL.iNet routers. |
| `--skip-config` | Leaves the GL.iNet scripts unchanged and shows the manual steps instead. |
| `--select-release` | Lists the available releases and lets you choose one. ⚠️ Tailscale does not officially support downgrades. |
| `--testing` | Uses prerelease versions from the testing branch. ⚠️ They may contain bugs or experimental features. Use at your own risk. |
| `--ssh` | Enables Tailscale SSH after the installation. |
| `--exit-node-nat` | Enables NAT for LAN clients so that they keep internet access when you use an exit node. See [Exit Node Fixes](#-exit-node-fixes). |
| `--log` | Shows a timestamp in every log message. |
| `--help` | Lists all arguments. |

---

## 📚 Usage Examples

### Standard Update

To install the latest stable release:

```bash
wget -q https://app.gl-i.net/tailscale -O update-tailscale.sh ; sh update-tailscale.sh
```

### Testing/Prerelease Versions

To try new features early, install a prerelease version from the testing branch:

```bash
sh update-tailscale.sh --testing
```

> ⚠️ **Warning:** Testing versions are experimental and may contain bugs. Use them at your own risk.

### Select a Specific Version

If the latest version causes problems, you can install a different one:

```bash
wget -q https://app.gl-i.net/tailscale -O update-tailscale.sh ; sh update-tailscale.sh --select-release
```

The script lists the available releases and you choose one.

> ⚠️ **Warning:** Tailscale does not officially support downgrades. They may cause unexpected behavior.

### Force Update (Unattended Installation)

To skip all prompts:

```bash
wget -q https://app.gl-i.net/tailscale -O update-tailscale.sh ; sh update-tailscale.sh --force
```

On devices with little storage, add `--ignore-free-space`:

```bash
wget -q https://app.gl-i.net/tailscale -O update-tailscale.sh ; sh update-tailscale.sh --force --ignore-free-space
```

### Restore Original Binaries

To go back to the original firmware binaries:

```bash
wget -q https://app.gl-i.net/tailscale -O update-tailscale.sh ; sh update-tailscale.sh --restore
```

> ⚠️ **Caution:** This does not restore your Tailscale config, and Tailscale may not work afterwards.

### Logging and Output Options

To see when each step ran, turn on timestamps:

```bash
wget -q https://app.gl-i.net/tailscale -O update-tailscale.sh ; sh update-tailscale.sh --log
```

---

## 🔍 Key Features Explained

### 🎯 Tailscale Stateful Filtering

Exit nodes only work properly on GL.iNet routers with stateful filtering turned off. The script therefore adds `--stateful-filtering=false` to the `gl_tailscale` script. You do not have to configure anything. The change survives reboots, but a [firmware upgrade](#-after-a-firmware-upgrade) undoes it.

### 🚪 Exit Node Fixes

Two problems in GL.iNet's scripts can stop an exit node from working ([#92](https://github.com/Admonstrator/glinet-tailscale-updater/issues/92)):

- **The exit node has no effect after a reboot.** GL.iNet's init script runs `tailscaled --cleanup` even when Tailscale is already running, and newer Tailscale versions lose their routes when that happens. The updater fixes `/etc/init.d/tailscale` automatically.
- **LAN clients have no internet access.** The router sends their traffic into the tunnel without NAT, and the exit node drops it unless it accepts the router's subnet route. The updater asks if you want to enable NAT. You can also use `--exit-node-nat`; `--force` alone does not enable it. With NAT, other Tailscale devices see the router's address for all LAN clients.

To turn NAT off again:

```bash
uci set tailscale.settings.masq=0 && uci commit tailscale && /usr/bin/gl_tailscale restart
```

`--restore` undoes both changes.

### 🔄 After a Firmware Upgrade

The installation survives reboots, but not firmware upgrades. An upgrade brings back the Tailscale version that ships with the firmware and undoes the changes to GL.iNet's scripts. Run the updater again afterwards. On GL.iNet routers, your Tailscale login and settings are kept.

> ⚠️ If you can only reach the router through Tailscale, set up a second way in before you upgrade the firmware.

Earlier versions of the updater could make the installation permanent through `/etc/sysupgrade.conf`. We removed that option because it carried old files into the new firmware, where they can stop Tailscale from working properly. The next run deletes those entries. If you use `--skip-config`, the entry for `/usr/bin/gl_tailscale` stays because you maintain that file yourself.

### 🔐 Tailscale SSH Ready

The script asks if you want to enable Tailscale SSH and sets it up after the update. With `--ssh`, it does so without asking. Tailscale explains the feature in its [SSH documentation](https://tailscale.com/kb/1193/tailscale-ssh).

> ⚠️ Run the script again after a [firmware upgrade](#-after-a-firmware-upgrade), or Tailscale SSH stays off.

> ⚠️ **Warning:** If you are connected to your router through Tailscale SSH, you lose the connection when the script enables SSH support. The script may then stop before it is done. Run it over local SSH or in the GoodCloud SSH terminal instead.

### 📦 Tiny-Tailscale

By default, the script installs tiny binaries. They are UPX compressed, take up about 6 MB and keep the features that are useful on a router. We recommend them for all GL.iNet routers.

If you need the full official binaries, use `--no-tiny`. The script then installs the Tailscale package from [pkgs.tailscale.com](https://pkgs.tailscale.com/stable/) as published. It is not compressed, so it needs much more free space.

### 🧠 Uncompressed Tiny Build for Low-RAM Devices

A UPX compressed binary unpacks itself into RAM every time it starts, and every `tailscale` CLI call starts it again. On devices with 128 MB RAM, such as the GL-MG1300, this costs about 17 MB of RAM and can push `tailscaled` into swap ([#95](https://github.com/Admonstrator/glinet-tailscale-updater/issues/95)).

With `--no-upx`, the script installs the same tiny build without UPX compression. It uses much less RAM because nothing has to be unpacked at start, but it needs about 35 MB of free flash (the binary is about 27–30 MB). If there is not enough space or the release has no uncompressed build, the script installs the compressed one. To switch back, run the script again without `--no-upx`.

### 🖥️ GL.iNet KVM Devices (Comet, Comet Pro)

GL.iNet's KVM devices are not OpenWrt, so the script handles them differently:
- 🔹 The binaries are installed where `/etc/init.d/S99tailscale` starts them (`/usr/bin`). Apart from the Tailscale binaries, the script does not change any firmware files.
- 🔹 Before the update, the script backs up the Tailscale config and state from `/etc/kvmd/user` to `/root/tailscale_config_backup`.
- 🔹 A firmware upgrade may bring back the original binaries, so run the script again afterwards.
- 🔹 You turn Tailscale on or off and log in through the KVM web UI.
- 🔹 `--restore` is not available.

---

## 📸 Screencast

<div align="center">

<img src="images/screencast.gif" width="600" alt="Tailscale Updater Screencast" style="border-radius: 10px; margin: 20px 0;">

</div>

---

## 💡 Getting Help

- 💬 [Ask in the GL.iNet forum](https://forum.gl-inet.com/t/how-to-update-tailscale-on-arm64/37582)
- 💬 [Chat on the GL.iNet Discord](https://link.gl-inet.com/website-discord-support)
- 🐛 [Report bugs and request features on GitHub](https://github.com/Admonstrator/glinet-tailscale-updater/issues)
- 📧 For private questions, send me a message in the forum

---

## ⚠️ Disclaimer

This script is provided **as-is** without any warranty. Use it at your own risk.

It may:
- 🔥 Break your router, computer, or network
- 🔥 Make your system behave in unexpected ways
- 🔥 Even burn down your house (okay, probably not, but you get the idea)

**You have been warned!**

Read the documentation and make sure you understand what a script does before you run it.

---

## 👥 Contributors

Special thanks to:

- [lwbt](https://github.com/lwbt): UPX compression and the tiny-tailscale feature
- [Aubermean](https://github.com/Aubermean): clarifying `--stateful-filtering=false` ([#1](https://github.com/Admonstrator/glinet-tailscale-updater/issues/1))
- [Dongming Han (GL.iNet)](https://github.com/handongming): implementing the fwmark patch for GL.iNet routers ([#82](https://github.com/admonstrator/glinet-tailscale-updater/pull/82))
- [lmerega](https://github.com/lmerega): fixing the skipped Tailscale config backup ([#90](https://github.com/admonstrator/glinet-tailscale-updater/pull/90))
- [freeatnet](https://github.com/freeatnet) and [glendonyeo](https://github.com/glendonyeo): analysis and workaround for GL.iNet KVM devices ([#89](https://github.com/admonstrator/glinet-tailscale-updater/issues/89))
- Everyone in the GL.iNet forum who tests and gives feedback
- Copilot: yeah, I am using AI to help write code. But I review and test everything thoroughly!

Want to contribute? Pull requests are welcome!

---

## 📜 License

This project is licensed under the **MIT License**. See the [LICENSE](LICENSE) file for details.

---

<div align="center">

## 🧰 Part of the GL.iNet Toolbox

This project is part of a collection of tools for GL.iNet routers:

[![GL.iNet Toolbox](https://img.shields.io/badge/🧰_GL.iNet_Toolbox-Explore_All_Tools-blue?style=for-the-badge)](https://github.com/Admonstrator/glinet-toolbox)

*The toolbox also has the AdGuard Home Updater, the ACME Certificate Manager and other community projects.*

</div>

---

<div align="center">

**Made with ❤️ by [Admon](https://github.com/Admonstrator) for the GL.iNet Community**

⭐ If you find this useful, please star the repository.

</div>
