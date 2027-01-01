import struct
from capstone import *

path = r"F:\迅雷下载\server_srv.so"
data = open(path, "rb").read()

e_shoff = struct.unpack_from("<I", data, 0x20)[0]
e_shentsize = struct.unpack_from("<H", data, 0x2E)[0]
e_shnum = struct.unpack_from("<H", data, 0x30)[0]
e_shstrndx = struct.unpack_from("<H", data, 0x32)[0]
secs = []
for i in range(e_shnum):
    off = e_shoff + i * e_shentsize
    name, typ, flags, addr, offset, size, link, info, align, entsize = struct.unpack_from("<IIIIIIIIII", data, off)
    secs.append(dict(name=name, typ=typ, addr=addr, offset=offset, size=size, link=link))

sym_by_addr = {}
for s in secs:
    if s["typ"] == 2:
        strtab = secs[s["link"]]
        for i in range(s["size"] // 16):
            nm, value, size, info, other, shndx = struct.unpack_from("<IIIBBH", data, s["offset"] + i * 16)
            if nm == 0 or value == 0:
                continue
            e = data.index(b"\x00", strtab["offset"] + nm)
            sym_by_addr.setdefault(value, data[strtab["offset"] + nm:e].decode("latin1"))

def va2off(va):
    for s in secs:
        if s["addr"] and s["addr"] <= va < s["addr"] + s["size"]:
            return s["offset"] + (va - s["addr"])
    return None

FUNC = 0xa4a3e0
FSIZE = 2153
start = va2off(FUNC)
code = data[start:start + FSIZE]

md = Cs(CS_ARCH_X86, CS_MODE_32)
md.detail = True
out = []
for ins in md.disasm(code, FUNC):
    note = ""
    if ins.mnemonic == "call" and ins.op_str.startswith("0x"):
        tgt = int(ins.op_str, 16)
        note = "  ; " + sym_by_addr.get(tgt, "?")
    out.append("%08x %-14s %-7s %-28s%s" % (FUNC + ins.address - FUNC, ins.bytes.hex(), ins.mnemonic, ins.op_str, note))

with open(r"C:\Users\Administrator\Documents\GitHub\L4D2-Plugins\编译环境\tools\dump_czsh.txt", "w", encoding="utf-8") as f:
    f.write("\n".join(out))
print("lines", len(out))
