import SwiftUI
import WebKit
import AVFoundation

/// Aion 壳状态：连接失败时显示重试页
final class WebModel: ObservableObject {
    /// 2026-10-25：改成全局单例——App 层也要能把 failed 置起来：
    /// 锁定线路探不通时立刻弹重试页（旧行为是壳层根本拿不到这个状态，
    /// 页面是家里加载好的，断网后没有任何导航失败回调，只能卡到回家）。
    static let shared = WebModel()
    private init() {}

    @Published var failed = false
    weak var webView: WKWebView?
    var isAppActive: Bool = true
    var isPageLoaded: Bool = false
    var pendingRouteURL: URL?
    private var idleRetryTask: Task<Void, Never>?
    // 重载冷却（2026-08-25 频闪修复）：WebKit 在 provisional 导航失败后
    // 自带 reload-frame 恢复，delegate 再无条件 load/reload 会形成无限重载
    // 循环（Apple 论坛确认的经典模式）——两次恢复/重载之间至少间隔数秒。
    var lastRecoverAt: Date = .distantPast
    var lastReloadAt: Date = .distantPast

    func retry() {
        failed = false
        webView?.reload()
        // 2026-10-25：手动重试也顺手重探一次——否则锁定线路时 30 秒节流会挡住
        // 下一轮判定，用户点了「重试」还得干等半分钟才知道到底通没通。
        Task { @MainActor in APIClient.shared.forceProbe() }
    }

    /// 换线路（重试页按钮 / 设置页走桥）：先探路再切。
    /// 成功返回 nil（页面会自己重载）；失败返回给用户看的原因。
    /// @MainActor：APIClient 是主隔离类，从 nonisolated 上下文调会被编译器拒
    @MainActor
    func switchRoute(_ pref: RoutePreference) async -> String? {
        let result = await APIClient.shared.requestPreference(pref)
        if (result["ok"] as? Bool) == false {
            return (result["message"] as? String) ?? "这条线路现在连不上"
        }
        return nil
    }

    /// 线路切换入口（2026-12-21 对齐上游 AutoRoute）：
    /// - manual=true：用户手动点击切换，立刻更新注入脚本并重载；
    /// - !isAppActive 或 (!urgent && isPageLoaded)：暂存到 pendingRouteURL，等下次空闲回前台无感切换；
    /// - urgent && isPageLoaded：先查 canAionAutoSwitchRoute()，空闲即切，忙则暂存并温和复查。
    @MainActor
    func applyRouteSwitch(to url: URL, urgent: Bool, manual: Bool) {
        guard let webView else { return }
        if !manual && APIClient.sameOrigin(webView.url, url) {
            pendingRouteURL = nil
            idleRetryTask?.cancel()
            return
        }
        if manual {
            performWebViewSwitch(to: url, routePathOverride: nil)
            return
        }
        if !isAppActive {
            pendingRouteURL = url
            AionLogger.shared.log("webview deferSwitch(bg) \(url.absoluteString)")
            return
        }
        if !urgent && isPageLoaded {
            pendingRouteURL = url
            AionLogger.shared.log("webview deferSwitch(idle) \(url.absoluteString)")
            return
        }
        if !isPageLoaded {
            performWebViewSwitch(to: url, routePathOverride: nil)
            return
        }
        Task { @MainActor in
            let state = await self.queryRouteSwitchState()
            if state.canSwitch {
                self.performWebViewSwitch(to: url, routePathOverride: state.routePath)
            } else {
                self.pendingRouteURL = url
                AionLogger.shared.log("webview deferSwitch(busy) \(url.absoluteString)")
                self.scheduleIdleRetry(for: url)
            }
        }
    }

    /// 回到前台时检查是否有挂起的待切线路；返回是否已执行重载。
    @MainActor
    func processPendingRouteOnResume() async -> Bool {
        guard let pending = pendingRouteURL else { return false }
        guard let webView else { return false }
        if APIClient.sameOrigin(webView.url, pending) {
            pendingRouteURL = nil
            idleRetryTask?.cancel()
            return false
        }
        let state = await queryRouteSwitchState()
        guard state.canSwitch else {
            scheduleIdleRetry(for: pending)
            return false
        }
        performWebViewSwitch(to: pending, routePathOverride: state.routePath)
        return true
    }

    /// 回到前台后自动检查并补连 WS、同步最新对话/聊天室（对齐上游 ForegroundResumeSyncScript）。
    @MainActor
    func runForegroundResumeSync() {
        guard let webView, isPageLoaded else { return }
        let js = """
        (function(){
          try {
            function syncMsgs(w){ try{ w && typeof w.onAionNativeMessages==='function' && w.onAionNativeMessages(); }catch(e){} }
            syncMsgs(window);
            document.querySelectorAll('iframe').forEach(function(f){ syncMsgs(f.contentWindow); });
            function checkSock(w){ try{ w && typeof w.aionCheckSocket==='function' && w.aionCheckSocket(); }catch(e){} }
            checkSock(window);
            document.querySelectorAll('iframe').forEach(function(f){ checkSock(f.contentWindow); });
            var needsReconnect = (typeof ws === 'undefined' || !ws || ws.readyState !== 1);
            if (typeof window.aionCheckSocket !== 'function' && needsReconnect && typeof connectWS === 'function') {
              connectWS();
            }
            setTimeout(function(){
              try {
                if (typeof refreshCurrentConversationFromServer === 'function') {
                  refreshCurrentConversationFromServer({scroll:true, reason:'ios_resume'});
                }
                function refreshChatroom(win){
                  try {
                    if (win && typeof win.refreshCurrentChatroomFromServer === 'function') {
                      win.refreshCurrentChatroomFromServer({scroll:true, reason:'ios_resume'});
                    }
                  } catch(e){}
                }
                refreshChatroom(window);
                document.querySelectorAll('iframe').forEach(function(frame){
                  refreshChatroom(frame.contentWindow);
                });
              } catch(e){}
            }, 300);
          } catch(e){}
        })();
        """
        webView.evaluateJavaScript(js, completionHandler: nil)
    }

    @MainActor
    private func scheduleIdleRetry(for targetURL: URL) {
        idleRetryTask?.cancel()
        idleRetryTask = Task { @MainActor [weak self] in
            for _ in 0..<5 {
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                guard let self, !Task.isCancelled else { return }
                guard self.isAppActive,
                      let pending = self.pendingRouteURL,
                      pending == targetURL else { return }
                let state = await self.queryRouteSwitchState()
                if state.canSwitch {
                    self.performWebViewSwitch(to: pending, routePathOverride: state.routePath)
                    return
                }
            }
        }
    }

    @MainActor
    private func queryRouteSwitchState() async -> (canSwitch: Bool, routePath: String?) {
        guard let webView, isPageLoaded else { return (true, nil) }
        let js = """
        (function(){
          try {
            return JSON.stringify({
              can: typeof window.canAionAutoSwitchRoute === 'function' ? !!window.canAionAutoSwitchRoute() : true,
              path: typeof window.getAionCurrentRoutePath === 'function' ? String(window.getAionCurrentRoutePath() || '') : ''
            });
          } catch(e) {
            return JSON.stringify({can:true, path:''});
          }
        })()
        """
        do {
            let raw = try await webView.evaluateJavaScript(js)
            guard let str = raw as? String,
                  let data = str.data(using: .utf8),
                  let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return (true, nil)
            }
            let can = (obj["can"] as? Bool) ?? true
            let path = obj["path"] as? String
            return (can, path)
        } catch {
            return (true, nil)
        }
    }

    @MainActor
    private func performWebViewSwitch(to url: URL, routePathOverride: String?) {
        guard let webView else { return }
        pendingRouteURL = nil
        idleRetryTask?.cancel()
        let controller = webView.configuration.userContentController
        controller.removeAllUserScripts()
        controller.addUserScript(WKUserScript(
            source: AionJSBridge.injectScript
                .replacingOccurrences(of: "{{AION_TOKEN}}", with: APIClient.shared.currentToken ?? ""),
            injectionTime: .atDocumentStart,
            forMainFrameOnly: false
        ))
        let target = APIClient.shared.urlForRoutePath(routePathOverride, fallbackCurrent: webView.url, base: url)
        isPageLoaded = false
        failed = false
        AionLogger.shared.log("webview routeReload \(target.absoluteString) (from \(webView.url?.absoluteString ?? "nil"))")
        webView.load(URLRequest(url: target))
    }
}

/// 2026-11-15：去掉 iOS 给「网页输入框」自带的键盘工具条（^ v ✓，inputAccessoryView）。
/// 念宝对比微信（原生输入框没有这条）后确认不要；它同时也是键盘上方那层灰蓝色系统材质的来源。
/// WebKit 允许子类化 WKWebView 并重写 inputAccessoryView（iOS 13+ 官方允许的玩法，
/// RN WebView 的 hideKeyboardAccessoryView 同原理）。
/// ⚠️ 若未来 iOS 改成从内部 WKContentView 取 accessory 导致失效，再考虑 swizzle 方案。
final class AionWKWebView: WKWebView {
    override var inputAccessoryView: UIView? { nil }
}

struct AionWebView: UIViewRepresentable {
    @ObservedObject var model: WebModel

    func makeUIView(context: Context) -> WKWebView {
        // 音频会话：播放类，静音开关不挡音乐（对齐安卓 USAGE_ALARM 精神）
        // 2026-10-24：必须 .mixWithOthers —— 网页的提示音/消息音不能抢走抖音、微信的音频焦点。
        // 旧版没加这个选项：5 秒的哨兵提示音一响就把别的 App 掐掉，而且会话从不 setActive(false)，
        // 播完焦点也不还，体感就是「播完没结束」。
        try? AVAudioSession.sharedInstance().setCategory(
            .playback, mode: .default, options: [.mixWithOthers])
        try? AVAudioSession.sharedInstance().setActive(true)

        let config = WKWebViewConfiguration()
        // 解锁语音/视频：内联播放 + 不要求用户手势 + 画中画
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []
        config.allowsPictureInPictureMediaPlayback = true
        // JS 桥：全 frame 注入（健康/定位/监管是聊天页 iframe 子页，也要桥）。
        // {{AION_TOKEN}} 替换为当前候选的隧道 token（CF 下 fetch/XHR 补头用）
        config.userContentController.addUserScript(
            WKUserScript(
                source: AionJSBridge.injectScript
                    .replacingOccurrences(of: "{{AION_TOKEN}}", with: APIClient.shared.currentToken ?? ""),
                injectionTime: .atDocumentStart,
                forMainFrameOnly: false
            )
        )
        config.userContentController.add(context.coordinator, name: AionJSBridge.handlerName)
        let webView = AionWKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = context.coordinator
        webView.uiDelegate = context.coordinator
        webView.allowsBackForwardNavigationGestures = true
        // 2026-11-15 iOS 适配：安卓壳是 edge-to-edge（WebViewActivity:
        // WindowCompat.setDecorFitsSystemWindows(false) + 状态栏/导航栏透明），
        // iOS 壳原先被 SwiftUI 安全区框住 → 屏幕上下露出 App 白底（念宝的「白框」）。
        // 这里对齐安卓：WebView 铺满全屏 + UIScrollView 不再叠加安全区 inset，
        // 避让全部交给网页自己的 env(safe-area-inset-*)（chat.html 有 viewport-fit=cover）。
        // ⚠️ 配合 ContentView 里 AionWebView 的 .ignoresSafeArea()，缺一个都会再露白边。
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        model.webView = webView
        AionJSBridge.shared.webView = webView
        // 基址切换回调在 App 层（AionIOSApp.swift）注册：候选切换 → load 新基址。
        // 页面直接加载远程基址（2026-08-25 回滚网页打包：aionres 本地 scheme
        // 在 iOS 26 上平台坑太多，恢复远程加载 + 网络层缓存提速）
        webView.load(URLRequest(url: APIClient.shared.baseURL))
        return webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        var parent: AionWebView

        init(parent: AionWebView) { self.parent = parent }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            AionLogger.shared.log("webview didFinish url=\(webView.url?.absoluteString ?? "nil")")
            // 白屏排查：原生直接读页面运行时状态（不依赖注入脚本自报）
            webView.evaluateJavaScript("""
            (function(){
              var mb = '?';
              try { mb = typeof window.webkit.messageHandlers.aionBridge; } catch(e) { mb = 'err'; }
              return {
                hasBridge: typeof window.__aionBridgeDispatch === 'function',
                hasAionBle: typeof window.AionBle === 'object',
                msgHandler: mb
              };
            })()
            """) { result, _ in
                if let d = result as? [String: Any] {
                    AionLogger.shared.log("page state: bridge=\(d["hasBridge"] ?? "?") ble=\(d["hasAionBle"] ?? "?") mb=\(d["msgHandler"] ?? "?")")
                } else {
                    AionLogger.shared.log("page state read failed: \(String(describing: result))")
                }
            }
            Task { @MainActor in
                self.parent.model.isPageLoaded = true
                self.parent.model.failed = false
                APIClient.shared.markVerified()
            }
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            // 用户主动点链接造成的取消不算失败
            guard (error as NSError).code != NSURLErrorCancelled else { return }
            AionLogger.shared.log("webview didFail url=\(webView.url?.absoluteString ?? "nil") err=\((error as NSError).code)")
            DispatchQueue.main.async { self.parent.model.failed = true }
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            guard (error as NSError).code != NSURLErrorCancelled else { return }
            AionLogger.shared.log("webview didFailProvisional url=\(webView.url?.absoluteString ?? "nil") err=\((error as NSError).code)")
            Task { @MainActor in
                self.parent.model.isPageLoaded = false
                // 基址挂了：跳过当前候选，探测下一个（家里 LAN → 国内中转 → CF 自动切换）。
                // 固定线路时 retryAfterFailure 返回 nil（不偷偷换线）→ 显示重试页让用户自己选。
                if let url = await APIClient.shared.retryAfterFailure() {
                    self.parent.model.applyRouteSwitch(to: url, urgent: true, manual: false)
                } else {
                    self.parent.model.failed = true
                }
            }
        }

        /// WebContent 进程被系统回收（长聊天吃内存 OOM）→ 白屏兜底：原地重载
        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            AionLogger.shared.log("webview contentProcessTerminated url=\(webView.url?.absoluteString ?? "nil")")
            webView.reload()
        }

        // 网页里的 alert/confirm 弹窗
        func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping () -> Void) {
            let alert = UIAlertController(title: nil, message: message, preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: "好", style: .default) { _ in completionHandler() })
            Self.present(alert, on: webView)
        }

        func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (Bool) -> Void) {
            let alert = UIAlertController(title: nil, message: message, preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: "取消", style: .cancel) { _ in completionHandler(false) })
            alert.addAction(UIAlertAction(title: "确定", style: .default) { _ in completionHandler(true) })
            Self.present(alert, on: webView)
        }

        // 同步桥通道：网页 prompt('__aion_sync:...') → 原生同步返回
        // （WKWebView 无原生同步 JS 桥，getFrame/capture/stopRecord 契约要求同步字符串）
        func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String, defaultText: String?, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (String?) -> Void) {
            if prompt.hasPrefix("__aion_sync:") {
                completionHandler(AionSyncChannel.handle(prompt))
                return
            }
            completionHandler(nil)
        }

        // target=_blank 链接：在当前页打开（不另开新窗口）
        func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
            if let url = navigationAction.request.url {
                webView.load(URLRequest(url: url))
            }
            return nil
        }

        // 网页媒体权限代理：HTTPS 隧道域下免重复弹窗
        @available(iOS 15.0, *)
        func webView(
            _ webView: WKWebView,
            requestMediaCapturePermissionFor origin: WKSecurityOrigin,
            initiatedByFrame frame: WKFrameInfo,
            type: WKMediaCaptureType,
            decisionHandler: @escaping (WKPermissionDecision) -> Void
        ) {
            let allowedHost = APIClient.shared.baseURL.host?.lowercased()
            let reqHost = origin.host.lowercased()
            if reqHost == allowedHost || reqHost.hasSuffix(".kuriyu.love") || reqHost == "192.168.3.218" || reqHost == "100.73.222.35" {
                decisionHandler(.grant)
            } else {
                decisionHandler(.prompt)
            }
        }

        static func present(_ alert: UIAlertController, on webView: WKWebView) {
            var responder: UIResponder? = webView
            while let next = responder?.next {
                responder = next
                if let vc = responder as? UIViewController {
                    vc.present(alert, animated: true)
                    return
                }
            }
        }
    }
}

// 网页 → 原生消息入口（注入脚本 postMessage 到这里）
extension AionWebView.Coordinator: WKScriptMessageHandler {
    func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage
    ) {
        guard message.name == AionJSBridge.handlerName else { return }
        Task { @MainActor in
            AionJSBridge.shared.handle(message)
        }
    }
}
