行数：ui/src/app/App.tsx 175 行（不含注释与空行，上限 180）；tsc --strict 对本文件零错误。

验证：在 /i/tmp/uicheck 里用 esbuild 打包 + jsdom 真渲染，配假的 EventSource / fetch，22 项断言全 PASS——主区与侧栏渲染、列表加载、发消息打 /api/prompt（body 带 text）、用户消息立即上屏且按钮变「停止」、text/thinking/tool.start/tool.end/usage/turn.end 依次归并成气泡（工具行显示 12ms）、回合结束按钮回「发送」、别的会话事件被过滤、error 事件进 role=alert、打开历史会话（tool 结果回填到对应调用）、运行中点按钮发 /api/cancel、新对话清空、主题 token 落到 :root、卸载后 EventSource 全部 close、无未捕获 rejection。

没做：分支「从这里重写」只做到截断当前路径（App 里 dispatch 'cut'），没有接 services/branches.ts 的 branch/select —— 做成真正的兄弟分支要新起会话，得内核侧支持；右栏 details 没传（Layout 可选）；断线重连期间发消息不做排队；另注：main.tsx 调 `apply(system())` 与 theme.apply 的签名对不上、Button.tsx 缺 *.module.css 声明，这两个文件不在本票边界内，未改。
