import Foundation
import AgentCore
#if canImport(BackgroundTasks)
import BackgroundTasks
#endif

// MARK: - 定时任务（s12）

/// iOS 的现实：没有常驻进程，也不能保证准点。
/// 策略：前台运行时用 in-app timer 精确触发；退到后台用 BGTaskScheduler 争取机会；
/// 需要「绝对可靠」的定时，引导用户去「快捷指令」建个人自动化（见 App 的 App Intents）。
public actor ScheduleStore {
    private let fileStore: FileStore
    private var schedules: [ScheduleRecord] = []
    private var loaded = false

    public init(fileStore: FileStore) { self.fileStore = fileStore }

    private func ensureLoaded() async {
        guard !loaded else { return }
        schedules = await fileStore.loadSchedules()
        loaded = true
    }

    public func all() async -> [ScheduleRecord] {
        await ensureLoaded()
        return schedules.sorted { $0.nextFireAt ?? .distantFuture < $1.nextFireAt ?? .distantFuture }
    }

    public func upsert(_ record: ScheduleRecord) async throws {
        await ensureLoaded()
        var record = record
        record.nextFireAt = Self.nextFire(after: .now, cadence: record.cadence,
                                          hour: record.hour, minute: record.minute)
        if let index = schedules.firstIndex(where: { $0.id == record.id }) {
            schedules[index] = record
        } else {
            schedules.append(record)
        }
        try await fileStore.saveSchedules(schedules)
    }

    public func delete(_ id: UUID) async throws {
        await ensureLoaded()
        schedules.removeAll { $0.id == id }
        try await fileStore.saveSchedules(schedules)
    }

    public func due(now: Date = .now) async -> [ScheduleRecord] {
        await ensureLoaded()
        return schedules.filter { $0.isEnabled && ($0.nextFireAt ?? .distantFuture) <= now }
    }

    public func markFired(_ id: UUID) async throws {
        await ensureLoaded()
        guard let index = schedules.firstIndex(where: { $0.id == id }) else { return }
        schedules[index].lastRunAt = .now
        schedules[index].nextFireAt = Self.nextFire(after: .now,
                                                    cadence: schedules[index].cadence,
                                                    hour: schedules[index].hour,
                                                    minute: schedules[index].minute)
        try await fileStore.saveSchedules(schedules)
    }

    public static func nextFire(after date: Date, cadence: ScheduleRecord.Cadence,
                                hour: Int, minute: Int) -> Date {
        var calendar = Calendar.current
        calendar.timeZone = .current
        let startOfDay = calendar.startOfDay(for: date)
        switch cadence {
        case .hourly:
            return calendar.date(byAdding: .hour, value: 1, to: date) ?? date
        case .daily, .weekdays, .weekly:
            var components = DateComponents()
            components.hour = hour
            components.minute = minute
            var candidate = calendar.date(byAdding: components, to: startOfDay) ?? date
            while candidate <= date {
                candidate = calendar.date(byAdding: .day, value: 1, to: candidate) ?? candidate
            }
            if cadence == .weekdays {
                while calendar.isDateInWeekend(candidate) {
                    candidate = calendar.date(byAdding: .day, value: 1, to: candidate) ?? candidate
                }
            }
            if cadence == .weekly {
                candidate = calendar.date(byAdding: .day, value: 7, to: candidate) ?? candidate
            }
            return candidate
        }
    }
}

// MARK: - 后台续跑

/// 让 App 启动时就能注册 BGTask，而真正的维护逻辑可以在 AppModel 初始化后注入。
public final class BackgroundWork: @unchecked Sendable {
    public static let shared = BackgroundWork()
    private let lock = NSLock()
    private var work: (@Sendable () async -> Bool)?

    private init() {}

    public func install(_ work: @escaping @Sendable () async -> Bool) {
        lock.lock()
        self.work = work
        lock.unlock()
    }

    public func run() async -> Bool {
        lock.lock()
        let current = work
        lock.unlock()
        guard let current else { return false }
        return await current()
    }
}

#if canImport(BackgroundTasks)
public final class BackgroundScheduler: @unchecked Sendable {
    public static let shared = BackgroundScheduler()
    public static let maintenanceIdentifier = "com.example.agentapp.maintenance"

    private var handler: (@Sendable () async -> Bool)?

    private init() {}

    /// 必须在 App 启动完成前调用（AppDelegate/App.init）
    public func register(identifier: String = BackgroundScheduler.maintenanceIdentifier,
                         handler: @escaping @Sendable () async -> Bool) {
        self.handler = handler
        BGTaskScheduler.shared.register(forTaskWithIdentifier: identifier, using: nil) { task in
            guard let processing = task as? BGProcessingTask else {
                task.setTaskCompleted(success: false)
                return
            }
            let work = Task {
                let success = await handler()
                processing.setTaskCompleted(success: success)
            }
            processing.expirationHandler = { work.cancel() }
            BackgroundScheduler.shared.scheduleNext()
        }
    }

    public func scheduleNext(after seconds: TimeInterval = 15 * 60) {
        let request = BGProcessingTaskRequest(identifier: Self.maintenanceIdentifier)
        request.requiresNetworkConnectivity = true
        request.requiresExternalPower = false
        request.earliestBeginDate = Date(timeIntervalSinceNow: seconds)
        do {
            try BGTaskScheduler.shared.submit(request)
        } catch {
            // 模拟器 / 未配置 Info.plist 时会失败，交给前台定时兜底
        }
    }
}
#endif
