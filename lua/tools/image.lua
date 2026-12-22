-- `read_image` 工具：把本机的图片读进对话给模型看。**默认开启**（在内置工具表里，不在包里）——
-- 没有它，Agent 面对一张截图只能猜。
--
-- # 自动压缩（默认开，两端同一套）
--
-- 原图直接内联代价大：请求体（DeepSeek 48 MiB 上限）与 token（一张图最多 1024 token）。
-- 超过阈值（默认 200 KB）先压成 JPEG：长边 ≤ 1568、质量 80。
--
-- 压缩在 Rust 那边（`host.image.compress_base64`，见 host/image.rs）——**Windows
-- 和 Linux 同一份代码**，不调 PowerShell 也不调 python3，二进制自带，哪端都不用装东西。
-- 压不动或者压完没变小 → 原样发送，并把原因写在返回文字里（不假装压过）。
--
-- # 三种图片引用
--
-- 数据 URL（本工具）是最通用的一种；DeepSeek 还收等价的 file_data 文件块，见
-- llm/wire.lua 的 image_part。（本工具给的是 data URL，四家协议都认。）

local M = {}

local function trim(text)
  return (tostring(text or ""):gsub("^%s+", ""):gsub("%s+$", ""))
end

local function setting(key, default)
  local store = package.loaded["settings"]
  if type(store) == "table" and type(store.read) == "function" then
    local ok, value = pcall(store.read, key)
    if ok and value ~= nil and value ~= "" then return value end
  end
  return default
end

-- 从 base64 前缀认格式（不解码）：PNG / JPEG / GIF / WebP。
local MIME = {
  { "iVBORw0KGgo", "image/png" },
  { "/9j/", "image/jpeg" },
  { "R0lGOD", "image/gif" },
  { "UklGR", "image/webp" },
}

local function mime_of(b64)
  for _, row in ipairs(MIME) do
    if b64:sub(1, #row[1]) == row[1] then return row[2] end
  end
end

--- 读一张图片，返回 { text, images = { { url = dataURL, detail? } } }。
---
--- 参数：`{ path, detail }`；detail 同 OpenAI/DeepSeek：low（省 token）| high | original | auto。
--- 失败返回 `{ ok = false, text = 为什么 }`：注册表把纯字符串当成成功（`registry.lua`
--- 的 shape），于是"文件不存在"会以 ok=true 的样子回给模型 —— 它以为图已经在眼前了。
function M.read_image(args)
  args = type(args) == "table" and args or {}
  local path = trim(args.path or args.file)
  if path == "" then
    return { ok = false, text = "read_image: 要给 path：本机图片路径（PNG / JPEG / GIF / WebP）" }
  end
  if not host.fs.exists(path) then
    return { ok = false, text = ("read_image: %s 不存在"):format(path) }
  end
  -- 目录在宿主那边只回一句 `拒绝访问。 (os error 5)`，模型会以为是权限问题；
  -- 和 read/write 一样：`host.fs.list` 能列出条目就是目录（宿主没有 is_dir）。
  if type(host.fs.list) == "function" then
    local listed, entries = pcall(host.fs.list, path)
    if listed and type(entries) == "table" then
      return { ok = false, text = ("read_image: %s 是一个目录，不是图片文件。要读图请给它具体那个图片文件的路径。"):format(path) }
    end
  end

  local good, b64, read_err = pcall(host.fs.read_base64, path)
  if not good then
    return { ok = false, text = ("read_image: 抛错：%s"):format(tostring(b64)) }
  end
  if type(b64) ~= "string" or b64 == "" then
    return { ok = false, text = ("read_image: 读不了 %s：%s"):format(path, tostring(read_err)) }
  end

  local bytes = math.floor(#b64 * 3 / 4)
  local mime = mime_of(b64)
  local note = ""
  if not mime then
    -- 认不出魔数时仍然按 PNG 发（以前就是这样，可能是个改过名的合法图，
    -- 硬拒会把一条能走的路堵死），但要把这件事写在返回文字里 —— 端点那边
    -- 若因此 400，至少还有一条线索能对上号。
    mime = "image/png"
    note = "认不出文件魔数（不是 PNG/JPEG/GIF/WebP 的开头），先按 image/png 发"
  end

  -- 自动压缩：超过阈值就压（host.image 是同一个二进制、同一份实现）。
  local auto = setting("image_auto_compress", true)
  local threshold = tonumber(setting("image_compress_over_kb", 200)) or 200
  local max_side = tonumber(setting("image_max_side", 1568)) or 1568
  local quality = tonumber(setting("image_jpeg_quality", 80)) or 80

  if auto ~= false and bytes > threshold * 1024 then
    if type(host.image) ~= "table" or type(host.image.compress_base64) ~= "function" then
      note = "这个二进制没有 host.image，原图发送"
    else
      local kgood, done, why = pcall(host.image.compress_base64, {
        path = path,
        max_side = math.floor(max_side),
        quality = math.floor(quality),
      })
      if not kgood then
        note = ("自动压缩抛错（%s），用原图"):format(tostring(done):sub(1, 120))
      elseif type(done) ~= "table" or type(done.data) ~= "string" then
        note = ("自动压缩失败（%s），用原图"):format(tostring(why or "未知"))
      elseif (done.bytes or 0) >= bytes then
        note = ("压了但没变小（%d B），用原图"):format(done.bytes or 0)
      else
        note = ("已自动压缩 %dx%d → %dx%d，%d B → %d B，JPEG q%d"):format(
          done.from_w or 0, done.from_h or 0, done.to_w or 0, done.to_h or 0,
          bytes, done.bytes, math.floor(quality))
        b64, mime, bytes = done.data, "image/jpeg", done.bytes
      end
    end
  end

  local detail = trim(args.detail)
  local image = { url = ("data:%s;base64,%s"):format(mime, b64) }
  if detail ~= "" then image.detail = detail end

  local text = ("已读入图片 %s（%s，约 %d 字节）"):format(path, mime, bytes)
  if note ~= "" then text = text .. "；" .. note end
  text = text .. "。图片随这次结果附在对话里，你可以直接看。"
  return { text = text, images = { image }, ok = true }
end

return M
