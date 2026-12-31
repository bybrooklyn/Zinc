"""door.py PORT SOCKET COMMAND...: runs inside the box, which has no network. Whoever connects to 127.0.0.1:PORT there
reaches the runner's meter through the socket file, and so the model. Then COMMAND takes this process's place."""
import os, socket, sys, threading


def pump(a, b):
    try:
        while d := a.recv(65536):
            b.sendall(d)
    except OSError:
        pass
    for s, how in ((b, socket.SHUT_WR), (a, socket.SHUT_RD)):
        try:
            s.shutdown(how)
        except OSError:
            pass


def serve(l, path):
    while True:
        c, _ = l.accept()
        u = socket.socket(socket.AF_UNIX)
        try:
            u.connect(path)
        except OSError:
            c.close()
            continue
        c.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        for x, y in ((c, u), (u, c)):
            threading.Thread(target=pump, args=(x, y), daemon=True).start()


if __name__ == '__main__':
    port, path, cmd = int(sys.argv[1]), sys.argv[2], sys.argv[3:]
    l = socket.create_server(('127.0.0.1', port))
    if os.fork() == 0:
        n = os.open(os.devnull, os.O_RDWR)
        for fd in (0, 1, 2):
            os.dup2(n, fd)
        serve(l, path)
    l.close()
    os.execvp(cmd[0], cmd)
