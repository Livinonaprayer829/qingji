/**
 * 青记 Supabase 反向代理 —— Deno Deploy 版（v3：支持 WebSocket 透传）
 * ------------------------------------------------------------------
 * 为什么需要它:
 *   国内部分运营商(实测中国移动)对整个 `supabase.co` 域做域名级(SNI)封锁,
 *   导致 App 报 "Connection reset by peer"。用自有反代域名即可绕开。
 *
 * v2 关键修复（保留）:
 *   fetch 取回响应时 body 已被**自动解压**,但响应头里仍带着 `content-encoding` /
 *   `content-length`。若原样转发,客户端会按 gzip 去解一份纯文本 → 失败。已删除。
 *
 * v3 新增（本次）:
 *   **WebSocket 透传**，用于 Supabase Realtime。
 *   客户端连 `wss://<本代理>/realtime/v1/websocket?...` 时，
 *   代理把自己升级成 WS，同时在服务端另开一条到
 *   `wss://<你的项目>.supabase.co/realtime/v1/websocket?...`，
 *   双向转发消息（Phoenix 协议是 JSON 文本帧，直通即可）。
 *   - 只对 `/realtime/` 路径放行 WS，其它路径的 WS 请求直接 400。
 *   - 上游未连上前，客户端消息先缓存（最多 100 条），连上后按序补发。
 *
 * 部署(免费,不用买域名,约 3 分钟):
 *   1. 打开 https://dash.deno.com/ → Playgrounds → 打开你已有的那个(或 New Playground)
 *   2. 把本文件内容整段替换编辑器里的代码
 *   3. 点 Save & Deploy
 *   4. 地址形如 https://<项目名>.deno.net （和现在一样，不需要改 App 配置）
 *
 * 说明:
 *   - anon key 仍在 App 里,本代理不存储任何密钥;数据安全由 Supabase RLS 保证。
 *   - 若 Realtime 连不上，App 会自动退回 5 秒增量轮询，不影响使用。
 */

// 你的 Supabase 项目地址(勿改)
const UPSTREAM = 'https://xlwghqpagobwmrjqofkq.supabase.co';
const UPSTREAM_WS = 'wss://xlwghqpagobwmrjqofkq.supabase.co';

Deno.serve((req: Request): Response | Promise<Response> => {
  const url = new URL(req.url);

  // ================= WebSocket 透传（Realtime） =================
  const upgrade = req.headers.get('upgrade');
  if (upgrade && upgrade.toLowerCase() === 'websocket') {
    if (!url.pathname.startsWith('/realtime/')) {
      return new Response('websocket only allowed on /realtime/*', {
        status: 400,
      });
    }
    return proxyWebSocket(req, url);
  }

  // ================= HTTP 透传（原逻辑） =================
  return proxyHttp(req, url);
});

function proxyWebSocket(req: Request, url: URL): Response {
  const target = UPSTREAM_WS + url.pathname + url.search;
  const { socket, response } = Deno.upgradeWebSocket(req);

  let upstream: WebSocket | null = null;
  let upstreamOpen = false;
  const pending: (string | ArrayBufferLike | Blob | ArrayBufferView)[] = [];

  const closeBoth = (code = 1000, reason = '') => {
    try {
      socket.close(code, reason);
    } catch (_) { /* 已关闭 */ }
    try {
      upstream?.close(code, reason);
    } catch (_) { /* 已关闭 */ }
  };

  socket.onopen = () => {
    try {
      upstream = new WebSocket(target);
    } catch (_) {
      closeBoth(1011, 'upstream create failed');
      return;
    }

    upstream.onopen = () => {
      upstreamOpen = true;
      for (const msg of pending) {
        try {
          upstream!.send(msg);
        } catch (_) { /* 忽略单条失败 */ }
      }
      pending.length = 0;
    };

    upstream.onmessage = (e) => {
      if (socket.readyState !== WebSocket.OPEN) return;
      try {
        socket.send(e.data);
      } catch (_) { /* 忽略 */ }
    };

    upstream.onclose = (e) => closeBoth(e.code || 1000, e.reason || '');
    upstream.onerror = () => closeBoth(1011, 'upstream error');
  };

  socket.onmessage = (e) => {
    if (upstreamOpen && upstream) {
      try {
        upstream.send(e.data);
      } catch (_) { /* 忽略 */ }
    } else if (pending.length < 100) {
      // 上游还没连上：先缓存（Supabase 客户端连上后会先发 phx_join，不能丢）
      pending.push(e.data);
    }
  };

  socket.onclose = () => {
    try {
      upstream?.close();
    } catch (_) { /* 忽略 */ }
  };
  socket.onerror = () => {
    try {
      upstream?.close();
    } catch (_) { /* 忽略 */ }
  };

  return response;
}

async function proxyHttp(req: Request, url: URL): Promise<Response> {
  // 保留 path / query,原样转发到 Supabase
  const target = UPSTREAM + url.pathname + url.search;

  // ---- 转发请求 ----
  const reqHeaders = new Headers(req.headers);
  reqHeaders.delete('host'); // 交给 fetch 按目标地址自动设置

  const init: RequestInit = {
    method: req.method,
    headers: reqHeaders,
    redirect: 'manual',
  };

  const hasBody = req.method !== 'GET' && req.method !== 'HEAD';
  if (hasBody && req.body) {
    init.body = req.body;
  }

  try {
    const resp = await fetch(target, init);

    // ---- 转发响应(关键:清掉内容编码相关头) ----
    const resHeaders = new Headers(resp.headers);
    resHeaders.delete('content-encoding'); // body 已被自动解压
    resHeaders.delete('content-length'); // 长度已变化
    resHeaders.delete('transfer-encoding');
    resHeaders.delete('connection');

    return new Response(resp.body, {
      status: resp.status,
      headers: resHeaders,
    });
  } catch (e) {
    return new Response(
      JSON.stringify({ message: 'proxy error: ' + String(e) }),
      { status: 502, headers: { 'content-type': 'application/json' } },
    );
  }
}
