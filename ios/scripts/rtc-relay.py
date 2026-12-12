#!/usr/bin/env python3
"""A bad network for WebRTC voice calls in the simulator.

The app (DEBUG, `OPENCODE_LAB_RTC_RELAY=127.0.0.1:47000`) points GPT-Live's
media at this relay instead of OpenAI's server and tells it the real address
on the control port (47001). Every packet then passes through here, where it
can be lost (independently or in bursts), delayed, jittered, or cut off.

    python3 scripts/rtc-relay.py --port 47000
    curl -X POST '127.0.0.1:47001/impair?loss=0.1&burst=3&delay=120&jitter=40'
    curl -X POST '127.0.0.1:47001/impair?outage=8'      # nothing passes for 8 s
    curl -X POST '127.0.0.1:47001/impair'               # clean again
    curl 127.0.0.1:47001/stats

Loss and delay apply in both directions. Standard library only.
"""
import argparse
import asyncio
import json
import random
import time
from urllib.parse import parse_qs, urlparse


class Impairment:
    def __init__(self):
        self.set({})

    def set(self, params):
        self.loss = float(params.get("loss", 0))
        self.burst = max(1.0, float(params.get("burst", 1)))
        self.delay = float(params.get("delay", 0)) / 1000
        self.jitter = float(params.get("jitter", 0)) / 1000
        outage = float(params.get("outage", 0))
        self.outage_until = time.monotonic() + outage if outage else 0
        self.in_burst = {"up": False, "down": False}

    def drops(self, direction):
        if time.monotonic() < self.outage_until:
            return True
        if self.loss <= 0:
            return False
        # Gilbert model: bursts of mean length `burst`, overall rate `loss`.
        if self.in_burst[direction]:
            self.in_burst[direction] = random.random() >= 1 / self.burst
        else:
            enter = self.loss / (self.burst * (1 - self.loss)) if self.loss < 1 else 1
            self.in_burst[direction] = random.random() < enter
        return self.in_burst[direction]

    def wait(self):
        return max(0.0, self.delay + random.uniform(-self.jitter, self.jitter))

    def describe(self):
        return {
            "loss": self.loss, "burst": self.burst, "delay_ms": self.delay * 1000,
            "jitter_ms": self.jitter * 1000,
            "outage_left_s": round(max(0, self.outage_until - time.monotonic()), 1),
        }


class Relay:
    def __init__(self, loop, impairment):
        self.loop = loop
        self.impairment = impairment
        self.target = None
        self.clients = {}
        self.stats = {"up": 0, "down": 0, "up_dropped": 0, "down_dropped": 0}
        self.listener = None

    def send_later(self, transport, data, addr, direction):
        if self.impairment.drops(direction):
            self.stats[direction + "_dropped"] += 1
            return
        self.stats[direction] += 1
        wait = self.impairment.wait()
        if wait:
            self.loop.call_later(wait, transport.sendto, data, addr)
        else:
            transport.sendto(data, addr)

    async def upstream_for(self, client):
        if client not in self.clients:
            relay = self
            target = self.target

            class Upstream(asyncio.DatagramProtocol):
                def datagram_received(self, data, _addr):
                    relay.send_later(relay.listener, data, client, "down")

            transport, _ = await self.loop.create_datagram_endpoint(Upstream, remote_addr=target)
            self.clients[client] = transport
            print(f"client {client} -> {target}", flush=True)
        return self.clients[client]


class Listener(asyncio.DatagramProtocol):
    def __init__(self, relay):
        self.relay = relay

    def connection_made(self, transport):
        self.relay.listener = transport

    def datagram_received(self, data, addr):
        if not self.relay.target:
            return
        asyncio.ensure_future(self.forward(data, addr))

    async def forward(self, data, addr):
        upstream = await self.relay.upstream_for(addr)
        self.relay.send_later(upstream, data, None, "up")


async def control(reader, writer, relay, impairment):
    request = await reader.readline()
    while (await reader.readline()) not in (b"\r\n", b"\n", b""):
        pass
    method, path, *_ = request.decode().split()
    url = urlparse(path)
    params = {k: v[0] for k, v in parse_qs(url.query).items()}
    body = {}
    if url.path == "/target" and method == "POST":
        relay.target = (params["ip"], int(params["port"]))
        print(f"target {relay.target}", flush=True)
        body = {"target": relay.target}
    elif url.path == "/impair" and method == "POST":
        impairment.set(params)
        print(f"impair {impairment.describe()}", flush=True)
        body = impairment.describe()
    elif url.path == "/stats":
        body = {**relay.stats, "impairment": impairment.describe(), "clients": len(relay.clients)}
    payload = json.dumps(body).encode()
    writer.write(b"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: "
                 + str(len(payload)).encode() + b"\r\nConnection: close\r\n\r\n" + payload)
    await writer.drain()
    writer.close()


async def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--port", type=int, default=47000)
    args = parser.parse_args()
    loop = asyncio.get_running_loop()
    impairment = Impairment()
    relay = Relay(loop, impairment)
    await loop.create_datagram_endpoint(lambda: Listener(relay), local_addr=("127.0.0.1", args.port))
    server = await asyncio.start_server(
        lambda r, w: control(r, w, relay, impairment), "127.0.0.1", args.port + 1)
    print(f"relay on udp 127.0.0.1:{args.port}, control on http 127.0.0.1:{args.port + 1}", flush=True)
    async with server:
        await server.serve_forever()


if __name__ == "__main__":
    asyncio.run(main())
