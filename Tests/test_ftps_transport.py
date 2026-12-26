"""Exercise Strata's native reader against a loopback FTPS server with a private test CA."""
import ctypes
import os
from pathlib import Path
import socket
import ssl
import subprocess
import sys
import tempfile
import threading
import unittest

ROOT = Path(__file__).resolve().parents[1]
ACCEPT = ctypes.CFUNCTYPE(ctypes.c_bool, ctypes.c_void_p, ctypes.c_void_p, ctypes.c_size_t)
PROVIDE = ctypes.CFUNCTYPE(ctypes.c_size_t, ctypes.c_void_p, ctypes.c_void_p, ctypes.c_size_t)
STOPPED = ctypes.CFUNCTYPE(ctypes.c_bool, ctypes.c_void_p)


class Server:
    listing = b"type=file;size=3; hello.txt\r\n"

    def __init__(self, tls, offer_tls=True, implicit=False):
        self.tls = tls
        self.offer_tls = offer_tls
        self.implicit = implicit
        self.control = self.listener()
        self.address = self.control.getsockname()
        self.commands = []
        self.received = bytearray()
        self.failure = None
        self.thread = threading.Thread(target=self.serve, daemon=True)
        self.thread.start()

    @staticmethod
    def listener():
        sock = socket.socket()
        sock.bind(("127.0.0.1", 0))
        sock.listen(1)
        sock.settimeout(8)
        return sock

    def serve(self):
        data = connection = stream = None
        try:
            connection, _ = self.control.accept()
            connection.settimeout(8)
            if self.implicit:
                connection = self.tls.wrap_socket(connection, server_side=True)
            stream = connection.makefile("rb")
            connection.sendall(b"220 loopback fixture\r\n")
            while raw := stream.readline(2048):
                command = raw.decode("ascii").strip()
                self.commands.append(command)
                verb = command.split(" ", 1)[0]
                if verb == "AUTH" and self.offer_tls:
                    connection.sendall(b"234 Proceed\r\n")
                    stream.close()
                    connection = self.tls.wrap_socket(connection, server_side=True)
                    stream = connection.makefile("rb")
                    continue
                if verb == "EPSV":
                    data = self.listener()
                    reply = f"229 Entering Extended Passive Mode (|||{data.getsockname()[1]}|)"
                elif verb in ("MLSD", "RETR", "STOR"):
                    connection.sendall(b"150 Opening data connection\r\n")
                    client, _ = data.accept()
                    payload = self.listing if verb == "MLSD" else b"a\x00b"
                    if "PROT P" in self.commands:
                        with self.tls.wrap_socket(client, server_side=True) as secure:
                            if verb == "STOR":
                                while chunk := secure.recv(65536):
                                    self.received.extend(chunk)
                            else:
                                secure.sendall(payload)
                            try:
                                secure.unwrap().close()
                            except (OSError, ssl.SSLError):
                                pass
                    else:
                        with client:
                            client.sendall(payload)
                    reply = "226 Complete"
                else:
                    reply = {"USER": "331 Password", "PASS": "230 Logged in", "PWD": '257 "/"',
                             "PBSZ": "200 OK", "PROT": "200 OK", "TYPE": "200 OK", "SIZE": "213 3",
                             "RNFR": "350 Ready", "RNTO": "250 Renamed", "DELE": "250 Removed",
                             "MKD": '257 "dir"', "RMD": "250 Removed", "QUIT": "221 Goodbye"}.get(verb, "502 Unsupported")
                connection.sendall((reply + "\r\n").encode())
                if verb == "QUIT":
                    break
        except (BrokenPipeError, ConnectionResetError, ssl.SSLError):
            pass  # The client closes when the certificate or TLS upgrade is refused.
        except Exception as error:
            self.failure = error
        finally:
            if stream:
                stream.close()
            if connection:
                connection.close()
            if data:
                data.close()
            self.control.close()

    def finish(self):
        self.thread.join(10)
        if self.thread.is_alive():
            raise AssertionError("Fixture server did not finish")
        if self.failure:
            raise self.failure


@unittest.skipUnless(sys.platform == "darwin", "uses the macOS curl library")
class FTPSTransportTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        scratch = tempfile.TemporaryDirectory()
        cls.addClassCleanup(scratch.cleanup)
        root = Path(scratch.name)
        cls.cert, key = root / "cert.pem", root / "key.pem"
        config = root / "fixture.cnf"
        config.write_text("[req]\ndistinguished_name=dn\nx509_extensions=ext\nprompt=no\n[dn]\nCN=localhost\n"
                          "[ext]\nsubjectAltName=IP:127.0.0.1\nbasicConstraints=critical,CA:TRUE\n"
                          "keyUsage=critical,digitalSignature,keyEncipherment,keyCertSign\nextendedKeyUsage=serverAuth\n")
        subprocess.run(["/usr/bin/openssl", "req", "-x509", "-nodes", "-newkey", "rsa:2048", "-days", "1",
                        "-config", str(config), "-out", str(cls.cert), "-keyout", str(key)], check=True, capture_output=True)
        cls.tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        cls.tls.minimum_version = ssl.TLSVersion.TLSv1_2
        cls.tls.load_cert_chain(cls.cert, key)
        lib = root / "fixture.dylib"
        source = ROOT / "Sources/CFTPRead"
        subprocess.run(["xcrun", "clang", "-dynamiclib", str(source / "CFTPRead.c"), "-I", str(source / "include"),
                        "-lcurl", "-o", str(lib)], check=True, capture_output=True)
        cls.read = ctypes.CDLL(str(lib)).STFTPRead
        cls.read.argtypes = [ctypes.c_char_p] * 3 + [ctypes.c_bool] * 2 + [ctypes.c_char_p, ctypes.c_void_p, ACCEPT, STOPPED]
        cls.read.restype = ctypes.c_int
        cls.write = ctypes.CDLL(str(lib)).STFTPWrite
        cls.write.argtypes = [ctypes.c_char_p] * 3 + [ctypes.c_bool] + [ctypes.c_char_p] * 3 + [
            ctypes.c_longlong, ctypes.c_void_p, PROVIDE, STOPPED, ctypes.POINTER(ctypes.c_long)]
        cls.write.restype = ctypes.c_int

    def transfer(self, listing=True, offer=True, trust=True, mode="explicit"):
        server = Server(self.tls, offer, implicit=mode == "implicit")
        result = bytearray()

        @ACCEPT
        def accept(_, data, count):
            result.extend(ctypes.string_at(data, count))
            return True

        try:
            scheme = "ftps" if mode == "implicit" else "ftp"
            url = f"{scheme}://127.0.0.1:{server.address[1]}/" + ("" if listing else "hello.txt")
            status = self.read(url.encode(), b"user@example.com", b"fixture", mode != "plain", listing, os.fsencode(self.cert) if trust else None,
                               1, accept, STOPPED(lambda _: False))
        finally:
            server.finish()
        return status, bytes(result), server.commands

    def test_upload_and_rename_use_the_protected_connection(self):
        payload = b"abc" * 75_000
        for first, second in [(None, None), (b"RNFR ./from", b"RNTO ./to")]:
            server = Server(self.tls)
            offset = 0

            @PROVIDE
            def provide(_, buffer, size):
                nonlocal offset
                chunk = payload[offset:offset + size]
                ctypes.memmove(buffer, chunk, len(chunk))
                offset += len(chunk)
                return len(chunk)

            url = f"ftp://127.0.0.1:{server.address[1]}/" + ("staged" if first is None else "")
            reply = ctypes.c_long()
            try:
                status = self.write(url.encode(), b"user@example.com", b"password", True, os.fsencode(self.cert), first, second,
                                    len(payload), 1, provide, STOPPED(lambda _: False), ctypes.byref(reply))
            finally:
                server.finish()
            self.assertEqual(status, 0, server.commands)
            self.assertLess(server.commands.index("AUTH TLS"), server.commands.index("USER user@example.com"))
            if first:
                start = server.commands.index("RNFR ./from")
                self.assertEqual(server.commands[start + 1], "RNTO ./to")
            else:
                self.assertEqual(server.received, payload)
                self.assertIn("PROT P", server.commands)

    def test_explicit_tls_protects_login_and_data(self):
        for listing, expected in [(True, Server.listing.replace(b"\r\n", b"\n")), (False, b"a\x00b")]:
            status, received, commands = self.transfer(listing=listing)
            self.assertEqual(status, 0, commands)
            self.assertEqual(received, expected)
            self.assertLess(commands.index("AUTH TLS"), commands.index("USER user@example.com"))
            self.assertIn("PROT P", commands)

    def test_implicit_and_explicitly_selected_plain_ftp(self):
        for mode in ("implicit", "plain"):
            with self.subTest(mode=mode):
                status, received, commands = self.transfer(listing=False, mode=mode)
                self.assertEqual(status, 0, commands)
                self.assertEqual(received, b"a\x00b")
                self.assertIn("USER user@example.com", commands)
                self.assertEqual("PROT P" in commands, mode == "implicit")
                self.assertFalse(any(command.startswith("AUTH ") for command in commands))

    def test_credentials_are_withheld_on_downgrade_and_untrusted_certificate(self):
        for offer, trust in [(False, True), (True, False)]:
            status, received, commands = self.transfer(offer=offer, trust=trust)
            self.assertNotEqual(status, 0)
            self.assertEqual(received, b"")
            self.assertFalse(any(command.startswith(("USER ", "PASS ")) for command in commands))


if __name__ == "__main__":
    unittest.main()
