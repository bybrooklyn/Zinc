"""Pi-Bolt: takes Pi's arguments and prints Pi's events. ZBENCH_PI_BOLT names its program (in the folder `app`)."""
import os
from . import pi
from .base import OPT, shared


class H(pi.H):
    name, program = 'pi-bolt', 'pi-bolt'

    def ro(self):
        d = os.path.dirname(self.path)
        return [(self.path, OPT + '/' + os.path.basename(self.path))] if shared(d) else [(d, OPT)]

    def exe(self):
        return OPT + '/' + os.path.basename(self.path)
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
