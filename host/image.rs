//! `host.image` —— 图像压缩。**两端（Windows / Linux）只这一份实现。**
//
//! # 为什么放在 Rust 里
//!
//! 读图工具要把大图先压成 JPEG 再交给模型。以前是 Windows 调 PowerShell +
//! System.Drawing、Linux 调 python3 + Pillow —— 两条实现、两套参数、两种结果，
//! 而且装在别人机器上还得先有 Python。现在都在这里：一份代码，二进制自带，
//! 哪端都不用装东西。

use std::fs::File;
use std::io::BufReader;

use anyhow::{Context, Result};
use image::imageops::FilterType;
use image::metadata::Orientation;
use image::{DynamicImage, ImageDecoder, ImageReader};
use mlua::{Lua, Table};

/// 把一张图压成 JPEG：长边 ≤ `max_side`，质量 `quality`（1–100）。
///
/// 格式按**内容**认（不靠扩展名）—— 这也是 DeepSeek 文档里写的那条：
/// "The format is detected from the actual file content"。
/// PNG / JPEG / GIF / WebP / BMP 都能进来。
///
/// 返回 `(jpeg 字节, 原宽, 原高, 新宽, 新高)`。
fn shrink(path: &str, max_side: u32, quality: u8) -> Result<(Vec<u8>, u32, u32, u32, u32)> {
    // 走 ImageReader（而不是 load_from_memory）只有一个理由：它带 Limits，
    // 且能在解码之前拿到 EXIF 方向。以前是整份读进内存再解码，遇到一张
    // 声明 50000x50000 的 PNG 会直接吃光内存（解码器展开后是几十 GB）。
    let file = File::open(path).with_context(|| format!("读不了 {path}"))?;
    let reader = ImageReader::new(BufReader::new(file))
        .with_guessed_format()
        .with_context(|| format!("{path} 读不出格式"))?;
    // max_alloc 用库的默认值（512 MiB）：这是"解压炸弹"的一道闸，不是调参对象。
    let mut decoder = reader
        .into_decoder()
        .with_context(|| format!("{path} 不是认识的图片格式"))?;
    // 手机上拍的照片把方向放在 EXIF 里，像素本身是横的。不按它转，模型看到的
    // 是一张歪 90° 的图 —— 而现在我们**重新编码**成 JPEG，EXIF 会被丢掉，
    // 所以必须自己把旋转"烤"进像素里，不能指望下游再读 EXIF。
    // 解不开方向（没有 EXIF 的格式）时当 0°，不是错误。
    let orientation = decoder.orientation().unwrap_or(Orientation::NoTransforms);
    let mut img = DynamicImage::from_decoder(decoder)
        .with_context(|| format!("{path} 解不开"))?;
    img.apply_orientation(orientation);
    let (w0, h0) = (img.width(), img.height());
    // 上限 4096：调用方传多大的数不该决定我们输出的像素量（设成 100000 就是
    // 一次没意义的缩放 + 一张几百 MB 的位图）。
    let limit = max_side.clamp(1, 4096);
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
