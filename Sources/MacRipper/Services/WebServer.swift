import Foundation
import Network
import Security
import CryptoKit

/// Small web interface for monitoring jobs (ARM's web UI). Every request needs the access token;
/// by default the server only listens on localhost.
@MainActor
final class WebServer: ObservableObject {
    /// Why the interface is not running although it is enabled; shown in Settings.
    @Published private(set) var problem: String?
    private var listener: NWListener?
    private weak var manager: JobManager?
    private var token = ""
    private(set) var port: UInt16 = 0
    private var allowRemote = false
    private var openConnections = 0
    /// Connections whose request has not arrived completely yet.
    private var incomplete: Set<ObjectIdentifier> = []

    /// Requests are a request line and a few headers; anything larger is not from the web interface.
    nonisolated static let maxRequestSize = 16 * 1024
    private static let maxConnections = 32

    init(manager: JobManager) { self.manager = manager }

    func apply(_ config: AppConfig) {
        // Without a token the server stays off, so it can never run unauthenticated.
        let enabled = config.webServerEnabled && !config.webServerToken.isEmpty
        let wanted = enabled ? UInt16(clamping: config.webServerPort) : 0
        token = config.webServerToken
        guard wanted != port || config.webServerAllowRemote != allowRemote else { return }
        stop()
        allowRemote = config.webServerAllowRemote
        problem = nil
        guard wanted > 0, let nwPort = NWEndpoint.Port(rawValue: wanted) else { return }
        let params = NWParameters.tcp
        if !allowRemote {
            params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: nwPort)
        }
        let listener: NWListener
        do {
            listener = try allowRemote ? NWListener(using: params, on: nwPort) : NWListener(using: params)
        } catch {
            problem = Self.describe(error, port: wanted)
            return
        }
        listener.newConnectionHandler = { [weak self] conn in
            Task { @MainActor in self?.handle(conn) }
        }
        listener.stateUpdateHandler = { [weak self, weak listener] state in
            // A port in use fails the listener; forget it, so the next settings change tries again.
            guard case .failed(let error) = state else { return }
            Task { @MainActor in
                guard let self, let listener, self.listener === listener else { return }
                self.stop()
                self.problem = Self.describe(error, port: wanted)
            }
        }
        listener.start(queue: .main)
        self.listener = listener
        port = wanted
    }

    nonisolated static func describe(_ error: Error, port: UInt16) -> String {
        if case .posix(.EADDRINUSE)? = error as? NWError { return "Port \(port) is used by another app. Choose a different one." }
        return "The web interface could not be started on port \(port): \(error.localizedDescription)"
    }

    func stop() {
        listener?.cancel()
        listener = nil
        port = 0
    }

    private func handle(_ conn: NWConnection) {
        guard openConnections < Self.maxConnections else { conn.cancel(); return }
        openConnections += 1
        conn.stateUpdateHandler = { [weak self] state in
            switch state {
            // A failed connection still has to be cancelled, and is reported as cancelled afterwards. Counting
            // both states would free its slot twice and let the limit drift.
            case .failed: conn.cancel()
            case .cancelled: Task { @MainActor in self?.openConnections -= 1 }
            default: break
            }
        }
        conn.start(queue: .main)
        // Drop clients that connect but never finish a request.
        let id = ObjectIdentifier(conn)
        incomplete.insert(id)
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in
            if self?.incomplete.remove(id) != nil { conn.cancel() }
        }
        receive(conn, buffer: Data())
    }

    /// Reads until the end of the headers; a request can arrive in several TCP segments.
    private func receive(_ conn: NWConnection, buffer: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: Self.maxRequestSize) { [weak self] data, _, isComplete, error in
            Task { @MainActor in
                guard let self, self.incomplete.contains(ObjectIdentifier(conn)) else { conn.cancel(); return }
                var buffer = buffer
                if let data { buffer.append(data) }
                if buffer.count > Self.maxRequestSize {
                    self.send(conn, ("431 Request Header Fields Too Large", "text/plain", Data()))
                } else if let request = Self.parse(buffer) {
                    self.incomplete.remove(ObjectIdentifier(conn))
                    self.send(conn, await self.respond(to: request))
                } else if isComplete || error != nil {
                    self.incomplete.remove(ObjectIdentifier(conn))
                    conn.cancel()
                } else {
                    self.receive(conn, buffer: buffer)
                }
            }
        }
    }

    private func send(_ conn: NWConnection, _ response: (status: String, type: String, body: Data)) {
        incomplete.remove(ObjectIdentifier(conn))
        // A client that stops reading must not keep its slot; a large log may take a while on a slow network.
        DispatchQueue.main.asyncAfter(deadline: .now() + (response.body.count > 1 << 20 ? 300 : 30)) { conn.cancel() }
        var head = "HTTP/1.1 \(response.status)\r\nContent-Type: \(response.type)\r\nContent-Length: \(response.body.count)\r\n"
        head += "Connection: close\r\nCache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\n"
        head += "X-Frame-Options: DENY\r\nReferrer-Policy: no-referrer\r\n"
        head += "Content-Security-Policy: default-src 'none'; connect-src 'self'; script-src 'unsafe-inline'; "
        head += "style-src 'unsafe-inline'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'\r\n\r\n"
        conn.send(content: Data(head.utf8) + response.body, completion: .contentProcessed { _ in conn.cancel() })
    }

    struct Request: Equatable {
        let method: String
        let path: String
        let queryToken: String?
        let headerToken: String?
    }

    /// The request line and the token, once all headers have arrived; nil while they are incomplete or unreadable.
    nonisolated static func parse(_ data: Data) -> Request? {
        guard let end = data.range(of: Data("\r\n\r\n".utf8)),
              let head = String(data: data[data.startIndex..<end.lowerBound], encoding: .utf8) else { return nil }
        let lines = head.components(separatedBy: "\r\n")
        let parts = lines[0].split(separator: " ")
        guard parts.count >= 2 else { return Request(method: "", path: "", queryToken: nil, headerToken: nil) }
        let comps = URLComponents(string: String(parts[1]))
        let headerToken = lines.dropFirst().first { $0.lowercased().hasPrefix("x-macripper-token:") }
            .map { String($0.dropFirst("x-macripper-token:".count)).trimmingCharacters(in: .whitespaces) }
        return Request(method: String(parts[0]), path: comps?.path ?? "/",
                       queryToken: comps?.queryItems?.first { $0.name == "token" }?.value, headerToken: headerToken)
    }

    /// Constant-time comparison so the token cannot be guessed byte by byte from response timing. Both sides are
    /// hashed first, so not even the token's length shows in the timing.
    nonisolated static func tokensMatch(_ given: String, _ expected: String) -> Bool {
        guard !expected.isEmpty else { return false }
        let a = SHA256.hash(data: Data(given.utf8)), b = SHA256.hash(data: Data(expected.utf8))
        return zip(a, b).reduce(0) { $0 | ($1.0 ^ $1.1) } == 0
    }

    static func generateToken() -> String {
        var bytes = [UInt8](repeating: 0, count: 24)
        if SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) != errSecSuccess {
            // Practically never happens; the system generator behind UUID is still unpredictable.
            bytes = Array((UUID().uuidString + UUID().uuidString).utf8.prefix(24))
            return Data(SHA256.hash(data: Data(bytes))).prefix(24).base64EncodedString().urlSafeBase64
        }
        return Data(bytes).base64EncodedString().urlSafeBase64
    }

    private func respond(to request: Request) async -> (status: String, type: String, body: Data) {
        guard !request.method.isEmpty, let manager else { return ("400 Bad Request", "text/plain", Data()) }
        // Actions only accept the header, which a page on another site cannot send; links may carry the token.
        let given = request.method == "GET" ? request.headerToken ?? request.queryToken : request.headerToken
        guard Self.tokensMatch(given ?? "", token) else {
            return ("401 Unauthorized", "text/plain; charset=utf-8", Data("Token missing or wrong (?token=…)".utf8))
        }

        let segments = request.path.split(separator: "/").map(String.init)
        switch (request.method, segments.count) {
        case ("GET", 0):
            return ("200 OK", "text/html; charset=utf-8", Data(Self.page.utf8))
        case ("GET", 2) where segments == ["api", "jobs"]:
            // The page asks every two seconds; a long history would be encoded and sent each time, so it gets what it
            // shows.
            let jobs = manager.activeJobs + manager.finishedJobs.prefix(Self.historyLength)
            let json = await Task.detached(priority: .utility) {
                let enc = JSONEncoder()
                enc.dateEncodingStrategy = .iso8601
                return try? enc.encode(jobs)
            }.value
            return ("200 OK", "application/json", json ?? Data("[]".utf8))
        case ("GET", 4) where segments[0] == "api" && segments[1] == "jobs" && segments[3] == "log":
            guard let id = UUID(uuidString: segments[2]), let job = manager.job(id) else { break }
            let url = job.logURL
            // Logs of long rips grow to megabytes; reading them must not stall the app.
            let log = await Task.detached(priority: .utility) { (try? Data(contentsOf: url)) ?? Data() }.value
            return ("200 OK", "text/plain; charset=utf-8", log)
        case ("POST", 4) where segments[0] == "api" && segments[1] == "jobs":
            guard let id = UUID(uuidString: segments[2]) else { break }
            switch segments[3] {
            case "abandon": manager.abandon(id)
            case "start": manager.startNow(id)
            default: return ("404 Not Found", "text/plain", Data())
            }
            return ("200 OK", "application/json", Data("{\"ok\":true}".utf8))
        default: break
        }
        return ("404 Not Found", "text/plain", Data("Not found".utf8))
    }

    private static let historyLength = 50

    private static let page = """
    <!doctype html><html lang="en"><head><meta charset="utf-8">
    <meta name="viewport" content="width=device-width,initial-scale=1"><title>macRipper</title>
    <style>
    :root{color-scheme:light dark;--bg:#f5f5f7;--card:#fff;--fg:#1d1d1f;--mut:#6e6e73;--acc:#0071e3;--bar:#e5e5ea}
    @media (prefers-color-scheme:dark){:root{--bg:#1c1c1e;--card:#2c2c2e;--fg:#f5f5f7;--mut:#98989d;--bar:#3a3a3c;--acc:#0a84ff}}
    body{font:15px -apple-system,system-ui,sans-serif;background:var(--bg);color:var(--fg);margin:0;padding:16px}
    h1{font-size:22px;margin:0 0 16px}h2{font-size:15px;color:var(--mut);font-weight:600;margin:24px 0 8px}
    .job{background:var(--card);border-radius:12px;padding:14px 16px;margin-bottom:10px}
    .row{display:flex;justify-content:space-between;gap:8px;flex-wrap:wrap}.t{font-weight:600}
    .m{color:var(--mut);font-size:13px}.bar{height:6px;background:var(--bar);border-radius:3px;margin:10px 0 6px;overflow:hidden}
    .bar>div{height:100%;background:var(--acc)}button{border:0;border-radius:6px;padding:5px 10px;margin-left:6px;cursor:pointer}
    .err{color:#ff453a;font-size:13px}a{color:var(--acc)}
    </style></head><body><h1>macRipper</h1><p id="e" class="err" role="alert"></p><h2>Active</h2><div id="a"></div><h2>History</h2><div id="h"></div>
    <script>
    const token=new URLSearchParams(location.search).get('token')||'';const hdr={'X-macRipper-Token':token};
    const esc=s=>String(s??'').replace(/[&<>"']/g,c=>({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c]));
    const uuid=/^[0-9A-Fa-f-]{36}$/;const active=['identifying','waiting','ripping','transcoding','finishing'];
    function name(j){if(j.discType==='audio_cd'&&j.album)return (j.artist?j.artist+' – ':'')+j.album;
      return j.title?(j.year?j.title+' ('+j.year+')':j.title):(j.discLabel||'Untitled Disc')}
    function fmt(s){s=Math.round(s);if(s<120)return s+' s';const t=Math.round(s/60),h=Math.floor(t/60),m=t%60;return h?h+' h '+m+' min':m+' min'}
    async function act(id,a){if(!uuid.test(id)||(a==='abandon'&&!confirm('Abandon this job?')))return;
      try{await fetch('/api/jobs/'+id+'/'+a,{method:'POST',headers:hdr})}catch{}load()}
    const shown={};function set(id,html){if(shown[id]!==html){shown[id]=html;document.getElementById(id).innerHTML=html}}
    function card(j){if(!uuid.test(j.id))return '';const act_=active.includes(j.status);const p=Math.min(Math.max(Number(j.progress)||0,0),1);
      return `<div class="job"><div class="row"><span class="t">${esc(name(j))}</span>
      <span class="m">${esc(j.discType)} · ${esc(j.status)}</span></div>
      ${act_?`<div class="bar"><div style="width:${(p*100).toFixed(1)}%"></div></div>`:''}
      <div class="row"><span class="m">${esc(j.stage)}${act_&&j.remainingSeconds!=null?' · about '+esc(fmt(j.remainingSeconds))+' remaining':''}</span><span>
      ${j.status==='waiting'?`<button data-id="${j.id}" data-act="start">Start Now</button>`:''}
      ${act_?`<button data-id="${j.id}" data-act="abandon">Abandon</button>`:''}
      <a class="m" href="/api/jobs/${j.id}/log?token=${encodeURIComponent(token)}" target="_blank" rel="noopener">Log</a></span></div>
      ${j.errorMessage?`<div class="err">${esc(j.errorMessage)}</div>`:''}</div>`}
    document.addEventListener('click',e=>{const b=e.target.closest('button[data-act]');if(b)act(b.dataset.id,b.dataset.act)});
    async function load(){let msg='';try{const r=await fetch('/api/jobs',{headers:hdr});
      if(r.status===401)msg='The access token is no longer valid. Open the link from macRipper’s settings again.';
      else if(!r.ok)msg='macRipper answered with an error ('+r.status+').';
      else{const js=await r.json();
      set('a',js.filter(j=>active.includes(j.status)).map(card).join('')||'<p class="m">No active jobs</p>');
      set('h',js.filter(j=>!active.includes(j.status)).map(card).join('')||'<p class="m">No jobs yet</p>')}
      }catch{msg='macRipper cannot be reached. Is it still running?'}document.getElementById('e').textContent=msg}
    load();setInterval(()=>{if(!document.hidden)load()},2000);
    </script></body></html>
    """
}

private extension String {
    var urlSafeBase64: String {
        replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
}
