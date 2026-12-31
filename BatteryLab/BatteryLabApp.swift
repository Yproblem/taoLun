import SwiftUI
import UIKit
import CoreFoundation
import Darwin

@main
struct BatteryLabApp: App {
    var body: some Scene { WindowGroup { DashboardView() } }
}

struct BatterySnapshot {
    var level: Double = -1
    var state: String = "未知"
    var voltage: Double?
    var current: Double?
    var temperature: Double?
    var currentCapacity: Double?
    var maxCapacity: Double?
    var designCapacity: Double?
    var cycleCount: Double?
    var externalPower = false
    var readerStatus = "正在检测电池服务…"
    var readerDetails: [String] = []

    // 仅在读取到以 mAh 表示的原始容量和设计容量时计算。
    var health: Double? {
        guard let maxCapacity, let designCapacity, designCapacity > 0 else { return nil }
        return maxCapacity / designCapacity * 100
    }

    // 电压以 V、电流以 mA 表示，结果为 W。
    var power: Double? {
        guard let voltage, let current else { return nil }
        return abs(voltage * current / 1000.0)
    }
}

@MainActor
final class BatteryModel: ObservableObject {
    @Published var data = BatterySnapshot()
    @Published var lastUpdated = Date()
    private var timer: Timer?

    init() {
        refresh()
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
    }

    deinit { timer?.invalidate() }

    func refresh() {
        UIDevice.current.isBatteryMonitoringEnabled = true
        var snapshot = BatterySnapshot()
        let level = UIDevice.current.batteryLevel
        snapshot.level = level < 0 ? -1 : Double(level) * 100

        switch UIDevice.current.batteryState {
        case .charging:
            snapshot.state = "正在充电"
            snapshot.externalPower = true
        case .full:
            snapshot.state = "已充满"
            snapshot.externalPower = true
        case .unplugged:
            snapshot.state = "未连接电源"
        default:
            snapshot.state = "未知"
        }

        // IOPS 的 Current Capacity / Max Capacity 对 Apple 内置电池通常是百分比，
        // 不能当作 mAh。这里改为探测 AppleSmartBattery / IOPMPowerSource 属性。
        let probe = IORegistryBatteryReader.read()
        snapshot.currentCapacity = probe.currentCapacity
        snapshot.maxCapacity = probe.maxCapacity
        snapshot.designCapacity = probe.designCapacity
        snapshot.cycleCount = probe.cycleCount
        snapshot.voltage = probe.voltage
        snapshot.current = probe.current
        snapshot.temperature = probe.temperature
        snapshot.readerStatus = probe.status
        snapshot.readerDetails = probe.details

        data = snapshot
        lastUpdated = Date()
    }
}

/// 运行时探测 IOKit 符号，避免把 iOS 私有 IOKit 头文件直接链接进 App。
/// 是否能访问 AppleSmartBattery 仍由目标 iOS 版本和进程权限决定。
private enum IORegistryBatteryReader {
    private typealias ServiceMatching = @convention(c) (UnsafePointer<CChar>) -> Unmanaged<CFMutableDictionary>?
    private typealias GetMatchingService = @convention(c) (UInt32, CFDictionary) -> UInt32
    private typealias CreateProperties = @convention(c) (UInt32, UnsafeMutablePointer<Unmanaged<CFMutableDictionary>?>, CFAllocator?, UInt32) -> Int32
    private typealias ReleaseObject = @convention(c) (UInt32) -> Int32

    struct Result {
        var currentCapacity: Double?
        var maxCapacity: Double?
        var designCapacity: Double?
        var cycleCount: Double?
        var voltage: Double?
        var current: Double?
        var temperature: Double?
        var status: String
        var details: [String]
    }

    static func read() -> Result {
        guard let handle = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_NOW) else {
            return empty("系统未允许加载 IOKit 电池服务", details: ["IOKit framework 不可用"])
        }
        defer { dlclose(handle) }

        guard
            let matchingSymbol = dlsym(handle, "IOServiceMatching"),
            let getServiceSymbol = dlsym(handle, "IOServiceGetMatchingService"),
            let createPropertiesSymbol = dlsym(handle, "IORegistryEntryCreateCFProperties"),
            let releaseSymbol = dlsym(handle, "IOObjectRelease")
        else {
            return empty("当前系统未提供所需的 IOKit 读取符号", details: ["缺少必要的 IORegistry 函数"])
        }

        let serviceMatching = unsafeBitCast(matchingSymbol, to: ServiceMatching.self)
        let getMatchingService = unsafeBitCast(getServiceSymbol, to: GetMatchingService.self)
        let createProperties = unsafeBitCast(createPropertiesSymbol, to: CreateProperties.self)
        let releaseObject = unsafeBitCast(releaseSymbol, to: ReleaseObject.self)

        let serviceNames = ["AppleSmartBattery", "IOPMPowerSource"]
        var lastFailure = "未找到电池服务"

        for serviceName in serviceNames {
            guard let unmanagedMatch = serviceName.withCString({ serviceMatching($0) }) else {
                continue
            }

            let match = unmanagedMatch.takeRetainedValue()
            // IOServiceGetMatchingService 会消费 matching dictionary；额外 retain
            // 一次，避免与 Swift 管理的引用发生所有权冲突。
            CFRetain(match)
            let service = getMatchingService(0, match as CFDictionary)
            guard service != 0 else {
                lastFailure = "系统没有向当前 App 暴露 \(serviceName)"
                continue
            }
            defer { _ = releaseObject(service) }

            var unmanagedProperties: Unmanaged<CFMutableDictionary>?
            let resultCode = createProperties(service, &unmanagedProperties, kCFAllocatorDefault, 0)
            guard resultCode == 0, let properties = unmanagedProperties?.takeRetainedValue() else {
                lastFailure = "已找到 \(serviceName)，但系统拒绝读取属性（错误码 \(resultCode)）"
                continue
            }

            let dictionary = properties as NSDictionary
            var merged: [String: Any] = dictionary as? [String: Any] ?? [:]
            if let batteryData = dictionary["BatteryData"] as? NSDictionary {
                batteryData.forEach { key, value in
                    if let stringKey = key as? String {
                        merged[stringKey] = value
                    }
                }
            }

            func number(_ keys: [String]) -> Double? {
                for key in keys {
                    if let value = merged[key] as? NSNumber {
                        return value.doubleValue
                    }
                    if let value = merged[key] as? String, let parsed = Double(value) {
                        return parsed
                    }
                }
                return nil
            }

            // 只接受典型电芯容量范围内的 mAh 值。IOPS 的 90 / 100 百分比
            // 不可能通过此检查，因此不会再显示成 90 mAh / 100 mAh。
            func capacity(_ keys: [String]) -> Double? {
                guard let value = number(keys), value >= 200, value <= 10000 else { return nil }
                return value
            }

            let currentCapacity = capacity(["AppleRawCurrentCapacity", "CurrentCapacity"])
            let maxCapacity = capacity(["AppleRawMaxCapacity", "MaxCapacity"])
            let designCapacity = capacity(["DesignCapacity"])
            let cycleCount = number(["CycleCount", "BatteryCycleCount"]).flatMap {
                $0 >= 0 && $0 <= 10000 ? $0 : nil
            }

            let rawVoltage = number(["Voltage"])
            let voltage: Double? = {
                guard let rawVoltage, rawVoltage > 0, rawVoltage < 10000 else { return nil }
                return rawVoltage > 20 ? rawVoltage / 1000.0 : rawVoltage
            }()

            let current = number(["Amperage", "InstantAmperage"]).flatMap {
                abs($0) <= 10000 ? $0 : nil
            }

            let rawTemperature = number(["Temperature"])
            let temperature: Double? = {
                guard let rawTemperature else { return nil }
                let celsius: Double
                if rawTemperature >= 2000 && rawTemperature <= 4000 {
                    celsius = rawTemperature / 10.0 - 273.15
                } else if rawTemperature >= 20000 && rawTemperature <= 40000 {
                    celsius = rawTemperature / 100.0 - 273.15
                } else {
                    celsius = rawTemperature
                }
                return celsius >= -20 && celsius <= 100 ? celsius : nil
            }()

            let knownKeys = [
                "AppleRawCurrentCapacity", "AppleRawMaxCapacity", "CurrentCapacity",
                "MaxCapacity", "DesignCapacity", "CycleCount", "Voltage",
                "Amperage", "InstantAmperage", "Temperature"
            ]
            let details = knownKeys.compactMap { key -> String? in
                guard let value = merged[key] else { return nil }
                return "\(key)：\(value)"
            }

            let hasAnyUsefulData = currentCapacity != nil || maxCapacity != nil ||
                designCapacity != nil || cycleCount != nil || voltage != nil ||
                current != nil || temperature != nil

            return Result(
                currentCapacity: currentCapacity,
                maxCapacity: maxCapacity,
                designCapacity: designCapacity,
                cycleCount: cycleCount,
                voltage: voltage,
                current: current,
                temperature: temperature,
                status: hasAnyUsefulData
                    ? "已读取 \(serviceName) 电池属性"
                    : "已连接 \(serviceName)，但没有取得可识别的电池数值",
                details: details.isEmpty ? ["系统未返回可识别的容量、电压或循环次数字段"] : details
            )
        }

        return empty("电池属性读取受限：\(lastFailure)", details: [
            "已尝试 AppleSmartBattery 和 IOPMPowerSource",
            "TrollStore 安装本身不保证获得系统电池服务权限"
        ])
    }

    private static func empty(_ status: String, details: [String]) -> Result {
        Result(
            currentCapacity: nil,
            maxCapacity: nil,
            designCapacity: nil,
            cycleCount: nil,
            voltage: nil,
            current: nil,
            temperature: nil,
            status: status,
            details: details
        )
    }
}

struct DashboardView: View {
    @StateObject private var model = BatteryModel()
    @State private var tab = 0
    private let background = Color(uiColor: .systemGroupedBackground)

    var body: some View {
        TabView(selection: $tab) {
            overview.tag(0).tabItem { Label("电池", systemImage: "battery.100") }
            monitor.tag(1).tabItem { Label("实时监控", systemImage: "waveform.path.ecg") }
            charger.tag(2).tabItem { Label("充电器", systemImage: "bolt") }
            notes.tag(3).tabItem { Label("说明", systemImage: "info.circle") }
        }
        .tint(.green)
        .preferredColorScheme(nil)
    }

    private var overview: some View {
        NavigationView {
            ScrollView {
                VStack(spacing: 16) {
                    VStack(spacing: 10) {
                        Image(systemName: model.data.externalPower ? "battery.100.bolt" : "battery.100")
                            .font(.system(size: 48))
                            .foregroundStyle(.green)
                        Text(model.data.level >= 0 ? "\(Int(model.data.level.rounded()))%" : "—")
                            .font(.system(size: 46, weight: .bold, design: .rounded))
                        Text(model.data.state).foregroundStyle(.secondary)
                        ProgressView(value: max(0, model.data.level), total: 100)
                            .tint(.green)
                            .padding(.horizontal, 26)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(22)
                    .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 22))

                    GroupBox("电池容量") {
                        VStack(spacing: 0) {
                            metric("当前剩余容量", value(model.data.currentCapacity, unit: "mAh"), note: "仅显示电池原始容量字段")
                            Divider()
                            metric("当前满充容量", value(model.data.maxCapacity, unit: "mAh"), note: "仅显示电池原始容量字段")
                            Divider()
                            metric("设计容量", value(model.data.designCapacity, unit: "mAh"), note: "来自电池属性；未取得则不估算")
                            Divider()
                            metric("估算电池健康度", value(model.data.health, unit: "%"), note: "满充容量 ÷ 设计容量，不等同苹果系统算法")
                            Divider()
                            metric("循环次数", value(model.data.cycleCount, unit: "次"), note: "来自电池属性")
                        }
                    }

                    GroupBox("底层读取状态") {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(model.data.readerStatus)
                                .font(.subheadline)
                                .fontWeight(.medium)
                            ForEach(model.data.readerDetails, id: \.self) { line in
                                Text(line)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .textSelection(.enabled)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }

                    Text("每 2 秒刷新 · \(model.lastUpdated.formatted(date: .omitted, time: .standard))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding()
            }
            .background(background)
            .navigationTitle("电池实验室")
        }
        .navigationViewStyle(StackNavigationViewStyle())
    }

    private var monitor: some View {
        NavigationView {
            List {
                Section("实时电池数据") {
                    metric("当前电量", model.data.level >= 0 ? String(format: "%.0f%%", model.data.level) : "系统未开放")
                    metric("当前电压", value(model.data.voltage, unit: "V"))
                    metric("实时电流", value(model.data.current, unit: "mA"))
                    metric("计算功率", value(model.data.power, unit: "W"), note: "电压 × 电流；需两项实测值")
                    metric("当前电池温度", value(model.data.temperature, unit: "°C"))
                }
                Section("底层读取状态") {
                    Text(model.data.readerStatus)
                    ForEach(model.data.readerDetails, id: \.self) { Text($0).font(.caption) }
                }
            }
            .navigationTitle("实时监控")
        }
        .navigationViewStyle(StackNavigationViewStyle())
    }

    private var charger: some View {
        NavigationView {
            List {
                Section("充电状态") {
                    metric("连接状态", model.data.state)
                    metric("无线充电", "系统未提供")
                }
                Section("充电协商信息") {
                    metric("当前充电协议", "系统未开放")
                    metric("最大握手功率", "系统未开放")
                    metric("充电器可用档位", "系统未开放")
                    metric("限制充电电压", "系统未开放")
                    metric("当前充电电压", "系统未开放")
                }
            }
            .navigationTitle("充电器信息")
        }
        .navigationViewStyle(StackNavigationViewStyle())
    }

    private var notes: some View {
        NavigationView {
            List {
                Section("数据来源") {
                    Text("本应用由独立 Swift 源码编写，Bundle ID 为 cc.yproblem.batterylab。当前电量和充电状态通过 iOS 设备接口读取。")
                    Text("电池容量不再使用 IOPS 的 Current Capacity / Max Capacity 数值，因为 Apple 内置电池通常以百分比发布这两个字段。")
                    Text("本版本额外尝试读取 AppleSmartBattery / IOPMPowerSource 的 IORegistry 属性。部分字段属于系统内部接口，是否可读取决于 iOS 版本和 App 权限。")
                    Text("只有通过容量范围校验的原始数值才会标记为 mAh；没有设计容量时不计算健康度。温度、电流和电压也仅在取得可识别字段时显示。")
                    Text("估算健康度是满充容量除以设计容量，不保证与 iOS 设置中的电池健康算法完全一致。")
                    Text("充电协议、USB-PD 档位和历史曲线尚未接入，本版本不会伪造这些数据。")
                }
            }
            .navigationTitle("数据说明")
        }
        .navigationViewStyle(StackNavigationViewStyle())
    }

    private func value(_ number: Double?, unit: String) -> String {
        guard let number else { return "暂未读取到" }
        return String(format: "%.1f %@", number, unit)
    }

    private func metric(_ title: String, _ value: String, note: String? = nil) -> some View {
        HStack(alignment: .center) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                if let note {
                    Text(note).font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 12)
            Text(value)
                .fontWeight(.semibold)
                .foregroundStyle(value == "暂未读取到" || value == "系统未开放" ? .secondary : .primary)
                .multilineTextAlignment(.trailing)
        }
        .padding(.vertical, 7)
    }
}
