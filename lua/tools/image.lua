-- `read_image` 工具：把本机的图片读进对话给模型看。**默认开启**（在内置工具表里，不在包里）——
-- 没有它，Agent 面对一张截图只能猜。
--
-- # 自动压缩（默认开）
--
-- 原图直接内联代价大：请求体（DeepSeek 48 MiB 上限）与 token（一张图最多 1024 token）。
-- 所以超过阈值（默认 200 KB）先压一遍，压到长边 ≤ 1568、JPEG q80：
--   Windows   PowerShell + System.Drawing（系统自带）
--   Linux     python3 + Pillow（服务器上已装 10.2）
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

-- 从 base64 前缀认格式（不用解码）：PNG / JPEG / GIF / WebP。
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

local function ps_quote(text)
  return "'" .. tostring(text):gsub("'", "''") .. "'"
end

-- PowerShell + System.Drawing：载入 → 等比缩到长边 ≤ max_side → JPEG q=quality。
local function shrink_windows(src, dst, max_side, quality)
  local script = table.concat({
    'Add-Type -AssemblyName System.Drawing;',
    '$src = [System.Drawing.Image]::FromFile(' .. ps_quote(src) .. ');',
    'try {',
    '$w = $src.Width; $h = $src.Height;',
    '$scale = [Math]::Min(1.0, ' .. tostring(max_side) .. ' / [Math]::Max($w, $h));',
    '$nw = [int][Math]::Max(1, $w * $scale); $nh = [int][Math]::Max(1, $h * $scale);',
    '$bmp = New-Object System.Drawing.Bitmap($nw, $nh);',
    '$g = [System.Drawing.Graphics]::FromImage($bmp);',
    '$g.InterpolationMode = [System.Drawing.Drawing2D.InterpolationMode]::HighQualityBicubic;',
    '$g.DrawImage($src, 0, 0, $nw, $nh);',
    '$codec = [System.Drawing.Imaging.ImageCodecInfo]::GetImageEncoders() | Where-Object { $_.MimeType -eq "image/jpeg" };',
    '$params = New-Object System.Drawing.Imaging.EncoderParameters(1);',
    '$params.Param[0] = New-Object System.Drawing.Imaging.EncoderParameter([System.Drawing.Imaging.Encoder]::Quality, [long]' .. tostring(quality) .. ');',
    '$bmp.Save(' .. ps_quote(dst) .. ', $codec, $params);',
    '$g.Dispose(); $bmp.Dispose();',
    '} finally { $src.Dispose() }',
  }, ' ')
  return host.proc.run {
    exe = "powershell",
    args = { "-NoProfile", "-NonInteractive", "-Command", script },
    timeout = 60,
  }
end

-- Linux：python3 + Pillow。
local function shrink_posix(src, dst, max_side, quality)
  local code = table.concat({
    "import sys",
    "from PIL import Image",
    "src, dst, side, q = sys.argv[1], sys.argv[2], int(sys.argv[3]), int(sys.argv[4])",
    "im = Image.open(src)",
    "if im.mode not in ('RGB', 'L'):",
    "    im = im.convert('RGB')",
    "im.thumbnail((side, side), Image.LANCZOS)",
    "im.save(dst, 'JPEG', quality=q, optimize=True)",
  }, "\n")
  return host.proc.run {
    exe = "python3",
    args = { "-c", code, src, dst, tostring(max_side), tostring(quality) },
    timeout = 60,
  }
end

--- 读一张图片，返回 { text, images = { { url = dataURL, detail? } } }。
---
--- 参数：`{ path, detail }`；detail 同 OpenAI/DeepSeek：low（省 token）| high | original | auto。
function M.read_image(args)
  args = type(args) == "table" and args or {}
  local path = trim(args.path or args.file)
  if path == "" then
    return "要给 path：本机图片路径（PNG / JPEG / GIF / WebP）"
  end
  if not host.fs.exists(path) then
    return ("%s 不存在"):format(path)
  end

  local good, b64, read_err = pcall(host.fs.read_base64, path)
  if not good then
    return ("read_image: 抛错：%s"):format(tostring(b64))
  end
  if type(b64) ~= "string" or b64 == "" then
    return ("read_image: 读不了 %s：%s"):format(path, tostring(read_err))
  end

  local bytes = math.floor(#b64 * 3 / 4)
  local mime = mime_of(b64) or "image/png"
  local note = ""

  -- 自动压缩：超过阈值就压。设置在 settings.json 的 image_* 几个键里。
  local auto = setting("image_auto_compress", true)
  local threshold = tonumber(setting("image_compress_over_kb", 200)) or 200
  local max_side = tonumber(setting("image_max_side", 1568)) or 1568
  local quality = tonumber(setting("image_jpeg_quality", 80)) or 80

  if auto ~= false and bytes > threshold * 1024 then
    local home = host.home or "."
    local tmpdir = home .. "/tmp"
    if type(host.fs.mkdirp) == "function" then pcall(host.fs.mkdirp, tmpdir) end
    local dst = ("%s/img-%d-%d.jpg"):format(tmpdir, os.time(), math.random(1000, 9999))
    local result, run_err
    if host.os == "windows" then
      result, run_err = shrink_windows(path, dst, max_side, quality)
    else
      result, run_err = shrink_posix(path, dst, max_side, quality)
    end
    local code = type(result) == "table" and result.code or nil
    local why = nil
    if type(result) ~= "table" then
      why = tostring(run_err)
    elseif code ~= 0 then
      local stderr = type(result.stderr) == "table" and table.concat(result.stderr, " ") or ""
      why = ("退出码 %s：%s"):format(tostring(code), stderr)
    end
    if why == nil and host.fs.exists(dst) then
      local g2, b64b = pcall(host.fs.read_base64, dst)
      if g2 and type(b64b) == "string" and b64b ~= "" then
        local shrunk = math.floor(#b64b * 3 / 4)
        if shrunk < bytes then
          b64, mime, bytes = b64b, "image/jpeg", shrunk
          note = ("已自动压缩到长边 %d / JPEG q%d"):format(max_side, quality)
        else
          note = ("压了但没变小（%d B），用原图"):format(shrunk)
        end
      else
        note = "压出来的文件读不到，用原图"
      end
      pcall(host.fs.remove, dst)
    elseif why ~= nil then
      note = ("自动压缩失败（%s），用原图"):format(why:sub(1, 160))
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
