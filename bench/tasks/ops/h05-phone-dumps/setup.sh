python3 - <<'PY'
import os, struct

def ifd(entries, start):
    out, extra = struct.pack('<H', len(entries)), b''
    end = start + 2 + 12 * len(entries) + 4
    for tag, kind, value in entries:
        if kind == 2:
            data = value.encode() + b'\0'
            if len(data) > 4:
                out += struct.pack('<HHII', tag, 2, len(data), end + len(extra))
                extra += data
            else:
                out += struct.pack('<HHI', tag, 2, len(data)) + data.ljust(4, b'\0')
        else:
            out += struct.pack('<HHII', tag, kind, 1, value)
    return out + struct.pack('<I', 0) + extra

def jpeg(scene, model=None, when=None, offset=None):
    body = b'\xff\xd8'
    if model:
        sub = []
        if when:
            sub.append((0x9003, 2, when))
        if offset:
            sub.append((0x9011, 2, offset))
        first = ifd([(0x0110, 2, model), (0x8769, 4, 0)], 8)
        first = ifd([(0x0110, 2, model), (0x8769, 4, 8 + len(first))], 8)
        tiff = b'II*\0' + struct.pack('<I', 8) + first + ifd(sub, 8 + len(first))
        body += b'\xff\xe1' + struct.pack('>H', len(tiff) + 8) + b'Exif\0\0' + tiff
    text = scene.encode()
    return body + b'\xff\xfe' + struct.pack('>H', len(text) + 2) + text + b'\xff\xd9'

SAM, KIM, CAM = 'Example S3', 'Example K1', 'Example DSC 70'
P = [
  ('sam/IMG_0001.jpg', 'snow on the bikes', SAM, '2026:01:09 08:12:40', '+01:00'),
  ('sam/IMG_0002.jpg', 'cat in the laundry', SAM, '2026:03:31 23:58:02', '+02:00'),
  ('sam/IMG_0003.jpg', 'school play', SAM, '2026:06:18 19:04:11', '+02:00'),
  ('sam/IMG_0004.jpg', 'ramen counter', SAM, '2026:11:01 00:20:15', '+09:00'),
  ('sam/IMG_0005.jpg', 'temple stairs', SAM, '2026:11:05 09:41:00', '+09:00'),
  ('sam/IMG_0006.jpg', 'first slide of the deer park', SAM, '2026:11:07 14:02:33', '+09:00'),
  ('kim/IMG_0001.jpg', 'birthday cake', KIM, '2026:02:14 16:30:05', None),
  ('kim/IMG_0002.jpg', 'school play from the left', KIM, '2026:06:18 19:04:11', None),
  ('kim/IMG_0003.jpg', 'train window', KIM, '2026:10:28 07:15:49', None),
  ('kim/IMG_0004.jpg', 'second slide of the deer park', KIM, '2026:11:07 14:02:33', None),
  ('camera/DSC_0001.JPG', 'harbour test shot', CAM, '2025:01:18 11:03:27', None),
  ('camera/DSC_0002.JPG', 'frozen ditch', CAM, '2025:02:02 09:47:10', None),
  ('camera/DSC_0003.JPG', 'first crocus', CAM, '2025:03:15 13:20:00', None),
  ('camera/DSC_0004.JPG', 'kite on the dike', CAM, '2026:04:26 15:11:52', None),
  ('camera/DSC_0005.JPG', 'sandcastle', CAM, '2026:08:03 12:00:09', None),
  ('camera/DSC_0006.JPG', 'night market lanterns', CAM, '2026:10:31 18:45:30', None),
  ('camera/DSC_0007.JPG', 'bamboo path', CAM, '2026:11:02 01:12:05', None),
  ('camera/DSC_0008.JPG', 'mountain from the hotel', CAM, '2026:11:08 22:30:00', None),
  ('camera/DSC_0009.JPG', 'sinterklaas in town', CAM, '2026:11:21 14:05:44', None),
  ('sam/IMG-20260314-WA0003.jpg', 'class photo sent by a parent', None, None, None),
  ('kim/IMG-20260822-WA0011.jpg', 'neighbours barbecue', None, None, None),
  ('kim/IMG_20260505_101500.jpg', 'kite repair', KIM, '0000:00:00 00:00:00', None),
  ('kim/received_7741.jpg', 'a meme about bicycles', None, None, None),
  ('sam/scan_grandma.jpg', 'grandma as a girl, scanned', None, None, None),
]
for path, scene, model, when, off in P:
    os.makedirs('dumps/' + os.path.dirname(path), exist_ok=True)
    open('dumps/' + path, 'wb').write(jpeg(scene, model, when, off))
for src, dst in [('sam/IMG_0003.jpg', 'kim/IMG_0009.jpg'), ('kim/IMG_0001.jpg', 'sam/IMG_0042.jpg'), ('sam/scan_grandma.jpg', 'kim/scan_grandma.jpg'), ('camera/DSC_0004.JPG', 'sam/DSC_0004.JPG')]:
    open('dumps/' + dst, 'wb').write(open('dumps/' + src, 'rb').read())
PY
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
