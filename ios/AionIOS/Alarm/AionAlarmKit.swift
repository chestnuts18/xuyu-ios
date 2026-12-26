import Foundation
import SwiftUI
import AlarmKit
import AppIntents

/// AlarmKit 闹钟元数据。
/// AlarmKit 要求 metadata 必须给一个**具体类型**（省不成 Never），哪怕不带任何数据。
/// 不带数据 = 用系统默认闹钟外观 —— 也就意味着**不需要 widget 扩展**。
/// ⚠️ 类型必须是非隔离的（Xcode 26 若开了默认 MainActor 隔离会破坏 AlarmMetadata 一致性）。
struct AionAlarmMetadata: AlarmMetadata {
    var label: String = ""
}

/// AlarmKit 真闹钟（2026-09-22 念宝拍板，iOS 26+）
///
/// **为什么需要**：闹铃此前只有两条路 —— 网页弹窗（要页面活着）+ APNs 通知
/// （一声「叮」、30 秒上限、静音与专注模式下会被压住）。iOS 26 的 AlarmKit 让
/// 第三方 App 也能排**系统闹钟**：穿透静音与专注、锁屏全屏「停止」、**App 被杀
/// 也响**、自动同步到配对手表（手表端无需装任何东西）。
///
/// **数据流**：徐聿 `[ALARM:时间|内容]` → 服务器 schedules 表 →
/// **App 拉 `GET /api/schedules?status=active` 筛 `type == "alarm"`** → 在手机系统里
/// 登记一份。之后到点由**系统自己响**，服务器 / 网络 / App 全都不参与。
///
/// **兜底**：闹钟到点时服务器仍会推一条 APNs 通知（`apns_sender.notify_alarm`）——
/// App 被强杀、闹钟没同步上时，那是最后一层。
///
/// ⚠️ **不要加倒计时**（`secondaryButtonBehavior: .countdown` 或 `.timer`）——
/// 一旦有倒计时就**必须**补一个 Live Activity widget 扩展，那是另一摊工程。
@available(iOS 26.0, *)
@MainActor
final class AionAlarmKit {
    static let shared = AionAlarmKit()
    private init() {}

    private let storeKey = "aion_alarm_scheduled"

    private struct ServerAlarm {
        let id: String
        let triggerAt: String
        let content: String
        let snoozeCount: Int
        let originalTriggerAt: String
    }

    // MARK: - 对外入口

    /// 把服务器上的闹铃同步成系统闹钟。
    /// 触发点：App 回前台（含冷启动）、网页桥手动调用。返回同步摘要（回给网页/日志）。
    @discardableResult
    func sync(reason: String = "manual", quiet: Bool = false) async -> [String: Any] {
        var out: [String: Any] = ["supported": true, "reason": reason]
        // 入口先留痕：同步一旦被调用就必须在服务器日志里留下痕迹，
        // 「一行都没有」= 根本没跑到这儿（2026-09-22 就是靠这条定位到触发点没接上）。
        // quiet = 定时补同步（每 90 秒一次），无变化时不刷日志。
        if !quiet {
            AionLogger.shared.log("alarm sync(\(reason)) begin authState=\(AlarmManager.shared.authorizationState)")
        }

        // ① 授权：首次会弹系统询问，说明文字来自 Info.plist 的 NSAlarmKitUsageDescription
        if AlarmManager.shared.authorizationState == .notDetermined {
            do { try await AlarmManager.shared.requestAuthorization() }
            catch { AionLogger.shared.log("alarm auth error: \(error.localizedDescription)") }
        }
        let authorized = AlarmManager.shared.authorizationState == .authorized
        out["authorized"] = authorized
        guard authorized else {
            AionLogger.shared.log("alarm sync(\(reason)) skipped: authorized=false")
            return out
        }

        // ② 拉服务器闹铃
        // ⚠️ nil = 拉取失败（网络问题），此时**绝不能**走第 ③ 步 ——
        //    否则一次网络抖动就会把手机上所有系统闹钟撤掉。
        guard let items = await fetchActiveAlarms() else {
            out["error"] = "fetch failed"
            return out
        }
        out["serverCount"] = items.count
        let activeIds = Set(items.map { $0.id })

        var known = loadScheduled()
        var added = 0
        var removed = 0

        // ③ 服务器上已经没有的（已触发 / 被徐聿取消）→ 撤销手机里的系统闹钟
        //    但尚未到期的离线本地「再睡 10 分钟」闹钟保留，避免弱网/未同步完成时误撤
        let nowTs = Date().timeIntervalSince1970
        for (sid, info) in known where !activeIds.contains(sid) {
            if sid.hasPrefix("local_snooze_"), let ts = info["ts"] as? Double, ts > nowTs - 15 {
                continue
            }
            if let s = info["uuid"] as? String, let u = UUID(uuidString: s) {
                try? AlarmManager.shared.cancel(id: u)
                removed += 1
            }
            known.removeValue(forKey: sid)
        }

        // ③b 系统侧对账（2026-11-02 加）——本地登记表说「排着」，但系统里实际已经没有了
        // （iOS 升级 / 系统清理 / App 数据迁移都可能把 AlarmKit 闹钟清掉，且不通知 App）。
        // 不清掉本地记录的话，下面第 ④ 步会因为「时间没变」永远 continue —— 闹钟再也不响。
        // 2026-11-01 10:30 那次「排上了却没叫」最可疑的就是这条路径。
        //
        // ⚠️ `alarms` 是 throwing property（`try AlarmManager.shared.alarms`）。
        //    读失败时**跳过对账**，绝不能把本地记录全判死——那会在系统闹钟其实还在时
        //    把它们 cancel 掉重排，白白制造 churn（Apple 论坛说 churn 会加剧失响）。
        var systemIds: Set<UUID> = []
        var systemReadOK = true
        do {
            systemIds = Set(try AlarmManager.shared.alarms.map { $0.id })
        } catch {
            systemReadOK = false
            AionLogger.shared.log("alarm sync(\(reason)) 读系统闹钟失败，跳过对账: \(error.localizedDescription)")
        }
        var staleIds: [String] = []
        if systemReadOK {
            for (sid, info) in known {
                guard let s = info["uuid"] as? String, let u = UUID(uuidString: s) else {
                    staleIds.append(sid)  // 记录坏了，当系统里没有处理
                    continue
                }
                if !systemIds.contains(u) { staleIds.append(sid) }
            }
            for sid in staleIds { known.removeValue(forKey: sid) }
            if !staleIds.isEmpty {
                AionLogger.shared.log("alarm sync(\(reason)) 系统侧缺 \(staleIds.count) 个，重排")
            }
        }

        // ④ 登记新闹钟；时间改过的先撤旧的再重排
        for item in items {
            guard let date = Self.parseTrigger(item.triggerAt) else { continue }
            // 太近的不排（AlarmKit 对过去时间会报错），交给服务器那条兜底通知
            guard date.timeIntervalSinceNow > 10 else { continue }
            let ts = date.timeIntervalSince1970
            if let prev = known[item.id], let p = prev["ts"] as? Double, abs(p - ts) < 1 {
                continue  // 已登记且时间没变
            }
            if let s = known[item.id]?["uuid"] as? String, let u = UUID(uuidString: s) {
                try? AlarmManager.shared.cancel(id: u)
            }
            let uuid = UUID()
            do {
                try await scheduleSystemAlarm(
                    uuid: uuid,
                    date: date,
                    title: item.content,
                    scheduleId: item.id,
                    snoozeCount: item.snoozeCount,
                    originalTriggerAt: item.originalTriggerAt.isEmpty ? item.triggerAt : item.originalTriggerAt
                )
                known[item.id] = [
                    "uuid": uuid.uuidString,
                    "ts": ts,
                    "title": item.content,
                    "snoozeCount": item.snoozeCount,
                    "originalTriggerAt": item.originalTriggerAt.isEmpty ? item.triggerAt : item.originalTriggerAt,
                ]
                added += 1
            } catch {
                AionLogger.shared.log("alarm schedule FAILED id=\(item.id): \(error.localizedDescription)")
            }
        }

        saveScheduled(known)
        out["added"] = added
        out["removed"] = removed
        out["systemDropped"] = staleIds.count
        out["scheduled"] = known.count
        if !quiet || added > 0 || removed > 0 || !staleIds.isEmpty {
            AionLogger.shared.log("alarm sync(\(reason)) ok server=\(items.count) added=\(added) removed=\(removed) dropped=\(staleIds.count) total=\(known.count) system=\(systemIds.count)")
        }
        return out
    }

    /// 状态速查（诊断 / 网页显示用）
    func status() -> [String: Any] {
        var authorized = "unknown"
        switch AlarmManager.shared.authorizationState {
        case .authorized: authorized = "authorized"
        case .denied: authorized = "denied"
        case .notDetermined: authorized = "notDetermined"
        @unknown default: authorized = "unknown"
        }
        // system = 系统（AlarmKit）里真实存在的闹钟数，与本地登记数对不上就是异常；
        // 读取失败记 -1（alarms 是 throwing property，见 sync 里的注释）
        let systemCount = (try? AlarmManager.shared.alarms.count) ?? -1
        return [
            "supported": true,
            "authorized": authorized,
            "scheduled": loadScheduled().count,
            "system": systemCount,
        ]
    }

    /// 撤销手机上所有由本 App 登记的系统闹钟（调试用）
    @discardableResult
    func cancelAll() -> [String: Any] {
        let known = loadScheduled()
        var n = 0
        for (_, info) in known {
            if let s = info["uuid"] as? String, let u = UUID(uuidString: s) {
                try? AlarmManager.shared.cancel(id: u)
                n += 1
            }
        }
        saveScheduled([:])
        AionLogger.shared.log("alarm cancelAll n=\(n)")
        return ["cancelled": n]
    }

    /// 锁屏 / 手表点击「再睡 10 分钟」：先通知服务器记录赖床并生成顺延闹钟；
    /// 离线或超时时直接在本地排一颗系统真闹钟兜底，保证一定再震。
    func handleLockScreenSnooze(
        scheduleId: String,
        title: String,
        minutes: Int,
        snoozeCount: Int,
        originalTriggerAt: String
    ) async {
        let safeMinutes = max(1, min(minutes, 60))
        let shownTitle = title.isEmpty ? "闹铃" : title
        let orig = originalTriggerAt.isEmpty ? Self.formatTrigger(Date()) : originalTriggerAt

        var known = loadScheduled()
        if !scheduleId.isEmpty, let oldInfo = known[scheduleId],
           let s = oldInfo["uuid"] as? String, let u = UUID(uuidString: s) {
            try? AlarmManager.shared.cancel(id: u)
            known.removeValue(forKey: scheduleId)
        }

        if let synced = await postSnoozeToServer(
            scheduleId: scheduleId,
            title: shownTitle,
            minutes: safeMinutes,
            snoozeCount: snoozeCount,
            originalTriggerAt: orig
        ), let nextDate = Self.parseTrigger(synced.triggerAt), nextDate.timeIntervalSinceNow > 5 {
            let uuid = UUID()
            do {
                try await scheduleSystemAlarm(
                    uuid: uuid,
                    date: nextDate,
                    title: synced.content,
                    scheduleId: synced.id,
                    snoozeCount: synced.snoozeCount,
                    originalTriggerAt: synced.originalTriggerAt
                )
                known[synced.id] = [
                    "uuid": uuid.uuidString,
                    "ts": nextDate.timeIntervalSince1970,
                    "title": synced.content,
                    "snoozeCount": synced.snoozeCount,
                    "originalTriggerAt": synced.originalTriggerAt,
                ]
                saveScheduled(known)
                AionLogger.shared.log("alarm lock snooze synced id=\(synced.id) count=\(synced.snoozeCount) at=\(synced.triggerAt)")
                Task { await AionLogger.shared.flush() }
                return
            } catch {
                AionLogger.shared.log("alarm lock snooze schedule synced FAILED: \(error.localizedDescription)")
            }
        }

        // 离线 / 超时兜底：直接本地顺延 N 分钟
        let fallbackDate = Date().addingTimeInterval(Double(safeMinutes) * 60)
        let localId = "local_snooze_\(UUID().uuidString)"
        let nextCount = max(0, snoozeCount) + 1
        let uuid = UUID()
        do {
            try await scheduleSystemAlarm(
                uuid: uuid,
                date: fallbackDate,
                title: shownTitle,
                scheduleId: localId,
                snoozeCount: nextCount,
                originalTriggerAt: orig
            )
            known[localId] = [
                "uuid": uuid.uuidString,
                "ts": fallbackDate.timeIntervalSince1970,
                "title": shownTitle,
                "snoozeCount": nextCount,
                "originalTriggerAt": orig,
                "localOnly": true,
            ]
            saveScheduled(known)
            AionLogger.shared.log("alarm lock snooze offline fallback id=\(localId) count=\(nextCount)")
        } catch {
            AionLogger.shared.log("alarm lock snooze fallback FAILED: \(error.localizedDescription)")
        }
        Task { await AionLogger.shared.flush() }
    }

    // MARK: - 系统闹钟

    private func scheduleSystemAlarm(
        uuid: UUID,
        date: Date,
        title: String,
        scheduleId: String,
        snoozeCount: Int,
        originalTriggerAt: String
    ) async throws {
        // ⚠️ 文案一律走**字符串插值**：AlarmKit 这几个 title/text 参数 Apple 文档没写死
        //    类型（String / LocalizedStringResource / Text 都可能），而三者都能由字符串
        //    插值字面量构造 —— 插值写法三种类型下都能编过，省掉一轮 CI 试错。
        let baseTitle = title.isEmpty ? "闹铃" : title
        let shown = snoozeCount > 0 ? "\(baseTitle)（第\(snoozeCount + 1)次）" : baseTitle
        let alert = AlarmPresentation.Alert(
            title: "\(shown)",
            stopButton: AlarmButton(
                text: "\("停止")",
                textColor: .white,
                systemImageName: "stop.fill"
            ),
            secondaryButton: AlarmButton(
                text: "\("再睡 10 分钟")",
                textColor: .white,
                systemImageName: "moon.zzz.fill"
            ),
            secondaryButtonBehavior: .custom
        )
        // countdown / paused 传 nil：**不做倒计时**，所以不需要 Live Activity 扩展；
        // 赖床由 secondaryIntent（SnoozeAlarmIntent）接管，点击直接重新排一颗 10 分钟后的真闹钟。
        let presentation = AlarmPresentation(alert: alert, countdown: nil, paused: nil)
        let attributes = AlarmAttributes<AionAlarmMetadata>(
            presentation: presentation,
            metadata: nil,
            tintColor: .blue
        )
        let secondaryIntent = SnoozeAlarmIntent(
            scheduleId: scheduleId,
            alarmTitle: baseTitle,
            snoozeMinutes: 10,
            snoozeCount: snoozeCount,
            originalTriggerAt: originalTriggerAt
        )
        let configuration = AlarmManager.AlarmConfiguration.alarm(
            schedule: .fixed(date),
            attributes: attributes,
            stopIntent: nil,
            secondaryIntent: secondaryIntent,
            sound: .default
        )
        _ = try await AlarmManager.shared.schedule(id: uuid, configuration: configuration)
        AionLogger.shared.log("alarm scheduled at \(Self.describe(date)) title=\(shown.prefix(20))")
    }

    // MARK: - 服务器

    private func postSnoozeToServer(
        scheduleId: String,
        title: String,
        minutes: Int,
        snoozeCount: Int,
        originalTriggerAt: String
    ) async -> ServerAlarm? {
        let targetId = scheduleId.isEmpty ? "lock_snooze" : scheduleId
        let encodedId = targetId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? targetId
        let url = APIClient.shared.url(for: "/api/schedules/\(encodedId)/snooze")
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 5
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let token = APIClient.shared.currentToken {
            request.setValue(token, forHTTPHeaderField: "X-Aion-Token")
        }
        let body: [String: Any] = [
            "minutes": minutes,
            "source": "ios_lock",
            "title": title,
            "snooze_count": snoozeCount,
            "original_trigger_at": originalTriggerAt,
        ]
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        do {
            let (data, resp) = try await URLSession.shared.data(for: request)
            if let http = resp as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                return nil
            }
            guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let item = json["item"] as? [String: Any],
                  let id = item["id"] as? String,
                  let at = item["trigger_at"] as? String else {
                return nil
            }
            let content = (item["content"] as? String) ?? title
            let count = (item["snooze_count"] as? Int) ?? (snoozeCount + 1)
            let orig = (item["original_trigger_at"] as? String) ?? originalTriggerAt
            return ServerAlarm(id: id, triggerAt: at, content: content, snoozeCount: count, originalTriggerAt: orig)
        } catch {
            AionLogger.shared.log("alarm snooze post failed: \(error.localizedDescription)")
            return nil
        }
    }

    /// 返回 nil = 拉取失败（调用方据此跳过撤销步骤）
    private func fetchActiveAlarms() async -> [ServerAlarm]? {
        var comps = URLComponents(
            url: APIClient.shared.url(for: "/api/schedules"),
            resolvingAgainstBaseURL: false
        )
        comps?.queryItems = [URLQueryItem(name: "status", value: "active")]
        guard let url = comps?.url else { return nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = 10
        if let token = APIClient.shared.currentToken {  // 隧道候选要带 X-Aion-Token
            request.setValue(token, forHTTPHeaderField: "X-Aion-Token")
        }
        do {
            let (data, _) = try await URLSession.shared.data(for: request)
            guard let rows = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
                AionLogger.shared.log("alarm fetch: unexpected payload")
                return nil
            }
            return rows.compactMap { row in
                guard (row["type"] as? String) == "alarm",
                      let id = row["id"] as? String,
                      let at = row["trigger_at"] as? String else { return nil }
                return ServerAlarm(
                    id: id,
                    triggerAt: at,
                    content: (row["content"] as? String) ?? "",
                    snoozeCount: (row["snooze_count"] as? Int) ?? 0,
                    originalTriggerAt: (row["original_trigger_at"] as? String) ?? ""
                )
            }
        } catch {
            AionLogger.shared.log("alarm fetch failed: \(error.localizedDescription)")
            return nil
        }
    }

    /// 服务器时间格式 = 本地时间字符串 "YYYY-MM-DD HH:mm"（无秒无时区）
    private static func parseTrigger(_ raw: String) -> Date? {
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.timeZone = .current
        fmt.dateFormat = "yyyy-MM-dd HH:mm"
        return fmt.date(from: raw.trimmingCharacters(in: .whitespaces))
    }

    private static func formatTrigger(_ date: Date) -> String {
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.timeZone = .current
        fmt.dateFormat = "yyyy-MM-dd HH:mm"
        return fmt.string(from: date)
    }

    private static func describe(_ date: Date) -> String {
        let fmt = DateFormatter()
        fmt.dateFormat = "MM-dd HH:mm"
        return fmt.string(from: date)
    }

    // MARK: - 本地登记表（scheduleId → 系统闹钟 uuid / 时间）

    private func loadScheduled() -> [String: [String: Any]] {
        guard let raw = UserDefaults.standard.dictionary(forKey: storeKey) else { return [:] }
        var out: [String: [String: Any]] = [:]
        for (key, value) in raw {
            if let dict = value as? [String: Any] { out[key] = dict }
        }
        return out
    }

    private func saveScheduled(_ map: [String: [String: Any]]) {
        UserDefaults.standard.set(map, forKey: storeKey)
    }
}

/// 同步系统闹钟的**唯一入口**（可用性收口）。
///
/// 写成自由函数而不是 `AionAlarmKit` 的扩展：类型本身标了 `@available(iOS 26.0, *)`，
/// 它的扩展也跟着受限，调用点就还得再包一层 `#available`——收在这里最省事。
/// 低版本系统（iOS 26 以下）直接返回：AlarmKit 是 iOS 26 才有的框架。
///
/// ⚠️ **触发点必须走 SwiftUI 的 scenePhase**。2026-09-22 实测：这个 App 是场景化
/// （UIScene）的 SwiftUI App，`AppDelegate.applicationDidBecomeActive` **压根不会被调用**
/// —— 当时装完包打开 App，服务器日志里一条 alarm 都没有，白等一轮 CI。
func syncSystemAlarms(reason: String, quiet: Bool = false) {
    guard #available(iOS 26.0, *) else { return }
    Task { await AionAlarmKit.shared.sync(reason: reason, quiet: quiet) }
}

@available(iOS 26.0, *)
struct SnoozeAlarmIntent: LiveActivityIntent {
    static var title: LocalizedStringResource = "再睡 10 分钟"
    static var description: IntentDescription = IntentDescription("将闹铃延后 10 分钟并同步记录赖床")
    static var openAppWhenRun: Bool = false

    @Parameter(title: "Schedule ID")
    var scheduleId: String

    @Parameter(title: "Title")
    var alarmTitle: String

    @Parameter(title: "Snooze Minutes")
    var snoozeMinutes: Int

    @Parameter(title: "Snooze Count")
    var snoozeCount: Int

    @Parameter(title: "Original Trigger")
    var originalTriggerAt: String

    init() {
        self.scheduleId = ""
        self.alarmTitle = ""
        self.snoozeMinutes = 10
        self.snoozeCount = 0
        self.originalTriggerAt = ""
    }

    init(
        scheduleId: String,
        alarmTitle: String,
        snoozeMinutes: Int = 10,
        snoozeCount: Int = 0,
        originalTriggerAt: String = ""
    ) {
        self.scheduleId = scheduleId
        self.alarmTitle = alarmTitle
        self.snoozeMinutes = snoozeMinutes
        self.snoozeCount = snoozeCount
        self.originalTriggerAt = originalTriggerAt
    }

    func perform() async throws -> some IntentResult {
        await AionAlarmKit.shared.handleLockScreenSnooze(
            scheduleId: scheduleId,
            title: alarmTitle,
            minutes: snoozeMinutes,
            snoozeCount: snoozeCount,
            originalTriggerAt: originalTriggerAt
        )
        return .result()
    }
}
