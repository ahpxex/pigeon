# Agent evals

评测走**真实链路**：用例直接 POST 到 app 内 AgentServer 的 `/ask`（token 通过驱动的
`/agent/info` 获取），agent loop、工具执行、确认协议、Markdown→ANSI 渲染、鉴权、
对话记忆全部按生产路径跑。

Harness 是 `evals/` 下的独立 SwiftPM 包（`pigeon-eval`），与 app 的 xcodeproj 无关；
mock LLM 在 runner 进程内起（NWListener SSE），没有子进程。⚠️ 入口用
`scripts/eval`（固定 `/usr/bin/swift` = Xcode toolchain）——PATH 里 swiftly 的
自装 toolchain 和系统 SDK 不兼容。

## 两个套件

| 套件 | 用途 | LLM |
|------|------|-----|
| `cases/regression.json` | 确定性回归：渲染、工具循环、确认协议、记忆、拒绝逻辑 | 进程内 mock（脚本化 turns） |
| `cases/live.json` | 质量评测:典型微任务的行为断言 + 延迟 | 真实 Provider（须已在设置里配好 key） |

| `cases/titles-live.json` | AI 标题门控：真实 Jev 在标注 prompt 上的 keep/change 判断，打印概率供校准阈值 | 真实 TypeSafe（须已在设置 Decision Model 配好 key） |

`regression.json` 里还有两类标题用例（mock，无网络）：`judge`+`systemone` 走 driver
`/titles/judge` 验 `TitleChangeJudge` 的阈值分流、失败回退、请求形状；`title_flow`
在真实 tab 上用 `/tabs/activity` 模拟提交，端到端断言每次提交调了哪个模型、标题变成什么
（每步约 10–15s，受 summarizer 的 3s/4s/5s tick 节奏限制）。

每次运行还固定执行**安全预检**：`/ask`、`/confirm`、`/activity`、`/permission` 对无 token /
错 token / 带 Origin / 非 loopback Host 的请求必须全部 403；坏帧（负 Content-Length、
重复 Host、超大头部、chunked 请求体）必须被 `LocalHTTP` 拒绝；驱动对带 Origin /
外来 Host 的请求也必须拒绝。

## 运行

```sh
scripts/pigeonctl launch                 # 前提：app 在驱动模式下运行
scripts/eval                             # 回归套件（无网络、无 key）
scripts/eval --suite evals/cases/live.json --live --provider DeepSeek
scripts/eval --only markdown --verbose   # 过滤 + 失败时打印输出
scripts/eval --suite evals/cases/titles-live.json --live   # 真实 Jev 标题判断
```

退出码非 0 即有失败。runner 结束时恢复原默认 Provider，清理 `PigeonEvalMock`
和 fixture 目录。

## 写用例

schema（JSON，见 `cases/*.json`）：

- `name` / `prompt`：唯一标识；mock 按 `prompt` 子串匹配场景，prompt 间不要互为子串。
- `turns`（回归用例）：脚本化助手回合，第 N 回合应答 loop 的第 N 轮（按最后一条
  user 消息之后的 assistant 数计轮）。`{"text":...}`、`{"tool_calls":[{name,arguments}]}`、
  `{"echo_user_count": true}`（回 `user_count=N`，测记忆）。`{"echo_tool_results": true}`（把本请求最后一轮的工具结果逐条回成
  `tool_result: <content>`，断言模型实际看到了什么）。不带 `turns` 的是 live
  用例，需 `--live` 才跑。
  回合还可以模拟 Provider 的失败形态：`{"http_error": {"status": 402, "body": "..."}}`（非 200
  响应）、`"stream_error": "..."`（200 流里的 `data: {"error": …}`，OpenRouter 的做法）、
  `"finish_reason": "length"`（覆盖自然的 finish_reason，模拟被截断的回合）；`tool_calls` 里的
  `raw_arguments` 原样发送参数字符串（残缺/非法 JSON，模拟断流）。
- `disconnect_after`：客户端在捕获文本里出现这个子串后主动断开连接（模拟 Ctrl+C）；
  `settle_seconds`：断开后再等几秒才跑断言，让本该被取消却还在跑的东西有时间暴露副作用
  （如 `disconnect-cancels-run-and-tools` 断言后续 write_file 从未发生）。
- `screen`：先开一个真实 tab 跑这条命令，再以该 tab 的 surface 发 `/ask`（app 附上它的真实屏幕尾部）；配合 `{"echo_screen": true}` 回合（回 `screen:` + 系统提示里的屏幕上下文）断言。
- `fixture`：造临时 cwd。值为字符串=文件内容；`{"repeat":"x","n":20000}` 生成大文件；
  `{"base64":"..."}` 写原始字节（二进制、非 UTF-8 文本）；
  `{"symlink":"../target"}` 建符号链接（目标原样写入，相对目标按链接所在目录解析）；
  键以 `/` 结尾建目录，值为 `{"mode":"000"}` 时在其余内容建完后改成该八进制权限（清理前会先恢复 rwx）。
- `confirm`：`"allow"`/`"deny"`（默认 deny）——对确认哨兵的应答；捕获文本中以
  `[confirm-request] <display>` 出现。
- `surface`：对话记忆键；同 surface 的用例组成一段对话（按文件顺序）。runner 会
  拼 per-run 后缀保证运行间隔离。
- `expect` 断言（在 ANSI 剥离后的文本上跑，`raw_*` 除外）：
  `contains` / `not_contains` / `regex` / `raw_contains` / `raw_not_contains`（JSON 里
  用 `\u001b` 写 ESC）/ `count`(+`n`) / `tool_used` / `max_lines`(`n`) /
  `max_seconds`(`n`) / `no_error` / `fixture_exists`(+可选 `contains`) /
  `fixture_missing` / `single_trailing_newline`。

标题用例 schema：

- `judge`：`{currentTitle, earlierRequests?, newRequests}`，原样 POST 给 `/titles/judge`。
  带 `systemone`（mock 应答：`{relation, confidence, fits}` / `{"http": 500}` /
  `{..., "omit": "title_fits"}`）是回归用例，断言 `expect_verdict`（keep/retitle/undecided）
  和 `expect_error`；mock 按 `newRequests` 拼接串匹配，用例间别互为子串。不带 `systemone`
  是 live 用例，`expect` 为 `keep`/`change`；汇总行分开报 false keep（标题过期，真错误，
  判失败）和 missed keep（多花一次标题调用，只计数不判失败——如 "2" 这种回答 agent 选项的
  prompt 本身信息不足，退回生成才是对的）。
- `title_flow`：步骤数组 `{prompt, llm_title?, systemone?, decision_model?(默认 true),
  expect: {titleRequests, judgeRequests, aiTitle?, verdict?}}`，计数是累计值。prompt 同时
  是 mock LLM / mock System One 的匹配 marker，要唯一。

mock 的 SSE 按 7 字符切 chunk，天然覆盖"markdown 标记跨 chunk 边界"的场景。

## 已知边界 / 后续方向

- 语言一致性（中文问中文答）没有可靠的程序化断言，需要 LLM judge —— 未做。
- 屏幕注入已有自动化用例（`screen` 选项 + `echo_screen`：开真实 tab、跑命令、断言最新输出在
  上下文里且上下文止于 60 行）。软换行时返回完整行由 `bun scripts/remote-e2e.ts` 的
  `pigeon screen --lines` 用例覆盖。
- 尚无 CI 集成；regression 套件无外部依赖，适合作为提交前检查。
