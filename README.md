# Droidspaces 软件包构建

本仓库为 Droidspaces 容器构建并分发 ARM64 发行版软件包、运行期管理工具 [Droidspaces TUI](scripts/tui/README.md)、校验清单与 CNB 国内镜像。

## 产物总览

| 类别 | 固定 Release 标签 | 覆盖发行版（ARM64） | 触发方式 | 安装入口 |
| --- | --- | --- | --- | --- |
| Wayland 桌面组件（Anland：KDE / GNOME / Niri / Hyprland / Mango / Denial；Zygone：Niri / Hyprland / Mango / Denial） | `anland-<组件>-packages`（固定 Tag 保持不变） | Anland：Ubuntu 26.04、Debian 13、Fedora 43/44/45、Arch Linux ARM；Zygone：Niri（Ubuntu 26.04 / Debian 13）、Hyprland（Fedora 43/44/45）、Mango（全 6 发行版）、Denial（全 6 发行版，`winit` 嵌套 Wayland 后端） | 每日 08:00（UTC+8）/ 手动 | `Gold-bug-tui.tar.gz` 中的 `install-anland-*.sh`、`install-zygone-compositor.sh` |
| Next Session Wayland | `anland-session-packages`（固定 Tag 保持不变） | Ubuntu 26.04、Debian 13、Fedora 43/44/45、Arch Linux ARM | 每日 08:00（UTC+8）/ 手动 | `Gold-bug-tui.tar.gz` 中的 `install-anland-next.sh` |
| Mesa + 视频编解码（VA-API） | `mesa-for-android-container` | Debian 12/13、Ubuntu 24.04/25.10（历史版本）/26.04、Fedora 43/44/45、Arch Linux ARM | 手动 | `install-mesa.sh` |
| Hangover Wine | `hangover-wine-packages` | Ubuntu 24.04/25.10/26.04、Debian 13、Fedora 43/44/45、Arch Linux ARM | 每周日 10:00（UTC+8）/ 手动 | `install-hangover-wine.sh` |
| Wine 开源替代字体 | `winefonts` | 通用（与发行版无关） | 本地脚本发布 | `install-winefonts.sh` |
| Mission Center 系统监控器 | `mission-center-packages` | Debian 13、Ubuntu 25.10/26.04、Fedora 43/44/45、Arch Linux ARM | 手动 | 直接下载 `.deb` / `.rpm` / `.pkg.tar.zst` 或 `install-mission-center.sh` / `dstui` |
| systemd 257 旧内核兼容包 | `systemd257-packages` | Ubuntu 26.04、Fedora 43/44/45、Arch Linux ARM | 手动 | 由 RootFS 构建期 `systemd257.sh` 消费 |
| Droidspaces TUI 与受管脚本 | `Gold-bug-tui` | 通用（覆盖上述受支持发行版） | 手动 | `install-tui.sh` / `droidspaces-tui` |

所有 CI 构建均使用 `ubuntu-24.04-arm` 原生 ARM64 runner（在目标发行版容器内编译）或 `ubuntu-26.04` 协调 runner。

## 源码来源与工作流

| 工作流 / 脚本 | 说明 | 默认源码来源 |
| --- | --- | --- |
| **构建 Wayland 桌面软件包**（`build-anland-packages.yml` + `build-anland-compositor.yml` + `build-zygone-compositor.yml`） | Anland 七条流水线与 Zygone 合成器四条流水线独立并行构建（`zygone-denial` 复用 `anland-denial-packages` 中的预编译 Flutter 引擎与 Shell 资产），复用同一批固定 Release Tag（`anland-*-packages` / `anland-session-packages`，标签名保持不变）。Anland 合成器资产与 Zygone 资产（`zygone-<组件>-*`、`zygone-<组件>-manifest`、`zygone-<组件>-SHA256SUMS`）在同一 Release 内独立共存，通过 `scripts/merge-release-notes.py` 的标记区块互不覆盖；Anland 包包含配套 patched Xwayland，Zygone 包不修改或替换系统 Xwayland。 | Anland 桌面组件：`https://github.com/SuperTurtleDev/anland.git` 的 `legacy` 分支；Next session：`main` 分支；Zygone 合成器：上游 `niri-wm/niri` + `xwayland-satellite`、`hyprwm/Hyprland` 栈 + `xdg-desktop-portal-hyprland`、`DreamMaoMao/mango` + `wlroots`（启用 `wayland,drm,libinput`）+ `scenefx`、`denialwm/denial` + `patches/denial-winit/`（`--backend winit`）。 |
| **分发 Mesa for Android Container**（`distribute-mesa.yml`） | 按版本号去重分发上游 Mesa 资产（保留所选版本及此前最多两个不同版本号），可选补充构建上游未提供的 Debian 12（bookworm）ARM64 资产（默认跳过并复用上次发布），同时同步 `msm_drm_drv_video.so` VA-API 驱动，生成 `mesa-distribution-manifest` 与 `mesa-versions-manifest`。 | Mesa：`https://github.com/lfdevs/mesa-for-android-container`；媒体解码：`https://github.com/Goldzxcbug/droidspaces-media-decode`。 |
| **构建 Hangover Wine 软件包**（`build-wine.yml` + `build-wine-core.yml` + `build-wine-release.yml`） | 生产入口仅允许从 `main` 触发：先以只读权限调用 `build-wine-core.yml` 构建各发行版 ARM64 原生 Hangover Wine 包，构建成功后由独立写权限的 `build-wine-release.yml` 更新滚动发布与 `hangover-wine-manifest`；支持 `all` 或替换单个平台；版本、DXVK 提交与组件来源来自核心仓库的 `version.env`/子模块，清单为目标级记录源码与组件 SHA。 | `https://github.com/Goldzxcbug/hangover.git` 的 `droidspaces` 分支（候选验证使用 `dev` 分支）。 |
| **测试构建 Hangover Wine 软件包（不发布）**（`build-wine-test.yml`） | 只读权限、无发布/标签/CNB 步骤，复用同一构建逻辑上传测试 artifact；可手动指定任意远端仓库与 ref。 | 默认 `https://github.com/Goldzxcbug/hangover.git` 的 `dev` 分支；推送 `hangover-goldzxcbug` 分支也会触发。 |
| **构建 Mission Center 软件包**（`build-mission-center.yml`） | 在目标发行版容器内原生编译并直接发布可安装的 `.deb` / `.rpm` / `.pkg.tar.zst` 原生包、独立 `install-mission-center.sh` 与 `mission-center-manifest`。 | `https://github.com/Goldzxcbug/mission-center.git` 的 `main` 分支（含容器与移动端 SoC 硬件适配）。 |
| **Wine 开源替代字体**（`scripts/prepare-winefonts.sh`、`scripts/publish-winefonts.sh`） | 在本地从开源字体目录打包最高压缩率 `tar.xz`、校验 `FONT-LICENSES.tsv` 许可证清单，并发布 `winefonts` Release 与 `winefonts-manifest`。 | 由本地字体目录及 `FONT-LICENSES.tsv` 指定。 |
| **构建 systemd 257 软件包**（`build-packages.yml`） | 应用 `patches/` 中的 Droidspaces 旧内核及新工具链兼容补丁，按发行版原生格式构建完整 systemd 257 包族并生成 `SHA256SUMS`。 | 各目标发行版原生打包规则与 `patches/*.patch`。 |
| **发布 Droidspaces TUI**（`publish-tui.yml`） | 对 `scripts/package-tui.sh`、`scripts/render-standalone-installer.sh` 与 `scripts/tui/` 执行 `bash -n` 及 `shellcheck -S error` 检查，打包发布 `Gold-bug-tui.tar.gz`、`install-tui.sh` 与 `Gold-bug-tui-manifest`。 | 本仓库 `main` 分支的 `scripts/tui/`。 |
| **同步 GitHub Release 到 CNB**（`sync-cnb-release.yml`） | 手动同步单个或全部 GitHub Release 到 CNB 国内镜像。 | 当前仓库已发布的 GitHub Release。 |
| **清理过期 Actions 运行记录**（`cleanup-actions.yml`） | 按保留天数清理已完成的工作流运行记录与关联 artifact，默认 `dry_run: true`。 | — |

手动运行构建工作流时可按输入参数覆盖源码仓库或 ref。新增 Anland producer 配方、`producers/common/` 或共享源码修改应先提交并推送到所选 ref；Actions 从该远端提交读取源码和检查配方。

Hangover 来源迁移、测试路径、正式切换与回滚手册见 [docs/hangover-goldzxcbug.md](docs/hangover-goldzxcbug.md)。

## 安装与发布约定

### 使用 Droidspaces TUI（推荐）

从 `Gold-bug-tui` Release 下载独立引导安装器 `install-tui.sh` 安装完整 TUI、所有组件安装器与共享库，详见 [Droidspaces TUI 文档](scripts/tui/README.md)：

```bash
curl -fsSLO https://github.com/Goldzxcbug/droidspaces-package/releases/download/Gold-bug-tui/install-tui.sh
sudo bash install-tui.sh --source github
```

### 从组件 Release 直接安装

- **Wayland 桌面组件（Anland / Zygone）**：从对应固定 Release（Tag 仍为 `anland-<组件>-packages` 或 `anland-session-packages`）或 `Gold-bug-tui` 下载 `Gold-bug-tui.tar.gz`，保持解压后的 `tui/` 和 `tui/lib/` 目录完整：
  ```bash
  tar -xzf Gold-bug-tui.tar.gz
  # 安装 Anland 补丁组件
  sudo bash tui/install-anland-niri.sh --1
  # 或安装 Zygone 原版预编译合成器（不替换系统 Xwayland）
  sudo bash tui/install-zygone-compositor.sh niri --1
  ```
- **Mesa / Hangover Wine / Wine 字体**：可直接使用 TUI，也可从对应 Release 下载独立渲染好的单文件脚本（发布时通过 `scripts/render-standalone-installer.sh` 自动内联 `lib/operation-common.sh`）运行，例如 `sudo bash install-mesa.sh --1`。

安装器通用参数：`-1`/`--1`、`-2`/`--2`、`-3`/`--3` 分别选择 GitHub、`gh-proxy.com` 代理和 CNB，`--uninstall` 用于卸载。

### 清单、共享库与 CNB 同步

- **共享库**：`scripts/tui/lib/` 中的共享函数（事务锁与备份恢复 `operation-common.sh` 及 Anland 共用库 `anland-*.sh`）随 `Gold-bug-tui.tar.gz` 一起打包发布，系统安装目标为 `/usr/local/lib/droidspaces/tui/`。RootFS 构建通过 `sync-tui.sh` 下载校验同一压缩包并安装到容器内。
- **校验清单**：Anland 桌面归档目录为 `anland-<组件>-packages/<小写平台>/`，由 `anland-<组件>-manifest` 映射附件与摘要（Niri、Hyprland、Mango、Denial 和 Next session 同时提供 `SHA256SUMS`）；Zygone 原版合成器归档目录为 `zygone-<组件>-packages/<小写平台>/`，由同一 `anland-<组件>-packages` Release 内的 `zygone-<组件>-manifest` 与 `zygone-<组件>-SHA256SUMS` 独立校验；Mesa、Hangover Wine 与 Wine 字体均附带各自 manifest 供 GitHub/CNB 校验；沿用的旧包保留自身构建信息。所有固定 Release Tag 均保持不变。
- **CNB 同步**：所有自动发布工作流默认同步到 CNB，需要配置仓库 Secret `CNB_TOKEN` 和 Variable `CNB_REPO`，手动触发时可关闭 `publish_cnb`。
