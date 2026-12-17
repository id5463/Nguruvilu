行数: 代码 152 / 注释 34（另有空行 33，共 219 行；上限 180 行代码）

验证: 跑了，真 Lua 5.5（`./target/debug/ngu.exe`，`NGU_LUA` 指一个只 `loadfile` 测试脚本的最小入口，脚本在仓库外 `%TEMP%/ngusel/`）。被测的 `lua/skills/select.lua` 是仓里那份原件，一行没拷没改。
1. 单测 `37 passed, 0 failed`。覆盖：full 全给且保持原序；`mode` 省略时默认 full；regex 大小写不敏感、CJK 触发词、"命中条数多的排前面"（`moodle 作业 pdf` → `moodle,pdf-tools`）、零命中返回 0 个而不是退回 full（reason 里写明）；`/…/` 完整模式的 `(rm|del)` 分支与 `\s` 字符类各命中两次、`rms` 不过度命中、带 `^` 的规则不在串中间命中、一个技能多次出现只算一次；坏模式 `/[unclosed/` 当没命中而不是让整次选择崩掉；空触发词不产出"对任何 prompt 都命中"的空串规则；字面关键词里的 `.` 按字面算；`triggers` 是逗号串、换行串、YAML 列表三种都读，带空洞的列表 `{nil,"pdf"}` 和 `{ "pdf", nil }` 都能取出词（修掉的 bug，见下）；`name` 缺席或全是空白时退到 `id`；jev / llm 返回全量且 reason 点名"未实现"；未知 mode、nil prompt、非表 skills 各自报错且错误文案带签名；只导出 `select`，`scan`/`list` 取到 nil，`_G` 无新增键。
2. 端到端 `scan → select` 用真 `skills.scan` 扫一个真目录（两个真 `SKILL.md` + 一个无 SKILL.md 的目录）：`scan → 2 skills`，然后 `"extract the table from this PDF"` → `[pdf-tools]`、`"帮我看看作业"` → `[moodle]`、`"hello there"` → `[]`、full/jev/llm 各返回 2 个。`scan.lua` 交出来的 `triggers` 恒为字符串数组，本文件两种形状都吃，所以两个模块的边界对得上。
修掉的两个 bug（都是"看着对、跑起来丢东西"那类）：`ipairs({skill.name, skill.id})` 在 `name` 为 nil 时直接停，`id` 永远读不到；`for i = 1, #raw` 遇到 `{nil,"pdf"}` 这种带空洞的列表长度可能是 0，后面的触发词静默丢失——正是本模块最不该有的失败方式。`cargo build` 未跑（本文件是纯 Lua，不进 Rust 编译）。

没做: jev / llm 只留了接口——没有端点、模型、密钥的约定，也没有 `llm` 模块的调用形状，这两条要等主代理定；没做 lexical / ngram / hybrid（任务只给了四个 mode）；没做"选完之后把技能正文读进来"，本文件只回答"选哪些"，正文由 `context` / `loader.skill` 负责；regex 不支持 `\b`、`{n,m}`、`\p{…}` 这类 Lua 模式本来就没有的语法，`(a|b)` 只在分组层展开（嵌套超过 32 条变体就截断）；没有给 reason 定量化的 token 预算说明；未提交 git，`%TEMP%/ngusel/` 的验证产物留着方便复核。
