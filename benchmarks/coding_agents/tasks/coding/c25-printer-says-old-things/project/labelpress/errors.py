class PrinterError(Exception):
    code = "error"


class NotFound(PrinterError):
    code = "not-found"


class NoAccess(PrinterError):
    code = "no-access"


class NoReply(PrinterError):
    code = "no-reply"


class BadReply(PrinterError):
    code = "bad-reply"


UDEV_HINT = "your user may not open the printer: install udev/60-labelpress.rules, then plug it in again"
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
