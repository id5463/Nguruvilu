//! 停止按钮的那一个比特。
//!
//! # 为什么是进程级的静态量，而不是 `Server` 的字段
//!
//! 看这个标志的有三处，而它们没有共同的祖先：HTTP 线程按下它；Lua 内核线程
//! （`host.cancelled`）每一帧读它；`host.proc.run` 的等待循环在被阻塞的时候
//! 也要读它。最后这一处最要紧 —— 它拿不到任何 `Server` 的引用，而且它正握着
//! Lua 状态锁，调不了 Lua 回调（回调要拿同一把锁）。能同时被三处看见、又能在
//! 阻塞中读的，只有一块原子内存。
//!
//! # 什么时候清
//!
//! 一轮开始时清，即 `host.next_prompt` 交出提示词的那一刻，而不是取消结束时清：
//! 清早了，这一轮跑到一半会读到 false 又接着跑；清晚了，下一次对话刚开头就被
//! 上一次按下的停止键停掉。

use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, OnceLock};

#[derive(Default)]
pub struct Cancel {
    flag: AtomicBool,
}

impl Cancel {
    /// 按下停止。按两下和按一下一样：取消不是计数器。
    pub fn request(&self) {
        self.flag.store(true, Ordering::SeqCst);
    }

    /// 一轮开始时清掉，只由内核线程在拿到提示词之后调用。
    pub fn clear(&self) {
        self.flag.store(false, Ordering::SeqCst);
    }

    pub fn cancelled(&self) -> bool {
        self.flag.load(Ordering::SeqCst)
    }
}

/// 进程里唯一的那一个。一个进程服务一个端口，一块内存就够了。
pub fn shared() -> &'static Arc<Cancel> {
    static ONE: OnceLock<Arc<Cancel>> = OnceLock::new();
    ONE.get_or_init(|| Arc::new(Cancel::default()))
}
