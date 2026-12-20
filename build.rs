// 编译期把内核（lua/）和界面（ui/dist/）打进二进制里。
//
// # 为什么要有这一步
//
// 程序一直是"一个 exe + 旁边两个目录"。拷一个 exe 到别的机器跑不起来，而那两个
// 目录丢了程序就废了 —— 这两种事都真的发生过。把文件编进来，"单个 exe 拷走就能
// 跑"才成立。
//
// # 它没有牺牲可替换性
//
// 运行时找内核的顺序是：`NGU_LUA` 环境变量 → exe 旁边的 `lua/` → 编进二进制的这份。
// 所以想改内核的人照样把 `lua/` 放在 exe 旁边（或者用环境变量指过去），改完立刻
// 生效、不用重编；而只想用的人只拿一个 exe。
//
// 界面走同一条顺序（exe 旁边的 `ui/dist/` 优先），所以包带的外观/插槽/面板不受影响
// —— 那些本来就从 home 里的包目录读。

use std::path::{Path, PathBuf};

fn collect(root: &Path, prefix: &str, out: &mut Vec<(String, PathBuf)>) {
    let entries = match std::fs::read_dir(root) {
        Ok(entries) => entries,
        Err(_) => return,
    };
    for entry in entries.flatten() {
        let path = entry.path();
        let name = entry.file_name().to_string_lossy().to_string();
        if name.starts_with('.') {
            continue;
        }
        if path.is_dir() {
            collect(&path, &format!("{prefix}{name}/"), out);
        } else {
            out.push((format!("{prefix}{name}"), path));
        }
    }
}

fn main() {
    let manifest = PathBuf::from(std::env::var("CARGO_MANIFEST_DIR").unwrap());
    let out_dir = PathBuf::from(std::env::var("OUT_DIR").unwrap());

    let mut files: Vec<(String, PathBuf)> = Vec::new();
    collect(&manifest.join("lua"), "lua/", &mut files);
    collect(&manifest.join("ui").join("dist"), "ui/dist/", &mut files);
    files.sort_by(|a, b| a.0.cmp(&b.0));

    // 只挑运行时真需要的那几类：源码、样式、页面。别把 .map 之类塞进来。
    let kept: Vec<&(String, PathBuf)> = files
        .iter()
        .filter(|(key, _)| {
            key.ends_with(".lua")
                || key.ends_with(".html")
                || key.ends_with(".css")
                || key.ends_with(".js")
                || key.ends_with(".json")
                || key.ends_with(".md")
                || key.ends_with(".txt")
                // KaTeX 的公式字体（woff2/woff/ttf）：不编进去的话，单个 exe 展开的界面
                // 里公式会掉回系统字体（根号、花体、括号全变形）。
                || key.ends_with(".woff2")
                || key.ends_with(".woff")
                || key.ends_with(".ttf")
                || key.ends_with(".otf")
        })
        .collect();

    let mut code = String::new();
    code.push_str("// 由 build.rs 生成，别手改。\n");
    code.push_str(&format!("// {} 个文件\n", kept.len()));
    code.push_str("pub static ASSETS: &[(&str, &[u8])] = &[\n");
    for (key, path) in &kept {
        // 变更检测：这些文件动了就要重编，否则二进制里还是旧内核。
        println!("cargo:rerun-if-changed={}", path.display());
        code.push_str(&format!(
            "    ({:?}, include_bytes!({:?})),\n",
            key,
            path.to_string_lossy().replace('\\', "/")
        ));
    }
    code.push_str("];\n");

    std::fs::write(out_dir.join("assets.rs"), code).unwrap();
    println!("cargo:rerun-if-changed={}", manifest.join("lua").display());
    println!("cargo:rerun-if-changed={}", manifest.join("ui").join("dist").display());
}
