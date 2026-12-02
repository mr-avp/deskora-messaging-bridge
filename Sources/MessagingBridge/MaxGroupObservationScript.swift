import Foundation

extension MaxWeb {
    /// Standalone opt-in diagnostic script for the background-group delivery
    /// experiment. It deliberately does NOT define `familyRelay`, does NOT
    /// send any frame and does NOT read saved connections. Chat ids and message
    /// ids live only in this closure for alias/deduplication and are never
    /// posted to the host or persisted.
    static let groupObservationScript = #"""
    (() => {
      if (location.hostname !== 'web.max.ru') return;
      const Native = window.WebSocket;
      const allowed = h => h === 'oneme.ru' || h === 'max.ru' || h.endsWith('.oneme.ru') || h.endsWith('.max.ru');
      const post = x => { try { window.webkit.messageHandlers.relay.postMessage(x); } catch (_) {} };
      const observe = (event, details = {}) => post({kind:'group-observation', event, ...details});
      const td = new TextDecoder('utf-8');
      const asString = v => (v === null || v === undefined) ? '' : (typeof v === 'string' ? v : (typeof v === 'bigint' || typeof v === 'number' || typeof v === 'boolean') ? String(v) : '');

      function decodeMsgpack(bytes) {
        let pos = 0;
        const view = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength);
        const need = n => { if (pos + n > bytes.length) throw new Error('msgpack eof'); };
        const readStr = n => { need(n); const s = td.decode(bytes.subarray(pos, pos + n)); pos += n; return s; };
        const readBin = n => { need(n); const b = bytes.subarray(pos, pos + n); pos += n; return b; };
        const readMap = n => { const o = {}; for (let i=0;i<n;i++){ const k = decode(); o[typeof k === 'string' ? k : String(k)] = decode(); } return o; };
        const readArr = n => { const a = []; for (let i=0;i<n;i++) a.push(decode()); return a; };
        const readExt = (n, type) => { need(n); const data = bytes.subarray(pos, pos+n); pos += n; if (type !== 1) return null; const v = decodeMsgpack(data); return (typeof v === 'bigint' && v <= 9007199254740991n && v >= -9007199254740991n) ? Number(v) : v; };
        const uint = n => { let v = 0; for (let i=0;i<n;i++) v = v*256 + bytes[pos++]; return v; };
        function decode() {
          need(1);
          const b = bytes[pos++];
          if (b <= 0x7f) return b;
          if (b >= 0xe0) return b - 0x100;
          if (b >= 0x80 && b <= 0x8f) return readMap(b & 0x0f);
          if (b >= 0x90 && b <= 0x9f) return readArr(b & 0x0f);
          if (b >= 0xa0 && b <= 0xbf) return readStr(b & 0x1f);
          switch (b) {
            case 0xc0: return null;
            case 0xc2: return false;
            case 0xc3: return true;
            case 0xc4: need(1); return readBin(bytes[pos++]);
            case 0xc5: need(2); return readBin(uint(2));
            case 0xc6: need(4); return readBin(uint(4));
            case 0xc7: need(2); { const n = bytes[pos++]; return readExt(n, bytes[pos++]); }
            case 0xc8: need(3); { const n = (bytes[pos++]<<8)|bytes[pos++]; return readExt(n, bytes[pos++]); }
            case 0xc9: need(5); { const n = uint(4); return readExt(n, bytes[pos++]); }
            case 0xca: need(4); { const v = view.getFloat32(pos); pos += 4; return v; }
            case 0xcb: need(8); { const v = view.getFloat64(pos); pos += 8; return v; }
            case 0xcc: need(1); return bytes[pos++];
            case 0xcd: need(2); { const v = view.getUint16(pos); pos += 2; return v; }
            case 0xce: need(4); { const v = view.getUint32(pos); pos += 4; return v; }
            case 0xcf: need(8); { const v = view.getBigUint64(pos); pos += 8; return v <= 9007199254740991n ? Number(v) : v; }
            case 0xd0: need(1); { const v = view.getInt8(pos); pos += 1; return v; }
            case 0xd1: need(2); { const v = view.getInt16(pos); pos += 2; return v; }
            case 0xd2: need(4); { const v = view.getInt32(pos); pos += 4; return v; }
            case 0xd3: need(8); { const v = view.getBigInt64(pos); pos += 8; return v <= 9007199254740991n && v >= -9007199254740991n ? Number(v) : v; }
            case 0xd4: need(1); return readExt(1, bytes[pos++]);
            case 0xd5: need(2); return readExt(2, bytes[pos++]);
            case 0xd6: need(4); return readExt(4, bytes[pos++]);
            case 0xd7: need(8); return readExt(8, bytes[pos++]);
            case 0xd8: need(16); return readExt(16, bytes[pos++]);
            case 0xd9: need(1); return readStr(bytes[pos++]);
            case 0xda: need(2); return readStr((bytes[pos++]<<8)|bytes[pos++]);
            case 0xdb: need(4); return readStr(uint(4));
            case 0xdc: need(2); return readArr((bytes[pos++]<<8)|bytes[pos++]);
            case 0xdd: need(4); return readArr(uint(4));
            case 0xde: need(2); return readMap((bytes[pos++]<<8)|bytes[pos++]);
            case 0xdf: need(4); return readMap(uint(4));
            default: throw new Error('msgpack byte 0x' + b.toString(16));
          }
        }
        return decode();
      }
      function lz4(src, maxOut) {
        const dst = new Uint8Array(maxOut);
        let sp = 0, dp = 0;
        while (sp < src.length) {
          const token = src[sp++];
          let lit = token >>> 4;
          if (lit === 15) { let s; do { if (sp >= src.length) throw new Error('lz4'); s = src[sp++]; lit += s; } while (s === 255); }
          if (sp + lit > src.length || dp + lit > dst.length) throw new Error('lz4 lit');
          dst.set(src.subarray(sp, sp + lit), dp); sp += lit; dp += lit;
          if (sp >= src.length) break;
          if (sp + 2 > src.length) throw new Error('lz4 offset');
          const off = src[sp++] | (src[sp++]<<8);
          if (off === 0 || off > dp) throw new Error('lz4 offset');
          let len = (token & 15) + 4;
          if ((token & 15) === 15) { let s; do { if (sp >= src.length) throw new Error('lz4'); s = src[sp++]; len += s; } while (s === 255); }
          if (dp + len > dst.length) throw new Error('lz4 match');
          let from = dp - off;
          for (let i = 0; i < len; i++) dst[dp++] = dst[from++];
        }
        return dst.subarray(0, dp);
      }
      const toU8 = data => data instanceof Uint8Array ? data : (data instanceof ArrayBuffer ? new Uint8Array(data) : (ArrayBuffer.isView(data) ? new Uint8Array(data.buffer, data.byteOffset, data.byteLength) : null));
      function parseFrame(data) {
        const raw = toU8(data);
        if (!raw || raw.length < 10) return null;
        const h = new DataView(raw.buffer, raw.byteOffset, raw.byteLength);
        const f = {cmd:raw[1], seq:h.getInt16(2), opcode:h.getInt16(4), comp:raw[6], len:(raw[7]<<16)|(raw[8]<<8)|raw[9], payload:null};
        if (f.len > 0 && 10 + f.len <= raw.length) {
          let body = raw.subarray(10, 10 + f.len);
          try { if (f.comp > 0) body = lz4(body, f.len * f.comp); f.payload = decodeMsgpack(body); }
          catch (e) { f.error = 'decode'; }
        }
        return f;
      }

      // Bounded, redacted state. Ids/names/text never leave this closure.
      const MAX_ENTRIES = 200;
      let ownId = null;
      let socket = null;
      let started = false, done = false, deadline = 0, since = 0, timer;
      const aliases = new Map();
      const seen = new Set();
      const counts = {A:0, B:0};
      const order = [];
      let extraGroups = false, selfEchoSkipped = 0;

      const snapshot = () => ({counts:{A:counts.A, B:counts.B}, order:order.slice(),
        extraGroups:extraGroups, selfEchoSkipped:selfEchoSkipped,
        sufficient:(counts.A >= 2 && counts.B >= 2)});
      const reset = () => { aliases.clear(); seen.clear(); counts.A = 0; counts.B = 0;
        order.length = 0; extraGroups = false; selfEchoSkipped = 0; };
      const finish = event => {
        if (done) return;
        done = true; started = false;
        clearTimeout(timer);
        observe(event, snapshot());
      };
      window.armBridgeGroupObservation = () => {
        if (!socket || socket.readyState !== 1) { observe('ARM_FAILED'); return false; }
        if (started && !done) return false;
        reset(); done = false; started = true;
        since = Date.now() - 2000;
        deadline = performance.now() + 120000;
        timer = setTimeout(() => finish('EXPIRED'), 120000);
        observe('READY');
        return true;
      };
      const rememberOwnId = p => {
        if (!p || typeof p !== 'object') return;
        const candidates = [p.profile && p.profile.contact && p.profile.contact.id,
          p.profile && p.profile.userId, p.userId, p.me && p.me.id, p.self && p.self.id];
        for (const v of candidates) {
          const s = asString(v);
          if (/^-?[0-9]{1,32}$/.test(s)) { ownId = s; return; }
        }
      };
      const senderIdOf = m => {
        const s = m && m.sender;
        if (s && typeof s === 'object') return asString(s.id ?? s.userId ?? s.contactId);
        return asString(s);
      };
      const handlePush = payload => {
        if (!started || done) return;
        if (performance.now() >= deadline) { finish('EXPIRED'); return; }
        const m = payload && payload.message;
        if (!m || typeof m !== 'object') return;
        const id = m.id;
        if (id === undefined || id === null) return;
        if (m.status === 'EDITED' || m.status === 'REMOVED' || m.status === 'SPAM' || m.updateTime !== undefined) return;
        const time = Number(m.time);
        if (!Number.isFinite(time) || time < since) return;
        const sid = senderIdOf(m);
        if (ownId !== null && sid !== '' && sid === ownId) { selfEchoSkipped += 1; return; }
        const chat = asString(payload.chatId);
        if (!chat) return;
        const key = chat + ':' + asString(id);
        if (seen.has(key)) return;
        seen.add(key);
        let alias = aliases.get(chat);
        if (!alias) {
          if (aliases.size === 0) alias = 'A';
          else if (aliases.size === 1) alias = 'B';
          else { extraGroups = true; return; }
          aliases.set(chat, alias);
        }
        counts[alias] += 1;
        if (order.length < MAX_ENTRIES) order.push(alias);
        observe('NEW', {alias:alias, a:counts.A, b:counts.B, index:order.length});
      };

      window.WebSocket = class extends Native {
        constructor(...args) {
          super(...args);
          let host;
          try { host = new URL(String(args[0])).hostname; } catch (_) { return; }
          if (!allowed(host)) return;
          this.addEventListener('message', ({data}) => {
            if (done) return;
            const inspect = raw => {
              if (done) return;
              const f = parseFrame(raw);
              if (!f || f.error || !f.payload) return;
              if (!socket && this.readyState === 1 && f.cmd === 1 && (f.opcode === 19 || f.opcode === 23)) {
                socket = this; rememberOwnId(f.payload); observe('SOCKET_READY'); return;
              }
              if (!started || done || socket !== this || f.cmd !== 0 || f.opcode !== 128) return;
              handlePush(f.payload);
            };
            if (typeof Blob !== 'undefined' && data instanceof Blob) data.arrayBuffer().then(inspect).catch(() => {});
            else inspect(data);
          });
          this.addEventListener('close', () => {
            if (socket !== this) return;
            const wasActive = started && !done;
            if (wasActive) finish('DISCONNECTED');
            socket = null;
            started = false;
          });
        }
      };
      return;
    })();
    """#
}
