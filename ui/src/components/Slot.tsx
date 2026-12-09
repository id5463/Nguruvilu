import { useEffect, useRef } from 'react';
import type { CSSProperties } from 'react';
import { mountInto } from '../services/slots';

/**
 * 一个具名插槽。
 *
 * 壳只保证"这块地方存在，并且会在需要的时候被清干净"。里面放什么由 `slots.register`
 * 的包决定 —— 这也是这个前端唯一需要的扩展点：想改侧栏底部就挂 `sidebar.footer`，
 * 想换右栏就挂 `panel`，都不用动这个文件。
 *
 * `data-slot` 属性是给包自己的 CSS 用的定位锚，也是排错时唯一需要的线索。
 */
export function Slot({ name, style, className }: {
  name: string;
  style?: CSSProperties;
  className?: string;
}) {
  const ref = useRef<HTMLDivElement | null>(null);

  useEffect(() => {
    const host = ref.current;
    if (host === null) return undefined;
    // 挂载即注册容器；包里后到的注册会在 `mountInto` 里被补挂上。
    return mountInto(name, host);
  }, [name]);

  return <div ref={ref} data-slot={name} className={className} style={style} />;
}

export default Slot;
