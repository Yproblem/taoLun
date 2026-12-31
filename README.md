# 电池实验室（BatteryLab）

独立编写的 iOS 电池信息读取 App。

- 显示设备电量与充电状态。
- 尝试读取 iOS 电源服务公开返回的当前容量、最大容量。
- 对未能从系统取得的设计容量、循环次数、电芯温度、电压、电流和 USB-PD 协商信息明确显示“系统未开放”，不填充虚假数据。
- Bundle ID：`cc.yproblem.batterylab`
- 最低部署版本：iOS 15.0
- 通过 GitHub Actions 的 macOS runner 构建未签名 IPA，供 TrollStore 测试安装。

注意：TrollStore 安装并不自动赋予 App root 或完整私有 API 权限。是否能读取更多字段必须在目标设备上实测。
