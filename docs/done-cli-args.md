行数: 代码 127 / 注释 22（另有空行 18，共 167 行；上限 150 行代码）

验证: 跑了，真 Lua 5.5（`cd /i/nguruvilu-v2 && ./target/debug/ngu.exe --script <测试脚本>`，脚本在仓库外 `/tmp/ngucli/`）。被测文件是仓里 `lua/cli/args.lua` 原件，一行没拷没改，`loadfile` 独立检查过 `OK`。
1. 单测 `56 passed, 0 failed`。覆盖：空 argv / 只有旗子 / 只有子命令三种空形状；`--key value`、`--key=value`、`--key=`（空串合法）、`-p value`、`-p=value`；`--flag` 布尔、重复布尔不炸；`--flag=值` 与结尾单独一个 `--model` 各自报错（不静默成空串）；值长得像旗子时（`--system --json`）按值吃、`json` 不被顺手置真；`--max-steps` 与 `--max_steps` 归一；值恒为字符串（`--session 007` 不丢前导零）；七个真子命令逐个认；子命令之后再出现的词（`run stats`）算位置参数；`--` 之后全是位置参数且不再认子命令；旗子写在子命令前（`--json stats --all`）；未知旗子 / 未知短旗子 / 未知子命令 / `-qv` / `-phello` / 非字符串参数 / 非表入参 各自报错且文案带用法；`--skill-dir` 可重复存数组；`_G` 无新增键；只导出 `args`。
2. 端到端用真实命令行形状跑：`run -p 中文 --model glm-5 --json`、`stats --all --cost --prices p.json`、`pack mydir -o out.ngupack --pin --offline`、`--bare --packs none --new-session -p hi`、`--version` 均解析成预期三元组。不设 `package.path`、直接 `require "cli.args"` 也能从宿主装好的 `kernel_dir/?.lua` 解析到，`cli/` 是个新子目录、宿主那条 `?.lua` 加 `?/init.lua` 的路径正好够用。
修掉的一处：单独一个 `-`（"读 stdin"的约定写法）原来会被当成未知子命令报错，改成位置参数。`cargo build` 未跑（纯 Lua，不进 Rust 编译）。

没做: 值一律不转类型——`--max-steps` 回的是 `"20"` 不是 `20`，数字 / 路径 / 布尔串的转换留给各子命令，因为本模块不知道每个旗子要什么、替调用方转一次只会在 `--session 007` 这种地方丢字符；没做短旗子合并（`-qv`）与粘连写法（`-phello`），两种解释都说得通、猜错就悄悄少一个参数，所以显式报错而不是挑一种；没做 `--flag=false` / `--no-flag` 取反；没做子命令各自的局部旗子表（`stats` 的 `--cost` 和 `pack` 的 `--pin` 现在平铺在一张全局表里，跨子命令拼错旗子不会被发现）；没做重复取值旗子的"后者覆盖前者"提示（`--model a --model b` 静默取 `b`）；没做 `--help` 的正文，`help` 只当布尔收下；未提交 git，`/tmp/ngucli/` 的验证脚本留着方便复核。
