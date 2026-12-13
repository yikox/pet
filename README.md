# Pet · macOS 桌宠

鲸鱼娘把 Antigravity、Codex 和 DeepSeek Harness（DSH）的本机会话放在同一张列表里。单击鲸鱼娘展开，点会话行或气泡回到对应客户端。三种来源可单独启用，也可以只用本地提醒。

## 打开桌宠

在 macOS 14 或更新版本上，将解压后的文件夹放在固定位置，双击 Pet.app。从源码构建时，在项目根目录运行 `make`（需要 Apple Command Line Tools），再打开 `build/Pet.app`。内置形象不需要网络或 Live2D SDK，支持呼吸和眨眼，开启系统「减少动态效果」后静止显示。

拖动鲸鱼娘调整位置。点菜单栏的小鲸鱼 → **消息框大小**，可选「紧凑」（默认）、「适中」或「原始」。提醒气泡和会话列表会立即调整，重启后保留选择。要改变鲸鱼娘本身的大小，请用 **桌宠缩放**。

点小鲸鱼 → **预览等待提醒** 可试用气泡。橙色表示等待审批，黄色表示等待输入，蓝点旁是运行数，绿色表示本轮已结束（不代表成功）。悬停可看各状态数量。「×」或「知道了」只关闭提醒，不能回答、审批或取消任务。

## 在 Antigravity 桌面版启用会话提醒

1. 用 Antigravity App 2.38.0 或更新版本打开一个本地项目。点菜单栏的小鲸鱼 → **Antigravity 会话提醒…** → **安装**。如果提示移除，说明已经安装，点「取消」。
2. 在 Antigravity 的 **Customizations → Installed** 中确认「鲸鱼娘 · 会话提醒」已启用。如果没有显示，等当前任务结束，再退出并重新打开 Antigravity。
3. 新开一轮对话，试发「请用 `ask_question` 让我在红色和蓝色间二选一，等我选择后再回复」。调用该工具时应看到黄色提醒；点 **打开应用** 回到 Antigravity，选完后等待本轮结束。点击只唤起桌面版，不定位到指定会话。多个会话用工作区和 ID 末 8 位区分。

[官方 Hooks](https://antigravity.google/docs/hooks/) 在调用模型时报告运行状态，明确提问时提示等待输入。普通文字问题和权限审批没有对应的提醒。仍有后台任务时不提示结束；取消、报错或达到限制时清除活动状态。只接收本地桌面版主会话，不补读历史，不转发或保存提示词、工具内容和回复。

移动或删除 Pet 前，点同一菜单 → **移除**。Pet 只管理自己在 `~/.gemini/config/plugins/whale-pet/` 安装的[独立插件](https://antigravity.google/docs/plugins/)，不覆盖同名目录、全局 Hooks 或其他插件。手动改过的插件需自行核对。

## 在 Codex 桌面版启用会话提醒

1. 先在这台 Mac 上配置好 Codex。点菜单栏的小鲸鱼 → **Codex 会话提醒…** → **安装**。如本机已安装，菜单会询问是否移除，此时点「取消」即可。
2. 在 Codex 桌面版打开 **设置 → Hooks**，或点输入框旁的 **Review hooks**。核对来源为用户配置、命令指向当前 Pet 内的 `petctl` 且参数为 `codex-hook`，只信任这 7 项。未看到时，先退出并重新打开 Codex。
3. 在 Codex 的本地模式发起新一轮任务。点鲸鱼娘查看 `Codex · 工作区`，点会话行或气泡，通过[桌面深链](https://learn.chatgpt.com/docs/app/commands#deep-links)打开该会话。多个会话用 ID 末 8 位区分，不用聊天正文当标题。

运行状态从模型请求开始。收到权限请求或 `request_user_input` 工具事件时，分别提示审批或输入；下一次模型请求会恢复运行状态，收到 `Stop` 则提示结束。自动审核也可能短暂触发审批提示。普通文字提问、未提供事件的交互和云端编排不在覆盖范围内。以 Codex 界面为准。

Pet 只接收会话和轮次标识、工作区短名、状态及可识别的本地进程号。桥接程序只解析必要字段，不记录或转发提示词、回复、命令参数或聊天记录。桌宠重启后从下一个事件继续，不补发历史；结束项点开后移除，其他过期状态也会自动清理。

共用同一份本地 [Hooks 配置](https://learn.chatgpt.com/docs/hooks) 的 VS Code 插件也可能发送提醒，点击仍转到桌面版，不定位编辑器标签。卸载或移动 Pet 前，点同一菜单 → **移除**。Pet 仅管理自己创建的 `~/.codex/hooks.json`（若 Pet 启动时设置了绝对路径 `CODEX_HOME` 则使用该目录）；不会覆盖已有文件、删除手动改过的配置或替你确认信任。

## 在 DSH 中启用会话提醒

保持 DSH 桌面窗口和 Pet 开着。在 DSH 的「插件」中添加本地目录 [DSHPlugin](<DSHPlugin/>)，启用「鲸鱼娘 · 会话提醒」。已装好时无需重复安装。插件直接链接这个目录，安装后不要移动或删除它。

- 点 DSH 会话行或提醒气泡，回到对应会话。输入和审批以 DSH 正式交互卡片为准，不猜测文字提问。
- 后台结束的 DSH 会话保留到打开为止。只同步当前桌面配置中的活动和待查看主会话，不列出子 Agent、归档会话或全部历史。
- 悬停看到「DSH 未连接」时，请检查 DSH 桌面窗口和插件是否开启。连接会自动恢复。插件通过本机私有套接字传递会话 ID、标题、工作区短名、状态和去重标记，不传聊天正文。禁用插件不影响 Codex 或普通气泡。

## 把提醒接入自己的 MCP

保持 Pet 运行。从同一 macOS 用户的进程调用应用内的 `petctl`。给不同会话分配不同的 ID；同一任务重复 `show` 会覆盖内容并重新计时。下面三条调用分别表示等待、完成和主动撤回：

```sh
PETCTL="$PWD/build/Pet.app/Contents/MacOS/petctl"
ID=pet:review-42
"$PETCTL" show "$ID" --kind waiting --source 'DeepSeek Harness · pet' --text '方案已就绪，等你确认。'
"$PETCTL" show "$ID" --kind done --source 'DeepSeek Harness · pet' --text '测试通过。'
"$PETCTL" dismiss "$ID"
```

在 DSH 会话中发送自定义提醒时，可将示例中的 ID 行替换为 `ID="dsh:${DSH_SESSION_ID:?}"`。这些普通文本提醒与插件的自动提醒彼此独立，不能触发会话跳转。

- `waiting`、`error` 优先且常驻；`info`（默认）与 `done` 分别累计显示 5 秒、10 秒。排队和隐藏时暂停计时。退出应用会清空消息。
- `--text` 是纯文本，限 16 KiB。ID 和可选的 `--source` 各限 256 个 UTF-8 字节。接入程序时用进程参数数组传值，不要把消息拼成 shell 命令。
- 退出码 `0` 表示应用已接收操作，不表示用户已读；`1` 表示连接失败或超时；`2` 表示输入错误。撤回不存在的 ID 也成功。

## 使用自己的 Live2D 模型

自行确认许可并解压 [Cubism SDK for Web 5-r.5](https://www.live2d.com/en/sdk/download/web/)，另需可执行的 `esbuild`。在项目根目录运行 `make CUBISM_SDK="/SDK 解压目录的绝对路径"`；若打包器不在 PATH 中，追加 `ESBUILD="/打包器的绝对路径"`。构建使用本地文件，不会下载 SDK。

退出内置形象版，打开 `build/Live2D/Pet.app`，点菜单栏的小鲸鱼 → **选择 Live2D 模型…**，选取有使用权的 `.model3.json`。模型、PNG 贴图和待机动作须保留在同一模型目录内。应用记住文件位置，不复制模型。两个版本共用同一个本机消息入口，不要同时运行。

## 立绘与图标

鲸鱼娘素材作者：[YunYueSama](https://github.com/YunYueSama/codex-deepseek-pet)。Pet 将原画去底、对齐眼部并裁切制作了应用图标。菜单栏的小鲸鱼参照围裙图案重新绘制。应用内附[完整许可及原稿出处](<Artwork/WhaleGirl-LICENSE.txt>)。这是非官方同人形象。
