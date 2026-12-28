python3 - <<'PY'
import math, os, struct
os.makedirs('samples', exist_ok=True)

def chunk(name, body):
    return name + struct.pack('<I', len(body)) + body + b'\0' * (len(body) & 1)

def tone(n, ch, level):
    for i in range(n):
        for c in range(ch):
            yield level * math.sin(2 * math.pi * (220 + 110 * c) * i / 16000) * (0.3 + 0.7 * i / n)

def pcm(values, bits):
    if bits == 'f':
        return b''.join(struct.pack('<f', v) for v in values)
    if bits == 8:
        return bytes(int(round(v * 127)) + 128 for v in values)
    full = (1 << (bits - 1)) - 1
    return b''.join(int(round(v * full)).to_bytes(bits // 8, 'little', signed=True) for v in values)

def fmt(ch, bits, ext=False):
    tag, b = (3, 32) if bits == 'f' else (1, bits)
    head = struct.pack('<HHIIHH', 0xFFFE if ext else tag, ch, 16000, 16000 * ch * b // 8, ch * b // 8, b)
    if ext:
        head += struct.pack('<HHIH', 22, b, 3 if ch == 2 else 4, tag) + b'\0\0\0\0\x10\0\x80\0\0\xaa\0\x38\x9b\x71'
    return chunk(b'fmt ', head)

def bext(text):
    return chunk(b'bext', text.encode().ljust(256, b'\0') + b'recorder'.ljust(32, b'\0') + b'\0' * 314)

def write(name, chunks, cut=0):
    body = b'WAVE' + b''.join(chunks)
    data = b'RIFF' + struct.pack('<I', len(body)) + body
    with open('samples/' + name, 'wb') as f:
        f.write(data[:len(data) - cut])

write('take1-voice.wav', [bext('interview 41, take 1'), fmt(1, 24, True), chunk(b'data', pcm(tone(8000, 1, 0.4), 24))])
write('take2-room.wav', [fmt(2, 'f'), chunk(b'LIST', b'INFOICMT\x05\0\0\0room\0\0'), chunk(b'JUNK', b'x' * 27), chunk(b'data', pcm(tone(8000, 2, 0.25), 'f'))])
write('take3-battery.wav', [bext('interview 41, take 3'), fmt(2, 24), chunk(b'data', pcm(tone(16000, 2, 0.5), 24))], cut=50001)
write('tape-1987.wav', [fmt(1, 8), chunk(b'data', pcm(tone(4000, 1, 0.6), 8))])
write('old-2009.wav', [fmt(2, 16), chunk(b'data', pcm(tone(4000, 2, 0.5), 16))])
PY
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
