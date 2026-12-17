# 交付：`lua/settings.lua`

- **文件**：`I:\nguruvilu-v2\lua\settings.lua`
  - 总 334 行 / **代码 196 行** / 注释+空行 138 行
  - （代码行的算法：去掉 `--` 起的整行注释和空行后剩下的行数。硬性要求是代码 ≤200 行，196 在预算内。）

- **导出**（`require "settings"` 得到一张表，5 个函数）：

  | 签名 | 说明 |
  |---|---|
  | `settings.load(home, options) -> table` | 读盘并返回合并后的设置。`home` 省略时用 `host.home`；`options.args` 是命令行层、`options.packs` 是包层，两者都不落盘 |
  | `settings.read(key) -> value \| nil` | `"a.b.c"` 取值。读的是**合并后**的值 |
  | `settings.write(key, value) -> true \| true,"deferred" \| nil,err` | 写盘 + 更新内存。`value == nil` 是删键 |
  | `settings.path() -> string` | 设置文件绝对路径 `home .. "/settings.json"` |
  | `settings.effective() -> table` | 合并后的整张表（深拷贝） |

  内部 `local`：`DEFAULTS`、`IMMEDIATE`、`DEFERRED`、`AFTER_WRITE`、`split`、`copy`、`overlay`、
  `field`、`at`、`put`、`parse`、`merge`、`home`/`file`/`from_packs`/`from_args`/`resolved`。
  没有导出链/原表，也没有泄露全局变量（`grep` 过）。

- **优先级**：`DEFAULTS → file → from_packs → from_args`，写在 `merge()` 里唯一一行
  `for _, layer in ipairs({ DEFAULTS, file, from_packs, from_args })`。命令行 > 包 > 文件 > 内置默认。

- **立刻生效 vs 要 renew**：
  ```lua
  IMMEDIATE = { "model", "max_output_tokens", "base_url", "reasoning_effort" }
  DEFERRED  = { "tools", "skill_mode", "packs" }
  ```
  `write` 按**最外层键**判断，返回 `true, "deferred"` 或裸 `true`。
  - `"packs.judge.key"` → `deferred`（子路径归最外层键）
  - 名单里没有的键（包的、新版本写的）→ 裸 `true`。理由：内核没把它冻进回合，就没有东西要重开；
    报 deferred 会让每个包的自定义设置在无关回合里被白重开一次。

- **验证**：跑过了，真 Lua 5.5（`./target/debug/ngu.exe`，`ngu 0.1.0 / Lua 5.5 / windows-x86_64`）。

  `host.fs` 和 `host.json_*` 目前还是占位（`host/fs.rs` 只有一行 doc 注释），所以测试用了一份
  最小替身：真文件的 `disks` 表 + 手写 JSON 编解码器 + 记录每次 `host.fs.write` 的调用。
  这不改变被测代码——被测的 `lua/settings.lua` 是仓里那一份原件，一行没拷、没改。

  ```sh
  cd I:\nguruvilu-v2
  NGU_LUA="I:/nguruvilu-v2/tmp/kernel-settings" ./target/debug/ngu.exe
  # -> 77 passed, 0 failed
  ```

  测试脚本 `I:\nguruvilu-v2\tmp\test_settings.lua`，覆盖：

  1. **首次运行**：没有文件时取内置默认，`load` 不写盘；`path()` 拼出 `<home>/settings.json`
  2. **四层优先级**：命令行 > 包 > 文件 > 默认，逐层验证；不存在的键 `nil`，中间层不存在也不抛错
  3. **IMMEDIATE/DEFERRED**：四个立刻生效键返回裸 `true`，三个 deferred 键返回 `"deferred"`；
     子路径按最外层键算；名单外的键不算 deferred
  4. **写盘 + 内存**：命令行层仍压在上面；文件里是**新**值、其他键没动；只调一次 `host.fs.write`；
     文件以换行结尾
  5. **未知键保留**（核心不回归）：`a_field_from_a_newer_build = {nested=[1,2,3]}` 和
     `another_unknown` 经一次 `write` 后逐字节还原，`api_key` 也在
  6. **坏文件**：`load` 报错且错误里点名文件路径；`write` 返回 `nil` + "文件一个字没改"；字节完全不变
  7. **失败的重新 load 不留半截状态**：先装上好的，再 load 坏文件报错，此时 `read` 还是好的那份，
     且 `write` 仍被拒（这条是本次发现并修掉的真 bug，见"修掉的问题"）
  8. **顶层非对象**：`[1,2,3]` / `"a string"` / `42` / `true` 都拒绝 `load` 和 `write`
  9. **`nil` 是删键**：内存和文件里都没了，其他键不受影响
  10. **中间层是标量**：`model` 是 `"deepseek"` 时写 `model.temperature` 返回 `nil` 而不是毁掉模型名；
      正常路径能建出中间层
  11. **`effective()` 给副本**：改返回值不影响内核，嵌套默认值也没被污染，每次都返回新表
  12. **参数校验**：空键 / 非字符串键报错；既没 load 过、`host.home` 也没有时 `load` 和 `path()` 都报错；
      有 `host.home` 时 `load()` 免参数
  13. **原子性归属**：一次 `write` 只调一次 `host.fs.write`，直接写 `settings.json` 而不自己造 `.tmp`
      （原子性是宿主的责任，见硬性要求 2）

  **修掉的问题**（不是"看一眼觉得对"能发现的）：

  - `load` 原本先 `file = {}` 再读盘。一次失败的重新 load 会留下"文件层空、合并结果还是旧的"
    的半截状态，下一次 `write` 就用空表把文件压平——正好是这个模块存在的理由的反面。改成
    "解析成功才替换状态"，并加了测试 7 钉住。
  - `read("a.nested.1")` 读不到 JSON 数组。`host.json_decode` 出来的数组是 `[1]=...`，
    而路径段是字符串 `"1"`，`node["1"]` 是 nil。加了 `field()`：先按键查、再按整数下标查。
  - 顶层是数组/标量的文件原本能过 `load`，`write` 会在一张数组形状的表上挂键。加了 `parse()`
    统一收口成"顶层必须是对象"。

- **没做 / 已知边界**：

  1. **`host.fs` / `host.json_*` 还不存在**，所以这次是用替身验证的。`host/fs.rs` 落地后应该重跑
     一遍 `tmp/test_settings.lua`——特别是错误文案那条：契约里 `host.fs.read` 返回 `nil, err`，
     若实现改成抛错而不是返回 `nil, err`，`load` 的"读不了"分支就永远走不到（见下一条）。
  2. **`options.args` / `options.packs` 的形状是我定的**（两张普通的嵌套表）。任务只写了优先级，
     没说这两层怎么传进来。如果 `cli` / `loader` 已经有别的形状（比如 `{model="x"}` vs
     `{{key="model",value="x"}}`），`load` 的第三个参数是唯一要改的地方。
  3. **没做 `.bak` 备份**。旧版 `save_to` 会在第一次覆盖前留一份 `settings.json.bak`。新契约里
     `host.fs.write` 是原子写，没有备份接口，我也不该在这个文件里自己拼临时文件
     （硬性要求 2 说原子性是宿主的）。要备份得往 `host.fs` 加函数，那超出我的边界。
  4. **没做环境变量覆盖**（`NGU_API_KEY` / `NGU_MODEL` 等）。旧版 `resolve()` 里有。新契约给的
     四层里没有"环境"这一项，且任务是"命令行 > 包 > 文件 > 默认"。要的话应该由 `cli` 读
     `host.env` 后塞进 `options.args`，不该在 `settings` 里再开一层。
  5. **没做 `migrate_legacy_pack_keys`**。旧版会把 `skill_mode` / `mcp_proxy_mode` /
     `mcp_proxy_targets` / `judge` 四个顶层键折进 `packs`。新代码不需要它——未知键原样留在文件里，
     一个都没丢，只是不会自动搬到 `packs` 下面。搬家是"读法"而不是"存法"，该由一个明确的迁移
     步骤做，不是每次 load 都跑一遍。
  6. **没有 `write` 的事务性**：先写盘、成功后才改内存是对的，但如果 `host.fs.write` 成功而
     进程在下一行之前崩掉，内存和磁盘就只差这一行。Lua 单线程 + 宿主原子写的前提下我没做
     更复杂的东西。
  7. **`IMMEDIATE` / `DEFERRED` 只用来回答 "要不要 renew"，不阻止任何人写 deferred 键**。
     写 `tools` 会成功，只是告诉调用方"重开回合才看到效果"。如果将来需要"回合中禁止写"，
     那是 `agent` 的策略，不是 `settings` 的。
  8. **`lua/init.lua` 有一个先于我存在的语法错误**（第 79 行 `io.stderr:write(... .. "` 换行 `")`
     的字符串字面量跨行了）。这是别人未提交的 `--script` 改动，`git diff` 可查。按边界我没碰它，
     但它让 `ngu.exe` 的正常入口报 `syntax error: init.lua:79`。本次验证走 `NGU_LUA` 指向
     另一份最小入口，绕开了它。
  9. 没有提交 git，`tmp/` 下的测试产物留在原处方便复核。
