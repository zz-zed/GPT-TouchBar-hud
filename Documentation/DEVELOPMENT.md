# 从源码构建与测试

[返回 README](../README.md) · [贡献指南](../CONTRIBUTING.md) · [原生刘海面板](NotchIsland/README.md) · [Hooks 实验](HOOKS-EXPERIMENT.md)

普通用户请使用 [Release 安装包](https://github.com/zz-zed/GPT-TouchBar-hud/releases/latest)，不需要自行构建。本文中的命令面向开发者，应在 macOS 的仓库根目录执行。

## 构建应用

需要 Xcode Command Line Tools 和支持 Swift 5.8 的工具链。Liquid Glass 实现需要 Xcode 26 及以上 SDK；旧工具链编译经典回退外观。分发 CI 显式选择 Xcode 26.3，最低运行目标仍为 macOS 11。

```bash
git clone https://github.com/zz-zed/GPT-TouchBar-hud.git
cd GPT-TouchBar-hud
scripts/build-app.sh
open "build/GPT TouchBar HUD.app"
```

`build-app.sh` 使用显式 SDK 和 `Resources/Info.plist` 中的最低系统目标，通过 `swiftc` 优化编译并链接主程序与原生 helper，然后分别签名和验证。

默认构建本机架构。只有工具链具备两种架构及对应兼容库时，才使用：

```bash
HUD_BUILD_ARCHS='arm64 x86_64' bash scripts/build-app.sh
```

两种架构的 CI 分别构建；不要把一次本机架构构建描述成通用包。

## 生成 DMG

```bash
scripts/package-dmg.sh
```

本机打包输出：

```text
dist/GPT-TouchBar-HUD-<版本号>.dmg
```

公开 Release 的分架构文件名另带 `arm64` 或 `x86_64` 后缀，见对应发布附件。

## 回归检查

先构建应用，再运行以下检查；其中 Hook 安装检查依赖打包生成的 `build/GPT TouchBar HUD.app/Contents/Helpers/HookEmitter`。

```bash
bash scripts/test-app-migration.sh
bash scripts/test-account-token-usage.sh
bash scripts/test-api-costs.sh
bash scripts/test-token-usage.sh
bash scripts/test-task-status.sh
bash scripts/test-app-update.sh
bash scripts/test-touchbar-layout.sh
bash scripts/test-touchbar.sh
bash scripts/test-design-layout.sh
bash scripts/test-hud-material.sh
bash scripts/test-notch-hud.sh
bash scripts/test-notch-presentation.sh
bash scripts/test-hooks.sh
bash scripts/test-hook-integration.sh
bash scripts/test-hook-installer.sh
```

Hooks 测试使用隔离配置与测试 helper，不会启用用户的 Hooks。真实宿主的信任、执行覆盖和长期准确性仍需单独验证。

## 更新 README 菜单截图

在 macOS 运行 `bash Marketing/capture-readme-menu.sh`。脚本使用固定演示数据，在仓库外的私有目录保存 `original.png`。默认父目录为 `~/Library/Application Support/GPT HUD Private Artwork`，可通过 `HUD_WORK_ROOT` 指定仓库外的其他位置。设备 ICC 只在原图已有明确 Display P3 标记时移除，原件和其余 PNG 块逐字节保留。需要另行审查来源凭证的图会停止处理。

候选图通过公开内容检查，并在 macOS 原生 Display P3、sRGB 渲染中与原图一致后，目录中才会出现 `candidate.png` 和 `previous-public.png`。目视对照这两张图，确认菜单内容和排版后执行：

```bash
bash Marketing/capture-readme-menu.sh promote "<检查目录>"
```

替换前重新核对候选图与原件的对应关系、公开内容和原生渲染。若当前公开图已被其他操作更新，重新生成候选图。原件和上一份公开图留在私有目录供后续核对。

## 本地工作资料

临时分析、原始制作输入和执行报告使用仓库外目录：

```bash
WORK_OUTPUT="$(python3 scripts/private_work.py review)"
```

每次调用生成独立目录，权限为 0700；可通过 `HUD_WORK_ROOT` 指定外部父目录。目录由创建者在用完后清理，避免误删仍需排查的报告。可重建的编译缓存仍使用 `.build/`，不属于公开附件。

DMG 验证、公开版本验包、任务监测 CPU 与可靠性性能报告默认写入外部工作目录。CI/UI 编译对照工具的显式 `--output` 也必须在仓库外；解析符号链接后仍指向仓库的输出会被拒绝。该目录不能用作正式发布附件，公开结论需另行整理并通过发布检查。

任务监测 CPU 对照工具要求显式设置 `HUD_CPU_SOURCE_HOME`，仅使用预先准备的合成或已审脱敏夹具，不再默认读取宿主会话目录。测试程序只接受夹具复制工具生成的隔离标记；输出目录迁移不会使真实会话变成可公开数据。

`experiments/task-status-hooks/` 保留早期可行性工具，不会打入 DMG。正式原生实现位于 `HookCore/` 和 `HookHelper/`，随 App 打包但默认关闭；默认任务状态继续使用本机任务索引和近期日志进行有界推断。

## 刘海模拟与原生预览

`test-notch-presentation.sh` 使用合成屏幕与摄像头几何，验证状态、动画、布局和点击路由。交互预览入口：

```bash
bash scripts/test-notch-presentation.sh --preview --debug-regions
```

预览默认展示 Peek，可显式指定 Compact：

```bash
bash scripts/test-notch-presentation.sh --preview --compact --debug-regions
```

`scripts/debug-notch-hud.sh` 保留为旧渲染器调试入口，当前原生实现以[原生刘海面板文档](NotchIsland/README.md)为准。

原生预览和自动化点击检查可能创建真实测试窗口。测试结束后检查并关闭由本次测试启动的预览与辅助窗口，不要终止用户正常运行的应用。异常退出时也应核对残留测试进程，不应只按包含“HUD”的宽泛进程名批量结束。

模拟测试不等同于实体刘海验收。实体接缝、透明角落点击穿透、全屏、自动隐藏菜单栏、多屏切换和锁屏 / 唤醒需按设备和系统单独验收。

## Liquid Glass 原生预览

预览使用应用中的浮窗与刘海视图，所有数据均为演示，不创建账号连接、Hooks 或更新服务：

```bash
bash scripts/test-hud-material.sh --preview
```

可切换系统 / 经典材质、明暗外观、中英文、窄屏和刘海实色回退，并打开外观设置预览。“真实浮窗”使用正式透明 NSPanel；在浮窗上右键可返回预览。退出预览后删除隔离的测试偏好域。`--preview` 生成独立标识的 `Liquid Glass Preview.app`，不替换已安装应用。

材质回退见 [HUDAppearance.swift](../Sources/HUDAppearance.swift)；真实系统材质、刘海接缝、多屏与辅助功能行为需按运行环境验证。

## Touch Bar 冒烟检查

真实 system-modal 检查需要图形会话与兼容系统，会短暂呈现 Touch Bar：

```bash
bash scripts/test-touchbar.sh --smoke-system
```

请区分布局测试、真实系统接口检查与不同硬件的实际可用性。

## 发布与文档维护

发布步骤、产物校验和恢复方式见[发布流程](RELEASING.md)。双架构构建及签名检查不等于 Apple 公证，也不能替代最低系统版本和完整自动更新链路的实机验证。

`scripts/publish-release.py` 通过 GraphQL 按标签识别草稿，创建草稿后保留返回的 release ID，后续按 ID 读取和上传附件。仅对暂不可见的读取和附件列表尚未完整的情况进行最多 5 次读取，间隔为 1、2、4、8 秒；权限、身份、说明或附件冲突会立即停止，创建、上传和公开发布的写请求不自动重试。重跑时先核对已有附件，避免重复创建或覆盖。发布流程回归使用 `bash scripts/test-release-workflows.sh`，全部为离线合成数据检查。

README 应描述已发布、可供普通用户使用的能力；仅源码可用的功能需要明确标注，不应混入默认安装体验。版本专属变化放在 Release 与 `RELEASE_NOTES.md`，避免在首页重复维护构建号和历史迁移细节。

修改默认值时，同时核对首次运行、已有偏好、隐藏状态和截图说明。移动文档时检查相对链接、标题锚点、图片引用和代码块；更改文档不代表重新执行了应用测试。
