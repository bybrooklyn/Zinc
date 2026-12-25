"""PiG: Pi written again in Go. Pi's arguments and events, its files in ~/.pig. ZBENCH_PIG names its program."""
from . import pi
from .base import Harness


class H(pi.H):
    name, program, cloud = 'pig', 'pig', True
    own = ('.pig', '.pi')
    home, prefix = '.pig/agent/', 'PIG_'

    def ro(self):
        return Harness.ro(self)

    def exe(self):
        return Harness.exe(self)

    def version(self):
        return ['bash', '-c', f'{self.exe()} version | tr "\\n" " "']
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
