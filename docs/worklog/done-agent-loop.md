行数: 代码 199 / 注释 17（另有 26 空行，共 242 行）

验证: `NGU_HOME=I:/opencode-tmp/looptest/home NGU_LUA=I:/opencode-tmp/looptest ./target/debug/ngu.exe` → `54 passed, 0 failed`，EXIT=0。测的是仓里 `lua/agent/loop.lua` 原件，llm/tools/session.append 用替身（宿主还没装 `host.json_*`，测试入口补了解码器）。覆盖：一次说完（text/usage/steps/new_messages/事件顺序/请求字段）；工具→再问→说完（`user,assistant,tool,assistant`、tool_result 对上 id、ctx 传 session+cwd）；无工具表不发 tools；两调用一个 yield 时 `fast,slow` 交错而结果按调用顺序；坏 JSON 与工具抛错都补结果且继续；cancel 在流里 → 立刻断、不再问、已说文本留住；cancel 时带 tool_calls → 补"已取消"、历史闭合；cancel 在工具中间 → 未完成的留一条且不再问；mission 挂起 → 0 次请求；图片挂 user 消息；请求失败抛错并点名第几步；缺 session.append 回落写内存；settings 传表或传 `read` 模块都能读；脚本 6 轮照跑（无 max_steps）；无全局泄漏。

没做: 真并行（Lua 无线程，只能让愿意 `yield` 的工具交错，宿主调用仍同步）；没接 `compact`/`context`（压缩与注入由调用方在 `run` 之外做，本文件只认传进的 `system`）；没做工具超时（协程中断不了同步的宿主调用）；`renew` 在 `agent/renew.lua`；`state` 里的 mission 键名 `mission.suspended` 是我定的，契约未规定。
