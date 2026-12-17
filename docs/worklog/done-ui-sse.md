行数：`ui/src/services/sse.ts` 134 行代码（156 行含注释与空行），上限 150。

验证：`ui/` 下只有空的 `src/` 目录，还没有 package.json / tsconfig / types.ts，所以无法在项目内跑类型检查。于是在 `/tmp/ssecheck` 里按 `docs/契约.md` 第四节写了一份 `Ev` 联合类型桩，用 tsc 5 以 `strict` + `exactOptionalPropertyTypes` + `noUncheckedIndexedAccess` + `verbatimModuleSyntax` 编译：exit 0。另用假时钟 + 假 `EventSource` 跑了行为测试，全部通过：URL 为 `/api/events`；未命名的 `message` 和 11 种命名事件都能投递，非 JSON / 无 `ev` / 非字符串负载丢弃；断开退避实测 `1000,2000,4000,8000,16000,30000,30000,30000` 并封顶 30s；收到数据后退避回到 1s；`readyState===CLOSED`（服务端拒绝）与传输中断都会重连；断开函数关闭底层连接、清掉待执行的定时器、之后不再新建连接，重复调用幂等。

没做：没有 `openSession` 之类的会话级过滤——事件靠 `ev.session` 交给 `services/events.ts` 的 reduce 分流，这个文件不持有会话状态；没有监听 `Last-Event-ID` 补发（服务端 `/api/events` 不保证 id，重连后靠上层重新拉会话历史补齐）；`Retry-After` 头没用上，退避完全按本地指数；handler 抛异常只 `console.error` 不向上抛，避免一个渲染错误把整条流带掉。
