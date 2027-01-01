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

def va2off(va):
    for s in secs:
        if s["addr"] and s["addr"] <= va < s["addr"] + s["size"]:
            return s["offset"] + (va - s["addr"])
    return None

FUNC = 0xa4a3e0
lo, hi = 0xa4a830, 0xa4ad00
start = va2off(lo)
code = data[start:start + (hi - lo)]

md = Cs(CS_ARCH_X86, CS_MODE_32)
for ins in md.disasm(code, lo):
    t = ""
    if ins.mnemonic.startswith("j"):
        t = "  -> %s" % ins.op_str
    print("%08x +%-5d %-14s %-7s %-24s%s" % (ins.address, ins.address - FUNC, ins.bytes.hex(), ins.mnemonic, ins.op_str, t))
