# Hangover 迁移到 Goldzxcbug/hangover 操作手册

本文件记录 `droidspaces-package` 的 Hangover 构建来源迁移、测试和回滚方式。
本轮只做本地分支代码修改，不推送、不发布、不修改正式 Release。

## 分支与状态

- 核心仓库 `/home/gold/文档/仓库/hangover`：本地 `dev` 分支已完成第一版迁移
  （`version.env`、`scripts/version.sh`、补丁体系、Wine 默认配置、Ubuntu
  25.10/Fedora 43/Arch 打包规则、只读校验工作流）。`master` 未改动。
- 打包仓库 `/home/gold/文档/仓库/droidspaces-package`：本地工作分支
  `hangover-goldzxcbug` 已将 Hangover 默认来源切到
  `https://github.com/Goldzxcbug/hangover.git`，并拆分出只读测试工作流。
  `main` 未改动。
- 当前**只完成代码修改与本地静态/脚本测试**；ARM64 包构建、实机 Wine
  前缀验证、正式发布均未执行。

## 候选基线提醒

生产旧包来自 `mikugirls/hangover@237a7ac`，其 Wine 子模块实际是
Wine 11.17。当前 `Goldzxcbug/hangover` 候选基线是 Wine 12.0-rc3
（`4ddf1ba`）、FEX 2612.1（`d4cfb137`）和 Box64 v0.4.4（`2f130fab`）。
这包含一次 Wine 基线升级，不只是仓库地址替换；在 ARM64 实机验证通过前
不要把 `droidspaces` 分支视为已验证稳定版本。

## 版本与元数据

核心仓库 `version.env` 是唯一版本源，当前值：

```text
HANGOVER_BASE_VERSION=12.0-rc3
DROIDSPACES_REVISION=1
DXVK_REPO=https://github.com/mikugirls/dxvk.git
DXVK_COMMIT=1db13be41b2efcd19304036fd370019a0443f63f
```

`build-wine-core.yml` 的 `prepare` 作业从候选提交读取 `version.env` 并调用
`scripts/version.sh`，输出：

| 字段 | 示例 | 用途 |
| --- | --- | --- |
| `hangover_version` | `12.0-rc3-ds.1` | 归档文件名、清单、安装器记录的版本 |
| `deb_version` | `12.0~rc3~ds.1` | 全部 DEB 包版本 |
| `rpm_version` | `12.0~rc3~ds.1` | RPM `Version` |
| `arch_version` | `12.0rc3.ds.1` | PKGBUILD `pkgver` |

旧来源兼容路径只在候选源码缺少 `version.env` 时按既有 `hangover-*` 标签
推导；缺少标签会直接失败，不再回落到 `0~git`。

DXVK 不再检出浮动 `main`，而是按 `version.env` 的完整 SHA 检出；
`/usr/share/hangover/dxvk/version` 与 Wine 前缀中的
`.hangover-dxvk-version` 都包含 `commit=<sha>`，版本字符串相同但 SHA
变化时也会触发前缀 DLL 更新。旧滚动清单没有记录当时的 DXVK 精确提交，
因此首个候选固定为迁移时观察到的 `mikugirls/dxvk` `main` 头
`1db13be41b2efcd19304036fd370019a0443f63f`（`RELEASE` 3.1），尚未做实机验证。

## 构建来源与测试路径

- `.github/workflows/build-wine.yml`：生产入口。仅允许 `main` 触发，
  构建作业只读，`permissions: contents: write` 仅在发布作业使用；调度每周日运行，
  预算 `all` 时要求 8 个目标全部新构建成功，任何目标失败都不会更新滚动
  发布。`publish_cnb` 只控制 CNB 同步。
- `.github/workflows/build-wine-core.yml`：只读可复用构建核心，只声明
  `contents: read` 且不接收发布 token 或 CNB secret，通过
  `workflow_call` outputs 暴露版本与组件提交。
- `.github/workflows/build-wine-release.yml`：独立写权限可复用发布工作流，
  只在构建成功后更新滚动发布并可选同步 CNB。
- `.github/workflows/build-wine-test.yml`：只读测试工作流，只调用只读构建核心，
  不接收发布 secret，只上传 Actions artifact；
  推送 `hangover-goldzxcbug` 分支或手动触发（若文件已在默认分支）即可运行，
  可指定候选仓库和 ref。

发布逻辑从核心拆出，是因为 GitHub 在启动可复用工作流前会校验被调用工作流
所有作业的权限不得超过调用方；若只读测试入口调用的工作流内部声明了
`contents: write` 作业，整个运行会在创建任何作业前以 `startup_failure`
失败。拆成只读构建与独立发布两个可复用工作流后，测试入口保持严格只读，
生产入口仅在构建成功后的发布作业授予写权限。

清单保持 `format=1`、`release_tag=hangover-wine-packages`、目标资产行与
`${target}_sha256` 不变，安装器兼容性不变；新增目标级字段记录
`hangover_repo/ref/commit/version`、`deb/rpm/arch_version`、
`droidspaces_revision`、`wine/fex/box64_commit`、`dxvk_repo/commit/version`、
`packaging_commit` 和 `build_time`。单目标重建沿用旧包时会保留旧清单中的
目标级元数据，而不是覆盖成新提交信息。

## 打包步骤变化

- Wine：先应用核心仓库 `patches/wine/`（NTSync 兼容头），再调用核心仓库
  `scripts/apply-wine-defaults.sh` 注入 Wayland 优先、X11 回退和字体替换；
  旧来源没有脚本时保留迁移期兼容内联逻辑。
- 运行库：FEX/Box64 检出后按组件应用核心仓库补丁（当前为空目录）。
- Fedora/Arch：从同次构建的 Ubuntu 22.04 运行库 DEB 中提取
  `libarm64ecfex.so`、`libwow64fex.so`，校验 AArch64 ELF 后安装到
  `/usr/lib/wine/aarch64-unix/`；RPM spec 与 PKGBUILD 的项目地址改为
  `https://github.com/Goldzxcbug/hangover`，并在打包后检查 5 个运行库文件。
- Debian/Ubuntu：四包版本统一使用 `deb_version`；Wine 包名提取同步改为
  `hangover-wine_${DEB_VERSION}_arm64.deb`。

## 本地验证

已完成的本机验证（x86_64 Manjaro，无 Docker、无 ARM64）：

```bash
cd /home/gold/文档/仓库/hangover
bash scripts/tests/run.sh
bash scripts/check-packaging.sh
git diff --check

cd /home/gold/文档/仓库/droidspaces-package
python3 scripts/tests/test-hangover-workflows.py
bash scripts/render-standalone-installer.sh \
  scripts/tui/install-hangover-wine.sh /tmp/install-hangover-wine.sh
bash -n /tmp/install-hangover-wine.sh
```

未能在本机执行：ARM64 Docker 目标发行版构建、`.deb/.rpm/.pkg.tar.*` 成品
内容检查、真机 Wine 前缀/DXVK/FEX/NTSync 测试、GitHub/CNB 发布。
Debian 版本排序因本机没有 `dpkg`，用 Debian 比较规则脚本校验并打印了
可复现的 `dpkg --compare-versions` 命令；RPM 与 Arch 已分别用
`rpm.vercmp` 和 `vercmp` 实测。

## 正式切换步骤（需人工授权）

1. 推送核心仓库 `dev` 分支和打包仓库 `hangover-goldzxcbug` 分支。
2. 在打包仓库触发 `build-wine-test.yml`，验证全部 8 个目标构建产物、
   包内容与架构，并在 ARM64 设备上做新装/升级/降级/卸载和 Wine 前缀测试。
3. 验证通过后，将核心仓库 `dev` 晋级到 `droidspaces` 分支。
4. 保存当前线上全部归档、安装器、清单、摘要以及必要的前缀备份。
5. 合并打包仓库工作分支到 `main`（或确认工作流默认 ref 指向已验证提交），
   首次先用单一目标和全部目标各做一次核对，再恢复正常周构建。

## 回滚步骤

- 代码回滚：在打包仓库将 `main` 恢复到迁移前提交，核心仓库保持
  `master`/旧来源不变，不强制推送历史。
- 发布回滚：切换前保存的归档、`install-hangover-wine.sh` 和
  `hangover-wine-manifest` 重新上传到 `hangover-wine-packages`；安装器会按
  清单选择旧归档。若只需来源回退，将生产工作流默认
  `hangover_repo`/`hangover_ref` 改回旧来源的已验证提交，并用测试工作流
  验证后再恢复定时构建。
- 用户前缀：删除/替换 `/var/lib/droidspaces-tui/components/hangover.version`
  不会自动回退 Wine 前缀；需要时先卸载旧包、恢复前缀备份后再安装旧包。
