"""Just enough WAV for us."""
import struct
from array import array

HEADER = 44


class Sound:
    def __init__(self, rate, channels, bits, samples):
        self.rate, self.channels, self.bits, self.samples = rate, channels, bits, samples

    @property
    def frames(self):
        return len(self.samples) // self.channels

    @property
    def seconds(self):
        return self.frames / self.rate


def load(path):
    with open(path, 'rb') as f:
        head = f.read(HEADER)
        if head[:4] != b'RIFF' or head[8:12] != b'WAVE':
            raise ValueError(f'{path}: not a WAV file')
        fmt, channels, rate = struct.unpack_from('<HHI', head, 20)
        bits, = struct.unpack_from('<H', head, 34)
        if fmt != 1:
            raise ValueError(f'{path}: compressed files are not supported')
        size, = struct.unpack_from('<I', head, 40)
        data = f.read(size)
    samples = array('h')
    samples.frombytes(data[:len(data) // 2 * 2])
    return Sound(rate, channels, bits, samples)


def save(path, s):
    data = s.samples.tobytes()
    block = s.channels * s.bits // 8
    with open(path, 'wb') as f:
        f.write(struct.pack('<4sI4s4sIHHIIHH4sI', b'RIFF', 36 + len(data), b'WAVE', b'fmt ', 16, 1, s.channels,
                            s.rate, s.rate * block, block, s.bits, b'data', len(data)))
        f.write(data)
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
