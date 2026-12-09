# UI 任务总则（每个前端子代理必读）

## 项目

`I:\nguruvilu-v2\ui` —— Nguruvilu 的界面。内核在 `I:\nguruvilu-v2\lua`，已完成并能跑对话。

## 技术栈（定死，不许换）

- **Vite + TypeScript + React 18**
- 原生 CSS Modules（不用 Tailwind，不引第三方 UI 库）
- 不用状态管理库（React 自带够用）

## 目录

```
ui/
  index.html
  package.json
  vite.config.ts
  tsconfig.json
  src/
    main.tsx
    app/          布局与主题
    components/   组件，一个功能一个文件
    services/     SSE、会话、设置
    types.ts      和内核共享的类型
```

## 与内核的接口（唯一）

**SSE，一行一个 JSON 事件**，形状和 `docs/契约.md` 第四节一致：

```json
{"ev":"text","session":"...","delta":"你好"}
{"ev":"tool.start","session":"...","name":"bash","args":{...},"id":"call_1"}
{"ev":"tool.end","session":"...","name":"bash","id":"call_1","ok":true,"body":"...","ms":123}
{"ev":"usage","session":"...","in":51,"out":3,"cached":0}
{"ev":"turn.end","session":"...","steps":3,"tool_calls":2}
{"ev":"error","session":"...","message":"..."}
```

**发消息**：`POST /api/prompt`，body `{"text": "...", "session": "..."}`。

## 代码规则

- **一个功能一个文件**，代码 ≤ 200 行（不含注释）
- **不写测试**
- 注释只在"为什么"不显然时写一句
- 组件只接收 props、返回 JSX，不发请求（请求在 `services/`）
- 类型定义在 `src/types.ts`，不许各文件自己重复定义

## 交付

`docs/done-ui-<名字>.md` 三行：行数 / 验证 / 没做。
