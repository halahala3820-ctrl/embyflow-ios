import Foundation
import Darwin
import Network
import EmbyCore

/// Read-only LAN Web Debug Console so Windows developers (without a MacBook / Xcode Console)
/// can inspect live redacted logs, HTTP timings, Cloudflare CF-RAYs, local proxy chunk hits,
/// and player telemetry directly from any browser on the same Wi-Fi network.
public actor LANDebugServer {
    private let port: UInt16
    private let diagnostics: DiagnosticHub
    private var listener: NWListener?

    public init(port: UInt16 = 19888, diagnostics: DiagnosticHub = .shared) {
        self.port = port
        self.diagnostics = diagnostics
    }

    public func start() async -> String? {
        if listener != nil {
            return formattedURL()
        }
        do {
            guard let nwPort = NWEndpoint.Port(rawValue: port) else { return nil }
            let nwListener = try NWListener(using: .tcp, on: nwPort)
            self.listener = nwListener
            let queue = DispatchQueue(label: "com.embyflow.landebug")
            nwListener.newConnectionHandler = { [weak self] conn in
                guard let self else { return }
                Task { await self.handle(conn) }
            }
            nwListener.start(queue: queue)
            let url = formattedURL()
            await diagnostics.log(.info, category: "Debug", "局域网调试台已开启：\(url)")
            return url
        } catch {
            await diagnostics.log(.error, category: "Debug", "局域网调试台启动失败：\(error.localizedDescription)")
            return nil
        }
    }

    public func stop() {
        listener?.cancel()
        listener = nil
    }

    private func formattedURL() -> String {
        let ip = Self.wifiIPAddress() ?? "127.0.0.1"
        return "http://\(ip):\(port)"
    }

    private func handle(_ conn: NWConnection) {
        conn.start(queue: DispatchQueue(label: "com.embyflow.landebug.conn"))
        conn.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, _, error in
            guard let self, let data, error == nil else {
                conn.cancel()
                return
            }
            Task {
                await self.respond(data: data, conn: conn)
            }
        }
    }

    private func respond(data: Data, conn: NWConnection) async {
        let reqText = String(data: data, encoding: .utf8) ?? ""
        let path = reqText.components(separatedBy: "\r\n").first?.split(separator: " ").dropFirst().first.map(String.init) ?? "/"

        if path.hasPrefix("/api/diagnostics") {
            let snap = await diagnostics.snapshot()
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            let body = (try? encoder.encode(snap)) ?? Data("{}".utf8)
            send(body: body, contentType: "application/json; charset=utf-8", on: conn)
        } else {
            send(body: Data(Self.dashboardHTML.utf8), contentType: "text/html; charset=utf-8", on: conn)
        }
    }

    private func send(body: Data, contentType: String, on conn: NWConnection) {
        let header = "HTTP/1.1 200 OK\r\nContent-Type: \(contentType)\r\nContent-Length: \(body.count)\r\nAccess-Control-Allow-Origin: *\r\nConnection: close\r\n\r\n"
        var packet = Data(header.utf8)
        packet.append(body)
        conn.send(content: packet, completion: .contentProcessed { _ in
            conn.cancel()
        })
    }

    private static func wifiIPAddress() -> String? {
        var address: String?
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let firstAddr = ifaddr else { return nil }
        defer { freeifaddrs(ifaddr) }

        for ptr in sequence(first: firstAddr, next: { $0.pointee.ifa_next }) {
            let flags = Int32(ptr.pointee.ifa_flags)
            let addr = ptr.pointee.ifa_addr.pointee
            if (flags & (IFF_UP | IFF_RUNNING | IFF_LOOPBACK)) == (IFF_UP | IFF_RUNNING),
               addr.sa_family == UInt8(AF_INET) {
                let name = String(cString: ptr.pointee.ifa_name)
                if name == "en0" || name == "en1" {
                    var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                    if getnameinfo(ptr.pointee.ifa_addr, socklen_t(addr.sa_len), &hostname, socklen_t(hostname.count), nil, 0, NI_NUMERICHOST) == 0 {
                        address = String(cString: hostname)
                        if name == "en0" { break }
                    }
                }
            }
        }
        return address
    }

    private static let dashboardHTML = """
    <!doctype html>
    <html lang="zh-CN">
    <head>
      <meta charset="utf-8" />
      <meta name="viewport" content="width=device-width,initial-scale=1" />
      <title>EmbyFlow · Windows 实时调试台</title>
      <style>
        body { font-family: -apple-system, Segoe UI, sans-serif; background: #121215; color: #f2f2f7; margin: 0; padding: 20px; }
        h1 { font-size: 20px; margin: 0 0 14px; }
        .grid { display: grid; grid-template-columns: repeat(auto-fit, minmax(280px, 1fr)); gap: 14px; margin-bottom: 18px; }
        .card { background: #1c1c21; border: 1px solid #2e2e36; border-radius: 12px; padding: 14px; }
        .card h2 { font-size: 14px; color: #8e8e93; margin: 0 0 10px; }
        .kv { display: flex; justify-content: space-between; font-size: 13px; padding: 4px 0; border-bottom: 1px solid #27272e; }
        table { width: 100%; border-collapse: collapse; font-size: 12px; }
        th, td { text-align: left; padding: 6px 8px; border-bottom: 1px solid #27272e; font-family: ui-monospace, Consolas, monospace; }
        .ok { color: #30d158; } .err { color: #ff453a; } .warn { color: #ff9f0a; }
        pre { margin: 0; white-space: pre-wrap; font-size: 12px; line-height: 1.5; max-height: 300px; overflow: auto; }
        button { background: #0a84ff; color: #fff; border: 0; padding: 6px 12px; border-radius: 8px; cursor: pointer; }
      </style>
    </head>
    <body>
      <div style="display:flex;justify-content:space-between;align-items:center;margin-bottom:14px;">
        <h1>EmbyFlow iOS/iPadOS 实时调试台（已脱敏）</h1>
        <button onclick="downloadJSON()">导出诊断 JSON</button>
      </div>
      <div class="grid">
        <div class="card"><h2>本地分块缓存代理</h2><div id="proxy"></div></div>
        <div class="card"><h2>播放器实时状态</h2><div id="player"></div></div>
      </div>
      <div class="card" style="margin-bottom:14px;">
        <h2>最近 Emby HTTP 请求</h2>
        <table><thead><tr><th>时间</th><th>方法与路径</th><th>状态</th><th>耗时</th><th>重试</th><th>CF-RAY</th></tr></thead><tbody id="http"></tbody></table>
      </div>
      <div class="card"><h2>运行日志流</h2><pre id="logs"></pre></div>
      <script>
        let latest = {};
        const fmtBytes = b => b > 1073741824 ? (b/1073741824).toFixed(2)+' GB' : (b/1048576).toFixed(1)+' MB';
        const kv = (k,v) => `<div class="kv"><span>${k}</span><strong>${v ?? '-'}</strong></div>`;
        async function tick() {
          try {
            const r = await fetch('/api/diagnostics');
            latest = await r.json();
            const p = latest.proxy || {};
            document.getElementById('proxy').innerHTML =
              kv('监听端口', p.listeningPort ? '127.0.0.1:' + p.listeningPort : '未启动') +
              kv('302 落地节点', p.resolvedRedirectHost || '直连') +
              kv('缓存命中 / 网络拉取块', `${p.cacheHitBlocks||0} / ${p.networkFetchBlocks||0}`) +
              kv('对冲重连次数', p.hedgedRetries || 0) +
              kv('视频缓存占用', fmtBytes(p.diskUsageBytes || 0));
            const pl = latest.player || {};
            document.getElementById('player').innerHTML =
              kv('播放内核', pl.engineName) +
              kv('当前影片', pl.itemTitle || '空闲') +
              kv('状态 / 倍速', `${pl.isPlaying ? '播放中' : '暂停'} · ${pl.playbackRate || 1}x`) +
              kv('进度 / 缓冲', `${Math.round(pl.positionSeconds||0)}s / ${Math.round(pl.durationSeconds||0)}s (缓冲 ${Math.round(pl.bufferedSeconds||0)}s)`) +
              kv('音轨 / 字幕', `${pl.audioTrack || '-'} / ${pl.subtitleTrack || '-'}`) +
              kv('弹幕条数', pl.danmakuCount || 0);
            const rows = (latest.httpTraces || []).slice(-30).reverse().map(t => {
              const cls = (t.statusCode && t.statusCode < 400) ? 'ok' : 'err';
              return `<tr><td>${(t.timestamp||'').slice(11,19)}</td><td>${t.method} ${t.path}</td><td class="${cls}">${t.statusCode||'ERR'}</td><td>${t.durationMs}ms</td><td class="${t.retries?'warn':''}">${t.retries}</td><td>${t.cfRay||'-'}</td></tr>`;
            }).join('');
            document.getElementById('http').innerHTML = rows;
            document.getElementById('logs').textContent = (latest.logs || []).slice(-60).reverse().map(l => `[${(l.timestamp||'').slice(11,19)}] [${l.level.toUpperCase()}] [${l.category}] ${l.message}`).join('\\n');
          } catch (e) {}
        }
        function downloadJSON() {
          const blob = new Blob([JSON.stringify(latest, null, 2)], {type: 'application/json'});
          const a = document.createElement('a'); a.href = URL.createObjectURL(blob); a.download = 'embyflow-diagnostics.json'; a.click();
        }
        tick(); setInterval(tick, 1500);
      </script>
    </body>
    </html>
    """
}
