行数: 代码 149 / 注释 27（总计 193 行，空行 17；代码上限 150）

验证: 跑了，用仓库里的真实 Lua 5.5（不是模拟）：`NGU_LUA=<临时内核> ./target/debug/ngu.exe`，临时内核只设 package.path 后 require 本文件，
    绕开 `lua/init.lua` 的 18 模块装配检查。三轮共 57 条断言全绿（29 + 10 + 18），每轮都以 `EXIT=0` 结束，最后一轮在最终代码上复跑。
    覆盖：四个契约函数的正常路径；names 与 schemas 同序且都已排序；handler 收到 args 与 ctx 第二参；
    同名二次注册抛错，原文点名 `已经被 "kernel" 注册…确实要替换就写 override = true`，且**原工具没被换掉**（冲突后 call 仍走旧实现）；
    `override = true` 替换成功并返回 `{previous_owner="kernel", new_owner="pack-x"}`；首次注册返回裸 `true`、无 override 记录；
    handler 抛错被收成 `ok=false` 且错误原文保留（不向外抛）；未知名 `ok=false` 且文案里列出已注册名字；
    `return nil, "为什么"` → `ok=false`；`{text, images, ok}` 三字段透传、`ok=false` 透传、多图保序、非字符串 text 被 tostring、返回 `{}` 不炸；
    空名字 / 带空格名字 / 65 字符名字 / 缺 handler / schema 非表 / def 非表全部拒绝，且失败后不留脏名字；
    schema 深拷贝（注册后改调用方原表不影响 schemas）；`schemas()` 每次返回新表、改返回值不污染注册表；
    裸 `properties` 写法自动包成 `{type="object",properties=...}`；`parameters` 别名可用（wire.lua 认这个名字）；
    无 schema 给空 object、空描述不写进 wire；args 非表被拒、nil args 当 `{}`；无全局泄漏。

没做: 没做 unregister / retain_owner / 按 owner 清点（契约 §5.6 只列四个函数；卸载属于 `pack`/`plugin` 那一层）。
    没做 `state.publish` 挂钩——`state.lua` 说 ToolRegistry 该 publish，但 publish 是装载器的动作，本文件只把表交出去。
    没做 handler 的超时与取消（`settings.tool_timeout_secs` 存在，但按契约预算属于调用方 `agent`，registry 不持有预算）。
    没做 MCP 的 `mcp__server__tool` 命名空间（那是 `mcp/tools.lua` 的活，本文件只做通用表）。
    没改 `lua/init.lua`，所以 `ngu.exe` 走正常入口仍会因其余模块缺失报错；这是预期状态，不是本次缺陷。没跑 `git commit`。
