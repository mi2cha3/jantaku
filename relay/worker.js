// どこでも雀卓の中継サーバー。同じ部屋番号の親機と参加者の間でメッセージを受け渡すだけで、対局の内容は保存しない。
const MAX_GUESTS = 8, MAX_SIZE = 16384, LIFE = 12 * 3600 * 1000;

export default {
  async fetch(req, env) {
    const url = new URL(req.url), m = url.pathname.match(/^\/room\/(\d{6})$/);
    if (!m) return new Response('jantaku relay ok');
    if (req.headers.get('Upgrade') !== 'websocket') return new Response('websocket only', { status: 426 });
    const allow = (env.ALLOWED_ORIGINS || '').split(',').map(s => s.trim()).filter(Boolean);
    if (allow.length && !allow.includes(req.headers.get('Origin') || '')) return new Response('forbidden', { status: 403 });
    return env.ROOM.get(env.ROOM.idFromName(m[1])).fetch(req);
  }
};

export class Room {
  constructor(ctx) { this.ctx = ctx; }
  live(tag, except) { return this.ctx.getWebSockets(tag).filter(s => s !== except && s.readyState === 1); }
  tell(list, msg) { const s = JSON.stringify(msg); for (const w of list) try { w.send(s); } catch { } }
  id(ws) { const t = this.ctx.getTags(ws).find(t => t.startsWith('g:')); return t ? t.slice(2) : ''; }

  async fetch(req) {
    const q = new URL(req.url).searchParams, [client, server] = Object.values(new WebSocketPair());
    const refuse = (code, why) => { this.ctx.acceptWebSocket(server, ['x']); server.close(code, why); return new Response(null, { status: 101, webSocket: client }); };
    const key = await this.ctx.storage.get('key');
    if (q.get('role') === 'host') {
      const k = q.get('key') || ''; if (k.length < 16 || k.length > 64) return refuse(4000, 'bad key');
      if (key && key !== k) return refuse(4009, 'taken');
      await this.ctx.storage.put('key', k); await this.ctx.storage.setAlarm(Date.now() + LIFE);
      for (const w of this.live('host')) w.close(4002, 'replaced');
      this.ctx.acceptWebSocket(server, ['host']);
      const g = this.live('guest'); for (const w of g) this.tell([server], { t: 'on', id: this.id(w) }); this.tell(g, { t: 'host', on: true });
    } else {
      const id = q.get('id') || ''; if (!/^[a-z0-9]{12,32}$/.test(id)) return refuse(4000, 'bad id');
      if (!key) return refuse(4004, 'no room');
      for (const w of this.live('g:' + id)) w.close(4002, 'replaced');
      if (this.live('guest').length >= MAX_GUESTS) return refuse(4003, 'full');
      this.ctx.acceptWebSocket(server, ['guest', 'g:' + id]);
      const h = this.live('host'); this.tell(h, { t: 'on', id }); this.tell([server], { t: 'host', on: h.length > 0 });
    }
    return new Response(null, { status: 101, webSocket: client });
  }
  async webSocketMessage(ws, raw) {
    if (typeof raw !== 'string' || raw.length > MAX_SIZE) return;
    let m; try { m = JSON.parse(raw); } catch { return; } if (!m || typeof m !== 'object') return;
    const id = this.id(ws);
    if (id) { if (typeof m.d === 'string') this.tell(this.live('host'), { t: 'data', id, d: m.d }); return; }
    if (!this.ctx.getTags(ws).includes('host')) return;
    if (m.end) { await this.end(); return; }
    if (typeof m.drop === 'string') { for (const w of this.live('g:' + m.drop)) w.close(4001, 'dropped'); return; }
    if (typeof m.to === 'string' && typeof m.d === 'string') this.tell(this.live('g:' + m.to), { t: 'data', d: m.d });
  }
  gone(ws) {
    const id = this.id(ws);
    if (id) { if (!this.live('g:' + id, ws).length) this.tell(this.live('host', ws), { t: 'off', id }); }
    else if (this.ctx.getTags(ws).includes('host') && !this.live('host', ws).length) this.tell(this.live('guest'), { t: 'host', on: false });
  }
  webSocketClose(ws, code) { try { ws.close(code === 1005 || code === 1006 ? 1000 : code); } catch { } this.gone(ws); }
  webSocketError(ws) { this.gone(ws); }
  async end() { await this.ctx.storage.deleteAlarm(); await this.ctx.storage.deleteAll(); for (const w of [...this.live('host'), ...this.live('guest')]) w.close(4004, 'ended'); }
  async alarm() { await this.end(); }
}
