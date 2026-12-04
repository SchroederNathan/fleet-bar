#if os(macOS)
import Foundation
import IOKit
import IOKit.ps
import Darwin

final class SystemMetricsCollector {
    private let lock = NSLock()
    private var prevCpuTicks: (user: UInt64, system: UInt64, idle: UInt64, nice: UInt64)?
    private var prevNetBytes: (rx: UInt64, tx: UInt64, at: TimeInterval)?
    private var prevProcCpu: [Int32: UInt64] = [:]
    private var prevProcAt: TimeInterval?
    private var history: [[String: Any]] = []
    private let chipName: String
    private let cpuCores: Int
    private let totalMemBytes: UInt64
    private let timebaseNumer: UInt64
    private let timebaseDenom: UInt64

    // Cached dlopen handles for IOHID thermal sensor reading (unprivileged on Apple Silicon)
    private let iohidHandle: UnsafeMutableRawPointer?
    private typealias IOHIDCreateFn = @convention(c) (CFAllocator?) -> CFTypeRef?
    private typealias IOHIDSetMatchFn = @convention(c) (CFTypeRef, CFDictionary) -> Void
    private typealias IOHIDCopyServicesFn = @convention(c) (CFTypeRef) -> CFArray?
    private typealias IOHIDCopyEventFn = @convention(c) (CFTypeRef, Int64, Int32, Int64) -> CFTypeRef?
    private typealias IOHIDGetFloatFn = @convention(c) (CFTypeRef, Int32) -> Double
    private typealias IOHIDCopyPropFn = @convention(c) (CFTypeRef, CFString) -> CFTypeRef?
    private let hidCreate: IOHIDCreateFn?
    private let hidSetMatch: IOHIDSetMatchFn?
    private let hidCopyServices: IOHIDCopyServicesFn?
    private let hidCopyEvent: IOHIDCopyEventFn?
    private let hidGetFloat: IOHIDGetFloatFn?
    private let hidCopyProp: IOHIDCopyPropFn?

    init() {
        chipName = Self.readSysctlString("machdep.cpu.brand_string") ?? "Apple Silicon"
        cpuCores = ProcessInfo.processInfo.processorCount
        totalMemBytes = ProcessInfo.processInfo.physicalMemory

        var tb = mach_timebase_info_data_t()
        mach_timebase_info(&tb)
        timebaseNumer = UInt64(max(tb.numer, 1))
        timebaseDenom = UInt64(max(tb.denom, 1))

        let handle = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_NOW)
        iohidHandle = handle
        if let handle {
            hidCreate = unsafeBitCast(dlsym(handle, "IOHIDEventSystemClientCreate"), to: IOHIDCreateFn?.self)
            hidSetMatch = unsafeBitCast(dlsym(handle, "IOHIDEventSystemClientSetMatching"), to: IOHIDSetMatchFn?.self)
            hidCopyServices = unsafeBitCast(dlsym(handle, "IOHIDEventSystemClientCopyServices"), to: IOHIDCopyServicesFn?.self)
            hidCopyEvent = unsafeBitCast(dlsym(handle, "IOHIDServiceClientCopyEvent"), to: IOHIDCopyEventFn?.self)
            hidGetFloat = unsafeBitCast(dlsym(handle, "IOHIDEventGetFloatValue"), to: IOHIDGetFloatFn?.self)
            hidCopyProp = unsafeBitCast(dlsym(handle, "IOHIDServiceClientCopyProperty"), to: IOHIDCopyPropFn?.self)
        } else {
            hidCreate = nil; hidSetMatch = nil; hidCopyServices = nil
            hidCopyEvent = nil; hidGetFloat = nil; hidCopyProp = nil
        }

        // Seed initial delta baselines
        _ = readCpu()
        _ = readNetwork()
        _ = readTopProcesses()
    }

    deinit {
        if let iohidHandle { dlclose(iohidHandle) }
    }

    func sampleLocal(id: String, name: String, shortName: String, hostname: String, dnsName: String, tailscaleIp: String) -> [String: Any] {
        lock.lock()
        defer { lock.unlock() }

        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        let cpu = readCpu()
        let memory = readMemory()
        let thermal = readThermal()
        let gpu = readGpu()
        let disks = readDisks()
        let network = readNetwork()
        let battery = readBattery()
        let processes = readTopProcesses()

        let point: [String: Any] = [
            "cpuPct": cpu["totalPct"] as? Double ?? 0,
            "memPct": memory["usedPct"] as? Double ?? 0,
            "tempC": thermal["maxTempC"] as? Double ?? 0,
        ]
        history.append(point)
        if history.count > 24 { history.removeFirst(history.count - 24) }

        return [
            "version": 1,
            "id": id,
            "name": name,
            "shortName": shortName,
            "hostname": hostname,
            "dnsName": dnsName,
            "tailscaleIp": tailscaleIp,
            "os": "macOS",
            "isLocal": true,
            "online": true,
            "agentReachable": true,
            "linkType": "local",
            "relayRegion": "",
            "latencyMs": 0,
            "chip": chipName,
            "cpuCores": cpuCores,
            "memoryTotalBytes": Double(totalMemBytes),
            "uptimeSec": Int(ProcessInfo.processInfo.systemUptime),
            "cpu": cpu,
            "memory": memory,
            "thermal": thermal,
            "gpu": gpu,
            "disks": disks,
            "network": network,
            "battery": battery,
            "topProcesses": processes,
            "history": history,
            "sampledAtMs": Double(nowMs),
            "error": "",
        ]
    }

    private static func readSysctlString(_ name: String) -> String? {
        var size: size_t = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 1 else { return nil }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &buffer, &size, nil, 0) == 0 else { return nil }
        return String(cString: buffer).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func readCpu() -> [String: Any] {
        var numCPUs: natural_t = 0
        var cpuInfo: processor_info_array_t?
        var numCpuInfo: mach_msg_type_number_t = 0
        var userPct = 0.0, sysPct = 0.0, idlePct = 100.0, totalPct = 0.0

        let kr = host_processor_info(mach_host_self(), PROCESSOR_CPU_LOAD_INFO, &numCPUs, &cpuInfo, &numCpuInfo)
        if kr == KERN_SUCCESS, let info = cpuInfo {
            defer {
                vm_deallocate(mach_task_self_, vm_address_t(bitPattern: info), vm_size_t(Int(numCpuInfo) * MemoryLayout<integer_t>.stride))
            }
            var user: UInt64 = 0, system: UInt64 = 0, idle: UInt64 = 0, nice: UInt64 = 0
            for i in 0..<Int(numCPUs) {
                let base = i * Int(CPU_STATE_MAX)
                user += UInt64(bitPattern: Int64(info[base + Int(CPU_STATE_USER)]))
                system += UInt64(bitPattern: Int64(info[base + Int(CPU_STATE_SYSTEM)]))
                idle += UInt64(bitPattern: Int64(info[base + Int(CPU_STATE_IDLE)]))
                nice += UInt64(bitPattern: Int64(info[base + Int(CPU_STATE_NICE)]))
            }
            if let prev = prevCpuTicks {
                let dUser = user >= prev.user ? user - prev.user : 0
                let dSys = system >= prev.system ? system - prev.system : 0
                let dIdle = idle >= prev.idle ? idle - prev.idle : 0
                let dNice = nice >= prev.nice ? nice - prev.nice : 0
                let total = Double(dUser + dSys + dIdle + dNice)
                if total > 0 {
                    userPct = Double(dUser + dNice) / total * 100.0
                    sysPct = Double(dSys) / total * 100.0
                    idlePct = Double(dIdle) / total * 100.0
                    totalPct = min(100.0, max(0.0, userPct + sysPct))
                }
            }
            prevCpuTicks = (user, system, idle, nice)
        }

        var loads = [Double](repeating: 0, count: 3)
        getloadavg(&loads, 3)

        return [
            "totalPct": Self.round1(totalPct),
            "userPct": Self.round1(userPct),
            "systemPct": Self.round1(sysPct),
            "idlePct": Self.round1(idlePct),
            "load1": Self.round2(loads[0]),
            "load5": Self.round2(loads[1]),
            "load15": Self.round2(loads[2]),
        ]
    }

    private func readMemory() -> [String: Any] {
        var stats = vm_statistics64_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.stride / MemoryLayout<integer_t>.stride)
        let pageSize = UInt64(vm_kernel_page_size)

        var activeBytes: UInt64 = 0
        var wiredBytes: UInt64 = 0
        var compressedBytes: UInt64 = 0
        var usedBytes: UInt64 = 0

        let kr = withUnsafeMutablePointer(to: &stats) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count)
            }
        }
        if kr == KERN_SUCCESS {
            activeBytes = UInt64(stats.active_count) * pageSize
            wiredBytes = UInt64(stats.wire_count) * pageSize
            compressedBytes = UInt64(stats.compressor_page_count) * pageSize
            let internalBytes = UInt64(stats.internal_page_count) * pageSize
            let purgeableBytes = UInt64(stats.purgeable_count) * pageSize
            let appMemory = internalBytes > purgeableBytes ? internalBytes - purgeableBytes : 0
            usedBytes = min(totalMemBytes, appMemory + wiredBytes + compressedBytes)
        }
        let freeBytes = totalMemBytes > usedBytes ? totalMemBytes - usedBytes : 0
        let usedPct = totalMemBytes > 0 ? (Double(usedBytes) / Double(totalMemBytes)) * 100.0 : 0.0

        var swap = xsw_usage()
        var swapSize = MemoryLayout<xsw_usage>.stride
        var swapUsed: UInt64 = 0
        var swapTotal: UInt64 = 0
        if sysctlbyname("vm.swapusage", &swap, &swapSize, nil, 0) == 0 {
            swapUsed = swap.xsu_used
            swapTotal = swap.xsu_total
        }

        var pressureLevel: Int32 = 1
        var pressureSize = MemoryLayout<Int32>.stride
        _ = sysctlbyname("kern.memorystatus_vm_pressure_level", &pressureLevel, &pressureSize, nil, 0)
        let pressure = pressureLevel >= 4 ? "critical" : pressureLevel >= 2 ? "warn" : "nominal"

        return [
            "usedBytes": Double(usedBytes),
            "totalBytes": Double(totalMemBytes),
            "activeBytes": Double(activeBytes),
            "wiredBytes": Double(wiredBytes),
            "compressedBytes": Double(compressedBytes),
            "freeBytes": Double(freeBytes),
            "swapUsedBytes": Double(swapUsed),
            "swapTotalBytes": Double(swapTotal),
            "usedPct": Self.round1(usedPct),
            "pressure": pressure,
        ]
    }

    private func readThermal() -> [String: Any] {
        let stateStr: String
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: stateStr = "nominal"
        case .fair: stateStr = "fair"
        case .serious: stateStr = "serious"
        case .critical: stateStr = "critical"
        @unknown default: stateStr = "nominal"
        }

        var readings: [(name: String, tempC: Double)] = []
        if let create = hidCreate, let setMatch = hidSetMatch, let copyServices = hidCopyServices,
           let copyEvent = hidCopyEvent, let getFloat = hidGetFloat, let copyProp = hidCopyProp,
           let client = create(kCFAllocatorDefault) {
            let match: [String: Any] = ["PrimaryUsagePage": 0xff00, "PrimaryUsage": 5]
            setMatch(client, match as CFDictionary)
            if let services = copyServices(client) as? [AnyObject] {
                for svc in services {
                    let rawName = (copyProp(svc, "Product" as CFString) as? String) ?? "Sensor"
                    if rawName.lowercased().contains("tcal") { continue }
                    if let ev = copyEvent(svc, 15, 0, 0) {
                        let temp = getFloat(ev, 15 << 16)
                        if temp.isFinite && temp > 5.0 && temp < 125.0 {
                            readings.append((rawName, temp))
                        }
                    }
                }
            }
        }

        let sorted = readings.sorted { $0.tempC > $1.tempC }
        let dieSensors = sorted.filter {
            let lower = $0.name.lowercased()
            return lower.contains("tdie") || lower.contains("soc") || lower.contains("cpu") || lower.contains("gpu")
        }
        let primary = dieSensors.isEmpty ? sorted : dieSensors
        let maxTemp = primary.first?.tempC ?? sorted.first?.tempC ?? 0.0
        let avgTemp = primary.isEmpty ? 0.0 : primary.reduce(0.0) { $0 + $1.tempC } / Double(primary.count)

        let sensorDicts: [[String: Any]] = sorted.prefix(16).map {
            ["name": $0.name, "tempC": Self.round1($0.tempC)]
        }
        let fanRpm = readSmcFanRpm()

        return [
            "maxTempC": Self.round1(maxTemp),
            "avgTempC": Self.round1(avgTemp),
            "thermalState": stateStr,
            "fanRpm": fanRpm,
            "sensors": sensorDicts,
        ]
    }

    private func readSmcFanRpm() -> Int {
        // AppleSMC kernel struct layout for kSMCHandleYPCEvent (selector 2)
        struct SMCKeyDataVers { var major: UInt8 = 0; var minor: UInt8 = 0; var build: UInt8 = 0; var reserved: UInt8 = 0; var release: UInt16 = 0 }
        struct SMCPLimitData { var version: UInt16 = 0; var length: UInt16 = 0; var cpuPLimit: UInt32 = 0; var gpuPLimit: UInt32 = 0; var memPLimit: UInt32 = 0 }
        struct SMCKeyInfoData { var dataSize: UInt32 = 0; var dataType: UInt32 = 0; var dataAttributes: UInt8 = 0 }
        typealias SMCBytes = (UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
                              UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8)
        struct SMCKeyData {
            var key: UInt32 = 0
            var vers = SMCKeyDataVers()
            var pLimitData = SMCPLimitData()
            var keyInfo = SMCKeyInfoData()
            var result: UInt8 = 0
            var status: UInt8 = 0
            var data8: UInt8 = 0
            var data32: UInt32 = 0
            var bytes: SMCBytes = (0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0)
        }

        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"))
        guard service != 0 else { return 0 }
        defer { IOObjectRelease(service) }
        var conn: io_connect_t = 0
        guard IOServiceOpen(service, mach_task_self_, 0, &conn) == KERN_SUCCESS else { return 0 }
        defer { IOServiceClose(conn) }

        func fourCC(_ s: String) -> UInt32 {
            s.utf8.prefix(4).reduce(0) { ($0 << 8) | UInt32($1) }
        }
        func readKey(_ key: String) -> (dataType: UInt32, dataSize: UInt32, bytes: [UInt8])? {
            var input = SMCKeyData()
            var output = SMCKeyData()
            input.key = fourCC(key)
            input.data8 = 9 // kSMCGetKeyInfo
            var outSize = MemoryLayout<SMCKeyData>.stride
            guard IOConnectCallStructMethod(conn, 2, &input, MemoryLayout<SMCKeyData>.stride, &output, &outSize) == KERN_SUCCESS else { return nil }
            let dataSize = output.keyInfo.dataSize
            let dataType = output.keyInfo.dataType
            guard dataSize > 0 && dataSize <= 32 else { return nil }

            input.keyInfo.dataSize = dataSize
            input.data8 = 5 // kSMCReadKey
            outSize = MemoryLayout<SMCKeyData>.stride
            guard IOConnectCallStructMethod(conn, 2, &input, MemoryLayout<SMCKeyData>.stride, &output, &outSize) == KERN_SUCCESS else { return nil }
            let raw = withUnsafeBytes(of: output.bytes) { Array($0.prefix(Int(dataSize))) }
            return (dataType, dataSize, raw)
        }

        guard let fanVal = readKey("F0Ac") else { return 0 }
        let fltType = fourCC("flt ")
        let fpe2Type = fourCC("fpe2")
        if fanVal.dataType == fltType && fanVal.bytes.count >= 4 {
            let bits = UInt32(fanVal.bytes[0]) | (UInt32(fanVal.bytes[1]) << 8) | (UInt32(fanVal.bytes[2]) << 16) | (UInt32(fanVal.bytes[3]) << 24)
            let val = Float(bitPattern: bits)
            return val.isFinite && val >= 0 && val < 20000 ? Int(val.rounded()) : 0
        } else if fanVal.dataType == fpe2Type && fanVal.bytes.count >= 2 {
            let raw = (Int(fanVal.bytes[0]) << 8) | Int(fanVal.bytes[1])
            return max(0, raw >> 2)
        }
        return 0
    }

    private func readGpu() -> [String: Any] {
        var devicePct = 0.0, rendererPct = 0.0, memBytes = 0.0
        var iter: io_iterator_t = 0
        if IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOAccelerator"), &iter) == KERN_SUCCESS {
            defer { IOObjectRelease(iter) }
            while case let svc = IOIteratorNext(iter), svc != 0 {
                defer { IOObjectRelease(svc) }
                var props: Unmanaged<CFMutableDictionary>?
                if IORegistryEntryCreateCFProperties(svc, &props, kCFAllocatorDefault, 0) == KERN_SUCCESS,
                   let dict = props?.takeRetainedValue() as? [String: Any],
                   let perf = dict["PerformanceStatistics"] as? [String: Any] {
                    if let d = (perf["Device Utilization %"] as? NSNumber)?.doubleValue { devicePct = max(devicePct, d) }
                    if let r = (perf["Renderer Utilization %"] as? NSNumber)?.doubleValue { rendererPct = max(rendererPct, r) }
                    if let m = (perf["In use system memory"] as? NSNumber)?.doubleValue { memBytes = max(memBytes, m) }
                }
            }
        }
        return [
            "devicePct": Self.round1(devicePct),
            "rendererPct": Self.round1(rendererPct),
            "memoryUsedBytes": memBytes,
        ]
    }

    private func readDisks() -> [[String: Any]] {
        let keys: [URLResourceKey] = [
            .volumeNameKey, .volumeTotalCapacityKey,
            .volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey,
            .volumeIsInternalKey, .volumeIsReadOnlyKey,
        ]
        guard let urls = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: keys, options: [.skipHiddenVolumes]) else {
            return []
        }
        var results: [[String: Any]] = []
        var seenMounts = Set<String>()
        for url in urls {
            let path = url.path
            if seenMounts.contains(path) { continue }
            if path.hasPrefix("/System/Volumes/") || path.hasPrefix("/private/") { continue }
            guard let vals = try? url.resourceValues(forKeys: Set(keys)),
                  let total = vals.volumeTotalCapacity, total > 1_000_000_000 else { continue }
            if vals.volumeIsReadOnly == true && path != "/" { continue }
            seenMounts.insert(path)
            let free: Int64 = vals.volumeAvailableCapacityForImportantUsage
                ?? vals.volumeAvailableCapacity.map(Int64.init)
                ?? 0
            let total64 = Int64(total)
            let used64 = max(0, total64 - free)
            let usedPct = total64 > 0 ? Double(used64) / Double(total64) * 100.0 : 0.0
            let isInternal = vals.volumeIsInternal ?? (path == "/")
            let name = vals.volumeName ?? (path == "/" ? "Macintosh HD" : url.lastPathComponent)
            results.append([
                "mount": path,
                "name": name,
                "usedBytes": Double(used64),
                "totalBytes": Double(total64),
                "freeBytes": Double(max(0, free)),
                "usedPct": Self.round1(usedPct),
                "external": !isInternal,
            ])
        }
        return results.sorted { a, b in
            let aMount = a["mount"] as? String ?? ""
            let bMount = b["mount"] as? String ?? ""
            if aMount == "/" { return true }
            if bMount == "/" { return false }
            return aMount < bMount
        }
    }

    private func readNetwork() -> [String: Any] {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        var totalRx: UInt64 = 0, totalTx: UInt64 = 0
        var primaryIf = "en0"
        if getifaddrs(&ifaddr) == 0, let first = ifaddr {
            defer { freeifaddrs(first) }
            var ptr: UnsafeMutablePointer<ifaddrs>? = first
            while let cur = ptr {
                defer { ptr = cur.pointee.ifa_next }
                guard let namePtr = cur.pointee.ifa_name, let addr = cur.pointee.ifa_addr else { continue }
                if addr.pointee.sa_family != UInt8(AF_LINK) { continue }
                let flags = Int32(cur.pointee.ifa_flags)
                if (flags & IFF_UP) == 0 || (flags & IFF_RUNNING) == 0 || (flags & IFF_LOOPBACK) != 0 { continue }
                let name = String(cString: namePtr)
                if !name.hasPrefix("en") { continue }
                if let data = cur.pointee.ifa_data?.assumingMemoryBound(to: if_data.self) {
                    let ib = UInt64(data.pointee.ifi_ibytes)
                    let ob = UInt64(data.pointee.ifi_obytes)
                    if ib + ob > 0 { primaryIf = name }
                    totalRx += ib
                    totalTx += ob
                }
            }
        }
        let now = Date().timeIntervalSince1970
        var rxRate = 0.0, txRate = 0.0
        if let prev = prevNetBytes {
            let dt = max(0.2, now - prev.at)
            if totalRx >= prev.rx { rxRate = Double(totalRx - prev.rx) / dt }
            if totalTx >= prev.tx { txRate = Double(totalTx - prev.tx) / dt }
        }
        prevNetBytes = (totalRx, totalTx, now)
        return [
            "rxBytesPerSec": rxRate.rounded(),
            "txBytesPerSec": txRate.rounded(),
            "interfaceName": primaryIf,
        ]
    }

    private func readBattery() -> [String: Any] {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let list = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] else {
            return ["present": false, "pct": 0, "charging": false, "pluggedIn": true]
        }
        for ps in list {
            if let desc = IOPSGetPowerSourceDescription(info, ps)?.takeUnretainedValue() as? [String: Any],
               (desc[kIOPSTypeKey as String] as? String) == (kIOPSInternalBatteryType as String) {
                let current = (desc[kIOPSCurrentCapacityKey as String] as? Int) ?? 0
                let maxCap = (desc[kIOPSMaxCapacityKey as String] as? Int) ?? 100
                let pct = maxCap > 0 ? Int((Double(current) / Double(maxCap) * 100.0).rounded()) : current
                let charging = (desc[kIOPSIsChargingKey as String] as? Bool) ?? false
                let source = (desc[kIOPSPowerSourceStateKey as String] as? String) ?? ""
                return [
                    "present": true,
                    "pct": min(100, max(0, pct)),
                    "charging": charging,
                    "pluggedIn": source == (kIOPSACPowerValue as String),
                ]
            }
        }
        return ["present": false, "pct": 0, "charging": false, "pluggedIn": true]
    }

    private func readTopProcesses() -> [[String: Any]] {
        let count = proc_listallpids(nil, 0)
        guard count > 0 else { return [] }
        var pids = [Int32](repeating: 0, count: Int(count) + 64)
        let bytes = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<Int32>.stride))
        guard bytes > 0 else { return [] }
        let actualCount = Int(bytes) / MemoryLayout<Int32>.stride

        let now = Date().timeIntervalSince1970
        let dt = prevProcAt.map { max(0.2, now - $0) }
        var nextCpu: [Int32: UInt64] = [:]
        var rows: [(pid: Int32, name: String, cpuPct: Double, memBytes: UInt64)] = []

        for i in 0..<actualCount {
            let pid = pids[i]
            if pid <= 0 { continue }
            var info = proc_taskallinfo()
            let size = Int32(MemoryLayout<proc_taskallinfo>.stride)
            guard proc_pidinfo(pid, PROC_PIDTASKALLINFO, 0, &info, size) == size else { continue }
            let cpuTime = info.ptinfo.pti_total_user + info.ptinfo.pti_total_system
            nextCpu[pid] = cpuTime

            var cpuPct = 0.0
            if let dt, let prev = prevProcCpu[pid], cpuTime >= prev {
                let deltaNs = Double(cpuTime - prev) * Double(timebaseNumer) / Double(timebaseDenom)
                cpuPct = min(Double(cpuCores) * 100.0, (deltaNs / 1e9) / dt * 100.0)
            }
            let mem = info.ptinfo.pti_resident_size
            if cpuPct < 0.2 && mem < 64 * 1024 * 1024 { continue }

            let name = withUnsafePointer(to: info.pbsd.pbi_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXCOMLEN) * 2) { String(cString: $0) }
            }
            if !name.isEmpty {
                rows.append((pid, name, cpuPct, mem))
            }
        }
        prevProcCpu = nextCpu
        prevProcAt = now

        return rows
            .sorted { a, b in
                if abs(a.cpuPct - b.cpuPct) > 0.5 { return a.cpuPct > b.cpuPct }
                return a.memBytes > b.memBytes
            }
            .prefix(8)
            .map {
                [
                    "pid": Int($0.pid),
                    "name": $0.name,
                    "cpuPct": Self.round1($0.cpuPct),
                    "memoryBytes": Double($0.memBytes),
                ]
            }
    }

    private static func round1(_ v: Double) -> Double { (v * 10).rounded() / 10 }
    private static func round2(_ v: Double) -> Double { (v * 100).rounded() / 100 }
}
#endif
