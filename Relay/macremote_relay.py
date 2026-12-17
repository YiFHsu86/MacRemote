#!/usr/bin/env python3
"""MacRemote 外网中继：只转发字节，不解密（画面与输入在两端之间端到端加密）。

协议（每条连接开头）："MRR1" + 1 字节类型
  1 HOST_CONTROL  Mac 常驻控制连接：→ macID(16)；← nonce(16)；→ HMAC-SHA256(token, nonce+macID)(32)；← 状态(1)
                  之后 ← 0x01+connID(16) 表示有手机来连；→ 0x02 心跳，← 0x03
  2 HOST_DATA     Mac 为某次来电建的数据连接：→ macID(16) + connID(16) + HMAC(token, b"data"+connID)(32)；← 状态(1)；之后原样转发
  3 PHONE         手机：→ macID(16)；← 状态(1)；之后原样转发
状态：0 成功，1 口令错误，2 Mac 不在线，3 等待 Mac 超时，4 协议错误
"""
import argparse
import asyncio
import hashlib
import hmac
import logging
import os
import secrets
import signal

MAGIC = b"MRR1"
HOST_CONTROL, HOST_DATA, PHONE = 1, 2, 3
OK, BAD_AUTH, OFFLINE, TIMEOUT, BAD_PROTO = 0, 1, 2, 3, 4
HEADER_TIMEOUT = 10
PAIR_TIMEOUT = 8
CONTROL_IDLE = 75
MAX_PENDING_PER_MAC = 16

log = logging.getLogger("relay")


class Relay:
    def __init__(self, token: bytes):
        self.token = token
        self.hosts: dict[bytes, asyncio.StreamWriter] = {}
        self.pending: dict[bytes, tuple[bytes, asyncio.Future]] = {}

    def mac(self, mid: bytes) -> str:
        return mid.hex()[:8]

    async def handle(self, reader: asyncio.StreamReader, writer: asyncio.StreamWriter):
        peer = writer.get_extra_info("peername")
        try:
            head = await asyncio.wait_for(reader.readexactly(5), HEADER_TIMEOUT)
            if head[:4] != MAGIC:
                return
            kind = head[4]
            if kind == HOST_CONTROL:
                await self.host_control(reader, writer, peer)
            elif kind == HOST_DATA:
                await self.host_data(reader, writer)
            elif kind == PHONE:
                await self.phone(reader, writer, peer)
        except (asyncio.IncompleteReadError, asyncio.TimeoutError, ConnectionError):
            pass
        except Exception:
            log.exception("连接处理异常 %s", peer)
        finally:
            if not writer.is_closing():
                writer.close()

    async def host_control(self, reader, writer, peer):
        mid = await asyncio.wait_for(reader.readexactly(16), HEADER_TIMEOUT)
        nonce = secrets.token_bytes(16)
        writer.write(nonce)
        await writer.drain()
        proof = await asyncio.wait_for(reader.readexactly(32), HEADER_TIMEOUT)
        expected = hmac.new(self.token, nonce + mid, hashlib.sha256).digest()
        if not hmac.compare_digest(proof, expected):
            log.warning("Mac 口令错误 %s %s", self.mac(mid), peer)
            writer.write(bytes([BAD_AUTH]))
            await writer.drain()
            return
        old = self.hosts.get(mid)
        if old is not None and not old.is_closing():
            old.close()
        self.hosts[mid] = writer
        writer.write(bytes([OK]))
        await writer.drain()
        log.info("Mac 上线 %s %s", self.mac(mid), peer)
        try:
            while True:
                b = await asyncio.wait_for(reader.readexactly(1), CONTROL_IDLE)
                if b[0] == 0x02:
                    writer.write(b"\x03")
                    await writer.drain()
        finally:
            if self.hosts.get(mid) is writer:
                del self.hosts[mid]
                log.info("Mac 离线 %s", self.mac(mid))

    async def host_data(self, reader, writer):
        body = await asyncio.wait_for(reader.readexactly(64), HEADER_TIMEOUT)
        mid, cid, proof = body[:16], body[16:32], body[32:]
        expected = hmac.new(self.token, b"data" + cid, hashlib.sha256).digest()
        entry = self.pending.get(cid)
        if not hmac.compare_digest(proof, expected) or entry is None or entry[0] != mid or entry[1].done():
            writer.write(bytes([BAD_AUTH if entry else TIMEOUT]))
            await writer.drain()
            return
        writer.write(bytes([OK]))
        await writer.drain()
        done = asyncio.get_running_loop().create_future()
        entry[1].set_result((reader, writer, done))
        await done

    async def phone(self, reader, writer, peer):
        mid = await asyncio.wait_for(reader.readexactly(16), HEADER_TIMEOUT)
        host = self.hosts.get(mid)
        if host is None or host.is_closing():
            writer.write(bytes([OFFLINE]))
            await writer.drain()
            return
        if sum(1 for m, _ in self.pending.values() if m == mid) >= MAX_PENDING_PER_MAC:
            writer.write(bytes([TIMEOUT]))
            await writer.drain()
            return
        cid = secrets.token_bytes(16)
        fut = asyncio.get_running_loop().create_future()
        self.pending[cid] = (mid, fut)
        try:
            host.write(b"\x01" + cid)
            await host.drain()
            hreader, hwriter, done = await asyncio.wait_for(fut, PAIR_TIMEOUT)
        except (asyncio.TimeoutError, ConnectionError):
            writer.write(bytes([TIMEOUT]))
            await writer.drain()
            return
        finally:
            self.pending.pop(cid, None)
        writer.write(bytes([OK]))
        await writer.drain()
        log.info("接通 %s ← %s", self.mac(mid), peer)
        try:
            await splice(reader, writer, hreader, hwriter)
        finally:
            done.set_result(None)
            log.info("断开 %s ← %s", self.mac(mid), peer)


async def pipe(src: asyncio.StreamReader, dst: asyncio.StreamWriter):
    try:
        while True:
            data = await src.read(65536)
            if not data:
                break
            dst.write(data)
            await dst.drain()
    except (ConnectionError, asyncio.CancelledError):
        pass
    finally:
        if not dst.is_closing():
            dst.close()


async def splice(r1, w1, r2, w2):
    a = asyncio.create_task(pipe(r1, w2))
    b = asyncio.create_task(pipe(r2, w1))
    done, pending = await asyncio.wait({a, b}, return_when=asyncio.FIRST_COMPLETED)
    for t in pending:
        t.cancel()
    for w in (w1, w2):
        if not w.is_closing():
            w.close()


def load_token(args) -> bytes:
    if args.token:
        return args.token.encode()
    if args.token_file and os.path.exists(args.token_file):
        return open(args.token_file, "rb").read().strip()
    raise SystemExit("缺少口令：--token 或 --token-file")


async def main():
    p = argparse.ArgumentParser(description="MacRemote 外网中继")
    p.add_argument("--host", default="0.0.0.0")
    p.add_argument("--port", type=int, default=47421)
    p.add_argument("--token")
    p.add_argument("--token-file", default="/etc/macremote-relay/token")
    p.add_argument("--quiet", action="store_true")
    args = p.parse_args()
    logging.basicConfig(level=logging.WARNING if args.quiet else logging.INFO, format="%(asctime)s %(levelname)s %(message)s")
    relay = Relay(load_token(args))
    hosts = [args.host] if args.host != "::" else None
    server = await asyncio.start_server(relay.handle, hosts if hosts else None, args.port, reuse_address=True)
    log.info("MacRemote 中继监听 %s", ", ".join(str(s.getsockname()) for s in server.sockets))
    print(f"relay ready port={server.sockets[0].getsockname()[1]}", flush=True)
    stop = asyncio.get_running_loop().create_future()
    for sig in (signal.SIGINT, signal.SIGTERM):
        asyncio.get_running_loop().add_signal_handler(sig, lambda: stop.done() or stop.set_result(None))
    async with server:
        await stop


if __name__ == "__main__":
    asyncio.run(main())
