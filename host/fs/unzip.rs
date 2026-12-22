//! `host.fs.unzip` — 把一个 zip 里的文件展开到目录下。
//!
//! # 为什么宿主得有这个
//!
//! 包的分发格式是 zip（`.ngupack` 只是改了扩展名，头两个字节就是 `PK`）。而
//! `pack.install` 只接受**已解开的目录** —— 于是在这之前，"从网络下载一个包再装"
//! 这条路是断的：能下载，装不上。
//!
//! # 安全：条目路径不能被信任
//!
//! 归档里的路径是外部输入。`../../settings.json` 这种条目就是写任意文件，所以一个
//! 都不许逃出目标目录：拒绝绝对路径、拒绝任何一段是 `..`、拒绝盘符。先算好完整
//! 目标路径再比对前缀，而不是只检查字符串里有没有 `..`（后者能被 `a/../../b` 骗）。
//!
//! # 不写的东西也算"结果"
//!
//! 返回**写出去的相对路径清单**。调用方（账本）要的正是这份：装了哪些文件是
//! "这个包是什么"的唯一事实。目录条目跳过，空文件保留。

use std::fs::File;
use std::io::Write;
use std::path::{Component, Path, PathBuf};

use anyhow::{bail, Context, Result};

/// 解开一个 zip。返回按字母序排好的相对路径（`/` 分隔）。
///
/// `strip` 是可选的前缀：归档里如果所有条目都在同一个顶层目录下（常见于 `zip -r
/// name.zip name/`），调用方可以把那层去掉。
pub fn unzip(archive_path: &str, dest_dir: &str, strip: Option<&str>) -> Result<Vec<String>> {
    let file = File::open(archive_path)
        .with_context(|| format!("opening archive {archive_path}"))?;
    let mut archive = zip::ZipArchive::new(file)
        .with_context(|| format!("{archive_path} is not a readable zip"))?;

    let root = PathBuf::from(dest_dir);
    std::fs::create_dir_all(&root)
        .with_context(|| format!("creating {dest_dir}"))?;
    // 目标目录的绝对形式，用来做"没逃出去"的最后一道判断。
    let root_abs = root
        .canonicalize()
        .with_context(|| format!("resolving {dest_dir}"))?;

    let strip = strip.map(|one| one.trim_matches('/').to_string());
    let mut written = Vec::new();

    for index in 0..archive.len() {
        let mut entry = archive
            .by_index(index)
            .with_context(|| format!("reading entry {index} of {archive_path}"))?;
        let raw = entry.name().replace('\\', "/");
        // 绝对路径条目显式拒绝，而不是靠后面"重建相对路径 + 前缀比对"变成"没逃出去"。
        // 为什么：`/tmp/evil-abs.txt` 单看各段都普通（没有 `..`，重建出的相对路径也在
        // 目标目录之内），于是它会被**静默地**当成 `tmp/evil-abs.txt` 写下去 —— 既不是
        // 调用方要的东西，也不像被拒绝过。归档里出现绝对路径本身就是个信号：要么打包
        // 脚本写错了，要么是冲着写到目标目录外来设的；让装包停下来报出来，比悄悄换个
        // 落点更诚实。这里看的是 `entry.name()`（压缩包里的原样名字），不是
        // `mangled_name()`/`enclosed_name()` 那种已经洗过一遍的，所以前导 `/` 还在。
        if raw.starts_with('/') {
            bail!("{archive_path} 里的条目 {raw} 是绝对路径，拒绝解压（只接受相对条目）");
        }
        // 盘符（`C:/x`、`C:x`）同理：在 Windows 上它是一段 Prefix，在 Unix 上会被当成
        // 一个普通目录名 "C:" —— 同一个归档在两个平台上一个被拒一个被写下，不如所有
        // 平台都拒掉，行为可预期。
        if raw.as_bytes().get(1) == Some(&b':') {
            bail!("{archive_path} 里的条目 {raw} 带盘符（类似 C:），拒绝解压");
        }
        let mut parts: Vec<&str> = Vec::new();
        for part in raw.split('/') {
            if part.is_empty() || part == "." {
                continue;
            }
            if part == ".." {
                bail!("{archive_path} 里的条目 {raw} 含 `..`，拒绝解出一个会逃出目标目录的归档");
            }
            parts.push(part);
        }
        if parts.is_empty() {
            continue;
        }
        if let Some(ref prefix) = strip {
            if parts.first() == Some(&prefix.as_str()) {
                parts.remove(0);
            }
            if parts.is_empty() {
                continue;
            }
        }

        let relative: PathBuf = parts.iter().collect();
        // 逐段重建，顺带把"不许有盘符/根"这件事交给 Path 自己判断。
        if relative
            .components()
            .any(|one| !matches!(one, Component::Normal(_)))
        {
            bail!("{archive_path} 里的条目 {raw} 不是普通相对路径，拒绝解压");
        }
        let target = root.join(&relative);

        if entry.is_dir() {
            std::fs::create_dir_all(&target)
                .with_context(|| format!("creating {}", target.display()))?;
            continue;
        }

        if let Some(parent) = target.parent() {
            std::fs::create_dir_all(parent)
                .with_context(|| format!("creating {}", parent.display()))?;
        }
        // 兜底：就算上面全过，写之前再确认一次落点在 root 之内。
        if let Ok(resolved) = target
            .parent()
            .map(Path::to_path_buf)
            .unwrap_or_else(|| target.clone())
            .canonicalize()
        {
            if !resolved.starts_with(&root_abs) {
                bail!("{archive_path} 里的条目 {raw} 会写到 {dest_dir} 之外，拒绝解压");
            }
        }

        let mut out = File::create(&target)
            .with_context(|| format!("creating {}", target.display()))?;
        std::io::copy(&mut entry, &mut out)
            .with_context(|| format!("writing {}", target.display()))?;
        out.flush().ok();

        // 文件权限位（unix）：可执行位丢了，插件二进制就起不来。
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            if let Some(mode) = entry.unix_mode() {
                let _ = std::fs::set_permissions(&target, std::fs::Permissions::from_mode(mode));
            }
        }

        written.push(parts.join("/"));
    }

    written.sort();
    Ok(written)
}
