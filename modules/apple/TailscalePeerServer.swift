#if os(macOS)
import Foundation
import Darwin

struct TailscalePeerInfo {
    let id: String
    let hostName: String
    let dnsName: String
    let ipv4: String
    let os: String
    let online: Bool
    let active: Bool
    let curAddr: String
    let relay: String
    let isSelf: Bool
}

struct TailscaleSnapshot {
    let available: Bool
    let tailnetName: String
    let magicDnsSuffix: String
    let selfPeer: TailscalePeerInfo?
    let peers: [TailscalePeerInfo]
    let error: String
}

final class TailscalePeerServer {
    private let collector: SystemMetricsCollector
    private let serverQueue = DispatchQueue(label: "com.nathanschroeder.fleetbar.server")
    private let pollQueue = DispatchQueue(label: "com.nathanschroeder.fleetbar.poll", attributes: .concurrent)
    private let stateLock = NSLock()

    private var listenFd: Int32 = -1
    private var acceptSource: DispatchSourceRead?
    private var port: UInt16 = 9472
    private var sharedToken: String = ""
    private var serverListening = false
    private var serverError = ""

    private var cachedTailscale: TailscaleSnapshot?
    private var lastTailscaleRead: TimeInterval = 0
    private var cachedLocal: [String: Any]?
    private var remoteHistory: [String: [[String: Any]]] = [:]

    init(collector: SystemMetricsCollector) {
        self.collector = collector
    }

    func configure(port newPort: Int, token: String) {
        let clamped = UInt16(max(1024, min(65535, newPort)))
        stateLock.lock()
        let portChanged = clamped != port || listenFd < 0
        port = clamped
        sharedToken = token.trimmingCharacters(in: .whitespacesAndNewlines)
        stateLock.unlock()

        if portChanged { startServer(port: clamped) }
    }

    func startServer(port listenPort: UInt16) {
        stopServer()
        // Use a dual-stack BSD socket instead of NWListener because NWListener skips macOS utun (Tailscale) interfaces.
        let fd = Darwin.socket(AF_INET6, SOCK_STREAM, 0)
        guard fd >= 0 else {
            setServerStatus(listening: false, error: "socket() failed (\(errno))")
            return
        }
        var one: Int32 = 1
        var zero: Int32 = 0
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &zero, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in6()
        addr.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.stride)
        addr.sin6_family = sa_family_t(AF_INET6)
        addr.sin6_port = listenPort.bigEndian
        addr.sin6_addr = in6addr_any

        let bindOk = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.stride))
            }
        }
        guard bindOk == 0 else {
            let err = errno
            Darwin.close(fd)
            setServerStatus(listening: false, error: "bind(:\(listenPort)) failed (\(err))")
            return
        }
        guard Darwin.listen(fd, 32) == 0 else {
            let err = errno
            Darwin.close(fd)
            setServerStatus(listening: false, error: "listen() failed (\(err))")
            return
        }
        let flags = fcntl(fd, F_GETFL, 0)
        if flags >= 0 { _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK) }

        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: serverQueue)
        source.setEventHandler { [weak self] in
            self?.acceptPendingConnections(listenFd: fd)
        }
        source.setCancelHandler {
            Darwin.close(fd)
        }
        stateLock.lock()
        listenFd = fd
        acceptSource = source
        serverListening = true
        serverError = ""
        stateLock.unlock()
        source.resume()
    }

    func stopServer() {
        stateLock.lock()
        let oldSource = acceptSource
        acceptSource = nil
        listenFd = -1
        serverListening = false
        stateLock.unlock()
        oldSource?.cancel()
    }

    func pollFleet(forceTailscale: Bool, includeOffline: Bool, completion: @escaping ([String: Any]) -> Void) {
        pollQueue.async { [weak self] in
            guard let self else { return }
            let ts = self.readTailscaleStatus(force: forceTailscale)

            let localId = ts.selfPeer?.id ?? "local"
            let rawLocalName = ts.selfPeer?.hostName ?? (Host.current().localizedName ?? "This Mac")
            let localName = Self.cleanMachineName(rawLocalName)
            let localShort = Self.shortLabel(localName)
            let localDns = ts.selfPeer?.dnsName ?? ""
            let localIp = ts.selfPeer?.ipv4 ?? "127.0.0.1"

            let localSnap = self.collector.sampleLocal(
                id: localId,
                name: localName,
                shortName: localShort,
                hostname: rawLocalName,
                dnsName: localDns,
                tailscaleIp: localIp
            )
            self.stateLock.lock()
            self.cachedLocal = localSnap
            let currentPort = self.port
            let currentToken = self.sharedToken
            let listening = self.serverListening
            let srvError = self.serverError
            self.stateLock.unlock()

            let desktopPeers = ts.peers.filter { peer in
                let osLower = peer.os.lowercased()
                return osLower != "ios" && osLower != "android"
            }

            let group = DispatchGroup()
            let resultsLock = NSLock()
            var remoteSnapshots: [[String: Any]] = []

            for peer in desktopPeers {
                if !peer.online {
                    if includeOffline {
                        resultsLock.lock()
                        remoteSnapshots.append(self.makePlaceholderSnapshot(peer: peer, online: false, error: ""))
                        resultsLock.unlock()
                    }
                    continue
                }
                if peer.ipv4.isEmpty {
                    resultsLock.lock()
                    remoteSnapshots.append(self.makePlaceholderSnapshot(peer: peer, online: true, error: "No Tailscale IPv4"))
                    resultsLock.unlock()
                    continue
                }
                group.enter()
                self.fetchPeerMetrics(peer: peer, port: currentPort, token: currentToken) { snapshot in
                    resultsLock.lock()
                    remoteSnapshots.append(snapshot)
                    resultsLock.unlock()
                    group.leave()
                }
            }

            _ = group.wait(timeout: .now() + 2.2)

            var allMachines = [localSnap] + remoteSnapshots
            allMachines.sort { a, b in
                let aLocal = (a["isLocal"] as? Bool) ?? false
                let bLocal = (b["isLocal"] as? Bool) ?? false
                if aLocal != bLocal { return aLocal }
                let aReach = (a["agentReachable"] as? Bool) ?? false
                let bReach = (b["agentReachable"] as? Bool) ?? false
                if aReach != bReach { return aReach }
                let aOn = (a["online"] as? Bool) ?? false
                let bOn = (b["online"] as? Bool) ?? false
                if aOn != bOn { return aOn }
                return (a["name"] as? String ?? "") < (b["name"] as? String ?? "")
            }

            let onlineCount = allMachines.filter { ($0["online"] as? Bool) == true }.count
            let reachableCount = allMachines.filter { ($0["agentReachable"] as? Bool) == true }.count

            completion([
                "tailscaleAvailable": ts.available,
                "tailnetName": ts.tailnetName,
                "magicDnsSuffix": ts.magicDnsSuffix,
                "tailscaleError": ts.error,
                "serverListening": listening,
                "serverPort": Int(currentPort),
                "serverError": srvError,
                "localId": localId,
                "onlineCount": onlineCount,
                "reachableCount": reachableCount,
                "totalCount": allMachines.count,
                "sampledAtMs": Double(Int64(Date().timeIntervalSince1970 * 1000)),
                "machines": allMachines,
            ])
        }
    }

    private func setServerStatus(listening: Bool, error: String) {
        stateLock.lock()
        serverListening = listening
        serverError = error
        stateLock.unlock()
    }

    private func acceptPendingConnections(listenFd: Int32) {
        while true {
            var storage = sockaddr_storage()
            var len = socklen_t(MemoryLayout<sockaddr_storage>.stride)
            let clientFd = withUnsafeMutablePointer(to: &storage) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.accept(listenFd, $0, &len)
                }
            }
            if clientFd < 0 { break }
            var one: Int32 = 1
            setsockopt(clientFd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
            var tv = timeval(tv_sec: 2, tv_usec: 0)
            setsockopt(clientFd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
            setsockopt(clientFd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

            let peerIp = Self.peerIpString(from: &storage)
            pollQueue.async { [weak self] in
                self?.handleClient(fd: clientFd, peerIp: peerIp)
            }
        }
    }

    private func handleClient(fd: Int32, peerIp: String) {
        defer { Darwin.close(fd) }

        guard isAllowedPeerIp(peerIp) else {
            sendHttp(fd: fd, status: "403 Forbidden", body: #"{"error":"tailscale_or_loopback_only"}"#)
            return
        }

        var buf = [UInt8](repeating: 0, count: 8192)
        let n = Darwin.recv(fd, &buf, buf.count, 0)
        guard n > 0, let req = String(bytes: buf[0..<n], encoding: .utf8) else { return }

        let lines = req.components(separatedBy: "\r\n")
        let first = lines.first ?? ""
        let parts = first.split(separator: " ")
        guard parts.count >= 2 else {
            sendHttp(fd: fd, status: "400 Bad Request", body: #"{"error":"bad_request"}"#)
            return
        }
        let method = String(parts[0])
        let path = String(parts[1]).split(separator: "?").first.map(String.init) ?? "/"
        guard method == "GET" else {
            sendHttp(fd: fd, status: "405 Method Not Allowed", body: #"{"error":"method_not_allowed"}"#)
            return
        }

        if path == "/health" {
            stateLock.lock()
            let p = Int(port)
            stateLock.unlock()
            sendHttp(fd: fd, status: "200 OK", body: "{\"ok\":true,\"version\":1,\"app\":\"FleetBar\",\"port\":\(p)}")
            return
        }

        if path == "/v1/metrics" {
            stateLock.lock()
            let expectedToken = sharedToken
            stateLock.unlock()
            if !expectedToken.isEmpty {
                let authHeader = lines.first { $0.lowercased().hasPrefix("authorization:") }
                let supplied = authHeader?
                    .split(separator: ":", maxSplits: 1).last?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                if !Self.constantTimeEquals(supplied, "Bearer \(expectedToken)") {
                    sendHttp(fd: fd, status: "401 Unauthorized", body: #"{"error":"unauthorized"}"#)
                    return
                }
            }
            let snap = currentLocalSnapshotForServer()
            if let json = try? JSONSerialization.data(withJSONObject: snap, options: []),
               let body = String(data: json, encoding: .utf8) {
                sendHttp(fd: fd, status: "200 OK", body: body)
            } else {
                sendHttp(fd: fd, status: "500 Internal Server Error", body: #"{"error":"encode_failed"}"#)
            }
            return
        }

        sendHttp(fd: fd, status: "404 Not Found", body: #"{"error":"not_found"}"#)
    }

    private func currentLocalSnapshotForServer() -> [String: Any] {
        stateLock.lock()
        let cached = cachedLocal
        let ts = cachedTailscale
        stateLock.unlock()
        if let cached, let at = cached["sampledAtMs"] as? Double,
           (Date().timeIntervalSince1970 * 1000 - at) < 1500 {
            return cached
        }
        let rawName = ts?.selfPeer?.hostName ?? (Host.current().localizedName ?? "This Mac")
        let clean = Self.cleanMachineName(rawName)
        let fresh = collector.sampleLocal(
            id: ts?.selfPeer?.id ?? "local",
            name: clean,
            shortName: Self.shortLabel(clean),
            hostname: rawName,
            dnsName: ts?.selfPeer?.dnsName ?? "",
            tailscaleIp: ts?.selfPeer?.ipv4 ?? "127.0.0.1"
        )
        stateLock.lock()
        cachedLocal = fresh
        stateLock.unlock()
        return fresh
    }

    private func sendHttp(fd: Int32, status: String, body: String) {
        let payload = Data(body.utf8)
        let header = "HTTP/1.1 \(status)\r\nContent-Type: application/json\r\nContent-Length: \(payload.count)\r\nConnection: close\r\nCache-Control: no-store\r\n\r\n"
        var response = Data(header.utf8)
        response.append(payload)
        response.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var sent = 0
            while sent < raw.count {
                let wrote = Darwin.send(fd, base.advanced(by: sent), raw.count - sent, 0)
                if wrote <= 0 { break }
                sent += wrote
            }
        }
    }

    private static func peerIpString(from storage: inout sockaddr_storage) -> String {
        var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        let len: socklen_t = storage.ss_family == sa_family_t(AF_INET6)
            ? socklen_t(MemoryLayout<sockaddr_in6>.stride)
            : socklen_t(MemoryLayout<sockaddr_in>.stride)
        let rc = withUnsafePointer(to: &storage) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getnameinfo($0, len, &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST)
            }
        }
        return rc == 0 ? String(cString: host) : ""
    }

    private func isAllowedPeerIp(_ raw: String) -> Bool {
        let stripped = raw.split(separator: "%").first.map(String.init) ?? raw
        let ip = stripped.hasPrefix("::ffff:") ? String(stripped.dropFirst(7)) : stripped
        if ip == "127.0.0.1" || ip == "::1" || ip == "localhost" { return true }
        if ip.hasPrefix("127.") { return true }
        // Tailscale IPv4 CGNAT 100.64.0.0/10 -> 100.64..127.x.x
        let octets = ip.split(separator: ".").compactMap { Int($0) }
        if octets.count == 4 && octets[0] == 100 && octets[1] >= 64 && octets[1] <= 127 { return true }
        // Tailscale IPv6 ULA fd7a:115c:a1e0::/48
        if ip.lowercased().hasPrefix("fd7a:115c:a1e0:") { return true }
        return false
    }

    private func fetchPeerMetrics(peer: TailscalePeerInfo, port: UInt16, token: String, completion: @escaping ([String: Any]) -> Void) {
        guard isAllowedPeerIp(peer.ipv4) else {
            completion(makePlaceholderSnapshot(peer: peer, online: true, error: "Invalid Tailscale IP"))
            return
        }

        pollQueue.async { [weak self] in
            guard let self else { return }
            let started = Date().timeIntervalSince1970
            let result = Self.httpGetOverTailscale(ip: peer.ipv4, port: port, path: "/v1/metrics", token: token, timeoutMs: 1600)
            let latencyMs = Int(((Date().timeIntervalSince1970 - started) * 1000).rounded())

            switch result {
            case .failure(let err):
                completion(self.makePlaceholderSnapshot(peer: peer, online: true, error: err.message))
            case .success(let resp):
                if resp.statusCode == 401 {
                    completion(self.makePlaceholderSnapshot(peer: peer, online: true, error: "Token mismatch (401)"))
                    return
                }
                guard resp.statusCode == 200,
                      var json = (try? JSONSerialization.jsonObject(with: resp.body)) as? [String: Any] else {
                    completion(self.makePlaceholderSnapshot(peer: peer, online: true, error: "HTTP \(resp.statusCode)"))
                    return
                }

                let clean = Self.cleanMachineName(peer.hostName)
                json["id"] = peer.id
                json["name"] = clean
                json["shortName"] = Self.shortLabel(clean)
                json["hostname"] = peer.hostName
                json["dnsName"] = peer.dnsName
                json["tailscaleIp"] = peer.ipv4
                json["isLocal"] = false
                json["online"] = true
                json["agentReachable"] = true
                json["linkType"] = peer.curAddr.isEmpty ? "relay" : "direct"
                json["relayRegion"] = peer.relay
                json["latencyMs"] = latencyMs
                json["error"] = ""

                if (json["history"] as? [[String: Any]])?.isEmpty != false {
                    let cpu = (json["cpu"] as? [String: Any])?["totalPct"] as? Double ?? 0
                    let mem = (json["memory"] as? [String: Any])?["usedPct"] as? Double ?? 0
                    let temp = (json["thermal"] as? [String: Any])?["maxTempC"] as? Double ?? 0
                    self.stateLock.lock()
                    var hist = self.remoteHistory[peer.id] ?? []
                    hist.append(["cpuPct": cpu, "memPct": mem, "tempC": temp])
                    if hist.count > 24 { hist.removeFirst(hist.count - 24) }
                    self.remoteHistory[peer.id] = hist
                    self.stateLock.unlock()
                    json["history"] = hist
                }
                completion(json)
            }
        }
    }

    private struct RawHTTPResponse {
        let statusCode: Int
        let body: Data
    }

    /// Direct BSD socket HTTP/1.1 GET over Tailscale's WireGuard-encrypted tunnel.
    /// Avoids Apple ATS (which rejects plain HTTP on CGNAT 100.64.0.0/10 despite WireGuard encryption)
    /// and guarantees reliable routing over utun interfaces without relaxing Info.plist ATS globally.
    private static func httpGetOverTailscale(ip: String, port: UInt16, path: String, token: String, timeoutMs: Int32) -> Result<RawHTTPResponse, CLIError> {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else {
            return .failure(CLIError(message: "Socket error (errno \(errno))"))
        }
        defer { Darwin.close(fd) }

        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        guard inet_pton(AF_INET, ip, &addr.sin_addr) == 1 else {
            return .failure(CLIError(message: "Invalid peer IP"))
        }

        // Non-blocking connect with poll() timeout so offline/firewalled peers fail fast.
        let origFlags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, origFlags | O_NONBLOCK)

        let connRes = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if connRes < 0 {
            let err = errno
            if err != EINPROGRESS {
                return .failure(CLIError(message: Self.connectErrorMessage(err, port: port)))
            }
            var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
            let pr = Darwin.poll(&pfd, 1, timeoutMs)
            if pr == 0 {
                return .failure(CLIError(message: "FleetBar not running on :\(port)"))
            }
            if pr < 0 {
                return .failure(CLIError(message: "Connection interrupted"))
            }
            var soErr: Int32 = 0
            var soLen = socklen_t(MemoryLayout<Int32>.size)
            getsockopt(fd, SOL_SOCKET, SO_ERROR, &soErr, &soLen)
            if soErr != 0 {
                return .failure(CLIError(message: Self.connectErrorMessage(soErr, port: port)))
            }
        }

        // Switch back to blocking I/O with explicit send/recv timeouts.
        _ = fcntl(fd, F_SETFL, origFlags)
        var tv = timeval(tv_sec: Int(timeoutMs / 1000), tv_usec: __darwin_suseconds_t((timeoutMs % 1000) * 1000))
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var req = "GET \(path) HTTP/1.1\r\nHost: \(ip):\(port)\r\nAccept: application/json\r\nConnection: close\r\n"
        if !token.isEmpty {
            req += "Authorization: Bearer \(token)\r\n"
        }
        req += "\r\n"

        let reqBytes = Array(req.utf8)
        var sent = 0
        while sent < reqBytes.count {
            let n = reqBytes.withUnsafeBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return Darwin.send(fd, base.advanced(by: sent), reqBytes.count - sent, 0)
            }
            if n <= 0 {
                return .failure(CLIError(message: "Write failed"))
            }
            sent += n
        }

        var rawResp = Data()
        var buf = [UInt8](repeating: 0, count: 16384)
        let maxBytes = 512 * 1024
        while rawResp.count < maxBytes {
            let n = Darwin.recv(fd, &buf, buf.count, 0)
            if n > 0 {
                rawResp.append(buf, count: n)
            } else if n == 0 {
                break
            } else {
                if errno == EINTR { continue }
                if !rawResp.isEmpty { break }
                return .failure(CLIError(message: "Read timed out"))
            }
        }

        let sep = Data("\r\n\r\n".utf8)
        guard let headerRange = rawResp.range(of: sep) else {
            return .failure(CLIError(message: "Malformed HTTP response"))
        }
        let headerText = String(data: rawResp[..<headerRange.lowerBound], encoding: .utf8) ?? ""
        let firstLine = headerText.split(separator: "\r\n", maxSplits: 1, omittingEmptySubsequences: false).first ?? ""
        let parts = firstLine.split(separator: " ")
        guard parts.count >= 2, let statusCode = Int(parts[1]) else {
            return .failure(CLIError(message: "Invalid HTTP status"))
        }
        let body = Data(rawResp[headerRange.upperBound...])
        return .success(RawHTTPResponse(statusCode: statusCode, body: body))
    }

    private static func connectErrorMessage(_ err: Int32, port: UInt16) -> String {
        switch err {
        case ECONNREFUSED: return "FleetBar not running on :\(port)"
        case ETIMEDOUT: return "Timed out on :\(port)"
        case EHOSTUNREACH, ENETUNREACH: return "Tailscale peer unreachable"
        default: return "Connection error (\(err))"
        }
    }

    private func makePlaceholderSnapshot(peer: TailscalePeerInfo, online: Bool, error: String) -> [String: Any] {
        let clean = Self.cleanMachineName(peer.hostName)
        let linkType = !online ? "offline" : (peer.curAddr.isEmpty ? "relay" : "direct")
        return [
            "version": 1,
            "id": peer.id,
            "name": clean,
            "shortName": Self.shortLabel(clean),
            "hostname": peer.hostName,
            "dnsName": peer.dnsName,
            "tailscaleIp": peer.ipv4,
            "os": peer.os,
            "isLocal": false,
            "online": online,
            "agentReachable": false,
            "linkType": linkType,
            "relayRegion": peer.relay,
            "latencyMs": 0,
            "chip": peer.os,
            "cpuCores": 0,
            "memoryTotalBytes": 0.0,
            "uptimeSec": 0,
            "cpu": ["totalPct": 0.0, "userPct": 0.0, "systemPct": 0.0, "idlePct": 0.0, "load1": 0.0, "load5": 0.0, "load15": 0.0],
            "memory": ["usedBytes": 0.0, "totalBytes": 0.0, "activeBytes": 0.0, "wiredBytes": 0.0, "compressedBytes": 0.0, "freeBytes": 0.0, "swapUsedBytes": 0.0, "swapTotalBytes": 0.0, "usedPct": 0.0, "pressure": "nominal"],
            "thermal": ["maxTempC": 0.0, "avgTempC": 0.0, "thermalState": "nominal", "fanRpm": 0, "sensors": []],
            "gpu": ["devicePct": 0.0, "rendererPct": 0.0, "memoryUsedBytes": 0.0],
            "disks": [],
            "network": ["rxBytesPerSec": 0.0, "txBytesPerSec": 0.0, "interfaceName": ""],
            "battery": ["present": false, "pct": 0, "charging": false, "pluggedIn": true],
            "topProcesses": [],
            "history": [],
            "sampledAtMs": Double(Int64(Date().timeIntervalSince1970 * 1000)),
            "error": error,
        ]
    }

    private func readTailscaleStatus(force: Bool) -> TailscaleSnapshot {
        let now = Date().timeIntervalSince1970
        stateLock.lock()
        if !force, let cached = cachedTailscale, (now - lastTailscaleRead) < 12.0 {
            stateLock.unlock()
            return cached
        }
        stateLock.unlock()

        // 1. Fast path: Tailscale macOS LocalAPI via /Library/Tailscale/ipnport + sameuserproof (zero subprocess)
        if let root = Self.readTailscaleLocalAPI() {
            return cacheTailscaleSnapshot(Self.parseTailscaleRoot(root), at: now)
        }

        // 2. Fallback: try every available Tailscale CLI candidate (handles standalone, Homebrew, and App Store variants)
        var candidates = [
            "/opt/homebrew/bin/tailscale",
            "/usr/local/bin/tailscale",
            "/Applications/Tailscale.app/Contents/MacOS/Tailscale",
            "/usr/bin/tailscale",
        ]
        if let loginPath = Self.resolveTailscaleFromShell(), !candidates.contains(loginPath) {
            candidates.append(loginPath)
        }
        let executables = candidates.filter { FileManager.default.isExecutableFile(atPath: $0) }
        guard !executables.isEmpty else {
            return cacheTailscaleSnapshot(
                TailscaleSnapshot(available: false, tailnetName: "", magicDnsSuffix: "", selfPeer: nil, peers: [], error: "Tailscale CLI not found"),
                at: now
            )
        }

        var lastError = "Tailscale status unavailable"
        for bin in executables {
            switch Self.runTailscaleCLI(binary: bin) {
            case .success(let root):
                return cacheTailscaleSnapshot(Self.parseTailscaleRoot(root), at: now)
            case .failure(let err):
                if !err.message.isEmpty { lastError = err.message }
            }
        }

        return cacheTailscaleSnapshot(
            TailscaleSnapshot(available: false, tailnetName: "", magicDnsSuffix: "", selfPeer: nil, peers: [], error: lastError),
            at: now
        )
    }

    private struct CLIError: Error { let message: String }

    private func cacheTailscaleSnapshot(_ snap: TailscaleSnapshot, at now: TimeInterval) -> TailscaleSnapshot {
        stateLock.lock()
        cachedTailscale = snap
        lastTailscaleRead = now
        stateLock.unlock()
        return snap
    }

    private static func parseTailscaleRoot(_ root: [String: Any]) -> TailscaleSnapshot {
        let suffix = (root["MagicDNSSuffix"] as? String) ?? ""
        let tailnet = (root["CurrentTailnet"] as? [String: Any])?["Name"] as? String ?? ""
        let selfInfo = (root["Self"] as? [String: Any]).flatMap { Self.parsePeer($0, isSelf: true) }
        var peers: [TailscalePeerInfo] = []
        if let peerMap = root["Peer"] as? [String: [String: Any]] {
            for (_, val) in peerMap {
                if let p = Self.parsePeer(val, isSelf: false) { peers.append(p) }
            }
        }
        return TailscaleSnapshot(available: true, tailnetName: tailnet, magicDnsSuffix: suffix, selfPeer: selfInfo, peers: peers, error: "")
    }

    private static func readTailscaleLocalAPI() -> [String: Any]? {
        let dir = "/Library/Tailscale"
        let portLink = "\(dir)/ipnport"
        guard let portTarget = try? FileManager.default.destinationOfSymbolicLink(atPath: portLink),
              let port = Int(portTarget.trimmingCharacters(in: .whitespacesAndNewlines)),
              port > 0 else {
            return nil
        }
        let proofPath = "\(dir)/sameuserproof-\(port)"
        guard let rawProof = try? String(contentsOfFile: proofPath, encoding: .utf8) else { return nil }
        let proof = rawProof.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !proof.isEmpty,
              let url = URL(string: "http://127.0.0.1:\(port)/localapi/v0/status") else { return nil }

        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 1.5)
        req.httpMethod = "GET"
        let auth = Data(":\(proof)".utf8).base64EncodedString()
        req.setValue("Basic \(auth)", forHTTPHeaderField: "Authorization")

        let sem = DispatchSemaphore(value: 0)
        var parsed: [String: Any]?
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 1.5
        cfg.timeoutIntervalForResource = 1.5
        let session = URLSession(configuration: cfg)
        session.dataTask(with: req) { data, resp, _ in
            defer { sem.signal() }
            guard let http = resp as? HTTPURLResponse, http.statusCode == 200,
                  let data, let dict = Self.decodeTailscaleJSON(data) else { return }
            parsed = dict
        }.resume()
        _ = sem.wait(timeout: .now() + 1.8)
        session.invalidateAndCancel()
        return parsed
    }

    private static func resolveTailscaleFromShell() -> String? {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/zsh")
        proc.arguments = ["-lc", "command -v tailscale 2>/dev/null || true"]
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = Pipe()
        do {
            try proc.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            proc.waitUntilExit()
            let path = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return path.hasPrefix("/") ? path : nil
        } catch {
            return nil
        }
    }

    private static func runTailscaleCLI(binary: String) -> Result<[String: Any], CLIError> {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: binary)
        proc.arguments = ["status", "--json"]
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        do {
            try proc.run()
        } catch {
            return .failure(CLIError(message: error.localizedDescription))
        }

        // Drain stdout and stderr concurrently so large stderr output can never block the child process.
        var outData = Data()
        var errData = Data()
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global(qos: .utility).async {
            outData = outPipe.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }
        group.enter()
        DispatchQueue.global(qos: .utility).async {
            errData = errPipe.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }
        proc.waitUntilExit()
        group.wait()

        if proc.terminationStatus == 0, let dict = Self.decodeTailscaleJSON(outData) {
            return .success(dict)
        }

        let errStr = String(data: errData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !errStr.isEmpty {
            return .failure(CLIError(message: errStr))
        }
        let outStr = String(data: outData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !outStr.isEmpty {
            let preview = String(outStr.prefix(120))
            return .failure(CLIError(message: preview))
        }
        return .failure(CLIError(message: "Tailscale CLI exited (\(proc.terminationStatus)) with no status output"))
    }

    private static func decodeTailscaleJSON(_ data: Data) -> [String: Any]? {
        guard !data.isEmpty else { return nil }
        if let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           root["Self"] != nil || root["BackendState"] != nil {
            return root
        }
        // Strip any leading/trailing non-JSON banner lines emitted by wrapper scripts or App Store builds.
        guard let text = String(data: data, encoding: .utf8),
              let firstBrace = text.firstIndex(of: "{"),
              let lastBrace = text.lastIndex(of: "}"),
              firstBrace < lastBrace else {
            return nil
        }
        let slice = Data(text[firstBrace...lastBrace].utf8)
        guard let root = try? JSONSerialization.jsonObject(with: slice) as? [String: Any],
              root["Self"] != nil || root["BackendState"] != nil else {
            return nil
        }
        return root
    }

    private static func parsePeer(_ dict: [String: Any], isSelf: Bool) -> TailscalePeerInfo? {
        guard let id = dict["ID"] as? String else { return nil }
        let ips = (dict["TailscaleIPs"] as? [String]) ?? []
        let ipv4 = ips.first { $0.contains(".") } ?? ""
        let rawDns = (dict["DNSName"] as? String) ?? ""
        let dns = rawDns.hasSuffix(".") ? String(rawDns.dropLast()) : rawDns
        let hostName = (dict["HostName"] as? String) ?? dns.split(separator: ".").first.map(String.init) ?? id
        let os = (dict["OS"] as? String) ?? "unknown"
        let online = isSelf ? true : ((dict["Online"] as? Bool) ?? false)
        let active = (dict["Active"] as? Bool) ?? false
        let curAddr = (dict["CurAddr"] as? String) ?? ""
        let relay = (dict["Relay"] as? String) ?? ""
        return TailscalePeerInfo(id: id, hostName: hostName, dnsName: dns, ipv4: ipv4, os: os, online: online, active: active, curAddr: curAddr, relay: relay, isSelf: isSelf)
    }

    static func cleanMachineName(_ raw: String) -> String {
        var s = raw
            .replacingOccurrences(of: "’", with: "'")
            .replacingOccurrences(of: "'s's ", with: "'s ")
            .replacingOccurrences(of: "Nate's ", with: "")
            .replacingOccurrences(of: "Nathan's ", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if s.isEmpty { s = raw }
        return s
    }

    static func shortLabel(_ name: String) -> String {
        let lower = name.lowercased()
        if lower.contains("mac mini") {
            if lower.contains("#2") || lower.hasSuffix("2") { return "Mini #2" }
            if lower.contains("#1") || lower.hasSuffix("1") { return "Mini #1" }
            return "Mac Mini"
        }
        if lower.contains("macbook pro") { return "MBP" }
        if lower.contains("macbook air") { return "Air" }
        if lower.contains("mac studio") { return "Studio" }
        if lower.contains("desktop") { return "Desktop" }
        if lower.contains("server") { return "Server" }
        if name.count <= 9 { return name }
        return String(name.prefix(8)) + "…"
    }

    private static func constantTimeEquals(_ a: String, _ b: String) -> Bool {
        let ab = Array(a.utf8), bb = Array(b.utf8)
        guard ab.count == bb.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<ab.count { diff |= ab[i] ^ bb[i] }
        return diff == 0
    }
}
#endif
