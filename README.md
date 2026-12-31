# 电池实验室（BatteryLab）

独立编写的 iOS 电池信息读取 App。

- 显示 iOS 提供的当前电量与充电状态。
- 不再把 IOPS 的 Current Capacity / Max Capacity 当作 mAh：Apple 内置电源通常以百分比发布这两个数值。
- 尝试动态读取 AppleSmartBattery / IOPMPowerSource 的 IORegistry 属性，包括原始容量、设计容量、循环次数、电压、电流和温度。
- 首页显示底层读取状态与可识别字段，便于在目标设备上诊断权限和系统接口差异。
- 只有通过合理容量范围检查的原始容量值才会显示为 mAh；没有真实设计容量时不计算电池健康度。
- 健康度为满充容量 ÷ 设计容量的估算值，不保证与 iOS 系统算法完全一致。
- USB-PD 协商档位、充电协议和历史曲线尚未接入，不会显示虚构数值。
- Bundle ID：`cc.yproblem.batterylab`
- 最低部署版本：iOS 15.0
- 通过 GitHub Actions 的 macOS runner 构建未签名 IPA，供 TrollStore 测试安装。

注意：TrollStore 安装不等于越狱，也不自动授予全部系统内部接口权限。AppleSmartBattery 属性能否读取必须在目标设备上实测。
