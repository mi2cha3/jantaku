#!/usr/bin/env python3
"""どこでも雀卓 ノートPC版。
同じWi-Fiのスマホにゲームのページを配り、対局中のやり取りを受け渡す。ネット接続も追加のインストールも不要。
使い方: python3 server.py [ポート番号]"""
import asyncio, base64, hashlib, json, os, re, struct, sys

PORT = int(sys.argv[1]) if len(sys.argv) > 1 else 8080
HERE = os.path.dirname(os.path.abspath(__file__))
PAGE = next((p for p in (os.path.join(HERE, 'index.html'), os.path.join(HERE, '..', 'index.html')) if os.path.exists(p)), None)
MAX_GUESTS, MAX_SIZE = 8, 16384


class Socket:
    def __init__(self, reader, writer):
        self.r, self.w, self.open = reader, writer, True

    def frame(self, op, data=b''):
        if not self.open:
            return
        n = len(data)
        head = bytes([0x80 | op]) + (bytes([n]) if n < 126 else b'\x7e' + struct.pack('>H', n) if n < 65536 else b'\x7f' + struct.pack('>Q', n))
        try:
            self.w.write(head + data)
        except Exception:
            self.open = False

    def tell(self, msg):
        self.frame(1, json.dumps(msg, ensure_ascii=False).encode())

    def close(self, code, why=''):
        self.frame(8, struct.pack('>H', code) + why.encode())
        self.open = False
        asyncio.get_running_loop().call_later(1, self.w.close)

    async def read(self):
        """次の文字メッセージ。閉じたらNone"""
        buf = b''
        while True:
            try:
                a, b = await asyncio.wait_for(self.r.readexactly(2), 60)
                n = b & 127
                if n == 126:
                    n = struct.unpack('>H', await self.r.readexactly(2))[0]
                elif n == 127:
                    n = struct.unpack('>Q', await self.r.readexactly(8))[0]
                if not b & 128 or n + len(buf) > MAX_SIZE * 4:
                    return None
                mask = await self.r.readexactly(4)
                data = bytes(c ^ mask[i & 3] for i, c in enumerate(await self.r.readexactly(n)))
            except (asyncio.TimeoutError, asyncio.IncompleteReadError, ConnectionError, OSError):
                return None
            op = a & 15
            if op == 8:
                return None
            if op == 9:
                self.frame(10, data)
            elif op in (0, 1):
                buf += data
                if a & 128:
                    return buf.decode('utf-8', 'replace')


class Room:
    key, host = None, None
    guests = {}


R = Room()


async def host(ws, q):
    k = q.get('key', '')
    if len(k) < 16:
        return ws.close(4000, 'bad key')
    if R.host and R.host.open and R.key != k:
        return ws.close(4009, 'taken')
    if R.host:
        R.host.close(4002, 'replaced')
    if R.key != k:
        for g in list(R.guests.values()):
            g.close(4004, 'new room')
        R.guests.clear()
    R.key, R.host = k, ws
    for i, g in R.guests.items():
        ws.tell({'t': 'on', 'id': i})
        g.tell({'t': 'host', 'on': True})
    while (raw := await ws.read()) is not None:
        try:
            m = json.loads(raw)
        except ValueError:
            continue
        if not isinstance(m, dict) or R.host is not ws:
            continue
        g = R.guests.get(str(m.get('to') or m.get('drop') or ''))
        if m.get('end'):
            for x in list(R.guests.values()):
                x.close(4004, 'ended')
            R.guests.clear()
            R.key = None
            break
        if g and m.get('drop'):
            g.close(4001, 'dropped')
        elif g and isinstance(m.get('d'), str):
            g.tell({'t': 'data', 'd': m['d']})
    if R.host is ws:
        R.host = None
        for g in R.guests.values():
            g.tell({'t': 'host', 'on': False})


async def guest(ws, q):
    i = q.get('id', '')
    if not re.fullmatch(r'[a-z0-9]{12,32}', i):
        return ws.close(4000, 'bad id')
    if not R.key:
        return ws.close(4004, 'no room')
    if i in R.guests:
        R.guests[i].close(4002, 'replaced')
    elif len(R.guests) >= MAX_GUESTS:
        return ws.close(4003, 'full')
    R.guests[i] = ws
    if R.host:
        R.host.tell({'t': 'on', 'id': i})
    ws.tell({'t': 'host', 'on': bool(R.host)})
    while (raw := await ws.read()) is not None:
        try:
            m = json.loads(raw)
        except ValueError:
            continue
        if isinstance(m, dict) and isinstance(m.get('d'), str) and R.host and R.guests.get(i) is ws:
            R.host.tell({'t': 'data', 'id': i, 'd': m['d']})
    if R.guests.get(i) is ws:
        del R.guests[i]
        if R.host:
            R.host.tell({'t': 'off', 'id': i})


async def serve(reader, writer):
    try:
        head = (await asyncio.wait_for(reader.readuntil(b'\r\n\r\n'), 15)).decode('latin1')
        line, *rest = head.split('\r\n')
        method, target, _ = line.split(' ', 2)
        h = {k.strip().lower(): v.strip() for k, _, v in (x.partition(':') for x in rest if x)}
        path, _, query = target.partition('?')
        if h.get('upgrade', '').lower() == 'websocket' and path == '/room/100000':
            # 別のサイトのページからはつながせない
            if h.get('origin', '').split('://')[-1] != h.get('host'):
                writer.write(b'HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\nConnection: close\r\n\r\n')
                return
            acc = base64.b64encode(hashlib.sha1((h.get('sec-websocket-key', '') + '258EAFA5-E914-47DA-95CA-C5AB0DC85B11').encode()).digest()).decode()
            writer.write(f'HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: {acc}\r\n\r\n'.encode())
            ws = Socket(reader, writer)
            q = dict(x.split('=', 1) for x in query.split('&') if '=' in x)
            await (host if q.get('role') == 'host' else guest)(ws, q)
            ws.open = False
            await asyncio.sleep(1.2)
        elif path in ('/', '/index.html') and method in ('GET', 'HEAD'):
            with open(PAGE, encoding='utf-8') as f:
                body = f.read().replace('<head>', '<head>\n<script>window.JT_LOCAL = true</script>', 1).encode()
            writer.write(f'HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: {len(body)}\r\nCache-Control: no-cache\r\nConnection: close\r\n\r\n'.encode() + (body if method == 'GET' else b''))
        else:
            writer.write(b'HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n')
        await writer.drain()
    except (asyncio.TimeoutError, asyncio.IncompleteReadError, asyncio.LimitOverrunError, ConnectionError, ValueError):
        pass
    finally:
        writer.close()


async def main():
    if not PAGE:
        sys.exit('index.html が見つかりません。server.py と同じフォルダーに置いてください。')
    s = await asyncio.start_server(serve, '0.0.0.0', PORT)
    print(f'雀卓を開きました。スマホで http://10.42.0.1:{PORT} を開いてください。\n終わるときは Ctrl+C を押します。', flush=True)
    async with s:
        await s.serve_forever()


if __name__ == '__main__':
    try:
        asyncio.run(main())
    except KeyboardInterrupt:
        print('\n閉じました。')
    except OSError as e:
        sys.exit(f'始められませんでした: {e}')
