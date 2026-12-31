import Foundation
import Combine
import CoreBluetooth
import UIKit

/// 达达 AI 眼镜 CoreBluetooth 自动直连 & 断线秒重连引擎
final class GlassesBLEManager: NSObject, ObservableObject {
    static let serviceUUID = CBUUID(string: "6E400001-B5A3-F393-E0A9-E50E24DCCA9E")
    static let writeUUID   = CBUUID(string: "6E400002-B5A3-F393-E0A9-E50E24DCCA9E")
    static let notifyUUID  = CBUUID(string: "6E400003-B5A3-F393-E0A9-E50E24DCCA9E")

    @Published var isConnected = false
    @Published var isScanning = false
    @Published var statusText = "等待连接 AI-Glasses..."
    @Published var lastReply = ""
    @Published var glassesIp = ""
    @Published var currentPage = 2
    @Published var camZoomIdx = 0
    @Published var camRecording = false

    var onIpUpdated: ((String) -> Void)?
    var onCameraAction: ((String) -> Void)?

    private var central: CBCentralManager!
    private var peripheral: CBPeripheral?
    private var writeChar: CBCharacteristic?
    private var autoReconnect = true
    private var writeQueue: [Data] = []
    private var isFlushing = false
    private var statusTimer: Timer?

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

    private func beginScan() {
        guard central.state == .poweredOn else {
            statusText = "请开启 iPhone 蓝牙"
            return
        }
        isScanning = true
        statusText = "正在自动搜索 AI-Glasses..."
        // 同时检索已连接/已配对设备 + 广播扫描
        let known = central.retrieveConnectedPeripherals(withServices: [Self.serviceUUID])
        if let first = known.first {
            connectPeripheral(first)
            return
        }
        central.scanForPeripherals(withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
    }

    private func connectPeripheral(_ p: CBPeripheral) {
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

    // MARK: - 眼镜 HUD 快捷指令
    func switchPage(_ page: Int) {
        let clamped = max(0, min(6, page))
        currentPage = clamped
        sendCommand("P:\(clamped)")
    }

    func pushNavigation(dir: Int, dist: String, action: String, eta: String, speedKmh: Int) {
        sendCommand("N:\(dir)|\(dist)|\(action)|\(eta)|\(speedKmh)")
    }

    func pushMiniMap(ux: Int, uy: Int, points: [(Int, Int)]) {
        guard points.count >= 2 else { return }
        let coordStr = points.map { "\($0.0),\($0.1)" }.joined(separator: ";")
        sendCommand("MAP:\(ux),\(uy)|\(coordStr)")
    }

    func pushStatus(steps: Int = 0, hasSms: Bool = false, hasWechat: Bool = false, muted: Bool = false) {
        let rawBat = UIDevice.current.batteryLevel
        let batPct = rawBat >= 0 ? Int(round(rawBat * 100)) : 85
        sendCommand("STAT:\(batPct)|5G|\(steps)|\(hasSms ? 1 : 0)|\(hasWechat ? 1 : 0)|\(muted ? 1 : 0)")
    }

    func pushRide(plate: String, car: String, eta: String, pickup: String) {
        sendCommand("RIDE:\(plate)|\(car)|\(eta)|\(pickup)")
    }

    func pushTimer(minutes: Int) {
        sendCommand("D:\(max(0, minutes))")
    }

    func setCameraZoom(index: Int) {
        let clamped = max(0, min(4, index))
        camZoomIdx = clamped
        sendCommand("ZOOM:\(clamped)")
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
            // 连上后立即同步眼镜 IP、关闭旧版眼镜端免按唤醒（改由 iPhone 原生 App 全双工接管！）、同步状态
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                self?.sendCommand("IP?")
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { [weak self] in
                self?.sendCommand("AUTO:0") // 省电！由 iPhone 原生 App 直接收蓝牙板硅麦
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.1) { [weak self] in
                self?.pushStatus()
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
            if let p = Int(txt.dropFirst(5).trimmingCharacters(in: .whitespaces)), (0...6).contains(p) {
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
        }
    }
}
