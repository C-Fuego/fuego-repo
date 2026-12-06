# 构建策略（Build Strategy）

每个软件包在 `update.toml` 中声明 `strategy`，自动重建调度据此决定"这个包的漂移该重建、该等上游、还是该忽略"。机制与判据的单一实现在 `scripts/lib/build-strategy.sh`。

## 四类策略

| 策略 | 含义 | 重建触发 |
|---|---|---|
| `source` | 从源码编译（含 AUR 镜像 + overlay）。payload 由本仓库构建 | 依赖 pkgver 漂移 → 重建；SONAME 断裂 → 重建（urgent，绕过冷却） |
| `vcs` | 从 Git 构建，`pkgver()` 在 makepkg 时解析版本 | 同 `source`；发布闸门对解析出的 pkgver 有放行例外（`verify-publish-inputs.sh`） |
| `binary` | 原样重打包上游预编译产物（Arch 资产 / tarball / AppImage / 预编译 zip）。本仓库不编译、不重链任何字节 | 版本漂移与 SONAME 断裂都只报告（NOTE / UPSTREAM），等上游新资产，不 dispatch |
| `data` | 纯数据 / 规则集 / 静态资产（`arch=('any')`，不受系统 ABI 影响） | 同 `binary` |

## 文件格式

`packages/<name>/update.toml` 中的顶层 `strategy` 字段与更新方式 `track` 独立。

```toml
strategy = "binary"
# Repacks upstream's prebuilt Arch asset verbatim; drift waits for a new
# upstream asset.
```

旧版 `.build-strategy` 读取第一个非空、非 `#` 行。两个格式均接受旧名称 `binary-repack` 作为 `binary` 的别名，新声明使用 `binary`。

## 包归类（25 个包）

| 策略 | 包 |
|---|---|
| `source` | fcitx5-wetypex, flyline, folia-major, folia-rust, mpeghdec, quirc, repo-manager, umbriel-fork, zbonsai, zclock, zeraora, ziglet, zlolcat, zmatrix, zpipes |
| `vcs` | linuxqq-wayland-fix-git, luciole-git, shorin-contrib-git, shorin-pac-git, svt-jpeg-xs-git |
| `binary` | dsh-desktop-linux-bin, fuego-repo-keyring, magpie-bin, steamcommunity302, uu-remote-linux-bin |
| `data` | ttf-jetbrains-maple-mono-xx-xx-xx |

`ttf-jetbrains-maple-mono-xx-xx-xx` 归 `data` 的依据：`arch=('any')`、source 是上游 release 里预构建的字体 zip、`package()` 只把 `.ttf` 与许可证拷进 `$pkgdir`，没有任何编译步骤。

## 消费点（三层）

1. **依赖版本漂移**（`check-dependency-drift.sh`）：`binary`/`data` 的 pkgver 漂移降级为 `NOTE`（SUMMARY 计数 `repack_only=`），不进 stale.txt；
2. **SONAME 断裂**（`check-repository-sonames.sh`）：同类包降级为 `UPSTREAM` 标签，不进 stale.txt、不作为 urgent 绕过冷却；
3. **dispatch**（`dispatch-stale-rebuilds.sh`）：防御性第二道——即使 stale 列表被其它路径塞入，`binary`/`data` 也被 `IGNORE`。

## Fail-safe 方向（重要）

只有**明确声明**的 `binary`/`data` 才降级为"等上游"。策略文件缺失、非法或未知时一律按**可本地重建**处理——宁可多一次重建，不可漏一次真实修复。判据集中在 `build_strategy_defers_to_upstream`，三个消费点共用。

"策略文件必须存在且合法"由 `check-package-manifests.py` 在合并前强制（pre-commit + check.yml），因此运行时的 fail-safe 分支只防御外部路径，不防仓库内遗漏。

## 校验规则

`check-package-manifests.py`：

- 每包必须声明策略（优先读取 `update.toml`，兼容旧版 `.build-strategy`）；
- 值必须是四者之一；
- 与 PKGBUILD 特征交叉验证：`vcs` ⇒ 必须有 `pkgver()`；`binary` ⇒ 必须没有 `pkgver()`。

## 与 `.pkgrel-floor-skip` 的关系

`binary` 描述调度行为。`.pkgrel-floor-skip` 用于豁免 pkgrel 抬档。`dsh-desktop-linux-bin` 未声明此豁免，使用常规的 pkgrel 策略。

## 测试

`tests/test-build-strategy.sh`（lib 解析、fail-safe 判据、真实树 15/15、成员集合）、`tests/test_package_manifests.py` 的 build-strategy 契约 5 用例、`tests/test-dispatch-stale-rebuilds.sh` 的 IGNORE 与 dispatch 列表断言。
