# 10. 终端界面 ap-tui

`ap-tui` 是 ap 的终端前端。它不实现 agent，只负责启动 `ap` 子进程、读取事件、渲染到终端。每轮对话都会新建一个 `ap` 子进程。

## 启动

```sh
# 新会话
./build/ap-tui

# 恢复当前项目最近的根会话
./build/ap-tui -c

# 恢复指定会话
./build/ap-tui -s ses_20261022_120000_abcdef123456
```

常用参数：

| 参数 | 作用 |
| --- | --- |
| `-c`, `--continue` | 恢复当前项目最近的根会话 |
| `-s`, `--session <id>` | 恢复指定会话，启动前校验文件存在 |
| `--agent-bin <path>` | 指定 `ap` 可执行文件 |
| `--config-dir <dir>` | 传给 `ap` 的配置目录 |
| `--model <id>` | 传给 `ap --model` |
| `--agent <name>` | 传给 `ap --agent` |
| `--max-steps <n>` | 传给 `ap --max-steps` |
| `--max-tokens <n>` | 传给 `ap --max-tokens` |
| `--verbose` | 实时显示 `ap` 的 stderr |
| `--no-color` | 关闭 ANSI 颜色 |

工作目录固定为启动时定位到的项目根目录。`ap-tui` 没有 `--cwd`。

启动横幅里有一段 `[Skills]`，列出当前项目能发现的技能名称（扫描 `~/.agents/skills` 与 `<项目根>/.agents/skills`，同名项目级覆盖全局级）。没有技能时显示 `[Skills]` 和 `(none)`。技能只在启动时扫描一次，之后新增或修改不会出现在补全里；新会话由 `ap` 自己重新扫描。

## 界面怎么读

- `›`：用户消息和输入框。
- `●`：assistant 文本。
- `◆`：工具调用，后面是工具名和参数。
- `✓`、`✗`：工具结果状态，带耗时和退出码，失败时再附错误信息。
- `turn 3.4s`：本轮执行时间，从启动 `ap` 子进程算到它退出。首轮并入新 session 提示，显示为 `using session: <id> (3.4s)`。按长度显示为毫秒、秒、分或小时。
- `turn 1.7s · cancelled`：这一轮被 Ctrl+C 取消。取消不再单独打取消事件、`turn ended`、子进程退出码和 `ap` 的 stderr 预览，收尾只留这一行。
- `turn ended: <reason>`：本轮不是正常结束（例如 `max_steps`）。取消走 `· cancelled`，不在此列。
- `cancelled [scope]`：`-c` 或 `-s` 重放历史时的取消标记。重放没有结束行，需要单独留痕。

一次工具调用占两行：第一行是工具名和参数，第二行缩进两格显示状态。

```text
◆ bash (command=npm test)
  ✓ 4210ms exit 0
```

工具输出不在终端渲染，只保留命令行、耗时和结果状态。完整结果在 transcript 里，需要时用 [浏览器界面](11-web.md) 查看。

## Markdown 渲染

`ap-tui` 使用独立的 `ap-markdown` 包渲染 Markdown：基于 Odin `vendor:commonmark` 解析 CommonMark，自行把 AST 排版成终端文本，不需要安装外部程序。想单独查看渲染效果，可运行 `./build/ap-markdown <file.md>`，或从 stdin 读取；支持 `-w/--width` 指定折行宽度、`--color`/`--no-color` 控制颜色。

默认情况下，assistant 文本按模型返回的原始文本显示。想让 Markdown 渲染后再显示，在 `$AP_CONFIG/settings.json` 里开启：

```json
{
  "tui": {
    "enable_markdown": true
  }
}
```

`tui` 段只由 `ap-tui` 读取，`ap` 和 `magi` 会忽略它。旧配置 `tui.enable_glow` 仍作为别名生效；两者同时出现时以 `enable_markdown` 为准。

开启后的行为：

- assistant 文本等到消息完整结束后再渲染，因此不再逐 token 流式出现。工具调用和工具状态仍然实时显示。
- 支持标题、段落、强调、行内代码、围栏代码块、列表、引用、分隔线、GFM 表格、链接和图片占位；表格按列宽折行并对齐（`| :---: |` 等对齐语法生效），列宽按终端宽度分配；链接在支持 OSC 8 的终端里可点击，危险协议（`javascript:`、`data:`）不生成链接；原始 HTML 按纯文本显示。
- 终端可查询宽度时，正文按终端宽度减 2 折行并保留列表缩进；历史重放不折行。
- `--no-color` 或 `NO_COLOR` 生效时输出无色样式。

工具输出仍然不在终端渲染，见上一节。

## 输入框按键

| 按键 | 行为 |
| --- | --- |
| Enter | 提交。缓冲区只有空白时不提交 |
| Ctrl+Enter、Shift+Enter、Alt+Enter | 插入换行。Ctrl/Shift+Enter 需要 Kitty keyboard protocol；Alt+Enter 在把 Alt 编码为 ESC 前缀的终端上可用 |
| ←、→ | 按字符移动 |
| Ctrl+←、Ctrl+→、Alt+←、Alt+→ | 按词移动 |
| ↑、↓ | 按可视行移动；在首/末行继续按浏览 history |
| Ctrl+P、Ctrl+N、PageUp、PageDown | history 上一条/下一条 |
| Home、End、Ctrl+A、Ctrl+E | 到当前逻辑行首或行尾 |
| Ctrl+Home、Ctrl+End | 到整个输入内容开头或结尾 |
| Backspace、Delete、Ctrl+H | 删除前一个或后一个字符 |
| Ctrl+K | 删到行尾 |
| Ctrl+U | 删到行首 |
| Ctrl+W | 删除前一个词 |
| Tab、Shift+Tab | 补全斜杠命令；菜单打开时切换候选 |
| Ctrl+L | 按当前窗口尺寸重绘输入框 |
| Ctrl+C | 缓冲区非空时清空；为空时退出 |
| Ctrl+D | 缓冲区非空时删除光标下的字符；为空时退出 |
| Esc | 清空缓冲区 |

输入 `/` 后按 Tab 会列出可用命令和当前发现的技能（形如 `/skill:<name>`）。输入 `/skill:` 后按 Tab 会列出全部技能。补全按模糊搜索匹配：去掉开头的 `/` 后按字符子序列匹配内置命令和技能名，不区分大小写，连续命中和词首命中排在前面；单独的 `/` 列出全部候选。带空格参数后不再补全。多候选时先插入公共前缀并显示菜单；继续按 Tab、Shift+Tab 或 ↑/↓ 切换候选，Enter 提交当前内容，Esc 只关闭菜单。输入其他字符会关闭菜单并继续编辑。

终端支持 Kitty keyboard protocol 时，Ctrl+Enter 和 Shift+Enter 可以插入换行；不支持时可用 Alt+Enter（终端把 Alt 编码为 ESC 前缀时）。

数字小键盘可以直接输入数字和运算符，小键盘 Enter 同样提交。NumLock 关闭时，小键盘的方向键、Home、End、Delete 与主键盘上的对应键一致。

粘贴内容会插入输入框；CRLF 和孤立 CR 归一成换行，C0 控制字符（换行和制表符除外）会被丢弃。超过 8 MiB 的粘贴只保留前 8 MiB，当前界面不额外提示。

## 交互命令

| 命令 | 行为 |
| --- | --- |
| `/new` | 丢弃当前 session id，下一条提示词新建会话 |
| `/session` | 显示当前 session id |
| `/copy` | 把最后一条 assistant 消息复制到系统剪贴板 |
| `/skill:<name> [参数]` | 展开成读取该技能 `SKILL.md` 的提示词再交给 `ap` |
| `/help` | 显示命令列表 |
| `/quit`、`/exit`、`/q` | 退出 |

`/copy` 复制的是模型返回的原始 Markdown，不是开启 Markdown 渲染后的结果。它通过 OSC 52 序列把文本交给终端，由终端写入剪贴板，因此终端和终端复用器需要支持 OSC 52（例如 Windows Terminal、Ghostty、iTerm2；tmux 需要 `set-clipboard on`）。stdout 不是终端时 `/copy` 只提示无法复制。复制成功与否由终端决定，`ap-tui` 只负责发出序列。每个进程内的复制目标都是最近一条有正文的 assistant 消息，即使随后切换到了新会话。

`/skill:<name> [参数]` 在命令分发前处理：

- 名字不区分大小写，匹配成功时展开为 `Use the <name> skill: read <location> first and follow it.`，有参数时再空一行附上参数，然后作为本轮提示词发给 `ap`。
- `disable-model-invocation: true` 的技能仍然可以手动调用。
- 缺少名字提示 `missing skill name`；名字不认识提示 `unknown skill: <name>`，并列出当前可用技能或 `(none)`。这两种情况都不启动 `ap`。
- 不匹配任何技能的 `/skill:` 前缀不会当作普通提示词发送。

其他未知命令的判定规则：

- 形如 `/word`（不含空格和第二个 `/`）的输入按命令处理。名字不认识时只提示 `unknown command: /qw` 并附一行命令清单（含 `/skill:<name>`），不会发给模型。
- 其他输入照旧：绝对路径（含第二个 `/`）和带空格的句子仍然是提示词。

因此发绝对路径没问题，但 `/tmp` 这类单段路径会被当成未知命令。

`ap-tui` 没有 `/resume` 列表、`/fork` 和删除会话的入口。

## 历史重放

用 `-c` 或 `-s` 启动时，`ap-tui` 会在进入输入循环前重放 transcript：

- 用户消息加 `›` 前缀。
- assistant 文本和工具调用行（含状态）按原顺序显示。
- 流式增量不重放，因为最终文本已经在持久事件里。
- 大字段从 `blobs/` 读取。blob 缺失时退化为预览并标记。

重放只读文件，不调用模型，不执行工具，也不写 transcript。

## 已知限制

- 运行中的 turn 不读 stdin。这期间按的键会留在终端缓冲里，turn 结束后可能变成下一条提示词。
- 运行中按 Ctrl+C 取消正在跑的这一轮并回到输入框，1 秒内再按一次直接退出 `ap-tui`。
- 不显示 reasoning，也没有 token 或 usage 状态行。
- 不显示工具输出，需要看结果时去 web 界面或 transcript。
- 开启 `tui.enable_markdown` 后，assistant 文本在消息结束后才出现，不再实时流式输出。
- `/copy` 不检查终端是否真的写入了剪贴板；部分终端对 OSC 52 有长度上限，超长消息可能被静默丢弃。
- 输入框没有持久化 history、选中、撤销和鼠标支持。补全只覆盖斜杠命令；history 只在当前进程内保留。
- 终端缩放可能导致编辑块错位。下一次按键重绘时会按新尺寸重新布局。

## 什么时候用它

需要连续追问、想保留滚动历史、又不想开浏览器时，用 `ap-tui`。需要脚本、批处理或精确的 JSON 输出时，用一次性命令行。需要多标签页、多工作空间时，用 [浏览器界面](11-web.md)。
