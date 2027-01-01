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
md = Cs(CS_ARCH_X86, CS_MODE_32)
FUNC = 0x6f22a0
o = va2off(FUNC)
for ins in md.disasm(data[o:o+120], FUNC):
    print("%08x %-12s %-7s %s" % (ins.address, ins.bytes.hex(), ins.mnemonic, ins.op_str))
