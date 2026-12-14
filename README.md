# 启动台 · 原生 macOS 应用

一个用纯 Swift（AppKit）写的 Launchpad 替代品。macOS 26 起系统移除了启动台，这个 App 把它补回来，并且不依赖任何第三方库。

- 纯原生：`swiftc` 直接编译，无 Xcode 工程、无 SwiftPM 依赖
- 系统级液态玻璃：macOS 26+ 直接用 `NSGlassEffectView`，不自己画假玻璃
- 图标真实：直接取系统 App 图标，按浅色/深色两套栅格化缓存，跟随系统外观实时切换

## 系统要求

- macOS 14 或更高（macOS 26 / 27 上是完整效果，老系统退回 `NSVisualEffectView` 毛玻璃）
- Apple 芯片（构建脚本按 `arm64` 编译）
- 构建只需 Command Line Tools，不需要 Xcode

## 构建

```bash
cd Launchpad
bash build.sh
```

产物：`启动台.app`。脚本会：

1. 固定 `DEVELOPER_DIR=/Library/Developer/CommandLineTools`（避免 Xcode 许可挡住编译）
2. `swiftc -swift-version 5 -target arm64-apple-macos14.0 -O Sources/*.swift`
3. 组装 bundle、拷运行时资源、写 `PkgInfo`、做本地 ad-hoc 签名

安装：

```bash
ditto 启动台.app /Applications/启动台.app
xattr -dr com.apple.quarantine /Applications/启动台.app
open -a /Applications/启动台.app
```

## 使用

| 操作 | 效果 |
| --- | --- |
| `⌘ ⇧ L` | 全局快捷键呼出 / 收起 |
| 菜单栏图标 | 打开启动台、重新扫描应用、恢复默认排序、退出 |
| `⌘ F` | 聚焦搜索框 |
| 输入 | 中英文名、拼音全拼（`zhihu`）、拼音首字母（`bdtb`）、子序列模糊匹配 |
| `Return` | 打开搜索结果第一项 |
| `↑ ↓ ← →` | 键盘移动选中项，跨页自动翻页 |
| `Esc` | 依次：关文件夹 → 清空搜索 → 收起 |
| 拖拽图标 | 排序；拖到另一个图标中心松手 = 合成文件夹 |
| 点空白处 | 收起启动台 |

布局（排序、文件夹、每页内容）保存在本地并在开启 iCloud 时写入
`~/Library/Mobile Documents/com~apple~CloudDocs/启动台/布局.json`，两台 Mac 之间自动同步。

## 内置更新

启动后会自动比对远端版本清单（`布局.json` 同目录的 `update.json`，或 `LaunchpadUpdateManifestURL`
指定的地址），发现新版本在窗内弹一张卡片，「下载并安装」会下载 zip、校验包内版本号、替换
`/Applications/启动台.app` 并重启自身。设置面板右下角的版本号可以点击手动检查。

清单格式：

```json
{
  "version": "3.1.2",
  "build": 196,
  "url": "https://example.com/启动台-3.1.2.zip",
  "notes": "这一版改了什么"
}
```

## 目录结构

```
Launchpad/
├── Sources/
│   ├── AppMain.swift          # AppDelegate、窗口、全局热键、菜单栏、自测钩子
│   ├── AppModel.swift         # 应用扫描、槽位/文件夹模型、搜索打分、iCloud 布局同步
│   ├── Models.swift           # 基础模型、拼音全拼与首字母
│   ├── LaunchpadView.swift    # 主面板：玻璃、网格、分页、拖拽、设置/更新卡片
│   ├── GridViews.swift        # 图标视图、右键菜单、设置面板
│   ├── FolderPanelView.swift  # 文件夹展开内页
│   ├── PromptBox.swift        # 命名输入框
│   ├── Icons.swift            # 图标栅格化与缓存（浅/深色分桶）
│   ├── UpdateCenter.swift     # 版本比较、清单解析、下载与覆盖安装
│   ├── LiquidGlass.swift      # 液态玻璃参数与玻璃视图封装
│   ├── GlassEdge.swift        # 老系统的描边兜底
│   ├── DragGhostGlass.swift   # 拖拽跟手的玻璃瓦片
│   └── IconLegacyCleanup.swift
├── Resources/                 # Info.plist、浅色/深色图标、Assets.car
├── build.sh
└── 使用说明.md
```

## 说明

- 应用没有做公证（notarization），从网络下载后首次打开需要右键 →「打开」，或
  `xattr -dr com.apple.quarantine`。
- 图标缓存放在 `~/Library/Caches/com.iwinkers.launchpad/icons`，缓存键包含 App 的修改时间，
  应用升级后旧位图会自动失效。
- 按键与状态的自测钩子通过环境变量开关（`LP_TEST_*`、`LP_DUMP_*`），正常使用不受影响。