import AVFoundation
import CoreBluetooth
import Foundation
import HealthKit
import WifeLink

struct HeartRateReading {
    let source: String
    let bpm: Double
    let baselineBpm: Double
    let deltaBpm: Double
    let trend: String
    let quality: String
    let tsMs: Int64
}

/// 纯 iPhone + AirPods Pro 3 心率监控（零 Apple Watch）：仅在检测到蓝牙耳机连接时按需开启 iOS 26+ .mindAndBody HKWorkoutSession 唤醒耳机光学心率，
/// 摘下耳机或停止时立即结束并丢弃会话（不污染健身圆环），并附标准 BLE 0x180D 心率广播回退。
final class HeartRateMonitor: NSObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    private static let hrServiceUUID = CBUUID(string: "180D")
    private static let hrCharUUID = CBUUID(string: "2A37")
    private static let bpmUnit = HKUnit.count().unitDivided(by: .minute())

    var onReading: ((HeartRateReading) -> Void)?

    private let store = HKHealthStore()
    private var active = false
    private var authorizedHRType: HKQuantityType?
    private var query: HKAnchoredObjectQuery?
    private var workoutDriver: AnyObject?
    private var routeObserver: NSObjectProtocol?
    private var healthKitGotSample = false
    private var fallbackTimer: DispatchWorkItem?

    private var central: CBCentralManager?
    private var peripheral: CBPeripheral?

    private var baseline: Double?
    private var recent: [Double] = []
    private var lastSentAt: TimeInterval = -100
    private var lastSentBpm: Double?

    deinit { stop() }

    func setActive(_ on: Bool) {
        if on { start() } else { stop() }
    }

    func start() {
        guard !active else { return }
        active = true
        healthKitGotSample = false
        guard HKHealthStore.isHealthDataAvailable(),
              let hrType = HKQuantityType.quantityType(forIdentifier: .heartRate) else {
            startBLEFallback()
            return
        }
        let read: Set<HKObjectType> = [hrType]
        let share: Set<HKSampleType> = [HKObjectType.workoutType()]
        store.requestAuthorization(toShare: share, read: read) { [weak self] granted, error in
            DispatchQueue.main.async {
                guard let self, self.active else { return }
                if granted && error == nil {
                    self.startHealthKit(hrType: hrType)
                    self.scheduleBLEFallback()
                } else {
                    self.startBLEFallback()
                }
            }
        }
    }

    func stop() {
        active = false
        authorizedHRType = nil
        fallbackTimer?.cancel()
        fallbackTimer = nil
        if let routeObserver {
            NotificationCenter.default.removeObserver(routeObserver)
            self.routeObserver = nil
        }
        if let query {
            store.stop(query)
            self.query = nil
        }
        stopWorkoutDriver()
        stopBLE()
        healthKitGotSample = false
        baseline = nil
        recent.removeAll()
        lastSentAt = -100
        lastSentBpm = nil
    }

    // MARK: - HealthKit（仅纯 iPhone + AirPods Pro 3）

    private func startHealthKit(hrType: HKQuantityType) {
        authorizedHRType = hrType
        let predicate = HKQuery.predicateForSamples(withStart: Date(), end: nil, options: .strictStartDate)
        let anchored = HKAnchoredObjectQuery(type: hrType, predicate: predicate, anchor: nil, limit: HKObjectQueryNoLimit) {
            [weak self] _, samples, _, _, _ in
            self?.consume(samples: samples)
        }
        anchored.updateHandler = { [weak self] _, samples, _, _, _ in
            self?.consume(samples: samples)
        }
        query = anchored
        store.execute(anchored)

        if routeObserver == nil {
            routeObserver = NotificationCenter.default.addObserver(
                forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main
            ) { [weak self] _ in
                self?.syncWorkoutDriverWithHeadphones()
            }
        }
        syncWorkoutDriverWithHeadphones()
    }

    private func syncWorkoutDriverWithHeadphones() {
        guard active, let hrType = authorizedHRType else {
            stopWorkoutDriver()
            return
        }
        guard PhoneAudio.shared.hasBluetoothHeadphones else {
            stopWorkoutDriver()
            return
        }
        if #available(iOS 26.0, *), workoutDriver == nil {
            let driver = WorkoutDriver(store: store, hrType: hrType) { [weak self] bpm, tsMs in
                DispatchQueue.main.async {
                    guard let self, self.active else { return }
                    self.healthKitGotSample = true
                    self.stopBLE()
                    self.ingest(bpm: bpm, source: "airpods_healthkit", quality: "good", tsMs: tsMs)
                }
            }
            driver.start()
            workoutDriver = driver
        }
    }

    private func stopWorkoutDriver() {
        if #available(iOS 26.0, *), let driver = workoutDriver as? WorkoutDriver {
            driver.stop()
        }
        workoutDriver = nil
    }

    private func consume(samples: [HKSample]?) {
        guard let quantities = samples as? [HKQuantitySample] else { return }
        // 严格过滤任何可能残留在健康库中的历史/外部 watch 样本，仅接纳纯 iPhone / AirPods Pro 3 数据
        guard let latest = quantities.last(where: { sample in
            let hint = ((sample.device?.name ?? "") + " " + (sample.sourceRevision.productType ?? "")).lowercased()
            return !hint.contains("watch")
        }) else { return }
        let bpm = latest.quantity.doubleValue(for: Self.bpmUnit)
        let deviceHint = (latest.device?.name ?? latest.sourceRevision.productType ?? "").lowercased()
        let source = deviceHint.contains("airpods") ? "airpods_healthkit" : "healthkit"
        let tsMs = Int64(latest.endDate.timeIntervalSince1970 * 1000)
        DispatchQueue.main.async { [weak self] in
            guard let self, self.active else { return }
            self.healthKitGotSample = true
            self.stopBLE()
            self.ingest(bpm: bpm, source: source, quality: "good", tsMs: tsMs)
        }
    }

    // MARK: - BLE 0x180D 回退

    private func scheduleBLEFallback() {
        fallbackTimer?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.active, !self.healthKitGotSample else { return }
            self.startBLEFallback()
        }
        fallbackTimer = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 10, execute: item)
    }

    private func startBLEFallback() {
        guard active, central == nil else { return }
        central = CBCentralManager(delegate: self, queue: .main)
    }

    private func stopBLE() {
        fallbackTimer?.cancel()
        fallbackTimer = nil
        if let central {
            central.stopScan()
            if let peripheral { central.cancelPeripheralConnection(peripheral) }
            central.delegate = nil
        }
        peripheral?.delegate = nil
        peripheral = nil
        central = nil
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        guard central === self.central, active, central.state == .poweredOn else { return }
        let connected = central.retrieveConnectedPeripherals(withServices: [Self.hrServiceUUID])
        if let first = connected.first {
            connect(first)
            return
        }
        central.scanForPeripherals(withServices: [Self.hrServiceUUID], options: nil)
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        guard central === self.central, active, self.peripheral == nil else { return }
        central.stopScan()
        connect(peripheral)
    }

    private func connect(_ target: CBPeripheral) {
        peripheral = target
        target.delegate = self
        central?.connect(target, options: nil)
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard central === self.central, active, peripheral === self.peripheral else { return }
        peripheral.discoverServices([Self.hrServiceUUID])
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        guard central === self.central, peripheral === self.peripheral else { return }
        self.peripheral = nil
        if active && !healthKitGotSample && central.state == .poweredOn {
            central.scanForPeripherals(withServices: [Self.hrServiceUUID], options: nil)
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard error == nil, let service = peripheral.services?.first(where: { $0.uuid == Self.hrServiceUUID }) else { return }
        peripheral.discoverCharacteristics([Self.hrCharUUID], for: service)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard error == nil, let char = service.characteristics?.first(where: { $0.uuid == Self.hrCharUUID }) else { return }
        peripheral.setNotifyValue(true, for: char)
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard active, error == nil, characteristic.uuid == Self.hrCharUUID, let data = characteristic.value, data.count >= 2 else { return }
        let flags = data[0]
        let is16Bit = (flags & 0x01) != 0
        let rawBpm: Double
        if is16Bit {
            guard data.count >= 3 else { return }
            rawBpm = Double(UInt16(data[1]) | (UInt16(data[2]) << 8))
        } else {
            rawBpm = Double(data[1])
        }
        let contactBits = (flags >> 1) & 0x03
        let quality = contactBits == 0x02 ? "low" : "good"
        ingest(bpm: rawBpm, source: "ble_hrm", quality: quality, tsMs: Crypto.now())
    }

    // MARK: - 基线、趋势与节流（15 秒或 |delta| >= 8 bpm）

    private func ingest(bpm raw: Double, source: String, quality: String, tsMs: Int64) {
        guard (30.0...240.0).contains(raw) else { return }
        let bpm = (raw * 10).rounded() / 10
        if let base = baseline {
            if abs(bpm - base) < 20 { baseline = base * 0.96 + bpm * 0.04 }
        } else {
            baseline = bpm
        }
        let base = ((baseline ?? bpm) * 10).rounded() / 10
        let delta = ((bpm - base) * 10).rounded() / 10

        let trend: String
        if recent.count >= 2 {
            let avg = recent.reduce(0, +) / Double(recent.count)
            trend = bpm - avg >= 3.0 ? "rising" : (bpm - avg <= -3.0 ? "falling" : "steady")
        } else {
            trend = "steady"
        }
        recent.append(bpm)
        if recent.count > 4 { recent.removeFirst() }

        let now = ProcessInfo.processInfo.systemUptime
        let shouldSend = lastSentBpm == nil
            || now - lastSentAt >= 15.0
            || abs(bpm - (lastSentBpm ?? bpm)) >= 8.0
        guard shouldSend else { return }
        lastSentAt = now
        lastSentBpm = bpm
        onReading?(HeartRateReading(
            source: source,
            bpm: bpm,
            baselineBpm: base,
            deltaBpm: delta,
            trend: trend,
            quality: quality,
            tsMs: tsMs
        ))
    }
}

@available(iOS 26.0, *)
private final class WorkoutDriver: NSObject, HKWorkoutSessionDelegate, HKLiveWorkoutBuilderDelegate {
    private static let bpmUnit = HKUnit.count().unitDivided(by: .minute())

    private let store: HKHealthStore
    private let hrType: HKQuantityType
    private let onSample: (Double, Int64) -> Void
    private var session: HKWorkoutSession?
    private var builder: HKLiveWorkoutBuilder?

    init(store: HKHealthStore, hrType: HKQuantityType, onSample: @escaping (Double, Int64) -> Void) {
        self.store = store
        self.hrType = hrType
        self.onSample = onSample
        super.init()
    }

    func start() {
        let config = HKWorkoutConfiguration()
        config.activityType = .mindAndBody
        config.locationType = .indoor
        guard let session = try? HKWorkoutSession(healthStore: store, configuration: config) else { return }
        let builder = session.associatedWorkoutBuilder()
        builder.dataSource = HKLiveWorkoutDataSource(healthStore: store, workoutConfiguration: config)
        session.delegate = self
        builder.delegate = self
        let now = Date()
        session.startActivity(with: now)
        builder.beginCollection(withStart: now) { _, _ in }
        self.session = session
        self.builder = builder
    }

    func stop() {
        let activeSession = session
        let activeBuilder = builder
        builder?.delegate = nil
        session?.delegate = nil
        builder = nil
        session = nil
        activeSession?.end()
        if let activeBuilder {
            activeBuilder.endCollection(withEnd: Date()) { _, _ in
                activeBuilder.discardWorkout()
            }
        }
    }

    func workoutSession(_ workoutSession: HKWorkoutSession, didChangeTo toState: HKWorkoutSessionState,
                        from fromState: HKWorkoutSessionState, date: Date) {}

    func workoutSession(_ workoutSession: HKWorkoutSession, didFailWithError error: Error) {
        stop()
    }

    func workoutBuilder(_ workoutBuilder: HKLiveWorkoutBuilder, didCollectDataOf collectedTypes: Set<HKSampleType>) {
        guard collectedTypes.contains(hrType),
              let quantity = workoutBuilder.statistics(for: hrType)?.mostRecentQuantity() else { return }
        let bpm = quantity.doubleValue(for: Self.bpmUnit)
        onSample(bpm, Crypto.now())
    }

    func workoutBuilderDidCollectEvent(_ workoutBuilder: HKLiveWorkoutBuilder) {}
}
