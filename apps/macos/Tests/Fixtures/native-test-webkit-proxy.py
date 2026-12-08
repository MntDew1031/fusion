"""Reject WebKit proxy requests locally without resolving or dialing destinations."""

import socketserver


class RejectRequest(socketserver.BaseRequestHandler):
    def handle(self):
        self.request.settimeout(5)
        try:
            if self.request.recv(4096):
                print("Non-loopback WebKit request blocked", flush=True)
                self.request.sendall(
                    b"HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                )
        except OSError:
            pass


if __name__ == "__main__":
    with socketserver.ThreadingTCPServer(("127.0.0.1", 0), RejectRequest) as server:
        server.daemon_threads = True
        print(server.server_address[1], flush=True)
        server.serve_forever()
