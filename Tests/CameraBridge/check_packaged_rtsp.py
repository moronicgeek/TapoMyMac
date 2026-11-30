"""Decode the synthetic H.264 clip over local RTSP/TCP using the packaged PyAV."""

from io import BytesIO
import re
import socketserver
import struct
from threading import Thread

import av

from check_packaged_playback import synthetic_video


with av.open(BytesIO(synthetic_video()), format="mpegts") as source:
    access_units = [
        re.split(rb"\x00\x00\x00?\x01", bytes(packet))[1:]
        for packet in source.demux(video=0)
        if packet.size
    ]


class RTSPHandler(socketserver.StreamRequestHandler):
    def handle(self):
        address, port = self.server.server_address
        base = f"rtsp://{address}:{port}/stream/"
        while line := self.rfile.readline():
            method = line.split()[0]
            headers = {}
            while (line := self.rfile.readline()) not in (b"\r\n", b""):
                key, value = line.split(b":", 1)
                headers[key.lower()] = value.strip()
            response = [b"RTSP/1.0 200 OK", b"CSeq: " + headers[b"cseq"]]
            body = b""
            if method == b"OPTIONS":
                response.append(b"Public: OPTIONS, DESCRIBE, SETUP, PLAY, TEARDOWN")
            elif method == b"DESCRIBE":
                body = (
                    "v=0\r\n"
                    "o=- 1 1 IN IP4 127.0.0.1\r\n"
                    "s=Synthetic camera fixture\r\n"
                    "c=IN IP4 127.0.0.1\r\n"
                    "t=0 0\r\n"
                    "a=control:*\r\n"
                    "m=video 0 RTP/AVP 96\r\n"
                    "a=rtpmap:96 H264/90000\r\n"
                    "a=fmtp:96 packetization-mode=1\r\n"
                    "a=control:track0\r\n"
                ).encode()
                response += [
                    b"Content-Base: " + base.encode(),
                    b"Content-Type: application/sdp",
                    f"Content-Length: {len(body)}".encode(),
                ]
            elif method == b"SETUP":
                response += [b"Session: 12345", b"Transport: " + headers[b"transport"]]
            elif method == b"PLAY":
                response += [b"Session: 12345", f"RTP-Info: url={base}track0;seq=1;rtptime=0".encode()]
            self.wfile.write(b"\r\n".join(response) + b"\r\n\r\n" + body)
            if method == b"PLAY":
                self.send_video()
            elif method == b"TEARDOWN":
                return

    def send_video(self):
        sequence = 1
        for index, access_unit in enumerate(access_units):
            for nal_index, nal in enumerate(access_unit):
                last = nal_index == len(access_unit) - 1
                payload_type = 96 | (128 if last else 0)
                packet = struct.pack(">BBHII", 0x80, payload_type, sequence, index * 11250, 1) + nal
                self.wfile.write(b"$\0" + struct.pack(">H", len(packet)) + packet)
                sequence += 1


with socketserver.TCPServer(("127.0.0.1", 0), RTSPHandler) as server:
    thread = Thread(target=server.serve_forever, daemon=True)
    thread.start()
    try:
        url = f"rtsp://127.0.0.1:{server.server_address[1]}/stream"
        with av.open(url, options={"rtsp_transport": "tcp"}, timeout=(3, 3)) as stream:
            frame = next(stream.decode(video=0))
            assert (frame.width, frame.height) == (64, 48)
    finally:
        server.shutdown()
        thread.join()
print("Packaged PyAV decoded H.264 over RTSP/TCP")
