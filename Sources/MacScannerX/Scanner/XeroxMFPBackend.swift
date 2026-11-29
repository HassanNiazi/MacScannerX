import Foundation
import CoreGraphics
import ImageIO
import CHPUSB
import Darwin

/// Direct driver for Samsung and Xerox MFPs speaking the `xerox_mfp` protocol
/// over USB (`0x04E8:0x3461` etc.) or TCP port `9400` on the local network.
///
/// Built specifically so older Samsung MFPs such as the Xpress M267x / M287x
/// series work out of the box on macOS 14–26 (Tahoe) and Apple Silicon Macs
/// without legacy Samsung ICA/TWAIN drivers (and without eSCL/AirScan, which
/// these printers do not implement).
final class XeroxMFPBackend: NSObject, ScannerBackend {

    private let queue = DispatchQueue(label: "io.github.hassanniazi.macscannerx.xeroxmfp", qos: .userInitiated)
    private let lock = NSLock()

    private var usbDevices: [String: USBEndpoint] = [:]
    private var tcpDevices: [String: TCPEndpoint] = [:]
    private var capabilityCache: [String: XeroxMFPCapabilities] = [:]
    private var probedHosts: Set<String> = []

    private let printerBrowser = NetServiceBrowser()
    private let ippBrowser = NetServiceBrowser()
    private let pdlBrowser = NetServiceBrowser()
    private var resolving: Set<NetService> = []

    private var timer: DispatchSourceTimer?
    private var onChange: (([ScannerDeviceInfo]) -> Void)?
    private var isScanning = false
    private var _cancelled = false
    private var isCancelled: Bool {
        get { lock.lock(); defer { lock.unlock() }; return _cancelled }
        set { lock.lock(); _cancelled = newValue; lock.unlock() }
    }

    private(set) var devices: [ScannerDeviceInfo] = []

    struct USBEndpoint {
        let id: String
        let locationID: UInt32
        let product: String
        let serial: String
    }

    struct TCPEndpoint {
        let id: String
        let host: String
        let port: UInt16
        let serviceName: String
        let model: String
    }

    static let defaultTCPPort: UInt16 = 9400

    static func usbDeviceID(locationID: UInt32) -> String { "xeroxmfp:usb:\(locationID)" }
    static func tcpDeviceID(host: String, port: UInt16 = defaultTCPPort) -> String { "xeroxmfp:tcp:\(host):\(port)" }

    override init() {
        super.init()
        printerBrowser.delegate = self
        ippBrowser.delegate = self
        pdlBrowser.delegate = self
    }

    // MARK: Discovery

    func startDiscovery(onChange: @escaping ([ScannerDeviceInfo]) -> Void) {
        self.onChange = onChange
        refreshUSB()

        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 5, repeating: 5)
        t.setEventHandler { [weak self] in self?.refreshUSB() }
        t.resume()
        timer = t

        // Network M267x/M287x printers advertise _printer._tcp / _ipp._tcp / _pdl-datastream._tcp
        // via Bonjour while serving the xerox_mfp scan protocol on TCP port 9400.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.printerBrowser.searchForServices(ofType: "_printer._tcp.", inDomain: "local.")
            self.ippBrowser.searchForServices(ofType: "_ipp._tcp.", inDomain: "local.")
            self.pdlBrowser.searchForServices(ofType: "_pdl-datastream._tcp.", inDomain: "local.")
        }
    }

    func stopDiscovery() {
        timer?.cancel()
        timer = nil
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.printerBrowser.stop()
            self.ippBrowser.stop()
            self.pdlBrowser.stop()
        }
        onChange = nil
    }

    private func refreshUSB() {
        queue.async { [weak self] in
            guard let self else { return }
            var buffer = [mfp_usb_device_info](repeating: mfp_usb_device_info(), count: Int(MFP_USB_MAX_DEVICES))
            let count = buffer.withUnsafeMutableBufferPointer { buf in
                mfp_usb_enumerate(buf.baseAddress, Int32(buf.count))
            }

            var discovered: [String: USBEndpoint] = [:]
            var needCaps: [(String, UInt32)] = []

            if count > 0 {
                for i in 0..<Int(count) {
                    let raw = buffer[i]
                    let name = withUnsafeBytes(of: raw.product) {
                        String(cString: $0.baseAddress!.assumingMemoryBound(to: CChar.self))
                    }
                    let serial = withUnsafeBytes(of: raw.serial) {
                        String(cString: $0.baseAddress!.assumingMemoryBound(to: CChar.self))
                    }
                    let id = Self.usbDeviceID(locationID: raw.location_id)
                    discovered[id] = USBEndpoint(
                        id: id,
                        locationID: raw.location_id,
                        product: name.isEmpty ? "Samsung MFP Scanner" : name,
                        serial: serial
                    )

                    self.lock.lock()
                    let hasCaps = self.capabilityCache[id] != nil
                    self.lock.unlock()
                    if !hasCaps { needCaps.append((id, raw.location_id)) }
                }
            }

            self.lock.lock()
            self.usbDevices = discovered
            self.lock.unlock()
            self.publish()

            guard !self.isScanning else { return }
            var learned = false
            for (id, locationID) in needCaps {
                guard let caps = try? self.inquiryUSB(locationID: locationID) else { continue }
                self.lock.lock()
                self.capabilityCache[id] = caps
                self.lock.unlock()
                learned = true
            }
            if learned { self.publish() }
        }
    }

    private func publish() {
        lock.lock()
        let usb = usbDevices
        let tcp = tcpDevices
        let capsMap = capabilityCache
        lock.unlock()

        var list: [ScannerDeviceInfo] = []
        for (id, ep) in usb {
            let caps = capsMap[id]
            let model = ep.serial.isEmpty ? ep.product : "\(ep.product) · \(ep.serial)"
            list.append(ScannerDeviceInfo(
                id: id,
                name: caps?.modelName ?? ep.product,
                model: model,
                transport: .usb,
                bedSizeMM: caps?.flatbedSizeMM,
                supportedSources: caps?.sources ?? [.flatbed, .feeder],
                supportedResolutions: caps?.resolutions ?? [75, 100, 150, 200, 300, 600],
                isReady: true
            ))
        }
        for (id, ep) in tcp {
            let caps = capsMap[id]
            list.append(ScannerDeviceInfo(
                id: id,
                name: caps?.modelName ?? ep.model,
                model: "\(ep.host):\(ep.port)",
                transport: .network,
                bedSizeMM: caps?.flatbedSizeMM,
                supportedSources: caps?.sources ?? [.flatbed, .feeder],
                supportedResolutions: caps?.resolutions ?? [75, 100, 150, 200, 300, 600],
                isReady: true
            ))
        }

        let sorted = list.sorted {
            if $0.transport == $1.transport { return $0.name < $1.name }
            return $0.transport == .usb
        }
        lock.lock()
        let changed = (sorted != devices)
        if changed { devices = sorted }
        lock.unlock()
        guard changed else { return }
        DispatchQueue.main.async { [onChange] in onChange?(sorted) }
    }

    // MARK: Probe

    func probe(deviceID: String) async throws -> ScannerDeviceInfo {
        let info = try await runOnQueue { () -> ScannerDeviceInfo? in
            let fresh = try self.inquiry(deviceID: deviceID)
            self.lock.lock()
            self.capabilityCache[deviceID] = fresh
            self.lock.unlock()
            self.publish()
            return self.devices.first(where: { $0.id == deviceID })
        }
        guard let info else {
            throw ScanError.deviceUnavailable(deviceID)
        }
        return info
    }

    // MARK: Scan

    func scan(deviceID: String, request: ScanRequest,
              progress: @escaping ScanProgress) async throws -> [ScanPage] {
        isCancelled = false
        return try await runOnQueue {
            self.isScanning = true
            defer { self.isScanning = false }
            return try self.performScan(deviceID: deviceID, request: request, progress: progress)
        }
    }

    func cancel() {
        isCancelled = true
    }

    private func openTransport(for deviceID: String, timeout: TimeInterval = 5) throws -> XeroxMFPTransport {
        lock.lock()
        let usb = usbDevices[deviceID]
        let tcp = tcpDevices[deviceID]
        lock.unlock()

        if let usb {
            return try USBMFPTransport(locationID: usb.locationID)
        }
        if let tcp {
            return try TCPMFPTransport(host: tcp.host, port: tcp.port, connectTimeout: timeout)
        }
        // Also allow direct xeroxmfp:tcp:<host>:<port> IDs from persisted settings.
        if let parsed = Self.parseTCPDeviceID(deviceID) {
            return try TCPMFPTransport(host: parsed.host, port: parsed.port, connectTimeout: timeout)
        }
        if let loc = Self.parseUSBDeviceID(deviceID) {
            return try USBMFPTransport(locationID: loc)
        }
        throw ScanError.deviceUnavailable(deviceID)
    }

    private func inquiry(deviceID: String) throws -> XeroxMFPCapabilities {
        let transport = try openTransport(for: deviceID, timeout: 3)
        defer { transport.close() }
        let session = XeroxMFPSession(transport: transport)
        return try session.inquiry()
    }

    private func inquiryUSB(locationID: UInt32) throws -> XeroxMFPCapabilities {
        let transport = try USBMFPTransport(locationID: locationID)
        defer { transport.close() }
        let session = XeroxMFPSession(transport: transport)
        return try session.inquiry()
    }

    private func performScan(deviceID: String, request: ScanRequest,
                             progress: @escaping ScanProgress) throws -> [ScanPage] {
        let transport = try openTransport(for: deviceID, timeout: 10)
        defer { transport.close() }

        let session = XeroxMFPSession(transport: transport)
        progress(0.04, "Querying scanner")
        let caps = try session.inquiry()
        lock.lock()
        capabilityCache[deviceID] = caps
        lock.unlock()

        let effectiveDPI = caps.nearestResolution(to: request.resolutionDPI)
        var effectiveRequest = request
        effectiveRequest.resolutionDPI = effectiveDPI

        let useJPEG = (request.bitDepth.channels == 3) && caps.supportsJPEG
        let composition: UInt8 = (request.bitDepth.channels == 1) ? XeroxMFPProtocol.modeGray8 : XeroxMFPProtocol.modeRGB24

        if request.source != .flatbed && !caps.hasADF {
            throw ScanError.unsupported("This scanner does not have a document feeder.")
        }

        progress(0.08, "Reserving scanner")
        try session.reserveUnit(isCancelled: { self.isCancelled })

        var released = false
        func releaseUnit() {
            guard !released else { return }
            released = true
            _ = try? session.releaseUnit()
        }
        defer {
            if isCancelled { _ = try? session.abort() }
            releaseUnit()
        }

        progress(0.12, "Configuring scan window")
        let windowCmd = XeroxMFPProtocol.setWindowPacket(
            request: effectiveRequest,
            caps: caps,
            useJPEG: useJPEG
        )
        try session.sendSetWindow(windowCmd, isCancelled: { self.isCancelled })

        let maxPages = (request.source == .flatbed) ? 1 : 50
        var pages: [ScanPage] = []

        for pageIndex in 0..<maxPages {
            if isCancelled { throw ScanError.cancelled }

            progress(0.15 + 0.05 * Double(pageIndex), request.source == .flatbed ? "Positioning carriage" : "Feeding page \(pageIndex + 1)")
            let positionResult = try session.objectPosition(isCancelled: { self.isCancelled })
            if positionResult == .noDocument {
                if pageIndex == 0 {
                    throw ScanError.transferFailed("No document in the automatic document feeder.")
                }
                break
            }

            var blocks: [XeroxMFPProtocol.ImageBlock] = []
            var totalBytes = 0
            while true {
                if isCancelled { throw ScanError.cancelled }
                let header = try session.readBlockHeader(isCancelled: { self.isCancelled })
                if header.blockLength > 0 {
                    let data = try session.readImageData(length: header.blockLength, isCancelled: { self.isCancelled })
                    blocks.append(XeroxMFPProtocol.ImageBlock(
                        horizontal: header.horizontal,
                        vertical: header.vertical,
                        data: data
                    ))
                    totalBytes += data.count
                }
                let p = min(0.92, 0.25 + Double(blocks.count) * 0.08)
                progress(p, "Receiving page \(pageIndex + 1) (\(totalBytes / 1024) KB)")
                if header.isFinalBlock { break }
            }

            guard let cgImage = XeroxMFPProtocol.decodePage(
                blocks: blocks,
                composition: composition,
                lineOrder: caps.lineOrder,
                useJPEG: useJPEG
            ) else {
                throw ScanError.transferFailed("Could not decode image data from Samsung/Xerox scanner.")
            }

            pages.append(ScanPage(image: cgImage, dpi: effectiveDPI, index: pageIndex))
            if request.source == .flatbed { break }
        }

        guard !pages.isEmpty else {
            throw ScanError.transferFailed("Scanner returned no pages.")
        }

        releaseUnit()
        progress(1.0, "Done")
        return pages
    }

    // MARK: Helpers

    private func runOnQueue<T>(_ work: @escaping () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                do { continuation.resume(returning: try work()) }
                catch { continuation.resume(throwing: error) }
            }
        }
    }

    private static func parseUSBDeviceID(_ id: String) -> UInt32? {
        guard id.hasPrefix("xeroxmfp:usb:") else { return nil }
        return UInt32(id.dropFirst("xeroxmfp:usb:".count))
    }

    private static func parseTCPDeviceID(_ id: String) -> (host: String, port: UInt16)? {
        guard id.hasPrefix("xeroxmfp:tcp:") else { return nil }
        let rest = String(id.dropFirst("xeroxmfp:tcp:".count))
        let parts = rest.split(separator: ":", maxSplits: 1)
        guard let host = parts.first, !host.isEmpty else { return nil }
        let port = parts.count > 1 ? (UInt16(parts[1]) ?? defaultTCPPort) : defaultTCPPort
        return (String(host), port)
    }
}

// MARK: - Bonjour network discovery

extension XeroxMFPBackend: NetServiceBrowserDelegate, NetServiceDelegate {

    func netServiceBrowser(_ browser: NetServiceBrowser, didFind service: NetService, moreComing: Bool) {
        service.delegate = self
        resolving.insert(service)
        service.resolve(withTimeout: 6)
    }

    func netServiceBrowser(_ browser: NetServiceBrowser, didRemove service: NetService, moreComing: Bool) {
        lock.lock()
        tcpDevices = tcpDevices.filter { $0.value.serviceName != service.name }
        lock.unlock()
        if !moreComing { publish() }
    }

    func netServiceDidResolveAddress(_ sender: NetService) {
        defer { resolving.remove(sender) }
        guard let host = Self.ipv4(from: sender) else { return }

        var model = sender.name
        var metadata = sender.name.lowercased()
        if let txtData = sender.txtRecordData() {
            let txt = NetService.dictionary(fromTXTRecord: txtData)
            for key in ["ty", "usb_MDL", "product", "note"] {
                if let val = txt[key], let s = String(data: val, encoding: .utf8), !s.isEmpty {
                    if key == "ty" || key == "usb_MDL" { model = s }
                    metadata += " " + s.lowercased()
                }
            }
        }

        // Only probe port 9400 on Bonjour printers that identify as Samsung or Xerox MFPs.
        let candidates = ["samsung", "m267", "m287", "m288", "m337", "m387", "m407", "m2070",
                          "c460", "c480", "scx-", "clx-", "sl-m", "xerox", "workcentre", "phaser"]
        guard candidates.contains(where: { metadata.contains($0) }) else { return }

        let id = Self.tcpDeviceID(host: host, port: Self.defaultTCPPort)
        lock.lock()
        let alreadyKnown = tcpDevices[id] != nil || probedHosts.contains(host)
        if !alreadyKnown { probedHosts.insert(host) }
        lock.unlock()
        if alreadyKnown { return }

        queue.async { [weak self] in
            guard let self else { return }
            do {
                let transport = try TCPMFPTransport(host: host, port: Self.defaultTCPPort, connectTimeout: 2.5)
                defer { transport.close() }
                let caps = try XeroxMFPSession(transport: transport).inquiry()

                self.lock.lock()
                self.tcpDevices[id] = TCPEndpoint(
                    id: id,
                    host: host,
                    port: Self.defaultTCPPort,
                    serviceName: sender.name,
                    model: caps.modelName ?? model
                )
                self.capabilityCache[id] = caps
                self.lock.unlock()
                self.publish()
            } catch {
                // Allow a future refresh to re-probe if the printer was still waking up.
                self.lock.lock()
                self.probedHosts.remove(host)
                self.lock.unlock()
            }
        }
    }

    func netService(_ sender: NetService, didNotResolve errorDict: [String: NSNumber]) {
        resolving.remove(sender)
    }

    private static func ipv4(from service: NetService) -> String? {
        for data in service.addresses ?? [] {
            let host: String? = data.withUnsafeBytes { raw -> String? in
                guard let sa = raw.baseAddress?.assumingMemoryBound(to: sockaddr.self) else { return nil }
                guard sa.pointee.sa_family == sa_family_t(AF_INET) else { return nil }
                var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                var addr = raw.baseAddress!.assumingMemoryBound(to: sockaddr_in.self).pointee.sin_addr
                inet_ntop(AF_INET, &addr, &buf, socklen_t(INET_ADDRSTRLEN))
                return String(cString: buf)
            }
            if let host { return host }
        }
        return nil
    }
}

// MARK: - Protocol & Packet Codec

enum XeroxMFPProtocol {
    static let reqCodeA: UInt8 = 0x1B
    static let reqCodeB: UInt8 = 0xA8
    static let resCode: UInt8 = 0xA8

    static let cmdAbort: UInt8 = 0x06
    static let cmdInquiry: UInt8 = 0x12
    static let cmdReserveUnit: UInt8 = 0x16
    static let cmdReleaseUnit: UInt8 = 0x17
    static let cmdSetWindow: UInt8 = 0x24
    static let cmdRead: UInt8 = 0x28
    static let cmdReadImage: UInt8 = 0x29
    static let cmdObjectPosition: UInt8 = 0x31

    static let statusGood: UInt8 = 0x00
    static let statusCheck: UInt8 = 0x02
    static let statusCancel: UInt8 = 0x04
    static let statusBusy: UInt8 = 0x08

    static let msgProductInfo: UInt8 = 0x10
    static let msgScanningParam: UInt8 = 0x30
    static let msgLinkBlock: UInt8 = 0x80
    static let msgEndBlock: UInt8 = 0x81

    static let stateCommandError: UInt16 = 0x002
    static let stateUnsupported: UInt16 = 0x004
    static let stateNoDocument: UInt16 = 0x010
    static let stateDocumentJam: UInt16 = 0x020
    static let stateCoverOpen: UInt16 = 0x040
    static let stateWarming: UInt16 = 0x080
    static let stateLocking: UInt16 = 0x100
    static let stateInvalidArea: UInt16 = 0x200
    static let stateResourceBusy: UInt16 = 0x400

    static let modeLineArt: UInt8 = 0x00
    static let modeGray8: UInt8 = 0x03
    static let modeRGB24: UInt8 = 0x05

    static let docADF: UInt8 = 0x20
    static let docFlatbed: UInt8 = 0x40

    static let pointsPerMM: Double = 1200.0 / 25.4

    /// Bit index in the 24-bit INQUIRY resolution mask → DPI.
    static let inquiryDPIBits: [Int] = [
        75, 150, 0, 0,
        200, 300, 0, 0,
        600, 0, 0, 1200,
        100, 0, 0, 2400,
        0, 4800, 0, 9600
    ]

    /// Index → DPI code sent in SET_WINDOW.
    static let resolutionCodes: [Int] = [
        75, 0, 150, 0,
        0, 300, 0, 600,
        1200, 200, 100, 2400,
        4800, 9600
    ]

    struct BlockHeader {
        let isFinalBlock: Bool
        let blockLength: Int
        let vertical: Int
        let horizontal: Int
    }

    struct ImageBlock {
        let horizontal: Int
        let vertical: Int
        let data: Data
    }

    static func shortCommand(_ command: UInt8) -> Data {
        Data([reqCodeA, reqCodeB, command, 0x00])
    }

    static func resolutionCode(for dpi: Int) -> UInt8 {
        if let idx = resolutionCodes.firstIndex(of: dpi) { return UInt8(idx) }
        return 0
    }

    static func setWindowPacket(request: ScanRequest,
                                caps: XeroxMFPCapabilities,
                                useJPEG: Bool) -> Data {
        var cmd = [UInt8](repeating: 0, count: 25)
        cmd[0] = reqCodeA
        cmd[1] = reqCodeB
        cmd[2] = cmdSetWindow
        cmd[3] = 0x13
        cmd[4] = msgScanningParam

        let bed = caps.bedSizeMM(for: request.source)
        let clampedX = max(0, min(request.areaMM.origin.x, bed.width - 1))
        let clampedY = max(0, min(request.areaMM.origin.y, bed.height - 1))
        let clampedW = max(1, min(request.areaMM.width, bed.width - clampedX))
        let clampedH = max(1, min(request.areaMM.height, bed.height - clampedY))

        let winWidth = UInt32(max(1, Int((clampedW * pointsPerMM).rounded())))
        let winHeight = UInt32(max(1, Int((clampedH * pointsPerMM).rounded())))

        cmd[5] = UInt8((winWidth >> 24) & 0xFF)
        cmd[6] = UInt8((winWidth >> 16) & 0xFF)
        cmd[7] = UInt8((winWidth >> 8) & 0xFF)
        cmd[8] = UInt8(winWidth & 0xFF)

        cmd[9] = UInt8((winHeight >> 24) & 0xFF)
        cmd[10] = UInt8((winHeight >> 16) & 0xFF)
        cmd[11] = UInt8((winHeight >> 8) & 0xFF)
        cmd[12] = UInt8(winHeight & 0xFF)

        let resCode = resolutionCode(for: request.resolutionDPI)
        cmd[13] = resCode
        cmd[14] = resCode

        let offXIn = clampedX / 25.4
        let offYIn = clampedY / 25.4
        let offXWhole = floor(offXIn)
        let offYWhole = floor(offYIn)
        cmd[15] = UInt8(clamping: Int(offXWhole))
        cmd[16] = UInt8(clamping: Int(((offXIn - offXWhole) * 100.0).rounded()))
        cmd[17] = UInt8(clamping: Int(offYWhole))
        cmd[18] = UInt8(clamping: Int(((offYIn - offYWhole) * 100.0).rounded()))

        let composition: UInt8 = (request.bitDepth.channels == 1) ? modeGray8 : modeRGB24
        cmd[19] = composition
        cmd[20] = (composition == modeRGB24 && useJPEG) ? 0x06 : 0x00
        cmd[21] = 0x00
        cmd[22] = 0x02 // default 50% threshold
        cmd[23] = (request.source == .flatbed) ? docFlatbed : docADF
        cmd[24] = 0x00

        return Data(cmd)
    }

    static func decodePage(blocks: [ImageBlock],
                           composition: UInt8,
                           lineOrder: UInt8,
                           useJPEG: Bool) -> CGImage? {
        if composition == modeRGB24 && useJPEG {
            return decodeJPEG(blocks: blocks.map(\.data))
        }
        if composition == modeGray8 {
            return decodeGray8(blocks: blocks)
        }
        return decodeRGB24(blocks: blocks, lineOrder: lineOrder)
    }

    static func decodeJPEG(blocks: [Data]) -> CGImage? {
        guard !blocks.isEmpty else { return nil }
        if blocks.count == 1 {
            return decodeSingleJPEG(blocks[0])
        }

        // Some firmwares emit one complete JPEG per CMD_READ block; others split
        // a single JPEG across multiple blocks. Check whether block[1] begins with SOI.
        let isPerBlockJPEG = blocks.dropFirst().contains { hasJPEGHeader($0) }
        if !isPerBlockJPEG {
            var combined = Data()
            for b in blocks { combined.append(b) }
            return decodeSingleJPEG(combined)
        }

        let strips = blocks.compactMap { decodeSingleJPEG($0) }
        guard !strips.isEmpty else { return nil }
        if strips.count == 1 { return strips[0] }

        let width = strips.map(\.width).max() ?? 0
        let totalHeight = strips.reduce(0) { $0 + $1.height }
        guard width > 0, totalHeight > 0,
              let ctx = CGContext(
                  data: nil,
                  width: width,
                  height: totalHeight,
                  bitsPerComponent: 8,
                  bytesPerRow: width * 4,
                  space: CGColorSpaceCreateDeviceRGB(),
                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
              ) else { return strips.first }

        // Core Graphics origin is bottom-left, so place strip 0 at the top.
        var y = totalHeight
        for strip in strips {
            y -= strip.height
            ctx.draw(strip, in: CGRect(x: 0, y: y, width: strip.width, height: strip.height))
        }
        return ctx.makeImage()
    }

    private static func hasJPEGHeader(_ data: Data) -> Bool {
        data.count >= 2 && data[data.startIndex] == 0xFF && data[data.index(after: data.startIndex)] == 0xD8
    }

    private static func decodeSingleJPEG(_ data: Data) -> CGImage? {
        guard !data.isEmpty,
              let src = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return nil }
        return image
    }

    static func decodeGray8(blocks: [ImageBlock]) -> CGImage? {
        let width = blocks.first?.horizontal ?? 0
        let totalHeight = blocks.reduce(0) { $0 + $1.vertical }
        guard width > 0, totalHeight > 0 else { return nil }

        var pixels = Data(count: width * totalHeight)
        pixels.withUnsafeMutableBytes { dstRaw in
            guard let dst = dstRaw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            var rowOffset = 0
            for block in blocks {
                let rows = min(block.vertical, block.data.count / max(1, block.horizontal))
                let copyWidth = min(width, block.horizontal)
                block.data.withUnsafeBytes { srcRaw in
                    guard let src = srcRaw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                    for y in 0..<rows {
                        memcpy(dst + (rowOffset + y) * width,
                               src + y * block.horizontal,
                               copyWidth)
                    }
                }
                rowOffset += block.vertical
            }
        }

        guard let provider = CGDataProvider(data: pixels as CFData) else { return nil }
        return CGImage(
            width: width,
            height: totalHeight,
            bitsPerComponent: 8,
            bitsPerPixel: 8,
            bytesPerRow: width,
            space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        )
    }

    static func decodeRGB24(blocks: [ImageBlock], lineOrder: UInt8) -> CGImage? {
        let width = blocks.first?.horizontal ?? 0
        let totalHeight = blocks.reduce(0) { $0 + $1.vertical }
        guard width > 0, totalHeight > 0 else { return nil }

        let dstBytesPerRow = width * 4
        var rgba = Data(count: dstBytesPerRow * totalHeight)
        rgba.withUnsafeMutableBytes { dstRaw in
            guard let dst = dstRaw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            var rowOffset = 0
            for block in blocks {
                let srcRowBytes = block.horizontal * 3
                guard srcRowBytes > 0 else { continue }
                let rows = min(block.vertical, block.data.count / srcRowBytes)
                let copyWidth = min(width, block.horizontal)

                block.data.withUnsafeBytes { srcRaw in
                    guard let src = srcRaw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                    for y in 0..<rows {
                        let lineSrc = src + y * srcRowBytes
                        let lineDst = dst + (rowOffset + y) * dstBytesPerRow
                        if lineOrder != 0 {
                            // Planar per scanline: R[w] G[w] B[w] -> RGBA.
                            let rPlane = lineSrc
                            let gPlane = lineSrc + block.horizontal
                            let bPlane = lineSrc + block.horizontal * 2
                            for x in 0..<copyWidth {
                                let o = x * 4
                                lineDst[o] = rPlane[x]
                                lineDst[o + 1] = gPlane[x]
                                lineDst[o + 2] = bPlane[x]
                                lineDst[o + 3] = 0xFF
                            }
                        } else {
                            // Interleaved RGB -> RGBA.
                            for x in 0..<copyWidth {
                                let si = x * 3
                                let di = x * 4
                                lineDst[di] = lineSrc[si]
                                lineDst[di + 1] = lineSrc[si + 1]
                                lineDst[di + 2] = lineSrc[si + 2]
                                lineDst[di + 3] = 0xFF
                            }
                        }
                    }
                }
                rowOffset += block.vertical
            }
        }

        guard let provider = CGDataProvider(data: rgba as CFData) else { return nil }
        return CGImage(
            width: width,
            height: totalHeight,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: dstBytesPerRow,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        )
    }
}

struct XeroxMFPCapabilities {
    let modelName: String?
    let resolutions: [Int]
    let hasADF: Bool
    let docLoaded: Bool
    let flatbedSizeMM: CGSize
    let adfSizeMM: CGSize
    let lineOrder: UInt8
    let compressionTypes: UInt8
    let supportsJPEG: Bool

    var sources: [ScanSource] {
        hasADF ? [.flatbed, .feeder] : [.flatbed]
    }

    func bedSizeMM(for source: ScanSource) -> CGSize {
        source == .flatbed ? flatbedSizeMM : adfSizeMM
    }

    func nearestResolution(to requested: Int) -> Int {
        resolutions.min(by: { abs($0 - requested) < abs($1 - requested) }) ?? requested
    }

    init?(inquiry data: Data) {
        guard data.count >= 70,
              data[0] == XeroxMFPProtocol.resCode,
              data[2] == 0x43,
              data[3] == XeroxMFPProtocol.msgProductInfo else {
            return nil
        }

        let rawName = String(decoding: data[4..<36], as: UTF8.self)
            .replacingOccurrences(of: "\0", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        modelName = rawName.isEmpty ? nil : rawName

        let resMask = (Int(data[0x37]) << 16) | (Int(data[0x24]) << 8) | Int(data[0x25])
        var dpis: [Int] = []
        for (bit, dpi) in XeroxMFPProtocol.inquiryDPIBits.enumerated() where dpi > 0 {
            if (resMask & (1 << bit)) != 0 { dpis.append(dpi) }
        }
        resolutions = dpis.isEmpty ? [75, 100, 150, 200, 300, 600] : Array(Set(dpis)).sorted()

        hasADF = (data[0x26] & 0x03) != 0
        docLoaded = (data[0x35] == 0x02) && hasADF

        let maxWinW = Self.u32(data, 0x28)
        let maxWinH = Self.u32(data, 0x2C)
        let maxADF = Self.u32(data, 0x38)
        let maxFB = Self.u32(data, 0x3C)

        let widthMM = maxWinW > 0 ? Double(maxWinW) / XeroxMFPProtocol.pointsPerMM : 215.9
        let fbHeightMM = (maxFB > 0 ? Double(maxFB) : Double(maxWinH)) / XeroxMFPProtocol.pointsPerMM
        let adfHeightMM = (maxADF > 0 ? Double(maxADF) : Double(maxWinH)) / XeroxMFPProtocol.pointsPerMM

        flatbedSizeMM = CGSize(width: widthMM, height: fbHeightMM > 0 ? fbHeightMM : 297.0)
        adfSizeMM = CGSize(width: widthMM, height: adfHeightMM > 0 ? adfHeightMM : 355.6)

        lineOrder = data[0x31]
        compressionTypes = data[0x32]

        let jpegAdvertised = (compressionTypes & (1 << 6)) != 0
        supportsJPEG = jpegAdvertised && !Self.isJPEGBlacklisted(model: rawName)
    }

    private static func u32(_ d: Data, _ offset: Int) -> UInt32 {
        (UInt32(d[offset]) << 24)
            | (UInt32(d[offset + 1]) << 16)
            | (UInt32(d[offset + 2]) << 8)
            | UInt32(d[offset + 3])
    }

    private static func isJPEGBlacklisted(model: String) -> Bool {
        let blocked = ["SCX-4500W", "C460", "SCX-472", "WorkCentre 3220",
                       "WorkCentre 3225", "CLX-3170", "4x24", "4x28", "M288x"]
        return blocked.contains(where: { model.contains($0) })
    }
}

// MARK: - Protocol Session

private final class XeroxMFPSession {
    enum PositionResult {
        case ready
        case noDocument
    }

    private let transport: XeroxMFPTransport

    init(transport: XeroxMFPTransport) {
        self.transport = transport
    }

    func inquiry() throws -> XeroxMFPCapabilities {
        let reply = try sendCommand(XeroxMFPProtocol.shortCommand(XeroxMFPProtocol.cmdInquiry),
                                    responseLength: 70,
                                    timeout: 6)
        guard let caps = XeroxMFPCapabilities(inquiry: reply) else {
            throw ScanError.badResponse("Unexpected INQUIRY response from Samsung/Xerox MFP.")
        }
        return caps
    }

    func reserveUnit(isCancelled: () -> Bool) throws {
        _ = try sendCommandWait(XeroxMFPProtocol.shortCommand(XeroxMFPProtocol.cmdReserveUnit),
                                isCancelled: isCancelled)
    }

    func releaseUnit() throws {
        _ = try sendCommand(XeroxMFPProtocol.shortCommand(XeroxMFPProtocol.cmdReleaseUnit),
                            responseLength: 32,
                            timeout: 5)
    }

    func abort() throws {
        _ = try sendCommand(XeroxMFPProtocol.shortCommand(XeroxMFPProtocol.cmdAbort),
                            responseLength: 32,
                            timeout: 5)
    }

    func sendSetWindow(_ packet: Data, isCancelled: () -> Bool) throws {
        _ = try sendCommandWait(packet, isCancelled: isCancelled)
    }

    func objectPosition(isCancelled: () -> Bool) throws -> PositionResult {
        let reply = try sendCommandWait(
            XeroxMFPProtocol.shortCommand(XeroxMFPProtocol.cmdObjectPosition),
            allowNoDocument: true,
            isCancelled: isCancelled
        )
        if reply[1] == XeroxMFPProtocol.statusCheck {
            let state = (UInt16(reply[4]) << 8) | UInt16(reply[5])
            if (state & XeroxMFPProtocol.stateNoDocument) != 0 {
                return .noDocument
            }
        }
        return .ready
    }

    func readBlockHeader(isCancelled: () -> Bool) throws -> XeroxMFPProtocol.BlockHeader {
        let res = try sendCommandWait(
            XeroxMFPProtocol.shortCommand(XeroxMFPProtocol.cmdRead),
            isReadCommand: true,
            isCancelled: isCancelled
        )
        let blockLen = (Int(res[4]) << 24) | (Int(res[5]) << 16) | (Int(res[6]) << 8) | Int(res[7])
        let vertical = (Int(res[8]) << 8) | Int(res[9])
        let horizontal = (Int(res[10]) << 8) | Int(res[11])
        return XeroxMFPProtocol.BlockHeader(
            isFinalBlock: res[3] == XeroxMFPProtocol.msgEndBlock,
            blockLength: blockLen,
            vertical: vertical,
            horizontal: horizontal
        )
    }

    func readImageData(length: Int, isCancelled: () -> Bool) throws -> Data {
        try transport.write(XeroxMFPProtocol.shortCommand(XeroxMFPProtocol.cmdReadImage), timeout: 10)
        return try transport.readExact(length, timeout: 30, isCancelled: isCancelled)
    }

    private func sendCommand(_ cmd: Data, responseLength: Int, timeout: TimeInterval) throws -> Data {
        try transport.write(cmd, timeout: timeout)
        let reply = try transport.readExact(responseLength, timeout: timeout, isCancelled: { false })
        guard reply.count == responseLength, reply[0] == XeroxMFPProtocol.resCode else {
            transport.flush()
            throw ScanError.badResponse("Invalid MFP packet header.")
        }
        let pktLen = Int(reply[2]) + 3
        guard pktLen == reply.count else {
            transport.flush()
            throw ScanError.badResponse("Unexpected MFP packet length \(pktLen) (got \(reply.count)).")
        }
        return reply
    }

    private func sendCommandWait(_ cmd: Data,
                                 isReadCommand: Bool = false,
                                 allowNoDocument: Bool = false,
                                 isCancelled: () -> Bool) throws -> Data {
        var sleepMS = 10
        let deadline = Date().addingTimeInterval(60)
        while Date() < deadline {
            if isCancelled() { throw ScanError.cancelled }
            let reply = try sendCommand(cmd, responseLength: 32, timeout: 15)
            let status = reply[1]

            if status == XeroxMFPProtocol.statusGood {
                return reply
            }
            if status == XeroxMFPProtocol.statusCancel {
                throw ScanError.cancelled
            }
            if status == XeroxMFPProtocol.statusBusy {
                Thread.sleep(forTimeInterval: Double(sleepMS) / 1000.0)
                sleepMS = min(1000, sleepMS < 100 ? sleepMS * 10 : sleepMS * 2)
                continue
            }
            if status == XeroxMFPProtocol.statusCheck {
                let state = isReadCommand
                    ? ((UInt16(reply[12]) << 8) | UInt16(reply[13]))
                    : ((UInt16(reply[4]) << 8) | UInt16(reply[5]))
                if allowNoDocument && (state & XeroxMFPProtocol.stateNoDocument) != 0 {
                    return reply
                }
                if (state & XeroxMFPProtocol.stateWarming) != 0 || (state & XeroxMFPProtocol.stateResourceBusy) != 0 {
                    Thread.sleep(forTimeInterval: 0.25)
                    continue
                }
                throw describeCheckError(state)
            }
            return reply
        }
        throw ScanError.transferFailed("Timed out waiting for Samsung/Xerox scanner.")
    }

    private func describeCheckError(_ state: UInt16) -> ScanError {
        if (state & XeroxMFPProtocol.stateDocumentJam) != 0 { return .transferFailed("Document jam in feeder.") }
        if (state & XeroxMFPProtocol.stateNoDocument) != 0 { return .transferFailed("No document in feeder.") }
        if (state & XeroxMFPProtocol.stateCoverOpen) != 0 { return .transferFailed("Scanner cover is open.") }
        if (state & XeroxMFPProtocol.stateInvalidArea) != 0 { return .unsupported("Scan area outside scanner bounds.") }
        if (state & XeroxMFPProtocol.stateLocking) != 0 { return .deviceUnavailable("Scanner transport is locked.") }
        if (state & XeroxMFPProtocol.stateUnsupported) != 0 { return .unsupported("Requested scan settings unsupported.") }
        if (state & XeroxMFPProtocol.stateCommandError) != 0 { return .badResponse("Scanner rejected command.") }
        return .transferFailed(String(format: "Scanner reported error state 0x%03x.", state))
    }
}

// MARK: - Transports (USB + TCP)

private protocol XeroxMFPTransport {
    func write(_ data: Data, timeout: TimeInterval) throws
    func readExact(_ count: Int, timeout: TimeInterval, isCancelled: () -> Bool) throws -> Data
    func flush()
    func close()
}

private final class USBMFPTransport: XeroxMFPTransport {
    private var handle: OpaquePointer?

    init(locationID: UInt32) throws {
        var err: Int32 = 0
        guard let h = mfp_usb_open(locationID, &err) else {
            throw ScanError.sessionFailed(
                "Could not claim Samsung/Xerox USB scanner interface (IOReturn 0x\(String(format: "%08x", UInt32(bitPattern: err))))."
            )
        }
        handle = h
        mfp_usb_drain(h, 250)
    }

    deinit { close() }

    func write(_ data: Data, timeout: TimeInterval) throws {
        guard let handle else { throw ScanError.deviceUnavailable("USB handle closed") }
        let ms = UInt32(max(1000, Int(timeout * 1000)))
        var written = data.withUnsafeBytes { buf -> Int32 in
            mfp_usb_write(handle, buf.baseAddress, UInt32(buf.count), ms)
        }
        if written < 0 {
            mfp_usb_reset_pipes(handle)
            written = data.withUnsafeBytes { buf -> Int32 in
                mfp_usb_write(handle, buf.baseAddress, UInt32(buf.count), ms)
            }
        }
        guard written == Int32(data.count) else {
            throw ScanError.transferFailed("USB write failed.")
        }
    }

    func readExact(_ count: Int, timeout: TimeInterval, isCancelled: () -> Bool) throws -> Data {
        guard let handle else { throw ScanError.deviceUnavailable("USB handle closed") }
        var out = Data()
        out.reserveCapacity(count)
        var scratch = [UInt8](repeating: 0, count: min(65536, max(512, count)))
        var deadline = Date().addingTimeInterval(timeout)

        while out.count < count {
            if isCancelled() { throw ScanError.cancelled }
            if Date() >= deadline {
                throw ScanError.transferFailed("Timed out reading from USB scanner (got \(out.count)/\(count) bytes).")
            }
            let want = min(scratch.count, count - out.count)
            let n = scratch.withUnsafeMutableBytes { buf -> Int32 in
                mfp_usb_read(handle, buf.baseAddress, UInt32(want), 500)
            }
            if n < 0 {
                throw ScanError.transferFailed("USB read failed.")
            }
            if n == 0 {
                continue
            }
            out.append(contentsOf: scratch[0..<Int(n)])
            deadline = Date().addingTimeInterval(timeout)
        }
        return out
    }

    func flush() {
        guard let handle else { return }
        mfp_usb_drain(handle, 500)
        mfp_usb_reset_pipes(handle)
    }

    func close() {
        if let handle {
            mfp_usb_close(handle)
            self.handle = nil
        }
    }
}

private final class TCPMFPTransport: XeroxMFPTransport {
    private var fd: Int32 = -1

    init(host: String, port: UInt16, connectTimeout: TimeInterval) throws {
        var hints = addrinfo()
        hints.ai_family = AF_INET
        hints.ai_socktype = SOCK_STREAM

        var res: UnsafeMutablePointer<addrinfo>?
        let status = getaddrinfo(host, String(port), &hints, &res)
        guard status == 0, let info = res else {
            throw ScanError.deviceUnavailable("Could not resolve \(host):\(port)")
        }
        defer { freeaddrinfo(res) }

        let sock = socket(info.pointee.ai_family, info.pointee.ai_socktype, info.pointee.ai_protocol)
        guard sock >= 0 else {
            throw ScanError.sessionFailed("Could not create TCP socket for \(host):\(port)")
        }

        var noSigPipe: Int32 = 1
        setsockopt(sock, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

        let flags = fcntl(sock, F_GETFL, 0)
        _ = fcntl(sock, F_SETFL, flags | O_NONBLOCK)

        let rc = Darwin.connect(sock, info.pointee.ai_addr, info.pointee.ai_addrlen)
        if rc != 0 && errno != EINPROGRESS {
            Darwin.close(sock)
            throw ScanError.deviceUnavailable("\(host):\(port) refused connection.")
        }
        if rc != 0 {
            var pfd = pollfd(fd: sock, events: Int16(POLLOUT), revents: 0)
            let pr = Darwin.poll(&pfd, 1, Int32(connectTimeout * 1000))
            if pr <= 0 {
                Darwin.close(sock)
                throw ScanError.deviceUnavailable("Timed out connecting to \(host):\(port)")
            }
            var soError: Int32 = 0
            var len = socklen_t(MemoryLayout<Int32>.size)
            getsockopt(sock, SOL_SOCKET, SO_ERROR, &soError, &len)
            if soError != 0 {
                Darwin.close(sock)
                throw ScanError.deviceUnavailable("Connection to \(host):\(port) failed: \(String(cString: strerror(soError)))")
            }
        }

        _ = fcntl(sock, F_SETFL, flags)
        self.fd = sock
    }

    deinit { close() }

    func write(_ data: Data, timeout: TimeInterval) throws {
        guard fd >= 0 else { throw ScanError.deviceUnavailable("Socket closed") }
        var sent = 0
        let deadline = Date().addingTimeInterval(timeout)
        while sent < data.count {
            let remainingMS = Int32(max(100, deadline.timeIntervalSinceNow * 1000))
            var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
            let pr = Darwin.poll(&pfd, 1, remainingMS)
            if pr <= 0 { throw ScanError.transferFailed("TCP write timed out.") }

            let n = data.withUnsafeBytes { raw -> Int in
                let ptr = raw.baseAddress!.advanced(by: sent)
                return Darwin.send(fd, ptr, data.count - sent, 0)
            }
            if n < 0 {
                if errno == EINTR || errno == EAGAIN { continue }
                throw ScanError.transferFailed("TCP write failed: \(String(cString: strerror(errno)))")
            }
            if n == 0 { throw ScanError.transferFailed("TCP connection closed during write.") }
            sent += n
        }
    }

    func readExact(_ count: Int, timeout: TimeInterval, isCancelled: () -> Bool) throws -> Data {
        guard fd >= 0 else { throw ScanError.deviceUnavailable("Socket closed") }
        var out = Data(count: count)
        var received = 0
        var deadline = Date().addingTimeInterval(timeout)

        while received < count {
            if isCancelled() { throw ScanError.cancelled }
            let remainingSec = deadline.timeIntervalSinceNow
            if remainingSec <= 0 {
                throw ScanError.transferFailed("Timed out reading from network scanner (got \(received)/\(count) bytes).")
            }
            let sliceMS = Int32(min(500, max(50, remainingSec * 1000)))
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let pr = Darwin.poll(&pfd, 1, sliceMS)
            if pr < 0 {
                if errno == EINTR { continue }
                throw ScanError.transferFailed("TCP poll failed.")
            }
            if pr == 0 { continue }

            let n = out.withUnsafeMutableBytes { raw -> Int in
                let ptr = raw.baseAddress!.advanced(by: received)
                return Darwin.recv(fd, ptr, count - received, 0)
            }
            if n < 0 {
                if errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK { continue }
                throw ScanError.transferFailed("TCP read failed: \(String(cString: strerror(errno)))")
            }
            if n == 0 {
                throw ScanError.transferFailed("Scanner closed TCP connection early (\(received)/\(count) bytes).")
            }
            received += n
            deadline = Date().addingTimeInterval(timeout)
        }
        return out
    }

    func flush() {
        guard fd >= 0 else { return }
        let flags = fcntl(fd, F_GETFL, 0)
        if flags >= 0 { _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK) }
        var buf = [UInt8](repeating: 0, count: 512)
        while Darwin.recv(fd, &buf, buf.count, 0) > 0 {}
        if flags >= 0 { _ = fcntl(fd, F_SETFL, flags) }
    }

    func close() {
        if fd >= 0 {
            Darwin.close(fd)
            fd = -1
        }
    }
}
