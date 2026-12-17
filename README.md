Kernarium
===

通过 [User-mode Linux](https://en.wikipedia.org/wiki/User-mode_Linux) 的魔法，在 iOS 上原生运行一个真正的 Linux 内核。

> **Jonny 维护说明**：本仓库是 [imxieyi/Kernarium](https://github.com/imxieyi/Kernarium) 的 fork，中文说明由 Jonny-Zhou 整理翻译。项目原作者为 imxieyi，版权与许可证归属见文末「许可证」一节。

## 应用

### Andarium

该应用曾在 App Store 上架，后因违反 App Review Guidelines 被苹果下架：

```
Guideline 2.5.2 & 1.1 - Performance - Software Requirements


We noticed that the app includes functionality that isn’t focused on the experience for supported Apple platforms.


Specifically, your app allows users to replicate Android operating systems on iOS platforms.
```

这款基于 Kernarium 运行时构建的安卓模拟器应用**已无法**在 App Store 下载。源码位于 [`Andarium/`](/Andarium/)。

#### 侧载

你可以用 [AltStore](https://altstore.io)（[Jonny 的 fork](https://github.com/Jonny-Zhou/AltStore)）或 [SideStore](https://sidestore.io)（[Jonny 的 fork](https://github.com/Jonny-Zhou/SideStore)）侧载该应用。

最简单的方式是添加软件源，这样更新会出现在 AltStore 或 SideStore 中：

```
https://raw.githubusercontent.com/Jonny-Zhou/Kernarium/main/sideload/source.json
```

也可以手动从[发布页](https://github.com/Jonny-Zhou/Kernarium/releases)安装 IPA（目前的构建来自[上游发布](https://github.com/imxieyi/Kernarium/releases)）：

1. 在设备上下载 `Andarium-<version>.ipa`，约 1 GB。
2. 打开 AltStore 或 SideStore，在**我的应用**中点 `+` 并选择该 IPA。

几点须知：

- 需要 iOS 26 或更高版本。
- 免费 Apple ID 可用，但应用 7 天后过期，需要在 AltStore 或 SideStore 中刷新。
- 使用免费 Apple ID 时，安卓可用内存较少，除非你的工具保留了内存上限提升：AltStore 2.2 或更高版本会保留，SideStore 默认不会。
- JIT 是可选的，会自动开启。如需使用，在 StikDebug 中为 Andarium 指定一次通用脚本，然后从 StikDebug 打开 Andarium。
- 手动更新时，用同一 Apple ID、同一工具安装新 IPA 即可。它会替换旧版本并保留你的虚拟机。

### Kernarium

一款通用 Linux 模拟器应用，可运行各种 Linux 发行版。目前仍处于早期开发阶段，尚未准备好发布。源码位于 [`Kernarium/`](/Kernarium/)。

## 概览

User-mode Linux 内核被编译为原生 arm64 代码，再链接到一个 iOS 运行时框架。内核原生运行，无需模拟。用户态程序使用类似 [iSH](https://github.com/ish-app/ish) 的线程化解释器模拟，支持 SMP。客户机 GPU 加速由 [KosmicKrisp](https://docs.mesa3d.org/drivers/kosmickrisp.html) 提供，它是一个将 Vulkan 转译到 Metal 的转译层。

这种模拟器架构介于全系统模拟器（如 [UTM](https://github.com/utmapp/UTM)）和全用户态模拟器（如 [iSH](https://github.com/ish-app/ish)）之间。它结合了真实 Linux 内核与只需模拟用户态代码的用户态模拟器的优点。在现代 iOS 设备上，它能以不错的速度运行高级工作负载，包括 Docker 容器、Linux 桌面、Wine/Proton 以及完整的安卓系统。

## 功能

- 内核
    - Linux 与安卓客户机均使用主线 6.18 LTS 内核
    - 支持大多数内核特性，包括命名空间、SELinux 等
- CPU 模拟
    - 支持 `arm64`、`arm32`、`x86_64` 客户机指令
    - 解释执行与 JIT 两种执行模式
- GPU 加速
    - 通过 [KosmicKrisp](https://docs.mesa3d.org/drivers/kosmickrisp.html) 支持 Vulkan 1.4
    - 通过 [Zink](https://docs.mesa3d.org/drivers/zink.html) 支持 OpenGL 4.6 与 GLES 3.2
    - 通过 [VideoToolbox](https://developer.apple.com/documentation/videotoolbox) 支持硬件视频编解码（H.264、HEVC；VP9 解码）
- 存储
    - 通过 UBD 驱动支持虚拟磁盘，支持 discard
    - 支持任意 Linux 文件系统，包括 ext2/3/4、erofs、xfs 等
    - 支持 loop 设备与 FUSE
- 网络
    - 完整的 Linux 网络栈
    - 通过 [libslirp](https://gitlab.freedesktop.org/slirp/libslirp) 提供客户机网络访问

## 构建或嵌入

如果你想构建本项目，或将其运行时嵌入其他应用，把你的编程智能体指向本仓库即可。智能体指南是 [`AGENTS.md`](/AGENTS.md)，文档位于 [`docs/`](/docs/)。

构建安卓系统镜像需要一台强大的远程 x86_64 Linux 构建机（[要求](https://source.android.com/docs/setup/start/requirements)）。也可以从[发布页](https://github.com/imxieyi/Kernarium/releases)下载预构建镜像，再让你的编程智能体指向它。

## 许可证

本项目采用 GPL-2.0-or-later 许可证，文件 SPDX 头另有说明的除外；见 [`LICENSES/`](/LICENSES/)。

项目原作者：imxieyi（上游仓库 [imxieyi/Kernarium](https://github.com/imxieyi/Kernarium)）。
