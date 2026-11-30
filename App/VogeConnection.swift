import Foundation

/// 无极 VOGE DS625X 七寸 TFT 仪表（亿连 EasyConn / PXC + RV 投屏）会话。
///
/// 协议来自 Android 端「极享」在实车上跑通的实现（carbit-probe），
/// 对应仓库里的《VOGE投屏协议-iOS移植说明.md》。与春风 MotoPlay 同族，差别有六条：
///
/// 1. **先敲门再等回连**：手机主动连仪表 10930 发 `0x70000010` 唤醒帧；仪表应答后自己回连 10922/10921/10920（不敲门仪表不动，2026-11-27 实机日志验证）；
/// 2. `package` 必须是 `com.caigetuxun.app.gugu`，用官方无极包名会直接吃 `AUTH_FAIL`；
/// 3. `encryptedHUID` 是**固定 UUID 的私钥加密**（不是仪表 HUID），密钥对必须持久化；
/// 4. `0x103E0 CHECK_SN` 之后必须补发 `0x20480 {"page":1}`，否则仪表一直挂在车机页；
/// 5. `0x20000` 之后每 3 秒重发一次 `0x20020` 画面参数；
/// 6. 10920 上每个 `0x0072` 必须立刻回一帧，队列空就**原样重发上一帧**（空回会让仪表重连）。
///
/// 前置条件（这条决定整条路线成立与否）：仪表本身要广播普通 Wi-Fi 热点，
/// iPhone 用系统设置连上后拿到同网段地址。iOS 没有 Wi-Fi Direct，只能这么走。
final class VogeConnection: InstrumentVideoSession, @unchecked Sendable {

    /// 仪表侧的固定参数。`huid` 是仪表用我们的公钥解密后要比对的值，必须换成实车抓到的。
    enum Identity {
        static let package = "com.caigetuxun.app.gugu"
        static let fingerprint = "V:1.3.4(50)-voge-release"
        static let huid = "CARBIT-EXAMPLE-UUID"
        static let displayWidth = 1280
        static let displayHeight = 720
        static let displayRotation = 1
    }

    private enum Port {
        static let control: UInt16 = 10922
        static let media: UInt16 = 10921
        static let video: UInt16 = 10920
        /// 手机 → 仪表 的 mDNS 唤醒口。仪表先被敲醒，才会回连上面三个口。
        static let probe: UInt16 = 10930
    }

    private enum Command {
        static let connect: UInt32 = 0x10000
        static let clientInfo: UInt32 = 0x10010
        static let checkSN: UInt32 = 0x103E0
        static let queryTime: UInt32 = 0x10450
        static let authHuid: UInt32 = 0x30010
        static let mirrorStart: UInt32 = 0x30020
        static let heartbeat: UInt32 = 0x70000000
        static let authFailure: UInt32 = 0x80000010
        static let wakeProbe: UInt32 = 0x70000010
        static let wakeProbeAck: UInt32 = 0x70000011

        static let configCapture: UInt16 = 0x0010
        static let mediaHeartbeat: UInt16 = 0x0040
        static let dataStart: UInt16 = 0x0070
        static let dataNext: UInt16 = 0x0072
    }

    private let localIP: String
    private var targetIP: String
    private let phone: TailingPhoneInfo
    private let dashboard: String
    private let identityProvider: () throws -> TailingIdentity
    private let log: (String) -> Void

    private let condition = NSCondition()
    private var resources: [TailingSocket] = []
    private var timers: [DispatchSourceTimer] = []
    private var closed = false
    private var failure: Error?
    private var identity: TailingIdentity?
    private var video: TailingSocket?
    private var configured = false
    private var mediaStarted = false
    private var frameRequested = false
    private var negotiated = PxcConnection.MediaSize(width: 1024, height: 608, fps: 30)
    /// 本机希望投给仪表的画面尺寸：仪表要的尺寸不能超过它。
    private var desiredSize = PxcConnection.MediaSize(width: 1024, height: 608, fps: 30)
    private var lastPayload: Data?
    private var framesSent = 0
    private var polls = 0
    /// 每来一次 0x0072 加一；`answeredThrough` 记录已回帧到哪一次，用于空回看门狗。
    private var pollGeneration = 0
    private var answeredThrough = 0
    private let scheduler = DispatchQueue(label: "CarWithin.voge.scheduler")

    /// 回给仪表尺寸的对齐粒度：DS625X 是 16，1024×520 这类面板传 2。
    private let pixelAlign: Int

    init(localIP: String, targetIP: String, phone: TailingPhoneInfo, dashboard: String,
         pixelAlign: Int = 16, initialSize: PxcConnection.MediaSize = .init(width: 1024, height: 608, fps: 30),
         identityProvider: @escaping () throws -> TailingIdentity = TailingIdentity.load,
         log: @escaping (String) -> Void) {
        self.localIP = localIP
        self.targetIP = targetIP
        self.phone = phone
        self.dashboard = dashboard
        self.pixelAlign = max(pixelAlign, 2)
        self.negotiated = initialSize
        self.desiredSize = initialSize
        self.identityProvider = identityProvider
        self.log = log
    }

    var mediaSize: PxcConnection.MediaSize {
        condition.lock(); defer { condition.unlock() }
        return negotiated
    }

    // MARK: - 启动

    func start() throws {
        do {
            let loaded = try identityProvider()
            condition.lock()
            identity = loaded
            if targetIP.isEmpty { targetIP = PxcConnection.gateway(for: localIP) ?? "" }
            let target = targetIP
            condition.unlock()
            guard !target.isEmpty, target != localIP else {
                throw TailingError.protocolFailure(CWL("未找到仪表地址：请先加入仪表 Wi-Fi，或在设置里填写仪表 IP"))
            }

            var listeners: [(UInt16, TailingSocket)] = []
            for port in [Port.control, Port.media, Port.video] {
                let server = try tracked(TailingSocket.create())
                try server.listen(localIP: localIP, port: port)
                listeners.append((port, server))
            }
            for (port, server) in listeners {
                DispatchQueue.global(qos: .userInitiated).async { [self] in accept(server, port: port) }
            }
            log("\(dashboard) 已监听 \(localIP):\(Port.control)/\(Port.media)/\(Port.video)，开始敲仪表 \(target):\(Port.probe) 唤醒（仪表在「手机互联」页等敲门）")
            DispatchQueue.global(qos: .userInitiated).async { [self] in probeLoop(target: target) }

            condition.lock()
            defer { condition.unlock() }
            let deadline = Date().addingTimeInterval(45)
            while !closed && failure == nil && (video == nil || !configured || !mediaStarted) {
                if !condition.wait(until: deadline) {
                    throw TailingError.timeout("仪表未完成回连与媒体协商：控制=\(video != nil) 配置=\(configured) 开流=\(mediaStarted)。请确认 iPhone 已连上仪表热点、仪表停在手机互联页面")
                }
            }
            try checkLocked()
            log("\(dashboard) 媒体协商完成 \(negotiated.width)×\(negotiated.height)@\(negotiated.fps)，等待逐帧拉取")
        } catch {
            close()
            throw error
        }
    }

    // MARK: - 唤醒仪表（10930）

    /// 敲门：连仪表 10930 发 `0x70000010`，体为 `{"phoneType":"Android","packageName":"…"}`。
    /// 仪表回 `0x70000011` 后才会反连 10922/10921/10920，同时它借这次 TCP 的源地址学到手机 IP。
    /// 包名先试官方无极 App，再试咕咕行（`0x10011` 里用的是后者）。
    private func probeLoop(target: String) {
        let packages = ["com.jczy.voge", Identity.package]
        var attempt = 0
        var index = 0
        while true {
            condition.lock()
            let finished = closed || (video != nil && configured && mediaStarted)
            let broken = failure != nil
            condition.unlock()
            if finished || broken { break }
            attempt += 1
            let package = packages[index % packages.count]
            index += 1
            do {
                let socket = try TailingSocket.create()
                defer { socket.close() }
                try socket.connect(localIP: localIP, remoteIP: target, port: Port.probe, timeout: 2)
                let body = try TailingProtocol.json(["phoneType": "Android", "packageName": package])
                try socket.write(TailingProtocol.control(Command.wakeProbe, payload: body))
                let reply = try TailingProtocol.readControl { try socket.readExactly($0, timeout: 3) }
                let text = String(data: reply.payload, encoding: .utf8) ?? ""
                if reply.command == Command.wakeProbeAck {
                    log("\(dashboard) 敲门#\(attempt) \(package) → 仪表应答 0x70000011 \(text)，等它回连")
                } else {
                    log("\(dashboard) 敲门#\(attempt) \(package) → 0x\(String(format: "%08x", reply.command)) \(text)")
                }
            } catch {
                log("\(dashboard) 敲门#\(attempt) \(target):\(Port.probe) \(package) 失败：\(error.localizedDescription)")
            }
            Thread.sleep(forTimeInterval: 2.5)
        }
    }

    private func accept(_ server: TailingSocket, port: UInt16) {
        do {
            while true {
                let accepted = try server.acceptAny()
                let socket = try tracked(accepted.socket)
                log("\(dashboard) ★ 仪表回连 TCP\(port)（来源 \(accepted.peer)）")
                if port == Port.video {
                    condition.lock()
                    let duplicate = video != nil
                    if !duplicate { video = socket }
                    condition.broadcast()
                    condition.unlock()
                    if duplicate { release(socket); continue }
                }
                DispatchQueue.global(qos: .userInitiated).async { [self] in
                    do {
                        if port == Port.control { try controlLoop(socket) }
                        else if port == Port.media { try mediaLoop(socket) }
                        else { try videoLoop(socket) }
                    } catch {
                        if let tailing = error as? TailingError, case .closed = tailing {
                            log("\(dashboard) TCP\(port) 已断开")
                        } else {
                            log("\(dashboard) TCP\(port) 链路中断：\(error.localizedDescription)")
                        }
                        if port != Port.media { fail(error) }
                    }
                    release(socket)
                }
            }
        } catch { fail(error) }
    }

    private func release(_ socket: TailingSocket) {
        socket.close()
        condition.lock(); resources.removeAll { $0 === socket }; condition.unlock()
    }

    private func tracked(_ socket: TailingSocket) throws -> TailingSocket {
        condition.lock(); defer { condition.unlock() }
        guard !closed else { socket.close(); throw TailingError.closed }
        resources.append(socket)
        return socket
    }

    // MARK: - 控制面 10922

    private func controlLoop(_ socket: TailingSocket) throws {
        var readingHeader = true
        while true {
            let request = try TailingProtocol.readControl { count in
                defer { readingHeader = false }
                return try socket.readExactly(count, timeout: 20, waitForFirstByte: readingHeader)
            }
            readingHeader = true
            try control(socket, request)
        }
    }

    private func control(_ socket: TailingSocket, _ request: TailingProtocol.Control) throws {
        let command = request.command

        // 仪表侧 ACK 是奇数；错误码族 0x8xxxxxxx 一律不回。回错等于协议错。
        if command & 1 == 1 || command & 0x8000_0000 != 0 {
            log(String(format: "\(dashboard) 忽略 ACK/错误码 0x%08x", command))
            return
        }

        switch command {
        case Command.connect:
            try reply(socket, command)

        case Command.clientInfo:
            try clientInfo(socket, request)

        case Command.authHuid:
            // 仪表拿我们的公钥加密数据，手机只需要确认收到。
            try reply(socket, command)

        case Command.mirrorStart:
            // 仪表宣告开始投屏，只记录不回。
            let object = (try? TailingProtocol.object(request.payload)) ?? [:]
            log("\(dashboard) 仪表宣告投屏 width=\(object["width"].map { "\($0)" } ?? "-") controlType=\(object["controlType"].map { "\($0)" } ?? "-")")

        case 0x40000:
            // 仪表准备开 RV 通道，不回。
            log("\(dashboard) 仪表打开 RV 通道")

        case Command.queryTime:
            try sendTime(socket, request)

        case Command.checkSN:
            try checkSerialNumber(socket, request)

        case 0x20000:
            try reply(socket, command)
            startDisplayConfiguration(on: socket)

        case 0x30000, 0x33000, 0x34000, 0x80000:
            try reply(socket, command)

        default:
            log(String(format: "\(dashboard) 控制通道未命名命令 0x%08x（%d 字节）",
                       command, request.payload.count))
        }
    }

    private func clientInfo(_ socket: TailingSocket, _ request: TailingProtocol.Control) throws {
        let text = String(data: request.payload, encoding: .utf8) ?? ""
        log("\(dashboard) 仪表能力 JSON：\(text.prefix(240))")
        let object = (try? TailingProtocol.object(request.payload)) ?? [:]
        condition.lock()
        let identity = self.identity
        let target = targetIP
        condition.unlock()
        guard let identity else { throw TailingError.closed }
        // 仪表本轮的 HUID 与本地占位 UUID 都要给出：一个给仪表校验会话，一个给它比对身份。
        let peerHuid = (object["HUID"] ?? object["huid"]).map { "\($0)" } ?? ""
        // 仪表自报过 HUID 就用它（Android 端那个常量本来就是实车抓包值）；
        // 没报才退回占位符，避免刚烧好固件/换车时卡在 AUTH_FAIL。
        let signedHuid = peerHuid.isEmpty ? Identity.huid : peerHuid
        let caps: [String: Any] = [
            "pxcVersion": "1.0.2",
            "phoneUUID": identity.phoneID,
            "phoneBrand": "Apple",
            "phoneModel": phone.model,
            "phoneOsVersion": phone.systemVersion,
            "phoneOs": "iOS",
            "package": Identity.package,
            "versionCode": phone.versionCode,
            "token": 0,
            "pubkey": try identity.publicKey().base64EncodedString(),
            "encryptedHUID": try identity.sign(signedHuid).base64EncodedString(),
            "bluetoothName": "",
            "supportH264IFrame": true,
            "supportFunction": 128,
            "appVersionFingerPrint": Identity.fingerprint,
            "haveSysScreenInSetting": true
        ]
        try reply(socket, request.command, payload: try TailingProtocol.json(caps))
        log("\(dashboard) 已回手机能力（package=\(Identity.package)，签名 HUID=\(signedHuid.prefix(12))\(peerHuid.isEmpty ? "（占位符兜底）" : "（仪表自报）")，对端=\(target)）")
        startHeartbeat(on: socket)
    }

    private func checkSerialNumber(_ socket: TailingSocket, _ request: TailingProtocol.Control) throws {
        let text = String(data: request.payload, encoding: .utf8) ?? ""
        let object = (try? TailingProtocol.object(request.payload)) ?? [:]
        let sn = object["sn"].map { "\($0)" } ?? ""
        let clientSet = (object["client_set"].map { "\($0)" } ?? "").replacingOccurrences(of: "?", with: "")
        log("\(dashboard) SN 校验：\(text)")
        try reply(socket, request.command, payload: Data())
        let result: [String: Any] = ["isOk": true, "errCode": 0, "errMsg": "", "id": sn, "client_set": clientSet]
        try socket.write(TailingProtocol.control(0x201C0, payload: try TailingProtocol.json(result)))
        // 不补这一条，仪表会一直停在车机页不跳走。
        try socket.write(TailingProtocol.control(0x20480, payload: try TailingProtocol.json(["page": 1])))
        log("\(dashboard) → SN 校验通过并跳到投屏页")
    }

    private func sendTime(_ socket: TailingSocket, _ request: TailingProtocol.Control) throws {
        let now = Date()
        let milliseconds = Int64(now.timeIntervalSince1970 * 1000)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "Asia/Shanghai")
        formatter.dateFormat = "dd.MM.yyyy HH:mm:ss:SSS"
        let payload: [String: Any] = [
            "time": milliseconds + 28_800_000,
            "currentTime": milliseconds,
            "currentTimeZone": "Asia/Shanghai",
            "dateTime": formatter.string(from: now)
        ]
        try reply(socket, request.command, payload: try TailingProtocol.json(payload))
    }

    private func reply(_ socket: TailingSocket, _ command: UInt32, payload: Data = Data()) throws {
        try socket.write(TailingProtocol.control(command &+ 1, payload: payload))
    }

    // MARK: - 定时下发

    private func startDisplayConfiguration(on socket: TailingSocket) {
        let payload = try? TailingProtocol.json([
            "displayRotation": Identity.displayRotation,
            "width": Identity.displayWidth,
            "height": Identity.displayHeight,
            "enableAccessibility": false,
            "enableAOAHid": false,
            "mode": 1
        ])
        guard let payload else { return }
        let timer = DispatchSource.makeTimerSource(queue: scheduler)
        timer.schedule(deadline: .now(), repeating: 3)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            self.condition.lock()
            let active = !self.closed
            self.condition.unlock()
            guard active else { return }
            do {
                try socket.write(TailingProtocol.control(0x20020, payload: payload))
            } catch {
                self.fail(error)
            }
        }
        condition.lock()
        if closed { condition.unlock(); timer.cancel(); timer.resume(); return }
        timers.append(timer)
        condition.unlock()
        timer.resume()
        log("\(dashboard) 每 3 秒下发一次画面参数 \(Identity.displayWidth)×\(Identity.displayHeight)")
    }

    private func startHeartbeat(on socket: TailingSocket) {
        let timer = DispatchSource.makeTimerSource(queue: scheduler)
        timer.schedule(deadline: .now() + 4, repeating: 4)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            self.condition.lock()
            let active = !self.closed
            self.condition.unlock()
            guard active else { return }
            do {
                try socket.write(TailingProtocol.control(Command.heartbeat))
            } catch {
                self.fail(error)
            }
        }
        condition.lock()
        if closed { condition.unlock(); timer.cancel(); timer.resume(); return }
        timers.append(timer)
        condition.unlock()
        timer.resume()
        log("\(dashboard) 心跳已启动（4 秒一次 0x70000000）")
    }

    // MARK: - 媒体面 10921

    private func mediaLoop(_ socket: TailingSocket) throws {
        var readingHeader = true
        while true {
            let request = try TailingProtocol.readAuxiliary { count in
                defer { readingHeader = false }
                return try socket.readExactly(count, timeout: 20, waitForFirstByte: readingHeader)
            }
            readingHeader = true
            try media(socket, request)
        }
    }

    private func media(_ socket: TailingSocket, _ request: TailingProtocol.Auxiliary) throws {
        switch request.command {
        case Command.configCapture:
            let body = request.payload
            log("\(dashboard) 采集配置 \(body.count) 字节，原始=\(body.prefix(32).map { String(format: "%02x", $0) }.joined())")
            guard body.count >= 12 else { throw TailingError.protocolFailure(CWL("仪表采集配置过长或过短：\(body.count) 字节")) }
            let deviceWidth = Int(body.uint16LE(0))
            let deviceHeight = Int(body.uint16LE(2))
            let fpsHint = Int(body.uint32LE(4))
            let wantedEncoder = body.count >= 12 ? Int(body.uint32LE(8)) : 2
            let bitrate = body.count >= 24 ? Int(body.uint32LE(20)) : 0
            guard (240...1920).contains(deviceWidth), (240...1080).contains(deviceHeight) else {
                throw TailingError.protocolFailure(CWL("仪表尺寸超出安全范围：\(deviceWidth)×\(deviceHeight)"))
            }
            // 仪表报的尺寸与车型期望尺寸取小值，再按 pixelAlign 对齐：
            // DS625X 用 16 对齐（1024×608 本身已对齐），SR250GT Pro 二代用 2 对齐以保住 1024×500。
            let mask = pixelAlign - 1
            let width = min(deviceWidth, desiredSize.width) & ~mask
            let height = min(deviceHeight, desiredSize.height) & ~mask
            var payload = Data()
            payload.appendLE(Int32(wantedEncoder == 0 ? 2 : wantedEncoder))
            payload.appendLE(UInt16(width))
            payload.appendLE(UInt16(height))
            try socket.write(TailingProtocol.auxiliary(Command.configCapture + 1, token: request.token, payload: payload))
            condition.lock()
            negotiated = PxcConnection.MediaSize(width: width, height: height,
                                                 fps: (1...60).contains(fpsHint) ? fpsHint : 30)
            configured = true
            condition.broadcast()
            condition.unlock()
            log("\(dashboard) 仪表要求 \(deviceWidth)×\(deviceHeight) encoder=\(wantedEncoder) 码率=\(bitrate)，按本机期望 \(desiredSize.width)×\(desiredSize.height) 裁剪后回 0x0011 → \(width)×\(height)")

        case Command.mediaHeartbeat:
            try socket.write(TailingProtocol.auxiliary(request.command + 1, token: request.token, payload: Data()))

        case Command.dataStart:
            condition.lock()
            guard configured else { condition.unlock(); throw TailingError.protocolFailure(CWL("仪表在采集配置之前请求开流")) }
            mediaStarted = true
            condition.broadcast()
            condition.unlock()
            try socket.write(TailingProtocol.auxiliary(request.command + 1, token: request.token, payload: Data()))
            log("\(dashboard) 仪表要求开流，已回 0x0071，等待 10920 逐帧拉取")

        case Command.dataNext:
            // 10920 才是拉帧通道，这里收到按协议忽略。
            log("\(dashboard) 媒体通道收到 0x0072（应在 10920），忽略")

        default:
            log(String(format: "\(dashboard) 媒体通道未命名命令 0x%04x（%d 字节）",
                       request.command, request.payload.count))
        }
    }

    // MARK: - 图像面 10920

    private func videoLoop(_ socket: TailingSocket) throws {
        var readingHeader = true
        while true {
            let request = try TailingProtocol.readAuxiliary { count in
                defer { readingHeader = false }
                return try socket.readExactly(count, timeout: 20, waitForFirstByte: readingHeader)
            }
            readingHeader = true
            guard request.command == Command.dataNext else {
                log(String(format: "\(dashboard) 图像通道未命名命令 0x%04x（%d 字节）",
                           request.command, request.payload.count))
                continue
            }
            condition.lock()
            polls += 1
            frameRequested = true
            pollGeneration += 1
            let generation = pollGeneration
            let fallback = lastPayload
            let count = polls
            condition.broadcast()
            condition.unlock()

            if count == 1 || count % 300 == 0 {
                log("\(dashboard) 仪表第 \(count) 次拉帧")
            }
            armEmptyPollWatchdog(generation: generation, socket: socket, fallback: fallback)
        }
    }

    /// 一问一答：若 1.2 秒内编码链路还没送出新帧，就原样重发上一帧。
    /// 空回会让仪表停拉 2 秒后整会话重连（实车验证过两次）。
    private func armEmptyPollWatchdog(generation: Int, socket: TailingSocket, fallback: Data?) {
        guard let fallback else { return }
        scheduler.asyncAfter(deadline: .now() + 1.2) { [weak self] in
            guard let self else { return }
            self.condition.lock()
            let unanswered = self.answeredThrough < generation && !self.closed
            self.condition.unlock()
            guard unanswered else { return }
            do {
                try socket.write(Self.framePayload(fallback))
                self.condition.lock()
                self.answeredThrough = max(self.answeredThrough, generation)
                self.condition.unlock()
                self.log("\(self.dashboard) 拉帧空档，已重发上一帧 \(fallback.count) 字节保活")
            } catch {
                self.fail(error)
            }
        }
    }

    // MARK: - 逐帧发送

    func waitForH264Request() throws {
        condition.lock()
        defer { condition.unlock() }
        let deadline = Date().addingTimeInterval(10)
        while !closed && failure == nil && !frameRequested {
            if !condition.wait(until: deadline) { throw TailingError.timeout("等待仪表逐帧拉取画面") }
        }
        try checkLocked()
        frameRequested = false
    }

    func sendH264(_ accessUnit: Data) throws {
        guard accessUnit.count > 4, accessUnit.count <= 8 * 1_024 * 1_024,
              accessUnit.prefix(4) == Data([0, 0, 0, 1]) else {
            throw TailingError.protocolFailure(CWL("H.264 Annex B 帧无效或过长"))
        }
        condition.lock()
        guard let socket = video, !closed else { condition.unlock(); throw TailingError.closed }
        let generation = pollGeneration
        condition.unlock()
        try socket.write(Self.framePayload(accessUnit))
        condition.lock()
        lastPayload = accessUnit
        answeredThrough = max(answeredThrough, generation)
        framesSent += 1
        let count = framesSent
        condition.unlock()
        if count <= 5 || count % 300 == 0 {
            log("\(dashboard) 第 \(count) 帧 \(accessUnit.count) 字节 已送")
        }
    }

    private static func framePayload(_ accessUnit: Data) -> Data {
        var packet = Data()
        packet.appendLE(UInt32(accessUnit.count))
        packet.append(accessUnit)
        return packet
    }

    // MARK: - 生命周期

    func checkHealth() throws {
        condition.lock(); defer { condition.unlock() }
        try checkLocked()
    }

    private func checkLocked() throws {
        if let failure { throw failure }
        if closed { throw TailingError.closed }
    }

    private func fail(_ error: Error) {
        condition.lock()
        let shouldFail = !closed && failure == nil
        if shouldFail { failure = error }
        condition.broadcast()
        condition.unlock()
        if shouldFail { close() }
    }

    func close() {
        condition.lock()
        guard !closed else { condition.unlock(); return }
        closed = true
        let sockets = resources
        resources.removeAll()
        let activeTimers = timers
        timers.removeAll()
        video = nil
        lastPayload = nil
        condition.broadcast()
        condition.unlock()
        activeTimers.forEach { $0.setEventHandler {}; $0.cancel() }
        sockets.forEach { $0.close() }
    }
}
