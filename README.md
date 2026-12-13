# Pet · macOS 桌宠

单击鲸鱼娘，查看 DeepSeek Harness（DSH）各工作区的会话状态；点会话行或提醒气泡，回到对应会话。无需 MCP，也可以独立使用本地提醒。

## 打开桌宠

在 macOS 14 或更新版本上，双击 [Pet.app](<build/Pet.app>)。拖动鲸鱼娘调整位置，点菜单栏的小鲸鱼 → **预览等待提醒**。点「知道了」只关闭气泡，不会批准或执行任何操作。

从源码构建：在项目根目录运行 `make`（需要 Apple Command Line Tools）。内置形象使用透明立绘，支持呼吸和眨眼；开启系统「减少动态效果」后静止显示。不需要网络或 Live2D SDK。

## 在 DSH 中启用会话提醒

保持 DSH 桌面窗口和 Pet 开着。在 DSH 的「插件」中添加本地目录 [DSHPlugin](<DSHPlugin/>)，启用「鲸鱼娘 · 会话提醒」。已装好时无需重复安装。插件直接链接这个目录，安装后不要移动或删除它。

- 单击鲸鱼娘展开或收起会话列表。橙色表示等待审批，黄色表示等待输入，蓝色表示运行中，绿色表示本轮已结束（不代表成功）。有蓝点时旁边是运行数；悬停可看各状态数量。
- 点气泡、**打开会话**或列表中的一行，回到 DSH。点气泡的 **×** 只关闭提醒，不会审批、回答或取消任务。输入和审批以 DSH 正式交互卡片为准，不猜测文字提问。
- 会话开始下一轮或处理完请求时，状态自动更新。后台结束的会话保留到打开为止。列表只显示当前桌面配置中的活动和待查看主会话，不列出子 Agent、归档会话或全部历史。
- 如果显示「尚未连接」，请检查 DSH 桌面窗口和插件是否开启。连接会自动恢复。插件通过本机私有套接字传递会话 ID、标题、工作区短名、状态和去重标记，不传聊天正文。禁用或卸载插件可停止同步，不影响普通气泡。

## 把提醒接入自己的 MCP

保持 Pet 运行。从同一 macOS 用户的进程调用应用内的 [petctl](<build/Pet.app/Contents/MacOS/petctl>)。给不同会话分配不同的 ID；同一任务重复 `show` 会覆盖内容并重新计时。下面三条调用分别表示等待、完成和主动撤回：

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
