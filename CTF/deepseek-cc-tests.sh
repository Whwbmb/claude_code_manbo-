#!/usr/bin/env bash
# ============================================================================
#  DeepSeek + Claude Code 方案验证测试集（适合逐段复制到终端截图）
#
#  用法：先导出 key（截图时不会暴露明文）：
#      export DEEPSEEK_KEY=sk-你的key
#  然后逐段复制运行。需要 python3、curl、node。
# ============================================================================

BASE=https://api.deepseek.com/anthropic
H=(-H "content-type: application/json" -H "x-api-key: $DEEPSEEK_KEY" -H "anthropic-version: 2023-06-01")


# ── 测试 1：复现 BUG —— messages[] 里的 role:system 被拒 ─────────────────────
echo "### T1 复现 400：messages[1].role = system ###"
curl -s -w '\nHTTP %{http_code}\n' "$BASE/v1/messages" "${H[@]}" -d '{
  "model":"deepseek-v4-pro","max_tokens":32,
  "messages":[
    {"role":"user","content":"hi"},
    {"role":"system","content":"SessionStart:startup hook success: CAVEMAN MODE ACTIVE"},
    {"role":"assistant","content":"ok"},
    {"role":"user","content":"2+2?"}
  ]}'
# 期望：HTTP 400  unknown variant `system`


# ── 测试 2：对照基线 —— system 放顶层字段就正常 ──────────────────────────────
echo "### T2 基线 200：system 在顶层字段 ###"
curl -s -w '\nHTTP %{http_code}\n' "$BASE/v1/messages" "${H[@]}" -d '{
  "model":"deepseek-v4-pro","max_tokens":16,
  "system":"You are terse.",
  "messages":[{"role":"user","content":"say hi in one word"}]}'
# 期望：HTTP 200


# ── 测试 3：模型名 → DeepSeek 后端 映射规律 ─────────────────────────────────
echo "### T3 模型名映射（响应里的 model 字段才是真后端）###"
for M in claude-opus-4-8 claude-opus-4-1-20250805 claude-sonnet-4-5 claude-3-opus-20240229 deepseek-v4-pro gpt-4o; do
  printf "  %-28s -> " "$M"
  curl -s "$BASE/v1/messages" "${H[@]}" \
    -d "{\"model\":\"$M\",\"max_tokens\":4,\"messages\":[{\"role\":\"user\",\"content\":\"hi\"}]}" \
    | python3 -c 'import sys,json;d=json.load(sys.stdin);print(d.get("model") or "ERR: "+d.get("error",{}).get("message","")[:50])'
done
# 期望：claude-opus-4-* -> deepseek-v4-pro；sonnet/3-opus -> v4-flash；gpt-4o -> 报错


# ── 测试 4：DeepSeek 接受 thinking 字段 ────────────────────────────────────
echo "### T4 thinking:adaptive 被接受 ###"
curl -s -w '\nHTTP %{http_code}\n' "$BASE/v1/messages" "${H[@]}" -d '{
  "model":"deepseek-v4-pro","max_tokens":64,
  "thinking":{"type":"adaptive"},
  "messages":[{"role":"user","content":"2+2?"}]}' \
  | python3 -c 'import sys,json
s=sys.stdin.read()
try:
    d=json.loads(s.rsplit("\n",2)[0]); print("  内容块:",[b.get("type") for b in d.get("content",[])])
except Exception: print(s)'
# 期望：HTTP 200，内容块含 thinking


# ── 测试 5：代理修复 role:system（核心）────────────────────────────────────
echo "### T5 起代理 + 发 role:system+thinking -> 200 ###"
node ~/.claude/deepseek-proxy.mjs >/tmp/dsproxy.log 2>&1 &
PROXY_PID=$!
sleep 1
curl -s -w '\nHTTP %{http_code}\n' http://127.0.0.1:8787/v1/messages "${H[@]}" -d '{
  "model":"deepseek-v4-pro","max_tokens":64,
  "thinking":{"type":"adaptive"},
  "system":[{"type":"text","text":"base prompt"}],
  "messages":[
    {"role":"user","content":"hi"},
    {"role":"system","content":"SessionStart CAVEMAN"},
    {"role":"assistant","content":"ok"},
    {"role":"user","content":"2+2?"}
  ]}' \
  | python3 -c 'import sys,json
s=sys.stdin.read()
try:
    d=json.loads(s.rsplit("\n",2)[0])
    print("  后端 model:",d.get("model"),"| 内容块:",[b.get("type") for b in d.get("content",[])])
except Exception: print(s)'
# 期望：HTTP 200，后端 deepseek-v4-pro，内容块含 thinking（同样请求直连会 400，见 T1）


# ── 测试 6：代理零额外延迟 + 流式不缓冲 ─────────────────────────────────────
echo "### T6 首字节时间对比 直连 vs 代理 ###"
BODY='{"model":"deepseek-v4-pro","max_tokens":160,"stream":true,"messages":[{"role":"user","content":"count slowly 1 to 8"}]}'
printf "  直连: "; curl -s -N -o /dev/null -w 'TTFB=%{time_starttransfer}s  total=%{time_total}s\n' "$BASE/v1/messages" "${H[@]}" -d "$BODY"
printf "  代理: "; curl -s -N -o /dev/null -w 'TTFB=%{time_starttransfer}s  total=%{time_total}s\n' http://127.0.0.1:8787/v1/messages "${H[@]}" -d "$BODY"
printf "  代理流式 SSE 事件数: "; curl -s -N http://127.0.0.1:8787/v1/messages "${H[@]}" -d "$BODY" | grep -c 'event:'
# 期望：两者 TTFB 接近（代理几乎不增延迟）；SSE 事件数远大于 1（说明分块流式，未缓冲）
kill $PROXY_PID 2>/dev/null   # 测完关掉测试用代理


# ── 测试 7：切换脚本三模式 ──────────────────────────────────────────────────
echo "### T7 切换脚本状态 ###"
~/.claude/switch-model.sh status
echo "  可用：claude | deepseek | deepseek-proxy | status"
# 注意：真正切换会改写 settings.json，需重启 Claude Code 生效


# ── 测试 8（进阶）：抓 Claude Code 真实请求体，证明 role:system 来源 ─────────
# 说明：启一个透传日志代理，再用干净 CLAUDE_CONFIG_DIR + 无头 claude 触发一次请求，
#       打印每条请求的 message 角色序列。能看到 messages[1] 是 system（hook/skills）。
echo "### T8 进阶：抓真实 CC 请求体（手动跑，约 1 分钟）###"
cat <<'GUIDE'
  # 终端A：起日志透传（打印角色序列，转发到 DeepSeek）
  node -e '
   const http=require("http"),https=require("https");
   http.createServer((q,r)=>{const c=[];q.on("data",x=>c.push(x));q.on("end",()=>{
     const raw=Buffer.concat(c);
     try{const b=JSON.parse(raw.toString());
       console.error("roles =", (b.messages||[]).map((m,i)=>i+":"+m.role).join(" "),
                     "| thinking =", JSON.stringify(b.thinking||null));}catch{}
     const h={...q.headers,host:"api.deepseek.com"};delete h["accept-encoding"];
     const u=https.request({host:"api.deepseek.com",path:"/anthropic"+q.url,method:q.method,headers:h},
        s=>{r.writeHead(s.statusCode,s.headers);s.pipe(r)});u.end(raw);
   })}).listen(8790,"127.0.0.1",()=>console.error("logpass on 8790"))'

  # 终端B：用干净配置目录，让 CC 指向日志透传，发一句话
  mkdir -p /tmp/ccprobe
  printf '%s' '{"env":{"ANTHROPIC_AUTH_TOKEN":"'"$DEEPSEEK_KEY"'","ANTHROPIC_BASE_URL":"http://127.0.0.1:8790","ANTHROPIC_DEFAULT_OPUS_MODEL":"deepseek-v4-pro"},"model":"opus"}' > /tmp/ccprobe/settings.json
  CLAUDE_CONFIG_DIR=/tmp/ccprobe claude -p "hi" < /dev/null
  # 在终端A会看到类似：roles = 0:user 1:system  | thinking = {"type":"adaptive"}
GUIDE
