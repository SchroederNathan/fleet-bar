import type { Answer, Result, Sources } from './app.contract.d.ts';
import { normalizeFleetResponse, webPreviewFallback } from './fleet-data.ts';

export const grants = 'device.login-item';

const asRecord = (v: unknown): Record<string, unknown> =>
  v && typeof v === 'object' && !Array.isArray(v) ? (v as Record<string, unknown>) : {};

const sources: Sources = {
  loadFleet: async ([port, token, units, includeOffline, forceRefresh], _store, _storage, native): Promise<Result<'loadFleet'>> => {
    const cleanPort = Number.isFinite(port) && port >= 1024 && port <= 65535 ? Math.round(port) : 9472;
    if (native?.available) {
      const raw = await native.later({
        op: forceRefresh ? 'refreshFleet' : 'pollFleet',
        port: cleanPort,
        token,
        includeOffline,
      });
      return normalizeFleetResponse(asRecord(raw), units);
    }
    return normalizeFleetResponse(webPreviewFallback(cleanPort, includeOffline), units);
  },

  configureServer: async ([port, token], _store, _storage, native): Promise<Result<'configureServer'>> => {
    const cleanPort = Number.isFinite(port) && port >= 1024 && port <= 65535 ? Math.round(port) : 9472;
    if (native?.available) {
      await native.later({ op: 'configure', port: cleanPort, token });
    }
    return { ok: true, message: `Listening on Tailscale port ${cleanPort}` };
  },

  togglePopover: async (_args, _store, _storage, native): Promise<Result<'togglePopover'>> => {
    if (native?.available) {
      const res = asRecord(native.call ? native.call({ op: 'togglePopover' }) : await native.later({ op: 'togglePopover' }));
      return { ok: true, message: res.visible ? 'shown' : 'hidden' };
    }
    return { ok: true, message: 'shown' };
  },

  copyText: async ([text], _store, _storage, native): Promise<Result<'copyText'>> => {
    if (native?.available && native.call) {
      native.call({ op: 'copyText', text });
    }
    return { ok: true, message: `Copied ${text}` };
  },

  quitApp: async (_args, _store, _storage, native): Promise<Result<'quitApp'>> => {
    if (native?.available && native.call) {
      native.call({ op: 'quitApp' });
    }
    return { ok: true, message: 'quitting' };
  },
};

export const answer: Answer = (source, args, store, storage, native) =>
  sources[source](args, store, storage, native);
