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
FUNC, SIZE = 0xa4a3e0, 2153
md = Cs(CS_ARCH_X86, CS_MODE_32)
ins_list = list(md.disasm(data[va2off(FUNC):va2off(FUNC)+SIZE], FUNC))
print("total insns", len(ins_list))
print("== 所有 jump 到 0xa4a748(拒绝) 的点 ==")
for i in ins_list:
    if i.mnemonic.startswith("j") and i.op_str == "0xa4a748":
        print("  +%-5d %08x  %-8s %s" % (i.address-FUNC, i.address, i.mnemonic, i.op_str))
print("== 所有 jump 到 0xa4a74a(返回 edi) 的点 ==")
for i in ins_list:
    if i.mnemonic.startswith("j") and i.op_str == "0xa4a74a":
        print("  +%-5d %08x  %-8s %s" % (i.address-FUNC, i.address, i.mnemonic, i.op_str))
print("== 所有写 edi 的点 ==")
for i in ins_list:
    if "edi" in i.op_str and i.mnemonic in ("mov","xor","or","and","sub","add"):
        print("  +%-5d %08x  %-8s %s %-22s %s" % (i.address-FUNC, i.address, i.bytes.hex(), i.mnemonic, i.op_str, ""))
