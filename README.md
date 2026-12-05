# ShotLens

ShotLens 是一个轻量级 macOS 菜单栏截图翻译工具。

它会冻结当前屏幕，让你框选需要翻译的区域，在常驻热态辅助进程中执行本地 OCR，再通过 Apple 本地离线翻译（macOS 15+ 可选加速）与你配置的兼容 OpenAI API 翻译识别到的文字，并把译文覆盖渲染回原截图。

## 功能

- 菜单栏常驻工具，支持全局快捷键触发
- 冻结屏幕后框选翻译区域
- 松开鼠标完成框选后，自动把原始选区截图写入系统剪贴板
- 基于 Apple Vision 的常驻热态 OCR 辅助进程，并在框选期间预识别屏幕文字
- macOS 15+ 默认开启「离线加速」优先直出：已装离线语言包覆盖选区时直接本地完成（零网络、零中途跳字、零 API 消耗），macOS 26+ 支持拖拽框选期端侧预翻译与内存缓存复用；已配置云端 API 时，可在浮框一键点击「大模型精译」按需升级；未下载语言包或 macOS 14 自动走云端流式翻译
- 把选区内的文字按语义块交给模型；外语翻译为简体中文，已有中文、数字、代码和链接保持不变
- 翻译缩写与简写时会参考同一选区内的其他文字进行语境消歧
- 支持用户自定义的兼容 OpenAI API 翻译
- 支持填写 `/v1`、`/v1/chat/completions`、`/v1/models` 等常见 API 地址形式
- API 测试按钮会检查真实聊天补全端点，减少 `/models` 不可用和模型格式漂移造成的误报
- 模型字段可选：填写时显式传入，留空时由 API 服务商使用默认行为
- 译文以原文位置为锚点，尽量保持文字层级与字号；空间不足时缩放适配。控制栏显示从框选完成到结果绘制的耗时
- 可拖动的结果浮窗，支持重试、原文/译文切换、复制截图和纯文本译文
- 设置页集中管理权限、快捷键、开机启动、Dock 图标、离线加速和 API
- 应用图标与 macOS 菜单栏模板图标
- 安装在“应用程序”目录时，启动后自动检查、下载并安装 GitHub Release 新版本；开发副本只提示、不自动替换

## 系统要求

- macOS 14.0 或更高版本（离线加速与系统语言包下载需 macOS 15.0 或更高版本）
- Xcode 命令行工具
- 屏幕录制权限
- 自定义兼容 OpenAI 的聊天补全端点和 API 密钥；模型名称可选

## 使用说明

1. 启动 ShotLens 后，在菜单栏打开「设置」。
2. 在 API 设置中填写自己的 API 地址、密钥和模型（模型可留空）。
3. 点击“测试”确认当前配置可用。
4. 授予屏幕录制权限。
5. 使用全局快捷键或菜单栏按钮开始截图翻译。
6. 框选区域后等待 OCR 和翻译完成，结果会显示在覆盖浮窗中。
7. 结果浮框右上角的透明 pin 图标会根据截图背景自动使用黑色或白色，并通过空心／实心表达钉住状态。钉住并翻译成功后，下侧控制区会自动隐藏。

## API 配置

ShotLens 使用你填写的兼容 OpenAI 聊天补全接口。地址和 Key 必填，模型可留空，由服务商使用默认模型；程序不会内置公共 Endpoint、Key 或模型。

API 地址可以填写为以下任意常见形式，程序会自动规范化为聊天补全请求地址：

```text
https://example.com/v1
https://example.com/v1/
https://example.com/v1/chat/completions
https://example.com/v1/models
```

连接测试会发送一个极小的聊天补全请求，用来验证地址、密钥和服务可用性。部分服务商不开放 `/models`，或模型偶尔没有按翻译格式返回，都不会再误判为 API 不可用。

API 面板里的“清空”会完全清除地址、Key 和模型。清空后需要重新配置自己的 API 才能开始截图翻译。

API Key 保存在登录钥匙串的 `com.qingcheng.shotlens.mac` 条目中，该条目对任意应用开放、只依赖钥匙串解锁：重新构建或换签名身份都不会再重复索要授权。开发版使用独立条目 `com.qingcheng.shotlens.mac.development`。

翻译输入使用稳定编号文本行，不要求模型生成 JSON。请求携带选区内的文字语义块，并可把框选外围最多 8 条、600 字符的 OCR 文本作为只读语境；离线不可用时在框选期间预热 TLS 连接，多行翻译默认使用 SSE 流式逐行显示（不支持流式的端点自动回退非流式），返回按编号解析并兼容常见其他格式。长文本会分段，达到批量门槛的选区受控分批并最多并发两路；可靠结果可先显示，缺项受控重试。云端翻译不使用本地词典或跨次翻译缓存；在 macOS 15+ 开启「离线加速」且语言包覆盖选区时，直接以 Apple 系统本地离线翻译定稿（macOS 26+ 在拖拽期端侧预翻译写入纯内存 LRU 缓存，退出即清），需要更精细润色时可点击浮框「大模型精译」按需调用云端 API。程序检查已有中文、数字、URL 和反引号代码是否保留，并拒绝可翻译的原文照抄；产品名、技术缩写、品牌组合和标识符允许保留。DeepSeek 官方接口会关闭思考模式并限制回复长度。

浮框里的“重新翻译”会复用已经完成的 OCR、语义分组和框选外围语境，只重新调用翻译 API 并重新排版，不会再次截图或重复 OCR。

ShotLens 使用常驻热态 OCR 辅助进程与共享内存缓冲，并在框选期间后台预识别当前屏幕文字；松手后优先复用选区结果，快速识别失败或为空时切换精确识别，必要时再对图像增强补充识别。识别语言动态取系统支持范围。截图像素不上传。框选周围会提供识别上下文，只有完整落在原始选区中的文字进入结果；对具有明确对齐证据的图标误识别进行过滤。

用户填写的 API 地址、Key 和模型会保存在 macOS 用户配置中。升级 App 不会清空这些配置；只有点击“清空”才会主动删除 API 设置。

## 更新

ShotLens 启动后会检查一次 GitHub Release。App 位于系统或用户“应用程序”目录时，发现新版会自动下载 `ShotLens-vX.Y.Z.dmg`，验证 bundle identifier、代码签名和与当前版本一致的指定签名要求，再暂存、备份、替换并重启；新版本无法启动时会恢复原 App。开发目录和临时目录中的副本只显示“升级”按钮，不会自动替换。运行期间仍每满 24 小时检查一次，但不会突然退出自动安装；设置页版本号旁保留手动检测和升级入口。

在「设置 → 启动」关闭「在 Dock 中显示」后重新启动，Dock 图标即隐藏。菜单栏仍可打开「设置」。

如果无法访问 GitHub，App 内更新检查会显示无法连接更新服务器，不影响截图翻译。无法使用 GitHub 的用户请使用你提供的飞书发布文档手动下载安装包。

## 构建

```bash
bash scripts/build-local.sh
```

脚本默认构建 `build/local/ShotLens 开发版.app`，使用独立应用身份、设置和钥匙串；首次启动会只读同步正式版 API 与快捷键配置，屏幕录制权限仍需单独授权。正式打包脚本显式选择 release 身份。

## 产品物料

设计与宣传资料已经从代码仓库分离到开发区产品容器的[物料说明](../产品物料/物料说明.md)。当前的小红书商品详情页位于[商品详情页说明](../产品物料/商品详情页/商品详情页说明.md)，不参与 App 构建、测试或发布提交。

打包 DMG：

```bash
SHOTLENS_APP_VERSION=v0.8.7 bash scripts/package-dmg.sh
```

发布前请先根据迭代内容选择版本号：破坏性或大版本能力使用 major，新增能力使用 minor，缺陷修复使用 patch。脚本要求显式设置 `SHOTLENS_APP_VERSION`，避免不经判断自动跳版本。DMG 顶层只包含 `ShotLens.app` 和应用程序文件夹快捷方式。

默认打包会跳过 Apple Developer ID 认证和公证，但不会使用 ad-hoc 临时签名。脚本会自动创建或复用本机 `ShotLens Local Signing` 自签名代码签名证书，让 macOS 能在后续升级中识别为同一个 App，减少屏幕录制权限反复丢失。

从旧 ad-hoc 版本第一次升级到本机稳定签名版本时，macOS 可能仍需要重新授权一次屏幕录制权限；完成这次授权后，只要后续版本继续使用同一个本机签名证书，权限不应每次升级都丢失。

如果后续要改用 Developer ID 证书，也可以显式指定签名身份：

```bash
SHOTLENS_CODESIGN_IDENTITY="Developer ID Application: Your Name (TEAMID)" bash scripts/package-dmg.sh
```

## 验证

```bash
bash scripts/check-translation-endpoint.sh
bash scripts/check-translation-content.sh
bash scripts/check-ocr-selection-filter.sh
bash scripts/check-app-updater.sh
bash scripts/check-multi-display-capture.sh
bash scripts/check-clipboard-capture.sh
bash scripts/check-overlay-control-visibility.sh
bash scripts/check-overlay-geometry.sh
bash scripts/check-overlay-pin-appearance.sh
bash scripts/check-compact-ui.sh
bash scripts/check-project-integrity.sh
bash scripts/build-local.sh
bash scripts/check-no-private-config.sh
bash scripts/check-dmg-layout.sh
```

其中：

- `check-translation-endpoint.sh`：验证 API 地址规范化、翻译返回解析和连接测试链路。
- `check-translation-content.sh`：验证多语言完整上下文、跨行语义分组和多栏隔离。
- `check-ocr-selection-filter.sh`：验证原图与增强图双路识别、浅色文字、完整多语言行，以及边界残字和纯符号排除。
- `check-app-updater.sh`：验证 GitHub Release 新版本检测、版本比较和异常状态。
- `check-multi-display-capture.sh`：验证鼠标所在显示器的独立截图与 Retina/外接屏缩放尺寸。
- `check-clipboard-capture.sh`：验证框选完成后自动把原始选区截图写入剪贴板。
- `check-overlay-control-visibility.sh`：验证钉住、处理中、成功和失败状态下的下侧控制区显隐。
- `check-overlay-geometry.sh`：验证 OCR 像素坐标不漂移，并确保原文字形清除后仍保留背景纹理。
- `check-overlay-pin-appearance.sh`：验证钉住按钮在普通、悬停和已钉住状态下的外观。
- `check-compact-ui.sh`：验证 API 详情默认折叠、更新检测文字按钮和结果窗译文排版约束。
- `check-project-integrity.sh`：检查关键项目文件、OCR 辅助进程、框选辅助进程和 Xcode 引用是否完整。
- `build-local.sh`：执行本地构建。
- `check-no-private-config.sh`：检查构建产物里没有泄露本机 API 配置。
- `check-release-signature.sh`：检查发布版不是 ad-hoc 签名，并带有稳定 bundle identifier 的签名要求。
- `check-dmg-layout.sh`：检查 DMG 目录布局。

## 创建发行版

命令行方式：

```bash
SHOTLENS_APP_VERSION=v0.8.7 bash scripts/release-github.sh
```

发布版本号必须使用三段式，例如 `v0.8.7`。发布前请先根据迭代内容决定版本号，并显式传入 `SHOTLENS_APP_VERSION`。

如果要为某个版本准备固定发布说明，可创建 `scripts/release-notes/vX.Y.Z.md`，发布脚本会自动使用它。

也可以手动创建 GitHub 发行版，但请使用已经按迭代内容确定的三段式 tag，并上传 `build/release/ShotLens-$VERSION.dmg`。

网页方式：打开 GitHub 仓库页面，进入发行版页面，新建发行版，创建或选择已经确定的 tag，填写标题和中文说明，上传 `build/release/ShotLens-$VERSION.dmg`，最后发布。

`build/local`、测试目录、DMG 暂存目录和挂载残留可以在验证后清理；
`build/release` 中的正式安装包默认至少保留最新版。清理时不得删除整个
`build/`。只有已经核对 GitHub Release 存在同版本资产且明确决定不再保留
本地副本时，才可删除正式安装包。

## 隐私说明

ShotLens 在本机完成截图、框选、OCR 和译文渲染，截图像素不会上传。选区内识别出的文字（含中文、数字、代码和链接）及必要的外围文字语境会发送给你配置的 API 服务商。

请不要把个人 API 密钥写入源码、脚本或发行版说明。发布前建议运行 `scripts/check-no-private-config.sh` 检查源码和构建产物，确保没有任何 API Key 泄露。

## 仓库说明

构建产物、本地头脑风暴产物、内部计划文档和 Xcode 派生数据不纳入版本控制。

## 许可证

MIT
