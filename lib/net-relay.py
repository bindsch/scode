"""Relay one loopback port inside a network-less sandbox to a Unix socket.

Usage: net-relay.py PORT SOCKET LC_CTYPE_STATE -- COMMAND [ARG...]

Linux `scode --no-net --net-proxy-port PORT --net-proxy-socket SOCKET` runs
this inside the bubblewrap network namespace, whose only interface is its
own loopback. The script listens on 127.0.0.1:PORT, forwards each
connection to SOCKET (a socket of the caller's proxy, bound into the
sandbox), and then executes COMMAND. The relay runs as a detached
grandchild in its own session, and COMMAND keeps this process's PID. When
this process is PID 1 of the sandbox's PID namespace, the orphaned relay is
reparented to it, so COMMAND then has one child it did not start. The
sandbox's PID namespace ends the relay with the sandbox.

An error the relay itself sees on a connection (a failed read or write on
either side) is passed to the sandboxed client as a TCP reset, never as a
clean end of stream. A Unix socket has no reset, in either direction:
toward SOCKET an error is an ordinary close, and a listener behind SOCKET
that dies mid-reply reaches the relay, and so the client, as a clean end
of stream. The protocol spoken through the relay must therefore not treat
end of stream as the end of a message (an HTTP proxy request and a TLS
stream do not).

COMMAND runs only after the relay reported that it is serving: a relay
that cannot start (a failed fork, no descriptor for /dev/null) ends the
launch with status 125. LC_CTYPE_STATE is `unset` or `set:<value>`, the
caller's LC_CTYPE: the interpreter rewrites a C locale to C.UTF-8 at
startup, and COMMAND must get the environment the caller supplied.
"""

import errno
import fcntl
import os
import shutil
import signal
import socket
import struct
import sys
import threading
import time

BUFFER = 65536
ACCEPT_RETRY_SECONDS = 0.05
CONNECT_SECONDS = 10


def reset(connection):
    """End a connection after an error.

    TCP (the sandboxed client): a reset. The receive side is shut down
    first, which sends nothing and wakes the other direction's thread if it
    is blocked in recv; the send side is never shut down, since that would
    put a clean end of stream on the wire ahead of the reset.
    Unix (the caller's socket): there is no reset, so a full shutdown and
    a close."""
    unix = connection.family == socket.AF_UNIX
    steps = [lambda: connection.shutdown(socket.SHUT_RDWR if unix else socket.SHUT_RD)]
    if not unix:
        steps.append(lambda: connection.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack("ii", 1, 0)))
    steps.append(connection.close)
    for step in steps:
        try:
            step()
        except OSError:
            pass


class Relayed:
    """One client connection and its upstream. `lock` orders the two ways a
    direction can end: a clean half-close and the abort of the whole
    connection. The abort runs once, so no descriptor is closed twice (a
    closed number may already belong to a newer connection)."""

    def __init__(self, client, upstream):
        self.client, self.upstream = client, upstream
        self.lock = threading.Lock()
        self.aborted = False
        self.finished = 0

    def abort(self):
        with self.lock:
            if self.aborted:
                return
            self.aborted = True
            reset(self.client)
            reset(self.upstream)

    def end_cleanly(self, source, sink):
        """Pass a clean end of stream on, unless the connection was aborted:
        after an abort nothing clean is sent to the client."""
        with self.lock:
            if self.aborted:
                return
            for end, how in ((sink, socket.SHUT_WR), (source, socket.SHUT_RD)):
                try:
                    end.shutdown(how)
                except OSError:
                    pass
            # Both directions ended cleanly: release the descriptors. A
            # connection kept open after its end would count against the
            # relay's descriptor limit for the life of the sandbox.
            self.finished += 1
            if self.finished == 2:
                for end in (self.client, self.upstream):
                    try:
                        end.close()
                    except OSError:
                        pass

    def pump(self, source, sink):
        try:
            while True:
                data = source.recv(BUFFER)
                if not data:
                    break
                sink.sendall(data)
        except OSError:
            self.abort()
            return
        self.end_cleanly(source, sink)


def serve(listener, path):
    """Accept forever. No failure of one connection ends the relay; a
    failing accept (no descriptor left) waits before the next attempt."""
    while True:
        client = upstream = relayed = None
        try:
            client, _ = listener.accept()
            upstream = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            # A full backlog must not stall the accept loop for other clients.
            upstream.settimeout(CONNECT_SECONDS)
            upstream.connect(path)
            upstream.settimeout(None)
            relayed = Relayed(client, upstream)
            threading.Thread(target=relayed.pump, args=(client, upstream), daemon=True).start()
            threading.Thread(target=relayed.pump, args=(upstream, client), daemon=True).start()
            # The threads own the connection now; the loop keeps no reference.
            relayed = client = upstream = None
        except (OSError, RuntimeError):
            accepted = client is not None
            for connection in (client, upstream):
                if connection is not None:
                    reset(connection)
            client = upstream = None
            if not accepted:
                time.sleep(ACCEPT_RETRY_SECONDS)


def above_stdio(descriptor):
    """Return the descriptor, moved to 3 or higher when the caller left a
    standard descriptor closed and the kernel handed out its number. The
    relay later replaces 0, 1 and 2 in its own process only."""
    if descriptor > 2:
        return descriptor
    moved = fcntl.fcntl(descriptor, fcntl.F_DUPFD, 3)
    os.close(descriptor)
    return moved


def main(argv):
    if len(argv) < 6 or argv[4] != "--" or not (argv[3] == "unset" or argv[3].startswith("set:")):
        sys.stderr.write("scode: net-relay: usage: PORT SOCKET LC_CTYPE_STATE -- COMMAND [ARG...]\n")
        return 125
    if not (argv[1].isdigit() and len(argv[1]) <= 5 and 0 < int(argv[1]) <= 65535):
        sys.stderr.write("scode: net-relay: usage: PORT SOCKET LC_CTYPE_STATE -- COMMAND [ARG...]\n")
        return 125
    port, path, locale_state, command = int(argv[1]), argv[2], argv[3], argv[5:]
    try:
        listener = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        listener = socket.socket(fileno=above_stdio(listener.detach()))
        listener.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        listener.bind(("127.0.0.1", port))
        listener.listen(128)
    except OSError as error:
        sys.stderr.write(f"scode: net-relay: cannot listen on 127.0.0.1:{port}: {error}\n")
        return 125
    try:
        ready_read, ready_write = (above_stdio(end) for end in os.pipe())
        child = os.fork()
    except OSError as error:
        sys.stderr.write(f"scode: net-relay: cannot start the relay: {error}\n")
        return 125
    if child == 0:
        try:
            os.close(ready_read)
            if os.fork() != 0:
                os._exit(0)
            os.setsid()
            null = os.open(os.devnull, os.O_RDWR)
            for descriptor in (0, 1, 2):
                os.dup2(null, descriptor)
            os.close(null)
            os.write(ready_write, b"1")
            os.close(ready_write)
        except OSError:
            os._exit(1)
        serve(listener, path)
        os._exit(0)
    os.close(ready_write)
    os.waitpid(child, 0)
    # One byte from the relay itself; an empty read means it never served.
    ready = os.read(ready_read, 1)
    os.close(ready_read)
    listener.close()
    if ready != b"1":
        sys.stderr.write("scode: net-relay: the relay did not start; the command was not run\n")
        return 125
    if locale_state == "unset":
        os.environ.pop("LC_CTYPE", None)
    else:
        os.environ["LC_CTYPE"] = locale_state[len("set:"):]
    # The interpreter ignores SIGPIPE and SIGXFSZ and handles SIGINT; the
    # command starts with the defaults, as it does on scode's launch path
    # without the relay, which restores the same defaults before the engine.
    for name in ("SIGPIPE", "SIGXFSZ", "SIGINT"):
        if hasattr(signal, name):
            signal.signal(getattr(signal, name), signal.SIG_DFL)
    try:
        try:
            os.execvp(command[0], command)
        except OSError as error:
            # libc's execvp, which bubblewrap uses without the relay, runs
            # an executable file with no interpreter line through /bin/sh.
            if error.errno != errno.ENOEXEC:
                raise
            # The file execvp found: a bare name is looked up on PATH again,
            # since /bin/sh would read a bare name from the working directory.
            script = command[0] if "/" in command[0] else shutil.which(command[0])
            if script is None:
                raise
            os.execv("/bin/sh", ["/bin/sh", script, *command[1:]])
    except OSError as error:
        sys.stderr.write(f"scode: net-relay: cannot run {command[0]}: {error}\n")
        return 127 if isinstance(error, FileNotFoundError) else 126


if __name__ == "__main__":
    sys.exit(main(sys.argv))
