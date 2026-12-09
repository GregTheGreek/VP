import socket
import sys
import threading


def pipe(a, b):
    try:
        while data := a.recv(65536):
            b.sendall(data)
    except OSError:
        pass
    finally:
        try:
            b.shutdown(socket.SHUT_WR)
        except OSError:
            pass


listener = socket.socket()
listener.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
listener.bind(("127.0.0.1", int(sys.argv[1])))
listener.listen(16)
while True:
    client, _ = listener.accept()
    source = (sys.argv[3], 0) if len(sys.argv) > 3 else None
    upstream = socket.create_connection(("127.0.0.1", int(sys.argv[2])), source_address=source)
    for src, dst in ((client, upstream), (upstream, client)):
        threading.Thread(target=pipe, args=(src, dst), daemon=True).start()
