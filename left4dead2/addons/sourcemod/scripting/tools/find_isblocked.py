import struct
from capstone import *

path = r"F:\迅雷下载\server_srv.so"
data = open(path, "rb").read()

e_shoff = struct.unpack_from("<I", data, 0x20)[0]
e_shentsize = struct.unpack_from("<H", data, 0x2E)[0]
e_shnum = struct.unpack_from("<H", data, 0x30)[0]
secs = []
for i in range(e_shnum):
    off = e_shoff + i * e_shentsize
    name, typ, flags, addr, offset, size, link, info, align, entsize = struct.unpack_from("<IIIIIIIIII", data, off)
    secs.append(dict(addr=addr, offset=offset, size=size))

FUNC = 0xa4a3e0
FSIZE = 2153
TARGETS = {0x6f22a0: "CNavArea::IsBlocked", 0x6e9240: "IsBlocked.part"}

def va2off(va):
    for s in secs:
        if s["addr"] and s["addr"] <= va < s["addr"] + s["size"]:
            return s["offset"] + (va - s["addr"])
    return None

start = va2off(FUNC)
code = data[start:start + FSIZE]

found = []
for i in range(len(code) - 5):
    if code[i] == 0xE8:
        rel = struct.unpack_from("<i", code, i + 1)[0]
        tgt = FUNC + i + 5 + rel
        if tgt in TARGETS:
            found.append((i, tgt))

print("calls to IsBlocked inside CanZombieSpawnHere:")
for off, tgt in found:
    print("  +0x%x (file %08x) -> %s %08x" % (off, FUNC + off, TARGETS[tgt], tgt))

md = Cs(CS_ARCH_X86, CS_MODE_32)
for off, tgt in found:
    lo = max(0, off - 48)
    hi = min(len(code), off + 40)
    print("\n--- disasm around +0x%x ---" % off)
    for ins in md.disasm(code[lo:hi], FUNC + lo):
        mark = " <<<" if ins.address == FUNC + off else ""
        print("  %08x  %-24s %s %s%s" % (ins.address, ins.bytes.hex(), ins.mnemonic, ins.op_str, mark))
