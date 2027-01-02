<div align="center">

  <img src="./.github/images/rvdk-banner.png" alt="RVDK Banner" width="80%"/>
  <br><br>
  
  Idempotent Day-0 Bare-Metal Bootstrap, Multi-Layer Kernel Tuning, & Prebuilt Package Catalog for<br>
  **[RISC-V](https://riscv.org/) Data, Storage, Networking, and Edge AI Systems.**

</div>

---

The `riscv-data-kit` (**RVDK**) transforms out-of-the-box `riscv64` single-board computers, workstations, and `riscv32` nommu edge targets into deterministic, headless systems ready to get to work. 
* Vendor-isolated Board Support Package (BSP) guards
* Cached hardware/OS Kit discovery (`/etc/rvdk/kit.env` including `RVDK_ARCH` and `RVDK_MMU`)
* Hardware Performance Monitoring Unit (PMU) counter exposure (`kptr_restrict = 1` safe default)
* Workload-aware `deeptune` profiles (`data`, `ai`, `iot`)
* Board-specific hardware `quirk` toggles (`hdmi`, `fusb`, `c6-sdio`)
* Metadata-driven host recovery & SD provisioning media flashers (`SHA-256` verified)
* Native `4Kn` NVMe + Elastic LVM + Btrfs RAID 10 storage modules (`riscv64` + MMU)
* Precompiled [build catalog](https://github.com/drewv-labs/riscv-data-kit/releases) across **[SiFive](https://www.sifive.com/)**, **[Tenstorrent](https://tenstorrent.com/)**, **[StarFive](https://www.starfivetech.com/en/)**, **[Milk-V](https://milkv.io/)**, **[SpacemiT](https://www.spacemit.com/en/)**, **[UltraRISC](https://www.ultrarisc.com/)**, **[Banana Pi](https://www.banana-pi.org/)**, **[Firefly](https://www.t-firefly.com/pages/riscv)**, **[Orange Pi](http://www.orangepi.org/)**, and **[Waveshare](https://www.waveshare.com/)** / **[Espressif](https://www.espressif.com/)** platforms.

---

## Architectural Overview

Vendor RISC-V OS images frequently ship with desktop GUI bloat, plain-HTTP regional package/registry mirrors, background package timers, locked hardware performance counters, board-specific interrupt quirks, and fragile U-Boot or Device Tree Blob (DTB) hooks that break during standard `apt` upgrades. 

`RVDK` lives strictly in system space (`/usr/local/share/rvdk/engine`, `/etc/rvdk/`, `/var/cache/rvdk/`, `/var/lib/rvdk/`) with zero `~/.rvdk` user-home footprint, decoupling bare-metal bring-up and service provisioning into independent, strictly idempotent layers dispatched via `rvdk` (`/usr/bin/rvdk` & `/usr/local/bin/rvdk`) or standalone `curl | sudo bash` endpoints:

### **Layer 1 — OS Normalization (`src/os/`):** 
Converges Debian, Ubuntu, Bianbu, and OpenWrt root filesystems into lean, headless server/router baselines (and skips cleanly on RTOS/nommu targets such as `esp-idf`, `nuttx`, `buildroot`, and `linux-nommu`). 
* First-run parallel fastest-mirror probing & signed HTTPS package mirror convergence (persisted in `/etc/rvdk/mirrors.env`, global GeoDNS/CDN fallback when offline) & factory PyPI/npm/cargo/DNS touch-plane hygiene (`--keep-mirrors` opt-out, `--reprobe-mirrors` / `rvdk mirrors probe`)
* Cold-RTC clock skew recovery (HTTP `Date:` step) & GeoDNS persistent NTP (`systemd-timesyncd` / `chrony` / `sysntpd`) for batteryless SBCs
* Non-interactive operator account provisioning with SSH `authorized_keys` inheritance
* Optional `NOPASSWD` sudoers drop-in (`visudo -cf` verified)
* UTF-8 locales & RFC-1123 hostnames (systemd & OpenWrt UCI)
* Ubuntu/Bianbu `snapd` & GUI eradication with APT pin locks
* Reboot- & reload-persistent raw `nftables` prerouting + MPTCP kernel network hardening
<br>

### **Layer 2 — Silicon BSP, Quirks & Multi-Layer `DeepTune` (`src/bsp/` & `src/boards/`):** 
Organizes silicon hooks by SoC die (`src/bsp/<vendor>/<soc>/`) and board specifics (`src/boards/<vendor>/<board>/`). 
* Protects vendor `extlinux` and `zz-u-boot-menu` hooks (`--force-confdef` / `--force-confold`)
* Migrates stale factory APT snapshots onto signed HTTPS mirrors
* Masks unstable sleep targets & persists active SSH/wired NICs safely
* Enforces deterministic, non-colliding `ext4` root labels (`rvdk_sd_root` vs `rvdk_emmc_root`) & UUIDs across dual-media SBCs (with guarded non-APT/FAT32 skip paths for `riscv32` nommu targets)
* Unlocks hardware PMU counters (`kernel.perf_event_paranoid = -1`, `kernel.kptr_restrict = 1`)
* Toggles for board quirks (`hdmi`, `fusb`, `c6-sdio`)
* Chains `os -> bsp -> board` kernel/IRQ/VM & declarative Kconfig tuning (`--tune data|ai|iot`) with bounded persistent or flash-endurance-safe `journald`
<br>

### **Layer 3 — Composable Data, Storage & Network Modules (`src/mods/`):** 
Self-contained, opt-in modules (`riscv64` + MMU required for PostgreSQL, NVMe/RAID, NFSv4, Tailscale, `ntfy`, and Hailo NPU — fail fast deterministically on `riscv32` / nommu) for: 
* `io_uring` PostgreSQL 18.7 (`postgresql/18-7-io_uring`, default `postgresql/latest`; patches CVE-2026-6460) & PostgreSQL 19.0 pure base defaults (`postgresql/19-0-base`) — fail-closed SHA-256 verified prebuilt `.tar.zst` bundles via pinned catalog / `--bundle-sha256` / `--allow-remote-sha256`, or explicit `--force-build` cold compilation
* Native `4Kn` NVMe + Single/Dual-LVM (`vg_rvdk`) with OS/swap disk wipe guards
* Kernel Btrfs RAID 10
* Eclipse Mosquitto MQTT (loopback-safe by default; authenticated LAN bind)
* `ntfy` HTTP & Unix socket pub/sub notification broker (fail-closed SHA-256 verified prebuilt `.tar.zst` bundle via pinned catalog / `--bundle-sha256` / `--allow-remote-sha256`, or explicit `--force-build` cold compilation)
* NFSv4 (explicit `--allow-cidr` / `--auto-subnet`, `root_squash` default, auto kernel `nfsd` -> userspace `nfs-ganesha`)
* `riscv64` Tailscale mesh VPN
* Hailo NPU runtime (`mods/hailo`: `hailo_pci` / `hailo1x_pci` kernel driver, SHA-256 verified firmware, `libhailort`, and `hailortcli` via kernel-matched prebuilt `.tar.zst` bundles or `--force-build` native source compilation)
* Tenstorrent Blackhole runtime (`mods/blackhole`: `tenstorrent.ko` KMD driver, udev rules, and offline `tt-smi` wheelhouse) & `tt-toplike` telemetry TUI (`mods/tt-toplike`: SHA-256 verified prebuilt `.tar.zst` binary bundles via pinned catalog or `--force-build` native Rust compilation)
<br>

## Supported Silicon Matrix

| Vendor | Model | Form | Slug (src/boards/) | SoC Silicon (src/bsp/) | Core Complex | ISA Profile | Status |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| SiFive | HiFive Premier P550 | miniDTX | sifive/p550 | eswin/eic7700x | 4x SiFive P550 (3-Wide OoO) | RVA20 + Zba/Zbb | Production |
| StarFive | VisionFive 2 | picoITX | starfive/vf2 | starfive/jh7110 | 4x SiFive U74 (2-Wide InO) | RVA20 + Zba/Zbb | Production |
| Orange Pi | Orange Pi RV2 / R2S | SBC | orangepi/rv2, orangepi/r2s | spacemit/k1 | 8x SpacemiT X60 (2-Wide InO) | RVA22 + RVV 1.0 | Production |
| Milk-V | Titan | miniITX | milkv/titan | ultrarisc/dp1000 | 8x UltraRISC CP100 (4-Wide OoO) | RVA22 + H-Ext 1.0 | Production |
| Tenstorrent | Blackhole p150a | ASIC AI PCIe Card | — | tenstorrent/blackhole | 120x Tensix (600x RV32) + 16x SiFive X280 | RV64GCV (RVV 1.0) + Tensix RV32 | ActiveDev |
| Waveshare | ESP32-P4-WIFI6-DEV-KIT | MCU DevKit | waveshare/esp32-p4-wifi6 | espressif/esp32p4 | 2x HP + 1x LP RISC-V (riscv32, nommu) | RV32IMAFC + Zicsr/Zifencei | ActiveDev |
| Milk-V | Jupiter 2 | picoITX+ | milkv/jupiter2 | spacemit/k3 | 8x SpacemiT X100 (4-Wide OoO) | RVA23 + RVV 1.0 | ActiveDev |
| Firefly | AIBOX-K3 | Edge Mini PC | firefly/aibox-k3 | spacemit/k3 | 8x SpacemiT X100 (4-Wide OoO) | RVA23 + RVV 1.0 | ActiveDev (Jupiter 2 proxy) |
| SiFive | HiFive Unmatched Rev B | miniITX | sifive/unmatched | sifive/fu740 | 4x SiFive U74 (2-Wide InO) | RVA20 (RV64GC) | Planned / Supported (VF2 Proxy) |
| Milk-V | Jupiter 1 | miniITX | milkv/jupiter | spacemit/k1 | 8x SpacemiT X60 (2-Wide InO) | RVA22 + RVV 1.0 | Planned / Supported (OPi RV2 Proxy) |
| Milk-V | Megrez | miniITX | milkv/megrez | eswin/eic7700x | 4x SiFive P550 (3-Wide OoO) | RVA20 + Zba/Zbb | Supported (P550 Proxy) |
| StarFive | VisionFive 2 Lite | SBC | starfive/vf2-lite | starfive/jh7110 | 4x SiFive U74 (2-Wide InO) | RVA20 + Zba/Zbb | Supported (VF2 Proxy) |
| Milk-V | Mars | SBC | milkv/mars | starfive/jh7110 | 4x SiFive U74 (2-Wide InO) | RVA20 + Zba/Zbb | Supported (VF2 Proxy) |
| Orange Pi | Orange Pi RV | SBC | orangepi/rv | starfive/jh7110 | 4x SiFive U74 (2-Wide InO) | RVA20 + Zba/Zbb | Supported (VF2 Proxy) |
| Banana Pi | BPI-F3 | 3.5" SBC | bananapi/f3 | spacemit/k1 | 8x SpacemiT X60 (2-Wide InO) | RVA22 + RVV 1.0 | Supported (OPi RV2 proxy) |
| Banana Pi | BPI-CM6 | SoM (CM4) | bananapi/cm6 | spacemit/k1 | 8x SpacemiT X60 (2-Wide InO) | RVA22 + RVV 1.0 | Supported (OPi RV2 proxy) |
| Tenstorrent | Atlantis | EVB | tenstorrent/atlantis | tenstorrent/atlantis | 8x Tenstorrent Ascalon-X (Wide OoO) | RVA23 + RVV 1.0 | Planned |

--- 

| Status | Desc |
| :--- | :--- |
| Production | Fully tested on in-house silicon; Hard Verification |
| Supported | Fully tested on proxy node; Soft Verification; e.g. Milk-V Megrez shares same architecture as P550 which has been Hard Verified as Production node; Will move to "Production" with evidence of Hard Verification. Meaning that the core SOC is supported but won't include board specific quirks or DeepTune profile. |
| ActiveDev | Board is on hand and actively working through dev & test process; Will get moved to "Production" once completed |
| EnRoute | Board is ordered and waiting on shipping; Moves to "ActiveDev" upon delivery |
| Planned | On the roadmap but have yet to secure a board or suitable proxy |

---

## Quickstart Usage

### 1. Day-0 Bare-Metal Bootstrap (Auto-Detects Board, SoC & OS)

Boot a freshly flashed RISC-V board and run `bootstrap.sh` to install the `rvdk` CLI (`/usr/local/share/rvdk/engine` -> `/usr/bin/rvdk` & `/usr/local/bin/rvdk`), cache `/etc/rvdk/kit.env`, and converge both Layer 1 (`src/os/`) and Layer 2 (`src/bsp/`):

```bash
# Optional on batteryless SBCs booted from stock images whose cold RTC predates TLS cert validity:
sudo date -u -s "$(curl -fsSI http://rvdk.drewv-labs.dev/ | tr -d '\r' | sed -n 's/^[Dd]ate: //p')"

curl -fsSL https://rvdk.drewv-labs.dev/bootstrap.sh | sudo bash -s -- --user rvadmin --hostname rv-p550 --nopasswd
```

Or install the `rvdk` CLI first and invoke only the specific primitives you need:

```bash
curl -fsSL https://rvdk.drewv-labs.dev/install-cli.sh | sudo bash

rvdk branch                                              # Print short git commit hash of the active RVDK engine
rvdk kit                                                 # Inspect resolved Board/SoC/OS Kit & DeepTune chain
sudo rvdk os --user rvadmin --hostname rv-vf2 --nopasswd # OS normalization only
sudo rvdk bsp                                            # Silicon BSP & PMU unlock only
sudo rvdk deeptune --tune data                           # Multi-layer kernel tuning (data | ai | iot)
sudo rvdk deeptune --board p4 --os esp-idf --tune iot --stage-dir /tmp/p4-stage
sudo rvdk cpugov eco                                     # Toggle CPU governor (`eco`=schedutil/dynamic, `perf`=performance, `status`)
rvdk quirk list                                          # List & toggle board hardware quirks (e.g. hdmi, fusb, c6-sdio)
sudo rvdk uninstall                                      # Remove CLI & caches (add --purge to wipe /etc/rvdk & drop-ins)
```
---

### 2. A-La-Carte Storage, Database & Network Modules

Every Layer 3 module runs standalone—accepting explicit CLI flags or optional system-wide key-value defaults from `/etc/rvdk/config.env` (`RVDK_ENV_FILE`):

```bash
# Format secondary NVMe to native 4Kn (4096B) sectors + LVM (vg_rvdk/lv_data) + XFS/ext4/Btrfs
sudo rvdk mods/nvme-4kn --device /dev/nvme0n1 --mount /mnt/nvme_data

# Inspect or grow/autotune live LVM volumes online without downtime
sudo rvdk storage status
sudo rvdk storage grow --lv lv_data --gb 50

# Install silicon-tuned PostgreSQL 18.7 with io_uring & Sv39 HugePages (pinned SHA-256 bundles in rvdk-v2; use --bundle-sha256 <hex64> or --allow-remote-sha256 for unpinned targets)
sudo rvdk postgresql --data-mount /mnt/nvme_data

# Or force a reproducible cold source compile on-device (PG 18.7 io_uring or PG 19.0 base defaults)
sudo rvdk postgresql --force-build
sudo rvdk postgresql/19-0-base --force-build

# Optional storage & network modules
sudo rvdk mods/btrfs-raid --json '[...]'
sudo rvdk mods/mosquitto --port 1883
sudo rvdk mods/ntfy --port 2586 --allow-remote-sha256   # Or --bundle-sha256 <hex64> / --force-build
sudo rvdk mods/nfs-vault --allow-cidr 192.168.1.0/24
sudo rvdk mods/tailscale --up --ssh
sudo rvdk mods/hailo --if-present                        # Or --force-build for native kernel + HailoRT compile
sudo rvdk mods/blackhole --if-present                    # Tenstorrent Blackhole KMD driver + offline tt-smi
sudo rvdk mods/tt-toplike                                # Tenstorrent tt-toplike telemetry TUI (or --force-build)
```

You can also invoke any module directly inside an external CI/CD script without installing the full CLI:

```bash
curl -fsSL https://rvdk.drewv-labs.dev/postgresql/latest/forge.sh | sudo bash
```
---

### 3. Host & On-Board Media Flashers (macOS Zsh & Linux Bash supported)

Install `rvdk` on a macOS/Linux workstation (or run directly on a booted SBC) to pull, `SHA-256` verify, cache (`/var/cache/rvdk/` or `~/Library/Caches/rvdk/`), and flash vendor OS media with hardware safety interlocks, cold-RTC clock floor seeding (`/etc/fake-hwclock.data`), deterministic `ext4` root labels (`rvdk_sd_root` / `rvdk_emmc_root`), and dual-media UUID/PARTUUID de-collision:

```bash
rvdk flash list
rvdk flash purge-cached-images                           # Purge all locally cached flash images
rvdk flash purge-cached-images --target rv2              # Purge only cached images related to Orange Pi RV2
rvdk flash rv2 sd 4                                      # Flash Orange Pi RV2 SD card (/dev/disk4 -> rvdk_sd_root + RTC floor)
sudo rvdk flash rv2 emmc                                 # Bootstrap onboard RV2 eMMC from booted SD (boot0/U-Boot SPL + rvdk_emmc_root)
rvdk flash titan usb 4 --ssh-key auto                    # Flash Milk-V Titan bootable USB-A Ubuntu 24.04 (key-only SSH, no passwd loop)
sudo rvdk flash titan nvme /dev/nvme0n1 --allow-non-removable --ssh-key ~/.ssh/authorized_keys
                                                         # Flash Milk-V Titan NVMe Ubuntu 24.04 (multi-part 7z, 512e guard, GPT fixup, SSH pre-seed)
rvdk flash titan nvme 4 --dry-run                        # Verify NVMe interlocks & 512B LBA sector geometry without touching the drive
rvdk flash vf2 sd 4                                      # Flash StarFive VisionFive 2 SD card (/dev/disk4)
rvdk flash p550 usb 4                                    # Stage U-Boot ext4 recovery USB for HiFive Premier P550
rvdk flash p550 usb --device /dev/sdX --image /path/to/custom.img.zst --sha256 "<hex64>"
rvdk flash p4 sd 4 --tune iot                            # Provision Waveshare ESP32-P4-WIFI6 SD card (FAT32 RVDK_P4_SD)
rvdk flash p4 sd --stage-only /tmp/p4-stage --tune iot   # Stage ESP32-P4 config/Kconfig fragments without touching disks
```

---

## Project Roadmap

1. Heavily AI assisted bare-metal shell scripted wireframing & bringup.
2. Go port by hand with AI hardening & optimization. 


---

<div align="center">
    
[DREW-V LABS](https://github.com/drewv-labs) // Indie RISC-V Data Systems & Edge AI R&D<br>
`Simplicity in Architecture · Efficiency in Engineering · Purity in Science · Audacity in Art · Life in Logic`

</div>
