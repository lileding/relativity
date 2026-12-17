# macOS 对话界面回归检查

在仓库根目录用 Xcode 的命令行工具执行。WKWebView 用例需要可运行 WebKit 的 macOS 环境。
Chromium 用例需要本机 Chrome，可用 `CHROME_PATH` 指定浏览器。

```sh
RELATIVITY_WEBKIT_TEST=1 swift test --package-path apple/RelativityCore
scratch=$(mktemp -d)
npm install --prefix "$scratch" --ignore-scripts playwright-core@1.56.1
NODE_PATH="$scratch/node_modules" node --test apple/Tests/transcript.test.cjs
```

在 Xcode 中打开 RelativityApp.swift 的 Light、Dark 和 Approval 预览。前两项使用
1440 × 900 的工作区、两台模拟主机和 200 个会话，不连接真实守护进程。
在已登录的 macOS 桌面核对以下交互。

- 检查亮暗模式下的工具栏、侧栏选中态、输入框玻璃材质和降低透明度设置。
- 检查默认收起的检查器、⌘D、⌘K、⌘N、字体缩放和窄窗口布局。
- 在输入框用中文输入法回车确认候选，Shift+回车换行，粘贴截图并拖入文件。
  预览中的主机没有实际连接，发送失败应恢复文字和附件。
- 在测试主机核对目录浏览、添加、调整主目录、保存后重开，以及审批、问答、查看文件和 diff。

## 离线资源

SwiftPM 直接复制 Transcript 目录，构建和运行应用均不需要 Node。更新资源时，
从 markdown-it 14.1.1 的 dist 复制 markdown-it.min.js。highlight.js 11.11.1 的
精简包可在临时目录中用 esbuild 0.25.12 重建。同步两个依赖的 LICENSE。

```sh
npm install --ignore-scripts markdown-it@14.1.1 highlight.js@11.11.1 esbuild@0.25.12
{
    echo 'const hljs = require("highlight.js/lib/core")'
    for lang in c cpp diff rust swift bash python javascript json makefile go; do
        echo "hljs.registerLanguage('$lang', require('highlight.js/lib/languages/$lang'))"
    done
    echo 'window.hljs = hljs'
} | node_modules/.bin/esbuild --bundle --minify --outfile=highlight.min.js
```
