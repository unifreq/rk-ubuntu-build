# Ubuntu Image Builder for Rockchip RK35xx

[中文文档](README_CN.md) | [English Version](README.md)

## 🖥️ System Requirements

### Host Environment
| Category          | Requirement                                                                 |
|-------------------|-----------------------------------------------------------------------------|
| Architecture      | **x86_64** or **arm64(recommend)**                                                     |
| OS                | Ubuntu 20.04+/Debian 11+ or Armbian (for arm64 hosts)                       |
| Storage           | Minimum 16GB free space (50GB recommended for desktop builds)               |

### Essential Tools
Install core dependencies with:
```bash
sudo apt update && sudo apt install -y \
    losetup \
    binfmt-support \
    fdisk \
    parted \
    dosfstools \
    wget \
    curl
```
### debootstrap Installation

It has been forced to install from the local debootstrap source code, from https://git.launchpad.net/ubuntu/+source/debootstrap or https://launchpad.net/ubuntu/+source/debootstrap .

### Filesystem Tools
Required packages for image creation:
```bash
sudo apt install -y \
    e2fsprogs \    # For ext4 support
    xfsprogs \     # For XFS support
    btrfs-progs \  # For Btrfs support
    f2fs-tools     # For F2FS support
```

### Cross-Architecture Support (x86 / aarch64 cross-build)
The target architecture is controlled by the `TARGET_ARCH` variable in the env file, supporting `arm64` (default) and `armhf`.

When building an arm64 target on an x86_64 host, enable ARM64 emulation:
```bash
sudo apt install -y qemu-user-static
sudo update-binfmts --enable qemu-aarch64
```

When building an armhf target on an x86_64 or aarch64 host, enable ARM32 emulation:
```bash
sudo apt install -y qemu-user-static
sudo update-binfmts --enable qemu-arm
```

> Note: `qemu-user-static` provides both `qemu-aarch64-static` and `qemu-arm-static`.
> `mkrootfs.sh` automatically selects the correct qemu binary based on `TARGET_ARCH`.

### Kernel Handling
For custom kernel integration:
```bash
sudo apt install -y \
    u-boot-tools \
    device-tree-compiler \
    kmod
```

### Verification Tools (Optional)
```bash
sudo apt install -y \
    tree \         # Directory visualization
    pv \           # Progress monitoring
    md5sum         # Checksum validation
```

![structure](https://img.shields.io/badge/Project_Structure-Organized-009688?logo=files&style=flat)

## 📂 File Structure
```
env/
├── custom/          # Custom configurations
│   ├── boot256-ext4root.env
│   ├── boot256-xfsroot.env
│   └── ...
├── linux/           # Linux distributions
│   ├── focal.env    # Ubuntu 20.04
│   ├── jammy-xfce.env  # Ubuntu 22.04 with XFCE
│   ├── trixie-rkmd-new.env        # Debian 13 (arm64)
│   ├── trixie-rkmd-new-armhf.env  # Debian 13 (armhf)
│   └── ...
├── machine/         # Device models
│   ├── h68k.env     # For H68K board
│   ├── h69k-max.env # For H69K-MAX board
│   └── ...
└── soc/             # Chip configurations
    ├── rk3568.env   # RK3568 chipset
    ├── rk3588.env   # RK3588 chipset
    └── ...
```

![components](https://img.shields.io/badge/Upstream_Components-Manual_Upload-009688?logo=archive&style=flat)

## 📂 Core Components Management

### Upstream Directory Structure
```
upstream/
├── bootfs/           # Boot filesystems
│   └── <machine>/    # Per-device boot assets
│       ├── boot.bmp  # Boot logo
│       ├── boot.cmd  # U-Boot commands
│       └── boot.scr  # Compiled boot script
├── bootloader/       # Bootloaders
│   └── <machine>/    # Device-specific binaries
│       ├── idbloader.img
│       └── u-boot.itb
└── kernel/           # Kernel packages
    ├── mainline/     # Mainline kernels
    ├── rk3588/       # RK3588专用内核
    └── rk35xx/       # RK35xx系列专用内核
```

### Kernel Preparation (Manual Steps)
1. **Download Packages** from kernel maintainers
2. **Upload Files** to corresponding directories:
```bash
# Example: Upload RK35xx kernel
cp boot-5.10.160-rk35xx*.tar.gz upstream/kernel/rk35xx/
cp dtb-rockchip-5.10.160-rk35xx*.tar.gz upstream/kernel/rk35xx/
cp modules-5.10.160-rk35xx*.tar.gz upstream/kernel/rk35xx/
```

📦 **Required Packages per Kernel**:
| Package Type          | Naming Pattern                    |
|-----------------------|-----------------------------------|
| Boot Files            | `boot-<version>.tar.gz`           |
| Device Tree Blobs     | `dtb-rockchip-<version>.tar.gz`   |
| Kernel Headers        | `header-<version>.tar.gz`         |
| Kernel Modules        | `modules-<version>.tar.gz`        |

❗ **Important**:  
Kernel versions must match between packages. Example valid set:  
```
boot-5.10.160-rk35xx-flippy-2412a.tar.gz
dtb-rockchip-5.10.160-rk35xx-flippy-2412a.tar.gz
modules-5.10.160-rk35xx-flippy-2412a.tar.gz
```

## 🛠️ Build Instructions

### 1. Create Root File System
```bash
# Syntax: ./mkrootfs.sh <linux-flavor>
sudo ./mkrootfs.sh focal          # Ubuntu 20.04
sudo ./mkrootfs.sh jammy-xfce     # Ubuntu 22.04 with XFCE
sudo ./mkrootfs.sh trixie-rkmd-new-armhf  # Debian 13 for armhf platform
```

🔍 **Parameter Explanation**
`<linux-flavor>` corresponds to `.env` files in `env/linux/` directory. For example:
- `focal` → `env/linux/focal.env`
- `jammy-xfce` → `env/linux/jammy-xfce.env`
- `trixie-rkmd-new-armhf` → `env/linux/trixie-rkmd-new-armhf.env`

🔍 **Target Architecture**
The target architecture is controlled by the `TARGET_ARCH` variable in the env file:
- Defaults to `arm64` when unset (backward compatible)
- Set to `armhf` to build a 32-bit ARM rootfs
- Rootfs of different architectures are output to `build/<DIST_ALIAS>/` without overwriting each other

### 2. Generate Target Image
```bash
# Syntax: ./mkimg.sh <soc> <machine> <linux-flavor> [custom]
sudo ./mkimg.sh rk3568 h68k focal           # Basic usage
sudo ./mkimg.sh rk3588 h69k-max jammy-xfce boot256-ext4root  # With custom config
```

🔍 **Parameter Details**  
| Parameter      | Location               | Example File            | Required |
|----------------|------------------------|-------------------------|----------|
| `<soc>`        | `env/soc/`             | rk3568.env              | Yes      |
| `<machine>`    | `env/machine/`         | h68k.env                | Yes      |
| `<linux-flavor>`| `env/linux/`          | jammy-xfce.env          | Yes      |
| `[custom]`     | `env/custom/`          | boot256-ext4root.env    | Optional |

## 🧩 Configuration Files
All `.env` files use simple key-value format:
```ini
# Example env/linux/focal.env
export DEBOOTSTRAP_MIRROR="http://mirrors.ustc.edu.cn/ubuntu-ports/"
export SOURCES_LIST_WORK="${WORKDIR}/conf/focal/sources.list.work"
export SOURCES_LIST_ORIG="${WORKDIR}/conf/focal/sources.list"
export OS_RELEASE="focal"
export DIST_ALIAS="focal"
```

### Target Architecture Variable `TARGET_ARCH`
| Value   | debootstrap arch | qemu binary            | Native host arch |
|---------|------------------|------------------------|------------------|
| `arm64` | arm64            | qemu-aarch64-static    | aarch64          |
| `armhf` | armhf            | qemu-arm-static        | armv7l           |

Example (armhf platform):
```ini
# Snippet of env/linux/trixie-rkmd-new-armhf.env
export OS_RELEASE="trixie"
export DIST_ALIAS="trixie-rkmd-new-armhf"
export TARGET_ARCH="armhf"
export CHROOT_LOCAL_DEBS_HOME="${WORKDIR}/debs/armhf/trixie"
```

### Local deb Directory Layout
Local debs are organized by architecture and distribution:
```
debs/
├── trixie/          # arm64 local debs
│   └── install.list
└── armhf/
    └── trixie/      # armhf local debs (currently empty, to be added later)
        └── install.list
```

## Actions Usage

This Actions can be used by referencing it in the `.github/workflows/*.yml` cloud compilation script, for example [build-ubuntu.yml](.github/workflows/build-ubuntu.yml). More parameter instructions for Actions can be found in: [README.ACTIONS.md](README.ACTIONS.md).

Recommended to use an ARM64 architecture runner for compilation: `runs-on: ubuntu-24.04-arm`

```yaml
- name: Build Ubuntu
  uses: unifreq/rk-ubuntu-build@main
  env:
    BUILD_TARGET: image
    ENV_MACHINE: e20c_h28k
    ENV_LINUX_FLAVOR: noble-xfce
    ENV_CUSTOM_BOOT: boot256-ext4root
    KERNEL_VERSION_NAME: 6.1.y_6.12.y
```


[切换到中文版](README_CN.md)
