import { useEffect, useRef } from 'react';
import type { CSSProperties } from 'react';
import { mountInto } from '../services/slots';
import type { SlotContext } from '../services/slots';

/**
 * 一个具名插槽。
 *
 * 壳只保证"这块地方存在，并且会在需要的时候被清干净"。里面放什么由 `slots.register`
 * 的包决定 —— 这也是这个前端唯一需要的扩展点：想改侧栏底部就挂 `sidebar.footer`，
 * 想换右栏就挂 `panel`，都不用动这个文件。
 *
 * `data-slot` 属性是给包自己的 CSS 用的定位锚，也是排错时唯一需要的线索。
 */
export function Slot({ name, style, className, ctx, only }: {
  name: string;
  style?: CSSProperties;
  className?: string;
  /** 消息级插槽把"这条消息"交给包；容器换了内容就重挂一次。 */
  ctx?: SlotContext;
  /** 只放第几条（从 0 起）。设置页给包开分区时用：一个分区一个容器。 */
  only?: number;
}) {
  const ref = useRef<HTMLDivElement | null>(null);

  // 上下文里参与判断的只有消息 id：文本在流式期间每 20ms 变一次，为它重挂
  // 插件会把用户正在点的东西反复拆掉。
  const key = `${ctx?.message?.id ?? ''}|${typeof only === 'number' ? only : 'all'}`;

  useEffect(() => {
    const host = ref.current;
    if (host === null) return undefined;
    // 挂载即注册容器；包里后到的注册会在 `mountInto` 里被补挂上。
    return mountInto(name, host, ctx, only);
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [name, key]);

  return <div ref={ref} data-slot={name} className={className} style={style} />;
}

export default Slot;
