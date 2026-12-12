from datetime import datetime, timezone
from pathlib import Path
import struct
import sys

source = Path(sys.argv[1])
destination = Path(sys.argv[2])
image = bytearray(source.read_bytes())

def read(fmt, offset):
    return struct.unpack_from('>' + fmt, image, offset)
def write(fmt, offset, *values):
    struct.pack_into('>' + fmt, image, offset, *values)

volume_header = 33792
volume = volume_header - 1024
assert read('HH', volume_header) == (0x482b, 4)
block_size, block_count = read('II', volume_header + 40)
assert volume + block_size * block_count == len(image)
backup = len(image) - 1024
assert read('HH', backup) == (0x482b, 4)
timestamp = int((datetime(2026, 1, 1, tzinfo=timezone.utc) - datetime(1904,1,1,tzinfo=timezone.utc)).total_seconds())
for pos in (volume_header, backup):
    write('II', pos + 16, timestamp, timestamp)
    write('II', pos + 24, 0, 0)

catalog_size, _, extent_total = read('QII', volume_header + 272)
extents = [read('II', volume_header + 288 + i * 8) for i in range(8)]
used = [(start, length) for start, length in extents if length]
assert len(used) == 1 and used[0][1] == extent_total
start = volume + used[0][0] * block_size
node_size = read('H', start + 32)[0]
assert node_size > 0 and catalog_size % node_size == 0
counts = {'file': 0, 'folder': 0}
for offset in range(start, start + catalog_size, node_size):
    if image[offset + 8] != 0xff:
        continue
    record_count, = read('H', offset + 10)
    for i in range(record_count):
        key = offset + read('H', offset + node_size - 2 * (i + 1))[0]
        key_length, = read('H', key)
        record = key + 2 + key_length
        record_type, = read('H', record)
        if record_type not in (1, 2):
            continue
        name_length, = read('H', key + 6)
        name = bytes(image[key + 8:key + 8 + name_length * 2]).decode('utf-16-be')
        counts['folder' if record_type == 1 else 'file'] += 1
        write('IIIII', record + 12, timestamp, timestamp, timestamp, timestamp, 0)
        write('II', record + 32, 0, 0)
        image[record + 48:record + 80] = bytes(32)
        if name == 'Applications':
            assert record_type == 2 and read('H', record + 42)[0] & 0o170000 == 0o120000
            write('H', record + 42, 0o120755)
assert counts["file"] > 0 and counts["folder"] > 0
destination.write_bytes(image)
print('Normalized HFS records',counts)
