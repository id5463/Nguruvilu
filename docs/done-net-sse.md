# done · host/net/sse.rs

```
行数: 代码 61 / 注释 13（不含 `#[cfg(test)]` 部分；连测试一起是 88 / 15，全文 111 行）
验证: `cargo test --lib net::sse` 通过（1 test, ok）；`cargo test` 另在独立 crate 里克隆跑过同一份文件；`cargo clippy --lib --tests` 对本文件 0 warning
没做: `cargo build` 在仓库里仍然失败，但不是本文件的问题——见下面"没做"第 1 条
```

## 没做 / 需要主代理处理的

1. **仓库整体 `cargo build` 目前失败，和 `sse.rs` 无关。** 实测两条错误：

   ```
   host\lib.rs:9:1: error[E0761]: file for module `net` found at both "host\net.rs" and "host\net\mod.rs"
   host\lib.rs:10:1: error[E0761]: file for module `proc` found at both "host\proc.rs" and "host\proc\mod.rs"
   ```

   `host/net.rs` 和 `host/proc.rs` 已经不在磁盘上了（不是我删的：我开始时它们就已经没有，
   `host/net/` 在 04:21 就只剩 `mod.rs`），但 `host/lib.rs` 还在按老路径声明。删掉
   `host/net.rs` / `host/proc.rs` 这两个陈旧声明是 `host/lib.rs` 的改动，在我的边界外。

   为了确认这不是我的代码问题，我把整个仓库复制到 `C:\temp\ngu_probe`，只把 `host/net/mod.rs`
   改成 `pub mod sse; pub use sse::Event;` 然后跑 `cargo test --lib net::sse`：**1 passed**。
   复制件已删。

2. **`host/net/mod.rs` 里的 `pub mod request; pub mod stream;` 现在没有对应文件**（`request.rs`
   / `stream.rs` 还没人写）。我只是读者，没动那个文件——但它一旦被编译，`mod.rs` 那两行会
   先报 `file not found`。等 `net-request` / `net-stream` 两个子代理交付就自然好了。

3. **没有挂到 Lua。** 任务只要求 `Event` + `push` 两个符号，`install` 属于 `host/net/mod.rs`
   的事（现在那里是个空壳 `Ok(())`），不在我的边界内。

4. **没实现 `retry:` / `id:` 字段。** 契约 3.2 的事件只有 `event` / `data`；多存字段是
   给调用方一个没人读的字段。需要 `Last-Event-ID` 续传的时候再加。

## 设计上的两个选择（为什么长这样）

- **`buffer` 只保留最后一个空行之后的残余。** 一帧一帧解析、把不完整的留在 buffer 里，
  看起来更"流式"，但那样跨调用就得记住"当前帧的 `event` / `data` 攒到哪了"——等于把解析器
  的状态挂在 buffer 旁边。改成"先找最后一个空行、整段交给纯函数 `parse`"，`parse` 每次从零
  开始，状态不需要跨调用，`push` 也就退化成三行。代价是同一段文本会被扫两遍，SSE 的行很短，
  可以忽略。
- **没有 `data:` 的帧不派发。** 纯 `event: ping` 帧在真实流里当心跳用；把它派发出去，上层
  每条消息都要判一次空值。
