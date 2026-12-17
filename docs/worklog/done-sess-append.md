行数: 代码 149 / 注释 21（另有 20 空行，共 190 行）

验证:
- `cargo build --message-format short` → `Finished dev profile`（只剩 `host/net/mod.rs:14` 和
  `host/proc/mod.rs:14` 两个 `Outcome` 未使用的 warning，不在本文件）。纯 Lua，本来不参与编译。
- 真 Lua 5.5 跑了三份脚本，全过，都是把 `lua/session/append.lua` 原件 `require` 进来的：
  1. `36 passed, 0 failed` —— 语义单测。覆盖：普通 user 消息；同批 assistant+tool 顺序保持
     （落盘第 3 行 assistant、第 4 行 tool）；assistant 已留未闭合 tool_calls 时单独一条 tool
     结果能接上（第 6 行 `tool_call_id:"call_2"`）；**批里 tool 写在 assistant 前面会被重排**成
     user/assistant/tool；孤儿 tool 结果被拒且错误里点名 call id，**文件一个字没动**（比对前后
     字节）；tool 消息缺 `tool_call_id` 被拒；未补齐的 tool_calls 后面接 user 被拒（错误说
     "还没补齐"）且文件不动；一次补齐两个结果再接 user 通过；会话文件不存在返回 `nil, err`；
     带斜杠的 id / 缺 id / nil session / nil messages / 没有 messages 数组 五种参数错都抛；
     空批返回 `true` 不写盘；磁盘行数与内存历史对齐；**连续两次 append 时第二次认得第一次
     写下的 tool_calls**；数组里混进字符串被拒。
  2. `26 passed, 0 failed` —— 拿真实会话 `C:/Users/a/.nguruvilu/sessions/20260919-102539-30eef9.jsonl`
     （26 条消息、含 5 次工具往返）逐条重放：拆成 20 批各调一次 append，落盘 27 行（header + 26）。
     不变量断言：**每条带 tool_calls 的 assistant 后面紧跟的连续 tool 行覆盖了它的全部 id，0 处违反**；
     26 条消息的 role/content 与原文件逐条相同，0 条差异；`require` 和回放都没往 `_G` 里加一个键。
  - 替身只有 `host.json_encode` / `host.json_decode`（宿主还没装，契约 3.5 里有）。`host.fs.*` 用真的。
  - 脚本都在仓外 `C:\Users\a\AppData\Local\Temp\ngu-append-test\`，内核目录是临时拼的
    （因为 `lua/init.lua:79` 的 `"\n"` 是真实换行，内核整体起不来，别人的 bug）。
- 期间修掉一个自己的真 bug：完全没有 `messages` 数组时原本 `return nil, err`，但那种情况是
  调用方传错了对象（不是运行期状况），契约第八条要求这种一律抛错，已改成 `error`。

没做:
1. **插不回原位的 tool 结果直接报错，不重写文件。** 任务写明"用 `host.fs.append`（不重写整个
   文件）"，而 append-only 的物理限制就是"只能往后写"。所以能排的只有两种：同一批里的相对
   顺序，以及紧跟在文件末尾那组未闭合 tool_calls 后面。更早的历史里若有一个没被回答的
   tool_calls（正常流程不会出现——那本身就是非法历史），append 只能拒绝。真要支持得引入
   重写/另写一份，那与任务给的手段冲突，没做。
2. **同一组里两条同 id 的结果直接报错**，不静默取第一条。契约没规定这种情况怎么合并。
3. **`session.messages` 必须是完整历史**。传一个只含最近几条的窗口会误判"这组已闭合"而写错
   顺序。没有校验它是否完整，也没读文件核对——那要整个读一遍，违背 append-only 的初衷。
4. **不更新 header 里的 `updated_at`**。旧版 `append` 之后会 `touch` 重写 header；那需要重写
   文件，和任务要求的手段冲突。`session.list` 目前退回到 `created_at`（`list.lua` 已是这个
   行为），所以列表排序在长会话上会偏旧。要修得加一条 `{"type":"touch",...}` 记录行，属于
   `session.list`/`read` 那一侧的约定，不在本文件范围。
5. **不加锁、不写 `<id>.lock`**。并发写同一个会话文件由调用方保证；契约里 lock 是
   `session.list` 判 `running` 用的，格式还没人定。
6. **`host.json_encode` 宿主还没实现**，接线后本文件不用改（用的就是契约签名）。
7. 没提交 git。
