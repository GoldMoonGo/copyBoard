# CopyBoard

macOS 剪贴板管理工具，轻量、原生、极简。

## 功能

- **剪贴板监听** — 自动捕获复制的文本和图片
- **空间管理** — 支持多空间分类，长按快捷键在空间间循环切换
- **快捷粘贴** — 双击文本行复制到剪贴板
- **图片预览** — 双击图片行弹出大图预览，ESC 或点击空白关闭
- **截图捕获** — 一键截图保存到剪贴板记录
- **图片 OCR** — 自动识别图片中的文字（Vision 框架）
- **搜索过滤** — 顶部搜索框快速定位
- **置顶** — 重要项目可 pin 到顶部
- **黑名单** — 指定应用不记录剪贴板
- **背景色自定义** — 设置面板可调面板背景色
- **香槟金主题** — 暖白渐层 + 圆角白卡 + 淡金选中态

## 系统要求

- macOS 11.0+
- 需要在 **系统设置 → 隐私与安全性 → 辅助功能** 中授权，以监听全局快捷键

## 快捷键

| 快捷键 | 说明 |
|--------|------|
| `⌥ V` | 打开 / 关闭面板（可自定义） |
| `⌥ ⌘ V` | 截图捕获（可自定义） |
| 长按 `⌥ V` | 在空间间循环切换 |

## 从源码编译

### 前置条件

- macOS 11.0+
- Xcode Command Line Tools（提供 `swiftc` 编译器）

如果还没装 Command Line Tools，在终端运行：

```bash
xcode-select --install
```

### 编译步骤

```bash
# 1. 克隆项目
git clone <repo-url>
cd copyBoard

# 2. 编译 + 打包为 .app
./build.sh
```

搞定。产物在 `build/CopyBoard.app`。

### 运行

```bash
open build/CopyBoard.app
```

首次启动会出现在菜单栏，按 `⌥ V` 弹出面板。

### 手动编译（不用 build.sh）

如果想单步理解编译过程：

```bash
# 编译二进制
swiftc Sources/main.swift \
  -O \
  -framework Cocoa \
  -framework Carbon \
  -framework Vision \
  -o build/CopyBoard

# 打包 .app 目录结构
mkdir -p build/CopyBoard.app/Contents/MacOS
mv build/CopyBoard build/CopyBoard.app/Contents/MacOS/

# Info.plist 已在 build/ 目录下，无需额外操作
```

### 开机自启（可选）

在 **系统设置 → 通用 → 登录项** 中添加 `CopyBoard.app` 即可。

## 文件结构

```
Sources/main.swift   — 全部源码（单文件）
build.sh             — 编译打包脚本
```

## 使用方式

1. 运行 `CopyBoard.app`
2. 按 `⌥ V` 弹出面板
3. 复制内容自动出现在列表中
4. 双击文本复制到剪贴板，双击图片预览
5. 点击「设置」按钮自定义快捷键、黑名单、背景色等

## 技术栈

- Swift 5
- Cocoa（NSPopover + NSTableView + NSVisualEffectView）
- Carbon（快捷键注册）
- Vision（图片 OCR）

## 配置存储

配置和剪贴板历史保存在 `~/Library/Application Support/CopyBoard/`：

- `settings.json` — 快捷键、黑名单、空间、背景色设置
- `clips.json` — 剪贴板历史记录
- `images/` — 图片缓存目录
