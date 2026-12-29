import AVFoundation
import CoreBluetooth
import CoreImage
import Foundation

/// All mutable state and framework callbacks are confined to queue.
public final class SimulatorSensors: NSObject, @unchecked Sendable, AVCaptureVideoDataOutputSampleBufferDelegate, CBCentralManagerDelegate, CBPeripheralDelegate {
    private let queue = DispatchQueue(label: "studio.simulator.sensors")
    private let bridge: SimulatorBridge
    private let ended: @Sendable () -> Void
    private let context = CIContext()
    private var capture: AVCaptureSession?
    private var central: CBCentralManager?
    private var peripheral: CBPeripheral?
    private var subscription: Subscription?
    private var timer: DispatchSourceTimer?
    private var lastFrame = ContinuousClock.now

    public init(bridge: SimulatorBridge, ended: @escaping @Sendable () -> Void) {
        self.bridge = bridge
        self.ended = ended
    }

    public struct Subscription: Sendable {
        let device: UUID
        let service: String
        let characteristic: String

        public init?(device: String, service: String, characteristic: String) {
            func valid(_ value: String) -> Bool {
                UUID(uuidString: value) != nil || value.wholeMatch(of: /[0-9A-Fa-f]{4}|[0-9A-Fa-f]{8}/) != nil
            }
            guard let id = UUID(uuidString: device), valid(service), valid(characteristic) else { return nil }
            self.device = id
            self.service = service
            self.characteristic = characteristic
        }
    }

    public func start(camera: Bool, bluetooth: Bool, subscription: Subscription?) {
        queue.async { [self] in
            guard bridge.connected else { ended(); return }
            self.subscription = subscription
            let check = DispatchSource.makeTimerSource(queue: queue)
            timer = check
            check.schedule(deadline: .now(), repeating: 1)
            check.setEventHandler { [weak self] in
                guard let self else { return }
                if !bridge.connected || capture?.isRunning == false { finish() }
            }
            check.resume()
            if camera {
                let session = AVCaptureSession()
                let output = AVCaptureVideoDataOutput()
                guard let device = AVCaptureDevice.default(for: .video),
                      let input = try? AVCaptureDeviceInput(device: device), session.canAddInput(input) else {
                    finish()
                    return
                }
                session.addInput(input)
                guard session.canAddOutput(output) else { finish(); return }
                if session.canSetSessionPreset(.medium) { session.sessionPreset = .medium }
                output.alwaysDiscardsLateVideoFrames = true
                output.setSampleBufferDelegate(self, queue: queue)
                session.addOutput(output)
                capture = session
                session.startRunning()
            }
            if bluetooth { central = CBCentralManager(delegate: self, queue: queue) }
        }
    }

    public func stop() { queue.async { self.finish() } }

    private func finish() {
        guard let timer else { return }
        timer.cancel()
        self.timer = nil
        capture?.stopRunning()
        capture = nil
        if central?.isScanning == true { central?.stopScan() }
        if let peripheral {
            peripheral.delegate = nil
            central?.cancelPeripheralConnection(peripheral)
            self.peripheral = nil
        }
        central = nil
        bridge.clear()
        ended()
    }

    public func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard timer != nil, lastFrame.duration(to: .now) >= .milliseconds(200),
              let buffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        lastFrame = .now
        guard let data = context.jpegRepresentation(of: CIImage(cvPixelBuffer: buffer), colorSpace: CGColorSpaceCreateDeviceRGB()) else {
            finish()
            return
        }
        do { try bridge.publish(data, as: .jpeg) } catch { finish() }
    }

    public func centralManagerDidUpdateState(_ central: CBCentralManager) {
        guard central === self.central else { return }
        switch central.state {
        case .poweredOn:
            if let subscription {
                guard let target = central.retrievePeripherals(withIdentifiers: [subscription.device]).first else {
                    finish()
                    return
                }
                peripheral = target
                target.delegate = self
                central.connect(target)
            } else {
                central.scanForPeripherals(withServices: nil)
            }
        case .unknown, .resetting: break
        default: finish()
        }
    }

    public func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                               advertisementData: [String: Any], rssi RSSI: NSNumber) {
        guard central === self.central else { return }
        struct Advertisement: Encodable {
            let identifier: UUID
            let name: String?
            let rssi: Int
            let services: [String]
        }
        let services = advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID] ?? []
        let event = Advertisement(identifier: peripheral.identifier, name: advertisementData[CBAdvertisementDataLocalNameKey] as? String,
                                  rssi: RSSI.intValue, services: services.map(\.uuidString))
        do { try bridge.publish(JSONEncoder().encode(event), as: .bluetooth) } catch { finish() }
    }

    public func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard peripheral === self.peripheral, let subscription else { return }
        peripheral.discoverServices([CBUUID(string: subscription.service)])
    }

    public func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        if peripheral === self.peripheral { finish() }
    }

    public func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        if peripheral === self.peripheral { finish() }
    }

    public func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard peripheral === self.peripheral, let subscription, error == nil,
              let service = peripheral.services?.first(where: { $0.uuid == CBUUID(string: subscription.service) }) else {
            finish()
            return
        }
        peripheral.discoverCharacteristics([CBUUID(string: subscription.characteristic)], for: service)
    }

    public func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard peripheral === self.peripheral, let subscription, error == nil,
              let item = service.characteristics?.first(where: { $0.uuid == CBUUID(string: subscription.characteristic) }),
              !item.properties.intersection([.notify, .indicate]).isEmpty else {
            finish()
            return
        }
        peripheral.setNotifyValue(true, for: item)
    }

    public func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        if error != nil || !characteristic.isNotifying { finish() }
    }

    public func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard peripheral === self.peripheral, let subscription, error == nil,
              characteristic.uuid == CBUUID(string: subscription.characteristic),
              characteristic.service?.uuid == CBUUID(string: subscription.service),
              let data = characteristic.value else { finish(); return }
        do { try bridge.publish(data, as: .notification) } catch { finish() }
    }
}
