#if os(macOS)
import Foundation
import Network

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

    private var listener: NWListener?
    private var port: UInt16 = 9472
    private var sharedToken: String = ""
    private var serverListening = false
    private var serverError = ""

    private var cachedTailscale: TailscaleSnapshot?
    private var lastTailscaleRead: TimeInterval = 0
    private var cachedLocal: [String: Any]?
    private var remoteHistory: [String: [[String: Any]]] = [:]

    private lazy var urlSession: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 1.6
        cfg.timeoutIntervalForResource = 2.0
        cfg.waitsForConnectivity = false
        return URLSession(configuration: cfg)
    }()

    init(collector: SystemMetricsCollector) {
        self.collector = collector
    }

    func configure(port newPort: Int, token: String) {
        let clamped = UInt16(max(1024, min(65535, newPort)))
        stateLock.lock()
        let portChanged = clamped != port || listener == nil
        port = clamped
        sharedToken = token.trimmingCharacters(in: .whitespacesAndNewlines)
        stateLock.unlock()

        if portChanged { startServer(port: clamped) }
    }

    func startServer(port listenPort: UInt16) {
        stopServer()
        guard let nwPort = NWEndpoint.Port(rawValue: listenPort) else {
            setServerStatus(listening: false, error: "Invalid port \(listenPort)")
            return
        }
        do {
            let params = NWParameters.tcp
            params.allowLocalEndpointReuse = true
            let nw = try NWListener(using: params, on: nwPort)
            nw.stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready:
                    self?.setServerStatus(listening: true, error: "")
                case .failed(let err):
                    self?.setServerStatus(listening: false, error: err.localizedDescription)
                case .cancelled:
                    self?.setServerStatus(listening: false, error: "")
                default:
                    break
                }
            }
            nw.newConnectionHandler = { [weak self] conn in
                self?.handleConnection(conn)
            }
            stateLock.lock()
            listener = nw
            stateLock.unlock()
            nw.start(queue: serverQueue)
        } catch {
            setServerStatus(listening: false, error: error.localizedDescription)
        }
    }

    func stopServer() {
        stateLock.lock()
        let old = listener
        listener = nil
        serverListening = false
        stateLock.unlock()
        old?.cancel()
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

    private func handleConnection(_ connection: NWConnection) {
        connection.start(queue: serverQueue)

        guard isAllowedPeer(connection.endpoint) else {
            sendHttp(connection, status: "403 Forbidden", body: #"{"error":"tailscale_or_loopback_only"}"#)
            return
        }

        connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, _, error in
            guard let self, error == nil, let data, let req = String(data: data, encoding: .utf8) else {
                connection.cancel()
                return
            }
            let lines = req.components(separatedBy: "\r\n")
            let first = lines.first ?? ""
            let parts = first.split(separator: " ")
            guard parts.count >= 2 else {
                self.sendHttp(connection, status: "400 Bad Request", body: #"{"error":"bad_request"}"#)
                return
            }
            let method = String(parts[0])
            let path = String(parts[1]).split(separator: "?").first.map(String.init) ?? "/"
            guard method == "GET" else {
                self.sendHttp(connection, status: "405 Method Not Allowed", body: #"{"error":"method_not_allowed"}"#)
                return
            }

            if path == "/health" {
                self.stateLock.lock()
                let p = Int(self.port)
                self.stateLock.unlock()
                self.sendHttp(connection, status: "200 OK", body: "{\"ok\":true,\"version\":1,\"app\":\"FleetBar\",\"port\":\(p)}")
                return
            }

            if path == "/v1/metrics" {
                self.stateLock.lock()
                let expectedToken = self.sharedToken
                self.stateLock.unlock()
                if !expectedToken.isEmpty {
                    let authHeader = lines.first { $0.lowercased().hasPrefix("authorization:") }
                    let supplied = authHeader?
                        .split(separator: ":", maxSplits: 1).last?
                        .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    if !Self.constantTimeEquals(supplied, "Bearer \(expectedToken)") {
                        self.sendHttp(connection, status: "401 Unauthorized", body: #"{"error":"unauthorized"}"#)
                        return
                    }
                }
                let snap = self.currentLocalSnapshotForServer()
                if let json = try? JSONSerialization.data(withJSONObject: snap, options: []),
                   let body = String(data: json, encoding: .utf8) {
                    self.sendHttp(connection, status: "200 OK", body: body)
                } else {
                    self.sendHttp(connection, status: "500 Internal Server Error", body: #"{"error":"encode_failed"}"#)
                }
                return
            }

            self.sendHttp(connection, status: "404 Not Found", body: #"{"error":"not_found"}"#)
        }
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

    private func sendHttp(_ connection: NWConnection, status: String, body: String) {
        let payload = Data(body.utf8)
        let header = "HTTP/1.1 \(status)\r\nContent-Type: application/json\r\nContent-Length: \(payload.count)\r\nConnection: close\r\nCache-Control: no-store\r\n\r\n"
        var response = Data(header.utf8)
        response.append(payload)
        connection.send(content: response, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }

    private func isAllowedPeer(_ endpoint: NWEndpoint) -> Bool {
        guard case let .hostPort(host, _) = endpoint else { return false }
        let raw: String
        switch host {
        case .ipv4(let addr): raw = addr.debugDescription
        case .ipv6(let addr): raw = addr.debugDescription
        case .name(let name, _): raw = name
        @unknown default: return false
        }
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
        guard let url = URL(string: "http://\(peer.ipv4):\(port)/v1/metrics") else {
            completion(makePlaceholderSnapshot(peer: peer, online: true, error: "Invalid peer URL"))
            return
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 1.6
        if !token.isEmpty { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }

        let started = Date().timeIntervalSince1970
        urlSession.dataTask(with: request) { [weak self] data, response, error in
            guard let self else { return }
            let latencyMs = Int(((Date().timeIntervalSince1970 - started) * 1000).rounded())
            guard error == nil,
                  let http = response as? HTTPURLResponse,
                  let data else {
                let reason = (error as NSError?)?.code == NSURLErrorCannotConnectToHost
                    ? "FleetBar not running on :\(port)"
                    : (error?.localizedDescription ?? "Unreachable")
                completion(self.makePlaceholderSnapshot(peer: peer, online: true, error: reason))
                return
            }
            if http.statusCode == 401 {
                completion(self.makePlaceholderSnapshot(peer: peer, online: true, error: "Token mismatch (401)"))
                return
            }
            guard http.statusCode == 200,
                  var json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
                completion(self.makePlaceholderSnapshot(peer: peer, online: true, error: "HTTP \(http.statusCode)"))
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

            // Keep local ring buffer if remote history is empty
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
        }.resume()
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

        let candidates = [
            "/usr/local/bin/tailscale",
            "/opt/homebrew/bin/tailscale",
            "/Applications/Tailscale.app/Contents/MacOS/Tailscale",
        ]
        guard let bin = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
            let missing = TailscaleSnapshot(available: false, tailnetName: "", magicDnsSuffix: "", selfPeer: nil, peers: [], error: "Tailscale CLI not found")
            stateLock.lock()
            cachedTailscale = missing
            lastTailscaleRead = now
            stateLock.unlock()
            return missing
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: bin)
        proc.arguments = ["status", "--json"]
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        do {
            try proc.run()
            let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
            proc.waitUntilExit()
            guard proc.terminationStatus == 0,
                  let root = try JSONSerialization.jsonObject(with: outData) as? [String: Any] else {
                let errText = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? "tailscale status failed"
                let failed = TailscaleSnapshot(available: false, tailnetName: "", magicDnsSuffix: "", selfPeer: nil, peers: [], error: errText.trimmingCharacters(in: .whitespacesAndNewlines))
                stateLock.lock()
                cachedTailscale = failed
                lastTailscaleRead = now
                stateLock.unlock()
                return failed
            }

            let suffix = (root["MagicDNSSuffix"] as? String) ?? ""
            let tailnet = (root["CurrentTailnet"] as? [String: Any])?["Name"] as? String ?? ""
            let selfInfo = (root["Self"] as? [String: Any]).flatMap { Self.parsePeer($0, isSelf: true) }
            var peers: [TailscalePeerInfo] = []
            if let peerMap = root["Peer"] as? [String: [String: Any]] {
                for (_, val) in peerMap {
                    if let p = Self.parsePeer(val, isSelf: false) { peers.append(p) }
                }
            }
            let snap = TailscaleSnapshot(available: true, tailnetName: tailnet, magicDnsSuffix: suffix, selfPeer: selfInfo, peers: peers, error: "")
            stateLock.lock()
            cachedTailscale = snap
            lastTailscaleRead = now
            stateLock.unlock()
            return snap
        } catch {
            let failed = TailscaleSnapshot(available: false, tailnetName: "", magicDnsSuffix: "", selfPeer: nil, peers: [], error: error.localizedDescription)
            stateLock.lock()
            cachedTailscale = failed
            lastTailscaleRead = now
            stateLock.unlock()
            return failed
        }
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
