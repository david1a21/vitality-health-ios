import Foundation
import HealthKit
import Capacitor

/**
 * 元气健康 · Apple 健康（HealthKit）读取插件
 * 只读取用户授权的数据并返回给本地 WebView；数据不会上传到任何服务器。
 */
@objc(AppleHealthPlugin)
public class AppleHealthPlugin: CAPPlugin {
    private let store = HKHealthStore()
    private let defaults = UserDefaults.standard
    private let connectedKey = "vitality.appleHealth.connected"
    private let lastSyncKey = "vitality.appleHealth.lastSync"

    private var calendar: Calendar {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = .current
        return cal
    }

    private func dayKey(_ date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = .current
        f.dateFormat = "yyyy-MM-dd"
        return f.string(from: date)
    }

    private func startOfDay(_ day: Date) -> Date {
        return calendar.startOfDay(for: day)
    }

    private func quantityType(_ id: HKQuantityTypeIdentifier) -> HKQuantityType? {
        return HKObjectType.quantityType(forIdentifier: id)
    }

    private func doubleValue(_ q: HKQuantity?, unit: HKUnit) -> Double? {
        guard let q = q else { return nil }
        return q.doubleValue(for: unit)
    }

    @objc func status(_ call: CAPPluginCall) {
        var out: [String: Any] = ["ok": true, "connected": false, "lastSync": 0]
        if HKHealthStore.isHealthDataAvailable() {
            out["connected"] = defaults.bool(forKey: connectedKey)
            out["lastSync"] = (defaults.object(forKey: lastSyncKey) as? Double) ?? 0
        }
        call.resolve(out)
    }

    @objc func request(_ call: CAPPluginCall) {
        guard HKHealthStore.isHealthDataAvailable() else {
            call.resolve(["ok": false, "message": "此设备不支持 Apple 健康"])
            return
        }
        var readTypes = Set<HKObjectType>()
        let ids: [HKQuantityTypeIdentifier] = [.stepCount, .heartRate, .restingHeartRate, .oxygenSaturation, .activeEnergyBurned]
        for id in ids {
            if let t = quantityType(id) { readTypes.insert(t) }
        }
        if let sleep = HKObjectType.categoryType(forIdentifier: .sleepAnalysis) {
            readTypes.insert(sleep)
        }
        store.requestAuthorization(toShare: Set<HKSampleType>(), read: readTypes) { [weak self] success, error in
            DispatchQueue.main.async {
                if success {
                    self?.defaults.set(true, forKey: self?.connectedKey ?? "vitality.appleHealth.connected")
                    call.resolve(["ok": true])
                } else {
                    let msg = error?.localizedDescription ?? "没有获得 Apple 健康读取权限"
                    call.resolve(["ok": false, "message": "授权失败：\(msg)"])
                }
            }
        }
    }

    @objc func disconnect(_ call: CAPPluginCall) {
        defaults.set(false, forKey: connectedKey)
        call.resolve(["ok": true])
    }

    @objc func fetchData(_ call: CAPPluginCall) {
        guard HKHealthStore.isHealthDataAvailable() else {
            call.resolve(["ok": false, "code": "UNAVAILABLE", "message": "此设备不支持 Apple 健康"])
            return
        }
        let days = max(1, min(31, call.getInt("days", 14)))
        let cal = calendar
        let now = Date()
        let todayStart = startOfDay(now)
        guard let firstStart = cal.date(byAdding: .day, value: -(days - 1), to: todayStart) else {
            call.resolve(["ok": false, "message": "日期计算失败"])
            return
        }

        let lock = NSLock()
        var buckets: [String: [String: Any]] = [:]
        var hrSamplesByDay: [String: [(Date, Int)]] = [:]
        let group = DispatchGroup()
        let work = DispatchQueue(label: "com.zhu.vitality.healthkit", qos: .userInitiated)

        func touch(_ key: String) {
            lock.lock()
            if buckets[key] == nil { buckets[key] = ["day": key] }
            lock.unlock()
        }
        func setMetric(_ key: String, _ field: String, _ value: Any) {
            lock.lock()
            if buckets[key] == nil { buckets[key] = ["day": key] }
            buckets[key]?[field] = value
            lock.unlock()
        }

        let predicate = HKQuery.predicateForSamples(withStart: firstStart, end: now, options: .strictStartDate)
        let interval = DateComponents(day: 1)
        let anchor = firstStart

        // 1. 步数（按天累计）
        if let stepsType = quantityType(.stepCount) {
            group.enter()
            let q = HKStatisticsCollectionQuery(quantityType: stepsType, quantitySamplePredicate: predicate, options: .cumulativeSum, anchorDate: anchor, intervalComponents: interval)
            q.initialResultsHandler = { _, results, _ in
                results?.enumerateStatistics(from: firstStart, to: now) { stat, _ in
                    if let sum = stat.sumQuantity() {
                        let v = Int(sum.doubleValue(for: HKUnit.count()).rounded())
                        if v > 0 { setMetric(self.dayKey(stat.startDate), "steps", v) }
                    }
                }
                group.leave()
            }
            store.execute(q)
        }

        // 2. 活动能量（千卡）
        if let energyType = quantityType(.activeEnergyBurned) {
            group.enter()
            let q = HKStatisticsCollectionQuery(quantityType: energyType, quantitySamplePredicate: predicate, options: .cumulativeSum, anchorDate: anchor, intervalComponents: interval)
            q.initialResultsHandler = { _, results, _ in
                results?.enumerateStatistics(from: firstStart, to: now) { stat, _ in
                    if let sum = stat.sumQuantity() {
                        let v = Int(sum.doubleValue(for: HKUnit.kilocalorie()).rounded())
                        if v > 0 { setMetric(self.dayKey(stat.startDate), "kcal", v) }
                    }
                }
                group.leave()
            }
            store.execute(q)
        }

        // 3. 静息心率（按天平均）
        if let rhrType = quantityType(.restingHeartRate) {
            group.enter()
            let q = HKStatisticsCollectionQuery(quantityType: rhrType, quantitySamplePredicate: predicate, options: .discreteAverage, anchorDate: anchor, intervalComponents: interval)
            q.initialResultsHandler = { _, results, _ in
                let unit = HKUnit.count().unitDivided(by: HKUnit.minute())
                results?.enumerateStatistics(from: firstStart, to: now) { stat, _ in
                    if let avg = stat.averageQuantity()?.doubleValue(for: unit), avg > 0 {
                        setMetric(self.dayKey(stat.startDate), "resting", Int(avg.rounded()))
                    }
                }
                group.leave()
            }
            store.execute(q)
        }

        // 4. 心率样本：生成每日最低/最高/最后值，并保留今天的心率曲线
        if let hrType = quantityType(.heartRate) {
            group.enter()
            let sort = NSSortDescriptor(key: HKSampleSortIdentifierEndDate, ascending: true)
            let q = HKSampleQuery(sampleType: hrType, predicate: predicate, limit: HKObjectQueryNoLimit, sortDescriptors: [sort]) { _, samples, _ in
                let unit = HKUnit.count().unitDivided(by: HKUnit.minute())
                if let list = samples as? [HKQuantitySample] {
                    for s in list {
                        let v = Int(s.quantity.doubleValue(for: unit).rounded())
                        if v < 25 || v > 240 { continue }
                        let t = s.endDate
                        let key = self.dayKey(t)
                        lock.lock()
                        var day = buckets[key] ?? ["day": key]
                        let oldMin = (day["hrMin"] as? Int) ?? 0
                        let oldMax = (day["hrMax"] as? Int) ?? 0
                        day["hrMin"] = (oldMin > 0 && oldMin < v) ? oldMin : v
                        day["hrMax"] = (oldMax > 0 && oldMax > v) ? oldMax : v
                        day["hrLast"] = v
                        buckets[key] = day
                        if key == self.dayKey(Date()) {
                            var arr = hrSamplesByDay[key] ?? []
                            arr.append((t, v))
                            hrSamplesByDay[key] = arr
                        }
                        lock.unlock()
                    }
                }
                group.leave()
            }
            store.execute(q)
        }

        // 5. 血氧：每日最后一次与最低值
        if let spo2Type = quantityType(.oxygenSaturation) {
            group.enter()
            let sort = NSSortDescriptor(key: HKSampleSortIdentifierEndDate, ascending: true)
            let q = HKSampleQuery(sampleType: spo2Type, predicate: predicate, limit: HKObjectQueryNoLimit, sortDescriptors: [sort]) { _, samples, _ in
                if let list = samples as? [HKQuantitySample] {
                    for s in list {
                        var v = s.quantity.doubleValue(for: HKUnit.percent())
                        if v <= 1.5 { v *= 100 }
                        let iv = Int(v.rounded())
                        if iv < 50 || iv > 100 { continue }
                        let key = self.dayKey(s.endDate)
                        lock.lock()
                        var day = buckets[key] ?? ["day": key]
                        let oldMin = (day["spo2Min"] as? Int) ?? 0
                        day["spo2"] = iv
                        day["spo2Min"] = (oldMin > 0 && oldMin < iv) ? oldMin : iv
                        buckets[key] = day
                        lock.unlock()
                    }
                }
                group.leave()
            }
            store.execute(q)
        }

        // 6. 睡眠：按醒来日期归并（前一晚 18:00 到当天 12:00 的睡眠）
        if let sleepType = HKObjectType.categoryType(forIdentifier: .sleepAnalysis) {
            group.enter()
            let sleepStart = cal.date(byAdding: .hour, value: -12, to: firstStart) ?? firstStart
            let sc = HKQuery.predicateForSamples(withStart: sleepStart, end: now, options: [])
            let sort = NSSortDescriptor(key: HKSampleSortIdentifierStartDate, ascending: true)
            let q = HKSampleQuery(sampleType: sleepType, predicate: sc, limit: HKObjectQueryNoLimit, sortDescriptors: [sort]) { _, samples, _ in
                guard let list = samples as? [HKCategorySample], !list.isEmpty else { group.leave(); return }
                struct Agg { var deep = 0.0; var light = 0.0; var rem = 0.0; var awake = 0.0; var start = Date.distantFuture; var end = Date.distantPast }
                var aggs: [String: Agg] = [:]
                for s in list {
                    // HealthKit 睡眠分类原始值（跨 iOS 版本稳定）：
                    // 0=inBed，1=asleepUnspecified（旧版 asleep），2=awake，3=asleepCore，4=asleepDeep，5=asleepREM
                    let v = Int(s.value)
                    if v == 0 { continue }
                    let dur = max(0, s.endDate.timeIntervalSince(s.startDate))
                    if dur <= 0 { continue }
                    let hour = cal.component(.hour, from: s.endDate)
                    var dayDate = self.startOfDay(s.endDate)
                    if hour >= 18 {
                        guard let next = cal.date(byAdding: .day, value: 1, to: dayDate) else { continue }
                        dayDate = next
                    } else if hour >= 12 {
                        // 白天小睡不计入夜间睡眠，避免污染当晚规律
                        continue
                    }
                    let key = self.dayKey(dayDate)
                    var a = aggs[key] ?? Agg()
                    if v == 2 {
                        a.awake += dur
                    } else if v == 4 {
                        a.deep += dur
                    } else if v == 5 {
                        a.rem += dur
                    } else {
                        // 1=未分期（旧版 asleep）、3=核心睡眠，都归入浅睡
                        a.light += dur
                    }
                    if s.startDate < a.start { a.start = s.startDate }
                    if s.endDate > a.end { a.end = s.endDate }
                    aggs[key] = a
                }
                for (key, a) in aggs {
                    let asleep = a.deep + a.light + a.rem
                    if asleep < 1200 { continue }
                    let sleep: [String: Any] = [
                        "dur": Int(asleep.rounded()),
                        "deep": Int(a.deep.rounded()),
                        "light": Int(a.light.rounded()),
                        "rem": Int(a.rem.rounded()),
                        "awake": Int(a.awake.rounded()),
                        "start": Int(a.start.timeIntervalSince1970 * 1000),
                        "end": Int(a.end.timeIntervalSince1970 * 1000)
                    ]
                    setMetric(key, "sleep", sleep)
                }
                group.leave()
            }
            store.execute(q)
        }

        group.notify(queue: work) { [weak self] in
            guard let self = self else { return }
            self.defaults.set(Date().timeIntervalSince1970 * 1000, forKey: self.lastSyncKey)
            lock.lock()
            let snapshot = buckets
            let hrMap = hrSamplesByDay
            lock.unlock()

            let nowMs = Int(Date().timeIntervalSince1970 * 1000)
            let todayKey = self.dayKey(Date())
            var daysOut: [[String: Any]] = []
            for i in 0..<days {
                guard let d = cal.date(byAdding: .day, value: i, to: firstStart) else { continue }
                let key = self.dayKey(d)
                guard var day = snapshot[key] else { continue }
                let hasMetric = ["steps", "kcal", "resting", "hrMin", "hrMax", "hrLast", "spo2", "spo2Min", "sleep"].contains { day[$0] != nil }
                if !hasMetric { continue }
                day["day"] = key
                day["updated"] = nowMs
                daysOut.append(day)
            }

            var hrOut: [[String: Any]] = []
            var hrDay = todayKey
            if let arr = hrMap[todayKey] {
                let tail = arr.suffix(220)
                for (date, value) in tail {
                    hrOut.append(["t": Int(date.timeIntervalSince1970 * 1000), "v": value])
                }
            } else if let y = cal.date(byAdding: .day, value: -1, to: Date()) {
                let yk = self.dayKey(y)
                if let arr = hrMap[yk] { hrDay = yk; for (date, value) in arr.suffix(220) { hrOut.append(["t": Int(date.timeIntervalSince1970 * 1000), "v": value]) } }
            }

            DispatchQueue.main.async {
                if daysOut.isEmpty {
                    call.resolve([
                        "ok": true, "days": [], "hr": [], "hrDay": todayKey,
                        "message": "Apple 健康最近 \(days) 天没有读到记录：请先在「健康」App 里确认有步数/心率/睡眠数据，并在 设置 → 健康 → 数据访问权限 里允许元气健康读取。"
                    ])
                } else {
                    call.resolve(["ok": true, "days": daysOut, "hr": hrOut, "hrDay": hrDay])
                }
            }
        }
    }
}

extension AppleHealthPlugin: CAPBridgedPlugin {
    @objc public var identifier: String { "AppleHealthPlugin" }
    @objc public var jsName: String { "AppleHealth" }
    @objc public var pluginMethods: [CAPPluginMethod] {
        [
            CAPPluginMethod(name: "status", returnType: CAPPluginReturnPromise),
            CAPPluginMethod(name: "request", returnType: CAPPluginReturnPromise),
            CAPPluginMethod(name: "disconnect", returnType: CAPPluginReturnPromise),
            CAPPluginMethod(name: "fetchData", returnType: CAPPluginReturnPromise)
        ]
    }
}
