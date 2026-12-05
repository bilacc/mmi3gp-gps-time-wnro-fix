#!/usr/bin/env python3
"""Harman/Becker MMI 3G+ copie_scr.sh & g5_1.7.cfg PRNG XOR encoder/decoder.
Verified directly against MU9498 K0942 /bin/proc_scriptlauncher (VA 0x08041000..0x080410e4).
"""
import sys

def hb_prng_step(s: int) -> int:
    r = ((s >> 1) | ((s & 1) << 31)) & 0xFFFFFFFF
    r0 = (((r >> 16) & 0xFF) + r) & 0xFFFFFFFF
    r7 = (((r0 >> 8) & 0xFF) << 16) & 0xFFFFFFFF
    return (r0 - r7) & 0xFFFFFFFF

def crypt_copie_scr(data: bytes) -> bytes:
    # proc_scriptlauncher calls prng_init(0x001be3ac), which steps once to 0xff1cf1e3
    s = hb_prng_step(0x001be3ac)
    out = bytearray()
    for b in data:
        out.append(b ^ (s & 0xFF))
        s = hb_prng_step(s)
    return bytes(out)

if __name__ == "__main__":
    if len(sys.argv) != 3:
        print("Usage: python encode_copie_scr.py <input_file> <output_file>")
        sys.exit(1)
    raw = open(sys.argv[1], "rb").read()
    # Normalize CRLF -> LF only if plaintext shell script
    if raw.startswith(b"#!/"):
        raw = raw.replace(b"\r\n", b"\n")
    out = crypt_copie_scr(raw)
    open(sys.argv[2], "wb").write(out)
    print(f"Processed {len(raw)} bytes -> {sys.argv[2]}")
