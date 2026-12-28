import Foundation
import Security
import WebKit

/// Isolated WebKit cookie jar + official bdms SDK signing for Qishui QR login.
/// Pure-HTTP passport requests get rejected by the phone app, so login XHRs
/// run inside this WebView where the SDK adds msToken/a_bogus signatures.
/// The 2046 second-verification UI is not ported yet; if triggered, login
/// fails with a clear message instead of hanging.
@MainActor
final class QishuiPassportSession: NSObject, WKNavigationDelegate {
    struct Response {
        let body: [String: Any]
        let cookieHeader: String
    }

    private let web: WKWebView
    private var initialization: Task<Void, Error>?
    private var navigation: CheckedContinuation<Void, Error>?
    private var navigationTimeout: Task<Void, Never>?
    private var closed = false

    override init() {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        web = WKWebView(
            frame: CGRect(x: 0, y: 0, width: 900, height: 600),
            configuration: configuration
        )
        super.init()
        web.navigationDelegate = self
    }

    static func supportsPath(_ path: String) -> Bool {
        path.hasPrefix("/passport/web/")
            || path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                == "passport/safe/pack_verify_ways_data"
    }

    private static func securitySeed() throws -> String {
        var bytes = [UInt8](repeating: 0, count: 88)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
            throw MusicServiceError.requestFailed("汽水登录安全组件未能加载，请稍后重试")
        }
        return Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
    }

    func close() {
        closed = true
        initialization?.cancel()
        initialization = nil
        navigationTimeout?.cancel()
        web.evaluateJavaScript(
            "window.codaActivePassportRequest?.abort()", completionHandler: nil
        )
        web.stopLoading()
        finishNavigation(.failure(CancellationError()))
    }

    private func prepare() async throws {
        guard !closed else { throw CancellationError() }
        if let initialization {
            try await initialization.value
            return
        }
        let task = Task { @MainActor [self] in
            try await withCheckedThrowingContinuation {
                (continuation: CheckedContinuation<Void, Error>) in
                navigation = continuation
                navigationTimeout = Task { @MainActor [weak self] in
                    do { try await Task.sleep(for: .seconds(20)) } catch { return }
                    self?.web.stopLoading()
                    self?.finishNavigation(.failure(
                        MusicServiceError.requestFailed("汽水登录安全组件未能加载，请稍后重试")
                    ))
                }
                web.load(URLRequest(url: URL(string: "https://api.qishui.com/")!))
            }
            try Task.checkCancellation()
            do {
                let ready = try await web.callAsyncJavaScript(
                    Self.bootstrap,
                    arguments: ["securitySeed": try Self.securitySeed()],
                    in: nil, contentWorld: .page
                )
                guard ready as? Bool == true else {
                    throw MusicServiceError.requestFailed("汽水登录安全组件未能加载，请稍后重试")
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as MusicServiceError {
                throw error
            } catch {
                throw MusicServiceError.requestFailed("汽水登录安全组件未能加载，请稍后重试")
            }
        }
        initialization = task
        try await task.value
    }

    func send(_ request: URLRequest) async throws -> Response {
        guard let url = request.url, url.scheme == "https",
              url.host == "api.qishui.com", Self.supportsPath(url.path) else {
            throw MusicServiceError.invalidResponse
        }
        try await prepare()
        try Task.checkCancellation()
        guard !closed else { throw CancellationError() }
        var headers = request.allHTTPHeaderFields ?? [:]
        headers = headers.filter {
            !["cookie", "user-agent", "referer", "origin", "host", "content-length"]
                .contains($0.key.lowercased())
        }
        let cookies = await allCookies()
        let csrf = cookies.first { $0.name == "passport_csrf_token" }
            ?? cookies.first { $0.name == "passport_csrf_token_default" }
        headers["X-Tt-Passport-Csrf-Token"] = csrf?.value
        let arguments: [String: Any] = [
            "address": url.absoluteString,
            "method": request.httpMethod ?? "GET",
            "headers": headers,
            "body": request.httpBody.flatMap { String(data: $0, encoding: .utf8) } as Any?
                ?? NSNull(),
        ]
        let value: Any?
        do {
            value = try await web.callAsyncJavaScript(
                Self.sendScript, arguments: arguments, in: nil, contentWorld: .page
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw MusicServiceError.requestFailed("汽水登录连接失败，请检查网络后重试")
        }
        try Task.checkCancellation()
        guard !closed else { throw CancellationError() }
        guard let response = value as? [String: Any] else {
            throw MusicServiceError.invalidResponse
        }
        let signatureLength = (response["signatureLength"] as? NSNumber)?.intValue ?? 0
        let msTokenLength = (response["msTokenLength"] as? NSNumber)?.intValue ?? 0
        let browserInfoLength = (response["browserInfoLength"] as? NSNumber)?.intValue ?? 0
        let tokenMatches = response["sessionTokenMatches"] as? Bool == true
        guard signatureLength == 44, msTokenLength == 120,
              browserInfoLength > 0, tokenMatches else {
            throw MusicServiceError.requestFailed("汽水登录安全校验未就绪，已停止请求，请稍后重试")
        }
        let status = (response["status"] as? NSNumber)?.intValue ?? 0
        guard (200..<300).contains(status) else {
            throw MusicServiceError.requestFailed("汽水登录连接失败，请检查网络后重试")
        }
        guard let text = response["text"] as? String,
              let bytes = text.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any] else {
            throw MusicServiceError.invalidResponse
        }
        let stored = await allCookies()
        let header = stored.filter { cookie in
            let domain = cookie.domain.trimmingCharacters(in: CharacterSet(charactersIn: "."))
            return domain == "qishui.com" || domain.hasSuffix(".qishui.com")
        }.sorted { $0.name < $1.name }
            .map { "\($0.name)=\($0.value)" }
            .joined(separator: "; ")
        return Response(body: object, cookieHeader: header)
    }

    private func allCookies() async -> [HTTPCookie] {
        await withCheckedContinuation { continuation in
            web.configuration.websiteDataStore.httpCookieStore.getAllCookies {
                continuation.resume(returning: $0)
            }
        }
    }

    private func finishNavigation(_ result: Result<Void, Error>) {
        navigationTimeout?.cancel()
        navigationTimeout = nil
        let continuation = navigation
        navigation = nil
        continuation?.resume(with: result)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        finishNavigation(.success(()))
    }

    func webView(
        _ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error
    ) {
        finishNavigation(.failure(
            MusicServiceError.requestFailed("汽水登录安全组件未能加载，请稍后重试")
        ))
    }

    func webView(
        _ webView: WKWebView,
        didFailProvisionalNavigation navigation: WKNavigation!,
        withError error: Error
    ) {
        finishNavigation(.failure(
            MusicServiceError.requestFailed("汽水登录安全组件未能加载，请稍后重试")
        ))
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        finishNavigation(.failure(
            MusicServiceError.requestFailed("汽水登录安全组件未能加载，请稍后重试")
        ))
        initialization = nil
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
    ) {
        guard let url = navigationAction.request.url,
              url.scheme == "https", url.host == "api.qishui.com" else {
            decisionHandler(.cancel)
            return
        }
        decisionHandler(.allow)
    }

    private static let bootstrap = #"""

    if (location.origin !== 'https://api.qishui.com') throw new Error('origin');
    if (!/^[A-Za-z0-9_-]{118}==$/.test(securitySeed)) throw new Error('security context');
    localStorage.setItem('xmst', securitySeed);
    localStorage.setItem('xmsty', securitySeed);
    window.codaPassportToken = securitySeed;
    let estimate = {};
    try { estimate = await navigator.storage.estimate(); } catch (_) {}
    let storageSize = 0;
    for (let i = 0; i < localStorage.length; i++) storageSize += (localStorage.getItem(localStorage.key(i)) || '').length;
    let permissions = [];
    try {
        const permission = await navigator.permissions.query({name:'notifications'});
        permissions = [{name:'notifications',state:permission.state}];
    } catch (_) {}
    let graphics = {};
    try {
        const canvas = document.createElement('canvas');
        const gl = canvas.getContext('webgl');
        const extension = gl?.getExtension('WEBGL_debug_renderer_info');
        if (extension) graphics = {vendor:gl.getParameter(extension.UNMASKED_VENDOR_WEBGL),renderer:gl.getParameter(extension.UNMASKED_RENDERER_WEBGL)};
    } catch (_) {}
    const timing = performance.getEntriesByType('navigation')[0] || {};
    const context = {
        hardwareConcurrency:navigator.hardwareConcurrency, webdriver:Boolean(navigator.webdriver),
        chromedriver:typeof window.chromedriver !== 'undefined', shelldriver:typeof window.shelldriver !== 'undefined',
        plugins:navigator.plugins?.length || 0, permissions,
        innerHeight:window.innerHeight, innerWidth:window.innerWidth, outerHeight:window.outerHeight, outerWidth:window.outerWidth,
        stoargeStatus:{
            indexedDB:{idb:typeof indexedDB,open:typeof indexedDB?.open,indexedDB:typeof indexedDB,IDBKeyRange:typeof IDBKeyRange,
                openDatabase:typeof window.openDatabase,isSafari:/Safari/.test(navigator.userAgent) && !/Chrome/.test(navigator.userAgent),hasFetch:typeof fetch === 'function'},
            localStorage:{isSupportLStorage:true,size:storageSize,write:true},
            storageQuotaStatus:{usage:estimate.usage,quota:estimate.quota,isPrivate:Boolean(estimate.quota && estimate.quota < 120000000)}
        },
        webgl:graphics, notificationPermission:window.Notification?.permission || 'none',
        performance:{timeOrigin:performance.timeOrigin,usedJSHeapSize:performance.memory?.usedJSHeapSize || 'unsupport',
            navigationTiming:{decodedBodySize:timing.decodedBodySize,entryType:timing.entryType,initiatorType:timing.initiatorType,
                name:timing.name,renderBlockingStatus:timing.renderBlockingStatus,serverTiming:(timing.serverTiming||[]).map(t=>t.name).join(','),guleStart:'none',guleDuration:'none'}},
        request_host:'resources', request_pathname:'/main.asar/main.html',
        browser:{t:String(Date.now()).split('').reverse().join(''),bit_protocol:'false',bit_helper:false}
    };
    const bytes = new TextEncoder().encode(JSON.stringify(context));
    window.codaPassportSourceInfo = Array.from(bytes,b=>(b^5).toString(16)).join('');
    window.codaPassportSignatureLength = 0;
    // Diagnostics: error text and resource host/path only, never query values.
    window.codaVerifyErrors = [];
    const codaStrip = text => String(text || '').replace(/(https?:\/\/[^\s?#"'<>]+)[?#][^\s"'<>]*/g, '$1').slice(0, 240);
    const codaNote = (kind, text) => { if (window.codaVerifyErrors.length < 30) window.codaVerifyErrors.push(kind + ': ' + codaStrip(text)); };
    window.addEventListener('error', event => {
        const target = event.target;
        if (target && target !== window && (target.src || target.href)) codaNote('resource', target.src || target.href);
        else codaNote('error', (event.message || '') + ' @ ' + (event.filename || '') + ':' + (event.lineno || 0));
    }, true);
    window.addEventListener('unhandledrejection', event => codaNote('rejection', event.reason?.message || event.reason));
    const nativeConsoleError = console.error;
    console.error = function(...items) {
        codaNote('console', items.map(item => item?.message || (typeof item === 'string' ? item : (() => { try { return JSON.stringify(item); } catch (_) { return String(item); } })())).join(' '));
        return nativeConsoleError.apply(this, items);
    };
    // The official verification component also calls auth.zijieapi.com and
    // bff-pc.qishui.com, which CORS blocks from this origin. Those requests go
    // through the native bridge (fixed host allowlist, same cookie jar).
    const bridgeHosts = new Set(['auth.zijieapi.com','bff-pc.qishui.com']);
    const bridgeTarget = address => {
        try {
            const parsed = new URL(String(address), location.href);
            return parsed.protocol === 'https:' && !parsed.username && !parsed.password && bridgeHosts.has(parsed.hostname) ? parsed.href : null;
        } catch (_) { return null; }
    };
    const bridgeSend = request => {
        const handler = window.webkit?.messageHandlers?.codaVerificationBridge;
        if (!handler) return Promise.reject(new Error('bridge unavailable'));
        return handler.postMessage({...request, userAgent:navigator.userAgent});
    };
    const nativeOpen = XMLHttpRequest.prototype.open;
    const nativeSetHeader = XMLHttpRequest.prototype.setRequestHeader;
    const nativeSend = XMLHttpRequest.prototype.send;
    XMLHttpRequest.prototype.open = function(method, address) {
        const parsed = new URL(address, location.href);
        if (parsed.origin === location.origin && (parsed.pathname.startsWith('/passport/web/') || parsed.pathname.startsWith('/passport/safe/pack_verify_ways_data'))) {
            window.codaPassportSignatureLength = (parsed.searchParams.get('a_bogus') || '').length;
            window.codaPassportTokenLength = (parsed.searchParams.get('msToken') || '').length;
            window.codaPassportTokenMatches = parsed.searchParams.get('msToken') === window.codaPassportToken;
        }
        this.codaBridgeTarget = bridgeTarget(address);
        this.codaBridgeMethod = String(method || 'GET').toUpperCase();
        this.codaBridgeHeaders = {};
        return nativeOpen.apply(this, arguments);
    };
    XMLHttpRequest.prototype.setRequestHeader = function(name, value) {
        if (this.codaBridgeTarget) this.codaBridgeHeaders[String(name)] = String(value);
        return nativeSetHeader.apply(this, arguments);
    };
    XMLHttpRequest.prototype.send = function(body) {
        if (!this.codaBridgeTarget) return nativeSend.apply(this, arguments);
        const xhr = this;
        const define = (name, value) => { try { Object.defineProperty(xhr, name, {configurable:true, value}); } catch (_) {} };
        const emit = name => { try { xhr.dispatchEvent(new Event(name)); } catch (_) {} };
        bridgeSend({method:xhr.codaBridgeMethod, url:xhr.codaBridgeTarget, headers:xhr.codaBridgeHeaders, body:body == null ? null : String(body)}).then(response => {
            const text = String(response.body || '');
            let parsed = text;
            if (xhr.responseType === 'json') { try { parsed = JSON.parse(text); } catch (_) { parsed = null; } }
            const headers = String(response.headers || '');
            define('status', Number(response.status) || 0);
            define('statusText', '');
            define('responseText', text);
            define('response', parsed);
            define('responseURL', String(response.url || xhr.codaBridgeTarget));
            define('readyState', 4);
            xhr.getAllResponseHeaders = () => headers;
            xhr.getResponseHeader = name => {
                const wanted = String(name || '').toLowerCase();
                const line = headers.split(/\r?\n/).find(item => item.toLowerCase().startsWith(wanted + ':'));
                return line ? line.slice(line.indexOf(':') + 1).trim() : null;
            };
            emit('readystatechange'); emit('load'); emit('loadend');
        }).catch(() => {
            define('status', 0);
            define('readyState', 4);
            emit('readystatechange'); emit('error'); emit('loadend');
        });
    };
    const nativeFetch = window.fetch;
    window.fetch = function(input, init) {
        const address = typeof input === 'string' || input instanceof URL ? String(input) : input?.url;
        const target = bridgeTarget(address);
        if (!target) return nativeFetch.apply(this, arguments);
        const request = new Request(input, init);
        const method = request.method.toUpperCase();
        return (method === 'GET' || method === 'HEAD' ? Promise.resolve(null) : request.text()).then(body =>
            bridgeSend({method, url:target, headers:Object.fromEntries(request.headers.entries()), body})
        ).then(response => {
            const status = Number(response.status) || 0;
            if (status < 200 || status > 599) throw new TypeError('Failed to fetch');
            const headers = new Headers();
            for (const line of String(response.headers || '').split(/\r?\n/)) {
                const index = line.indexOf(':');
                if (index > 0) { try { headers.append(line.slice(0, index).trim(), line.slice(index + 1).trim()); } catch (_) {} }
            }
            const empty = [101, 204, 205, 304].includes(status) || method === 'HEAD';
            return new Response(empty ? null : String(response.body || ''), {status, headers});
        }, () => { throw new TypeError('Failed to fetch'); });
    };
    await new Promise((resolve, reject) => {
        const script = document.createElement('script');
        script.charset = 'utf-8';
        const timeout = setTimeout(() => reject(new Error('sdk timeout')), 15000);
        script.src = 'https://lf-headquarters-speed.yhgfb-cn-static.com/obj/rc-client-security/web/stable/1.0.0.41/bdms.js';
        script.onload = () => { clearTimeout(timeout); resolve(); };
        script.onerror = () => { clearTimeout(timeout); reject(new Error('sdk unavailable')); };
        document.head.appendChild(script);
    });
    if (typeof window.bdms?.init !== 'function') throw new Error('sdk unavailable');
    await window.bdms.init({aid: 386088, paths: ['/passport']});
    return true;
        """#

    private static let sendScript = #"""

    const destination = new URL(address);
    if (destination.origin !== location.origin || !(destination.pathname.startsWith('/passport/web/') || destination.pathname.startsWith('/passport/safe/pack_verify_ways_data'))) throw new Error('destination');
    if (!window.codaPassportToken || !window.codaPassportSourceInfo) throw new Error('security context');
    destination.searchParams.set('msToken',window.codaPassportToken);
    destination.searchParams.set('account_sdk_source_info',window.codaPassportSourceInfo);
    window.codaPassportSignatureLength = 0;
    window.codaPassportTokenLength = 0;
    window.codaPassportTokenMatches = false;
    return await new Promise((resolve, reject) => {
        const xhr = new XMLHttpRequest();
        window.codaActivePassportRequest = xhr;
        xhr.open(method, destination.href, true);
        xhr.withCredentials = true;
        xhr.timeout = 20000;
        for (const [name, value] of Object.entries(headers)) xhr.setRequestHeader(name, String(value));
        xhr.onload = () => resolve({status:xhr.status,text:xhr.responseText,signatureLength:window.codaPassportSignatureLength,
            msTokenLength:window.codaPassportTokenLength,browserInfoLength:window.codaPassportSourceInfo.length,sessionTokenMatches:window.codaPassportTokenMatches});
        xhr.onerror = () => reject(new Error('network'));
        xhr.onabort = () => reject(new Error('cancelled'));
        xhr.ontimeout = () => reject(new Error('timeout'));
        xhr.send(body === null ? null : body);
    });
        """#
}
