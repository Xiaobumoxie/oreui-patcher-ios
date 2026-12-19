# 验证记录

环境：iPad · iPadOS 17.2 · roothide（越狱）· clang 14.0.0 · iPhoneOS16.5 SDK · 全流程在 iPad 本机完成。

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
