# NOTICE

本仓库是「Minecraft iOS IPA Ore UI 自动处理工具 1.0.1」的原生 iOS 重写版
（界面、C 引擎、构建脚本为本仓库新增；打补丁思路与三个 dylib 来自原项目）。

## 第三方内容

| 内容 | 来源 | 说明 |
|---|---|---|
| 打补丁思路、`getTechStackForScreen` 定位方法 | 原项目作者 **xiaoli**、**奕帆雨顺** | 本仓库的 C 实现按 `main.py` 逐条移植 |
| `dylibs/HyniSign.dylib`、`libhynisloader.dylib`、`HyniSwizzleFPS.dylib` | 原项目分发包 | 预编译二进制，本仓库未修改，仅原样收录以便构建 |
| 界面与交互 | 本仓库 | 原生 UIKit 重写 |
| `core/macho.c`、`core/zipipa.c`、`core/inject.c` | 本仓库 | 由 Python 版移植为 C |

原项目与致谢名单：

- 项目作者：xiaoli
- 逆向与补丁思路贡献：奕帆雨顺
- 测试与反馈：xiaoli、奕帆雨顺、银果集团、开朗的2年
- 特别鸣谢：樱花祭喵（提供仓库）、银果集团（提供砸壳调试与适配机会）

## 商标与免责

- Minecraft 是 Mojang Synergies AB 的商标。本仓库与 Mojang、Microsoft 无任何关联，
  未获得其授权或认可。
- 本仓库不包含 Minecraft 本体、不提供砸壳工具、不提供签名证书。
- 修改游戏二进制可能违反 Minecraft 使用条款；本项目仅供学习研究，
  请在遵守当地法律与软件许可的前提下使用。

## 许可证范围

`LICENSE`（MIT）只覆盖本仓库自行编写的代码。`dylibs/` 下的预编译二进制
版权归其原作者，随原项目分发，仅用于学习研究。
