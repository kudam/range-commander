#!/usr/bin/env python3
"""Small test-only FTP/explicit-FTPS server for the bundled libcurl pilot."""

import argparse
import calendar
from contextlib import contextmanager
import socket
import socketserver
import ssl
import time
import os
import stat
from pathlib import Path
import posixpath
import signal
import threading
from urllib.parse import unquote_to_bytes


class Handler(socketserver.BaseRequestHandler):
    def setup(self):
        self.root = self.server.root
        self.control = self.request
        self.tls = False
        self.protected_data = False
        self.passive = None
        self.cwd = self.server.login_dir
        self.rename_source = None
        self.data = None
        with self.server.handlers_lock:
            self.server.handlers.add(self)

    def finish(self):
        self.close_passive()
        with self.server.handlers_lock:
            self.server.handlers.discard(self)

    def drop(self):
        # Like a server that ends the session: close the control and any data connection.
        for connection in (self.data, self.control):
            if connection is None:
                continue
            try:
                connection.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass

    def reply(self, code, message):
        self.control.sendall(f"{code} {message}\r\n".encode())

    def handle(self):
        # One pseudo-command per accepted control connection, so tests can count them.
        self.server.log_command("CONNECT")
        self.reply(220, "Range Commander test FTP")
        user_selected = logged_in = False
        for raw in self.commands():
            try:
                command, _, argument = raw.decode("utf-8", "strict" if self.server.raw_percent_names else "replace").partition(" ")
                command = command.upper()
                print(f"COMMAND {command}", flush=True)
                self.server.log_command(command)
                if command in {"CWD", "RETR", "STOR", "MKD", "RMD", "MLST", "RNFR", "RNTO", "DELE", "MFMT"}:
                    self.server.log_command(command + " " + argument, ".paths")
                if not logged_in and command not in {
                    "AUTH", "PBSZ", "PROT", "FEAT", "OPTS", "USER", "PASS", "SYST", "NOOP", "QUIT"
                }:
                    self.reply(530, "Login required")
                    continue
                if command in ("USER", "PASS"):
                    self.close_passive()
                    self.rename_source = None
                    self.cwd = self.server.login_dir
                    logged_in = False
                if command == "AUTH":
                    self.reply(234, "TLS negotiation accepted")
                    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
                    context.load_cert_chain(self.server.cert, self.server.key)
                    self.control = context.wrap_socket(self.control, server_side=True, do_handshake_on_connect=True)
                    self.tls = True
                elif command == "USER":
                    if self.server.user_roots:
                        root = self.server.root / argument
                        if argument not in ("alice", "bob") or root.is_symlink() or not root.is_dir():
                            self.reply(530, "Unknown user")
                            return
                        self.root = root
                    user_selected = bool(argument)
                    self.reply(331, "Password required")
                elif command == "PASS":
                    logged_in = user_selected and argument == "test"
                    user_selected = False
                    self.reply(230 if logged_in else 530, "Logged in" if logged_in else "Bad credentials")
                elif command == "FEAT":
                    mfmt = b"" if self.server.no_mfmt else b" MFMT\r\n"
                    if self.server.no_mlsd:
                        self.control.sendall(b"211-Features\r\n AUTH TLS\r\n" + mfmt + b"211 End\r\n")
                    elif self.server.no_mlst:
                        self.control.sendall(b"211-Features\r\n MLSD\r\n AUTH TLS\r\n" + mfmt + b"211 End\r\n")
                    else:
                        modify = b"" if self.server.no_modify_fact else b"modify*;"
                        self.control.sendall(b"211-Features\r\n MLSD\r\n MLST type*;size*;" + modify + b"\r\n AUTH TLS\r\n" + mfmt + b"211 End\r\n")
                elif command == "MFMT" and self.server.no_mfmt:
                    self.reply(500, "Unknown command")
                elif command == "MFMT":
                    # "MFMT YYYYMMDDHHMMSS path" (UTC). The pseudo-command names the path it was sent for.
                    stamp, _, name = argument.partition(" ")
                    self.server.log_command("MFMT-TARGET " + name)
                    try:
                        modified = calendar.timegm(time.strptime(stamp, "%Y%m%d%H%M%S"))
                    except ValueError:
                        self.reply(501, "Invalid argument")
                        continue
                    if self.server.mfmt_fails:
                        self.reply(550, "Cannot set modification time")
                        continue
                    with self.open_file(name) as target:
                        fd = target.fileno()
                        os.utime(fd, (os.fstat(fd).st_atime, modified))
                    self.reply(213, f"Modify={stamp}; {name}")
                elif command == "PBSZ":
                    self.reply(200, "PBSZ=0")
                elif command == "PROT":
                    self.protected_data = argument.upper() == "P"
                    self.reply(200, "Protection set")
                elif command == "SYST":
                    self.reply(215, "UNIX Type: L8")
                elif command == "PWD":
                    self.reply(257, f'"{self.server.login_dir}"')
                elif command == "CWD":
                    target = self.path(argument)
                    if self.inside_root(target) and target.is_dir():
                        self.cwd = posixpath.normpath(posixpath.join(self.cwd, argument))
                        self.reply(250, "Directory changed")
                    else:
                        self.reply(550, "Directory unavailable")
                elif command == "TYPE":
                    self.reply(200, "Type set")
                elif command == "OPTS":
                    self.reply(200, "Options accepted")
                elif command == "EPSV":
                    self.open_passive()
                elif command in ("MLSD", "MLST") and self.server.no_mlsd:
                    # A server without RFC 3659 machine listings rejects the command itself.
                    self.close_passive()
                    self.reply(500, "Unknown command")
                elif command == "MLST" and self.server.no_mlst:
                    self.reply(500, "Unknown command")
                elif command == "MLST":
                    # One exact entry over the control connection, with the same lstat facts as MLSD.
                    try:
                        target = self.path(argument or self.cwd)
                        info = target.lstat()
                    except (ValueError, OSError):
                        self.reply(550, "No such file or directory")
                        continue
                    self.control.sendall(f"250-Listing {argument}\r\n {self.facts(info)}; ".encode() + (argument or self.cwd).encode() + b"\r\n250 End\r\n")
                elif command == "MLSD" and posixpath.basename(self.cwd) == "mlsd-denied":
                    # A refused directory, not a refused command.
                    self.close_passive()
                    self.reply(550, "Permission denied")
                elif command == "MLSD":
                    listing = []
                    for entry, info, link in self.listing():
                        listing.append(f"{self.facts(info)}; ".encode() + self.listed_name(entry))
                    self.send_data(b"\r\n".join(listing) + b"\r\n")
                elif command == "LIST" and self.server.no_mlsd:
                    # Unix "ls -l" records: padded columns, one space before the name.
                    listing = [b"total 0"]
                    for entry, info, link in self.listing():
                        if stat.S_ISDIR(info.st_mode): kind = "d"
                        elif stat.S_ISLNK(info.st_mode): kind = "l"
                        elif stat.S_ISREG(info.st_mode): kind = "-"
                        else: kind = "p"
                        modified = time.gmtime(info.st_mtime)
                        if abs(time.time() - info.st_mtime) > 180 * 24 * 3600:
                            stamp = f"{time.strftime('%b', modified)} {modified.tm_mday:>2}  {modified.tm_year}"
                        else:
                            stamp = f"{time.strftime('%b', modified)} {modified.tm_mday:>2} {time.strftime('%H:%M', modified)}"
                        name = self.listed_name(entry)
                        if kind == "l":
                            name += b" -> " + os.fsencode(link)
                        listing.append(f"{kind}rw-r--r--   1 user     group    {info.st_size:>10} {stamp} ".encode() + name)
                    self.send_data(b"\r\n".join(listing) + b"\r\n")
                elif command == "SIZE":
                    with self.open_file(argument) as target:
                        self.reply(213, str(os.fstat(target.fileno()).st_size))
                elif command == "RETR":
                    with self.open_file(argument) as target:
                        payload = target.read()
                    self.send_data_chunks(payload, 64 * 1024 if self.server.slow else max(len(payload), 1), 0.02 if self.server.slow else 0)
                elif command == "STOR":
                    if not self.passive:
                        self.reply(425, "Use EPSV first")
                        continue
                    with self.open_file(argument, upload=True) as output:
                        self.receive_data(output)
                elif command in ("MKD", "DELE", "RMD"):
                    target = self.mutable_path(argument)
                    with self.directory(target.parent) as parent:
                        operation = {"MKD": os.mkdir, "DELE": os.unlink, "RMD": os.rmdir}[command]
                        operation(target.name, dir_fd=parent)
                    if command == "MKD":
                        self.reply(257, f'"{argument}" created')
                    else:
                        self.reply(250, "Deleted")
                elif command == "RNFR":
                    self.rename_source = None
                    self.rename_source = self.mutable_path(argument)
                    self.reply(350, "Destination required")
                elif command == "RNTO":
                    source, self.rename_source = self.rename_source, None
                    if source is None:
                        self.reply(550, "Missing source")
                        continue
                    target = self.mutable_path(argument)
                    with self.directory(source.parent) as src, self.directory(target.parent) as dst:
                        os.rename(source.name, target.name, src_dir_fd=src, dst_dir_fd=dst)
                    self.reply(250, "Renamed")
                elif command == "NOOP":
                    self.reply(200, "OK")
                elif command == "QUIT":
                    self.reply(221, "Bye")
                    return
                else:
                    self.reply(502, "Command not implemented")

            except (ValueError, OSError, RuntimeError):
                self.close_passive()
                self.reply(550, "Path unavailable")

    def commands(self):
        buffer = b""
        while True:
            try:
                chunk = self.control.recv(4096)
            except OSError:
                return
            if not chunk:
                return
            buffer += chunk
            while b"\r\n" in buffer:
                raw, buffer = buffer.split(b"\r\n", 1)
                yield raw

    def facts(self, info):
        kind = "dir" if stat.S_ISDIR(info.st_mode) else ("file" if stat.S_ISREG(info.st_mode) else "OS.unix=slink")
        facts = f"type={kind};size={info.st_size}"
        if self.server.no_modify_fact:
            return facts
        modified = time.strftime("%Y%m%d%H%M%S", time.gmtime(info.st_mtime + self.server.modify_offset))
        return f"{facts};modify={modified}"

    def listed_name(self, entry):
        # APFS stores only UTF-8 names. "%XX" in a fixture name stands for a raw byte,
        # like a legacy Latin-1 or CP1250 name on another server.
        if self.server.raw_percent_names and "%" in entry.name:
            return unquote_to_bytes(entry.name)
        return os.fsencode(entry.name)

    def close_passive(self):
        if self.passive:
            self.passive.close()
            self.passive = None

    def path(self, value):
        normalized = posixpath.normpath(posixpath.join(self.cwd, value))
        result = self.root / normalized.lstrip("/")
        if self.server.raw_percent_names:
            # Resolve the virtual name before APFS can fold its Unicode spelling.
            result = self.root
            for part in normalized.strip("/").split("/"):
                if not part:
                    continue
                if not self.inside_root(result):
                    raise ValueError("Outside fixture root")
                raw = part.encode("utf-8")
                fallback = part if part.isascii() and "%" not in part else "".join(f"%{b:02X}" for b in raw)
                result = next((entry for entry in result.iterdir() if self.listed_name(entry) == raw),
                              result / fallback)
        # No symlink ancestor can route the disposable server outside its root.
        if result != self.root and not result.parent.resolve().is_relative_to(self.root):
            raise ValueError("Outside fixture root")
        return result

    def mutable_path(self, argument):
        target = self.path(argument)
        if target == self.root:
            raise ValueError("Cannot change the fixture root")
        return target

    @contextmanager
    def directory(self, path):
        # Resolve allowed internal links, then pin each component without following
        # any replacement link between resolution and the filesystem operation.
        parts = path.resolve(strict=True).relative_to(self.root).parts
        flags = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW
        fd = os.open(self.root, flags)
        try:
            for part in parts:
                child = os.open(part, flags, dir_fd=fd)
                os.close(fd)
                fd = child
            yield fd
        finally:
            os.close(fd)

    def listing(self):
        with self.directory(self.path(self.cwd)) as fd:
            for name in sorted(os.listdir(fd)):
                info = os.stat(name, dir_fd=fd, follow_symlinks=False)
                link = os.readlink(name, dir_fd=fd) if stat.S_ISLNK(info.st_mode) else None
                yield Path(name), info, link

    @contextmanager
    def open_file(self, argument, upload=False):
        target = self.path(argument)
        if not upload:
            target = target.resolve(strict=True)
        flags = os.O_NOFOLLOW | os.O_NONBLOCK | (os.O_WRONLY if upload else os.O_RDONLY)
        with self.directory(target.parent) as parent:
            try:
                fd = os.open(target.name, flags, dir_fd=parent)
            except FileNotFoundError:
                if not upload:
                    raise
                fd = os.open(target.name, flags | os.O_CREAT | os.O_EXCL, 0o600, dir_fd=parent)
        try:
            # Check before fdopen: it refuses a directory without closing a passed descriptor.
            info = os.fstat(fd)
            if not stat.S_ISREG(info.st_mode) or info.st_nlink != 1:
                raise ValueError("Expected a private regular file")
            stream = os.fdopen(fd, "wb" if upload else "rb")
        except BaseException:
            os.close(fd)
            raise
        with stream:
            yield stream

    def inside_root(self, target):
        # Like vsftpd or ProFTPD, follow a link only while its target stays in the served tree.
        try:
            return target.resolve(strict=True).is_relative_to(self.root)
        except (OSError, RuntimeError):
            return False

    def open_passive(self):
        if self.passive:
            self.passive.close()
        self.passive = socket.socket()
        self.passive.bind(("127.0.0.1", 0))
        self.passive.listen(1)
        port = self.passive.getsockname()[1]
        self.reply(229, f"Entering Extended Passive Mode (|||{port}|)")

    def send_data_chunks(self, payload, chunk_size, delay):
        if not self.passive:
            self.reply(425, "Use EPSV first")
            return
        self.reply(150, "Opening data connection")
        try:
            connection, _ = self.passive.accept()
            print("DATA CONNECTED", flush=True)
            if self.protected_data:
                context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
                context.load_cert_chain(self.server.cert, self.server.key)
                connection = context.wrap_socket(connection, server_side=True)
                print("DATA TLS READY", flush=True)
            self.data = connection
            with connection:
                for start in range(0, len(payload), chunk_size):
                    connection.sendall(payload[start:start + chunk_size])
                    time.sleep(delay)
                if self.protected_data:
                    connection.unwrap().close()
            self.reply(226, "Transfer complete")
            print("DATA COMPLETE", flush=True)
        except (OSError, ssl.SSLError) as error:
            print(f"DATA ERROR {error!r}", flush=True)
        finally:
            self.data = None
            if self.passive:
                self.passive.close()
                self.passive = None

    def send_data(self, payload):
        self.send_data_chunks(payload, max(len(payload), 1), 0)

    def receive_data(self, output):
        self.reply(150, "Opening data connection")
        try:
            connection, _ = self.passive.accept()
            if self.protected_data:
                context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
                context.load_cert_chain(self.server.cert, self.server.key)
                connection = context.wrap_socket(connection, server_side=True)
            self.data = connection
            with connection:
                os.ftruncate(output.fileno(), 0)
                while True:
                    chunk = connection.recv(64 * 1024)
                    if not chunk:
                        break
                    output.write(chunk)
                    output.flush()
                    if self.server.slow: time.sleep(0.02)
            self.reply(226, "Transfer complete")
        except (OSError, ssl.SSLError) as error:
            print(f"UPLOAD ERROR {error!r}", flush=True)
            self.reply(426, "Upload interrupted")
        finally:
            self.data = None
            if self.passive:
                self.passive.close()
                self.passive = None


class Server(socketserver.ThreadingTCPServer):
    allow_reuse_address = True
    daemon_threads = True
    command_log = None
    log_lock = threading.Lock()
    handlers_lock = threading.Lock()

    def __init__(self, *args, **kwargs):
        super().__init__(*args, **kwargs)
        self.handlers = set()

    def drop_connections(self, signum=None, frame=None):
        with self.handlers_lock:
            handlers = list(self.handlers)
        for handler in handlers:
            handler.drop()
        self.log_command("DROP")

    def log_command(self, command, suffix=""):
        if not self.command_log:
            return
        with self.log_lock, open(self.command_log + suffix, "a") as handle:
            handle.write(command + "\n")


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--cert", required=True)
    parser.add_argument("--key", required=True)
    parser.add_argument("--payload", required=True)
    parser.add_argument("--slow", action="store_true")
    parser.add_argument("--user-roots", action="store_true")
    parser.add_argument("--root", required=True)
    # Absolute server path where a session starts, like a server that does not chroot its users.
    parser.add_argument("--login-dir", default="/")
    # MLSD and MLST answer 500; LIST answers in the Unix "ls -l" format.
    parser.add_argument("--no-mlsd", action="store_true")
    # Only MLST answers 500: MLSD still works, and FEAT lists only MLSD.
    parser.add_argument("--no-mlst", action="store_true")
    parser.add_argument("--raw-percent-names", action="store_true")
    # FEAT does not list MFMT, and MFMT answers 500.
    parser.add_argument("--no-mfmt", action="store_true")
    # MLST and MLSD report no modify fact, and FEAT does not list it.
    parser.add_argument("--no-modify-fact", action="store_true")
    # Reported modify facts are this many seconds off; MFMT still sets the real time.
    parser.add_argument("--modify-offset", type=int, default=0)
    # FEAT lists MFMT, but every MFMT answers 550.
    parser.add_argument("--mfmt-fails", action="store_true")
    parser.add_argument("--command-log")
    args = parser.parse_args()
    with open(args.payload, "rb") as handle:
        payload = handle.read()
    server = Server(("127.0.0.1", 0), Handler)
    server.cert, server.key, server.slow = args.cert, args.key, args.slow
    server.no_mlsd, server.no_mlst, server.raw_percent_names = args.no_mlsd, args.no_mlst, args.raw_percent_names
    server.no_modify_fact, server.modify_offset = args.no_modify_fact, args.modify_offset
    server.no_mfmt, server.mfmt_fails = args.no_mfmt, args.mfmt_fails
    server.command_log = args.command_log
    server.user_roots = args.user_roots
    server.root = Path(args.root).resolve()
    server.root.mkdir(exist_ok=True)
    server.login_dir = posixpath.normpath("/" + args.login_dir.lstrip("/"))
    (server.root / server.login_dir.lstrip("/")).mkdir(parents=True, exist_ok=True)
    (server.root / "folder name").mkdir(exist_ok=True)
    (server.root / "payload file.txt").write_bytes(payload)
    # SIGUSR1 closes every open control connection, and its data connection.
    signal.signal(signal.SIGUSR1, server.drop_connections)
    print(f"READY {server.server_address[1]}", flush=True)
    try:
        server.serve_forever(poll_interval=0.1)
    except KeyboardInterrupt:
        pass
    finally:
        server.server_close()


if __name__ == "__main__":
    main()
