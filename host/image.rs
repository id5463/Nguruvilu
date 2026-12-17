//! `host.image` —— 图像压缩。**两端（Windows / Linux）只这一份实现。**
//
//! # 为什么放在 Rust 里
//!
//! 读图工具要把大图先压成 JPEG 再交给模型。以前是 Windows 调 PowerShell +
//! System.Drawing、Linux 调 python3 + Pillow —— 两条实现、两套参数、两种结果，
//! 而且装在别人机器上还得先有 Python。现在都在这里：一份代码，二进制自带，
//! 哪端都不用装东西。

use anyhow::{Context, Result};
use image::imageops::FilterType;
use mlua::{Lua, Table};

/// 把一张图压成 JPEG：长边 ≤ `max_side`，质量 `quality`（1–100）。
///
/// 格式按**内容**认（不靠扩展名）—— 这也是 DeepSeek 文档里写的那条：
/// "The format is detected from the actual file content"。
/// PNG / JPEG / GIF / WebP / BMP 都能进来。
///
/// 返回 `(jpeg 字节, 原宽, 原高, 新宽, 新高)`。
fn shrink(path: &str, max_side: u32, quality: u8) -> Result<(Vec<u8>, u32, u32, u32, u32)> {
    let bytes = std::fs::read(path).with_context(|| format!("读不了 {path}"))?;
    let detected = image::guess_format(&bytes)
        .with_context(|| format!("{path} 不是认识的图片格式"))?;
    let img = image::load_from_memory_with_format(&bytes, detected)
        .with_context(|| format!("{path} 解不开（{:?}）", detected))?;
    let (w0, h0) = (img.width(), img.height());
    let limit = max_side.max(1);
    let resized = if w0.max(h0) > limit {
        img.resize(limit, limit, FilterType::Lanczos3)
    } else {
        img
    };
    let rgb = resized.to_rgb8();
    let (w1, h1) = (rgb.width(), rgb.height());
    let mut out = Vec::new();
    let mut encoder =
        image::codecs::jpeg::JpegEncoder::new_with_quality(&mut out, quality.clamp(1, 100));
    encoder.encode_image(&rgb).context("编码成 JPEG 失败")?;
    Ok((out, w0, h0, w1, h1))
}

pub fn install(lua: &Lua, host: &Table) -> Result<()> {
    let table = lua.create_table()?;

    table.set(
        "compress_base64",
        lua.create_function(|lua, spec: Table| {
            let path: String = spec.get("path")?;
            let max_side: u32 = spec.get::<Option<u32>>("max_side")?.unwrap_or(1568);
            let quality: u8 = spec.get::<Option<u8>>("quality")?.unwrap_or(80);
            let (bytes, w0, h0, w1, h1) = match shrink(&path, max_side, quality) {
                Ok(done) => done,
                Err(error) => return Ok(Err(format!("{error:#}"))),
            };
            let out = lua.create_table()?;
            out.set("data", crate::base64::encode(&bytes))?;
            out.set("bytes", bytes.len())?;
            out.set("from_w", w0)?;
            out.set("from_h", h0)?;
            out.set("to_w", w1)?;
            out.set("to_h", h1)?;
            Ok(Ok(out))
        })?,
    )?;

    host.set("image", table)?;
    Ok(())
}
