import Foundation
import Combine
import CoreBluetooth
import UIKit

struct WechatUnreadRecord: Identifiable, Equatable {
    let id: UInt32
    let sender: String
    let preview: String
    let receivedAt: Date
}

/// 达达 AI 眼镜 CoreBluetooth 全自动直连 + 灵动岛指令 + 未读微信同步引擎
final class GlassesBLEManager: NSObject, ObservableObject {
    static let serviceUUID = CBUUID(string: "6E400001-B5A3-F393-E0A9-E50E24DCCA9E")
    static let writeUUID   = CBUUID(string: "6E400002-B5A3-F393-E0A9-E50E24DCCA9E")
    static let notifyUUID  = CBUUID(string: "6E400003-B5A3-F393-E0A9-E50E24DCCA9E")

    @Published var isConnected = false
    @Published var isScanning = false
    @Published var statusText = "等待连接 AI-Glasses..."
    @Published var lastReply = ""
    @Published var glassesIp = ""
    @Published var currentPage = 4
    @Published var camZoomIdx = 0
    @Published var camRecording = false
    @Published var unreadWechats: [WechatUnreadRecord] = []

    var onIpUpdated: ((String) -> Void)?
    var onCameraAction: ((String) -> Void)?
    var onAiWake: (() -> Void)?
    var onTimerDone: (() -> Void)?
    var onConnectedReady: (() -> Void)?

    private var central: CBCentralManager!
    private var peripheral: CBPeripheral?
    private var writeChar: CBCharacteristic?
    private var autoReconnect = true
    private var writeQueue: [Data] = []
    private var isFlushing = false
    private var statusTimer: Timer?
    private var scanPollTimer: Timer?

    override init() {
        super.init()
        UIDevice.current.isBatteryMonitoringEnabled = true
        central = CBCentralManager(delegate: self, queue: .main)
    }

    func startAutoConnect() {
        autoReconnect = true
        if central.state == .poweredOn && !isConnected {
            beginScan()
        }
    }

    func manualReconnect() {
        autoReconnect = true
        stopScanPoll()
        if let p = peripheral {
            central.cancelPeripheralConnection(p)
        }
        peripheral = nil
        writeChar = nil
        isConnected = false
        beginScan()
    }

    func disconnect() {
        autoReconnect = false
        stopScanPoll()
        statusTimer?.invalidate()
        statusTimer = nil
        if let p = peripheral {
            central.cancelPeripheralConnection(p)
        }
        peripheral = nil
        writeChar = nil
        isConnected = false
        isScanning = false
        statusText = "已手动断开"
    }

    private func stopScanPoll() {
        scanPollTimer?.invalidate()
        scanPollTimer = nil
    }

    private func beginScan() {
        guard central.state == .poweredOn else {
            statusText = "请开启 iPhone 蓝牙"
            return
        }
        isScanning = true
        statusText = "正在自动搜索 AI-Glasses..."

        // 1. 立刻检索已被 iOS 系统蓝牙连上的 AI-Glasses（ANCS 配对后设备不再广播，必须走此通道！）
        if tryAttachAlreadyConnected() { return }

        // 2. 同时开启广播扫描 + 每 3 秒轮询一次系统已连接列表，做到真正的零手动点击全自动回连！
        central.scanForPeripherals(withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
        stopScanPoll()
        scanPollTimer = Timer.scheduledTimer(withTimeInterval: 3.0, repeats: true) { [weak self] _ in
            guard let self = self, self.autoReconnect, !self.isConnected else {
                self?.stopScanPoll()
                return
            }
            _ = self.tryAttachAlreadyConnected()
        }
    }

    @discardableResult
    private func tryAttachAlreadyConnected() -> Bool {
        let known = central.retrieveConnectedPeripherals(withServices: [Self.serviceUUID])
        if let first = known.first {
            connectPeripheral(first)
            return true
        }
        return false
    }

    private func connectPeripheral(_ p: CBPeripheral) {
        stopScanPoll()
        central.stopScan()
        isScanning = false
        peripheral = p
        peripheral?.delegate = self
        statusText = "正在直连 \(p.name ?? "AI-Glasses")..."
        central.connect(p, options: nil)
    }

    // MARK: - 稳定分包写入（每包 20 字节，兼容所有 ESP32 BLE MTU）
    func sendCommand(_ command: String) {
        guard isConnected, let p = peripheral, let ch = writeChar else { return }
        let payload = Data((command + "\n").utf8)
        let chunkSize = 20
        var offset = 0
        while offset < payload.count {
            let end = min(offset + chunkSize, payload.count)
            writeQueue.append(payload.subdata(in: offset..<end))
            offset = end
        }
        flushWriteQueue(peripheral: p, characteristic: ch)
    }

    private func flushWriteQueue(peripheral p: CBPeripheral, characteristic ch: CBCharacteristic) {
        guard !isFlushing else { return }
        isFlushing = true
        func sendNext() {
            guard self.isConnected, !self.writeQueue.isEmpty else {
                self.isFlushing = false
                return
            }
            let chunk = self.writeQueue.removeFirst()
            let writeType: CBCharacteristicWriteType = ch.properties.contains(.writeWithoutResponse) ? .withoutResponse : .withResponse
            p.writeValue(chunk, for: ch, type: writeType)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.025) {
                sendNext()
            }
        }
        sendNext()
    }

    // MARK: - 眼镜 HUD 灵动岛快捷指令
    func switchPage(_ page: Int) {
        let clamped = max(0, min(7, page))
        currentPage = clamped
        sendCommand("P:\(clamped)")
    }

    func pushNavigation(dir: Int, dist: String, action: String, eta: String, speedKmh: Int) {
        sendCommand("N:\(dir)|\(dist)|\(action)|\(eta)|\(speedKmh)")
    }

    func pushNavOff() {
        sendCommand("N:OFF")
    }

    func pushMiniMap(ux: Int, uy: Int, points: [(Int, Int)]) {
        guard points.count >= 2 else { return }
        let coordStr = points.map { "\($0.0),\($0.1)" }.joined(separator: ";")
        sendCommand("MAP:\(ux),\(uy)|\(coordStr)")
    }

    func pushStatus(steps: Int = 0, hasSms: Bool = false, hasWechat: Bool = false, muted: Bool = false) {
        let rawBat = UIDevice.current.batteryLevel
        let batPct = rawBat >= 0 ? Int(round(rawBat * 100)) : 85
        let wxFlag = (hasWechat || !unreadWechats.isEmpty) ? 1 : 0
        sendCommand("STAT:\(batPct)|5G|\(steps)|\(hasSms ? 1 : 0)|\(wxFlag)|\(muted ? 1 : 0)")
    }

    func pushCurrentTime() {
        let epoch = Int(Date().timeIntervalSince1970)
        sendCommand("TIME:\(epoch)")
    }

    func pushWeather(city: String, temp: Int, minT: Int, maxT: Int, condZh: String, humidity: Int, rainProb: Int, wmo: Int, showOnScreen: Bool = false) {
        let cleanCity = city.replacingOccurrences(of: "|", with: "").replacingOccurrences(of: "市", with: "")
        let cleanCond = condZh.replacingOccurrences(of: "|", with: "")
        let prefix = showOnScreen ? "WX_SHOW:" : "WX:"
        sendCommand("\(prefix)\(cleanCity)|\(temp)|\(minT)|\(maxT)|\(cleanCond)|\(humidity)|\(rainProb)|\(wmo)")
    }

    func pushRide(plate: String, car: String, eta: String, pickup: String) {
        sendCommand("RIDE:\(plate)|\(car)|\(eta)|\(pickup)")
    }

    func pushRideOff() {
        sendCommand("RIDE:OFF")
    }

    func pushTicket(train: String, dep: String, gate: String, seat: String) {
        sendCommand("T:\(train)|\(dep)|\(gate)|\(seat)")
    }

    func pushTicketOff() {
        sendCommand("T:OFF")
    }

    func pushTimer(minutes: Int) {
        pushTimerSeconds(max(0, minutes) * 60)
    }

    func pushTimerSeconds(_ seconds: Int) {
        sendCommand("DS:\(max(0, seconds))")
    }

    func pushSnapOk() {
        sendCommand("SNAP_OK")
    }

    func pushLooking() {
        sendCommand("LOOKING")
    }

    func pushToast(line1: String, line2: String) {
        sendCommand("TOAST:\(line1)|\(line2)")
    }

    func pushTranslation(tag: String, text: String) {
        let cleanTag = tag.replacingOccurrences(of: "|", with: "")
        let cleanText = text.replacingOccurrences(of: "|", with: " ").replacingOccurrences(of: "\n", with: " ")
        let clipped = String(cleanText.prefix(42))
        sendCommand("TRANS:\(cleanTag)|\(clipped)")
    }

    func clearTranslation() {
        sendCommand("TRANS:OFF")
    }

    func controlMusic(_ action: String) {
        sendCommand("MUSIC:\(action)")
    }

    func setCameraZoom(index: Int) {
        let clamped = max(0, min(4, index))
        camZoomIdx = clamped
        sendCommand("ZOOM:\(clamped)")
    }

    func setCameraRecording(_ start: Bool) {
        camRecording = start
        sendCommand(start ? "REC:1" : "REC:0")
    }

    func setCameraRotation(vFlip: Int, hMirror: Int) {
        sendCommand("CAM:\(vFlip)|\(hMirror)")
    }

    func pushWiFi(ssid: String, pass: String) {
        sendCommand("WIFI:\(ssid)|\(pass)")
    }

    private func startPeriodicStatusSync() {
        statusTimer?.invalidate()
        statusTimer = Timer.scheduledTimer(withTimeInterval: 45.0, repeats: true) { [weak self] _ in
            self?.pushCurrentTime()
            self?.pushStatus()
        }
    }
}

extension GlassesBLEManager: CBCentralManagerDelegate {
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        switch central.state {
        case .poweredOn:
            if autoReconnect && !isConnected { beginScan() }
        case .poweredOff:
            stopScanPoll()
            isConnected = false
            isScanning = false
            statusText = "手机蓝牙未开启"
        case .unauthorized:
            statusText = "请在系统设置允许蓝牙权限"
        default:
            statusText = "蓝牙初始化中..."
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        let name = peripheral.name ?? (advertisementData[CBAdvertisementDataLocalNameKey] as? String) ?? ""
        if name.contains("AI-Glasses") {
            connectPeripheral(peripheral)
        }
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        statusText = "已连接，正在发现服务..."
        peripheral.discoverServices([Self.serviceUUID])
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        isConnected = false
        statusText = "连接失败，自动重试中..."
        if autoReconnect {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
                self?.beginScan()
            }
        }
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        isConnected = false
        writeChar = nil
        writeQueue.removeAll()
        isFlushing = false
        statusTimer?.invalidate()
        statusText = autoReconnect ? "已断开，正在自动秒重连..." : "已断开连接"
        if autoReconnect {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
                self?.beginScan()
            }
        }
    }
}

extension GlassesBLEManager: CBPeripheralDelegate {
    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard let services = peripheral.services else { return }
        for svc in services where svc.uuid == Self.serviceUUID {
            peripheral.discoverCharacteristics([Self.writeUUID, Self.notifyUUID], for: svc)
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard let chars = service.characteristics else { return }
        for ch in chars {
            if ch.uuid == Self.writeUUID {
                writeChar = ch
            } else if ch.uuid == Self.notifyUUID {
                peripheral.setNotifyValue(true, for: ch)
            }
        }
        if writeChar != nil {
            isConnected = true
            statusText = "AI-Glasses 已直连"
            // 连上后立即蓝牙对时（零 Wi-Fi 立刻显示大时钟与日期！）、同步 IP、关闭旧 VAD、同步电量、同步未读微信、推天气
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                self?.pushCurrentTime()
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { [weak self] in
                self?.sendCommand("IP?")
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
                self?.sendCommand("AUTO:0")
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.15) { [weak self] in
                self?.pushStatus()
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.55) { [weak self] in
                self?.sendCommand("WX_SYNC?")
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
                self?.onConnectedReady?()
            }
            startPeriodicStatusSync()
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard let data = characteristic.value,
              let txt = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !txt.isEmpty else { return }

        lastReply = txt
        if txt.hasPrefix("IP:") && txt != "IP:NONE" {
            let ip = String(txt.dropFirst(3)).trimmingCharacters(in: .whitespaces)
            glassesIp = ip
            onIpUpdated?(ip)
        } else if txt.hasPrefix("WIFI OK ") {
            let ip = String(txt.dropFirst(8)).trimmingCharacters(in: .whitespaces)
            glassesIp = ip
            onIpUpdated?(ip)
        } else if txt.hasPrefix("PAGE ") {
            if let p = Int(txt.dropFirst(5).trimmingCharacters(in: .whitespaces)), (0...7).contains(p) {
                currentPage = p
            }
        } else if txt.hasPrefix("CAM_STATE:") {
            let parts = txt.dropFirst(10).split(separator: "|")
            if parts.count >= 3, let z10 = Int(parts[1]) {
                let levels = [10, 15, 20, 30, 40]
                if let idx = levels.firstIndex(of: z10) { camZoomIdx = idx }
                camRecording = (parts[2] == "1")
            }
        } else if txt.hasPrefix("CAM_ACT:") {
            let act = String(txt.dropFirst(8)).trimmingCharacters(in: .whitespaces)
            onCameraAction?(act)
        } else if txt == "AI_WAKE" {
            onAiWake?()
        } else if txt == "TIMER_DONE" {
            onTimerDone?()
        } else if txt == "WX_CLR" {
            unreadWechats.removeAll()
        } else if txt.hasPrefix("WX_ADD:") {
            let payload = String(txt.dropFirst(7))
            let parts = payload.split(separator: "|", maxSplits: 2, omittingEmptySubsequences: false)
            if parts.count >= 3, let uid = UInt32(parts[0]) {
                let item = WechatUnreadRecord(
                    id: uid,
                    sender: String(parts[1]),
                    preview: String(parts[2]),
                    receivedAt: Date()
                )
                if let idx = unreadWechats.firstIndex(where: { $0.id == uid }) {
                    unreadWechats[idx] = item
                } else {
                    unreadWechats.append(item)
                    if unreadWechats.count > 12 { unreadWechats.removeFirst() }
                }
            }
        } else if txt.hasPrefix("WX_DEL:") {
            if let uid = UInt32(txt.dropFirst(7).trimmingCharacters(in: .whitespaces)) {
                unreadWechats.removeAll(where: { $0.id == uid })
            }
        }
    }
}
