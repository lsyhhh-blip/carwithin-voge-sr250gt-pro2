# 无极 26 款 SR250GT Pro 二代 · CarWithin 适配说明

本仓库是 [CarWithin](https://github.com/xmz28/CarWithin) 的一个分支，在原有代码基础上新增了 **无极（VOGE）26 款 SR250GT Pro 二代** 这一车型，专门解决原版在这台车仪表上「CarPlay 画面底部被油量、水温状态栏压住」的问题。

- 上游版本：CarWithin 1.0.6（commit `cffbf58`）
- 本分支只增加车型支持与画面尺寸处理，不修改原有车型（DS625X / DS800X 等）的行为逻辑
- 许可证：AGPL-3.0（沿用上游）

## 问题背景

这台车的仪表是一块竖屏比例的全液晶面板，CarPlay 画面铺满屏幕时，仪表自身在最底部常驻一条蓝色状态栏，显示：

- 油量条（E ~ F）
- 水温条（C ~ H）
- 环境温度、当前时间、REC 录像指示

这条状态栏由仪表固件绘制，盖在 CarPlay 画面之上，导致 CarPlay 的 Dock 和底部一截内容直接看不见。原版 CarWithin 按 1024×520 输出时，画面正好被这条栏压住。

## 适配做法

1. **新增车型**：`MotorcycleProfile` 增加 `vogeSR250GTPro2`（显示名「无极 26款 SR250GT Pro 二代」），归入设置里的「无极」分组，协议与 DS625X 一致，复用 `VogeConnection` 专属会话（H.264 / 30 FPS / 4.0 Mbit/s）。
2. **分辨率定在 1024×500**：把有效画面高度压到 500，让出底部状态栏所占的那一段，CarPlay 的布局、Dock 全部落在可见区域内，而不是靠整体位移把顶部裁掉。
3. **握手阶段取小值**（关键一步）：仪表连上后会下发采集配置（`0x0010`），自报的尺寸是 **1024×608**。如果原样回给仪表，编码和 CarPlay 都会跟着变成 608，设置页写 500 也没用。因此 `VogeConnection` 在收到采集配置时，把「仪表要求」与「本机期望」取小值再按对齐粒度回 `0x0011`：

   ```
   width  = min(仪表 width,  1024) & ~1
   height = min(仪表 height, 500)  & ~1
   ```

   最终编码尺寸、CarPlay 规划尺寸、设置页「正在投屏」显示值都统一为 1024×500。
4. **对齐粒度用 2 像素**：这台车的面板宽高都不是 16 的整数倍，沿用 16 对齐会把 500 削到 496，改用 2 对齐保得住 1024×500（`vogeAlign16 = false`）。
5. **不再做整体上移**：早期尝试过把整幅画面上移 56px 让开底部栏，代价是顶部时间/信号图标被切。现在用「缩到 500」的方式，两边都不用牺牲。

## 使用步骤

1. iPhone 在系统设置里连上仪表广播的 Wi-Fi。
2. 仪表上打开「手机互联」页面。
3. 打开 CarWithin，车型选「无极 26款 SR250GT Pro 二代」，IP 地址留空（按本机网段 `.1` 推断），启动 CarPlay。

进入输出设置页后，「正在投屏」一行应显示 `1024×500`。

## 自行构建

仓库内的 `TDSCarKit.xcodeproj` 已经包含全部改动，直接：

```bash
xcodebuild -project TDSCarKit.xcodeproj -scheme TDSCarKit \
  -configuration Release -sdk iphoneos \
  CODE_SIGNING_ALLOWED=NO build
```

或用仓库自带的 GitHub Actions 工作流 `Build unsigned IPA (VOGE SR250GT Pro 2)` 手动触发，产物为 `CarWithin-VOGE-SR250GTPro2-unsigned.ipa`。产物未签名，需要用你自己的证书/侧载工具重签后安装。

> **MFi 身份文件不在仓库里。** 上游出于授权原因不公开 `certificate.p7b` / `leaf.cer` / `private.x963` 三件套，缺失时 App 能装但连不上仪表。本仓库同样不包含，请自行从合法渠道获取，或参考上游 release 里的未签名包。

## 已知限制

- 仅有作者本人这台 SR250GT Pro 二代的实车验证，其他批次/固件版本表现可能不同。
- 1024×500 是 2.05:1 的宽高比，部分 CarPlay 界面会做自适应留白，属正常现象。
- CarWithin 使用 iOS 私有接口，系统升级后可能需要重新验证。

## 致谢

- 上游作者 [xmz28](https://github.com/xmz28) 与 CarWithin 的所有贡献者
- 本项目仅为个人自用设备适配，未与无极（VOGE）官方存在任何关联
