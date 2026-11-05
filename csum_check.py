#!/usr/bin/env python3
# Compare the CHECKSUM_COMPLETE value mlx5e put in skb->csum with the
# ones' complement sum of the bytes it should cover (skb->data .. end,
# i.e. outer IP header to end of frame, as seen at napi_gro_receive).
#
# input: bpftrace lines "csum <hex> data <%r buffer>"
# usage: csum_check.py csum.txt

import re
import sys

def parse_r(s):
    # bpftrace %r: printable bytes as-is, others as \xNN
    # plus C-style escapes (\n, \t, ...) for some control bytes
    esc = {'n': 10, 't': 9, 'r': 13, '0': 0, 'a': 7, 'b': 8, 'f': 12,
           'v': 11, '\\': 92, '"': 34, "'": 39}
    out = bytearray()
    i = 0
    while i < len(s):
        if s[i] == '\\' and s[i + 1] == 'x':
            out.append(int(s[i + 2:i + 4], 16))
            i += 4
        elif s[i] == '\\' and s[i + 1] in esc:
            out.append(esc[s[i + 1]])
            i += 2
        else:
            out.append(ord(s[i]))
            i += 1
    return bytes(out)

def ocsum(b):
    if len(b) % 2:
        b += b'\0'
    s = 0
    for i in range(0, len(b), 2):
        s += (b[i] << 8) | b[i + 1]
    while s >> 16:
        s = (s & 0xffff) + (s >> 16)
    return s

def fold32(x):
    while x >> 16:
        x = (x & 0xffff) + (x >> 16)
    return x

def swap16(x):
    return ((x & 0xff) << 8) | (x >> 8)

for line in open(sys.argv[1]):
    m = re.match(r'csum (\w+) data (.*)$', line.rstrip('\n'))
    if not m:
        continue
    # skb->csum is in CPU (little endian) byte order; ocsum() is big endian
    hw = swap16(fold32(int(m.group(1), 16)))
    pkt = parse_r(m.group(2))
    ihl = (pkt[0] & 0xf) * 4
    sport = int.from_bytes(pkt[ihl:ihl + 2], 'big')
    ucsum = int.from_bytes(pkt[ihl + 6:ihl + 8], 'big')
    inner = ihl + 8 + 8 + 14
    want = ocsum(pkt)
    inner_only = ocsum(pkt[inner:])
    if hw == want:
        verdict = "OK"
    elif hw == inner_only:
        verdict = "MISMATCH (= inner-only)"
    else:
        verdict = "MISMATCH"
    print("len %3d sport %5d udp_csum %#06x  hw %#06x  want %#06x  inner-only %#06x  %s" %
          (len(pkt), sport, ucsum, hw, want, inner_only, verdict))
