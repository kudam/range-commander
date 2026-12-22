"""Minimal virtual SFTP v3 subsystem for the loopback sshd."""
import struct
import sys

reader = sys.stdin.buffer
writer = sys.stdout.buffer


def uint(value):
    return struct.pack(">I", value)


def string(data):
    return uint(len(data)) + data


def reply(kind, payload):
    writer.write(string(bytes([kind]) + request_id + payload))
    writer.flush()


def status(code):
    reply(101, uint(code) + string(b"untrusted reason") + string(b""))


while True:
    header = reader.read(4)
    if not header:
        break
    size, = struct.unpack(">I", header)
    packet = reader.read(size)
    kind, request_id = packet[0], packet[1:5]
    if kind == 1:  # INIT, version 3 in place of request id
        extension = string(b"posix-rename@openssh.com") + string(b"1")
        reply(2, extension if "rename" in sys.argv else b"")
        continue
    length, = struct.unpack_from(">I", packet, 5)
    name = packet[9:9 + length].split(b"/")[-1]
    if kind in (3, 11):  # OPEN, OPENDIR: basename as handle
        reply(102, string(name or b"root"))
    elif kind in (7, 8, 17):  # LSTAT, FSTAT, STAT
        if name == b"4":
            status(2)
        else:
            mode = 0o100644 if name else 0o40755
            reply(105, uint(5) + struct.pack(">QI", 4194304, mode))
    elif kind == 12:  # READDIR
        status(1)
    elif kind == 200 or name == b"short":
        reply(101, b"\0")
    elif kind == 14:  # MKDIR
        status(int(name))
    elif kind in (5, 6):  # READ, WRITE
        offset, count = struct.unpack_from(">QI", packet, 9 + length)
        if offset >= 65536:
            status(int(name.split(b"-")[0]))
        elif kind == 5:
            reply(103, string(bytes(count)))
        else:
            status(0)
    elif kind == 4:  # CLOSE
        if not name.endswith(b"-silent"):
            status(4 if name.endswith(b"-reject") else 0)
    else:
        status(8)
