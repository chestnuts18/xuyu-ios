import Foundation
import HealthKit

/// 健康上报核心：HealthKit 授权 + 后台投递观察 + 样本拉取去重
/// 采集扩展（2026-08-16）：3 类 → 13 类 + 睡眠聚合，metadata 对齐 health_monitor.py 解析
@MainActor
final class AionHealthKit: ObservableObject {
    static let shared = AionHealthKit()

    private let store = HKHealthStore()
    @Published var authorized = false
    @Published var lastUploadInfo = "尚未上传"
    private var foregroundLoopStarted = false
    private var uploadedUUIDTimestamps: [String: TimeInterval] = [:]
    private var uploadedSleepSignatures: [String: String] = [:]
    private var queryAnchorData: [String: Data] = [:]
    private let legacyUUIDKey = "health_uploaded_uuids"
    private let uuidTimestampsKey = "health_uploaded_uuid_timestamps"
    private let sleepKey = "health_uploaded_sleep_signatures"
    private let queryAnchorsKey = "health_query_anchors_v1"

    /// 高频：45 分钟窗口（Watch 同步快）
    private let frequentTypes: [HKQuantityTypeIdentifier] = [
        .heartRate,
        .stepCount,
        .activeEnergyBurned,
        .distanceWalkingRunning,
        .appleExerciseTime,
        .appleStandTime,
        .flightsClimbed,
    ]

    /// 低频：24 小时窗口（静息心率/HRV/血氧/睡眠样本次日凌晨才同步，45 分钟会漏）
    private let infrequentTypes: [HKQuantityTypeIdentifier] = [
        .restingHeartRate,
        .heartRateVariabilitySDNN,
        .oxygenSaturation,
        .respiratoryRate,
        .basalEnergyBurned,
        .walkingHeartRateAverage,
        .bodyMass,
        // 体能指标（2026-08-25 念宝拍板「全套都要」）：VO2Max/心率恢复
        .vo2Max,
        .heartRateRecoveryOneMinute,
        // 步态分析（手表自动测）
        .walkingSpeed,
        .walkingStepLength,
        .walkingDoubleSupportPercentage,
        .walkingAsymmetryPercentage,
        // 跑步动力学（手表跑步才有值）
        .runningPower,
        .runningVerticalOscillation,
        .runningGroundContactTime,
        // 耳机音量暴露
        .headphoneAudioExposure,
        // 2026-12-18 念宝拍板「全部健康数据采集」替代 HAE：
        // 营养（薄荷健康三餐摘要 → 苹果健康）：膳食能量 + 三元素 + 纤维/糖/水/咖啡因
        .dietaryEnergyConsumed,
        .dietaryProtein,
        .dietaryCarbohydrates,
        .dietaryFatTotal,
        .dietaryFiber,
        .dietarySugar,
        .dietaryWater,
        .dietaryCaffeine,
        // 其它 HAE 曾采、App 之前没采的指标
        .sixMinuteWalkTestDistance,
        .bodyFatPercentage,
        .leanBodyMass,
        .waistCircumference,
        // 较新系统才有的类型用 rawValue 构造（部署目标 iOS 16，避免编译期可用性报错）
        HKQuantityTypeIdentifier(rawValue: "HKQuantityTypeIdentifierEnvironmentalAudioExposure"),
        HKQuantityTypeIdentifier(rawValue: "HKQuantityTypeIdentifierPhysicalEffort"),
        HKQuantityTypeIdentifier(rawValue: "HKQuantityTypeIdentifierTimeInDaylight"),
        HKQuantityTypeIdentifier(rawValue: "HKQuantityTypeIdentifierStairSpeedUp"),
        HKQuantityTypeIdentifier(rawValue: "HKQuantityTypeIdentifierStairSpeedDown"),
        HKQuantityTypeIdentifier(rawValue: "HKQuantityTypeIdentifierAppleSleepingBreathingDisturbances"),
        HKQuantityTypeIdentifier(rawValue: "HKQuantityTypeIdentifierAppleSleepingWristTemperature"),
    ]

    private let sleepType: HKCategoryType = HKObjectType.categoryType(forIdentifier: .sleepAnalysis)!
    private let standHourType: HKCategoryType = HKObjectType.categoryType(forIdentifier: .appleStandHour)!

    private var allQuantityTypes: [HKQuantityTypeIdentifier] { frequentTypes + infrequentTypes }

    private init() {
        if let savedTs = UserDefaults.standard.dictionary(forKey: uuidTimestampsKey) as? [String: TimeInterval] {
            uploadedUUIDTimestamps = savedTs
        } else if let legacy = UserDefaults.standard.stringArray(forKey: legacyUUIDKey), !legacy.isEmpty {
            let now = Date().timeIntervalSince1970
            uploadedUUIDTimestamps = Dictionary(uniqueKeysWithValues: legacy.map { ($0, now) })
            UserDefaults.standard.set(uploadedUUIDTimestamps, forKey: uuidTimestampsKey)
            UserDefaults.standard.removeObject(forKey: legacyUUIDKey)
        }
        uploadedSleepSignatures = UserDefaults.standard.dictionary(forKey: sleepKey) as? [String: String] ?? [:]
        queryAnchorData = UserDefaults.standard.dictionary(forKey: queryAnchorsKey) as? [String: Data] ?? [:]
        uploadedWorkoutUUIDs = Set(UserDefaults.standard.stringArray(forKey: workoutUUIDKey) ?? [])
        refreshAuthStatus()
    }

    func refreshAuthStatus() {
        var all: [HKObjectType] = []
        for id in allQuantityTypes {
            if let t = HKQuantityType.quantityType(forIdentifier: id) { all.append(t) }
        }
        all.append(sleepType)
        all.append(standHourType)
        all.append(HKSeriesType.heartbeat())
        all.append(HKObjectType.workoutType())
        if #available(iOS 18.0, *) {
            all.append(HKObjectType.stateOfMindType())
        }
        // 授权容错（2026-08-18）：任一类别已授权即视为可用，只传已授权的类型；
        // 旧逻辑要求 14 类全开，缺一类整个上传循环空转
        let granted = all.filter { store.authorizationStatus(for: $0) == .sharingAuthorized }
        authorized = !granted.isEmpty
        // 状态分布：0=未决定 1=被拒 2=已授权（定位授权弹窗死点用）
        var dist = [0, 0, 0]
        for t in all { dist[Int(store.authorizationStatus(for: t).rawValue)] += 1 }
        AionLogger.shared.log("hk auth refresh: authorized=\(authorized) notDet=\(dist[0]) denied=\(dist[1]) granted=\(dist[2])")
    }

    func requestAuthorization() async {
        var read: Set<HKSampleType> = []
        for id in allQuantityTypes {
            if let t = HKQuantityType.quantityType(forIdentifier: id) { read.insert(t) }
        }
        read.insert(sleepType)
        read.insert(standHourType)
        read.insert(HKSeriesType.heartbeat())
        read.insert(HKObjectType.workoutType())
        if #available(iOS 18.0, *) {
            read.insert(HKObjectType.stateOfMindType())
        }
        AionLogger.shared.log("hk requestAuth begin, types=\(read.count)")
        do {
            try await store.requestAuthorization(toShare: [], read: read)
            AionLogger.shared.log("hk requestAuth returned ok")
        } catch {
            // 授权弹窗失败/被系统拦：记日志定位（之前静默吞掉查不出来）
            AionLogger.shared.log("hk requestAuth error: \(error.localizedDescription)")
            refreshAuthStatus()
            return
        }
        refreshAuthStatus()
        guard authorized else {
            AionLogger.shared.log("hk requestAuth end: still not authorized")
            return
        }
        // 后台投递：Watch 数据同步到 iPhone 时系统唤醒本 App 拉新样本
        var observed: Set<HKSampleType> = []
        for id in allQuantityTypes {
            guard let t = HKQuantityType.quantityType(forIdentifier: id) else { continue }
            observed.insert(t)
        }
        observed.insert(sleepType)
        observed.insert(standHourType)
        observed.insert(HKObjectType.workoutType())
        if #available(iOS 18.0, *) {
            observed.insert(HKObjectType.stateOfMindType())
        }
        for type in observed {
            let query = HKObserverQuery(sampleType: type, predicate: nil) { [weak self] _, _, error in
                guard error == nil else { return }
                Task { await self?.uploadRecentSamples() }
            }
            store.execute(query)
            store.enableBackgroundDelivery(for: type, frequency: .immediate) { _, _ in }
        }
    }

    /// 前台兜底：每 5 分钟拉一次（后台投递不可靠时的保底通道）
    func startForegroundLoop() {
        guard !foregroundLoopStarted else { return }
        foregroundLoopStarted = true
        AionLogger.shared.log("hk loop started, authorized=\(authorized)")
        Task { await uploadRecentSamples() }
        Task {
            while true {
                try? await Task.sleep(nanoseconds: 300_000_000_000)
                await uploadRecentSamples()
                // 健康循环 = 5 分钟唤醒源，顺带喂设备感知层
                DeviceSense.shared.tick("health")
            }
        }
    }

    func uploadRecentSamples() async {
        // 2026-08-18：不依赖 authorized 门——iOS 26.6 的 authorizationStatus 读接口有 bug
        // （系统健康 UI 显示全绿授权，但 API 返回 denied）。授权真不在时 query 返回空，
        // 无害；授权在时直接能查出来，绕过错误的读值。
        AionLogger.shared.log("hk upload cycle begin (authUI=\(authorized))")
        await uploadQuantities(frequentTypes, window: 45 * 60)
        await uploadQuantities(infrequentTypes, window: 24 * 3600)
        await uploadSleep(window: 24 * 3600)
        await uploadStandHours(window: 24 * 3600)
        await uploadHeartbeatRMSSD(window: 24 * 3600)
        await uploadStateOfMind(window: 72 * 3600)
        await uploadWorkouts(window: 72 * 3600)
        await uploadTodayTotals()
        AionLogger.shared.log("hk upload cycle end, lastInfo=\(lastUploadInfo)")
    }

    // MARK: - 今日累计汇总（2026-10-20：与健康 App 同口径，替代 HAE）

    /// "累计型"指标：原始样本会被 iPhone + Watch 双设备各记一份，相加即虚高（实测 ~50%）。
    /// 改用 HKStatisticsQuery（cumulativeSum）读"今日累计"，HealthKit 自动按设备优先级合并去重，
    /// 结果与健康 App 显示一致。上传 source=aion_summary，服务器优先使用这个源。
    private static let cumulativeTypes: [HKQuantityTypeIdentifier] = [
        .stepCount,
        .activeEnergyBurned,
        .basalEnergyBurned,
        .distanceWalkingRunning,
        .flightsClimbed,
        .appleStandTime,
        .appleExerciseTime,
        // 2026-12-20：把饮食热量与三元素纳入今日累计直出，与健康App/薄荷同口径（source=aion_summary）
        .dietaryEnergyConsumed,
        .dietaryProtein,
        .dietaryCarbohydrates,
        .dietaryFatTotal,
    ]

    private func uploadTodayTotals() async {
        let now = Date()
        let start = Calendar.current.startOfDay(for: now)
        var metrics: [[String: Any]] = []
        for id in Self.cumulativeTypes {
            guard let type = HKQuantityType.quantityType(forIdentifier: id) else { continue }
            let unit = Self.unit(for: id)
            guard let total = await fetchTodayTotal(type: type, from: start, to: now, unit: unit) else { continue }
            let value = id == .distanceWalkingRunning ? total / 1000 : total   // m → km
            metrics.append([
                "type": Self.typeName(for: id),
                "value": value,
                "unit": Self.unitName(for: id),
                "recorded_at": now.timeIntervalSince1970,
                "source": "aion_summary",
            ])
        }
        guard !metrics.isEmpty else { return }
        if await AionHealthUploader.shared.upload(metrics: metrics) {
            lastUploadInfo = "今日汇总已上传 \(metrics.count) 项"
        }
    }

    private func fetchTodayTotal(
        type: HKQuantityType, from: Date, to: Date, unit: HKUnit
    ) async -> Double? {
        await withCheckedContinuation { continuation in
            // options 留空 = 包含与时间段重叠的样本（与健康 App 日统计口径一致）
            let predicate = HKQuery.predicateForSamples(withStart: from, end: to, options: [])
            let query = HKStatisticsQuery(
                quantityType: type,
                quantitySamplePredicate: predicate,
                options: .cumulativeSum
            ) { _, stats, _ in
                continuation.resume(returning: stats?.sumQuantity()?.doubleValue(for: unit))
            }
            store.execute(query)
        }
    }

    // MARK: - 锻炼记录（HKWorkout → POST /api/health/workouts，运动教练链路 2026-08-25）

    private var uploadedWorkoutUUIDs: Set<String> = []
    private let workoutUUIDKey = "health_uploaded_workout_uuids"

    private func uploadWorkouts(window: TimeInterval) async {
        let end = Date()
        let start = end.addingTimeInterval(-window)
        let samples: [HKWorkout] = await withCheckedContinuation { continuation in
            let query = HKSampleQuery(
                sampleType: HKObjectType.workoutType(),
                predicate: HKQuery.predicateForSamples(
                    withStart: start, end: end, options: .strictStartDate
                ),
                limit: HKObjectQueryNoLimit, sortDescriptors: nil
            ) { _, s, _ in
                continuation.resume(returning: (s as? [HKWorkout]) ?? [])
            }
            store.execute(query)
        }
        for w in samples {
            guard !uploadedWorkoutUUIDs.contains(w.uuid.uuidString) else { continue }
            let entry: [String: Any] = [
                "device_name": DeviceIdentity.deviceId,
                "workout_type": Self.workoutTypeName(w.workoutActivityType),
                "start_at": w.startDate.timeIntervalSince1970,
                "end_at": w.endDate.timeIntervalSince1970,
                "duration_min": round(w.duration / 60 * 10) / 10,
                "calories_burned": round(
                    (w.totalEnergyBurned?.doubleValue(for: .kilocalorie()) ?? 0) * 10) / 10,
                "distance_km": round(
                    (w.totalDistance?.doubleValue(for: .meter()) ?? 0) / 1000 * 100) / 100,
                "source": "aion_ios",
            ]
            if await AionHealthUploader.shared.uploadWorkout(entry: entry) {
                uploadedWorkoutUUIDs.insert(w.uuid.uuidString)
                let arr = Array(uploadedWorkoutUUIDs).sorted().suffix(120)
                uploadedWorkoutUUIDs = Set(arr)
                UserDefaults.standard.set(Array(arr), forKey: workoutUUIDKey)
                AionLogger.shared.log(
                    "hk workout uploaded: \(Self.workoutTypeName(w.workoutActivityType))")
            }
        }
    }

    static func workoutTypeName(_ t: HKWorkoutActivityType) -> String {
        switch t {
        case .running: return "running"
        case .walking: return "walking"
        case .cycling: return "cycling"
        case .swimming: return "swimming"
        case .highIntensityIntervalTraining: return "hiit"
        case .traditionalStrengthTraining, .functionalStrengthTraining: return "strength"
        case .yoga: return "yoga"
        case .hiking: return "hiking"
        case .dance: return "dance"
        case .pilates: return "pilates"
        case .badminton, .tennis, .tableTennis: return "racket"
        default: return "other"
        }
    }

    // MARK: - Quantity 上报（UUID 去重，幂等）

    private func uploadQuantities(_ types: [HKQuantityTypeIdentifier], window: TimeInterval) async {
        let end = Date()
        let start = end.addingTimeInterval(-window)
        for id in types {
            guard let type = HKQuantityType.quantityType(forIdentifier: id) else { continue }
            // 不再逐类 guard authorizationStatus——iOS 26.6 读接口 bug（UI 全绿但 API 返回 denied），
            // 授权真不在时 query 返回空，无害
            let savedAnchor = loadAnchor(for: id.rawValue)
            let (samples, newAnchor) = await fetchQuantity(type: type, from: start, to: end, anchor: savedAnchor)
            let fresh = samples.filter { uploadedUUIDTimestamps[$0.uuid.uuidString] == nil }
            if fresh.isEmpty {
                saveAnchor(newAnchor, for: id.rawValue)
                continue
            }
            AionLogger.shared.log("hk fetch \(Self.typeName(for: id)): total=\(samples.count) fresh=\(fresh.count)")
            let unit = Self.unit(for: id)
            let metrics: [[String: Any]] = fresh.map { sample in
                var value = sample.quantity.doubleValue(for: unit)
                if id == .distanceWalkingRunning { value = value / 1000 }  // m → km
                return [
                    "type": Self.typeName(for: id),
                    "value": value,
                    "unit": Self.unitName(for: id),
                    "recorded_at": sample.endDate.timeIntervalSince1970,
                    "source": "aion_ios",
                ]
            }
            if await AionHealthUploader.shared.upload(metrics: metrics) {
                recordUploadedUUIDs(fresh.map { $0.uuid.uuidString })
                saveAnchor(newAnchor, for: id.rawValue)
                lastUploadInfo = "刚上传 \(fresh.count) 条样本"
            }
        }
    }

    // MARK: - 睡眠聚合（按睡眠结束日去重，一天传一次）

    private func uploadSleep(window: TimeInterval) async {
        let end = Date()
        let start = end.addingTimeInterval(-window)
        let samples = await fetchCategory(sleepType, from: start, to: end)
        // 按 endDate 自然日分组（夜间睡眠可能跨天）
        var byDay: [String: [HKCategorySample]] = [:]
        for s in samples {
            byDay[Self.dayString(s.endDate), default: []].append(s)
        }
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        for (day, daySamples) in byDay {
            var deep: TimeInterval = 0, core: TimeInterval = 0
            var rem: TimeInterval = 0, wake: TimeInterval = 0
            var sleepStart: Date?, sleepEnd: Date?
            for s in daySamples {
                let duration = s.endDate.timeIntervalSince(s.startDate)
                switch s.value {
                case HKCategoryValueSleepAnalysis.asleepDeep.rawValue:
                    deep += duration
                case HKCategoryValueSleepAnalysis.asleepCore.rawValue,
                     HKCategoryValueSleepAnalysis.asleepUnspecified.rawValue:
                    core += duration
                case HKCategoryValueSleepAnalysis.asleepREM.rawValue:
                    rem += duration
                case HKCategoryValueSleepAnalysis.awake.rawValue:
                    wake += duration
                default:
                    break
                }
                if sleepStart == nil || s.startDate < sleepStart! { sleepStart = s.startDate }
                if sleepEnd == nil || s.endDate > sleepEnd! { sleepEnd = s.endDate }
            }
            let totalH = (deep + core + rem) / 3600
            guard totalH > 0.1, let sleepStart, let sleepEnd else { continue }
            // 聚合签名：起止+总时长。与上次一致才跳过——午睡等新段并入后签名变化，覆盖式重发（服务器端按段去重）
            let signature = "\(formatter.string(from: sleepStart))|\(formatter.string(from: sleepEnd))|\(round(totalH * 10) / 10)"
            if uploadedSleepSignatures[day] == signature { continue }
            // 字段名对齐 health_monitor.py 睡眠解析（deep/core/rem/wake + sleepStart/sleepEnd）
            let meta: [String: Any] = [
                "deep": round(deep / 3600 * 10) / 10,
                "core": round(core / 3600 * 10) / 10,
                "rem": round(rem / 3600 * 10) / 10,
                "wake": round(wake / 3600 * 10) / 10,
                "sleepStart": formatter.string(from: sleepStart),
                "sleepEnd": formatter.string(from: sleepEnd),
            ]
            let metric: [String: Any] = [
                "type": "sleep_analysis",
                "value": round(totalH * 10) / 10,
                "unit": "h",
                "recorded_at": sleepEnd.timeIntervalSince1970,
                "source": "aion_ios",
                "metadata": meta,
            ]
            if await AionHealthUploader.shared.upload(metrics: [metric]) {
                uploadedSleepSignatures[day] = signature
                if uploadedSleepSignatures.count > 90 {
                    uploadedSleepSignatures = Dictionary(uploadedSleepSignatures.sorted { $0.key < $1.key }.suffix(90)) { $1 }
                }
                UserDefaults.standard.set(uploadedSleepSignatures, forKey: sleepKey)
                lastUploadInfo = "刚上传 \(day) 睡眠"
            }
        }
    }

    // MARK: - 站立小时（HKCategory appleStandHour → apple_stand_hour；UUID 去重）

    private func uploadStandHours(window: TimeInterval) async {
        let end = Date()
        let start = end.addingTimeInterval(-window)
        let samples = await fetchCategory(standHourType, from: start, to: end)
        // 只传"站立"小时（stood；idle 不算）——每个站立小时 value=1，服务器 SUM = 站立小时数
        let fresh = samples.filter {
            $0.value == HKCategoryValueAppleStandHour.stood.rawValue
                && uploadedUUIDTimestamps[$0.uuid.uuidString] == nil
        }
        guard !fresh.isEmpty else { return }
        let metrics: [[String: Any]] = fresh.map { sample in
            [
                "type": "apple_stand_hour",
                "value": 1.0,
                "unit": "count",
                "recorded_at": sample.endDate.timeIntervalSince1970,
                "source": "aion_ios",
            ]
        }
        if await AionHealthUploader.shared.upload(metrics: metrics) {
            recordUploadedUUIDs(fresh.map { $0.uuid.uuidString })
            lastUploadInfo = "刚上传 \(fresh.count) 条站立小时"
        }
    }

    // MARK: - 原始心跳间期 RMSSD（HKHeartbeatSeriesSample → hrv_rmssd，2026-12-31）

    private func uploadHeartbeatRMSSD(window: TimeInterval) async {
        let end = Date()
        let start = end.addingTimeInterval(-window)
        let hbType = HKSeriesType.heartbeat()
        let samples: [HKHeartbeatSeriesSample] = await withCheckedContinuation { continuation in
            let predicate = HKQuery.predicateForSamples(
                withStart: start, end: end, options: .strictStartDate
            )
            let query = HKSampleQuery(
                sampleType: hbType, predicate: predicate, limit: HKObjectQueryNoLimit, sortDescriptors: nil
            ) { _, rows, _ in
                continuation.resume(returning: (rows as? [HKHeartbeatSeriesSample]) ?? [])
            }
            store.execute(query)
        }

        let fresh = samples.filter { uploadedUUIDTimestamps[$0.uuid.uuidString] == nil }
        guard !fresh.isEmpty else { return }

        var metrics: [[String: Any]] = []
        var uploadedIds: [String] = []
        var skipIds: [String] = []

        for sample in fresh {
            let beats = await fetchHeartbeatOffsets(for: sample)
            guard beats.count >= 12 else {
                skipIds.append(sample.uuid.uuidString)
                continue
            }
            let sorted = beats.sorted { $0.time < $1.time }
            var rrIntervals: [(rr: Double, valid: Bool)] = []
            rrIntervals.reserveCapacity(sorted.count - 1)
            for idx in 1..<sorted.count {
                let dt = sorted[idx].time - sorted[idx - 1].time
                let valid = !sorted[idx].precededByGap && dt >= 0.30 && dt <= 2.00
                rrIntervals.append((dt, valid))
            }
            var sqDiffs: [Double] = []
            for idx in 1..<rrIntervals.count {
                let prev = rrIntervals[idx - 1]
                let cur = rrIntervals[idx]
                guard prev.valid, cur.valid else { continue }
                let relJump = abs(cur.rr - prev.rr) / max(prev.rr, 0.30)
                guard relJump <= 0.20 else { continue }
                let diffMs = (cur.rr - prev.rr) * 1000.0
                sqDiffs.append(diffMs * diffMs)
            }
            guard sqDiffs.count >= 10 else {
                skipIds.append(sample.uuid.uuidString)
                continue
            }
            let rawRmssd = sqrt(sqDiffs.reduce(0.0, +) / Double(sqDiffs.count))
            let rmssd = (min(300.0, max(5.0, rawRmssd)) * 10.0).rounded() / 10.0
            metrics.append([
                "type": "hrv_rmssd",
                "value": rmssd,
                "unit": "ms",
                "recorded_at": sample.endDate.timeIntervalSince1970,
                "source": "aion_ios",
                "metadata": ["beat_pairs": sqDiffs.count],
            ])
            let validRRs = rrIntervals.filter { $0.valid }.map { $0.rr }
            if validRRs.count >= 12,
               let minRR = validRRs.min(),
               let maxRR = validRRs.max() {
                let mxDMn = maxRR - minRR
                if mxDMn >= 0.02 {
                    var bins: [Int: Int] = [:]
                    for rr in validRRs {
                        let b = Int(floor(rr / 0.05))
                        bins[b, default: 0] += 1
                    }
                    if let (bestBin, bestCount) = bins.max(by: { $0.value < $1.value }) {
                        let mo = max(0.30, (Double(bestBin) + 0.5) * 0.05)
                        let amoPct = (Double(bestCount) / Double(validRRs.count)) * 100.0
                        let rawSI = amoPct / (2.0 * mo * mxDMn)
                        let clampedSI = (min(1500.0, max(5.0, rawSI)) * 10.0).rounded() / 10.0
                        metrics.append([
                            "type": "baevsky_si",
                            "value": clampedSI,
                            "unit": "index",
                            "recorded_at": sample.endDate.timeIntervalSince1970,
                            "source": "aion_ios",
                            "metadata": ["beat_count": validRRs.count],
                        ])
                    }
                }
            }
            uploadedIds.append(sample.uuid.uuidString)
        }

        if !skipIds.isEmpty {
            recordUploadedUUIDs(skipIds)
        }
        guard !metrics.isEmpty else { return }
        if await AionHealthUploader.shared.upload(metrics: metrics) {
            recordUploadedUUIDs(uploadedIds)
            AionLogger.shared.log("hk rmssd uploaded: \(metrics.count) series")
        }
    }

    private func fetchHeartbeatOffsets(
        for sample: HKHeartbeatSeriesSample
    ) async -> [(time: TimeInterval, precededByGap: Bool)] {
        await withCheckedContinuation { continuation in
            let lock = NSLock()
            var finished = false
            var collected: [(time: TimeInterval, precededByGap: Bool)] = []
            let query = HKHeartbeatSeriesQuery(heartbeatSeries: sample) { _, timeSinceSeriesStart, precededByGap, done, error in
                lock.lock()
                if finished {
                    lock.unlock()
                    return
                }
                if error != nil {
                    finished = true
                    let out = collected
                    lock.unlock()
                    continuation.resume(returning: out)
                    return
                }
                collected.append((timeSinceSeriesStart, precededByGap))
                if done {
                    finished = true
                    let out = collected
                    lock.unlock()
                    continuation.resume(returning: out)
                    return
                }
                lock.unlock()
            }
            store.execute(query)
        }
    }

    // MARK: - 苹果健康心理状态同步（HKStateOfMind → state_of_mind）

    private func uploadStateOfMind(window: TimeInterval) async {
        guard #available(iOS 18.0, *) else { return }
        let somType = HKObjectType.stateOfMindType()
        let end = Date()
        let start = end.addingTimeInterval(-window)
        let samples: [HKStateOfMind] = await withCheckedContinuation { continuation in
            let predicate = HKQuery.predicateForSamples(
                withStart: start, end: end, options: .strictStartDate
            )
            let query = HKSampleQuery(
                sampleType: somType,
                predicate: predicate,
                limit: HKObjectQueryNoLimit,
                sortDescriptors: nil
            ) { _, rows, _ in
                continuation.resume(returning: (rows as? [HKStateOfMind]) ?? [])
            }
            store.execute(query)
        }

        let fresh = samples.filter { uploadedUUIDTimestamps[$0.uuid.uuidString] == nil }
        guard !fresh.isEmpty else { return }

        let metrics: [[String: Any]] = fresh.map { s in
            [
                "type": "state_of_mind",
                "value": (s.valence * 1000.0).rounded() / 1000.0,
                "unit": "valence",
                "recorded_at": s.endDate.timeIntervalSince1970,
                "source": "aion_ios",
                "metadata": [
                    "kind": s.kind == .dailyMood ? "daily" : "momentary",
                    "labels": s.labels.map { String(describing: $0) },
                    "associations": s.associations.map { String(describing: $0) },
                ],
            ]
        }
        if await AionHealthUploader.shared.upload(metrics: metrics) {
            recordUploadedUUIDs(fresh.map { $0.uuid.uuidString })
            AionLogger.shared.log("hk stateOfMind uploaded: \(metrics.count)")
        }
    }

    /// 按写入时间 FIFO 淘汰最老的 UUID（替代按字符串字典序淘汰导致旧样本反复重传的 bug）
    private func recordUploadedUUIDs(_ uuids: [String]) {
        let now = Date().timeIntervalSince1970
        for uuid in uuids {
            uploadedUUIDTimestamps[uuid] = now
        }
        if uploadedUUIDTimestamps.count > 3000 {
            let kept = uploadedUUIDTimestamps.sorted { $0.value < $1.value }.suffix(2000)
            uploadedUUIDTimestamps = Dictionary(uniqueKeysWithValues: kept.map { ($0.key, $0.value) })
        }
        UserDefaults.standard.set(uploadedUUIDTimestamps, forKey: uuidTimestampsKey)
    }

    private func loadAnchor(for key: String) -> HKQueryAnchor? {
        guard let data = queryAnchorData[key] else { return nil }
        return try? NSKeyedUnarchiver.unarchivedObject(ofClass: HKQueryAnchor.self, from: data)
    }

    private func saveAnchor(_ anchor: HKQueryAnchor?, for key: String) {
        guard let anchor = anchor,
              let data = try? NSKeyedArchiver.archivedData(withRootObject: anchor, requiringSecureCoding: true) else {
            return
        }
        queryAnchorData[key] = data
        UserDefaults.standard.set(queryAnchorData, forKey: queryAnchorsKey)
    }

    // MARK: - 拉取

    private func fetchQuantity(
        type: HKQuantityType, from: Date, to: Date, anchor: HKQueryAnchor?
    ) async -> ([HKQuantitySample], HKQueryAnchor?) {
        await withCheckedContinuation { continuation in
            let predicate = HKQuery.predicateForSamples(
                withStart: from, end: to, options: .strictStartDate
            )
            let query = HKAnchoredObjectQuery(
                type: type, predicate: predicate, anchor: anchor, limit: HKObjectQueryNoLimit
            ) { _, samples, _, newAnchor, error in
                if error != nil {
                    continuation.resume(returning: ([], nil))
                    return
                }
                continuation.resume(returning: ((samples as? [HKQuantitySample]) ?? [], newAnchor))
            }
            store.execute(query)
        }
    }

    private func fetchCategory(_ type: HKCategoryType, from: Date, to: Date) async -> [HKCategorySample] {
        await withCheckedContinuation { continuation in
            let predicate = HKQuery.predicateForSamples(
                withStart: from, end: to, options: .strictStartDate
            )
            let query = HKAnchoredObjectQuery(
                type: type, predicate: predicate, anchor: nil, limit: HKObjectQueryNoLimit
            ) { _, samples, _, _, _ in
                continuation.resume(returning: (samples as? [HKCategorySample]) ?? [])
            }
            store.execute(query)
        }
    }

    // MARK: - 类型映射

    static func dayString(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: date)
    }

    static func typeName(for id: HKQuantityTypeIdentifier) -> String {
        if let extra = Self.extraTypeName(for: id) { return extra }
        switch id {
        case .heartRate: return "heart_rate"
        case .stepCount: return "step_count"
        case .activeEnergyBurned: return "active_energy"
        case .distanceWalkingRunning: return "walking_running_distance"
        case .appleExerciseTime: return "apple_exercise_time"
        case .appleStandTime: return "apple_stand_time"
        case .flightsClimbed: return "flights_climbed"
        case .restingHeartRate: return "resting_heart_rate"
        case .heartRateVariabilitySDNN: return "heart_rate_variability"
        case .oxygenSaturation: return "spo2"
        case .respiratoryRate: return "respiratory_rate"
        case .basalEnergyBurned: return "basal_energy_burned"
        case .walkingHeartRateAverage: return "walking_heart_rate_average"
        case .bodyMass: return "body_mass"
        case .vo2Max: return "vo2_max"
        case .heartRateRecoveryOneMinute: return "heart_rate_recovery"
        case .walkingSpeed: return "walking_speed"
        case .walkingStepLength: return "walking_step_length"
        case .walkingDoubleSupportPercentage: return "walking_double_support"
        case .walkingAsymmetryPercentage: return "walking_asymmetry"
        case .runningPower: return "running_power"
        case .runningVerticalOscillation: return "running_vertical_oscillation"
        case .runningGroundContactTime: return "running_ground_contact_time"
        case .headphoneAudioExposure: return "headphone_audio_exposure"
        // 2026-12-18：营养（薄荷三餐摘要）+ 其它 HAE 曾采指标（补进 App 直采）
        case .dietaryEnergyConsumed: return "dietary_energy"
        case .dietaryProtein: return "protein"
        case .dietaryCarbohydrates: return "carbohydrates"
        case .dietaryFatTotal: return "total_fat"
        case .dietaryFiber: return "dietary_fiber"
        case .dietarySugar: return "dietary_sugar"
        case .dietaryWater: return "dietary_water"
        case .dietaryCaffeine: return "dietary_caffeine"
        case .sixMinuteWalkTestDistance: return "six_minute_walking_test_distance"
        case .bodyFatPercentage: return "body_fat_percentage"
        case .leanBodyMass: return "lean_body_mass"
        case .waistCircumference: return "waist_circumference"
        default: return id.rawValue
        }
    }

    /// 较新系统才有的类型（rawValue 构造，避免 iOS 16 部署目标的可用性编译报错）
    private static func extraTypeName(for id: HKQuantityTypeIdentifier) -> String? {
        switch id.rawValue {
        case "HKQuantityTypeIdentifierEnvironmentalAudioExposure": return "environmental_audio_exposure"
        case "HKQuantityTypeIdentifierPhysicalEffort": return "physical_effort"
        case "HKQuantityTypeIdentifierTimeInDaylight": return "time_in_daylight"
        case "HKQuantityTypeIdentifierStairSpeedUp": return "stair_speed_up"
        case "HKQuantityTypeIdentifierStairSpeedDown": return "stair_speed_down"
        case "HKQuantityTypeIdentifierAppleSleepingBreathingDisturbances": return "breathing_disturbances"
        case "HKQuantityTypeIdentifierAppleSleepingWristTemperature": return "apple_sleeping_wrist_temperature"
        default: return nil
        }
    }

    static func unitName(for id: HKQuantityTypeIdentifier) -> String {
        if let extra = Self.extraUnitName(for: id) { return extra }
        switch id {
        case .heartRate, .restingHeartRate, .respiratoryRate, .walkingHeartRateAverage,
             .heartRateRecoveryOneMinute:
            return "count/min"
        case .stepCount, .flightsClimbed: return "count"
        case .activeEnergyBurned, .basalEnergyBurned: return "kcal"
        case .distanceWalkingRunning: return "km"
        case .appleExerciseTime, .appleStandTime: return "min"
        case .heartRateVariabilitySDNN: return "ms"
        case .oxygenSaturation: return "%"
        case .bodyMass: return "kg"
        case .vo2Max: return "mL/kg/min"
        case .walkingSpeed: return "m/s"
        case .walkingStepLength: return "m"
        case .walkingDoubleSupportPercentage, .walkingAsymmetryPercentage: return "%"
        case .runningPower: return "W"
        case .runningVerticalOscillation: return "cm"
        case .runningGroundContactTime: return "ms"
        case .headphoneAudioExposure: return "dBASPL"
        // 2026-12-18：营养 + 其它 HAE 曾采指标
        case .dietaryEnergyConsumed: return "kcal"
        case .dietaryProtein, .dietaryCarbohydrates, .dietaryFatTotal, .dietaryFiber, .dietarySugar: return "g"
        case .dietaryWater: return "mL"
        case .dietaryCaffeine: return "mg"
        case .sixMinuteWalkTestDistance: return "m"
        case .bodyFatPercentage: return "%"
        case .leanBodyMass: return "kg"
        case .waistCircumference: return "m"
        default: return ""
        }
    }

    private static func extraUnitName(for id: HKQuantityTypeIdentifier) -> String? {
        switch id.rawValue {
        case "HKQuantityTypeIdentifierEnvironmentalAudioExposure": return "dBASPL"
        case "HKQuantityTypeIdentifierPhysicalEffort": return "kcal/hr·kg"
        case "HKQuantityTypeIdentifierTimeInDaylight": return "min"
        case "HKQuantityTypeIdentifierStairSpeedUp", "HKQuantityTypeIdentifierStairSpeedDown": return "m/s"
        case "HKQuantityTypeIdentifierAppleSleepingBreathingDisturbances": return "count"
        case "HKQuantityTypeIdentifierAppleSleepingWristTemperature": return "degC"
        default: return nil
        }
    }

    static func unit(for id: HKQuantityTypeIdentifier) -> HKUnit {
        if let extra = Self.extraUnit(for: id) { return extra }
        switch id {
        case .heartRate, .restingHeartRate, .respiratoryRate, .walkingHeartRateAverage,
             .heartRateRecoveryOneMinute:
            return HKUnit.count().unitDivided(by: .minute())
        case .stepCount, .flightsClimbed:
            return .count()
        case .activeEnergyBurned, .basalEnergyBurned:
            return .kilocalorie()
        case .distanceWalkingRunning:
            return .meter()  // 上报时转 km
        case .appleExerciseTime, .appleStandTime:
            return .minute()
        case .heartRateVariabilitySDNN:
            return HKUnit.secondUnit(with: .milli)
        case .oxygenSaturation:
            return .percent()
        case .bodyMass:
            return HKUnit.gramUnit(with: .kilo)
        case .vo2Max:
            return HKUnit.literUnit(with: .milli)
                .unitDivided(by: .minute())
                .unitDivided(by: HKUnit.gramUnit(with: .kilo))
        case .walkingSpeed:
            return HKUnit.meter().unitDivided(by: .second())
        case .walkingStepLength:
            return .meter()
        case .walkingDoubleSupportPercentage, .walkingAsymmetryPercentage:
            return .percent()
        case .runningPower:
            return .watt()
        case .runningVerticalOscillation:
            return HKUnit.meterUnit(with: .centi)
        case .runningGroundContactTime:
            return HKUnit.secondUnit(with: .milli)
        case .headphoneAudioExposure:
            return .decibelAWeightedSoundPressureLevel()
        // 2026-12-18：营养 + 其它 HAE 曾采指标
        case .dietaryEnergyConsumed:
            return .kilocalorie()
        case .dietaryProtein, .dietaryCarbohydrates, .dietaryFatTotal, .dietaryFiber, .dietarySugar:
            return .gram()
        case .dietaryWater:
            return HKUnit.literUnit(with: .milli)
        case .dietaryCaffeine:
            return HKUnit.gramUnit(with: .milli)
        case .sixMinuteWalkTestDistance:
            return .meter()
        case .bodyFatPercentage:
            return .percent()
        case .leanBodyMass:
            return HKUnit.gramUnit(with: .kilo)
        case .waistCircumference:
            return .meter()
        default:
            return .count()
        }
    }

    private static func extraUnit(for id: HKQuantityTypeIdentifier) -> HKUnit? {
        switch id.rawValue {
        case "HKQuantityTypeIdentifierEnvironmentalAudioExposure":
            return .decibelAWeightedSoundPressureLevel()
        case "HKQuantityTypeIdentifierPhysicalEffort":
            return HKUnit.kilocalorie().unitDivided(by: .hour())
                .unitDivided(by: HKUnit.gramUnit(with: .kilo))
        case "HKQuantityTypeIdentifierTimeInDaylight":
            return .minute()
        case "HKQuantityTypeIdentifierStairSpeedUp", "HKQuantityTypeIdentifierStairSpeedDown":
            return HKUnit.meter().unitDivided(by: .second())
        case "HKQuantityTypeIdentifierAppleSleepingBreathingDisturbances":
            return .count()
        case "HKQuantityTypeIdentifierAppleSleepingWristTemperature":
            return .degreeCelsius()
        default:
            return nil
        }
    }
}
