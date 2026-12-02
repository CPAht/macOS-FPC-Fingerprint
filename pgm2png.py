#!/usr/bin/env python3
"""PGM (P5) -> PNG，放大以便查看。用法: pgm2png.py in.pgm out.png [scale]"""
import sys, zlib, struct

def read_pgm(path):
    with open(path, 'rb') as f:
        data = f.read()
    assert data[:2] == b'P5', 'not P5 pgm'
    i = 2
    fields = []
    while len(fields) < 3:
        while i < len(data) and data[i:i+1].isspace():
            i += 1
        if data[i:i+1] == b'#':
            while data[i:i+1] not in (b'\n', b''):
                i += 1
            continue
        j = i
        while j < len(data) and not data[j:j+1].isspace():
            j += 1
        fields.append(int(data[i:j]))
        i = j
    i += 1
    w, h, _maxv = fields
    return w, h, data[i:i + w * h]

def write_png(path, w, h, gray, scale=1):
    W, H = w * scale, h * scale
    rows = bytearray()
    for y in range(H):
        rows.append(0)  # filter none
        sy = y // scale
        line = gray[sy * w:(sy + 1) * w]
        if scale == 1:
            rows += line
        else:
            for x in range(W):
                rows.append(line[x // scale])
    def chunk(tag, payload):
        c = struct.pack('>I', len(payload)) + tag + payload
        return c + struct.pack('>I', zlib.crc32(tag + payload) & 0xffffffff)
    ihdr = struct.pack('>IIBBBBB', W, H, 8, 0, 0, 0, 0)
    with open(path, 'wb') as f:
        f.write(b'\x89PNG\r\n\x1a\n')
        f.write(chunk(b'IHDR', ihdr))
        f.write(chunk(b'IDAT', zlib.compress(bytes(rows), 9)))
        f.write(chunk(b'IEND', b''))

if __name__ == '__main__':
    src = sys.argv[1]
    dst = sys.argv[2] if len(sys.argv) > 2 else src.rsplit('.', 1)[0] + '.png'
    scale = int(sys.argv[3]) if len(sys.argv) > 3 else 6
    w, h, g = read_pgm(src)
    write_png(dst, w, h, g, scale)
    mn, mx = min(g), max(g)
    print(f'{dst}  {w}x{h} -> {w*scale}x{h*scale}  灰度 {mn}-{mx} 均值 {sum(g)//len(g)}')
