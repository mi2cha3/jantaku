// 一度開けば圏外でも起動できるよう、必要なファイルを端末に保存する
const C = 'jantaku-v1', CORE = ['./', 'manifest.webmanifest', 'icon.png'], LIB = 'https://cdn.jsdelivr.net/npm/jsqr@1.4.0/dist/jsQR.js';
const lib = async c => { if (!await c.match(LIB)) try { const r = await fetch(LIB, { mode: 'cors' }); if (r.ok) await c.put(LIB, r); } catch { } };
self.addEventListener('install', e => e.waitUntil((async () => { const c = await caches.open(C); await c.addAll(CORE); await lib(c); await self.skipWaiting(); })()));
self.addEventListener('activate', e => e.waitUntil((async () => { for (const k of await caches.keys()) if (k !== C && k.startsWith('jantaku-')) await caches.delete(k); await self.clients.claim(); })()));
self.addEventListener('fetch', e => {
  const q = e.request; if (q.method !== 'GET') return; const u = new URL(q.url), mine = u.origin === location.origin;
  if (!mine && !/^(cdn\.jsdelivr\.net|fonts\.googleapis\.com|fonts\.gstatic\.com)$/.test(u.hostname)) return;
  e.respondWith((async () => {
    const c = await caches.open(C), key = q.mode === 'navigate' ? './' : q; if (q.mode === 'navigate') e.waitUntil(lib(c));
    const hit = await c.match(key), net = fetch(q).then(r => { if (r.ok || r.type === 'opaque') c.put(key, r.clone()); return r; });
    if (hit) { e.waitUntil(net.catch(() => { })); return hit; } return net;
  })());
});
