#!/usr/bin/env python3
"""
协议参考实现 + 联调工具（无需 iPhone 也能先把链路跑通）。

  # 1. 纯协议自检（不做网络）
  python3 tools/verify_protocol.py --selftest

  # 2. 本机起一个 mock 服务端，模拟 iPhone 端（验证安卓/PC 客户端代码）
  python3 tools/verify_protocol.py --serve --port 9000

  # 3. 作为客户端压测 iPhone 端（Echo，看 RTT）
  python3 tools/verify_protocol.py --host 172.20.10.2 --mode echo --count 20

  # 4. 发真实图像做推理
  python3 tools/verify_protocol.py --host 172.20.10.2 --mode infer --image frame.jpg

帧封装（TCP）：[u32 BE 长度][消息体]，长度只算消息体。
消息体字段全部小端：
  请求 "YOLO" seq:u32 ts_ms:u64 w:u16 h:u16 fmt:u8 len:u32 payload
  响应 "RESP" seq:u32 ts_ms:u64 infer_ms:u32 count:u16 count*(6*f32)
"""

from __future__ import annotations

import argparse
import io
import socket
import struct
import sys
import time

REQ_MAGIC = b"YOLO"
RESP_MAGIC = b"RESP"
REQ_HEADER = 25
RESP_HEADER = 22
DET_SIZE = 24
MAX_PAYLOAD = 8 * 1024 * 1024

FMT_JPEG = 1
FMT_RGB888 = 2
FMT_ECHO = 3


# --------------------------------------------------------------------------- 编解码
def encode_request(seq: int, ts_ms: int, width: int, height: int, fmt: int, payload: bytes) -> bytes:
    return (
        REQ_MAGIC
        + struct.pack("<IQHHBI", seq, ts_ms, width, height, fmt, len(payload))
        + payload
    )


def decode_request(body: bytes):
    if len(body) < REQ_HEADER or body[:4] != REQ_MAGIC:
        raise ValueError("bad request magic/长度")
    seq, ts_ms, w, h, fmt, length = struct.unpack("<IQHHBI", body[4:REQ_HEADER])
    if length != len(body) - REQ_HEADER:
        raise ValueError(f"len 字段 {length} 与实际 {len(body) - REQ_HEADER} 不符")
    if length > MAX_PAYLOAD:
        raise ValueError("payload 过大")
    return seq, ts_ms, w, h, fmt, body[REQ_HEADER:]


def encode_response(seq: int, ts_ms: int, infer_ms: int, dets) -> bytes:
    out = bytearray(RESP_MAGIC)
    out += struct.pack("<IQIH", seq, ts_ms, infer_ms, len(dets))
    for x1, y1, x2, y2, score, cls in dets:
        out += struct.pack("<6f", x1, y1, x2, y2, score, float(cls))
    return bytes(out)


def decode_response(body: bytes):
    if len(body) < RESP_HEADER or body[:4] != RESP_MAGIC:
        raise ValueError("bad response magic")
    seq, ts_ms, infer_ms, count = struct.unpack("<IQIH", body[4:RESP_HEADER])
    if len(body) != RESP_HEADER + count * DET_SIZE:
        raise ValueError("response 长度与 count 不符")
    dets = []
    for i in range(count):
        off = RESP_HEADER + i * DET_SIZE
        x1, y1, x2, y2, score, cls = struct.unpack("<6f", body[off:off + DET_SIZE])
        dets.append((x1, y1, x2, y2, score, int(cls)))
    return seq, ts_ms, infer_ms, dets


# --------------------------------------------------------------------------- 传输
def recv_exact(sock: socket.socket, n: int) -> bytes:
    buf = bytearray()
    while len(buf) < n:
        chunk = sock.recv(n - len(buf))
        if not chunk:
            raise ConnectionError("对方关闭连接")
        buf += chunk
    return bytes(buf)


def recv_frame(sock: socket.socket) -> bytes:
    length = struct.unpack(">I", recv_exact(sock, 4))[0]
    if length <= 0 or length > MAX_PAYLOAD:
        raise ValueError(f"非法帧长度 {length}")
    return recv_exact(sock, length)


def send_frame(sock: socket.socket, body: bytes) -> None:
    sock.sendall(struct.pack(">I", len(body)) + body)


def make_payload(mode: str, image: str | None, size: int) -> tuple[int, bytes]:
    """返回 (fmt, payload)。"""
    if mode == "echo":
        return FMT_ECHO, b""

    if image:
        with open(image, "rb") as f:
            data = f.read()
        return FMT_JPEG, data

    # 没有图片时合成一张渐变 JPEG，仅用于打通链路
    try:
        from PIL import Image
    except ImportError:
        print("没装 Pillow，改用 rgb888 合成图。pip install pillow 可发 JPEG。", file=sys.stderr)
        raw = bytearray()
        for y in range(size):
            for x in range(size):
                raw += bytes((x * 255 // size, y * 255 // size, (x + y) * 255 // (2 * size)))
        return FMT_RGB888, bytes(raw)

    img = Image.new("RGB", (size, size))
    px = img.load()
    for y in range(size):
        for x in range(size):
            px[x, y] = (x * 255 // size, y * 255 // size, 128)
    buf = io.BytesIO()
    img.save(buf, format="JPEG", quality=80)
    return FMT_JPEG, buf.getvalue()


# --------------------------------------------------------------------------- 模式
def run_selftest() -> int:
    payload = bytes([0xFF, 0xD8]) + b"\x07" * 1000 + bytes([0xFF, 0xD9])
    body = encode_request(42, 1_766_000_000_123, 320, 320, FMT_JPEG, payload)
    assert len(body) == REQ_HEADER + len(payload), len(body)
    seq, ts, w, h, fmt, back = decode_request(body)
    assert (seq, ts, w, h, fmt) == (42, 1_766_000_000_123, 320, 320, FMT_JPEG)
    assert back == payload
    assert struct.unpack(">I", struct.pack(">I", len(body)))[0] == len(body) == 1029

    dets = [(1.5, 2.5, 30.5, 40.5, 0.9, 3), (10.0, 10.0, 20.0, 20.0, 0.5, 7)]
    rbody = encode_response(42, 1_766_000_000_123, 37, dets)
    assert len(rbody) == RESP_HEADER + 2 * DET_SIZE
    rseq, rts, rms, rdets = decode_response(rbody)
    assert (rseq, rts, rms) == (42, 1_766_000_000_123, 37)
    assert len(rdets) == 2 and abs(rdets[0][2] - 30.5) < 1e-6 and rdets[1][5] == 7

    for bad in (b"XOLO" + body[4:], body[:-1], body + b"\x00"):
        try:
            decode_request(bad)
        except ValueError:
            pass
        else:
            raise AssertionError("坏帧未被拒绝")

    print("selftest: 协议编解码 OK（请求 25B 头 / 响应 22B 头 / 检测 24B）")
    return 0


def run_server(port: int) -> int:
    """模拟 iPhone 端：收到即回空检测，用于验证客户端连通性。"""
    srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv.bind(("0.0.0.0", port))
    srv.listen(4)
    print(f"mock server listening 0.0.0.0:{port}（Ctrl-C 退出）")

    try:
        while True:
            conn, addr = srv.accept()
            print(f"连接来自 {addr}")
            with conn:
                try:
                    while True:
                        body = recv_frame(conn)
                        t0 = time.time()
                        seq, ts_ms, w, h, fmt, payload = decode_request(body)
                        print(f"  seq={seq} {w}x{h} fmt={fmt} payload={len(payload)}B")
                        infer_ms = int((time.time() - t0) * 1000)
                        send_frame(conn, encode_response(seq, ts_ms, infer_ms, []))
                except (ConnectionError, ValueError) as exc:
                    print(f"  连接结束: {exc}")
    except KeyboardInterrupt:
        print("bye")
    finally:
        srv.close()
    return 0


def run_client(host: str, port: int, mode: str, count: int, image: str | None, size: int) -> int:
    fmt, payload = make_payload(mode, image, size)
    print(f"-> {host}:{port} mode={mode} fmt={fmt} payload={len(payload)}B count={count}")

    rtts = []
    infer_ms_list = []
    with socket.create_connection((host, port), timeout=5.0) as sock:
        sock.settimeout(10.0)
        for i in range(count):
            ts_ms = int(time.time() * 1000)
            send_frame(sock, encode_request(i, ts_ms, size, size, fmt, payload))
            t0 = time.time()
            body = recv_frame(sock)
            rtt = (time.time() - t0) * 1000
            seq, echo_ts, infer_ms, dets = decode_response(body)
            if seq != i:
                print(f"  ⚠️ seq 不匹配 期望 {i} 收到 {seq}")
            rtts.append(rtt)
            infer_ms_list.append(infer_ms)
            extra = ""
            if dets:
                extra = " | " + ", ".join(
                    f"cls{int(c)} {s:.2f} ({x1:.0f},{y1:.0f})-({x2:.0f},{y2:.0f})"
                    for x1, y1, x2, y2, s, c in dets[:5]
                )
            print(f"  #{i} rtt={rtt:6.1f}ms infer_ms={infer_ms:4d} dets={len(dets)}{extra}")
            time.sleep(0.05)

    if rtts:
        print(
            f"汇总: rtt min/avg/max = {min(rtts):.1f}/{sum(rtts)/len(rtts):.1f}/{max(rtts):.1f} ms"
            f" | infer avg = {sum(infer_ms_list)/len(infer_ms_list):.1f} ms"
        )
    return 0


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--selftest", action="store_true")
    parser.add_argument("--serve", action="store_true", help="本机起 mock 服务端")
    parser.add_argument("--host")
    parser.add_argument("--port", type=int, default=9000)
    parser.add_argument("--mode", default="echo", choices=["echo", "infer"])
    parser.add_argument("--count", type=int, default=10)
    parser.add_argument("--image")
    parser.add_argument("--size", type=int, default=320)
    args = parser.parse_args()

    if args.selftest:
        return run_selftest()
    if args.serve:
        return run_server(args.port)
    if args.host:
        return run_client(args.host, args.port, args.mode, args.count, args.image, args.size)

    parser.print_help()
    return 2


if __name__ == "__main__":
    raise SystemExit(main())
