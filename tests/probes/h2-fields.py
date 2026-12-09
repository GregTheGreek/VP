import base64
import os
import socket
import ssl
import sys
import urllib.parse

import h2.config
import h2.connection
import h2.events

url = urllib.parse.urlsplit(sys.argv[1])
headers = [tuple(h.split(": ", 1)) for h in sys.argv[2:]]
proxy = urllib.parse.urlsplit(os.environ["HTTPS_PROXY"])
sock = socket.create_connection((proxy.hostname, proxy.port))
auth = base64.b64encode(f"{urllib.parse.unquote(proxy.username)}:{urllib.parse.unquote(proxy.password)}".encode()).decode()
sock.sendall(f"CONNECT {url.hostname}:443 HTTP/1.1\r\nHost: {url.hostname}:443\r\nProxy-Authorization: Basic {auth}\r\n\r\n".encode())
reply = b""
while b"\r\n\r\n" not in reply:
    reply += sock.recv(1)
context = ssl.create_default_context(cafile=os.environ["SSL_CERT_FILE"])
context.set_alpn_protocols(["h2"])
tls = context.wrap_socket(sock, server_hostname=url.hostname)
conn = h2.connection.H2Connection(h2.config.H2Configuration(client_side=True, header_encoding="latin-1"))
conn.initiate_connection()
conn.send_headers(1, [(":method", "POST"), (":scheme", "https"), (":authority", url.hostname), (":path", url.path or "/")] + headers, end_stream=True)
tls.sendall(conn.data_to_send())
done = False
while not done:
    data = tls.recv(65535)
    if not data:
        break
    for event in conn.receive_data(data):
        if isinstance(event, (h2.events.ResponseReceived, h2.events.TrailersReceived)):
            for name, value in event.headers:
                print(f"{name}: {value}")
        elif isinstance(event, h2.events.DataReceived):
            conn.acknowledge_received_data(event.flow_controlled_length, event.stream_id)
        elif isinstance(event, (h2.events.StreamEnded, h2.events.StreamReset)):
            done = True
    tls.sendall(conn.data_to_send())
