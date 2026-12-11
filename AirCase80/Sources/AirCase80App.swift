import SwiftUI
import CoreBluetooth
import Combine
import UserNotifications

struct AirPodsCaseReading {
    let percent: Int
    let charging: Bool
    static func parse(_ data: Data) -> AirPodsCaseReading? {
        let b = Array(data)
        guard b.count >= 29, b[0] == 0x4c, b[1] == 0,
              b[2] == 7, b[3] == 0x19, b[4] == 1,
              UInt16(b[5]) | (UInt16(b[6]) << 8) == 0x200e else { return nil }
        let p = Int(b[9] & 15)
        guard p <= 10 else { return nil }
        return .init(percent: p * 10, charging: ((b[9] >> 4) & 4) != 0)
    }
}

final class ChargeWatch: NSObject, ObservableObject, CBCentralManagerDelegate, UNUserNotificationCenterDelegate {
    static let estimateID = "aircase80.estimated"
    static let actualID = "aircase80.measured"

    @Published var percent: Int?
    @Published var isCharging = false
    @Published var scanning = false
    @Published var bluetoothStatus = "Bluetooth hazırlanıyor"
    @Published var notice: String?
    @Published var thresholdReached = false
    @Published var active = UserDefaults.standard.bool(forKey: "aircase80.active")
    @Published var targetDate: Date?
    @Published var lastSeen: Date?
    @Published var rssi: Int?
    @Published var isForeground = true

    private var central: CBCentralManager!
    private var requestedScan = false
    private var chosenPeripheral: UUID?
    private var lastPacket: Date?
    private var highSample: Date?

    override init() {
        super.init()
        UNUserNotificationCenter.current().delegate = self
        let date = UserDefaults.standard.object(forKey: "aircase80.targetDate") as? Date
        targetDate = date
        central = CBCentralManager(delegate: self, queue: .main)
        requestedScan = active
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        switch central.state {
        case .poweredOn: bluetoothStatus = "Bluetooth açık"
        case .poweredOff: bluetoothStatus = "Bluetooth kapalı"
        case .unauthorized: bluetoothStatus = "Bluetooth izni verilmedi"
        case .unsupported: bluetoothStatus = "Bluetooth LE desteklenmiyor"
        default: bluetoothStatus = "Bluetooth bekleniyor"
        }
        updateScan()
    }

    func centralManager(_ central: CBCentralManager,
                        didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        guard RSSI.intValue >= -75,
              let data = advertisementData[CBAdvertisementDataManufacturerDataKey] as? Data,
              let reading = AirPodsCaseReading.parse(data) else { return }

        let now = Date()
        if let lastPacket, now.timeIntervalSince(lastPacket) > 20 {
            chosenPeripheral = nil
        }
        if let chosenPeripheral, chosenPeripheral != peripheral.identifier { return }
        chosenPeripheral = peripheral.identifier
        lastPacket = now
        lastSeen = now
        rssi = RSSI.intValue
        percent = reading.percent
        isCharging = reading.charging

        guard active && !thresholdReached && reading.charging && reading.percent >= 80 else {
            highSample = nil
            return
        }
        if let highSample, now.timeIntervalSince(highSample) >= 1,
           now.timeIntervalSince(highSample) <= 20 {
            finishMeasured(reading.percent)
        } else if highSample == nil || now.timeIntervalSince(highSample!) > 20 {
            highSample = now
        }
    }

    func setForeground(_ value: Bool) {
        isForeground = value
        updateScan()
    }

    func scan(_ enabled: Bool) {
        requestedScan = enabled
        if !enabled && !active { chosenPeripheral = nil }
        updateScan()
    }

    private func updateScan() {
        guard central != nil else { return }
        let wanted = requestedScan && isForeground && central.state == .poweredOn
        if wanted && !central.isScanning {
            central.scanForPeripherals(withServices: nil,
                options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
        } else if !wanted && central.isScanning {
            central.stopScan()
        }
        scanning = central.isScanning
    }

    private func notification(title: String, message: String, id: String, seconds: TimeInterval) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = message
        content.sound = .default
        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: max(1, seconds), repeats: false)
        UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: id, content: content, trigger: trigger)
        ) { _ in }
    }

    func start(initialPercent: Int, fullMinutes: Double, earbudsInside: Bool) async {
        guard initialPercent < 80 else {
            notice = "Başlangıç yüzdesi %80'in altında olmalı."
            return
        }
        let approved = (try? await UNUserNotificationCenter.current()
            .requestAuthorization(options: [.alert, .sound])) ?? false
        guard approved else {
            notice = "Bildirim iznini iOS Ayarlar uygulamasından açın."
            return
        }
        let multiplier = earbudsInside ? 1.15 : 1.0
        let seconds = max(60, Double(80 - initialPercent) * fullMinutes * 60 / 100 * multiplier)
        let date = Date().addingTimeInterval(seconds)
        UNUserNotificationCenter.current().removePendingNotificationRequests(
            withIdentifiers: [Self.estimateID, Self.actualID])
        notification(title: "AirPods kutusunu kontrol edin",
                     message: "Tahmine göre şarj kutusu %80 civarında olabilir. Gerçek seviyeyi kontrol edin.",
                     id: Self.estimateID, seconds: seconds)
        targetDate = date
        active = true
        thresholdReached = false
        requestedScan = true
        highSample = nil
        UserDefaults.standard.set(true, forKey: "aircase80.active")
        UserDefaults.standard.set(date, forKey: "aircase80.targetDate")
        UserDefaults.standard.set(Date(), forKey: "aircase80.sessionStarted")
        UserDefaults.standard.set(initialPercent, forKey: "aircase80.sessionPercent")
        UserDefaults.standard.set(earbudsInside, forKey: "aircase80.earbudsInside")
        updateScan()
        notice = "Şarj takibi başladı. Tahmini bildirim: \(date.formatted(date: .omitted, time: .shortened))."
    }

    private func finishMeasured(_ value: Int) {
        thresholdReached = true
        active = false
        requestedScan = false
        UserDefaults.standard.set(false, forKey: "aircase80.active")
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [Self.estimateID])
        updateScan()
        notification(title: "AirPods kutusu %80'e ulaştı",
                     message: "Yakındaki AirPods Pro 1 kutusu Bluetooth üzerinden yaklaşık %\(value) ve şarj oluyor görünüyor.",
                     id: Self.actualID, seconds: 1)
        notice = "Bluetooth üzerinden yaklaşık %\(value) algılandı."
    }

    func stop() {
        active = false
        thresholdReached = false
        requestedScan = false
        targetDate = nil
        UserDefaults.standard.set(false, forKey: "aircase80.active")
        UserDefaults.standard.removeObject(forKey: "aircase80.targetDate")
        UNUserNotificationCenter.current().removePendingNotificationRequests(
            withIdentifiers: [Self.estimateID, Self.actualID])
        updateScan()
        notice = "Takip ve bildirim iptal edildi."
    }

    func calibrate(observed: Int, minutesKey: String) {
        guard let started = UserDefaults.standard.object(forKey: "aircase80.sessionStarted") as? Date else {
            notice = "Önce bir şarj takibi başlatın."
            return
        }
        let previousPercent = UserDefaults.standard.integer(forKey: "aircase80.sessionPercent")
        let delta = observed - previousPercent
        let minutes = Date().timeIntervalSince(started) / 60
        guard delta >= 10, minutes >= 3 else {
            notice = "Kalibrasyon için en az 3 dakika ve %10 artış gerekli."
            return
        }
        let earbudsInside = UserDefaults.standard.bool(forKey: "aircase80.earbudsInside")
        let estimated = min(240.0, max(35.0, minutes * 100 / Double(delta) / (earbudsInside ? 1.15 : 1)))
        let old = UserDefaults.standard.double(forKey: minutesKey)
        let average = old >= 35 ? old * 0.6 + estimated * 0.4 : estimated
        UserDefaults.standard.set(average, forKey: minutesKey)
        notice = "Kalibre edildi: tam şarj için \(Int(average.rounded())) dakika tahmini."
    }

    func testNotification() async {
        let approved = (try? await UNUserNotificationCenter.current()
            .requestAuthorization(options: [.alert, .sound])) ?? false
        guard approved else { notice = "Bildirim izni gerekli."; return }
        notification(title: "AirCase 80 test", message: "Bildirim sistemi çalışıyor.",
                     id: "aircase80.test", seconds: 5)
        notice = "5 saniyelik test bildirimi planlandı."
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound])
    }
}

@main
struct AirCase80App: App {
    @StateObject private var watch = ChargeWatch()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            Dashboard()
                .environmentObject(watch)
                .onChange(of: scenePhase) { phase in
                    watch.setForeground(phase == .active)
                }
        }
    }
}

struct Dashboard: View {
    @EnvironmentObject private var watch: ChargeWatch
    @AppStorage("aircase80.initial") private var initial = 40
    @AppStorage("aircase80.wired") private var wired = true
    @AppStorage("aircase80.earbuds") private var earbudsInside = false
    @AppStorage("aircase80.wiredMinutes") private var wiredMinutes = 60.0
    @AppStorage("aircase80.wirelessMinutes") private var wirelessMinutes = 90.0
    @State private var measured = 60
    @State private var showSettings = false

    private var fullMinutes: Double { wired ? wiredMinutes : wirelessMinutes }
    private var minutesKey: String { wired ? "aircase80.wiredMinutes" : "aircase80.wirelessMinutes" }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    VStack(spacing: 10) {
                        Image(systemName: "airpodspro.chargingcase")
                            .font(.system(size: 60))
                            .foregroundStyle(.cyan)
                        Text("AirPods Pro 1 · Şarj Kutusu").font(.headline)
                        Text(watch.percent.map { "%\($0)" } ?? "—")
                            .font(.system(size: 60, weight: .bold, design: .rounded))
                        Text(watch.percent == nil ? "Bluetooth ölçümü bekleniyor" :
                            (watch.isCharging ? "Şarj oluyor (yaklaşık)" : "Şarj durumu doğrulanamadı"))
                            .foregroundStyle(.secondary)
                        if let seen = watch.lastSeen {
                            Text("Son sinyal: \(seen.formatted(date: .omitted, time: .standard)) · \(watch.rssi ?? 0) dBm")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .frame(maxWidth: .infinity).padding(24)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20))

                    VStack(alignment: .leading, spacing: 12) {
                        HStack {
                            Label("Bluetooth", systemImage: "antenna.radiowaves.left.and.right")
                                .font(.headline)
                            Spacer()
                            Text(watch.scanning ? "AKTİF" : "PASİF")
                                .font(.caption.bold())
                        }
                        Text(watch.bluetoothStatus).font(.subheadline)
                        Text("Kapağı açık tutup iPhone'u yaklaştırın. Yakın sinyallerin aynı model başka kutulara ait olma ihtimali vardır.")
                            .font(.footnote).foregroundStyle(.secondary)
                        HStack {
                            Button("Taramayı aç") { watch.scan(true) }.buttonStyle(.borderedProminent)
                            Button("Durdur") { watch.scan(false) }.buttonStyle(.bordered)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(18)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20))

                    VStack(alignment: .leading, spacing: 14) {
                        Label("%80 Bildirimi", systemImage: "bell.badge").font(.headline)
                        if watch.active {
                            if let date = watch.targetDate {
                                Text("Tahmini uyarı: \(date.formatted(date: .abbreviated, time: .shortened))")
                                    .font(.subheadline.bold())
                            }
                            Button("Takibi iptal et", role: .destructive) { watch.stop() }
                                .buttonStyle(.bordered)
                            Stepper("Gözlenen kutu pili: %\(measured)", value: $measured, in: 0...100, step: 5)
                            Button("Tahmin süresini kalibre et") { watch.calibrate(observed: measured, minutesKey: minutesKey) }
                                .buttonStyle(.bordered)
                        } else {
                            HStack {
                                Text("Başlangıç kutu pili")
                                Spacer()
                                Text("%\(initial)").bold()
                            }
                            Slider(value: Binding(get: { Double(initial) },
                                set: { initial = Int(($0 / 5).rounded()) * 5 }), in: 0...75, step: 5)
                            if let p = watch.percent, p < 80 {
                                Button("Bluetooth seviyesini kullan (%\(p))") { initial = p }
                            }
                            Picker("Şarj türü", selection: $wired) {
                                Text("Kablolu").tag(true)
                                Text("Kablosuz").tag(false)
                            }.pickerStyle(.segmented)
                            Toggle("Kulaklıklar da kutuda şarj oluyor", isOn: $earbudsInside)
                            let estimatedMinutes = Double(80 - initial) * fullMinutes / 100 * (earbudsInside ? 1.15 : 1)
                            Text("Tahmini kalan süre: \(Int(estimatedMinutes.rounded())) dakika")
                                .foregroundStyle(.secondary).font(.footnote)
                            Button {
                                Task { await watch.start(initialPercent: initial,
                                    fullMinutes: fullMinutes, earbudsInside: earbudsInside) }
                            } label: {
                                Label("Şarj takibini başlat", systemImage: "bolt.badge.clock")
                                    .frame(maxWidth: .infinity)
                            }.buttonStyle(.borderedProminent)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(18)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20))
                    Text("Gerçek zamanlı tarama yalnızca uygulama açıkken denenir. iOS AirPods kutusu verisini garanti etmez. Tahmini uyarı kutudan alınmış bir ölçüm değildir.")
                        .font(.footnote).foregroundStyle(.secondary)
                }.padding()
            }
            .background(Color(uiColor: .systemGroupedBackground))
            .navigationTitle("AirCase 80")
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button { showSettings = true } label: { Image(systemName: "slider.horizontal.3") }
                }
            }
            .sheet(isPresented: $showSettings) {
                NavigationStack {
                    Form {
                        Section("Tam şarj süresi varsayımı") {
                            Stepper("Kablolu: \(Int(wiredMinutes)) dakika", value: $wiredMinutes, in: 35...180, step: 5)
                            Stepper("Kablosuz: \(Int(wirelessMinutes)) dakika", value: $wirelessMinutes, in: 40...240, step: 5)
                        }
                        Section("Bildirim") {
                            Button("5 saniye sonra test bildirimi") {
                                Task { await watch.testNotification() }
                            }
                        }
                    }
                    .navigationTitle("Ayarlar")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .navigationBarTrailing) {
                            Button("Bitti") { showSettings = false }
                        }
                    }
                }
            }
            .alert("AirCase 80", isPresented: Binding(
                get: { watch.notice != nil },
                set: { if !$0 { watch.notice = nil } }
            )) {
                Button("Tamam") { watch.notice = nil }
            } message: { Text(watch.notice ?? "") }
        }
    }
}
