<p align="center">
  <img src="artifacts/pane-icon.png" alt="Pane" width="120">
</p>

<h1 align="center">Pane</h1>

<p align="center">
  一键呼出的 macOS 浮动 Markdown 笔记，不会把你从当前应用切走。<br>
  原生 Swift 编写，笔记就是普通 <code>.md</code> 文件。无 Electron，无 AI，无需账号。<br>
  用起来像 Raycast Notes，但不需要 Raycast。
</p>

<p align="center">
  <a href="README.md">English</a> · 简体中文
</p>

<p align="center">
  <a href="LICENSE"><img src="https://img.shields.io/github/license/ColeMei/pane?style=flat-square" alt="License"></a>
  <img src="https://img.shields.io/badge/built_with-Swift-orange?logo=swift&style=flat-square" alt="Built with Swift">
  <img src="https://img.shields.io/badge/platform-macOS_14+-lightgrey?style=flat-square" alt="Platform: macOS 14+">
  <a href="https://github.com/ColeMei/pane/releases"><img src="https://img.shields.io/github/v/release/ColeMei/pane?style=flat-square" alt="Latest release"></a>
</p>

<p align="center">
  <img src="artifacts/pane-hero.png" alt="Pane 浮在代码编辑器上方" width="760">
</p>

按 <kbd>⌃⌥Space</kbd>，笔记就浮到当前窗口上，写完再按一下就收起，接着干手里的活。当前应用始终保持激活，收起后光标自动回到原处。Markdown 实时渲染，<kbd>⌘P</kbd> 秒切笔记，每一篇都是你文件夹里的普通 `.md` 文件。

<p align="center">
  <a href="https://github.com/ColeMei/pane/releases/latest"><b>下载 macOS 版</b></a>
  · <a href="#安装">Homebrew 安装</a>
  · <a href="#常用快捷键">常用快捷键</a>
</p>

## 能做什么

<p align="center">
  <img src="artifacts/pane-switcher.png" alt="笔记切换器" width="46%">
  <img src="artifacts/pane-actions.png" alt="操作面板" width="46%">
</p>

- **随叫随到，不打断心流。** 全局快捷键在任意应用（含全屏应用与多桌面）上方呼出，打开就是上次写的那篇，光标停在离开时的位置；收起后焦点无缝还给原应用。
- **为写作手感打磨的实时预览。** 标题、列表、引用、代码块不露原始符号；粗体、链接、`->` 箭头等行内样式仅在光标触碰时显示源码。选中文字粘贴链接自动转为 Markdown 链接，支持 <kbd>⇧⌥⌘V</kbd> 纯文本粘贴，原生适配中文词数统计与搜索。
- **一个面板完成全部操作。** <kbd>⌘P</kbd> 按最近使用分组，支持标题模糊匹配和全文搜索，搜不到直接回车新建。<kbd>⌘K</kbd> 一键打开查找替换、导出 HTML、在访达中显示、重命名、录屏隐藏和最近删除。
- **贴合你的桌面习惯。** 支持深色模式、半透明材质、自定义 CSS 主题、菜单栏常驻与开机自启；可选开启窗口高度随内容自动伸缩（<kbd>⇧⌘/</kbd>）。
- **外部编辑与删除都有兜底。** 用 Obsidian、VS Code 等其他工具改了文件会自动重载；遇到同步冲突会另存冲突副本，绝不悄悄覆盖。删除的笔记在「最近删除」里保留 7 / 30 / 90 天，放在笔记文件夹之外避免同步回去。

## 安装

```bash
brew install --cask ColeMei/pane/pane
```

或者到 [Releases](https://github.com/ColeMei/pane/releases/latest) 下载 `.dmg`，把 `Pane.app` 拖进 `Applications`。

> [!IMPORTANT]
> **首次打开提示：** Pane 暂未购买 Apple 开发者签名，首次安装打开时 macOS 可能提示「已损坏」。执行一次以下命令清除隔离标记即可：
>
> ```bash
> xattr -dr com.apple.quarantine /Applications/Pane.app
> ```

之后有新版本时，在菜单栏或 **Settings → About** 中点「Update to …」即可直接原地更新。

## 和 Raycast Notes 比

快捷键与操作习惯尽量和 Raycast Notes 保持一致，迁移过来基本不用重新适应，同时是完全独立的原生应用。

|            | Raycast Notes        | Pane                                                |
| ---------- | -------------------- | --------------------------------------------------- |
| **存在哪** | Raycast 内部存储     | 你自己的文件夹，普通 `.md` 文件                     |
| **同步**   | Pro 订阅才有云同步   | 用 iCloud 云盘、Syncthing 或 git 同步文件夹         |
| **价格**   | 免费版 + Pro 订阅    | 免费，MIT 开源，无需账号                            |
| **形态**   | Raycast 内置功能     | 独立原生 Swift + AppKit 应用，无 Electron，无 AI    |
| **权限**   | 依赖 Raycast 权限    | 零系统隐私权限（全局快捷键无需辅助功能权限）        |

**明确的边界：** Pane 没有云服务，没有 iPhone / iPad 版，也不支持在笔记里插入图片。多台 Mac 之间只同步笔记文件，本地偏好设置与窗口位置各自独立。

*与 Raycast Technologies 无关联。*

## 常用快捷键

| 操作 | 快捷键 |
| --- | --- |
| 呼出 / 收起面板 | <kbd>⌃⌥Space</kbd> |
| 切换与搜索笔记 | <kbd>⌘P</kbd> |
| 操作面板 | <kbd>⌘K</kbd> |
| 新建笔记 | <kbd>⌘N</kbd> |
| 查找 / 查找并替换 | <kbd>⌘F</kbd> / <kbd>⌥⌘F</kbd> |
| 显示 / 隐藏格式栏 | <kbd>⌥⌘,</kbd> |
| 导出为 HTML | <kbd>⇧⌘E</kbd> |
| 粘贴为纯文本 | <kbd>⇧⌥⌘V</kbd> |
| 打开设置 | <kbd>⌘,</kbd> |

面板与导航快捷键可在 **Settings → Shortcuts** 中自定义，也可在 `settings.json` 中覆盖更多快捷键。

## 笔记存在哪

笔记就是一个文件夹里的普通 Markdown 文件（默认 `~/Documents/Pane`）。第一行即标题，不加 frontmatter，也没有数据库，任何编辑器都能直接打开修改。

光标位置、置顶状态和窗口位置存在 `~/Library/Application Support/Pane/`，与笔记目录分离，不会参与同步。

<details>
<summary>文件命名与多机同步说明</summary>

新建笔记在当前打开期间，文件名会跟随第一行标题自动更新（例如 `2026-08-11-1453-first-few-words.md`）；离开这篇笔记后自动停止改名、时间戳保持不变，减少同步工具产生冲突。随时可通过 <kbd>⌘K</kbd> 里的 **Rename File…** 手动重命名。

多台 Mac 同步：在 **Settings → Storage** 中选择 **iCloud Drive**（推荐），或把笔记目录指向 Syncthing、git 管理的文件夹。Pane 只负责读写本地文件，同步交给同步工具本身。

</details>

## 设置和主题

<p align="center">
  <img src="artifacts/pane-settings.png" alt="设置窗口" width="46%">
  <img src="artifacts/pane-dark.png" alt="深色模式" width="46%">
</p>

按 <kbd>⌘,</kbd> 打开设置。所有配置都存在纯 JSON 文件 `settings.json` 里，手动编辑或通过 dotfiles 同步后会立刻热加载生效。

**主题就是一个 CSS 文件**，放进 `~/Library/Application Support/Pane/Themes` 就能在 Appearance 中选用：

```css
:root {
  --font-ui: "LXGW WenKai", serif;      /* 正文字体 */
  --font-mono: "JetBrains Mono", monospace;
  --text-size: 16px;
  --accent: #4a7fb5;                   /* 链接、光标等强调色 */
}
```

## 隐私

Pane **不申请任何系统隐私权限**（全局快捷键不需要辅助功能权限），没有统计埋点，没有账号，没有服务器，也没有加入 AI 功能的打算。唯一的联网行为是向 GitHub 检查是否有新版本（在 **Settings → About** 手动点击，以及每天首次呼出时最多一次，可在 **Settings → General** 关闭），不发送任何个人或设备信息。只有当你主动点击「Update to …」时才会下载更新，且只接受带有项目更新签名的版本。

## 从源码构建

不需要 Xcode，安装 Command Line Tools 即可编译：

```bash
Scripts/test-all.sh
Scripts/build-app.sh --debug
```

更多架构说明与设计边界见 [CONTRIBUTING.md](CONTRIBUTING.md)。

## 许可证

MIT

## 致谢

感谢 [linux.do](https://linux.do) 社区。
