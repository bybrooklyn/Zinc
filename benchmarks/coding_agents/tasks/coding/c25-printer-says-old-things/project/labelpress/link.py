import errno, glob, os, select

from .errors import NoAccess, NotFound, PrinterError, UDEV_HINT


class NodeDevice:
    """A /dev/usb/lp or hidraw node."""

    def __init__(self, path):
        self.fd = os.open(path, os.O_RDWR | os.O_NONBLOCK)

    def write(self, data):
        return os.write(self.fd, data)

    def read(self, size, timeout):
        ready, _, _ = select.select([self.fd], [], [], timeout)
        if not ready:
            return b""
        try:
            return os.read(self.fd, size)
        except BlockingIOError:
            return b""

    def close(self):
        os.close(self.fd)


def find(pattern="/dev/hidraw*"):
    return sorted(glob.glob(pattern))


def classify(e, path):
    if e.errno == errno.EPERM:
        return NoAccess("%s: %s (%s)" % (path, e.strerror, UDEV_HINT))
    if e.errno in (errno.ENOENT, errno.ENODEV, errno.ENXIO):
        return NotFound("%s is not there (unplugged?)" % path)
    return PrinterError("%s: %s" % (path, e.strerror))


class Link:
    def __init__(self, path, opener=NodeDevice):
        self.path = path
        try:
            self.dev = opener(path)
        except OSError as e:
            raise classify(e, path)

    def write(self, data):
        try:
            return self.dev.write(data)
        except OSError as e:
            raise classify(e, self.path)

    def read(self, size=32, timeout=0.2):
        try:
            return self.dev.read(size, timeout)
        except OSError as e:
            raise classify(e, self.path)

    def close(self):
        self.dev.close()
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
