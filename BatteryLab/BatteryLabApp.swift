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

    var health: Double? {
        guard let maxCapacity, let designCapacity, designCapacity > 0 else { return nil }
        return maxCapacity / designCapacity * 100
    }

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
        case .charging: snapshot.state = "正在充电"
        case .full: snapshot.state = "已充满"
        case .unplugged: snapshot.state = "未连接电源"
        default: snapshot.state = "未知"
        }

        // 动态探测系统电源服务符号，不链接私有 IOKit 模块。
        // 若当前 iOS 不导出这些符号，安全回退为不可读，不显示伪造容量。
        if let power = PowerSourceReader.read() {
            snapshot.currentCapacity = power.currentCapacity
            snapshot.maxCapacity = power.maxCapacity
            snapshot.externalPower = power.externalPower
        }

        data = snapshot
        lastUpdated = Date()
    }
}

private enum PowerSourceReader {
    private typealias CopyInfo = @convention(c) () -> Unmanaged<CFTypeRef>?
    private typealias CopyList = @convention(c) (CFTypeRef) -> Unmanaged<CFArray>?
    private typealias GetDescription = @convention(c) (CFTypeRef, CFTypeRef) -> Unmanaged<CFDictionary>?

    struct Result {
        let currentCapacity: Double?
        let maxCapacity: Double?
        let externalPower: Bool
    }

    static func read() -> Result? {
        guard let handle = dlopen(nil, RTLD_NOW) else { return nil }
        defer { dlclose(handle) }

        guard
            let copyInfoSymbol = dlsym(handle, "IOPSCopyPowerSourcesInfo"),
            let copyListSymbol = dlsym(handle, "IOPSCopyPowerSourcesList"),
            let descriptionSymbol = dlsym(handle, "IOPSGetPowerSourceDescription")
        else { return nil }

        let copyInfo = unsafeBitCast(copyInfoSymbol, to: CopyInfo.self)
        let copyList = unsafeBitCast(copyListSymbol, to: CopyList.self)
        let getDescription = unsafeBitCast(descriptionSymbol, to: GetDescription.self)

        guard let info = copyInfo()?.takeRetainedValue(),
              let list = copyList(info)?.takeRetainedValue() as? [AnyObject],
              let source = list.first,
              let rawDescription = getDescription(info, source)?.takeUnretainedValue()
        else { return nil }

        let description = rawDescription as NSDictionary
        let current = (description["Current Capacity"] as? NSNumber)?.doubleValue
        let maximum = (description["Max Capacity"] as? NSNumber)?.doubleValue
        let state = description["Power Source State"] as? String
        return Result(
            currentCapacity: current,
            maxCapacity: maximum,
            externalPower: state == "AC Power"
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
                            metric("当前剩余容量", value(model.data.currentCapacity, unit: "mAh"), note: "系统电源服务可读值")
                            Divider()
                            metric("当前满充容量", value(model.data.maxCapacity, unit: "mAh"), note: "系统电源服务可读值")
                            Divider()
                            metric("设计容量", value(model.data.designCapacity, unit: "mAh"), note: "当前系统接口未提供")
                            Divider()
                            metric("电池健康度", value(model.data.health, unit: "%"), note: "满充容量 ÷ 设计容量")
                            Divider()
                            metric("循环次数", value(model.data.cycleCount, unit: "次"), note: "当前系统接口未提供")
                        }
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
                    Text("本应用由独立 Swift 源码编写，Bundle ID 为 cc.yproblem.batterylab。电量通过 iOS 设备接口读取；容量模块会动态探测系统电源服务是否可用。")
                    Text("设计容量、循环次数、电芯温度、电芯电压/电流及 USB-PD 协商档位并未由普通 iOS App 稳定开放。界面显示“系统未开放”表示当前版本没有取得可验证的真实数据。")
                    Text("电池端功率与充电器输入侧功率不是同一个测量值。只有在同时取得真实电压和电流后才计算功率。")
                    Text("本版本不伪造历史曲线；后续只有在数据源可验证时才记录。")
                }
            }
            .navigationTitle("数据说明")
        }
        .navigationViewStyle(StackNavigationViewStyle())
    }

    private func value(_ number: Double?, unit: String) -> String {
        guard let number else { return "系统未开放" }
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
                .foregroundStyle(value == "系统未开放" ? .secondary : .primary)
                .multilineTextAlignment(.trailing)
        }
        .padding(.vertical, 7)
    }
}
