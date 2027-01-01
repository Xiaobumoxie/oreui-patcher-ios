# 去OreUI打包 · iOS 原生版

应用名：

- 简体中文 / 繁體中文（台灣 · 香港）：去OreUI打包
- English：OreUI Patcher
- 日本語：OreUI リムーバー
- 한국어：OreUI 리무버

桌面名跟随**系统语言**，App 内标题跟随**「文A」**。

为**未越狱的 iPhone / iPad（含折叠屏 iPhone Duo）**设计：把桌面/越狱脚本版 [OreUI_Patcher]（Python + 本地 Web 界面）重写成**一个原生 iOS App**。

它本身不依赖越狱——用你自己的证书重签即可安装；装了 TrollStore 的设备也可以直接装。具体见「安装」。
把你自己砸壳的 `Minecraft.ipa` 丢进 App，它负责定位 `getTechStackForScreen`、把函数头 8 字节改成
`mov w0, #0; ret`，再流式重打包出一个 `*_No_oreui.ipa`。

处理全程离线、不上传；只有检查更新 / 下载更新时会访问 GitHub。产物未签名（签名交给你自己的证书）。
国际版与**网易版**都支持（网易版为实测结果，封号风险自负）。

---

## 1. 它做了什么

| 步骤 | 实现 |
|---|---|
| 读 IPA | 自己写的 ZIP 中央目录解析（C，`core/zipipa.c`），不解包整包 |
| 找 Info.plist | `Payload/*.app/Info.plist` → `CFBundleExecutable` |
| 解主程序 | 流式 inflate 到临时文件（314–350 MB） |
| 定位函数 | 移植 `main.py` 的两套策略：`named-registration`（`getTechStackForScreen` 交叉引用）与 `LC_FUNCTION_STARTS-structural`（指令形状打分） |
| 打补丁 | 写 `00 00 80 52 C0 03 5F D6`（`mov w0,#0; ret`） |
| 注入（可选） | `core/inject.c`：在 load commands 后面追加 3 条 `LC_LOAD_DYLIB`，并把 `HyniSign / libhynisloader / HyniSwizzleFPS` 以 0755 写进 `.app` |
| 光影加载（可选） | 选择 `.mcpack` / `.zip`；读取目标 IPA 的 RenderDragon material 版本（支持 v22/v23/v25/v26/v28），校验 manifest/renderer/Metal；兼容带注释的 manifest 和外层多平台合集包；旧版 material 自动转换到目标 v26/v28；HynisLoader 仍按旧路径注入 `.app` 根目录（`@executable_path/libhynisloader.dylib`）；导出未签名 IPA + 转换后的光影包 |
| 重打包 | 逐 entry 拷贝，只有主程序重新 deflate；保留压缩方式、时间戳、属性、注释 |
| 自校验 | 重新打开产物、在补丁偏移回读 8 字节比对，不一致就删掉输出 |

**不做的事**：不砸壳（需要 DumpDecrypter 之类）、不签名。光影包会自动做 `.material.bin` 格式转换，但不保证旧着色器逻辑在目标版本上完全一致。

## 2. 兼容性

- **网易版**：支持网易版 Minecraft（已实测；**封号后果自负**）
- **两种导入方式**：点投放区从「文件」选，或在「文件」里长按 IPA → 分享 → 选「去OreUI打包」，
  导入区里有「从其他 App 分享导入」入口说明具体步骤
- **新 UI 单选目标**：IPA 行显示 20pt 自绘单选圆环（与多选复选框同尺寸）；点击已选行取消选择，点击其他行切换目标；未选择时底部主操作条向下滑出隐藏，检测按钮禁用。新 UI 多选管理使用同尺寸自绘圆角方形复选框和短描边勾选动画，退出后恢复单选目标；旧版 UI 保持原有样式和交互
- **GitHub 入口**：统一放在「资源」卡片的「打开 GitHub 仓库」行，不再在导航栏重复放 GitHub 图标
- **资源**：资源卡片提供「下载成品包」（网盘）和「打开 GitHub 仓库」两个入口
- **调试日志**：可开启、可分享（失败弹窗内也能直接发）、可清理
- **分区标题图标**：新 UI 和经典样式在 iOS 13+ 用 SF Symbols 图标，iOS 12 用内置矢量图标；经典样式使用无底色图标，不再强制叠加「N · 标题」编号
- **启动检查更新 / 应用内下载更新**：读取 GitHub Releases 最新版本，有新版弹更新日志；点「更新」后在 App 内下载 IPA（显示进度、可取消）。若当前 App 是通过 TrollStore 安装的，下载完成后自动交给 TrollStore 安装；否则自动打开系统分享面板，让你选择 ESign / Feather / AltStore 等签名软件重签安装。更新面板会显示检测到的安装方式；下载地址必须是 GitHub 的 HTTPS 发布地址，下载后会校验 ZIP、Info.plist、版本号和 GitHub 提供的 SHA-256 摘要，缺少摘要或校验失败会拒绝更新；安装新版本后首次启动会自动清理下载好的更新包
- **检测能否处理**：处理前可点「检测能否处理」，检测内容按当前模式变化：`仅去 OreUI`、或没有选光影包的 `去 OreUI + 注入` 检测 `getTechStackForScreen`；`仅光影` 与带光影包的 `去 OreUI + 注入` 改为检查 RenderDragon/material 版本、HynisLoader 和光影包校验结果，不再错误地显示 OreUI 定位信息。结果面板可滚动，显示目标版本、material 版本、光影包统计或失败原因，可直接「开始处理」或「关闭」；只有检查通过才显示「开始处理」
- **处理中可取消**：长时间处理时右上角出现「取消」，屏幕保持常亮，避免自动锁屏；批量处理也能中途取消
- **磁盘空间检查**：开始前确认「源包 + 解出的主程序 + 64 MB」的空间，不够会直接提示所需和可用容量
- **中断不留坏包**：产物先写 `.partial`，校验通过后才改成正式文件名；取消或进程被杀不会在列表里留下半成品
- **导入不重复复制**：从「文件」选择 IPA 后直接移动到 App 目录；从其他 App 分享进来仍走复制 + Inbox 兜底
- **时间信息**：处理中显示当前步骤、已用时间和预计剩余时间；阶段进度按主程序/entry 数据量、压缩档位和包结构动态分配，解包、重写主程序、复制 entry 都按字节推进，批量处理按 IPA 文件大小加权；预计剩余随进度更新，变快立即缩短、变慢平滑
- **压缩预设**：处理页可选择「快速 / 标准 / 更小」三种压缩档位，分别对应不同的处理速度和产物体积
- **新界面与自适应布局**：新 UI 仅 iOS 14+ 使用，顶部为版本徽章和简介，导入与处理放在主任务区，设置/调试/鸣谢降为辅助区，资源卡片全宽放在底部；选中 IPA 后，主操作「开始处理」固定在底部安全区上方，检测按钮留在处理区。iPhone 竖屏/窄窗口用单列流式布局，iPad、iPhone Duo 展开态和横屏用双栏，超大字号自动改为单列；8pt 栅格、16/24pt 间距、16pt 卡片内边距和统一圆角/阴影。双栏各自按内容自然高度排列、不强制等高；IPA 列表超过最大高度后在卡片内滚动，滚动位置在横竖屏和分屏切换时保留。iOS 12/13 固定使用经典 UI
- **iOS 12 图标降级与深色模式**：iOS 13+ 使用 SF Symbols，iOS 12 使用 App 内置 Core Graphics 矢量降级图标（导入、处理、设置、调试、鸣谢、资源、文件、信息、语言等）；iOS 13+ 支持浅色/深色动态颜色。iOS 15+ 的面板改用系统 sheet（拖动条、可下拉关闭）；模式切换、日志展开、多选操作条使用弹簧动画，按钮带按压回弹
- **新 UI 风格开关**：仅 iOS 14+ 显示，默认开启；关闭后立即恢复经典宽屏双栏（左列导入/处理，右列设置/调试/鸣谢/资源）、紧凑单列、系统分段控件、处理卡片内「开始处理」和说明下方的版本文字，底部操作条隐藏；语言/清理日志回到系统 `UIAlertController`，关于/帮助/检测使用分组背景 + 普通文本滚动 + 标准按钮；选择结果持久化。iOS 12/13 不显示设置卡片和开关，即使 `OPUseModernUI` 持久化为 true 也强制经典
- **无障碍**：VoiceOver 能读出分区/设置/链接行的标签，分区标题提供标题语义、文件行提供大小/已处理信息与「分享 / 删除」自定义操作、模式按钮提供选中状态；重要弹窗出现时发送屏幕变化通知，日志/鸣谢展开时发送布局变化通知；
  处理进度在 25% / 50% / 75% 和完成、取消时播报，进度条提供百分比数值；
  超大字号时自动改为单列，模式选择改为可换行按钮；开启「减弱动态效果」时取消滑动和展开动画
- **上次模式会记住**：处理模式（仅去 OreUI / 去 OreUI + 注入 / 仅光影）会在下次启动时恢复
- **系统 API 适配**：iOS 14+ 的文档选择器使用 UTType 新 API，iOS 12/13 自动回退旧接口；
  iOS 13+ 的语言按钮使用 SF Symbol 地球图标，iOS 12 回退「文A」

- **兼容系统**：iOS 12.0 – 最新 iOS 正式版
- **最低系统：iOS 12.0**（`LC_BUILD_VERSION minos 12.0`，所有 iOS 13+ API 都有 `@available` 回退）
- **兼容机型**：所有可升级到 iOS 12.0 或更高版本的设备——非全面屏 iPhone、刘海屏 / 灵动岛 iPhone、
  iPhone Duo 折叠屏（折叠与展开）、非全面屏 / 全面屏 iPad
- **布局**：Auto Layout + `safeAreaLayoutGuide` + `readableContentGuide`，内容最大宽度 660pt 居中；
  iPad 分屏/横屏只靠约束，不写死尺寸；超大字号时优先保证可读性，改为单列
- **深色模式**：全部用语义色（iOS 12 上退化为浅色）
- **多语言**：简体中文 / 繁體中文（台灣）/ 繁體中文（香港）/ English / 日本語 / 한국어，右上角地球图标（iOS 13+；iOS 12 为「文A」）随时切换，也可以跟随系统；日志和错误提示一起翻译
- **鸣谢**：底部的「鸣谢」卡片列出原作者与贡献者，点「关于」看使用条款提示
- **改包名 + 常用包名**：处理页有「包名：原包名」按钮，填一个新 Bundle ID（如 `com.you.minecraft`）就能和 App Store 版 Minecraft 共存；留空则保持原包名。主 Info.plist 与 PlugIns/*.appex 的 ID 会一起改。填过的 ID 会记进「常用包名」（最多 5 个，最近优先），再点按钮直接挑，支持一键清除
- **分享导入**：声明了 `com.apple.itunes.ipa` 文档类型，在「文件」里长按 IPA → 分享，可以直接分享到本应用（中文系统显示「去OreUI打包」，英文系统显示 OreUI Patcher）；App 收到后会复制进自己的目录并自动选中
- **批量选择**：右上角「选择」进入多选，主「开始处理」按钮会自动隐藏，底部条可以「处理选中」（顺序跑，跳过已处理产物）或「删除选中」
- **过渡动画**：进入/退出多选时底部操作条滑入/滑出，主操作区和单文件状态淡出/淡入；点选文件时勾选标记轻微弹动。开启「减弱动态效果」时跳过全部动画
- **自适应布局**：compact 单列、regular 两列（iPad / 折叠屏展开 / 分屏），跟随尺寸类实时重排；超大字号时优先单列
- **行操作**：长按/重按（3D Touch）IPA 弹出「分享 / 删除」菜单；也支持左滑露出同样两个按钮，点一下就把这个 IPA（导入的或产物）从 App 里删掉；同时只允许一行展开，处理过程中禁止删除
- **动态字体**：`UIFontMetrics` 缩放 + `adjustsFontForContentSizeCategory`；按钮、设置行、日志均跟随动态字体，超大字号下模式选择会换成可换行按钮
- **iPad**：支持全部四个方向、`UIRequiresFullScreen = NO`（可分屏）

已知限制：iOS 12/13 的全面屏设备没有自定义启动图，可能以兼容模式（上下黑边）启动；
iOS 14+ 用 `UILaunchScreen` 不受影响。自动交给 TrollStore 安装依赖 TrollStore 的 URL Scheme Enabled；
如果打开的是系统「放大器」，请在 TrollStore 设置里开启。

## 3. 目录

```
oreuiapp/
├─ app/main.m          # 界面 + 处理引擎 + CLI（含文件选择器、模式切换）
├─ app/Info.plist
├─ app/icons/          # AppIcon（脚本生成）
├─ dylibs/             # 随 App 打包的 3 个 dylib（注入时塞进目标包）
├─ core/macho.c/.h     # Mach-O 解析、函数定位、打分（移植自 main.py）
├─ core/inject.c/.h    # LC_LOAD_DYLIB 注入（移植自 injector.py）
├─ core/zipipa.c/.h    # 流式 ZIP 读 / 重写
├─ tools/lscheck.m     # 排查用：查 LaunchServices 是否登记
├─ build.sh            # 一键编译 + ldid 签名 + 打包 .ipa
└─ preview/*.png       # 离屏渲染的界面截图（SE / iPhone / iPad）
```

## 4. 编译

在这台 iPad 上（roothide 越狱，clang 14 + iPhoneOS16.5 SDK）：

```bash
sh build.sh              # 产出 ./OreUIPatcher.ipa
SDK=/path/to/iPhoneOS.sdk OUT=/tmp/build sh build.sh
```

编译命令本质是：

```bash
clang -target arm64-apple-ios12.0 -isysroot "$SDK" -fobjc-arc -O2 \
      -Wl,-dead_strip app/main.m core/macho.c core/zipipa.c core/inject.c \
      -framework UIKit -framework Foundation -framework CoreGraphics -framework QuartzCore \
      -framework ImageIO -framework Security -lz \
      -o "Payload/OreUI Patcher.app/OreUIPatcher"
```

`build.sh` 还会调用可用的 `llvm-strip --strip-all`（签名前执行），并用 `zip -9` 打包；不打包 `Info.plist` 未引用的 `AppIcon1024.png` 和只给非视网膜 iPad 用的 `AppIcon76x76@1x~ipad.png`。

在 macOS 上用 Xcode 的 iPhoneOS SDK 同样可以编译（不需要 Xcode 工程，纯命令行）。

## 5. 装到未越狱设备

产物是**未签名**的（ad-hoc 签名只在越狱机上有效），未越狱设备必须用**你自己的证书**重签：

1. 电脑装 [Sideloadly] 或 AltStore，登录你的 Apple ID（免费 7 天 / 付费开发者 1 年）
2. 把 `OreUIPatcher.ipa` 拖进去，填 Apple ID，Start
3. 手机上「设置 → 通用 → VPN与设备管理」信任证书
4. 首次打开会要求信任，之后就能用

> 免费证书 7 天到期，到期重签一次即可，App 里的 IPA 和产物不受影响。

## 6. 怎么用

1. 打开 App，点「从「文件」选择 IPA」，直接选你砸壳好的 `Minecraft.ipa`
2. 选「处理模式」：
   - **仅去 OreUI**：只改 8 字节，产物 `*_No_oreui.ipa`
   - **去 OreUI + 注入**：额外注入 3 个 dylib，产物 `*_No_oreui_all.ipa`。
     `HyniSign` 会 hook `SecItemAdd/CopyMatching/Update/Delete`、`SecKeyCreateRandomKey/GeneratePair`，
     把签名/钥匙串校验「脱敏」，这样**不用巨魔、只用证书重签也能登录 Xbox 账户**；
     `libhynisloader` 负责装载资源包，`HyniSwizzleFPS` 解帧率上限。
   - **仅光影**：保留 OreUI，只注入 `libhynisloader`；选择的 `.mcpack` / `.zip` 会先校验目标 material 版本和 iOS Metal，必要时自动转换为目标版本（支持目标 v26 和 1.27 预览的 v28），再导出为 `*_ios_<版本>.mcpack`。
   - “去 OreUI + 注入”如果同时选择光影包，就是“去 OreUI + 光影”；也会校验并导出光影包。
   - **光影包**一行在“去 OreUI + 注入”和“仅光影”模式显示；点它选择 `.mcpack` / `.zip`。再次点开可更换、移除或清理全部已保存光影包；移除/清理会删除 App 数据目录里对应的文件。导入的多平台合集包会自动列出 iOS/Hynis 内包供选择（如标准版/Lite）。
3. 点「开始处理」，进度条走完会生成产物；处理中可点右上角「取消」；不需要的包在列表里**左滑 → 删除**即可清掉。已有同名产物时不会覆盖，图形界面会自动改用 `_2`、`_3` 等新文件名。若 IPA 已保存但光影包导出失败，会保留 IPA 并显示「部分成功」；在光影导出前取消也会保留 IPA
4. 产物出现在列表里后，**左滑 / 长按 → 分享**，用你的证书给**这个产物**签一次名再安装

> 光影包：校验 Android GLSL/ESSL 与 iOS Metal 平台、`manifest.json`、`renderer/` 和 material 格式；v22/v23/v25/v26 的旧版 material 会自动转换到目标 v26 或 v28，v28 目前不能降级转换到旧版本；无法解析、加密或包含不支持的平台时会阻断。App 无法直接写入 Minecraft 沙盒，因此采用方案 B：把导出的 `.mcpack` 导入 Minecraft，在 Global Resource Packs 中启用，再安装重签后的 IPA。HynisLoader 使用 App 内已有的 1.4.3 二进制，注入路径仍是旧的 `.app` 根目录，不新增 `Frameworks/` 路径。

> 注入模式要求主程序头部有足够空闲空间（正常 Minecraft 包有 40 KB 左右）；
> 空间不够会直接报错而不是硬改。产物里 3 个 dylib 都已放进 `.app` 并带上 0755 权限，
> 重签时记得让签名工具**连 dylib 一起签**（Sideloadly / ESign 会自动处理，纯 zsign 需加 `-l`）。

命令行也能跑（越狱机 / 有签名的环境）：

```bash
OreUIPatcher patch Minecraft.ipa out.ipa            # 仅去 OreUI
OreUIPatcher patch Minecraft.ipa out.ipa --inject   # 去 OreUI + 注入 dylib
OreUIPatcher locate ./minecraftpe                   # 只定位，不写文件
```

`out.ipa` 必须是还不存在的路径：命令行会拒绝覆盖已有文件，也会拒绝输入和输出指向同一文件。

## 7. 验证记录

- 合成样本（`tools/make_fixture.py`）：定位命中 `LC_FUNCTION_STARTS-structural`，
  offset `0x1000`、score 143，特征与 Python 版一致；补丁后回读 `00 00 80 52 C0 03 5F D6`，
  ZIP CRC 通过，entry 数不变
- 真实包：见 `TESTING.md`

## 8. 致谢

界面上「5 · 鸣谢」里是同一份名单，链接可直接点开，群号点一下复制。

| 角色 | 人员 |
|---|---|
| 项目作者 | **xiaoli**、**银果集团** |
| 逆向与补丁思路 | **奕帆雨顺** |
| 测试与反馈 | xiaoli、奕帆雨顺、银果集团、开朗的2年、梓柒 |
| 特别鸣谢 | **樱花祭喵**（为此项目提供仓库）、**银果集团**（砸壳为我们提供调试、适配机会）、**梓柒**（为项目提供技术支持） |

- 奕帆雨顺的 B 站空间：<https://space.bilibili.com/498528472/>
- 樱花祭喵的 B 站空间：<https://space.bilibili.com/648037057>
- xiaoli 的 B 站空间：<https://b23.tv/tUm3CPv>
- 银果集团的 B 站空间：<https://b23.tv/uLw0ctk>
- 开朗的2年的 B 站空间：<https://b23.tv/IMDsTrm>
- 梓柒的 B 站空间：<https://b23.tv/yG67UCA>
- 反馈 & 交流 QQ 群：**1125588087**

本界面版由原「Minecraft iOS IPA Ore UI 自动处理工具 1.0.1」重制而来，打补丁思路与三个 dylib 均来自原作者。
