import Foundation
import Network
import WebKit

/// 线路偏好（2026-09-21 念宝拍板，2026-12-21 新增国内中转）：自动 / 固定走某一条。
/// 固定 = 用户说了算，App 绝不自己变心；那条不通由重试页让用户自己扳道岔。
enum RoutePreference: String, CaseIterable, Identifiable {
    case auto
    case lan
    case cn
    case cf
    case ts

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .auto: return "自动"
        case .lan:  return "在家"
        case .cn:   return "国内中转"
        case .cf:   return "隧道"
        case .ts:   return "Tailscale"
        }
    }
}

/// 网络层：候选 URL 探测 + 统一基址。
/// 家里直连局域网，出门优先走国内中转（阿里云），CF 隧道兜底；Tailscale 仅保留手动选择。
@MainActor
final class APIClient: ObservableObject {
    static let shared = APIClient()

    struct Candidate {
        let key: String        // "lan" / "cn" / "cf" / "ts"（与 RoutePreference.rawValue 同串）
        let url: URL
        var token: String?     // 走外网隧道/中转时需要 X-Aion-Token
    }

    private struct PathSignature: Equatable {
        let satisfied: Bool
        let hasWifiOrWired: Bool
        let hasCellular: Bool

        init(_ path: NWPath) {
            satisfied = (path.status == .satisfied)
            let ifaces = path.availableInterfaces
            hasWifiOrWired = ifaces.contains(where: { $0.type == .wifi || $0.type == .wiredEthernet })
                || path.usesInterfaceType(.wifi)
                || path.usesInterfaceType(.wiredEthernet)
            hasCellular = ifaces.contains(where: { $0.type == .cellular })
                || path.usesInterfaceType(.cellular)
        }
    }

    /// 当前采纳的基址（WebView/健康/定位/监管共用）
    @Published private(set) var baseURL: URL
    /// 当前候选的凭证（国内中转/CF 隧道槽位才有；上传器拼 X-Aion-Token 头用）
    private(set) var currentToken: String?
    /// 基址切换回调（(url, urgent, manual) -> WebModel 决定立即切换还是空闲后无感切换）
    var onBaseURLChanged: ((URL, Bool, Bool) -> Void)?
    /// 锁定线路探不通 → 通知壳层弹重试页（2026-10-25）。
    var onLockedRouteUnreachable: (() -> Void)?
    private var lastUnreachableNotifyAt: Date = .distantPast

    private static let cacheKey = "aion_base_url"
    private static let prefKey = "aion_route_preference"
    private static let probeThrottle: TimeInterval = 30
    private static let verifyWindow: TimeInterval = 30 * 60
    /// 自动模式「升回更优线路」节流：WiFi 边缘抖动不要来回切
    private static let upgradeThrottle: TimeInterval = 120
    private static let pingPath = "/api/network-check/ping"

    /// 探针专用会话（2026-10-27）：不复用 URLSession.shared，避免被后台长轮询队列拖慢。
    private static let probeSession: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 4.5
        cfg.timeoutIntervalForResource = 5.5
        cfg.waitsForConnectivity = false
        cfg.urlCache = nil
        cfg.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        cfg.httpMaximumConnectionsPerHost = 2
        return URLSession(configuration: cfg)
    }()

    /// 全量候选（含手动 Tailscale）：家里 LAN → 国内中转 → CF 隧道 → Tailscale。
    private static var allCandidates: [Candidate] {
        var list: [Candidate] = [
            Candidate(key: "lan", url: URL(string: "http://192.168.3.218:8080")!),
        ]
        if let cnURL = cnURLFromBundle() {
            list.append(Candidate(key: "cn", url: cnURL, token: tunnelTokenFromBundle()))
        }
        list.append(Candidate(
            key: "cf",
            url: URL(string: "https://api-5d158ee9.kuriyu.love")!,
            token: tunnelTokenFromBundle()
        ))
        list.append(Candidate(key: "ts", url: URL(string: "http://100.73.222.35:8080")!))
        return list
    }

    /// 自动模式候选：家里 LAN → 国内中转 → CF 隧道（默认跳过通常未开的 Tailscale，省去 5s 死等）。
    private static var autoCandidates: [Candidate] {
        allCandidates.filter { $0.key != "ts" }
    }

    /// 生效候选：固定偏好只留那一条；自动返回 autoCandidates
    static var candidates: [Candidate] {
        let pref = preference
        guard pref != .auto else { return autoCandidates }
        let picked = allCandidates.filter { $0.key == pref.rawValue }
        return picked.isEmpty ? autoCandidates : picked
    }

    /// 用户选的线路（持久化，重启不丢）
    static var preference: RoutePreference {
        get { RoutePreference(rawValue: UserDefaults.standard.string(forKey: prefKey) ?? "") ?? .auto }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: prefKey) }
    }

    private static func tunnelTokenFromBundle() -> String? {
        guard let v = Bundle.main.object(forInfoDictionaryKey: "AION_TUNNEL_TOKEN") as? String else { return nil }
        let trimmed = v.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.hasPrefix("$(") else { return nil }
        return trimmed
    }

    private static func cnURLFromBundle() -> URL? {
        guard let raw = Bundle.main.object(forInfoDictionaryKey: "AION_CN_HOST") as? String else { return nil }
        let host = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !host.isEmpty, !host.hasPrefix("$("), !host.contains("://") else { return nil }
        return URL(string: "https://\(host)")
    }

    private let monitor = NWPathMonitor()
    private let monitorQueue = DispatchQueue(label: "aion.apiclient.path")
    private var lastPathSignature: PathSignature?
    private var pathDebounceTask: Task<Void, Never>?
    private var lastProbeAt: Date = .distantPast
    private var lastVerifiedAt: Date = .distantPast
    private var lastSwitchAt: Date = .distantPast
    private var probeTask: Task<Void, Never>?

    private init() {
        let pref = Self.preference
        if pref != .auto, let fixed = Self.allCandidates.first(where: { $0.key == pref.rawValue }) {
            baseURL = fixed.url
            currentToken = fixed.token
        } else if let cached = UserDefaults.standard.string(forKey: Self.cacheKey),
                  let url = URL(string: cached),
                  let cand = Self.allCandidates.first(where: { $0.url == url }) {
            // 仅恢复仍在候选列表中的基址（如自动模式从 TS 升级到 CN）
            if pref == .auto && cand.key == "ts" {
                baseURL = Self.candidates[0].url
                currentToken = Self.candidates[0].token
            } else {
                baseURL = cand.url
                currentToken = cand.token
            }
        } else {
            baseURL = Self.candidates[0].url
            currentToken = Self.candidates[0].token
        }
        lastPathSignature = PathSignature(monitor.currentPath)
        // 事件驱动网络变化监听：仅当接口指纹（是否断网 / 有无 WiFi / 有无蜂窝）真正改变时才重探，
        // 彻底消除在家 WiFi 微抖每 10~30 秒无意义重探（2026-12-21 对齐上游 AutoRoute）。
        monitor.pathUpdateHandler = { [weak self] path in
            let sig = PathSignature(path)
            Task { @MainActor [weak self] in
                self?.handlePathChange(sig)
            }
        }
        monitor.start(queue: monitorQueue)
    }

    private func handlePathChange(_ sig: PathSignature) {
        guard lastPathSignature != sig else { return }
        lastPathSignature = sig
        pathDebounceTask?.cancel()
        guard sig.satisfied else { return }
        // 250ms 合并连续路径事件（如切网瞬间先断后连）
        pathDebounceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard let self, !Task.isCancelled else { return }
            self.lastProbeAt = .distantPast
            self.probeIfNeeded(bypassVerifyWindow: true)
        }
    }

    /// App 启动时调用：种好隧道 Cookie，并结合当前网络状态快速选路
    func start() {
        if let cand = Self.allCandidates.first(where: { $0.url == baseURL }) {
            installTunnelCookie(cand) {}
        }
        probeIfNeeded(bypassVerifyWindow: false)
    }

    /// 回到前台时调用：如果当前不在最优候选或距离上次验证较久，做一次轻探
    func onAppBecameActive() {
        if let best = orderedCandidatesForCurrentPath().first, best.url != baseURL {
            probeIfNeeded(bypassVerifyWindow: true)
            return
        }
        if Date().timeIntervalSince(lastVerifiedAt) >= 120 {
            probeIfNeeded(bypassVerifyWindow: true)
        }
    }

    /// 任一请求成功后调用：固化当前基址、刷新验证时钟。
    /// 只有当前不在最优候选时才借机轻探（30s 节流），已在最优候选（例如在家 LAN）零额外探测。
    func markVerified() {
        lastVerifiedAt = Date()
        if let best = orderedCandidatesForCurrentPath().first, best.url != baseURL {
            probeIfNeeded(bypassVerifyWindow: true)
        }
    }

    /// 请求失败时调用：触发一次探测（30 秒节流保护）
    func noteFailure() { probeIfNeeded(bypassVerifyWindow: true) }

    /// 手动切换线路（设置页 / 重试页调用）：**先探路再切**，结果立即生效（manual=true）。
    func requestPreference(_ pref: RoutePreference) async -> [String: Any] {
        let previous = Self.preference
        if pref == .auto {
            Self.preference = .auto
            lastProbeAt = .distantPast
            probeTask?.cancel()
            let switched = await probeAndAdopt(manualTrigger: true)
            if !switched {
                onBaseURLChanged?(baseURL, true, true)
            }
            return ["ok": true, "preference": RoutePreference.auto.rawValue, "message": ""]
        }
        guard let candidate = Self.allCandidates.first(where: { $0.key == pref.rawValue }) else {
            return ["ok": false, "preference": previous.rawValue, "message": "未知线路"]
        }
        let reachable = await probe(candidate)
        guard reachable else {
            Self.preference = previous
            let hint = (pref == .ts) ? "（Tailscale 开没开？）" : ""
            AionLogger.shared.log("apiclient routeReject \(pref.rawValue) unreachable")
            return ["ok": false, "preference": previous.rawValue,
                    "message": "「\(pref.displayName)」现在连不上\(hint)，没切过去"]
        }
        Self.preference = pref
        lastProbeAt = .distantPast
        probeTask?.cancel()
        AionLogger.shared.log("apiclient setPreference \(pref.rawValue) reachable=1 base=\(baseURL.absoluteString)")
        if candidate.url == baseURL {
            installTunnelCookie(candidate) { [weak self] in
                Task { @MainActor [weak self] in
                    self?.onBaseURLChanged?(candidate.url, true, true)
                }
            }
        } else {
            adopt(candidate, urgent: true, manual: true)
        }
        return ["ok": true, "preference": pref.rawValue, "message": ""]
    }

    /// 给网页设置页读的线路状态
    func routeInfo() -> [String: Any] {
        let visibleCases = RoutePreference.allCases.filter { pref in
            if pref == .cn { return Self.cnURLFromBundle() != nil }
            return true
        }
        return [
            "preference": Self.preference.rawValue,
            "base": baseURL.absoluteString,
            "options": visibleCases.map {
                ["value": $0.rawValue, "name": $0.displayName]
            },
        ]
    }

    /// WebView 加载失败：跳过当前候选，探测其余候选，返回可用 URL（全不通返回 nil）
    func retryAfterFailure() async -> URL? {
        probeTask?.cancel()
        guard Self.preference == .auto else { return nil }
        let ordered = orderedCandidatesForCurrentPath().filter { $0.url != baseURL }
        for candidate in ordered {
            if await probe(candidate) {
                adopt(candidate, urgent: true, manual: false, notify: false)
                return candidate.url
            }
        }
        return nil
    }

    /// 各上传器拼 endpoint 用（基址切换后自动跟新）
    func url(for path: String) -> URL {
        baseURL.appendingPathComponent(path)
    }

    /// 换基址时保留当前页面路径（/chat 换路后还在 /chat，不踢回桌面）。
    func urlPreservingPath(from current: URL?, base: URL) -> URL {
        guard let current,
              let scheme = current.scheme?.lowercased(), scheme == "http" || scheme == "https",
              var comps = URLComponents(url: base, resolvingAgainstBaseURL: false),
              let cur = URLComponents(url: current, resolvingAgainstBaseURL: false) else {
            return base
        }
        comps.path = cur.path.isEmpty ? "/" : cur.path
        comps.query = cur.query
        comps.fragment = cur.fragment
        return comps.url ?? base
    }

    /// 兼容网页传入的路由子路径（如 /chatroom、/health）
    func urlForRoutePath(_ routePath: String?, fallbackCurrent: URL?, base: URL) -> URL {
        if let raw = routePath?.trimmingCharacters(in: .whitespacesAndNewlines),
           !raw.isEmpty,
           raw.hasPrefix("/"),
           let comps = URLComponents(string: raw),
           var baseComps = URLComponents(url: base, resolvingAgainstBaseURL: false) {
            baseComps.path = comps.path.isEmpty ? "/" : comps.path
            baseComps.query = comps.query
            baseComps.fragment = comps.fragment
            if let built = baseComps.url {
                return built
            }
        }
        return urlPreservingPath(from: fallbackCurrent, base: base)
    }

    /// 同源判定（scheme + host + effectivePort）
    static func sameOrigin(_ a: URL?, _ b: URL?) -> Bool {
        guard let a, let b,
              let sa = a.scheme?.lowercased(), let sb = b.scheme?.lowercased(),
              let ha = a.host?.lowercased(), let hb = b.host?.lowercased() else { return false }
        let pa = a.port ?? (sa == "https" ? 443 : 80)
        let pb = b.port ?? (sb == "https" ? 443 : 80)
        return sa == sb && ha == hb && pa == pb
    }

    /// 手动重试用：清掉 30 秒节流，立刻探一轮。
    func forceProbe() {
        lastProbeAt = .distantPast
        lastUnreachableNotifyAt = .distantPast
        probeIfNeeded(bypassVerifyWindow: true)
    }

    private func probeIfNeeded(bypassVerifyWindow: Bool) {
        let now = Date()
        guard now.timeIntervalSince(lastProbeAt) >= Self.probeThrottle else { return }
        if !bypassVerifyWindow, now.timeIntervalSince(lastVerifiedAt) < Self.verifyWindow { return }
        lastProbeAt = now
        probeTask?.cancel()
        probeTask = Task { [weak self] in
            await self?.probeAndAdopt(manualTrigger: false)
        }
    }

    /// 并行探测当前路径的生效候选；一旦确定最高优先级可达候选（且其之前的所有更高顺位均已得出 false），
    /// 立刻取消慢候选并采纳，不再傻等超时（2026-12-21）。
    @discardableResult
    private func probeAndAdopt(manualTrigger: Bool) async -> Bool {
        let ordered = orderedCandidatesForCurrentPath()
        guard !ordered.isEmpty else { return false }
        let currentURL = baseURL
        let currentInOrdered = ordered.contains(where: { $0.url == currentURL })

        let results: [URL: Bool] = await withTaskGroup(of: (Candidate, Bool).self) { group in
            for c in ordered {
                group.addTask {
                    let first = await self.probe(c)
                    // 仅当当前线路仍在有效网络列表里（如连着 WiFi 的 LAN）才给一次 0.6s 补考，
                    // 纯蜂窝出门时 LAN 已被剔出 ordered，0ms 直接跳过。
                    if !first && c.url == currentURL && currentInOrdered && c.key == "lan" {
                        try? await Task.sleep(nanoseconds: 600_000_000)
                        if Task.isCancelled { return (c, false) }
                        return (c, await self.probe(c))
                    }
                    return (c, first)
                }
            }

            var resolved: [URL: Bool] = [:]
            for await (cand, ok) in group {
                resolved[cand.url] = ok
                // 检查最高顺位可达项是否已锁定（排在它前面的全部都已确定为 false）
                var allHigherFailed = true
                var winnerReady = false
                for item in ordered {
                    guard let state = resolved[item.url] else {
                        allHigherFailed = false
                        break
                    }
                    if state {
                        winnerReady = true
                        break
                    }
                }
                if winnerReady && allHigherFailed {
                    group.cancelAll()
                    break
                }
            }
            return resolved
        }

        if Task.isCancelled { return false }
        let okURLs = ordered.filter { results[$0.url] == true }.map { $0.url }
        guard let hit = ordered.first(where: { results[$0.url] == true }) else {
            notifyLockedRouteUnreachable()
            return false
        }
        AionLogger.shared.log(
            "apiclient probe ok=[\(okURLs.map { $0.absoluteString }.joined(separator: " "))] hit=\(hit.url.absoluteString) base=\(baseURL.absoluteString) pref=\(Self.preference.rawValue)"
        )
        if hit.url == baseURL { return false }
        let currentOK = currentInOrdered ? (results[baseURL] ?? false) : false

        // 升回局域网连续确认：防 2.4G 边缘假通导致来回切。
        if currentOK, hit.key == "lan", hit.url != baseURL,
           Date().timeIntervalSince(lastSwitchAt) >= Self.upgradeThrottle {
            try? await Task.sleep(nanoseconds: 600_000_000)
            guard !Task.isCancelled, await probe(hit) else {
                AionLogger.shared.log("apiclient lanUpgrade unconfirmed（抖动），保持 \(baseURL.absoluteString)")
                return false
            }
        }
        return adoptIfAllowed(hit, currentOK: currentOK, ordered: ordered, manual: manualTrigger)
    }

    private func notifyLockedRouteUnreachable() {
        guard Self.preference != .auto else { return }
        guard Date().timeIntervalSince(lastUnreachableNotifyAt) >= 30 else { return }
        lastUnreachableNotifyAt = Date()
        AionLogger.shared.log("apiclient lockedRouteUnreachable pref=\(Self.preference.rawValue)")
        onLockedRouteUnreachable?()
    }

    /// 重试页用：把所有候选（含 Tailscale / 国内中转 / CF）并行探一遍亮绿点。
    func probeAvailability() async -> [String: Bool] {
        let all = Self.allCandidates
        return await withTaskGroup(
            of: (String, Bool).self, returning: [String: Bool].self
        ) { group in
            for c in all { group.addTask { (c.key, await self.probe(c)) } }
            var out: [String: Bool] = [:]
            for await r in group { out[r.0] = r.1 }
            return out
        }
    }

    /// 采纳裁决：
    /// ① 固定线路：探到就切（紧急立即切）
    /// ② 自动且当前已断（!currentOK）：紧急切换（空闲检测后切，绝不打断打字/通话）
    /// ③ 自动且当前仍通（currentOK）：仅升回更高优线路（如回家升回 LAN 或从 CF 恢复到国内中转）才允许切，
    ///    且标记 urgent=false，交给壳层等到下次空闲回前台时无感切换（2 分钟节流）。
    @discardableResult
    private func adoptIfAllowed(
        _ hit: Candidate,
        currentOK: Bool,
        ordered: [Candidate],
        manual: Bool
    ) -> Bool {
        if Self.preference != .auto {
            adopt(hit, urgent: true, manual: manual)
            return true
        }
        if currentOK {
            let hitIdx = ordered.firstIndex(where: { $0.url == hit.url }) ?? Int.max
            let curIdx = ordered.firstIndex(where: { $0.url == baseURL }) ?? Int.max
            guard (hit.key == "lan" || hit.key == "cn"),
                  hitIdx < curIdx,
                  Date().timeIntervalSince(lastSwitchAt) >= Self.upgradeThrottle else {
                return false
            }
            adopt(hit, urgent: manual, manual: manual)
            return true
        }
        adopt(hit, urgent: true, manual: manual)
        return true
    }

    /// 候选顺序（2026-12-21）：
    /// - 固定偏好：仅返回指定那一条；
    /// - 自动模式 + 纯蜂窝（无 WiFi/有线接口）：直接剔除 LAN，0ms 秒切户外线 [cn, cf]；
    /// - 自动模式 + 含 WiFi/有线接口：保留 [lan, cn, cf]，兼容 iOS「无线局域网助理」。
    private func orderedCandidatesForCurrentPath() -> [Candidate] {
        guard Self.preference == .auto else { return Self.candidates }
        let sig = lastPathSignature ?? PathSignature(monitor.currentPath)
        if !sig.hasWifiOrWired && sig.hasCellular {
            return Self.autoCandidates.filter { $0.key != "lan" }
        }
        return Self.autoCandidates
    }

    /// GET /api/network-check/ping：11 字节极轻探针（no-store），2xx 即胜出
    private func probe(_ candidate: Candidate) async -> Bool {
        let url = candidate.url.appendingPathComponent(Self.pingPath)
        var request = URLRequest(url: url)
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        switch candidate.key {
        case "lan": request.timeoutInterval = 1.2
        case "cn":  request.timeoutInterval = 3.0
        case "ts":  request.timeoutInterval = 3.0
        default:    request.timeoutInterval = 4.5
        }
        if let token = candidate.token {
            request.setValue(token, forHTTPHeaderField: "X-Aion-Token")
        }
        do {
            let (_, response) = try await Self.probeSession.data(for: request)
            return (response as? HTTPURLResponse).map { (200..<300).contains($0.statusCode) } ?? false
        } catch {
            return false
        }
    }

    private func adopt(_ candidate: Candidate, urgent: Bool, manual: Bool, notify: Bool = true) {
        AionLogger.shared.log(
            "apiclient adopt base=\(candidate.url.absoluteString) (prev=\(baseURL.absoluteString)) pref=\(Self.preference.rawValue) urgent=\(urgent ? 1 : 0)"
        )
        currentToken = candidate.token
        lastVerifiedAt = Date()
        if candidate.url == baseURL {
            installTunnelCookie(candidate) {}
            return
        }
        lastSwitchAt = Date()
        baseURL = candidate.url
        UserDefaults.standard.set(candidate.url.absoluteString, forKey: Self.cacheKey)
        installTunnelCookie(candidate) { [weak self] in
            guard notify else { return }
            Task { @MainActor [weak self] in
                self?.onBaseURLChanged?(candidate.url, urgent, manual)
            }
        }
    }

    /// 采纳国内中转/隧道候选后种 Cookie：secure、根路径、30 天（auth_request 认 AionToken）
    private func installTunnelCookie(_ candidate: Candidate, completion: @escaping () -> Void) {
        guard candidate.url.scheme == "https",
              let host = candidate.url.host,
              let token = candidate.token else {
            completion()
            return
        }
        let props: [HTTPCookiePropertyKey: Any] = [
            .domain: host,
            .path: "/",
            .name: "AionToken",
            .value: token,
            .secure: "TRUE",
            HTTPCookiePropertyKey(rawValue: "SameSite"): "None",
            .expires: Date().addingTimeInterval(30 * 24 * 3600),
        ]
        guard let cookie = HTTPCookie(properties: props) else {
            completion()
            return
        }
        HTTPCookieStorage.shared.setCookie(cookie)
        WKWebsiteDataStore.default().httpCookieStore.setCookie(cookie) {
            completion()
        }
    }
}
