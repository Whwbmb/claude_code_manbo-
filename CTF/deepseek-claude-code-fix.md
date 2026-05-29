# 让 Claude Code 跑在 DeepSeek 上：从 `messages[1].role: system` 400 到完整方案

> 把 Claude Code 的 `ANTHROPIC_BASE_URL` 指向 DeepSeek 的 `/anthropic` 兼容端点后，多轮对话报 `400 ... messages[1].role: unknown variant 'system'`。本文记录完整排查、根因，以及三套可切换的解决方案（含一个零延迟流式代理）。

---

## TL;DR

- **现象**：Claude Code 指向 `https://api.deepseek.com/anthropic` 后，报 `400 Failed to deserialize the JSON body into the target type: messages[1].role: unknown variant 'system'`。
- **根因**：Claude Code 会把「辅助上下文」（SessionStart hook 输出、内置 skills 列表等）当成 `role:"system"` 的消息塞进 `messages[]`。DeepSeek 的兼容端点只接受 `user`/`assistant`，于是 400。**触发条件是模型开了 adaptive thinking 或模型名 CC 不认识**——只有 `claude-opus-4-1-20250805` 这种「已知、且非自适应思考」的 opus 名会把上下文合并进顶层 `system` 字段，从而绕开。
- **三套方案**：
  1. `claude` —— 原生 Anthropic。
  2. `deepseek` —— 直连，模型名用 `claude-opus-4-1-20250805`（DeepSeek 映射为 `deepseek-v4-pro`），**无思考、最快、零依赖**。
  3. `deepseek-proxy` —— 经本地极简代理改写请求，模型名可直接写 `deepseek-v4-pro`，**保留 CC 自适应思考**，代理本身零额外延迟。

---

## 一、问题现象

DeepSeek 提供了一个 Anthropic 兼容端点 `/anthropic`，理论上只要：

```jsonc
// settings.json
{
  "env": {
    "ANTHROPIC_BASE_URL": "https://api.deepseek.com/anthropic",
    "ANTHROPIC_AUTH_TOKEN": "sk-************",
    "ANTHROPIC_DEFAULT_OPUS_MODEL": "deepseek-v4-pro"
  },
  "model": "opus"
}
```

就能让 Claude Code 用上 DeepSeek。但第一轮或第二轮就崩：

```
API Error: 400 Failed to deserialize the JSON body into the target type:
messages[1].role: unknown variant `system`, expected `user` or `assistant`
at line 1 column 1288
```

关键信息：`messages[1].role` 是 `system`。Anthropic API 里系统提示走顶层 `system` 字段，**不该**出现在 `messages[]` 里。

---

## 二、排查过程

直接看 Claude Code 发出去的请求体最快。做法是在中间挂一个**透传日志代理**，并用无头模式 `claude -p` 触发请求；为避免本机已登录的 OAuth 凭据覆盖掉 `ANTHROPIC_BASE_URL`，用一个干净的 `CLAUDE_CONFIG_DIR`。

抓到的真实请求体（节选）：

```jsonc
{
  "system": [ /* 顶层系统提示，正常 */ ],
  "thinking": { "type": "adaptive" },
  "messages": [
    { "role": "user",   "content": "..." },
    { "role": "system", "content": "SessionStart:startup hook success: CAVEMAN MODE ACTIVE ..." },  // ← 罪魁
    { "role": "assistant", "content": "..." },
    { "role": "user",   "content": "..." }
  ]
}
```

**`messages[1]` 是一条 `role:"system"` 的消息**，内容是 SessionStart hook 的 stdout。继续测试发现，把插件全关掉后，`messages[1]` 变成了 **Claude Code 内置的 "The following skills are available..." 列表**——同样是 `role:"system"`。

也就是说：**Claude Code 把多种动态注入内容（hook 输出、skills 列表、system-reminder）序列化成了 `messages[]` 里的 system 角色消息**，而不是合并进顶层 `system` 字段。真 Anthropic 端点能容忍，DeepSeek 不能。

### 关键变量：是什么决定「合并」还是「拆分」？

逐项 bisect，固定其他变量只改一项，观察请求体里 `system` 字段大小与 `role:system` 是否出现：

| 模型名（opus 槽） | CC 发 `thinking`？ | `messages[]` 里有 `role:system`？ | 结果 |
|---|---|---|---|
| `claude-sonnet-4-5` | 否 | 否（全部合并进顶层 system） | ✅ 200 |
| `claude-opus-4-1-20250805` | 否 | 否（合并） | ✅ 200 |
| `claude-opus-4-8` | 是（adaptive） | 是 | ❌ 400 |
| `deepseek-v4-pro`（CC 不认识） | 是（默认按 opus 开） | 是 | ❌ 400 |

结论：

- **开了 adaptive thinking** 时，CC 为了配合思考/缓存，把动态上下文拆成独立 `role:system` 消息。
- **模型名 CC 不认识** 时（如 `deepseek-v4-pro`），CC 走保守路径，同样拆成 `role:system`，并且**默认按 opus 开 adaptive thinking**。
- 唯一例外：`claude-opus-4-1-20250805`——CC 认识它、且知道它不用自适应思考，于是合并进顶层 `system`，不产生 `role:system`。

试过的关闭思考的环境变量（`MAX_THINKING_TOKENS=0`、`DISABLE_PROMPT_CACHING=1`、`DISABLE_INTERLEAVED_THINKING=1`）**都无法**去掉 `claude-opus-4-8` 的 `thinking:{type:"adaptive"}`。所以纯配置改不动请求结构。

---

## 三、DeepSeek 的模型名映射规律

DeepSeek 的 `/anthropic` 是为「让 Anthropic SDK / Claude Code 改个 base_url 就能用」而做的兼容层，所以服务端内置了 Anthropic 模型名 → DeepSeek 模型的翻译表：

| 发出的模型名 | DeepSeek 实际后端 |
|---|---|
| `claude-opus-4-1-20250805` / `claude-opus-4-8` / `claude-opus-4-*` | **deepseek-v4-pro** |
| `claude-3-opus-*` / `claude-sonnet-*` / `claude-haiku-*` | deepseek-v4-flash |
| `deepseek-v4-pro` / `deepseek-v4-flash`（原生名） | 直通 |
| `opus` / `gpt-4o` / 乱写的名字 | ❌ 报错：`supported API model names are deepseek-v4-pro or deepseek-v4-flash` |

> 注意：**模型自报身份不可信**。模型说自己是 `claude-opus-4-1` 只是复述被喂进去的 system prompt。判断真实模型看 **响应 JSON 的 `model` 字段** 和 **DeepSeek 后台计费**。

---

## 四、三套方案

| 模式 | 命令 | 模型 | CC 思考 | 代理 | 速度 |
|---|---|---|---|---|---|
| Claude | `switch-model.sh claude` | Anthropic 原生 | ✅ | 否 | — |
| DeepSeek 直连 | `switch-model.sh deepseek` | `claude-opus-4-1` → v4-pro | ❌ 关 | 否 | **最快** |
| DeepSeek 代理 | `switch-model.sh deepseek-proxy` | `deepseek-v4-pro` | ✅ 开 | 是 | 慢（思考耗时） |

- **要快、零依赖** → `deepseek`（模型名用 `claude-opus-4-1-20250805` 这个「幌子」绕过拆分，DeepSeek 照样跑 v4-pro，只是不带 CC 思考）。
- **要完整体验（含 adaptive thinking）** → `deepseek-proxy`（用代理改写请求修掉 `role:system`，模型名可直接写真名 `deepseek-v4-pro`）。

---

## 五、代理实现

只改**请求**（把非 user/assistant 的消息折进顶层 `system`、合并连续同角色），**响应原样流式透传**（不解析 SSE），用 keep-alive 复用到 DeepSeek 的连接——所以几乎零额外延迟。

`~/.claude/deepseek-proxy.mjs`：

```js
#!/usr/bin/env node
import http from 'node:http';
import https from 'node:https';

const PORT = Number(process.env.PORT || 8787);
const HOST = process.env.HOST || '127.0.0.1';
const UPSTREAM_HOST = 'api.deepseek.com';
const UPSTREAM_BASE = '/anthropic';
const agent = new https.Agent({ keepAlive: true, maxSockets: 16 });

function textOf(content) {
  if (typeof content === 'string') return content;
  if (Array.isArray(content)) return content.filter(b => b && typeof b.text === 'string').map(b => b.text).join('\n');
  return '';
}
const asBlocks = c => Array.isArray(c) ? c : typeof c === 'string' ? [{ type: 'text', text: c }] : [];

function sanitize(body) {
  if (!body || !Array.isArray(body.messages)) return body;
  const sysExtra = [], kept = [];
  for (const m of body.messages) {
    if (!m || typeof m !== 'object') continue;
    if (m.role !== 'user' && m.role !== 'assistant') {
      const t = textOf(m.content); if (t.trim()) sysExtra.push(t); continue;
    }
    kept.push(m);
  }
  if (sysExtra.length) {
    const extra = sysExtra.join('\n\n');
    if (Array.isArray(body.system)) body.system = [...body.system, { type: 'text', text: extra }];
    else if (typeof body.system === 'string') body.system = body.system + '\n\n' + extra;
    else body.system = extra;
  }
  while (kept.length && kept[0].role === 'assistant') kept.shift();
  const merged = [];
  for (const m of kept) {
    const last = merged[merged.length - 1];
    if (last && last.role === m.role) last.content = [...asBlocks(last.content), ...asBlocks(m.content)];
    else merged.push(m);
  }
  body.messages = merged;
  return body;
}

http.createServer((req, res) => {
  const chunks = [];
  req.on('data', c => chunks.push(c));
  req.on('end', () => {
    const raw = Buffer.concat(chunks);
    let out = raw;
    if (req.method === 'POST' && raw.length) {
      try { out = Buffer.from(JSON.stringify(sanitize(JSON.parse(raw.toString('utf8')))), 'utf8'); } catch {}
    }
    let path = req.url || '/';
    if (path.startsWith(UPSTREAM_BASE)) path = path.slice(UPSTREAM_BASE.length);
    if (!path.startsWith('/')) path = '/' + path;
    const headers = { ...req.headers, host: UPSTREAM_HOST };
    headers['content-length'] = Buffer.byteLength(out);
    delete headers['accept-encoding'];
    const up = https.request(
      { host: UPSTREAM_HOST, port: 443, method: req.method, path: UPSTREAM_BASE + path, headers, agent },
      ur => { res.writeHead(ur.statusCode || 502, ur.headers); ur.pipe(res); }
    );
    up.on('error', e => { if (!res.headersSent) res.writeHead(502); res.end(JSON.stringify({ error: { message: e.message } })); });
    up.end(out);
  });
}).listen(PORT, HOST, () => console.error(`deepseek-proxy on http://${HOST}:${PORT}`));
```

---

## 六、切换脚本

`~/.claude/switch-model.sh` 维护三份 profile（`settings.claude.json` / `settings.deepseek.json` / `settings.proxy.json`），切换时拷贝到 `settings.json`，**切换后必须重启 Claude Code**（配置仅在启动时加载）：

```bash
~/.claude/switch-model.sh claude           # Anthropic 原生
~/.claude/switch-model.sh deepseek         # 直连, claude-opus-4-1 → v4-pro, 无思考, 快
~/.claude/switch-model.sh deepseek-proxy   # 代理, deepseek-v4-pro + 思考 (简写 dsp)
~/.claude/switch-model.sh status           # 查看当前
```

`deepseek-proxy` 模式会自动后台拉起代理（幂等：已在跑就复用），再换配置。

三份 profile 的模型名关键差异：

```jsonc
// settings.deepseek.json（直连，无代理）
"ANTHROPIC_DEFAULT_OPUS_MODEL": "claude-opus-4-1-20250805"  // 唯一能直连绕过 role:system 的名字

// settings.proxy.json（经代理）
"ANTHROPIC_BASE_URL": "http://127.0.0.1:8787",
"ANTHROPIC_DEFAULT_OPUS_MODEL": "deepseek-v4-pro"           // 真名, 代理负责修 role:system
```

---

## 七、已知局限

DeepSeek 兼容层不是 100% Anthropic，以下功能缺失或降级：

- **提示缓存**：`cache_control` 被忽略（usage 的 cache 字段恒 0），长会话每轮重发全文 → 更慢更贵。
- **扩展思考的精细控制**：`deepseek` 模式无思考；`deepseek-proxy` 模式思考可用，但 `effortLevel`/budget 是否真正改变 DeepSeek 思考深度无法保证。
- **底层是 deepseek-v4-pro，不是 Claude**：能力、指令遵循、多步 agent 稳定性按 DeepSeek 走。
- **Anthropic 服务端工具**（web_search、computer-use、Files API、citations、PDF）不存在。
- 本地工具（Bash/Read/Edit/Grep）、git、脚本执行等 **不受影响**。

---

## 附：验证清单与命令

见同目录测试脚本说明，或下文「测试命令」。
