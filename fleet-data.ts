export interface ThermalSensorView {
  name: string;
  tempC: number;
  tempText: string;
  fillPct: number;
  tone: string;
}

export interface DiskVolumeView {
  mount: string;
  name: string;
  usedText: string;
  freeText: string;
  usedPct: number;
  usedPctText: string;
  external: boolean;
  tone: string;
}

export interface ProcessRowView {
  pid: number;
  name: string;
  cpuPct: number;
  cpuText: string;
  memText: string;
}

export interface MachineView {
  id: string;
  name: string;
  shortName: string;
  hostname: string;
  dnsName: string;
  tailscaleIp: string;
  os: string;
  icon: string;
  isLocal: boolean;
  online: boolean;
  agentReachable: boolean;
  linkType: string;
  linkBadge: string;
  subtitle: string;
  uptimeText: string;
  chip: string;
  cpuPct: number;
  cpuText: string;
  cpuDetail: string;
  cpuTone: string;
  cpuSparkPath: string;
  memPct: number;
  memText: string;
  memDetail: string;
  memPressure: string;
  memTone: string;
  memSparkPath: string;
  tempC: number;
  tempText: string;
  thermalState: string;
  thermalDetail: string;
  thermalTone: string;
  fanText: string;
  gpuPct: number;
  gpuText: string;
  gpuDetail: string;
  gpuTone: string;
  diskSummaryPct: number;
  diskSummaryText: string;
  netText: string;
  batteryPresent: boolean;
  batteryPct: number;
  batteryText: string;
  batteryIcon: string;
  tabMeterPct: number;
  tabMeterTone: string;
  statusLabel: string;
  statusIcon: string;
  error: string;
  sensors: ThermalSensorView[];
  disks: DiskVolumeView[];
  processes: ProcessRowView[];
}

export interface FleetResponseView {
  tailscaleAvailable: boolean;
  tailnetName: string;
  magicDnsSuffix: string;
  tailscaleError: string;
  serverListening: boolean;
  serverPort: number;
  serverError: string;
  localId: string;
  localEndpointUrl: string;
  onlineCount: number;
  reachableCount: number;
  totalCount: number;
  avgCpuText: string;
  avgCpuTone: string;
  avgMemText: string;
  avgMemTone: string;
  peakTempText: string;
  peakTempTone: string;
  statusBarCpuTemp: string;
  statusBarRamTemp: string;
  statusBarFleetMax: string;
  fleetSummaryBadge: string;
  machines: MachineView[];
}

type RawRecord = Record<string, unknown>;

const asNum = (v: unknown, fallback = 0): number => {
  const n = typeof v === 'number' ? v : Number(v);
  return Number.isFinite(n) ? n : fallback;
};

const asStr = (v: unknown, fallback = ''): string => (typeof v === 'string' ? v : fallback);
const asBool = (v: unknown, fallback = false): boolean => (typeof v === 'boolean' ? v : fallback);
const asObj = (v: unknown): RawRecord => (v && typeof v === 'object' && !Array.isArray(v) ? (v as RawRecord) : {});
const asArr = (v: unknown): RawRecord[] => (Array.isArray(v) ? v.map(asObj) : []);

function clampPct(v: number): number {
  return Math.max(0, Math.min(100, Math.round(v * 10) / 10));
}

function usageTone(pct: number): string {
  if (pct >= 85) return 'hot';
  if (pct >= 65) return 'warn';
  return 'ok';
}

function tempTone(tempC: number, thermalState: string): string {
  if (thermalState === 'critical' || thermalState === 'serious' || tempC >= 85) return 'hot';
  if (thermalState === 'fair' || tempC >= 70) return 'warn';
  return 'ok';
}

function formatBytesGiB(bytes: number): string {
  const gib = bytes / (1024 * 1024 * 1024);
  if (gib >= 100) return `${Math.round(gib)} GB`;
  return `${gib.toFixed(1)} GB`;
}

function formatDiskBytes(bytes: number): string {
  const tb = bytes / 1_000_000_000_000;
  if (tb >= 1) return `${tb.toFixed(2)} TB`;
  const gb = bytes / 1_000_000_000;
  return `${Math.round(gb)} GB`;
}

function formatRate(bytesPerSec: number): string {
  if (bytesPerSec >= 1_000_000) return `${(bytesPerSec / 1_000_000).toFixed(1)} MB/s`;
  if (bytesPerSec >= 1_000) return `${Math.round(bytesPerSec / 1_000)} KB/s`;
  return `${Math.round(bytesPerSec)} B/s`;
}

function formatUptime(sec: number): string {
  if (sec <= 0) return '';
  const days = Math.floor(sec / 86400);
  const hours = Math.floor((sec % 86400) / 3600);
  const mins = Math.floor((sec % 3600) / 60);
  if (days > 0) return `up ${days}d ${hours}h`;
  if (hours > 0) return `up ${hours}h ${mins}m`;
  return `up ${mins}m`;
}

function formatTemp(tempC: number, units: string): string {
  if (tempC <= 0) return '—';
  if (units === 'F') {
    const f = (tempC * 9) / 5 + 32;
    return `${f.toFixed(0)}°F`;
  }
  return `${tempC.toFixed(1)}°C`;
}

function formatShortTemp(tempC: number, units: string): string {
  if (tempC <= 0) return '--°';
  if (units === 'F') return `${Math.round((tempC * 9) / 5 + 32)}°F`;
  return `${Math.round(tempC)}°C`;
}

function pickMachineIcon(name: string, os: string): string {
  const lower = name.toLowerCase();
  const osLower = os.toLowerCase();
  if (lower.includes('macbook') || lower.includes('mbp') || lower.includes('air')) return 'symbol:sf/laptopcomputer';
  if (lower.includes('mini')) return 'symbol:sf/macmini';
  if (lower.includes('studio')) return 'symbol:sf/macstudio';
  if (osLower === 'linux' || lower.includes('server')) return 'symbol:sf/server.rack';
  if (osLower === 'windows' || lower.includes('desktop')) return 'symbol:sf/desktopcomputer';
  return 'symbol:sf/desktopcomputer';
}

function buildSparklinePath(values: number[], width = 64, height = 18): string {
  if (values.length < 2) {
    const y = Math.round(height - ((values[0] ?? 0) / 100) * (height - 4) - 2);
    return `M 0 ${y} L ${width} ${y}`;
  }
  const step = width / (values.length - 1);
  return values
    .map((raw, i) => {
      const clamped = Math.max(0, Math.min(100, raw));
      const x = Math.round(i * step * 10) / 10;
      const y = Math.round((height - 2 - (clamped / 100) * (height - 4)) * 10) / 10;
      return `${i === 0 ? 'M' : 'L'} ${x} ${y}`;
    })
    .join(' ');
}

function normalizeMachine(raw: RawRecord, units: string): MachineView {
  const name = asStr(raw.name, 'Mac');
  const shortName = asStr(raw.shortName, name.slice(0, 8));
  const os = asStr(raw.os, 'macOS');
  const isLocal = asBool(raw.isLocal);
  const online = asBool(raw.online);
  const agentReachable = asBool(raw.agentReachable);
  const linkType = asStr(raw.linkType, isLocal ? 'local' : online ? 'direct' : 'offline');
  const relayRegion = asStr(raw.relayRegion);
  const latencyMs = Math.round(asNum(raw.latencyMs));

  const cpuObj = asObj(raw.cpu);
  const cpuPct = clampPct(asNum(cpuObj.totalPct));
  const load1 = asNum(cpuObj.load1);
  const load5 = asNum(cpuObj.load5);
  const cpuCores = Math.round(asNum(raw.cpuCores));

  const memObj = asObj(raw.memory);
  const memTotal = asNum(memObj.totalBytes, asNum(raw.memoryTotalBytes));
  const memUsed = asNum(memObj.usedBytes);
  const memCompressed = asNum(memObj.compressedBytes);
  const swapUsed = asNum(memObj.swapUsedBytes);
  const memPct = clampPct(asNum(memObj.usedPct));
  const memPressure = asStr(memObj.pressure, 'nominal');

  const thermObj = asObj(raw.thermal);
  const maxTempC = Math.round(asNum(thermObj.maxTempC) * 10) / 10;
  const avgTempC = Math.round(asNum(thermObj.avgTempC) * 10) / 10;
  const thermalState = asStr(thermObj.thermalState, 'nominal');
  const fanRpm = Math.round(asNum(thermObj.fanRpm));

  const gpuObj = asObj(raw.gpu);
  const gpuPct = clampPct(asNum(gpuObj.devicePct));
  const gpuMem = asNum(gpuObj.memoryUsedBytes);

  const netObj = asObj(raw.network);
  const rx = asNum(netObj.rxBytesPerSec);
  const tx = asNum(netObj.txBytesPerSec);

  const batObj = asObj(raw.battery);
  const batteryPresent = asBool(batObj.present);
  const batteryPct = Math.round(asNum(batObj.pct));
  const batteryCharging = asBool(batObj.charging);
  const batteryPlugged = asBool(batObj.pluggedIn);

  const historyArr = asArr(raw.history);
  const cpuHist = historyArr.map((p) => asNum(p.cpuPct));
  const memHist = historyArr.map((p) => asNum(p.memPct));

  const sensors: ThermalSensorView[] = asArr(thermObj.sensors).map((s) => {
    const t = Math.round(asNum(s.tempC) * 10) / 10;
    return {
      name: asStr(s.name, 'Sensor'),
      tempC: t,
      tempText: formatTemp(t, units),
      fillPct: clampPct(((t - 25) / 75) * 100),
      tone: tempTone(t, 'nominal'),
    };
  });

  const disks: DiskVolumeView[] = asArr(raw.disks).map((d) => {
    const used = asNum(d.usedBytes);
    const total = asNum(d.totalBytes);
    const free = asNum(d.freeBytes);
    const pct = clampPct(asNum(d.usedPct));
    return {
      mount: asStr(d.mount, '/'),
      name: asStr(d.name, 'Disk'),
      usedText: `${formatDiskBytes(used)} / ${formatDiskBytes(total)}`,
      freeText: `${formatDiskBytes(free)} free`,
      usedPct: pct,
      usedPctText: `${Math.round(pct)}%`,
      external: asBool(d.external),
      tone: usageTone(pct),
    };
  });

  const processes: ProcessRowView[] = asArr(raw.topProcesses).map((p) => {
    const c = Math.round(asNum(p.cpuPct) * 10) / 10;
    const m = asNum(p.memoryBytes);
    const mb = m / (1024 * 1024);
    const memText = mb >= 1024 ? `${(mb / 1024).toFixed(2)} GB` : `${Math.round(mb)} MB`;
    return {
      pid: Math.round(asNum(p.pid)),
      name: asStr(p.name, 'process'),
      cpuPct: c,
      cpuText: `${c.toFixed(1)}%`,
      memText,
    };
  });

  const chip = asStr(raw.chip, os);
  const uptimeText = formatUptime(asNum(raw.uptimeSec));
  const ramGb = memTotal > 0 ? `${Math.round(memTotal / (1024 * 1024 * 1024))} GB` : '';
  const subtitleParts = agentReachable
    ? [chip, cpuCores > 0 ? `${cpuCores}c` : '', ramGb, uptimeText].filter(Boolean)
    : [os, online ? 'Tailscale online' : 'Offline'].filter(Boolean);

  let linkBadge = 'Offline';
  if (isLocal) linkBadge = 'This Mac';
  else if (!online) linkBadge = 'Offline';
  else if (!agentReachable) linkBadge = 'No agent';
  else if (linkType === 'direct') linkBadge = latencyMs > 0 ? `Direct · ${latencyMs}ms` : 'Direct';
  else linkBadge = relayRegion ? `Relay (${relayRegion}) · ${latencyMs}ms` : `Relay · ${latencyMs}ms`;

  const primaryDisk = disks[0];
  const extDisk = disks.find((d) => d.external);
  const diskSummaryPct = extDisk ? Math.max(primaryDisk?.usedPct ?? 0, extDisk.usedPct) : (primaryDisk?.usedPct ?? 0);
  const primaryLabel = primaryDisk?.name === 'Macintosh HD' ? 'HD' : (primaryDisk?.name ?? 'Disk');
  const diskSummaryText = primaryDisk
    ? extDisk
      ? `${primaryLabel} ${primaryDisk.usedPctText} · ${extDisk.name} ${extDisk.usedPctText}`
      : `${primaryLabel} ${primaryDisk.usedPctText} · ${primaryDisk.freeText}`
    : '—';

  const peakLoad = agentReachable ? Math.max(cpuPct, memPct, maxTempC > 0 ? clampPct((maxTempC / 100) * 100) : 0) : 0;
  const tabMeterTone = !online
    ? 'muted'
    : !agentReachable
      ? 'muted'
      : maxTempC >= 82 || memPct >= 85 || cpuPct >= 85
        ? 'hot'
        : maxTempC >= 68 || memPct >= 70 || cpuPct >= 65
          ? 'warn'
          : 'ok';

  const memExtra = swapUsed > 64 * 1024 * 1024
    ? `swap ${formatBytesGiB(swapUsed)}`
    : `comp ${formatBytesGiB(memCompressed)}`;

  const thermalDetail = fanRpm > 0
    ? `${thermalState} · avg ${formatTemp(avgTempC, units)} · ${fanRpm} RPM`
    : `${thermalState} · avg ${formatTemp(avgTempC, units)}`;

  const batText = batteryPresent
    ? `${batteryPct}%${batteryCharging ? ' charging' : batteryPlugged ? ' AC' : ''}`
    : '';
  const batIcon = batteryCharging
    ? 'symbol:sf/battery.100.bolt'
    : batteryPct >= 75
      ? 'symbol:sf/battery.100'
      : batteryPct >= 40
        ? 'symbol:sf/battery.50'
        : 'symbol:sf/battery.25';

  let statusLabel = 'Healthy';
  let statusIcon = 'symbol:sf/checkmark.circle.fill';
  if (!online) {
    statusLabel = 'Offline';
    statusIcon = 'symbol:sf/minus.circle';
  } else if (!agentReachable) {
    statusLabel = 'No agent';
    statusIcon = 'symbol:sf/exclamationmark.circle.fill';
  } else if (maxTempC >= 82 || thermalState === 'serious' || thermalState === 'critical') {
    statusLabel = 'Hot';
    statusIcon = 'symbol:sf/flame.fill';
  } else if (memPressure === 'critical' || memPressure === 'warn' || memPct >= 85) {
    statusLabel = 'High RAM';
    statusIcon = 'symbol:sf/exclamationmark.triangle.fill';
  } else if (cpuPct >= 75 || maxTempC >= 68 || memPct >= 70) {
    statusLabel = 'Busy';
    statusIcon = 'symbol:sf/bolt.fill';
  }

  return {
    id: asStr(raw.id, 'local'),
    name,
    shortName,
    hostname: asStr(raw.hostname, name),
    dnsName: asStr(raw.dnsName),
    tailscaleIp: asStr(raw.tailscaleIp),
    os,
    icon: pickMachineIcon(name, os),
    isLocal,
    online,
    agentReachable,
    linkType,
    linkBadge,
    subtitle: subtitleParts.join(' · '),
    uptimeText,
    chip,
    cpuPct,
    cpuText: `${Math.round(cpuPct)}%`,
    cpuDetail: `load ${load1.toFixed(2)} / ${load5.toFixed(2)}`,
    cpuTone: usageTone(cpuPct),
    cpuSparkPath: buildSparklinePath(cpuHist),
    memPct,
    memText: `${Math.round(memPct)}%`,
    memDetail: memTotal > 0 ? `${formatBytesGiB(memUsed)} / ${formatBytesGiB(memTotal)} · ${memExtra}` : '—',
    memPressure,
    memTone: memPressure === 'critical' ? 'hot' : memPressure === 'warn' ? 'warn' : usageTone(memPct),
    memSparkPath: buildSparklinePath(memHist),
    tempC: maxTempC,
    tempText: formatTemp(maxTempC, units),
    thermalState,
    thermalDetail,
    thermalTone: tempTone(maxTempC, thermalState),
    fanText: fanRpm > 0 ? `${fanRpm} RPM` : 'Silent / Passive',
    gpuPct,
    gpuText: `${Math.round(gpuPct)}%`,
    gpuDetail: gpuMem > 0 ? `VRAM ${formatBytesGiB(gpuMem)}` : 'Idle',
    gpuTone: usageTone(gpuPct),
    diskSummaryPct,
    diskSummaryText,
    netText: `↓ ${formatRate(rx)}  ↑ ${formatRate(tx)}`,
    batteryPresent,
    batteryPct,
    batteryText: batText,
    batteryIcon: batIcon,
    tabMeterPct: agentReachable ? Math.max(8, peakLoad) : 0,
    tabMeterTone,
    statusLabel,
    statusIcon,
    error: asStr(raw.error),
    sensors,
    disks,
    processes,
  };
}

export function normalizeFleetResponse(raw: RawRecord, units: string): FleetResponseView {
  const machines = asArr(raw.machines).map((m) => normalizeMachine(m, units));
  const local = machines.find((m) => m.isLocal) ?? machines[0];
  const reachable = machines.filter((m) => m.agentReachable);

  const avgCpu = reachable.length > 0
    ? reachable.reduce((sum, m) => sum + m.cpuPct, 0) / reachable.length
    : 0;
  const avgMem = reachable.length > 0
    ? reachable.reduce((sum, m) => sum + m.memPct, 0) / reachable.length
    : 0;
  const maxRam = reachable.reduce((acc, m) => Math.max(acc, m.memPct), 0);
  const maxTemp = reachable.reduce((acc, m) => Math.max(acc, m.tempC), 0);
  const avgTemp = reachable.length > 0
    ? reachable.reduce((sum, m) => sum + m.tempC, 0) / reachable.length
    : 0;

  const serverPort = Math.round(asNum(raw.serverPort, 9472));
  const localHost = local?.tailscaleIp || '127.0.0.1';
  const localEndpointUrl = `http://${localHost}:${serverPort}/v1/metrics`;

  const statusBarCpuTemp = local
    ? `${Math.round(local.cpuPct)}% · ${formatShortTemp(local.tempC, units)}`
    : 'FleetBar';
  const statusBarRamTemp = local
    ? `RAM ${Math.round(local.memPct)}% · ${formatShortTemp(local.tempC, units)}`
    : 'FleetBar';
  const statusBarFleetMax = reachable.length > 0
    ? `${Math.round(maxRam)}% · ${formatShortTemp(maxTemp, units)}`
    : 'FleetBar';

  const onlineCount = Math.round(asNum(raw.onlineCount, machines.filter((m) => m.online).length));
  const reachableCount = Math.round(asNum(raw.reachableCount, reachable.length));
  const fleetSummaryBadge = reachableCount > 0
    ? `${reachableCount} live · avg ${formatShortTemp(avgTemp, units)}`
    : `${onlineCount} online`;

  return {
    tailscaleAvailable: asBool(raw.tailscaleAvailable, true),
    tailnetName: asStr(raw.tailnetName),
    magicDnsSuffix: asStr(raw.magicDnsSuffix),
    tailscaleError: asStr(raw.tailscaleError),
    serverListening: asBool(raw.serverListening, false),
    serverPort,
    serverError: asStr(raw.serverError),
    localId: asStr(raw.localId, local?.id ?? 'local'),
    localEndpointUrl,
    onlineCount,
    reachableCount,
    totalCount: Math.round(asNum(raw.totalCount, machines.length)),
    avgCpuText: reachableCount > 0 ? `${Math.round(avgCpu)}%` : '—',
    avgCpuTone: reachableCount > 0 ? usageTone(avgCpu) : 'muted',
    avgMemText: reachableCount > 0 ? `${Math.round(avgMem)}%` : '—',
    avgMemTone: reachableCount > 0 ? usageTone(avgMem) : 'muted',
    peakTempText: maxTemp > 0 ? formatTemp(maxTemp, units) : '—',
    peakTempTone: maxTemp > 0 ? tempTone(maxTemp, 'nominal') : 'muted',
    statusBarCpuTemp,
    statusBarRamTemp,
    statusBarFleetMax,
    fleetSummaryBadge,
    machines,
  };
}

export function webPreviewFallback(port: number, includeOffline: boolean): RawRecord {
  const mini2: RawRecord = {
    id: 'node-mini2',
    name: 'Mac Mini #2',
    shortName: 'Mini #2',
    hostname: "Nate's Mac Mini #2",
    dnsName: 'mac-mini-2.example.ts.net',
    tailscaleIp: '100.64.0.10',
    os: 'macOS',
    isLocal: true,
    online: true,
    agentReachable: true,
    linkType: 'local',
    relayRegion: '',
    latencyMs: 0,
    chip: 'Apple M5 Pro',
    cpuCores: 15,
    memoryTotalBytes: 25_769_803_776,
    uptimeSec: 273_600,
    cpu: { totalPct: 28.4, load1: 2.45, load5: 2.18 },
    memory: { usedBytes: 18_253_611_008, totalBytes: 25_769_803_776, compressedBytes: 5_033_611_008, swapUsedBytes: 536_870_912, usedPct: 70.8, pressure: 'nominal' },
    thermal: {
      maxTempC: 60.9,
      avgTempC: 56.2,
      thermalState: 'nominal',
      fanRpm: 1700,
      sensors: [
        { name: 'PMU tdie1', tempC: 60.9 },
        { name: 'PMU tdie8', tempC: 59.5 },
        { name: 'PMU tdie10', tempC: 55.6 },
        { name: 'PMU tdie14', tempC: 55.2 },
      ],
    },
    gpu: { devicePct: 24.0, rendererPct: 23.0, memoryUsedBytes: 1_240_000_000 },
    disks: [
      { mount: '/', name: 'Macintosh HD', usedBytes: 312_000_000_000, totalBytes: 500_000_000_000, freeBytes: 188_000_000_000, usedPct: 62.4, external: false },
      { mount: '/Volumes/ExternalSSD', name: 'ExternalSSD', usedBytes: 1_660_000_000_000, totalBytes: 2_000_000_000_000, freeBytes: 340_000_000_000, usedPct: 83.0, external: true },
    ],
    network: { rxBytesPerSec: 14_200_000, txBytesPerSec: 3_450_000 },
    battery: { present: false, pct: 0, charging: false, pluggedIn: true },
    topProcesses: [
      { pid: 4120, name: 'rustc', cpuPct: 112.4, memoryBytes: 2_450_000_000 },
      { pid: 1842, name: 'swift-frontend', cpuPct: 48.2, memoryBytes: 1_890_000_000 },
      { pid: 904, name: 'Simulator', cpuPct: 18.6, memoryBytes: 3_120_000_000 },
    ],
    history: [
      { cpuPct: 18, memPct: 66, tempC: 53 },
      { cpuPct: 22, memPct: 67.5, tempC: 54.5 },
      { cpuPct: 31, memPct: 69, tempC: 57.2 },
      { cpuPct: 42, memPct: 70.1, tempC: 62.1 },
      { cpuPct: 35, memPct: 70.4, tempC: 61.4 },
      { cpuPct: 28.4, memPct: 70.8, tempC: 60.9 },
    ],
    error: '',
  };

  const mbp: RawRecord = {
    id: 'node-mbp',
    name: 'MacBook Pro',
    shortName: 'MBP',
    hostname: 'macbook-pro',
    dnsName: 'macbook-pro.example.ts.net',
    tailscaleIp: '100.64.0.11',
    os: 'macOS',
    isLocal: false,
    online: true,
    agentReachable: true,
    linkType: 'direct',
    relayRegion: '',
    latencyMs: 2,
    chip: 'Apple M5 Max',
    cpuCores: 18,
    memoryTotalBytes: 51_539_607_552,
    uptimeSec: 518_400,
    cpu: { totalPct: 16.2, load1: 1.62, load5: 1.84 },
    memory: { usedBytes: 28_950_000_000, totalBytes: 51_539_607_552, compressedBytes: 6_850_000_000, swapUsedBytes: 0, usedPct: 56.2, pressure: 'nominal' },
    thermal: {
      maxTempC: 52.3,
      avgTempC: 49.1,
      thermalState: 'nominal',
      fanRpm: 0,
      sensors: [
        { name: 'PMU tdie1', tempC: 52.3 },
        { name: 'PMU tdie4', tempC: 50.8 },
      ],
    },
    gpu: { devicePct: 11.0, rendererPct: 9.0, memoryUsedBytes: 890_000_000 },
    disks: [
      { mount: '/', name: 'Macintosh HD', usedBytes: 612_000_000_000, totalBytes: 1_000_000_000_000, freeBytes: 388_000_000_000, usedPct: 61.2, external: false },
    ],
    network: { rxBytesPerSec: 4_100_000, txBytesPerSec: 1_200_000 },
    battery: { present: true, pct: 88, charging: true, pluggedIn: true },
    topProcesses: [
      { pid: 712, name: 'T3 Code', cpuPct: 14.8, memoryBytes: 1_620_000_000 },
      { pid: 391, name: 'WindowServer', cpuPct: 8.2, memoryBytes: 740_000_000 },
    ],
    history: [
      { cpuPct: 14, memPct: 54, tempC: 48 },
      { cpuPct: 19, memPct: 55.1, tempC: 50.2 },
      { cpuPct: 15, memPct: 55.8, tempC: 51 },
      { cpuPct: 16.2, memPct: 56.2, tempC: 52.3 },
    ],
    error: '',
  };

  const mini1: RawRecord = {
    id: 'node-mini1',
    name: 'Mac Mini #1',
    shortName: 'Mini #1',
    hostname: 'mac-mini-1',
    dnsName: 'mac-mini-1.example.ts.net',
    tailscaleIp: '100.64.0.12',
    os: 'macOS',
    isLocal: false,
    online: true,
    agentReachable: true,
    linkType: 'direct',
    relayRegion: '',
    latencyMs: 3,
    chip: 'Apple M4 Pro',
    cpuCores: 12,
    memoryTotalBytes: 25_769_803_776,
    uptimeSec: 842_100,
    cpu: { totalPct: 78.6, load1: 7.42, load5: 6.18 },
    memory: { usedBytes: 22_419_729_285, totalBytes: 25_769_803_776, compressedBytes: 6_899_729_285, swapUsedBytes: 1_932_735_283, usedPct: 87.0, pressure: 'warn' },
    thermal: {
      maxTempC: 84.2,
      avgTempC: 78.9,
      thermalState: 'fair',
      fanRpm: 3420,
      sensors: [
        { name: 'PMU tdie1', tempC: 84.2 },
        { name: 'PMU tdie2', tempC: 82.6 },
      ],
    },
    gpu: { devicePct: 41.0, rendererPct: 38.0, memoryUsedBytes: 2_100_000_000 },
    disks: [
      { mount: '/', name: 'Macintosh HD', usedBytes: 388_000_000_000, totalBytes: 500_000_000_000, freeBytes: 112_000_000_000, usedPct: 77.6, external: false },
      { mount: '/Volumes/ExternalSSD', name: 'ExternalSSD', usedBytes: 1_420_000_000_000, totalBytes: 2_000_000_000_000, freeBytes: 580_000_000_000, usedPct: 71.0, external: true },
    ],
    network: { rxBytesPerSec: 28_900_000, txBytesPerSec: 8_200_000 },
    battery: { present: false, pct: 0, charging: false, pluggedIn: true },
    topProcesses: [
      { pid: 9102, name: 'cargo', cpuPct: 240.5, memoryBytes: 4_200_000_000 },
      { pid: 8841, name: 'xcodebuild', cpuPct: 165.0, memoryBytes: 3_480_000_000 },
    ],
    history: [
      { cpuPct: 52, memPct: 80, tempC: 71 },
      { cpuPct: 64, memPct: 83, tempC: 76.5 },
      { cpuPct: 72, memPct: 85.2, tempC: 81 },
      { cpuPct: 78.6, memPct: 87, tempC: 84.2 },
    ],
    error: '',
  };

  const server: RawRecord = {
    id: 'node-linux',
    name: 'linux-server',
    shortName: 'Server',
    hostname: 'linux-server',
    dnsName: 'linux-server.example.ts.net',
    tailscaleIp: '100.64.0.20',
    os: 'linux',
    isLocal: false,
    online: false,
    agentReachable: false,
    linkType: 'offline',
    relayRegion: '',
    latencyMs: 0,
    chip: 'linux',
    cpuCores: 0,
    memoryTotalBytes: 0,
    uptimeSec: 0,
    cpu: {},
    memory: {},
    thermal: { sensors: [] },
    gpu: {},
    disks: [],
    network: {},
    battery: { present: false },
    topProcesses: [],
    history: [],
    error: '',
  };

  const machines = includeOffline ? [mini2, mbp, mini1, server] : [mini2, mbp, mini1];
  return {
    tailscaleAvailable: true,
    tailnetName: 'schroedernathan.github',
    magicDnsSuffix: 'example.ts.net',
    tailscaleError: '',
    serverListening: true,
    serverPort: port,
    serverError: '',
    localId: 'node-mini2',
    onlineCount: 3,
    reachableCount: 3,
    totalCount: machines.length,
    machines,
  };
}
