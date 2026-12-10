//! 子进程的输出是字节，不是 UTF-8。
//!
//! # 为什么这件事必须在这里解决
//!
//! 一个 Windows 上的 Python 插件把 `你好` 写进管道时，写的是 **cp936 的两个字节**。
//! 我们以前用 `String::from_utf8_lossy` 解 —— 那不是"解不开就留着"，而是把认不出
//! 的字节换成代替符，**信息当场就没了**。实测过：假插件返回的问候在模型手上是
//! `��ã�内核……`，而模型没有任何办法还原它。
//!
//! 所以解码顺序是：
//!
//! 1. 先试 UTF-8（现代运行时、node、以及被我们强制了 UTF-8 的 python）；
//! 2. 不行就按 **系统 ANSI 代码页**解 —— 那正是子进程写出来时用的那一套；
//! 3. 还不行才 lossy，并保留至少能看出"这里有几个字节"的形状。
//!
//! 输入方向同理：能强制 UTF-8 的运行时我们就在环境变量里强制（`PYTHONIOENCODING` /
//! `PYTHONUTF8`），这样它读我们的 stdin 时不会把中文读成乱码。两个方向都对齐，
//! 才叫"能传中文"。

/// 把一段子进程输出解成字符串。
pub fn decode(bytes: &[u8]) -> String {
    if let Ok(text) = std::str::from_utf8(bytes) {
        return text.to_string();
    }
    #[cfg(windows)]
    {
        if let Some(text) = windows_ansi(bytes) {
            return text;
        }
    }
    String::from_utf8_lossy(bytes).into_owned()
}

/// 按系统 ANSI 代码页（中文 Windows 上是 936）解码。
///
/// 用 `MultiByteToWideChar(CP_ACP, …)` 而不是内置一张 GBK 表：子进程用的就是
/// 这张表，问系统拿答案比自己抄一份更短，也不会在别的语言区出错。
#[cfg(windows)]
fn windows_ansi(bytes: &[u8]) -> Option<String> {
    use windows_sys::Win32::Globalization::MultiByteToWideChar;

    // CP_ACP = 0
    const CP_ACP: u32 = 0;
    const MB_ERR_INVALID_CHARS: u32 = 0x0000_0008;

    let size = unsafe { MultiByteToWideChar(CP_ACP, 0, bytes.as_ptr(), bytes.len() as i32, std::ptr::null_mut(), 0) };
    if size <= 0 {
        // 严格模式再试一次：有些字节在任何代码页里都不合法，那就交给 lossy。
        let strict = unsafe {
            MultiByteToWideChar(
                CP_ACP,
                MB_ERR_INVALID_CHARS,
                bytes.as_ptr(),
                bytes.len() as i32,
                std::ptr::null_mut(),
                0,
            )
        };
        if strict <= 0 {
            return None;
        }
        let mut wide = vec![0u16; strict as usize];
        let wrote = unsafe {
            MultiByteToWideChar(
                CP_ACP,
                MB_ERR_INVALID_CHARS,
                bytes.as_ptr(),
                bytes.len() as i32,
                wide.as_mut_ptr(),
                strict,
            )
        };
        if wrote <= 0 {
            return None;
        }
        wide.truncate(wrote as usize);
        return String::from_utf16(&wide).ok();
    }

    let mut wide = vec![0u16; size as usize];
    let wrote = unsafe {
        MultiByteToWideChar(CP_ACP, 0, bytes.as_ptr(), bytes.len() as i32, wide.as_mut_ptr(), size)
    };
    if wrote <= 0 {
        return None;
    }
    wide.truncate(wrote as usize);
    String::from_utf16(&wide).ok()
}

/// 子进程环境里该默认补上的变量。
///
/// 只补"没设过"的，调用方给的永远优先 —— 一个明确指定了编码的包不该被我们改。
pub fn utf8_env() -> Vec<(String, String)> {
    vec![
        // Python：stdout/stdin 都按 UTF-8，而不是看控制台代码页。
        ("PYTHONIOENCODING".to_string(), "utf-8".to_string()),
        ("PYTHONUTF8".to_string(), "1".to_string()),
        // msys / git / 各种 POSIX 工具在 Windows 上认这个。
        ("LC_ALL".to_string(), "C.UTF-8".to_string()),
    ]
}
