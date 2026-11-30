# 致谢与来源说明

## 上游项目

- **项目**：CarWithin
- **原作者**：[xmz28](https://github.com/xmz28)
- **仓库**：https://github.com/xmz28/CarWithin
- **许可证**：GNU AGPL-3.0

本仓库是 CarWithin 的分支（GitHub fork），在 `cffbf58` 之上提交了一个适配 commit。除下述改动外，仓库内的代码、资源、文档均为原作者成果，版权归原作者所有。

## 本分支改动范围

| 文件 | 改动 |
| --- | --- |
| `App/MotorcycleProfile.swift` | 新增车型 `vogeSR250GTPro2`（无极 26 款 SR250GT Pro 二代），宽 1024 / 高 500，2 像素对齐 |
| `App/VogeConnection.swift` | 新增文件：VOGE 专属会话，握手时对仪表自报尺寸与本机期望尺寸取小值 |
| `App/InstrumentVideoSession.swift` | 新增文件：会话协议抽象，供 VOGE 与原有会话共用 |
| `App/CfmotoOutput.swift` | 按车型选择 VOGE 会话，透传协商尺寸 |
| `App/ReceiverViewController.swift` / `App/NativeReceiver.swift` | CarPlay 显示尺寸规划与回调链路 |
| `App/TailingSocket.swift` / `App/Info.plist` / `TDSCarKit.xcodeproj` | 配套的最小改动 |
| `README-VOGE-SR250GT-PRO2.md` / `CREDITS.md` | 本车型适配说明与来源声明 |

## 使用与分发

- 按 AGPL-3.0 分发，保留原 `LICENSE`、`LICENSES`、`THIRD_PARTY_NOTICES.txt` 不变。
- 不包含上游出于授权原因未公开的 MFi 身份文件（`certificate.p7b` / `leaf.cer` / `private.x963`），需要自行从合法渠道获取。
- 与无极（VOGE）官方无任何关联，纯属个人设备适配。

## 建议

发现本项目的价值主要来自上游，请先给 [xmz28/CarWithin](https://github.com/xmz28/CarWithin) 点 Star；如果这个车型适配对上游有用，也欢迎把改动提回上游。
