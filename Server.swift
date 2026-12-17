import Foundation
import Darwin

// computer² Phase 0 — tiny TCP server that the Windows probe talks to.
//
// Wire format (all numbers big-endian). Every message starts with 16 bytes:
//   0..3   magic "C2P0"
//   4      command
//   5..7   zero
//   8..15  parameter (uint64)
//
// Commands (PC -> phone), the phone answers with the same 16-byte header:
//   1 PING  param = counter           -> header echoed back
//   2 DOWN  param = N bytes           -> header, then N bytes (phone -> PC)
//   3 UP    param = N bytes follow    -> after reading them, header
//   4 INFO  param ignored             -> header(param = json length), json
//   5 CPU   param = duration in ms    -> header(param = json length), json
//   6 GPU   param = duration in ms    -> header(param = json length), json

enum Cmd: UInt8 {
    case ping = 1, down, up, info, cpu, gpu
}

struct ProbeError: Error, CustomStringConvertible {
    let description: String
}

func thermalName(_ s: ProcessInfo.ThermalState) -> String {
    switch s {
    case .nominal: return "nominal"
    case .fair: return "fair"
    case .serious: return "serious"
    case .critical: return "critical"
    @unknown default: return "unknown"
    }
}

/// Values that only the main thread may read (battery, iOS version) are copied here
/// once a second so the server threads can use them safely.
final class TelemetryStore: @unchecked Sendable {
    static let shared = TelemetryStore()
    private let lock = NSLock()
    private var values: [String: Any] = [:]
    func set(_ v: [String: Any]) { lock.lock(); values = v; lock.unlock() }
    func get() -> [String: Any] { lock.lock(); defer { lock.unlock() }; return values }
}

// MARK: - Socket helpers

func readExact(_ fd: Int32, _ p: UnsafeMutableRawPointer, _ n: Int) -> Bool {
    var got = 0
    while got < n {
        let r = read(fd, p + got, n - got)
        if r > 0 {
            got += r
        } else if r < 0 && errno == EINTR {
            continue
        } else {
            return false
        }
    }
    return true
}

func writeAll(_ fd: Int32, _ p: UnsafeRawPointer, _ n: Int) -> Bool {
    var sent = 0
    while sent < n {
        let r = write(fd, p + sent, n - sent)
        if r > 0 {
            sent += r
        } else if r < 0 && errno == EINTR {
            continue
        } else {
            return false
        }
    }
    return true
}

func makeHeader(_ cmd: UInt8, _ param: UInt64) -> [UInt8] {
    var h = [UInt8](repeating: 0, count: 16)
    h[0] = 0x43; h[1] = 0x32; h[2] = 0x50; h[3] = 0x30   // "C2P0"
    h[4] = cmd
    for i in 0..<8 {
        h[8 + i] = UInt8((param >> UInt64(56 - 8 * i)) & 0xFF)
    }
    return h
}

func writeHeader(_ fd: Int32, _ cmd: UInt8, _ param: UInt64) -> Bool {
    let h = makeHeader(cmd, param)
    return h.withUnsafeBytes { writeAll(fd, $0.baseAddress!, 16) }
}

func writeJSON(_ fd: Int32, _ cmd: UInt8, _ obj: [String: Any]) -> Bool {
    let data = (try? JSONSerialization.data(withJSONObject: obj, options: [])) ?? Data("{}".utf8)
    guard writeHeader(fd, cmd, UInt64(data.count)) else { return false }
    return data.withUnsafeBytes { raw in
        guard let base = raw.baseAddress else { return true }
        return writeAll(fd, base, data.count)
    }
}

// MARK: - Device info

func deviceInfo() -> [String: Any] {
    var out: [String: Any] = TelemetryStore.shared.get()
    var sys = utsname()
    uname(&sys)
    let model = Mirror(reflecting: sys.machine).children.reduce("") { id, element in
        guard let v = element.value as? Int8, v != 0 else { return id }
        return id + String(UnicodeScalar(UInt8(v)))
    }
    let pi = ProcessInfo.processInfo
    out["model"] = model
    out["cores"] = pi.activeProcessorCount
    out["ram_mb"] = Int(pi.physicalMemory / 1_048_576)
    out["thermal"] = thermalName(pi.thermalState)
    out["low_power_mode"] = pi.isLowPowerModeEnabled
    out["gpu"] = GPUBench.shared.deviceName
    return out
}

// MARK: - Server

final class ProbeServer {
    let port: UInt16
    private let log: (String) -> Void
    private let connectionCount: (Int) -> Void
    private var listenFD: Int32 = -1
    private let lock = NSLock()
    private var active = 0

    init(port: UInt16, log: @escaping (String) -> Void, connectionCount: @escaping (Int) -> Void) {
        self.port = port
        self.log = log
        self.connectionCount = connectionCount
    }

    func start() throws {
        // Prefer a dual-stack socket (accepts IPv4 and IPv6); fall back to plain IPv4.
        var dual = true
        var sock = socket(AF_INET6, SOCK_STREAM, 0)
        if sock < 0 {
            dual = false
            sock = socket(AF_INET, SOCK_STREAM, 0)
        }
        guard sock >= 0 else { throw ProbeError(description: "socket() failed, errno \(errno)") }
        let fd = sock

        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))

        var bindResult: Int32 = -1
        if dual {
            var off: Int32 = 0
            setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &off, socklen_t(MemoryLayout<Int32>.size))
            var addr = sockaddr_in6()
            addr.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            addr.sin6_family = sa_family_t(AF_INET6)
            addr.sin6_port = port.bigEndian
            addr.sin6_addr = in6addr_any
            bindResult = withUnsafePointer(to: &addr) { p in
                p.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size))
                }
            }
        } else {
            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = port.bigEndian
            addr.sin_addr = in_addr(s_addr: 0)
            bindResult = withUnsafePointer(to: &addr) { p in
                p.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
        guard bindResult == 0 else {
            let e = errno
            close(fd)
            throw ProbeError(description: "bind() failed, errno \(e)")
        }
        guard listen(fd, 8) == 0 else {
            let e = errno
            close(fd)
            throw ProbeError(description: "listen() failed, errno \(e)")
        }
        listenFD = fd
        Thread.detachNewThread { [weak self] in self?.acceptLoop() }
    }

    private func acceptLoop() {
        while true {
            let c = accept(listenFD, nil, nil)
            if c < 0 {
                if errno == EINTR { continue }
                log("accept() failed, errno \(errno)")
                return
            }
            var one: Int32 = 1
            setsockopt(c, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
            setsockopt(c, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))
            var buf: Int32 = 1 << 20
            setsockopt(c, SOL_SOCKET, SO_SNDBUF, &buf, socklen_t(MemoryLayout<Int32>.size))
            setsockopt(c, SOL_SOCKET, SO_RCVBUF, &buf, socklen_t(MemoryLayout<Int32>.size))
            Thread.detachNewThread { [weak self] in self?.handle(c) }
        }
    }

    private func changeActive(_ delta: Int) {
        lock.lock()
        active += delta
        let n = active
        lock.unlock()
        connectionCount(n)
    }

    private func handle(_ fd: Int32) {
        changeActive(1)
        log("PC connected")
        defer {
            close(fd)
            changeActive(-1)
            log("PC disconnected")
        }

        let chunk = 1 << 20
        let big = UnsafeMutableRawPointer.allocate(byteCount: chunk, alignment: 16)
        memset(big, 0xA5, chunk)
        defer { big.deallocate() }

        var hdr = [UInt8](repeating: 0, count: 16)
        let maxBytes: UInt64 = 8 * 1024 * 1024 * 1024

        while true {
            guard readExact(fd, &hdr, 16) else { return }
            guard hdr[0] == 0x43, hdr[1] == 0x32, hdr[2] == 0x50, hdr[3] == 0x30 else {
                log("bad header, closing")
                return
            }
            var param: UInt64 = 0
            for i in 8..<16 { param = (param << 8) | UInt64(hdr[i]) }
            let raw = hdr[4]
            guard let cmd = Cmd(rawValue: raw) else {
                log("unknown command \(raw), closing")
                return
            }

            switch cmd {
            case .ping:
                guard writeHeader(fd, raw, param) else { return }

            case .down:
                guard param <= maxBytes, writeHeader(fd, raw, param) else { return }
                let t0 = DispatchTime.now().uptimeNanoseconds
                var left = Int(param)
                while left > 0 {
                    let n = min(left, chunk)
                    guard writeAll(fd, big, n) else { return }
                    left -= n
                }
                let dt = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e9
                log(String(format: "sent %.0f MB in %.2f s (%.0f MB/s)", Double(param) / 1e6, dt, Double(param) / 1e6 / max(dt, 0.001)))

            case .up:
                guard param <= maxBytes else { return }
                let t0 = DispatchTime.now().uptimeNanoseconds
                var left = Int(param)
                while left > 0 {
                    let n = min(left, chunk)
                    guard readExact(fd, big, n) else { return }
                    left -= n
                }
                let dt = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e9
                guard writeHeader(fd, raw, param) else { return }
                log(String(format: "received %.0f MB in %.2f s (%.0f MB/s)", Double(param) / 1e6, dt, Double(param) / 1e6 / max(dt, 0.001)))

            case .info:
                guard writeJSON(fd, raw, deviceInfo()) else { return }

            case .cpu:
                let ms = Int(min(max(param, 200), 60_000))
                log("CPU benchmark \(ms) ms")
                let r = CPUBench.run(durationMs: ms)
                guard writeJSON(fd, raw, r) else { return }

            case .gpu:
                let ms = Int(min(max(param, 200), 600_000))
                log("GPU benchmark \(ms) ms")
                let r = GPUBench.shared.run(durationMs: ms)
                if let err = r["error"] as? String { log("GPU error: \(err)") }
                guard writeJSON(fd, raw, r) else { return }
            }
        }
    }
}

// MARK: - Local addresses (shown on screen for the Wi-Fi test)

func localIPv4Addresses() -> [(name: String, ip: String)] {
    var result: [(name: String, ip: String)] = []
    var ifaddr: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return result }
    defer { freeifaddrs(ifaddr) }
    var ptr = first
    while true {
        let ifa = ptr.pointee
        if let sa = ifa.ifa_addr, sa.pointee.sa_family == sa_family_t(AF_INET) {
            let flags = Int32(ifa.ifa_flags)
            if (flags & IFF_UP) != 0 && (flags & IFF_LOOPBACK) == 0 {
                var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                if getnameinfo(sa, socklen_t(sa.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                    result.append((name: String(cString: ifa.ifa_name), ip: String(cString: host)))
                }
            }
        }
        guard let next = ifa.ifa_next else { break }
        ptr = next
    }
    return result
}
