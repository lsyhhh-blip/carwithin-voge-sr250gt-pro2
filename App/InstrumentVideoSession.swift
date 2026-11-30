import Foundation

/// 逐帧拉流式仪表视频会话（春风 MotoPlay、无极 VOGE 等 PXC 家族共用）。
///
/// `CfmotoOutput` 只依赖这四个动作：握手到可投屏 → 等一帧请求 → 送一帧 H.264 → 健康检查。
/// 各厂商差异全部下沉到各自的会话实现里。
protocol InstrumentVideoSession: AnyObject {
    /// 仪表协商出来、需要按此编码的画面尺寸。
    var mediaSize: PxcConnection.MediaSize { get }

    /// 监听端口、完成身份与媒体协商，返回时仪表已在逐帧拉画面。
    func start() throws

    /// 阻塞等到仪表下一次要帧。
    func waitForH264Request() throws

    /// 送一帧 Annex-B H.264（含 4 字节起始码）。
    func sendH264(_ accessUnit: Data) throws

    /// 链路/协议错误抛出，正常时静默返回。
    func checkHealth() throws

    func close()
}

extension PxcConnection: InstrumentVideoSession {}
