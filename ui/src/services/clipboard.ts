/**
 * 复制到剪贴板。
 *
 * `navigator.clipboard` 只在**安全上下文**（https 或 localhost）里可用。用户通过
 * `http://111.229.224.168:8088` 访问时它根本不存在，点了复制毫无反应 —— 看起来
 * 就像"复制功能坏了"。所以这里退回到 `execCommand('copy')`：它虽然旧，但在
 * http 下能工作，而"复制"这件事没有别的替代品。
 */
export async function copyText(text: string): Promise<boolean> {
  // 先走现代接口；不可用或抛错就退回去
  const api = navigator.clipboard;
  if (api && typeof api.writeText === 'function' && window.isSecureContext !== false) {
    try {
      await api.writeText(text);
      return true;
    } catch {
      /* 掉到下面的兜底 */
    }
  }

  // 兜底：临时 textarea + execCommand。必须真的插进文档、选中、再删。
  try {
    const area = document.createElement('textarea');
    area.value = text;
    // 放到视口外，避免页面跳动；readonly 让移动端不弹键盘。
    area.setAttribute('readonly', '');
    area.style.cssText = 'position:fixed;top:-1000px;left:-1000px;opacity:0;';
    document.body.appendChild(area);
    area.select();
    area.setSelectionRange(0, text.length);
    const ok = document.execCommand('copy');
    document.body.removeChild(area);
    return ok;
  } catch {
    return false;
  }
}
