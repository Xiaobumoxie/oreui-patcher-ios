# 验证记录

环境：iPad · iPadOS 17.2 · roothide（越狱）· clang 14.0.0 · iPhoneOS16.5 SDK · 全流程在 iPad 本机完成。

## 1.10.3（build 94，正式版）

- 版本：1.10.3 (build 94)；`Info.plist` 不带测试标记，界面版本徽章、关于/调试卡片和诊断日志只显示版本号与构建号；5 种语言不含测试版词条。构建 91–93 为内部测试，最终正式版 94 已移除测试标识。
- **鸣谢更新**：测试与反馈新增「梓柒」，贡献者链接新增「梓柒的 B 站空间」（<https://b23.tv/yG67UCA>）；特别鸣谢新增「梓柒（为项目提供技术支持）」；链接数量从 6 改为 7；5 种语言补充「（为项目提供技术支持）」翻译。
- **滑动后指示器修复**：新 UI 行在滑开再滑回后，`settleTo:` 会在 `checkLabel` 上重新设置 `hidden=NO`，把旧的字形圆环（`◉`/`○`）露出来，造成额外蓝色圆点/圆环。现代 UI 现在始终隐藏 `checkLabel`，只保留自绘单选/复选指示器；自测增加 `radio swipe-close -> legacy indicator hidden OK`。build 91 内测发现此问题，build 91 包已归档，不再交付。
- **IPA 保存安全**：图形界面在目标同名时自动使用 `_2`、`_3` 等新文件名；命令行拒绝已存在的输出路径，也拒绝输入和输出指向同一文件。临时输出使用独立名称，最后用 `renamex_np(..., RENAME_EXCL)` 发布，不覆盖已有文件。
- **部分成功状态**：IPA 已保存但光影包导出失败时保留 IPA，并提示「部分成功」；光影导出前取消也会保留 IPA。需要导出光影包时进度在保存完成前停留在 99%。
- **光影导出**：导出前/复制/转换/写入过程中响应取消并清理临时文件；临时文件改用随机名，避免删除同名的旧文件。
- **列表与批处理识别**：仅按实际产物后缀和有效编号识别已处理文件，避免把 `Minecraft_shader_test.ipa` 这类普通文件当成产物。
- **ZIP 重写**：当原 IPA 的主程序条目以 Store 保存时，重写后中央目录改用实际写入的 Deflate；原样复制的条目继续使用原压缩方式。
- **文档**：README 补充不覆盖已有产物、命令行输出路径要求，以及光影导出部分成功/取消时保留 IPA 的说明。

### 验证

| 项 | 结果 |
|---|---|
| 构建 | iPad 本机 `sh build.sh`，0 warning |
| 回归 | `selftest` → `SELFTEST OK`；`updateparsetest` → `UPDATEPARSETEST OK`；`settingsmigrationtest` 通过 |
| ZIP 重写 | 合成 Store 主程序条目：修复前输出主程序中央目录为 Store、局部头为 Deflate，Python `zipfile.testzip()` 失败；当前输出中央目录为 Deflate，`zipfile.testzip()` 通过 |
| 覆盖保护 | CLI 对已存在输出、输入与输出同路径均返回失败；合成 IPA 输出校验通过 |
| 鸣谢 | 测试与反馈、特别鸣谢均已加入梓柒；贡献者链接新增 <https://b23.tv/yG67UCA>；5 种语言新增「（为项目提供技术支持）」翻译；界面截图确认 |
| 版本/标记 | IPA 内 `Info.plist` 为 1.10.3 (94)，无测试标记；5 种语言无测试版词条；快照 `DSH-Go/OreUI-1.10.3-release.png` 显示「1.10.3 (94)」 |
| 正式包 | `OreUI-Patcher-1.10.3.ipa`，609,206 字节，SHA-256 `3130711a06f6d8ae7359a2247210a738d8fa1d53e0e50e82a61a4226ad6854a8` |

构建 91–93 为内部测试包，均未发布；build 94 为正式版。

## 1.10.2（build 90，正式版）

- 版本：1.10.2 (build 90)；界面、关于面板、调试卡片和诊断日志只显示版本号与构建号，不含测试标记。
- **更新检查安全**：更新地址只接受 HTTPS 且属于 GitHub 发布地址：`github.com` 下必须是本仓库的 `/releases/download/` 路径，重定向只允许 GitHub 的 `objects.githubusercontent.com` / `release-assets.githubusercontent.com` / `github-releases.githubusercontent.com`。明文 HTTP、其他域名和用户信息会被拒绝。
- **更新包校验**：下载包必须带合法的 `sha256` 摘要；解析 Release 时会跳过缺少摘要、摘要格式错误或地址不受信任的 IPA 附件，不再回退到未校验附件；下载后缺少摘要、格式错误或哈希不一致都失败。没有可自动下载的安全更新时，更新面板会提示前往发布页手动下载。
- **仅光影 / material v28**：`material_convert` 支持读取/写入 v28（版本 28、迭代 0），并可把 v22/v23/v25/v26 转换到目标 v28；v28 shader 定义使用 stage/platform 字节 + 全局 BGfx shader 索引，文件末尾新增全局 shader 表，平台列表沿用 v26.2。目标 IPA 为 1.27 预览（v28）时旧包会自动转换到 v28.0；v28 暂不支持降级到旧版本。v28 的包校验改用完整解析统计 Metal/Android 平台，避免误报没有 Metal。
- **光影包兼容**：支持带 `//` / `/* ... */` 注释和 BOM 的 `manifest.json`；支持外层多平台合集包，自动列出并优先显示 iOS/Hynis 内包，多个版本时（如标准版/Lite）供用户选择。
- **光影包文件管理**：当前光影包路径持久化，下次启动仍保留选择；选中新光影包后删除旧选择及其外层来源；「移除光影包」确认后删除当前包与来源外层；「清理全部光影包」删除 App Documents 中保存的 `.mcpack` 文件和当前 `.zip`；取消合集包选择会删除刚导入的外层包。
- **提示文案**：批量处理暂不支持光影包时，提示改为「批量处理暂不支持光影包，请逐个 IPA 处理」，5 种语言同步。
- **贡献者链接**：xiaoli 的链接改为「xiaoli 的 B 站空间」<https://b23.tv/tUm3CPv>。
- **兼容与限制**：部署目标 iOS 12.0；HynisLoader 仍为 1.4.3；非 RenderDragon 资源包仍被拒绝；v28 转换包还需在 Minecraft 1.27 预览中实际加载确认。

### 验证

| 项 | 结果 |
|---|---|
| 构建 | 在 iPad 本机 `sh build.sh`，0 warning；`-Wunguarded-availability` 检查无警告 |
| 回归 | `selftest` → `SELFTEST OK`；`updateparsetest`（10 个解析、8 个 URL 白名单、4 个校验用例）→ `UPDATEPARSETEST OK`；`settingsmigrationtest` 通过 |
| 真实下载 | 对 v1.10.1 的 GitHub 附件测试：摘要匹配 `verified=1`；缺少摘要、错误摘要均 `verified=0`；`http://` 地址被拒绝 |
| 仅光影 v28 | 从真实 1.27 预览 IPA 提取 material 生成的合成目标：`shaderinfo` → `materialVersion=28 materialIteration=0`；原 Redstone 包针对 1.27 目标 `pack.ok=1`、10 个 material 可转换到 v28.0；`shaderexport` 转换 10 个；导出包回读 `pack.ok=1`、`needsConversion=0`、版本 v28；FirmamentCraft 内层 iOS 包针对 1.27 可转换 6 个 |
| manifest / 合集包 | 原 Redstone 的 `//` 注释直接通过校验；`FirmamentCraft` 外层包发现 6 个内包、iOS/Hynis 优先，提取标准版内包后通过校验；`[V11_2]` 无 renderer 仍按预期拒绝 |
| v26 回归 | 1.26.71 目标下 Redstone `pack.ok=1`，1 个 material 转换到 v26.2 |
| 界面 | 正式构建截图确认只显示「1.10.2 (90)」，没有测试版标记，贡献者显示「xiaoli 的 B 站空间」 |
| 成品 | IPA 内 `Info.plist` 为 1.10.2 (90)，不含测试标记；发布包 607,148 字节，SHA-256 `3c2ae3f2face99ac51bdd199ec1cf30918ac0bd0b494aa58554589d1b03bd7b8` |

## 1.10.1（build 86，正式版）

- 版本：1.10.1 (build 86)；界面、关于面板、调试卡片和诊断日志只显示版本号与构建号，不含测试标记。
- 新 UI：仅 iOS 14.0+ 显示并默认开启「新 UI 风格」；宽屏双栏不再强制等高；设置/调试/鸣谢按内容自然高度；IPA 列表限高并在卡片内滚动；GitHub/成品包入口统一收在资源卡片；单选圆环与多选复选框统一为 20pt 自绘控件；未选择 IPA 时底部主操作条向下滑出隐藏；版本徽章与说明文字提高可读性。
- 经典 UI：iPad、横屏和 iPhone Duo 展开态使用经典双栏（资源在辅助列），iPhone 竖屏使用单列；语言与清理日志使用系统 `UIAlertController`；关于、帮助和检测面板使用分组背景、普通文本滚动和标准按钮。
- 辅助功能：VoiceOver 区分单选/多选、已选/已勾选状态；交互热区不小于 44pt；支持动态字体、增强对比度、减弱动态效果和 Button Shapes。
- 兼容：部署目标 iOS 12.0；iOS 13/14/15 API 均有可用性判断和降级实现。
- 验证：`sh build.sh` 无警告；iOS 12 可用性检查无警告；`selftest`、`updateparsetest`、`settingsmigrationtest` 通过；成品 IPA 内 `Info.plist` 为 1.10.1 (86)，可执行文件和语言资源不含测试标记。
- 发布包：`OreUI-Patcher-1.10.1.ipa`（592,142 字节，SHA-256 `127ea36995f48977167040733f050c8779ef3e4de606f8485d0b4f1bfd021ee5`）。

## 1.10.0（build 83，P1：material v26 解析/写入与自动转换，已发布）

在 `core/material_convert.{c,h}` 用 C 实现 RenderDragon material 的完整解析、写入和目标版本转换；光影包校验/导出接入自动转换。

### 实现

- **格式解析**：读取 magic、`RenderDragon.CompiledMaterialDefinition`、版本、缓冲、uniform、uniform override、pass/variant/shader、结尾 magic；支持 material v22（迭代 0–3）、v23、v25（0–1）和 v26（0–2），并自动识别格式迭代。
- **v26 写入与转换**：目标格式由目标 IPA 最小的内置 material 自动识别（1.26.71 为 v26.2）；转换时处理 buffer 的 4 字节未知字段、pass 的 flag domain 列表、`output_binding_signature`、uniform override、平台位图和 shader 平台索引/名称。`ESSL_300` 映射到 `ESSL_310`；目标版本不支持的 `Nvn` / `ESSL_100` 平台在转换时丢弃。Shader 字节保持不变。
- **App 集成**：`OPVersionResolver` 增加 material 格式迭代；`OPShaderPackageValidator` 在版本/迭代不一致时标记可转换并允许处理；导出光影包时用 ZIP 写入器重写，只替换 `renderer/**/*.material.bin`，其他条目原样复制；部分版本匹配的包可混合转换。新增 CLI `shaderexport <ipa> <pack> <outdir>` 方便验证。
- **界面**：仅光影模式提示改为说明旧版 material 会自动转换；处理完成日志显示实际转换的 material 数量。新增转换日志词条已加入 5 种语言。
- **版本**：1.10.0 (build 83)；本次正式版替换 build 82 的正式包。

### 验证

| 项 | 结果 |
|---|---|
| C 解析（设备真实包） | 1.26.71：157 个 v26.2；3.10.35：248 个 v22.3 + 1 个 v22.2；1.21.51：128 个 v22.2；26.20：146 个 v25.0 + 3 个 v25.1；RTXStub（加密）按预期报错；1.27.0 的 v28 暂不支持 |
| 批量转换回归 | 1.26.71 / 3.10.35 / 1.21.51 / 26.20 / 1.26.45 共 834 个未加密内置 material 全部转换到 26.2，并可重新通过完整解析 |
| C / 独立原型比对 | NewbXStars RenderChunk（25.0）、Sky（25.0）和网易 Actor（22.3）的 C 转换产物与独立 Node 原型逐字节一致 |
| 光影包校验 | NewbXStars 包 13 个 material（12 个 Metal）识别为 v25，`needsConversion=1`、`convertible=13`；v22 单包识别 v22，可转换；v26.2 包 `needsConversion=0` |
| 光影包导出 | v25 包导出 13 个 material，解包后全部为 v26.2；v22 包导出 1 个，解包为 v26.2；v26.2 包 `converted=0`，原样复制；无 `.partial` 残留 |
| 构建 | iPad 本机 `sh build.sh`，0 warning；IPA 内 `Info.plist` 为 1.10.0 (83) |
| 回归 | `selftest` 通过；`updateparsetest` 7 个用例通过 |
| 发布包 | `OreUI-Patcher-1.10.0.ipa`（567,382 字节，SHA256 `76f5272d9132b947785eed4838cc839a23dd32b57d61eced255fa15035496702`）；build 82 包保留为 `OreUI-Patcher-1.10.0-build82.ipa` |

### P1 已知限制

- 目标只支持 material v26；v28（1.27 预览）和更新版本尚未实现转换。
- 加密 material 仍阻断；目标版本不支持的平台（`Nvn`、`ESSL_100`）在转换时丢弃；只转换 `renderer` 路径下的 `.material.bin`。
- 只改格式，不改 shader 逻辑；旧 shader 在目标版本上的实际渲染效果仍需游戏内验证。
- 批量处理仍不支持带光影包。

## 1.10.0 正式版（build 82，已由 build 83 替换）

> 1.10.0 已作为正式版 v1.10.0 发布；以下保留 build 76–82 的测试验证记录。

修复「仅光影」模式下点“检测能否处理”仍然执行 OreUI 检测的问题。

### 修复

- `detectTapped` 现在读取当前模式：`仅去 OreUI` 和未选光影包的 `去 OreUI + 注入` 才执行原 OreUI `inspectIPA`。
- `仅光影` 不再执行 OreUI 检测，改为读取目标 IPA 的 RenderDragon/material 版本、确认 HynisLoader 是否内置，并校验已选光影包。
- `去 OreUI + 注入` 选择光影包时同时检测 OreUI 和光影包；任一不满足会显示“无法处理”且不显示“开始处理”。
- `OPDetectSheet` 增加自定义结果布局；光影检测结果显示“检测信息”和“光影包”两节，包含目标版本、material 版本、HynisLoader、光影包 material/Metal 统计和错误。
- 不签名、不重构现有处理引擎、HynisLoader 仍走旧的 `.app` 根目录注入路径。

### 验证

| 场景 | 结果 |
|---|---|
| `仅去 OreUI` | 原 OreUI 检测面板，`custom=0` |
| `去 OreUI + 注入` + v26 包 | 自定义面板，`canProcess=1`，显示 OreUI 定位信息、目标 material v26、HynisLoader 已内置、v26 光影包通过 |
| `仅光影` + v26 包 | 自定义面板，`canProcess=1`，不显示 OreUI；显示目标 1.26.71 / material v26 与光影包校验 |
| `仅光影`，未选光影包 | 自定义面板，`canProcess=1`，提示只注入 HynisLoader |
| `仅光影` + v22 包 | `canProcess=0`，状态“无法处理”，显示 v22→v26 转换限制 |
| 构建/回归 | `sh build.sh` 0 warning；`selftest` 通过；IPA 内 1.10.0 (82) |

构建 82 包体：556,609 字节；SHA256 `90f58d2efc3d6dfc57afeb38074bcbcc0421ef5213d69e962b80eef29f54afea`。

## 1.10.0 测试版（build 81，P0：光影加载注入，未发布）

按用户要求先做 P0：保留现有代码与注入路径，不重构、不迁移到 Frameworks、不做签名。新增“仅光影”模式，支持选择 `.mcpack` / `.zip` 光影包、读取目标 IPA 的 RenderDragon material 版本、校验 Metal 着色器、注入 HynisLoader、导出未签名 IPA 和已匹配版本的光影包。

### 实现

- **目标解析**：`core/material_probe.c` 读取 `.material.bin` 头部（magic、版本、加密类型）并扫描 platform-name 记录；`app/OPShaderSupport.m` 用内置 `data/renderer/materials/*.material.bin` 判断目标 material 版本和 RenderDragon，不只看版本号字符串。
- **光影包校验**：检查根目录 `manifest.json`、`header.uuid`、`renderer/` 或 `subpacks/*/renderer/`；逐个读取 `.material.bin`，统计 Metal / ESSL / 其它平台和 material 版本；无 Metal、版本不一致、加密 material 都明确报错。
- **仅光影模式**：`OPEngine` 增加 `removeOreUI:NO` 分支，跳过 OreUI 定位/8 字节补丁，只注入 `libhynisloader.dylib`；旧路径不变：文件放在 `.app` 根目录，加载项为 `@executable_path/libhynisloader.dylib`。
- **两种模式**：第三段模式“仅光影”；原有“去 OreUI + 注入”不变，选择光影包时还会校验并导出；原“仅去 OreUI”不变。
- **光影包导入/导出**：处理页新增“光影包”行，可从文件选择器导入 `.mcpack` / `.zip`；输出时复制到 Documents，命名为 `*_ios_<目标版本>.mcpack`，使用 `.partial` 后原子改名。
- **不签名**：`IPAExporter` 仍复用现有写出流程，不调用 codesign/ldid/zsign；产物交给外部签名软件或 TrollStore。
- Info.plist 仍为 1.10.0，build 号升到 81。

### 验证

环境：iPadOS 17.2，测试 App 通过旧 sandbox 容器路径运行。

| 项 | 结果 |
|---|---|
| 编译 | `sh build.sh`，0 warning；IPA 内 `Info.plist` 为 1.10.0 (81) |
| 包体 | 551,085 字节；SHA256 `5637cbbc4b0244df4ca8461c24c185018a1ddabeb184a0ad2badd8fa369f5f2f` |
| 目标解析 | 1.26.71：material v26，内置 material 158 个；3.10.35：material v22，250 个；无内置材料的合成 IPA 明确失败 |
| 光影包校验 | v26 包通过；v22 包对 1.26.71 报版本不一致；合成的 Android-only（仅 ESSL_310，无 Metal）被阻断；v22 包对 3.10.35 通过 |
| 仅光影注入 | 698MB 包脚本/UI 均产出 `_shader.ipa`；输出含 `libhynisloader.dylib`（89920 字节）和 `LC_LOAD_DYLIB` 的 `@executable_path/libhynisloader.dylib`；`inspect` 回读 `patched=0`，确认未改 OreUI |
| 两者都做 | “去 OreUI + 注入”选光影包：产出 `_No_oreui_all.ipa`，`inspect` 回读 `patched=1`，包含 HyniSign / libhynisloader / HyniSwizzleFPS 三个 dylib，并导出光影包 |
| 光影包导入/导出 | 通过测试钩子模拟文件选择器导入，成功移动到 Documents；导出包为 `.mcpack`，无 `.partial` 残留 |
| 界面 | 三段模式、光影包行、隐藏/显示、中文与英文文案；版本不匹配时状态失败并显示原因 |
| 回归 | 旧“仅去 OreUI”小包 patch 正常；`selftest`、`updateparsetest` 通过 |

### P0 已知限制

- **不自动转换 material 版本**：v26 以外的旧包会明确报错；当前 `material-updater`/`materialbin` 不能覆盖本机 1.26.71 的 v26，P1 再用 C 补格式读写。
- **平台识别是轻量扫描**：只读 material 头部和 platform-name 记录，未做完整 material 结构解析；P1 补完整 C 解析器。
- **资源包按方案 B 交付**：App 不能写入 Minecraft 沙盒；用户需把导出的 `.mcpack` 导入 Minecraft 并在 Global Resource Packs 中启用。
- **批量处理暂不支持光影包**：选择光影包时批量按钮会拒绝；仅光影模式不带包可批量注入 loader。
- **光影包输出不在 App 的 IPA 列表里**：输出文件在 App Documents，可通过“文件”访问和分享。
- **不签名、不安装**：不验证外部重签结果，也不实现 TrollStore/证书逻辑。
- 版本仍是 1.10.0 测试版，未发布。

## 1.10.0 测试版（build 80，未发布）

修复处理剩余时间不准的问题。主要原因是重写阶段固定把 84% 的进度分给主程序：对大包来说，复制普通 entry 往往耗时更长；复制阶段此前按 entry 数量推进，单条大文件期间进度不动；批量处理按文件个数平均分配进度。

### 修复

- **按包结构动态分配阶段进度**：根据主程序压缩/解压大小、压缩档位、普通 entry 压缩字节数和要注入的 dylib 数量，估算解开、分析/注入、重写主程序、复制 entry、校验各阶段耗时，再分配进度区间；进度更接近实际时间。
- **复制 entry 也按字节上报**：`core/zipipa.c` 的 `zw_copy_entry` 增加独立的 copy progress 回调，主程序之前和之后的 entry 复制都持续上报已复制字节，大文件不再卡进度；回调同时支持取消。
- **进度回调节流**：`zipProgress` 只在进度变化至少 0.1% 时通知 UI，避免数万个小 entry 产生数十万次主线程更新（实测 2.1GB 包进度回调从约 3.4 万次降到约 750 次）。
- **批量进度按文件大小加权**：批量处理不再按文件个数均分，3 个不同大小的 IPA 会按字节占比推进；单文件和批量都继续用 0.7 / 0.3 平滑，变快立即缩短、变慢平滑。
- **ETA 读取最新目标进度**：不再读取带动画的 `UIProgressView.progress`，改用引擎回调保存的最新值，避免动画过程导致估算滞后。
- Info.plist 升到 1.10.0 (80)。

### 验证

环境：iPadOS 17.2，测试 App 内运行 CLI，真实包通过硬链接读取（不复制原包）。

| 项 | 结果 |
|---|---|
| 编译 | `sh build.sh`，0 warning；IPA 内 `Info.plist` 为 1.10.0 (80)；`-Wunguarded-availability` 无输出 |
| 包体 | 533,207 字节；SHA256 `628b096be2307fd9717df83a5e58a8f790fded8454c6123e30412c59bb838b1c` |
| 2.1GB 包 | 2,164,532,840 字节，24.41 秒；按真实进度时间戳和界面同一 1 秒计时器/0.7-0.3 平滑复算，ETA 平均绝对误差 1.40 秒、最大 2.59 秒 |
| 698MB 包（注入） | 731,790,522 字节，17.78 秒；ETA 平均绝对误差 0.42 秒、最大 1.78 秒 |
| 698MB 包（不注入） | 18.83 秒；ETA 平均绝对误差 0.85 秒；分析 Mach-O 阶段有约 5 秒的瞬态误差，之后恢复 |
| 取消 | `OP_CANCEL_AFTER_MS=3000`：输出 `FAILED: Cancelled`，没有残留 `.partial` 或输出文件 |
| 基础检查 | `selftest` 通过（含选中行点击回归）；合成包 `inspect`/`patch` 通过；`updateparsetest` 7 个用例通过 |
| 进度回调量 | 2.1GB 包约 750 次（节流前约 3.4 万次）；2.1GB 实际耗时 24.41 秒，与修改前后同一环境上的正常耗时接近 |

## 1.10.0 测试版（build 79，未发布）

在 build 78 上做包体优化，并检查、修复发现的问题；界面视觉与 build 78 相同。

### 包体优化

- 不打包 `Info.plist` 未引用的 `AppIcon1024.png`（1,962,736 字节，保留源码文件供 App Store 资料使用）和只给非视网膜 iPad 用的 `AppIcon76x76@1x~ipad.png`（14,842 字节）。
- 编译加入 `-Wl,-dead_strip`；签名前用 `llvm-strip --strip-all` 裁剪符号，可执行文件从 552,288 字节降到 482,512 字节。
- 打包改用 `zip -9`。
- IPA 从 build 78 的 2,523,471 字节降到 530,809 字节，约减少 79.0%。

### 问题修复

- **选中选项行无法点击**：`OPChoiceRow` 的选中底色视图覆盖在行上，且默认 `userInteractionEnabled = YES`，点击选中的行时会截走触摸。现已关闭该视图的交互，并给 `selftest` 增加 `choice selected-middle -> OPChoiceRow OK` 回归检查。
- 复核了新 UI 风格开关（包括关闭后的系统弹窗回退和持久化）、iPad 双列底部对齐、语言/清理日志面板，没有发现新的回归。

### 验证

| 项 | 结果 |
|---|---|
| 编译 | iPad 本机 `sh build.sh`，0 warning；IPA 内 `Info.plist` 为 1.10.0 (79)；`-Wunguarded-availability` 无输出 |
| 包体 | 530,809 字节；SHA256 `c90d8a41442d3f05b925aceabd2bfeddb5f4189759a70c5a5b36bbdefe94bcd4` |
| 内核/CLI | `selftest` 通过（含选中行点击回归检查）；合成样本 `inspect`/`patch` 通过（产物 802 字节）；`updateparsetest` 7 个用例通过 |
| 界面 | 新 UI、选中行样式、设置卡片、双列底部对齐正常；`OP_MODERN_UI=1/0` 下语言/清理日志分别为 `OPChoiceSheet`/`OPConfirmSheet` 和两个 `UIAlertController` |
| 开关 | `OP_TOGGLE_MODERN_UI=1` 实际走页面开关：开 → 关 → 新进程保持关 → 再开 |
| 词条 | 5 种语言各 205 条；missing-cjk 0、unused 0 |

## 1.10.0 测试版（build 78，未发布）

在 build 76 的 iOS 15+ 现代界面基础上，补齐「语言选择」「清理日志」的自定义界面，增加仅 iOS 15+ 显示的「新 UI 风格」开关，并让 iPad 双列卡片底部齐平。

### 改动

- **核对 build 76 之后未构建的源码**：build 76 IPA 中还没有 `languageSheet` / `OPChoiceSheet` 语言选择改动，清理日志仍是系统 `UIAlertController`；本次保留语言选择改动并接入新面板，新增通用 `OPConfirmSheet` 替换清理日志确认。
- **语言选择**：系统 ActionSheet 改为应用内选择面板；iOS 13+ 标题带浅色圆角地球图标，iOS 15+ 使用胶囊取消按钮和浅色选中行；保留跟随系统、简繁中文（台/港）、English、日本語、한국어，并新增副标题「切换后立即生效，不需要重启。」。
- **清理日志**：系统 Alert 改为应用内确认卡片，显示警告图标、文件大小和不可恢复说明；红色「清理」主按钮、浅色「取消」。iOS 15+ 使用圆角、阴影和弹簧入场；正文区域可滚动、操作按钮固定，超大字号下按钮不会被挤出。
- **iOS 12–14**：不显示「新 UI 风格」开关，视觉继续走经典分支；「语言」「清理日志」仍使用兼容的自定义面板（标题图标仅 iOS 13+ 有）。
- **新 UI 风格开关（仅 iOS 15+）**：新增「设置」卡片和「新 UI 风格」开关，默认开启；切换后立即重建界面并记住选择。关闭后在 iOS 15+ 上恢复经典样式，语言选择和清理日志也回到系统弹窗；iOS 12–14 不显示该选项，继续使用应用内面板。
- **iPad 双列底部对齐**：宽屏下左右两列改为显式列布局，列内最后一张卡片可拉伸，两列底部齐平；底部卡片内部加可伸缩留白，拉伸时内容仍贴顶。不强制逐行等高。
- **文案**：新增 4 条文案（语言副标题、开关标题、开关说明、「3 · 设置」）；5 种语言各 205 条。
- 版本：1.10.0 (78)。

### 验证

| 项 | 结果 |
|---|---|
| 编译 | iPad 本机 `sh build.sh`，0 warning；IPA 内 `Info.plist` 为 1.10.0 (78)；`-Wunguarded-availability` 无输出 |
| 开关显示 | 设置卡片只在 `@available(iOS 15.0, *)` 分支创建；iOS 12–14 不出现该选项 |
| 开关切换 | 测试钩子 `OP_TOGGLE_MODERN_UI=1` 实测：新 UI 开启 → 关闭 → 新进程仍为关闭 → 再开启；两种样式都正常渲染，底部对齐保持 |
| 弹窗路径 | `OP_MODERN_UI=1`：语言为 `OPChoiceSheet`，清理日志为 `OPConfirmSheet`；`OP_MODERN_UI=0`：两者均为 `UIAlertController` |
| iPad 布局 | 2 个示例文件和 8 个示例文件下，左右两列底部对齐；`preview/test110e_settings_ipad_zh.png`、`test110e_settings_off_ipad_zh.png` |
| 语言选择 | `preview/test110e_language_ipad_zh.png`、`test110e_language_compact_zh.png` |
| 清理日志 | `preview/test110e_confirm_ipad_zh.png`、`test110e_confirm_compact_zh.png`；大字号按钮固定、正文可滚动 |
| 词条 | 5 种语言各 205 条；missing-cjk 0、unused 0；未发现占位符不一致 |

## 1.10.0 测试版（build 76，未发布）

在 iOS 15 及以上试验更现代的外观；iOS 12–14 保持原样，最低系统仍为 iOS 12.0。

### 改动

- **iOS 15+ 视觉**：分区标题图标使用浅色圆角底、卡片改为更圆润的 18pt 圆角、主/次操作按钮改为胶囊样式；次按钮改为浅色底，批量删除按钮在 iOS 15+ 为红色。
- **iOS 15+ 列表与操作条**：文件列表每行增加浅色圆角文件和图标；多选底部操作条改为悬浮圆角条（最多 720pt 宽，左右 16pt、距安全区 8pt），滚动内容预留悬浮条高度。
- **iPhone 上的系统 sheet**：iOS 15+ 时，关于、分享导入帮助、包名、压缩、检测、更新、下载这些自定义面板改用 `UISheetPresentationController`（page sheet、拖动条、可下拉关闭）。包名/压缩选择、关于、更新、检测默认以 large 停靠点打开；帮助与下载从 medium 停靠点打开，可上拉到 large。
- **iPad**：继续使用按内容高度收紧的 form sheet；图标、按钮、卡片样式同样在 iOS 15+ 生效。
- **iOS 15+ 动画**：模式切换的提示文字交叉淡入、处理卡片布局弹簧展开；日志展开/收起使用弹簧并淡入箭头；多选操作条滑入滑出与布局变化使用弹簧；胶囊按钮按下轻微缩放、松开回弹。开启「减弱动态效果」时跳过新增动画。
- **iOS 15+ 布局**：卡片内边距 18pt、主页面堆叠间距 18pt、顶部/底部留白 20/32pt、iPad 双列间距 18pt；iOS 12–14 保持原有数值。
- 处理核心、压缩预设、更新包 SHA-256 校验和 iOS 12–14 的界面代码未改。

### 验证

| 项 | 结果 |
|---|---|
| 编译 | iPad 本机 `sh build.sh`，0 warning；IPA 内 `Info.plist` 为 1.10.0 (76) |
| 界面 | iPadOS 17.2 离屏预览通过：`preview/test110c_main_ipad.png`、`test110c_phone_full.png`、`test110c_select.png`；面板预览见 `test110b_bundle.png`、`test110b_compression.png`、`test110b_about.png`、`test110b_help.png` |
| 动画 | 测试钩子 `OP_MODE=1`、`OP_TOGGLE_LOG=1`、`OP_SELECT=1` 运行后动画完成、布局正确，无崩溃 |
| 大字号 | `OP_TEXT_SIZE=accessibility-xl` 预览通过：`preview/test110c_large_phone.png`、`test110c_select_large.png`、`test110b_large_bundle.png` |
| 手机 sheet 分支 | 在 iPad 上强制走 iPhone 分支时系统 sheet 成功呈现（`presented sheet: OPChoiceSheet`）；离屏截图不包含模态窗口，原生 sheet 的实际外观需在 iPhone 上确认 |
| 词条 | 5 种语言各 201 条；missing-cjk 0、unused 0；未发现占位符不一致 |

## 1.9.9（build 73，已发布）

保持原有界面布局，只做底层优化，并新增「压缩预设」和「更新包 SHA-256 校验」。

### 优化与新增

- **压缩预设**：处理页新增「压缩」设置，可选「快速 / 标准 / 更小」（zlib level 1 / 6 / 9）；单文件和批量处理都按点击瞬间的档位执行。ZIP 写入器从固定 `Z_DEFAULT_COMPRESSION` 改为可配置的压缩级别。
- **包名 / 压缩选择面板**：把原来的系统 Action Sheet 换成自定义选择面板（标题、说明、选项卡片、右侧勾选、底部取消按钮）；包名面板保留原包名、历史包名、自定义、清除常用包名，压缩面板保留三档。
- **文件列表元数据缓存**：`rescan` 开始时一次性读取每个 IPA 的大小和修改时间，排序比较器不再在每次比较时重复访问磁盘。
- **ZIP 写入 I/O 优化**：复制 31,888 个条目时复用同一个 1 MB 缓冲，不再逐条 `malloc/free`；提前预留中央目录缓冲；输出文件设置 1 MB stdio 缓冲。
- **Mach-O 定位加速**：处理流程去掉 `mo_locate` 后再次调用 `mo_locate_and_patch` 造成的第二次完整定位，命中后直接把补丁写入 mmap。
- **取消响应**：解包和主程序重压的进度回调现在可以返回取消；处理中取消会在当前 1 MB 数据块后停止，不再等整个主程序压缩阶段完成，并清理 `.partial` 和临时文件。
- **更新包 SHA-256**：解析 GitHub release asset 的 `digest`（`sha256:...`），下载后在校验 ZIP / `Info.plist` / 版本号之外再校验文件 SHA-256；没有摘要时沿用原有校验（1.10.2 起改为缺少摘要即拒绝）。新增 SHA-256 校验失败的提示和解析测试。

### 验证

| 项 | 结果 |
|---|---|
| 编译 | iPad 本机 `sh build.sh`，clang 14.0.0，0 warning；IPA 内 `Info.plist` 为 1.9.9 (73) |
| 压缩预设 | 真实包 `Minecraft_1.26.71.01.ipa`（731,790,522 字节，主程序 317,467,536 字节）CLI 实测：快速(1) 13s / 731,591,468 字节；标准(6) 18s / 719,480,166 字节；更小(9) 21s / 719,233,034 字节；三次均 `OK` |
| 取消 | `OP_CANCEL_AFTER_MS=8000` 处理同一大包，11s 时在 53% 的 Repacking 阶段停止（`FAILED: Cancelled`），没有留下输出或 `.partial` |
| SHA 校验 | `updateparsetest` 的 digest 解析用例通过；`updatecheck` 从真实 GitHub 返回 v1.9.8 的摘要 `9a59115f...`；`downloadtest` 使用匹配摘要 `verified=1`，使用错误摘要 `verified=0` 并报 SHA-256 校验失败，无摘要时仍 `verified=1`（1.10.2 起已改为拒绝） |
| 界面 | 原有布局基本不变（不做手机 UI 重做）；处理卡片新增「压缩」设置行；包名/压缩选择改为自定义面板，预览 `preview/test199_bundle.png`、`test199_bundle_phone.png`、`test199_compression.png`、`test199_compression_phone.png`、`test199_phone.png`、`test199_phone_en.png`、`test199_phone_full.png` |
| 词条 | 5 种语言各 201 条；missing-cjk 0、unused 0；未发现占位符不一致 |

## 1.9.8（build 71，已发布）

回退「关于」和「从其他 App 分享导入」面板里标题与「完成」按钮同一行的布局，恢复标题在上、底部整宽按钮。

### 回退

- **关于 / 分享导入帮助**：移除标题和「完成」并排的布局；两个面板都恢复为标题在上、内容可滚动、底部整宽「完成」按钮。保留 1.9.7 在 iPad 上的 480pt 宽、按内容高度自适应。
- 其余 1.9.7 改动保留：导入区旧提示已删除、鸣谢底部说明已移到关于、分享导入帮助仍是自定义面板而不是系统 Alert。
- `Info.plist` 升到 1.9.8 (71)。

### 验证

| 项 | 结果 |
|---|---|
| 编译 | iPad 本机 `sh build.sh`，clang 14.0.0，0 warning；IPA 内 `Info.plist` 为 1.9.8 (71) |
| 关于面板 | `OP_ABOUT` 离屏渲染 `preview/test198_about.png`：标题在上、底部整宽「完成」按钮；版本显示 1.9.8 (71) |
| 分享帮助 | `OP_HELP` 离屏渲染 `preview/test198_help.png`、`preview/test198_help_en.png`：标题在上，正文后为底部整宽「完成」按钮，不再与标题同一行 |
| 词条 | 5 种语言各 195 条；missing-cjk 0、unused 0；本次未改词条 |

## 1.9.7（build 70，已发布）

修复导入区旧提示，并调整鸣谢、关于与分享导入帮助面板的布局。

### 修复

- **投放区旧提示（build 68）**：把「也可以把 .ipa 放进「文件」里本应用的文件夹，或长按 IPA 分享到本应用」改为「也可以长按 IPA 分享到本应用」。`LSSupportsOpeningDocumentsInPlace` 已为 `false`，Files 里的 App 文件夹导入早已不再使用；本次去掉残留文案，保留仍有效的长按分享导入提示。
- **空列表提示（build 68）**：没有 IPA 时不再提示把 .ipa 放进 App 文件夹，统一显示「还没有 IPA，点上面的区域选一个吧。」。
- **鸣谢 / 关于（build 69）**：鸣谢卡片底部的「本界面版由原…」小字移到「关于」面板末尾；「关于」标题和「完成」按钮放在同一行；iPad 上的关于面板使用 480pt 宽，并按内容高度自适应（内容过高时滚动），不再是一整块很高的空白面板。
- **分享导入帮助（build 70）**：导入区 (i) 的「从其他 App 分享导入」从系统 `UIAlertController` 改为与「关于」一致的自定义面板；标题与「完成」按钮同一行、正文可滚动，iPad 上 480pt 宽并按内容高度自适应。
- **词条**：删除 2 条旧词条（旧投放区提示、旧空列表提示），新增 1 条分享提示；5 种语言各 195 条。
- **文档**：README 删除「把 .ipa 放进「文件」App → 我的 iPhone/iPad → 去OreUI打包」的旧步骤说明。
- `Info.plist` 升到 1.9.7 (70)，build 69 的测试包已被 build 70 取代。

### 验证

| 项 | 结果 |
|---|---|
| 编译 | iPad 本机 `sh build.sh`，clang 14.0.0，0 warning；IPA 内 `Info.plist` 为 1.9.7 (70) |
| 界面 | `snapshot` 离屏渲染 `preview/test197_main.png`、`preview/test197_main_en.png`、`preview/test197_empty.png`：投放区只显示「从「文件」选择 IPA」和「也可以长按 IPA 分享到本应用」，无旧 App 文件夹提示；无 IPA 时显示新空列表提示 |
| 关于面板 | `OP_ABOUT` 离屏渲染 `preview/test197_about_snapshot.png`：标题与「完成」同行，原鸣谢小字在面板末尾，iPad 面板为 480pt 宽并按内容高度自适应 |
| 鸣谢卡片 | 高窗口快照 `preview/test197_credits.png`：底部小字已移除，卡片以「关于本工具」结束 |
| 分享帮助 | `OP_HELP` 离屏渲染 `preview/test197_help.png`、`preview/test197_help_en.png`：标题与「完成」同行，正文完整显示，iPad 面板按内容高度收紧 |
| 词条 | 5 种语言各 195 条；missing-cjk 0、unused 0；未发现占位符不一致 |
| 分享导入 | `CFBundleDocumentTypes` 和从系统分享导入的链路保持不变；仅把 (i) 帮助面板从系统 Alert 改为自定义 sheet |

## 1.9.6（build 67，已发布）

只修一个问题：处理中「预计剩余」时间在进度推进时不肯下降。

### 修复

- **ZIP 阶段补字节级进度**：`core/zipipa.c` 新增 `zip_extract_ex()` 和 `zw_set_progress()`；主程序解包时按已读字节上报，主程序重新压缩/写入时按已处理字节上报。`app/main.m` 把这两段映射到 3%→19% 和 22%→约 79%，其余 entry 的复制阶段按已完成条数推进到 90%。修复前主程序重打包是一整段无进度，进度条会在 45% 附近停 5～6 秒。
- **ETA 向下立即生效**：`updateProgressTime` 算出的新剩余时间小于当前平滑值时立即采用，只有变大时才按 0.7 / 0.3 平滑；进度 ≥99.5% 时剩余显示 0。
- `Info.plist` 升到 1.9.6 (67)。

### 验证

| 项 | 结果 |
|---|---|
| 编译 | iPad 本机 `sh build.sh`，clang 14.0.0，0 warning；IPA 内 `Info.plist` 为 1.9.6 (67) |
| 真实大包 | `Minecraft_1.21.80.ipa`（568,452,450 字节，31,888 个 entry，主程序 195,724,704 字节）用新构建 CLI `patch` 成功，产物 560,880,299 字节，总耗时约 9.8 秒 |
| 进度 | 给 CLI 每个进度回调加时间戳：3% 0.02s → 20% 0.68s → 22% 2.27s → 79% 7.88s → 90% 8.90s → 95% 9.73s → 100% 9.79s。主程序压缩阶段 5.6 秒内从 22% 连续走到 79%，相邻 1% 最大间隔 0.15 秒；解包阶段最大间隔 0.08 秒；复制阶段 0.69 秒。全局最大间隔是 Mach-O 分析阶段的 1.60 秒（停在 20%），不再有 5～6 秒停在 45% 的情况 |
| ETA | 把上述真实进度时间戳（CLI 打印为整数百分比）代入界面同样的 1 秒计时器、≥5% / ≥2 秒门槛和 0.7 / 0.3 平滑规则：预计剩余 8.00 → 7.00 → 6.26 → 5.20 → 4.00 → 3.14 → 1.64 → 1.00 秒，逐秒下降、没有回升；进度 ≥99.5% 显示 00:00 的分支仍保留 |
| 说明 | 进度是设备上真实补丁运行的输出；ETA 是用同一公式对真实进度日志复算，未逐秒截取界面。静态截图不能反映时间轴变化，实际观感需在设备上确认 |

## 1.9.5（build 66，已发布）

> 1.9.5 已作为正式版 v1.9.5 发布；以下保留的是它作为测试版时的验证记录。

### 新增功能

- **检测能否处理**：处理页增加「检测能否处理」按钮，走 `OPEngine inspectIPA`，只开 ZIP、解出主程序、
  运行 `mo_locate`，不写补丁、不生成产物；结果弹窗显示应用版本、包名、定位方式、偏移、得分和特征。
- **应用内下载更新**：更新面板的「更新」改为 `NSURLSessionDownloadTask` 应用内下载，带进度和取消；
  下载完成后校验 ZIP、`Info.plist` 和版本号，保存在 `Documents/Updates/`（不会混进 IPA 列表）。
- **TrollStore 自动安装 / 签名软件打开**：
  - 通过 `_TrollStore` / `_TrollStoreLite` 标记与 `com.apple.developer.team-identifier = TROLLTROLL`
    检测当前 App 是否由 TrollStore 安装；更新面板会显示检测结果。
  - 巨魔安装：下载校验后调用 `apple-magnifier://install?url=<下载好的 IPA 文件 URL>`，
    把本地文件交给 TrollStore 安装。
  - 非巨魔安装：下载完成后自动弹出 `UIActivityViewController`，选择 ESign / Feather / AltStore
    等签名软件重签安装。
- **更新包自动清理**：下载校验后在 IPA 旁写 `<name>.version`；新版本首次启动时，如果标记版本
  <= 当前 App 版本，自动删除 `Documents/Updates/` 中的更新包和标记。还没安装的新版本
  （标记版本 > 当前版本）会保留，方便稍后安装。

### 更新检查 / 下载修复（build 64）

- **GitHub 响应解析加固**：`tag_name`、`body`、`assets` 以及每个 asset 的字段全部做类型检查；
  缺少或异常字段时直接忽略，不再在启动时因异常响应崩溃。优先选择文件名包含远端版本号的 IPA；
  拒绝非 `http/https` 的下载地址。同样的解析脆弱点在 1.9.4 也存在，已发布包无法回改，1.9.5 build 64 起修复。
- **无 IPA 附件时不再误提示**：没有可下载 IPA 时，更新面板不再显示“下载完成后会交给巨魔/签名软件”的提示。
- **防止重复点击更新面板**：增加关闭保护，避免快速连点「更新 / 忽略」导致重复下载或重复回调。
- **下载文件名安全化**：远端 tag 含 `/`、`:` 等字符时，回退文件名会先清洗，避免在 `Updates/` 下生成子目录或异常路径。
- **清理遗留标记**：重新下载覆盖旧文件、校验失败、下载失败时同步清理旧 `.version` 标记；校验临时文件失败时也会删除临时文件。
- **取消竞态**：下载完成与用户点取消同时发生时，取消路径不会留下已经移动完成的更新包；已完成的回调不会被取消事件重复触发。

### 检测结果面板与进度条（build 65）

- **检测结果不再用系统 Alert**：改成与「关于」面板一致的表单——标题、版本副标题、状态、分段信息、
  特征列表、底部操作按钮，内容可滚动，长特征不再把弹窗撑成窄窄一大条。
- **进度条复位**：检测完成、失败或取消后隐藏并清零进度条；点「关闭」回到主界面不会残留一条“检测完成”进度条。
  点「开始处理」会从结果面板直接进入处理流程。
- **间距统一**：标题/副标题、滚动内容、按钮沿用「关于」面板的 12pt 主间距与 6/16pt 分段间距；
  48pt 按钮最小高度，主按钮/次按钮同为 12pt 间距。
- 新增词条：`检测结果`、`检测信息`、`特征`、`关闭`。

### 进度条动画（build 66）

- 主界面 `engineProgress`、批量完成和更新下载面板不再把 `progress` 直接赋值或用
  `setProgress:animated:NO` 跳步，改为 `setProgress:animated:YES`，检测、处理、批量、下载都使用系统进度动画。
- 初始化/检测结束后仍立即清零或隐藏，避免动画残留到下一次操作。
- 静态截图无法反映动画中间帧，动画节奏需要在设备上确认。

### 验证

| 项 | 结果 |
|---|---|
| 编译 | 0 warning；新增链接 `-framework Security`（只用 `SecTaskCopyValueForEntitlement` 读自身签名权限） |
| 检测 CLI | `inspect test/Minecraft_1.21.0_test.ipa` → `patched=0 method=LC_FUNCTION_STARTS-structural offset=0x00001000 score=143 version=1.21.0 (211000001) bundle=com.mojang.minecraftpe` |
| 检测 UI | `OP_SELECT_FILE` + `OP_DETECT` 离屏渲染 `preview/detect_progress_hidden.png`：检测后主界面进度条已隐藏；`detectdemo` 渲染 `preview/detect_sheet_about_style.png`、`..._phone.png`、`..._patched.png`：关于风格面板、按钮可见、内容可滚动 |
| 下载与校验 | `downloadtest file://…/update.ipa 1.9.5` → 下载 2 489 125 字节，`verified=1`（ZIP/Info.plist/版本号通过） |
| 更新检查解析 | `updateparsetest`：正常 payload 选中 `OreUI-Patcher-1.9.5.ipa`；`tag_name` 类型错误、`assets` 非数组返回失败；`javascript:` 地址被拒绝且不崩溃；真实 GitHub API `updatecheck` 返回 `current=1.9.5 latest=v1.9.4 newer=0 download=…1.9.4.ipa` |
| 非巨魔分支 | 临时测试 App（假开发者签名 `ABCDE12345…`，无 TrollStore 标记）运行 `updateflowtest` → `presented=UIActivityViewController trollstore=0`；写入 `update.ipa.version=1.9.5`，下次启动自动删除该更新包 |
| 巨魔检测 | 临时测试 App 用 `TROLLTROLL` 权限签名后 `trollstorecheck` → `installedThroughTrollStore=1` |
| 巨魔安装链接 | `tsurltest` → `apple-magnifier://install?url=file:///var/containers/Bundle/Application/.../update.ipa` |
| 更新面板 | `updatedemo` 渲染 `preview/update195_hint.png`（巨魔）和 `preview/update195_nonts_hint.png`（非巨魔）：提示文案正确 |
| 更新包清理 | 在测试 App 的 `Documents/Updates` 放入 `old.ipa`(标记 1.9.5)、`new.ipa`(1.9.6)、无标记包和孤立标记；启动后 `old.ipa` 和孤立标记被删，1.9.6 与无标记包保留；写入 1.9.5 标记的更新包下一次启动后被删 |
| 进度条动画 | 代码检查确认主进度、批量完成、更新下载均使用 `setProgress:animated:YES`；初始化/结束重置逻辑未变 |
| 词条 | 5 种语言各 196 条；未使用 0、缺失中文词条 0、格式占位符不一致 0 |

### 真机更新验证（iPhone 7 · iOS 15.8.8 · TrollStore 2.1.1）

- 用 1.9.5 测试版 build 62 的更新流程代码，临时把版本号改为 1.9.3 后安装为测试 App；
  App 检测到 GitHub v1.9.4 是新版，走「应用内下载 → 校验 → `apple-magnifier://install?url=<本地 IPA>`」，
  由 TrollStore 正常更新到 1.9.4 (61)。
- 测试时临时把 TrollStore 的 Install Confirmation 设为 Never 以便无人值守，完成后已恢复默认的 Always；
  临时测试 IPA、测试 App 和日志之外的测试产物均已清理。
- 因为这次更新的目标 1.9.4 本身还没有自动清理代码，所以 1.9.3 → 1.9.4 这次下载的更新包不会自己消失；
  从包含清理代码的版本开始（1.9.5 起），后续更新会在新版本首次启动时自动删除更新包。
- build 64 的解析、文件名、取消/清理修复在 iPad 上重新跑过 CLI 和非巨魔测试 App 验证；真机核心更新链路
  是在 build 62 的 1.9.3 测试包上验证的。

未实测：iOS 12 真机、最新 iOS 正式版真机、物理未越狱设备；非巨魔分支是用假开发者签名
（`ABCDE12345` team id、无 TrollStore 标记）的测试 App 模拟验证的，实际会呈现系统分享面板。
另：GitHub 最新发布仍是 v1.9.4，本测试包是 1.9.5，所以直接安装后不会自动弹更新；
要验证完整的「发现新版 → 应用内下载」链路，需要等发布一个比当前安装版本更高的版本（例如 1.9.6），
或用前面提到的 1.9.3 测试版 + GitHub v1.9.4 的方式。

## 1. 编译

```
== compiling ==
== signing (ad-hoc) ==
== packaging ==
== done: oreuiapp/OreUIPatcher.ipa ==
```

- 产物二进制 136 480 字节，`LC_BUILD_VERSION minos 12.0`（iOS 12 起）
- 依赖：UIKit / Foundation / CoreGraphics / libz.1 / libobjc / libSystem（全部 iOS 12 就有）

## 2. 合成样本（`tools/make_fixture.py`，8192 字节 Mach-O）

| 项 | 结果 |
|---|---|
| 定位 | `LC_FUNCTION_STARTS-structural` |
| 偏移 / 得分 | `0x00001000` / 143 |
| 特征 | known-prologue, RET, CBZ/CBNZ, BLx1, LDR-X0+30, CMP-#1, MOV-#1, MOV-#0, CONDSEL->W0, TechStack-return-shape |
| 补丁后回读 | `00 00 80 52 C0 03 5F D6` ✓ |
| ZIP | entry 数 2 → 2，`testzip()` = None ✓ |

## 3. 真实商业包（已砸壳，878 MB .app）

包：`minecraftpe.app`（`com.ojang.minecraftpe`，26.20），打包成 360 MB 的 IPA，**37 774 个 entry**。

**定位器对比（C 移植 vs 原版 Python `main.analyze_binary`，同一份二进制）**

```
C     : method=named-registration offset=0x01206A64 score=183 base=141
Python: method=named-registration offset=0x01206A64 score=183 base=141
特征串完全一致：known-prologue,RET,CBZ/CBNZ,BLx5,LDR-X0+30,CMP-#1,MOV-#1,
                CONDSEL->W0,TechStack-return-shape,branched-TechStack-shape,
                size=0xB0,named-registration:getTechStackForScreen
```

**完整打补丁（`OreUIPatcher patch mc.ipa out.ipa`）**

| 项 | 结果 |
|---|---|
| 解包 + 定位 + 重打包 | 02:09:43 → 02:09:56（**13 秒**，37 774 entry） |
| 产物 | 360 860 036 字节，entry 数 37 774（不变） |
| ZIP 完整性 | `testzip()` = None ✓ |
| 主程序长度 | 234 807 008 字节（不变） |
| 原始字节 @0x1206A64 | `F6 57 BD A9 F4 4F 01 A9` |
| 补丁后 @0x1206A64 | `00 00 80 52 C0 03 5F D6` |
| 全文件差异 | **恰好 8 个字节**（18 901 604 … 18 901 611），其余完全一致 |

也就是说：和 Python 版一样，只动了那个函数的 8 个字节，包结构、CRC、entry 数全部保持。

## 4. 界面

离屏渲染（真实 UIKit 视图层级 + Auto Layout + 系统字体）验证了三个尺寸：

| 尺寸 | 结果 |
|---|---|
| 320 × 568（iPhone SE / 非全面屏） | 单列、无横向溢出、卡片自适应 ✓ |
| 393 × 852（iPhone 15 / 灵动岛） | 同上 ✓ |
| 768 × 1024（iPad） | 内容宽 660pt 居中，两侧留白 ✓ |

截图见 `preview/*.png`。

## 5. 注入（`--inject` / 「去 OreUI + 注入」）

合成样本：

| 项 | 结果 |
|---|---|
| entry 数 | 2 → 5（+3 个 dylib） |
| 新增 LC_LOAD_DYLIB | `@executable_path/HyniSign.dylib`、`libhynisloader.dylib`、`HyniSwizzleFPS.dylib` |
| ncmds / sizeofcmds | 2 → 5 / 216 → 432 |
| dylib 权限 | `0o755` |
| 补丁字节 | 仍然正确，`testzip()` = None ✓ |

真实包（同一份 878 MB / 37 774 entry 的 Minecraft）：

| 项 | 结果 |
|---|---|
| 头部空闲空间 | **42 896 字节**（与 README 记录的 1.26.x 一致） |
| 注入 | 3 个 dylib 写入包内，mtime/权限正确 |
| ncmds | 53 → 55（原包已自带 `HyniSign.dylib`，自动跳过重复，只补 2 条） |
| 补丁偏移 | `0x01206A64` 仍是 `00 00 80 52 C0 03 5F D6` |
| ZIP | 37 775 entry，`testzip()` = None ✓ |
| 耗时 | 解包 + 定位 + 注入 + 重打包 ≈ 12 秒 |

## 6. 已修复 / 已知限制

- ✅ 文件选择：`UIDocumentPickerViewController`（Import 模式）直接把选中 IPA 复制进 App 的 Documents，
  也保留「放进文件夹再刷新」的老路径。
- ✅ 注入去重：目标包如果已经有同名 `LC_LOAD_DYLIB`，不会重复添加（否则 dyld 会重复加载）。
- ⚠️ 真机安装：在这台 roothide 设备上，用 `uicache` 注册会被 LaunchServices 拒绝；
  按 TrollStore 的方式签名（`platform-application` 等 entitlements）再 `jbctl trustcache add` 之后可以正常启动。
  未越狱设备按 README 第 5 节自签即可。
- ⚠️ 注入后的产物：3 个 dylib 必须和主程序**用同一张证书**一起签，Sideloadly / ESign 会自动处理；
  纯 `zsign` 命令行需要显式 `-l`。
- 没有内置砸壳。

## 7. 多语言与鸣谢（v1.2.0）

- 6 套文案：`app/lang/{en,ja,ko,zh-Hant,zh-HK}.strings`（简体中文即源码字符串，不需要文件），
  运行时按 `OPLangCode`（或系统首选语言）加载，缺 key 自动回落中文。
- 切换方式：导航栏「文A」→ 选语言（含「跟随系统」），保存后重建界面，**不需要重启 App**。
- 离屏渲染验证：`preview/lang_zh-Hans.png`、`lang_en.png`、`lang_ja.png`、`lang_Hant.png`，
  英文/日文长句换行正常、分段控件标题也跟着切换。
- 鸣谢卡片：`preview/full_zh.png` 里能看到「4 · 鸣谢」四项 + 「关于」按钮。
- 引擎日志/错误也走同一套文案（`OPF(@"模板 %@", …)`），所以日志会跟着语言变。

## 8. 侧滑删除（v1.3.0）

- 列表行内实现：`UIPanGestureRecognizer`（只在水平位移大于垂直时开始，不抢纵向滚动），
内容视图 `transform` 左移最多 84pt，露出红色「删除」按钮；松手按位移/速度吸附。
- 点「删除」→ 直接从 Documents 删文件 → 重新扫描列表；被删的正好是选中项时，自动选下一个。
- 同一时间只有一行展开（`onWillOpen` 关掉其他行）；处理中删除会提示「先等这一轮结束」。
- 无障碍：行是 `UIAccessibilityTraitButton`，并带自定义操作「删除」（旁白可以直接唤起）。
- 截图：`preview/swipe.png`（左滑展开状态）。

## 9. 改包名 / 分享导入 / 批量（v1.4.0）

| 功能 | 验证 |
|---|---|
| 改包名（合成包） | `OP_BUNDLE_ID=com.test.mc2` → 产物 `Info.plist` 的 `CFBundleIdentifier` = `com.test.mc2`，entry 数仍为 2，补丁字节正确 |
| 改包名（真实包 37 774 entry） | `OP_BUNDLE_ID=com.hyni.minecraft.oreui` + 注入 → ID 已改、entry 37 775、CRC 通过、补丁 `00 00 80 52 C0 03 5F D6`、3 个 dylib 都在 |
| 分享导入 | `Info.plist` 声明 `CFBundleDocumentTypes`（`com.apple.itunes.ipa`，`LSHandlerRank=Alternate`）；`application:openURL:options:` / `handleOpenURL:` / 冷启动 URL 三条入口都会把文件复制进 Documents 并自动选中 |
| 批量 | 「选择」进入多选（行显示 ✓，禁用侧滑），底部条显示「已选 N 个」；「处理选中」逐个小跑并汇报成功/失败数；「删除选中」二次确认后批量删除 |
| 截图 | `preview/batch.png`（多选 + 底部操作条）、`preview/bundleid.png`（包名按钮） |

注：TrollStore 安装后如果分享菜单里暂时没有本 App，**重启一次（respring）** 让 LaunchServices 重新读取文档类型即可。

## 10. 常用包名（v1.5.0）

- 点「包名：…」先出一个动作表：**使用原包名 / 最近用过的 ID（最多 5 个，当前项带 ✓）/ 自定义… / 清除常用包名**。
- 「自定义…」保存后写入 `NSUserDefaults`：
- `OPBundleID`：当前生效的包名（空 = 原包名）
- `OPBundleIDHistory`：最近的包名数组，去重、最近优先、上限 5
- 清除常用只删 `OPBundleIDHistory`，不动当前生效的包名。
- 文案已进 6 种语言（`使用原包名 / Custom… / 清除常用包名` 等）。

## 11. 1.5.1 修 bug 记录

| # | 问题 | 修法 |
|---|---|---|
| 1 | **崩溃**：`setSelectionCircleStyle:` 里写 `self.selectionCircleStyle = …` 递归调用自己，多选模式下列表一出现就爆栈 | 直接写 ivar `_selectionCircleStyle` |
| 2 | 批量条出现时把 `contentInset.bottom` 覆盖成 72，丢掉安全区，全面屏底部内容会被挡 | 统一 `updateScrollInsets`：安全区 + 批量条实际高度 |
| 3 | 多选模式下「开始处理」仍可点，会用上次单选的文件跑，容易误操作 | 选择模式下禁用，必须用底部「处理选中」 |
| 4 | 处理中点「文A」会重建界面，日志/进度丢失，还能再起一个任务 | 处理中禁用语言切换 |
| 5 | 处理中从分享菜单导入的 IPA，因为 `rescan` 的 busy 早退而不显示 | 存 `pendingImport`，处理结束后自动选中 |
| 6 | 产物重新打开失败时，校验被静默跳过并报成功 | 视为失败并删除产物 |
| 7 | CLI 的 `moveItemAtPath` 失败仍打印 `OK` | 检查返回值，失败返回 1 |
| 8 | 失败路径不清理 350 MB 解包临时文件 | `workBinary/workPlist` 改属性，`fail:` 统一清理 |
| 9 | entry 数 > 65534 时 EOCD 计数被截断，产出损坏包 | `zw_finish` 直接报错 |
| 10 | 5 个语言包里都有重复的 `完成` 键 | 重新生成语言文件（每个 101 键，无重复、无格式符不匹配） |
| 11 | 多选时未选中行没有任何标记 | 未选中显示 `○`，选中 `✓` |
| 12 | 小屏（SE）批量条按钮可能被「已选 N 个」挤扁 | 降低 label 的抗压缩优先级 |
| 13 | 死代码 `OPSolidImage` / `OPSeperatorColor` | 删除 |

回归验证（本次构建）：

- 合成包：只去 OreUI → id 不变、2 entry、补丁正确；`--inject` + 改包名 → 5 entry、id `com.hyni.mc.test`、3 条 `LC_LOAD_DYLIB`、CRC 通过
- 真实包（878 MB / 37 774 entry）：改包名 + 注入 → id `com.hyni.rt.test`、37 775 entry、CRC 通过、`0x01206A64` 为 `00 00 80 52 C0 03 5F D6`
- 错误路径：喂一个文本文件 → 正确报错，`/private/var/tmp` 无残留

## 12. 1.5.2：点击行没反应

**根因**：v1.3.0 加侧滑时把行内容包进了 `_content` 这个普通 `UIView`。`UIView` 默认
`userInteractionEnabled = YES`，于是它成了命中目标，把 `touchUpInside` 全吞了，
外层 `OPFileRow`（UIControl）永远收不到点击 —— 单选和多选都失灵。

**修复**：

1. `_content.userInteractionEnabled = NO`，触摸回落到行本身；
2. 侧滑手势从 `_content` 挪到行自身（内容层已经不吃事件了）；
3. 滑动开始时 `cancelTrackingWithEvent:`，避免“滑完顺手选中一行”；
4. 顺带修掉一个潜在误删：删除按钮在行右侧 84pt 的底层，关闭状态下点击那里会命中它 →
   现在关闭时 `hidden = YES`，打开时才显示；
5. 批量条两个按钮等宽（之前「删除选中」会被拉满、「处理选中」被挤窄）。

**自检**（新增 `OreUIPatcher selftest`，直接验证命中测试）：

```
row bounds: 320x60
closed left       -> OPFileRow  OK
closed middle     -> OPFileRow  OK
closed right-edge -> OPFileRow  OK
open   right-edge -> UIButton   OK(delete button)
SELFTEST OK

## 13. 1.5.3：侧滑手感 + 微信式删除块

- **删除块不再“突然出现”**：之前只在松手吸附时才 `hidden = NO`，拖动过程中底下是空的；
  现在 `UIGestureRecognizerStateBegan` 就显示，跟着手指连续露出。
- **改成微信那种扁平红块**：去掉 10pt 圆角、去掉上下 10pt 内缩，改为
  `top/bottom = 行`、`width = 88`、方角、白色 17pt 半粗字，贴在行右边缘。
- 宽度统一成常量 `kOPDeleteWidth (88)`，吸附阈值 44，速度快也会打开。
- 关闭动画结束后才 `hidden = YES`，避免收起过程中红块闪一下。
- `selftest` 仍通过（关闭时整行命中行、打开时右侧命中按钮）。

## 14. 1.5.4：进度条又不见了

- 现象：处理中只剩「重写打包 0 / 35668」，按钮和状态文字之间是空白。
- 排查：离屏渲染里按 `startTapped` 的真实顺序模拟（busy = YES、`progress.hidden = NO`、
  `updateActionState`、`engineProgress:0.45`）能正常画出进度条，说明不是逻辑问题，
  而是**进度条自身太脆**：只有 4pt 的固有高度、默认轨道色接近白色、
  还被 `hidden` 开关控制——卡片内容一变高（这版加了包名按钮）就可能被压成 0 高度或近乎看不见。
- 修复：
  1. 固定 `heightAnchor = 6`，圆角 3，`clipsToBounds`；
  2. 显式 `progressTintColor = 主题蓝`、`trackTintColor = 0.90 灰`，不再依赖默认值；
  3. `engineProgress:` 每次都 `hidden = NO` 再 `setProgress:`；
  4. `updateActionState` 里只要 `busy` 就强制可见。
- 复现截图：`preview/simstart.png`（模拟处理中，进度 45%、状态「重写打包 0 / 35668」）

## 15. 1.5.5：调试日志

- 入口：「4 · 调试」卡片里的开关（`OPDebugEnabled` 持久化），开启后实时写
  `Documents/OreUI-Debug.log`——在「文件」App → 我的 iPhone/iPad → OreUI Patcher 里直接能看到。
- 内容：会话头（版本 / 构建号 / 时间 / 系统 / 机型 / 语言 / 当前模式 / 当前包名）+
  每条界面日志（含引擎进度、错误）+ 模式切换、包名变更、导入、删除。
- 开关旁有「分享日志」按钮，直接走系统分享。
- 防拖慢：单文件超过 4 MB 自动改名为 `.1` 重新开始；写文件失败只吞掉异常，不影响处理。
- 验证：`OreUIPatcher debugtest` 实际写盘并回读：

```
===== OreUI Patcher 1.5.5 (12) =====
2026-12-07 12:49:21 +0800
iPadOS 17.2 · iPad
语言 en · 模式 0 · 包名 (原包名)
[12:49:21.942] 调试日志已开启
[12:49:21.943] test line 1
[12:49:21.943] test line 2 42
```

## 16. 1.5.6：更详细的调试日志

格式：`[本地时间 +会话毫秒] 级别/分类 内容`，级别 `D/I/W/E`，分类 `app / ui / engine / io / sys`。

**会话头**（开启时写一次）：版本+构建号、系统版本、屏幕尺寸与倍率、bundle 路径、
Documents 路径、磁盘可用/总量、进程常驻内存、当前语言、低电量模式。

**引擎**（真实包实测输出）：

```
I/engine ==== 开始处理 in.ipa · 344.1 MB · 模式=去OreUI+注入 · 包名=com.hyni.dbg.real · 磁盘可用 20.4 GB · 进程 42 MB
I/engine zip 打开：37774 entry, cd 解析完成，用时 15 ms
I/engine 主程序 entry=Payload/minecraftpe.app/minecraftpe csize=69.3 MB usize=223.9 MB method=8
I/engine 解包完成，用时 2.0 s
I/engine 定位命中 named-registration offset=0x01206A64 score=183（函数起点 783379 个）
I/engine 补丁已写入 8 字节 @0x01206A64
I/engine 注入完成：3 条 LC_LOAD_DYLIB（头部空闲 42896 字节）
I/engine 重写完 37775 entry，用时 10.1 s
I/engine 校验通过（补丁 8 字节一致），用时 0.09 s
I/engine ==== 完成 in_No_oreui_all.ipa · 344.1 MB → 344.2 MB · 总耗时 10.6 s · 磁盘剩余 20.1 GB
```

**界面**：每次进度变化按 5% 分桶记 `progress / status / bar frame / 高度`；
进度条由隐藏变为显示时单独记一条；单文件开始后 0.3 s 记录一次进度条的
`frame / hidden / alpha / 父视图 / 祖父视图`（专门用来查“进度条看不见”）；
另有多选进出、批量每个文件、删除、语言切换、包名变更。

**系统**：启动、前后台切换、内存警告、未捕获异常（含 `callStackSymbols`）都会落盘。

**文件**：超过 8 MB 自动轮转为 `.1`；写失败静默，不影响处理。

## 17. 1.5.7：删了 IPA，Inbox 里还留一份

- 原因：通过分享 /「用…打开」进来的文件，iOS 会先复制到 `Documents/Inbox/`，
  再由 App 复制到 `Documents/`。之前只删了 Documents 里那份，Inbox 原件一直留着占空间。
- 处理：
  1. 导入成功后，若来源就在 `Documents/Inbox`，**当场删掉原件**；
  2. 单条删除 / 批量删除时，顺带删掉 Inbox 里同名文件（老版本遗留的也能清掉）；
  3. App 启动 3 秒后、以及每次回前台，扫一遍 Inbox，删掉**超过 60 秒**的残留
     （60 秒保护避免误删刚投递还没处理的文件）。
- 真机验证：

```
Inbox 里放 Stale.ipa（mtime 2 小时前）+ Fresh.ipa（刚创建）
→ 重新打开 App
之后：只剩 Fresh.ipa，Stale.ipa 已被删除
```

## 18. 1.5.8：分享进来会变成两份

- 原因：同一个文件被投递两次——冷启动时 `didFinishLaunching` 的
  `UIApplicationLaunchOptionsURLKey` 一次，随后 `application:openURL:options:`
  又一次；两次都走 `importURL:`，第二次发现同名文件已存在就写成 `xxx_2.ipa`。
- 修复：
  1. **10 秒去重**：记录上次导入的「文件名 + 字节数」，同签名在 10 秒内再次到达直接忽略；
  2. **同名同尺寸复用**：目标文件已存在且大小一致时，直接选中已有文件，不再复制出一份；
  3. 被忽略/复用的情况下，若来源在 `Inbox` 依然会删掉原件；
  4. 复制失败会记录明确原因（之前的静默失败看不出来）。
- 验证（`OreUIPatcher importtest <file>` 连续投递同一文件两次）：

```
D/io  收到分享文件 Minecraft_1.21.0_test.ipa · 0.0 MB · 来源=…/Minecraft_1.21.0_test.ipa
D/io  导入完成 → Minecraft_1.21.0_test.ipa
D/io  收到分享文件 Minecraft_1.21.0_test.ipa · 0.0 MB · 来源=…
W/app 忽略重复投递：Minecraft_1.21.0_test.ipa（0.0 s 内第二次）
Documents 里剩余 1 个 IPA：Minecraft_1.21.0_test.ipa
```

## 19. 1.5.9：完整鸣谢

- 「5 · 鸣谢」按原项目的结构重排：项目作者 / 逆向与补丁思路贡献 / 测试与反馈 / 特别鸣谢，
每项下面列出人员与说明；末尾复述「本界面版由原 1.0.1 重制而来」。
- 四个链接做成按钮，点击 `openURL:` 直接跳 Safari：
奕帆雨顺 B 站、樱花祭喵 B 站、xiaoli QQ 空间、银果集团 B 站。
- 交流群 `1125588087` 单独一行，点一下复制到剪贴板并提示「已复制群号」。
- 文案进了 6 种语言（人名保持原样）。
- 顺带修掉一个语言包格式错误：英文里那句引用带了未转义的英文双引号，会让整份
`en.strings` 解析失败（表现是该语言全部回退中文）；已改为不带引号并加了逐行校验。

## 20. 1.6.0：鸣谢重排 + 交流群跳转

- 布局改成「设置页」那种两列信息行：左侧灰色小标题（项目作者 / 逆向与补丁思路贡献 /
  测试与反馈 / 特别鸣谢）占约 40% 宽，右侧是人员与说明，长文本自动换行。
- 链接不再是一排大按钮，改成整行可点的列表项（右侧 `›`，项间 0.5pt 细分隔线）：
  奕帆雨顺 B 站 / 樱花祭喵 B 站 / xiaoli QQ 空间 / 银果集团 B 站 / 加入交流群 / 关于本工具。
- **交流群改成真跳转**：优先 `mqqapi://card/show_pslcard?…uin=1125588087&card_type=group`
  打开 QQ 群卡片，其次退回 `mqq://`，都没装才复制群号并提示。
  `Info.plist` 里加了 `LSApplicationQueriesSchemes = [mqq, mqqapi]`，
  否则 `canOpenURL:` 在 iOS 9+ 会永远返回 NO。
- 点击反馈：`OPLinkRow` 按下时 alpha 0.5。
- 顺带删掉上版遗留的旧 `creditsLink:` / `copyGroupNumber`（重定义冲突）。

## 21. 1.6.1：鸣谢补充

- 「测试与反馈」加入 **开朗的2年**（xiaoli、奕帆雨顺、银果集团、开朗的2年）。
- 链接列表新增一行「开朗的2年的 B 站空间」→ <https://b23.tv/IMDsTrm>。
- 文案已进 6 种语言；语言包逐行格式校验通过。

## 22. 1.7.0：布局改版（P0 + P1）+ 折叠屏自适应

**结构换成“可重排的卡片”**：每个 build 方法改成返回卡片，`layoutSections` 负责装配。

| 宽度 | 布局 |
|---|---|
| compact（手机 / 折叠态） | 单列：导入 → 处理 → 日志 → 调试 → 鸣谢 |
| regular（iPad / 折叠展开 / 分屏宽） | 两列：左「导入+处理」，右「日志+调试+鸣谢」，最大宽 1000 |

- 切换时机：`traitCollectionDidChange:`（水平 size class 变化）+ `viewWillTransitionToSize:`
  （旋转/分屏/折叠展开），不写死任何机型。
- 折叠屏按尺寸类判断，不依赖机型名；compact↔regular 来回切换会重排而不是拉伸。

**P0**

1. 日志卡默认**折叠成一行**（`3 · 日志   12 条 ▸`），点标题展开到 220pt，处理开始时自动展开；
2. 包名从大按钮改成**设置行**（左「包名」右值 + `›`），第二张卡不再拥挤；
3. 文件列表加 0.5pt 分隔线，「已处理」用灰底胶囊；
4. 空态由**虚线投放区**承担（点一下选 IPA），不再是一行灰字。

**P1**

5. 两列布局（见上）；
6. 按钮层级收敛：主操作=实心，设置/跳转=列表行（包名、分享日志、鸣谢链接、关于），
   次要=文字/图标（导航栏）；
7. 导航「选择」改用 `checkmark.circle` 图标（iOS 13+，老系统回落文字），进入多选变「完成」。

截图：`preview/layout_phone.png`（402×900）、`preview/layout_fold.png`（780×1050）、
`preview/layout_batch.png`（多选态）。

## 23. 1.7.1：误导性文案排查

| 位置 | 之前（有误导） | 现在 |
|---|---|---|
| 仅去 OreUI 说明 | 「只改 8 字节；产物未签名，用巨魔安装即可」——「即可」太绝对，没提未越狱要重签 | 「只改 8 字节，不注入任何文件。产物未签名，越狱设备可用 TrollStore 装，未越狱设备需要重签」 |
| 注入模式说明 | 「HyniSign 绕过签名校验，不用巨魔也能登录 Xbox」——把原作者的说法写成了既成事实 | 「按原作者说明，HyniSign 可让证书签名的版本也登录 Xbox 账号…产物未签名，需要重签」 |
| 「导出结果」 | 实际只是分享面板，没导出到任何位置 | 「分享产物」 |
| 按钮下状态 | 永远写「选一个包，然后开始」，即使已经选好了 | 按状态变化：无包 / 未选中 / 「已选：xxx.ipa」 |
| 完成提示 | 被 `updateActionState` 覆盖成「已选：…」 | 完成/失败提示最后写入，不会丢 |
| 导航「选择」 | 上一版改成了勾号图标，容易被理解成「已选好」 | 回到文字「选择 / 完成」 |
| 关于 | 只有三条要点，没有版本号 | 补了「产物未签名：越狱用 TrollStore、未越狱要重签」「注入要连 dylib 一起签」和版本号 |

## 24. 1.7.2 / 1.7.3

- 1.7.2：「导出结果」→ **「用其他 App 打开」**，下面加一行说明「发给 TrollStore、签名工具，或存到「文件」」——
  按钮点开的确实是系统分享面板，旧名字容易让人以为会导出到某个目录。
- 1.7.3：注入模式文案改成肯定语气（作者本人已在未越狱设备实测 Xbox 登录可用），
  「关于」里同步写上；另外把 `NSSearchPathForDirectoriesInDomains` 全部换成
  `OPDocumentsPath()`（拿不到时回退 tmp），避免容器异常时 `rescan` 拿到 nil 抛异常。

### 已知问题（更新方式导致，不是代码问题）

在开发过程中我多次用「直接替换已安装 `.app` 里的二进制 + `uicache -p`」的方式更新，
TrollStore 安装的应用在反复替换后，LaunchServices 里 `dataContainerURL` 会变成 null，
之后 `uiopen` 无法启动（`launchctl` 里没有进程）。此时：

- `./OreUIPatcher selftest` 能正常跑 → 二进制本身没问题
- 离屏渲染 `snapshot` 也正常 → 界面代码没问题

**修复方式：用 TrollStore（Lite）重新安装一遍 IPA**，它会重建容器并重新登记，
即可恢复。正常用户安装不需要关心这个。

## 25. 1.7.4：启动闪退（真实 bug，已修）

**根因**：1.7.3 里我把所有
`[NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, …) firstObject]`
批量替换成 `OPDocumentsPath()`——**连 `OPDocumentsPath()` 自己的函数体也被替换了**：

```objc
static NSString *OPDocumentsPath(void)
{
    NSString *d = OPDocumentsPath();   // 无限递归 → 栈溢出
    ...
}
```

`didFinishLaunching` 里 `OPDebugSys(@"…", OPEnvironmentSummary())` 会先求值参数，
`OPEnvironmentSummary` 又调用 `OPDocumentsPath()`，于是**每次启动必崩**。
这也解释了为什么“删除重装也没用”——包本身就有问题。

**定位方式**（这台机器没有 CrashReporter，拿不到 .ips）：

1. 加 `OP_BOOT=1` 环境变量入口：在 CLI 里手动调用
   `-[OPAppDelegate application:didFinishLaunchingWithOptions:]`，绕开 SpringBoard；
2. 在关键步骤打 `fprintf(stderr, …)` + `fflush`；
3. 卡在 `E5b bundlePath` 与 `E6 docs` 之间 → 锁定 `OPDocumentsPath()`；
4. 打开函数体一看就是自递归。

**修复**：函数体恢复成真实的 `NSSearchPathForDirectoriesInDomains` 调用。

**验证**：

```
$ OP_BOOT=1 "./OreUI Patcher.app/OreUIPatcher"
boot: start
boot: delegate
boot: didFinishLaunching=1
boot: runloop ok
```

（`OP_BOOT` 入口保留在代码里，以后启动问题可以先用它复现，不用装到设备上看。）

## 26. 1.7.5：多选里的「完成」名实不符

- 现象：进入多选后右上角是「完成」，点它只是退出多选并清空勾选，真正的动作在底部
  「处理选中 / 删除选中」——「完成」会让人以为会确认选择。
- 修改：改成 **「取消」**（`UIBarButtonItemStylePlain`），语义与行为一致：
  退出多选、清空勾选；批量操作只从底部条发起。
- 与 iOS 相册/文件的多选行为一致：取消 = 放弃本次选择。

## 27. 1.7.6：默认语言

- 系统首选语言不在 6 种支持语言内时，原先回落到英文；现改为回落 **简体中文**。
- README 明确写出 6 种语言与默认语言。

## 28. 1.7.7：新图标 + 网易版说明

- 应用图标换成「两人举着禁止 Ore UI 牌子」的图，12 个尺寸全部重新生成（RGB、无 alpha）。
- 「关于」与 README 增加：**支持网易版 Minecraft（已实测；封号后果自负）**，6 种语言同步。
- 生成图标的弯路记一笔：在设备上用独立 CLI 画图、写文件，都被 roothide 的路径映射吞掉
  （`write` 返回成功但文件不存在，或 `Operation not permitted`）。
  最后改成纯 Node 解码 PNG → 面积平均缩放 → 重新编码，直接写工作区，稳定且可复现。

## 29. 1.8.0：GitHub 入口 + 启动检查更新

- 导航栏左上角新增 GitHub 图标（透明底模板图，点击打开仓库地址）。
  - 第一个版本直接用官方 PNG，白底被模板渲染成整块蓝色方块；
    改成「亮度转 alpha」把白底抠透明后才正常（本地脚本，未包含在仓库）。
- 启动 1.5 秒后请求 `releases/latest`：
  - 比对 `tag_name` 与 `CFBundleShortVersionString`（按 `.` 分段数值比较）
  - 有新版弹窗：标题「发现新版本 x.y.z」，正文是清洗过 markdown 的更新日志
  - 三个按钮：**更新**（打开资产直链）/ **此版本不再提醒**（写入 `OPSkipVersion`）/ **忽略**
  - 命令行模式（`gOPCLI`）不联网，离屏渲染不受影响
- `updatecheck` CLI 用于验证：`current=1.8.0 latest=v1.7.7 newer=0`，直链解析正确。

## 30. 1.8.1：本地化补全 + 更新面板

- **问题**：语言切到英/日/韩后，「从「文件」选择 IPA」的空态仍是中文。
原因不是代码没走 `T()`（`OPLabel` 内部会调），而是**语言包里缺这些词条**，`T()` 拿不到就回退 key。
- 补了 12 条 UI 文案（投放区两行、空列表、原包名、模式说明、暂无日志、日志条数、模式名等），5 种语言各一份。
- 验证：`OP_LANG=en` / `OP_LANG=ja` 离屏渲染，投放区分别显示
“Choose an IPA from Files” / “「ファイル」から IPA を選択”。
- 剩下未翻译的是 `OPDebug*` 调试日志（只有开启调试才会出现）与语言名称本身，属预期。
- 更新提示从 `UIAlertController` 换成可滚动的 `OPUpdateSheet`：长更新日志不再被裁切，三个按钮同样保留。
- 「关于」的格式化字符串少了一个 `%@`（加网易版那条后）已修正。
- 项目作者改为「xiaoli、银果集团」（按需求不写进更新日志）。

## 31. 1.8.2：鸣谢链接纠正

- 奕帆雨顺 / 樱花祭喵 两个人的 B 站空间链接放反了，已互换：
- 奕帆雨顺 → <https://space.bilibili.com/498528472/>
- 樱花祭喵 → <https://space.bilibili.com/648037057>
- README 同步。

## 32. 1.9.0：改名 + 分享导入入口

- 应用名改为 **「去OreUI打包」**：`CFBundleDisplayName` / `CFBundleName` 与导航大标题一起改，
分享面板里也会显示这个名字。
- 导入区新增 **「从其他 App 分享导入」** 行（列表行样式），点开说明分享导入的三步流程：
「文件」里长按 .ipa → 分享 → 选「去OreUI打包」；导入后自动选中。
之前只有「从「文件」选择 IPA」一个入口，容易让人以为只能点选。
- 新文案进 6 种语言。

## 33. 1.9.0（续）：应用名本地化

- 之前 `CFBundleDisplayName` 写死中文，桌面图标在任何系统语言下都是「去OreUI打包」。
- 新增 `app/lproj/<lang>.lproj/InfoPlist.strings`（zh-Hans / zh-Hant / zh-HK / en / ja / ko），
  `build.sh` 会把它们拷进 bundle，系统按**系统语言**显示：
  - 简体/繁體/香港：去OreUI打包
  - English：OreUI Patcher（按作者要求保留原名）
  - 日本語：OreUI リムーバー
  - 한국어：OreUI 리무버
- App 内大标题走 `T(@"去OreUI打包")`，跟随**应用内**的「文A」切换；
  两套语言来源不同是 iOS 的正常行为（桌面名跟系统，App 内文案跟应用设置）。
- 验证：`OP_LANG=en` 离屏渲染，标题显示 “OreUI Patcher”（英文名最终保留原名）。

## 34. 1.9.1：侧滑分享 + 分享导入修复

**侧滑分享**
- 文件行左滑现在是两个按钮：`分享`（蓝）+ `删除`（红），各 56pt。
- 两段吸附：轻滑只露「删除」（56pt），继续往左滑才带出「分享」（112pt）——
  避免一上来就把文件名挤出屏幕。
- 滑开时隐藏行尾的选中勾，防止和按钮挤在一起。
- 原来的「用其他 App 打开」按钮从处理卡片移除（用户反馈太绕），分享统一走侧滑。

**分享导入修复**（分享 Minecraft.ipa 进来偶尔不导入）
- 复制改到后台队列，不再在主线程拷 700MB，启动瞬间界面不卡。
- 复制前确保 Documents 存在（全新安装时目录可能还没建，之前会静默失败）。
- 复制失败自动重试一次（分享刚落地时文件可能还在写入）。
- 失败时弹「导入失败」并给出原因，不再静默。
- 补上旧式 `application:openURL:sourceApplication:annotation:` 回调。

## 35. 1.9.1（续）：Inbox 清理策略

- 之前 `OPCleanInbox` 在**启动后 3 秒**和**每次回前台**各跑一次，删除 Inbox 里超过 60 秒的文件，
  但不看是否正在被导入——大文件导入较久时可能被半路删掉，表现为「分享进来没反应」。
- 现在：
  - **只在启动时清理一次**（回前台不再清理），符合“每次打开 App 清理”的预期；
  - 阈值 60 秒 → **10 分钟**；
  - 清理时跳过 `activeImports` 里正在复制的源路径。

## 36. 1.9.3：分区标题换成图标

- 五个分区标题（导入 IPA / 处理 / 调试 / 鸣谢 / 资源）在 iOS 13+ 改用 SF Symbol 图标
  （`square.and.arrow.down` / `wand.and.stars` / `ladybug.fill` / `heart.fill` / `shippingbox.fill`），
  不再显示「1 ·」「2 ·」编号；文字仍是原来的本地化标题，切换语言后图标和文字都正常。
- 图标用 `NSTextAttachment` 拼进 `attributedText`，标题打上 `tag = 1001`；
  `renumberSectionLabel:index:` 直接跳过带 tag 的标题，避免自动编号把数字再写回去。
- iOS 12 取不到 SF Symbol，自动回退为原来的「N · 标题」文字，旧系统行为不变。
- 版本号 1.9.3（build 57）；产物二进制中可查到五个 symbol 名称，iPad 实机界面显示为图标标题。

## 37. 1.9.4：取消、空间检查、中断保护与无障碍

- **处理中可取消**：忙时导航栏右侧只显示「取消」（iOS 12 同样为文字按钮），
  `OPCancelRequested` 用 C11 原子变量通知后台引擎；引擎在解包前/后、定位后、注入后、
  重写每 64 项、收尾后、校验后检查。取消时关闭写入、删除 `.partial` 和临时二进制，
  单文件与批量都不弹「处理失败」，状态显示「已取消」。
- **屏幕保持常亮**：忙时 `idleTimerDisabled = YES`，结束恢复；忙时禁用左上「文A」和 GitHub 按钮。
- **磁盘空间检查**：找到主程序后按「源包 + 主程序解压大小 + 64 MB」检查可用空间，不足时明确提示所需/可用容量。
- **半成品保护**：产物先写 `<name>.ipa.partial`，8 字节校验通过后再 rename；
  启动时立即清理上次崩溃留下的 `.partial`（在用户能点开始前执行）。
- **批量进度**：引擎进度按 `(batchIndex + fileProgress) / batchTotal` 映射，进度条不再每个文件从 0 重新走。
- **文件选择器导入**：`UIDocumentPickerModeImport` 的临时文件改为 `moveItemAtURL`，跨卷时才退回 copy，少一次整包复制。
- **错误弹窗标题**：`presentError:title:` 按场景使用「导入失败 / 删除失败 / 清理失败 / 无法处理 / 处理失败」，
  标题和「分享日志」走本地化；没有调试日志文件时不显示分享按钮。
- **无障碍**：投放区、设置行、链接行补标签和按钮 trait；文件行自定义操作增加「分享」；语言按钮补 VoiceOver 标签。
- **模式记忆**：`OPLastMode` 之前只写不读，现在启动时恢复上次选的模式。

验证（iPad 17.2 本机，clang 14.0.0）：

| 项 | 结果 |
|---|---|
| 目标 | `LC_BUILD_VERSION minos 12.0.0`、sdk 16.4.0；`-Wunguarded-availability -fsyntax-only app/main.m` 无警告 |
| 合成样本仅去 OreUI | 成功，输出 802 字节，无 `.partial` 残留 |
| 合成样本 `--inject` | 成功，输出 29 427 字节，3 个 dylib 已加入 |
| `selftest` | 通过 |
| busy 态离屏渲染 | 右上角「取消」出现，左上语言/GitHub 已置灰；见 `preview/test194_busy_ipad.png` |
| 未实测 | 700 MB–2 GB 真实包上的取消交互；iOS 12 真机（目前只验证了编译目标与 availability） |

## 38. 1.9.4（续）：时间信息、无障碍、系统 API 与多选交互

版本号 1.9.4（build 61）。这是 1.9.4 的第二批改动（4 / 5 / 6 三项）、多选入口修复和过渡动画。

### 处理时间与当前步骤

- 处理中状态区显示三行：当前文件（或批量第 N/M 个）、当前步骤、已用时间与预计剩余时间。
  例：`正在处理：Minecraft_1.26.70.ipa` / `重写打包 0 / 35668` / `已用 00:12 · 预计剩余 00:16`。
- 计时器 1 秒刷新，加入 `NSRunLoopCommonModes`，滚动列表时也不会停；进度 ≥5% 且已运行 ≥2 秒后才估算剩余时间，
  按 0.7 / 0.3 平滑，上限 99 小时；进度 ≥99.5% 显示 00:00。
- 取消后状态固定为「正在取消…」，不再被计时器和引擎回调覆盖。
- 批量完成/取消的最终状态改到 `rescan` 和 `updateActionState` 之后写入，
  修掉了批量完成/取消时最终状态会被「已选：…」覆盖的问题。

### 动态字体与布局（iOS 12+）

- 新增 `OPMultilineButton`：按可用宽度计算多行标题高度；启动/批量/更新面板/关于面板/左滑按钮都改用它，
  避免大字号下标题换行后被按钮背景裁掉。
- 所有自定义按钮标题改为 `numberOfLines = 0` + word wrapping + 动态字体；
  固定高度改为最小高度；日志改用随动态字体缩放的等宽字体；更新面板高度随动态字体放大。
- 投放区、设置行补上下约束，字号放大时高度会跟着长，不再溢出。
- 达到辅助功能字号或 XXL / XXXL 时：
  - iPad / 展开的折叠屏自动改为单列，避免两列过窄；
  - 模式选择从 `UISegmentedControl` 换成两个可换行按钮（选中项实心、未选中描边）；
  - 底部批量操作条改为竖排（计数在上、两个按钮在下）。
- 修复：view 还没有加载完成时收到字号变化通知会访问尚未创建的按钮，触发
  `attempt to insert nil object from objects[0]` 崩溃；现在只有控件已创建才更新样式。
- 分区标题的 SF Symbol 图标随 headline 动态字号缩放（iOS 13+）。

### VoiceOver 与减弱动态效果

- 进度条补 `accessibilityLabel` 与 `accessibilityValue`（百分比）。
- 开启 VoiceOver 时：开始/批量开始播报一次；整批进度跨过 25% / 50% / 75% 各播报一次；
  成功、取消、批量结束播报最终状态；失败由系统错误弹窗朗读。
- 开启「减弱动态效果」时：文件行侧滑不再做动画、日志展开不做动画、鸣谢链接展开/收起不做动画。

### 系统 API 与清理

- iOS 13+ 的语言按钮改用 SF Symbol `globe`；iOS 12 仍显示「文A」。
- iOS 14+ 使用 `UIDocumentPickerViewController initForOpeningContentTypes:@[UTTypeData] asCopy:YES`；
  iOS 12 / 13 回退旧 `initWithDocumentTypes:inMode:`。
  `build.sh` 对 UniformTypeIdentifiers 使用 `-weak_framework`，并用
  `__IPHONE_OS_VERSION_MAX_ALLOWED >= 140000` 保护旧 SDK 编译。
- 移除未使用的 `selectImageItem`、`lastOutput`、`creditsSection` 和 `zipipa.c` 的 `w64`。
- 引擎里没走 `T()` 的「这个包里找不到… / 这个 IPA 已经去过… / 产物校验失败… / 找不到 dylib…」改为走本地化。
- 清理每种语言 34 条过时词条，补上 3 条缺失词条（`从「文件」选择`、`产物无法重新打开校验：%s`、
  `樱花祭喵%@\n银果集团%@`）。现在每种语言 164 条，无未使用、无缺失中文词条、无格式占位符不一致。

验证（iPadOS 17.2 本机，clang 14.0.0，SDK 16.5）：

| 项 | 结果 |
|---|---|
| 编译 | 0 warning（`w64` 已移除）；`-Wunguarded-availability -fsyntax-only` 无警告 |
| 目标 | `LC_BUILD_VERSION minos 12.0.0`、sdk 16.4.0；`LC_LOAD_WEAK_DYLIB UniformTypeIdentifiers` 已确认 |
| 合成样本 | 仅去 OreUI 成功（802 字节），`--inject` 成功（29 427 字节），无 `.partial` |
| selftest | 通过（右滑命中为 `OPMultilineButton` 子类） |
| 文档选择器 | iPadOS 17.2 上调用 `pickTapped` 成功呈现 `UIDocumentPickerViewController` |
| 词条审计 | 五种语言各 164 条；未使用 0、缺失中文词条 0、格式占位符不一致 0 |
| 主界面渲染 | 320×568、393×852、568×320、780×1050（折叠屏展开）、810×1080，以及英文；均无崩溃 |
| 大字号渲染 | 辅助功能 XL / XXL / XXXL 离屏渲染：单列、模式按钮、批量条均能显示；修复了 view 加载前字号变化导致的崩溃 |
| 预览 | `preview/test194_busy_iphone_se.png`、`test194_busy_iphone15.png`、`test194_busy_duo_expanded.png`、`test194_busy_ipad.png`、`test194_busy_iphone_se_large_full.png`、`test194_busy_ipad_large_full.png`、`test194_select_large_iphone_se.png`、`test194_busy_ipad_en.png` 等 |
| 未实测 | iOS 12 真机、最新 iOS 正式版真机、iPhone Duo 真机（仅用 780×1050 与 320×568 两种宽度模拟折叠/展开）、VoiceOver 开启时的实际播报节奏、700 MB–2 GB 真实包上的时间/取消交互 |

### 多选模式入口修复（build 60）

- 多选模式下隐藏主「开始处理」按钮和单文件状态行，只保留底部「处理选中 / 删除选中」；退出多选后恢复。
- `toggleSelecting` 统一调用 `updateActionState`，进入/退出时按钮和状态即时刷新；`OP_SELECT` 预览钩子也走完整刷新。
- 截图验证：
  - `preview/test194_select_ipad_fix.png`：多选时主按钮和状态行隐藏，底部「处理选中」可用；
  - `preview/test194_idle_ipad.png`：普通状态，主按钮和「已选：…」正常显示；
  - `preview/test194_select_ipad_large.png`、`test194_select_large_iphone_se.png`：大字号多选，底部条竖排，主按钮不显示。
- `selftest` 通过；编译无新增警告。

### 多选过渡动画（build 61）

- 进入多选：底部操作条从下方滑入并淡入（0.18s）；主「开始处理」按钮和单文件状态先淡出，再收起布局（0.18s + 0.16s）。
- 退出多选：底部操作条滑出并淡出；主按钮和状态行淡入并展开（0.24s）；退出动画期间底部按钮禁用，防止误触。
- 文件选择：勾选标记做交叉淡化并轻微弹动；普通单选和批量多选都走同一动画。
- 开启「减弱动态效果」时跳过上述动画，直接切换状态。
- 验证：`OP_SELECT`（执行进入多选、点选两行并等待动画）和 `OP_SELECT_EXIT`（进入后退出）的最终状态截图均正确；无崩溃。截图仍为 `preview/test194_select_ipad_fix.png`、`test194_select_ipad_large.png`、`test194_select_iphone_se.png`、`test194_select_large_iphone_se.png`。
- 说明：截图验证的是动画结束后的最终状态；实际动效节奏需要在真机上确认。
