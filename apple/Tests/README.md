# macOS 对话界面回归检查

在仓库根目录用 Xcode 的命令行工具执行。WKWebView 用例需要可运行 WebKit 的 macOS 环境。
Chromium 用例需要本机 Chrome，可用 `CHROME_PATH` 指定浏览器。

```sh
RELATIVITY_WEBKIT_TEST=1 swift test --package-path apple/RelativityCore
scratch=$(mktemp -d)
npm install --prefix "$scratch" --ignore-scripts playwright-core@1.56.1
NODE_PATH="$scratch/node_modules" node --test apple/Tests/transcript.test.cjs
```

在 Xcode 中选择 Mac 的 Debug 配置，在 Scheme 的 Run → Arguments 中添加
`-relativity-preview`，运行后应直接打开「VM fault review」。预览使用两台模拟主机
和 200 个会话，启动时不连接实际主机，忽略外部配对链接。验收完毕后取消该参数。
也可在 RelativityApp.swift 中查看 Light、Dark 和 Approval 三个 SwiftUI 预览。

在已登录并解锁的 macOS 桌面核对以下交互。

- 用 `-relativity-preview` 分别冷启动三次。看到对话后不要点击窗口、输入框或菜单，直接按下该次的第一个快捷键。
  ⌘D 应展开检查器，⌘K 应打开快速切换器，⌘N 应打开新聊天面板。每次只应触发一个动作。
- 在对话正文中选择文字，再按 ⌘D 展开和收起检查器。检查选区仍在，输入框没有抢走焦点。
- 在窄窗口恢复启动后检查 ⌘D。允许窗口随检查器变宽，按实际出现的面板判断。普通聊天中按 ⌘D 不应出现检查器。
- 侧栏分别悬停工作区和自动发现的项目，选用接近换行宽度的长名称。检查移入、移出时标题宽度和行高不变，隐藏按钮不可点击。
- 用蓝、紫两台测试主机，各准备 Codex、Agy 和 Claude Code 会话。给两个不同来源的会话同样的标题 `drm(4)`。
  检查 Codex 原版云形标志、山峰、放射图标分别对应三种工具，同一主机的会话与项目文件夹同色。悬停会话可见完整标题、工具和主机。
- 依次在 Pinned、Recent、展开的 Projects、Chats 中选中会话。检查图标和颜色保持一致，右侧仍能显示运行和审批状态。
  在深浅外观以及 220 点宽、135% 缩放下，检查同级图标中心和标题起点对齐，长标题单行右端省略。
- 检查亮暗模式下的工具栏、侧栏选中态、输入框玻璃材质和降低透明度设置。
- 首屏检查器应收起，工具栏不应出现刷新 Diff 的按钮。按 ⌘D 展开后应出现刷新按钮，使用“New Window”新建窗口，确认新窗口的检查器仍收起。再用 ⌘D 展开和关闭。
- 按 ⌘N 应出现“New Global Chat”面板，工作区窗口数量不变。取消后按 ⌘K，检查快速切换器和 Esc 关闭操作。
- 同时打开两个工作区，在前台窗口依次使用 ⌘D、⌘K、⌘N，另一个窗口的检查器和面板都应保持原状。切回第一个窗口再按 ⌘K，只有它应弹出快速切换器。
- 分别在 1440 × 900 和 910 × 710 的窗口下检查字体缩放、侧栏和正文宽度。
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

### 离线数学公式

两种 Markdown 页面共用 math.js。首次遇到闭合公式时才加载 MathJax 4.1.3 和
New Computer Modern 的 SVG 字形。仅打包 base、ams、boldsymbol 和 physics，
不启用动态扩展、HTML 或网络加载。无法排版时保留 TeX 原文。

在仓库根目录执行以下命令可以重建本地资源。入口文件与 node_modules 必须在同一目录，
便于 esbuild 收集可选字形。

~~~sh
scratch=$(mktemp -d)
resources="$PWD/apple/RelativityCore/Sources/RelativityCore/Transcript"
cp apple/Tools/mathjax.mjs "$scratch/"
(
    set -e
    cd "$scratch"
    npm install --prefix . --ignore-scripts @mathjax/src@4.1.3 @mathjax/mathjax-newcm-font@4.1.3 esbuild@0.25.12
    node_modules/.bin/esbuild mathjax.mjs --bundle --minify --target=safari17 \
        --global-name=RelativityMath --outfile="$resources/mathjax.min.js"
    cp node_modules/@mathjax/src/LICENSE "$resources/mathjax.LICENSE"
)
~~~

## iPhone 和 iPad 对话回归检查

在 Debug 模拟器中给 Relativity 添加启动参数 `-relativity-preview`，直接进入隔离的
VM fault review 会话。预览使用内存中的主机和会话数据，不连接实际主机。
关闭启动参数后再测试真实配对和收发消息。

- 分别用仅模型、仅推理强度和同时包含两项的会话检查选择面板。取消不应发送请求，应用时仅提交变化项，切换模型后按服务端返回的有效档位校验。
- 打开大缓存会话后立即切换会话，检查不会串入上一会话。键盘展开、收起时检查草稿和阅读位置，键盘显示时点击模型按钮的两端。
- 两端切换浅色、深色和动态字体。检查中文、代码高亮、横向滚动、表格及复制操作。
- 无配对信息时可直接添加主机。iPhone 从会话左缘返回统一列表，检查列表位置、分组展开状态和草稿。
- 长按置顶或侧滑取消置顶。检查 Pinned、Recent、Projects、Chats 的同一会话只高亮一行。搜索主机名并清空，切换底部主机筛选后检查新聊天默认主机。
- 从 Needs approval 进入对应会话，确认审批卡片只在该会话中出现。点标题查看来源，验证不同主机的颜色和不同 Harness 的图标。
- iPhone 和窄窗口的 Changes 用底部面板，宽屏 iPad 用右侧检查器。检查文件折叠、复制路径、横向滚动，以及纯聊天隐藏 Changes。
- iPad 在侧栏选择会话。用 ⌘K 切换，⌘D 展开和收起 Diff，⌘N 新建聊天。
  输入文字、添加附件，切到另一会话再返回，调整分屏宽度，检查草稿仍在对应会话。
- 在浅色和深色下检查发送键。空白草稿或主机离线时为灰色且不可点，在线输入文字或仅添加附件后显示黄底黑色上箭头。
- 生成中保留红色停止键。输入追加消息后应在旁边显示黄底黑色右转箭头，点按 Steer 后追加到当前轮次，清空草稿时只留下停止键。
- 用 ⌘Return 发送，预览发送失败时应恢复内容。在测试主机用 ⌘. 停止生成。
- 连接测试主机验证配对、模型切换、问题回答、跨设备审批、文件查看和断线后重连。
