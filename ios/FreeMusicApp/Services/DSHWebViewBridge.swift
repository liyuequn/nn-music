import Foundation
import WebKit

/// Event emitted from the embedded DeepSeek Harness (dsh) runtime inside WKWebView.
enum DSHBridgeEvent {
    case ready(version: String)
    case status(String)
    case textDelta(String)
    case reasoningDelta(String)
    case toolStart(callId: String, name: String, args: [String: Any])
    case toolEnd(callId: String, name: String, result: Any?, isError: Bool)
    case assistantMessage(text: String, reasoning: String?)
    case error(String)
}

/// Hosts the offline bundled DSH Cordis runtime inside an invisible WKWebView.
/// Injects the JS bundle via WKUserScript + https://freemusic.local baseURL to avoid
/// iOS file:// sandbox_extension_issue_file restrictions on the .app bundle directory.
@MainActor
final class DSHWebViewBridge: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
    private var webView: WKWebView?
    private var activeFetchTasks: [String: Task<Void, Never>] = [:]
    private let urlSession: URLSession

    var onEvent: ((DSHBridgeEvent) -> Void)?
    var onInvokeTool: ((String, [String: Any]) async throws -> Any)?

    private(set) var isReady = false

    override init() {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 120
        config.timeoutIntervalForResource = 300
        self.urlSession = URLSession(configuration: config)
        super.init()
        setupWebView()
    }

    private func setupWebView() {
        let contentController = WKUserContentController()
        contentController.add(self, name: "freeMusic")

        // Install global JS error & console forwarding before the DSH bundle executes
        let errorTrapJS = """
        (function() {
          function postErr(msg) {
            try {
              window.webkit.messageHandlers.freeMusic.postMessage({
                type: 'event',
                event: { type: 'error', message: String(msg) }
              });
            } catch (_) {}
          }
          window.addEventListener('error', function(e) {
            postErr('JS Error: ' + (e.message || e.error || 'unknown'));
          });
          window.addEventListener('unhandledrejection', function(e) {
            var reason = e.reason;
            postErr('Unhandled Rejection: ' + (reason && reason.stack ? reason.stack : String(reason)));
          });
        })();
        """
        contentController.addUserScript(WKUserScript(
            source: errorTrapJS,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true
        ))

        guard let bundleURL = Bundle.main.url(forResource: "freemusic-dsh-bundle", withExtension: "js"),
              let bundleSource = try? String(contentsOf: bundleURL, encoding: .utf8) else {
            print("[DSHWebViewBridge] ERROR: Missing freemusic-dsh-bundle.js in app bundle")
            onEvent?(.error("缺少内置 DSH 运行时资源 (freemusic-dsh-bundle.js)"))
            return
        }

        contentController.addUserScript(WKUserScript(
            source: bundleSource,
            injectionTime: .atDocumentEnd,
            forMainFrameOnly: true
        ))

        let config = WKWebViewConfiguration()
        config.userContentController = contentController

        let wv = WKWebView(frame: CGRect(x: 0, y: 0, width: 1, height: 1), configuration: config)
        wv.navigationDelegate = self
        self.webView = wv

        let html = "<!doctype html><html><head><meta charset='utf-8'></head><body></body></html>"
        wv.loadHTMLString(html, baseURL: URL(string: "https://freemusic.local"))
        print("[DSHWebViewBridge] Booting embedded DSH runtime (\(bundleSource.count) chars)...")
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        print("[DSHWebViewBridge] didFail: \(error.localizedDescription)")
        onEvent?(.error("DSH 内核加载失败: \(error.localizedDescription)"))
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        print("[DSHWebViewBridge] didFailProvisionalNavigation: \(error.localizedDescription)")
        onEvent?(.error("DSH 内核初始化失败: \(error.localizedDescription)"))
    }

    func configure(baseURL: String, model: String) {
        let payload: [String: Any] = [
            "baseURL": baseURL,
            "model": model
        ]
        callJS("window.FreeMusicDSH?.configure(\(jsonLiteral(payload)))")
    }

    func hydrateContext(memories: [String], recentTurns: [[String: String]]) {
        let payload: [String: Any] = [
            "memories": memories,
            "recentTurns": recentTurns
        ]
        callJS("window.FreeMusicDSH?.hydrateContext(\(jsonLiteral(payload)))")
    }

    func sendMessage(_ text: String, deviceContext: [String: Any]) {
        callJS("window.FreeMusicDSH?.sendMessage(\(jsonLiteral(text)), \(jsonLiteral(deviceContext)))")
    }

    func cancel() {
        callJS("window.FreeMusicDSH?.cancel()")
    }

    func resetSession() {
        callJS("window.FreeMusicDSH?.resetSession()")
    }

    // MARK: - WKScriptMessageHandler

    func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage
    ) {
        guard message.name == "freeMusic",
              let body = message.body as? [String: Any],
              let type = body["type"] as? String else {
            return
        }

        handleMessage(type: type, body: body)
    }

    private func handleMessage(type: String, body: [String: Any]) {
        switch type {
        case "event":
            guard let ev = body["event"] as? [String: Any],
                  let evType = ev["type"] as? String else { return }
            dispatchEvent(evType: evType, ev: ev)

        case "invoke_tool":
            guard let requestId = body["requestId"] as? String,
                  let name = body["name"] as? String else { return }
            let args = (body["args"] as? [String: Any]) ?? [:]
            print("[DSHWebViewBridge] invoke_tool: \(name)")
            handleToolInvocation(requestId: requestId, name: name, args: args)

        case "native_fetch_start":
            guard let requestId = body["requestId"] as? String,
                  let urlStr = body["url"] as? String,
                  let method = body["method"] as? String else { return }
            let headers = (body["headers"] as? [String: String]) ?? [:]
            let bodyStr = (body["body"] as? String) ?? ""
            startNativeFetch(requestId: requestId, urlString: urlStr, method: method, headers: headers, body: bodyStr)

        case "native_fetch_abort":
            if let requestId = body["requestId"] as? String {
                activeFetchTasks[requestId]?.cancel()
                activeFetchTasks.removeValue(forKey: requestId)
            }

        default:
            break
        }
    }

    private func dispatchEvent(evType: String, ev: [String: Any]) {
        switch evType {
        case "ready":
            isReady = true
            let ver = (ev["version"] as? String) ?? "dsh"
            print("[DSHWebViewBridge] Ready: \(ver)")
            onEvent?(.ready(version: ver))
        case "status":
            if let status = ev["status"] as? String {
                print("[DSHWebViewBridge] Status: \(status)")
                onEvent?(.status(status))
            }
        case "text_delta":
            if let text = ev["text"] as? String {
                onEvent?(.textDelta(text))
            }
        case "reasoning_delta":
            if let text = ev["text"] as? String {
                onEvent?(.reasoningDelta(text))
            }
        case "tool_start":
            onEvent?(.toolStart(
                callId: (ev["callId"] as? String) ?? "",
                name: (ev["name"] as? String) ?? "",
                args: (ev["args"] as? [String: Any]) ?? [:]
            ))
        case "tool_end":
            onEvent?(.toolEnd(
                callId: (ev["callId"] as? String) ?? "",
                name: (ev["name"] as? String) ?? "",
                result: ev["result"],
                isError: (ev["isError"] as? Bool) ?? false
            ))
        case "assistant_message":
            onEvent?(.assistantMessage(
                text: (ev["text"] as? String) ?? "",
                reasoning: ev["reasoning"] as? String
            ))
        case "error":
            let msg = (ev["message"] as? String) ?? "未知错误"
            print("[DSHWebViewBridge] Error: \(msg)")
            onEvent?(.error(msg))
        default:
            break
        }
    }

    private func handleToolInvocation(requestId: String, name: String, args: [String: Any]) {
        Task { @MainActor in
            do {
                guard let handler = self.onInvokeTool else {
                    throw NSError(domain: "DSHBridge", code: -1, userInfo: [NSLocalizedDescriptionKey: "未注册原生工具处理器"])
                }
                let result = try await handler(name, args)
                let resultStr: String
                if let str = result as? String {
                    resultStr = str
                } else if JSONSerialization.isValidJSONObject(result),
                          let data = try? JSONSerialization.data(withJSONObject: result),
                          let json = String(data: data, encoding: .utf8) {
                    resultStr = json
                } else {
                    resultStr = String(describing: result)
                }
                self.callJS("window.FreeMusicDSH?.resolveTool(\(self.jsonLiteral(requestId)), \(self.jsonLiteral(resultStr)))")
            } catch {
                print("[DSHWebViewBridge] Tool \(name) failed: \(error.localizedDescription)")
                self.callJS("window.FreeMusicDSH?.rejectTool(\(self.jsonLiteral(requestId)), \(self.jsonLiteral(error.localizedDescription)))")
            }
        }
    }

    // MARK: - Native Streaming HTTP Proxy for DeepSeek API (0 CORS + Keychain Injection)

    private func startNativeFetch(
        requestId: String,
        urlString: String,
        method: String,
        headers: [String: String],
        body: String
    ) {
        let task = Task { @MainActor in
            defer { self.activeFetchTasks.removeValue(forKey: requestId) }
            guard let url = URL(string: urlString) else {
                self.callJS("window.FreeMusicDSH?.onFetchEnd(\(self.jsonLiteral(requestId)), \(self.jsonLiteral("无效的 API 地址")))")
                return
            }

            var req = URLRequest(url: url)
            req.httpMethod = method
            req.httpBody = body.data(using: .utf8)

            let keychainKey = KeychainHelper.loadAPIKey()
            for (k, v) in headers {
                if k.caseInsensitiveCompare("Authorization") == .orderedSame && v.contains("__KEYCHAIN__") {
                    guard !keychainKey.isEmpty else {
                        self.callJS("window.FreeMusicDSH?.onFetchEnd(\(self.jsonLiteral(requestId)), \(self.jsonLiteral("请先在底部「设置」中填入你的 DeepSeek API Key")))")
                        return
                    }
                    req.setValue("Bearer \(keychainKey)", forHTTPHeaderField: "Authorization")
                } else {
                    req.setValue(v, forHTTPHeaderField: k)
                }
            }

            do {
                let (bytes, response) = try await self.urlSession.bytes(for: req)
                let status = (response as? HTTPURLResponse)?.statusCode ?? 200
                self.callJS("window.FreeMusicDSH?.onFetchHead(\(self.jsonLiteral(requestId)), \(status))")

                if !(200...299).contains(status) {
                    var errData = Data()
                    for try await byte in bytes {
                        errData.append(byte)
                        if errData.count > 2048 { break }
                    }
                    let errText = String(data: errData, encoding: .utf8) ?? "HTTP \(status)"
                    self.callJS("window.FreeMusicDSH?.onFetchChunk(\(self.jsonLiteral(requestId)), \(self.jsonLiteral(errText)))")
                    self.callJS("window.FreeMusicDSH?.onFetchEnd(\(self.jsonLiteral(requestId)))")
                    return
                }

                // Stream SSE lines immediately back to DSH DeepSeekMobileAdapter
                for try await line in bytes.lines {
                    if Task.isCancelled { break }
                    let chunk = line + "\n"
                    self.callJS("window.FreeMusicDSH?.onFetchChunk(\(self.jsonLiteral(requestId)), \(self.jsonLiteral(chunk)))")
                }
                self.callJS("window.FreeMusicDSH?.onFetchEnd(\(self.jsonLiteral(requestId)))")
            } catch {
                if !Task.isCancelled {
                    print("[DSHWebViewBridge] NativeFetch error: \(error.localizedDescription)")
                    self.callJS("window.FreeMusicDSH?.onFetchEnd(\(self.jsonLiteral(requestId)), \(self.jsonLiteral(error.localizedDescription)))")
                }
            }
        }
        activeFetchTasks[requestId] = task
    }

    private func callJS(_ script: String) {
        webView?.evaluateJavaScript("void (\(script))") { _, error in
            if let error {
                print("[DSHWebViewBridge] JS eval error: \(error.localizedDescription)")
            }
        }
    }

    private func jsonLiteral(_ value: Any) -> String {
        if let str = value as? String {
            if let data = try? JSONEncoder().encode(str),
               let encoded = String(data: data, encoding: .utf8) {
                return encoded
            }
            return "\"\""
        }
        if JSONSerialization.isValidJSONObject(value),
           let data = try? JSONSerialization.data(withJSONObject: value),
           let encoded = String(data: data, encoding: .utf8) {
            return encoded
        }
        return "null"
    }
}
