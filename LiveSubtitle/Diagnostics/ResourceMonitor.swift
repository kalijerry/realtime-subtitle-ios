import Darwin
import Foundation
import Observation

/// 开发者用：每 2 秒采样一次本 App 的内存占用和 CPU 使用率，用来在真机上验证
/// “长时间录音内存平稳、功耗低”。只在打开开发者显示或进行朗读测试时运行。
@MainActor
@Observable
final class ResourceMonitor {
    /// 当前内存占用（MB）：phys_footprint，和 Xcode / 系统判断是否杀进程用的是同一个数
    private(set) var memoryMB: Double = 0
    private(set) var peakMemoryMB: Double = 0
    /// 最近一个采样间隔内的 CPU 使用率（100% = 占满一个核）
    private(set) var cpuPercent: Double = 0
    /// 开始以来平均 CPU 使用率
    private(set) var averageCPUPercent: Double = 0
    private(set) var thermalState: ProcessInfo.ThermalState = .nominal
    private(set) var elapsed: TimeInterval = 0

    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var startCPU: Double = 0
    @ObservationIgnored private var startDate = Date.now

    var isRunning: Bool { task != nil }

    func start(interval: Duration = .seconds(2)) {
        guard task == nil else { return }
        peakMemoryMB = 0
        startCPU = Self.cpuSeconds()
        startDate = .now
        sample(lastCPU: startCPU, lastDate: startDate)
        task = Task { [weak self] in
            var lastCPU = Self.cpuSeconds()
            var lastDate = Date.now
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                guard let self else { return }
                self.sample(lastCPU: lastCPU, lastDate: lastDate)
                lastCPU = Self.cpuSeconds()
                lastDate = .now
            }
        }
    }

    func stop() {
        task?.cancel()
        task = nil
    }

    private func sample(lastCPU: Double, lastDate: Date) {
        let now = Date.now
        let cpu = Self.cpuSeconds()
        memoryMB = Self.footprintMB()
        peakMemoryMB = max(peakMemoryMB, memoryMB)
        let span = now.timeIntervalSince(lastDate)
        if span > 0.1 { cpuPercent = (cpu - lastCPU) / span * 100 }
        elapsed = now.timeIntervalSince(startDate)
        if elapsed > 0.1 { averageCPUPercent = (cpu - startCPU) / elapsed * 100 }
        thermalState = ProcessInfo.processInfo.thermalState
    }

    static func footprintMB() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return 0 }
        return Double(info.phys_footprint) / 1_048_576
    }

    /// 进程累计 CPU 时间（用户态 + 内核态，秒）
    static func cpuSeconds() -> Double {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        func seconds(_ t: timeval) -> Double { Double(t.tv_sec) + Double(t.tv_usec) / 1_000_000 }
        return seconds(usage.ru_utime) + seconds(usage.ru_stime)
    }
}

extension ProcessInfo.ThermalState {
    var label: String {
        switch self {
        case .nominal: "正常"
        case .fair: "微热"
        case .serious: "较热"
        case .critical: "过热"
        @unknown default: "未知"
        }
    }
}
