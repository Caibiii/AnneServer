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
code = bytearray(data[va2off(FUNC):va2off(FUNC) + SIZE])

NOP = [0x90]
patches = [
    # (offset, 期望字节, 新字节, 说明)
    (598,  [0x80,0x7D,0xCB,0x00,0x0F,0x85,0x30,0x01,0x00,0x00], None, "hull 门（28 字节整段 nop）"),
    (39,   [0x89,0xC7], [0x31,0xFF], "转场 edi 清零"),
    (41,   [0x0F,0x85,0x39,0x03,0x00,0x00], [0x90]*6, "转场 拒绝跳转"),
    (52,   [0x0F,0x85,0x46,0x03,0x00,0x00], [0x90]*6, "区域 +0x54 bit0"),
    (687,  [0x0F,0x84,0xB3,0x00,0x00,0x00], [0x90]*6, "职业 z==9"),
    (721,  [0x83,0xF8,0x07,0x75,0x42], [0xE9,0x42,0x00,0x00,0x00], "职业特判整块 → 放行"),
    (835,  [0x74,0x23], [0x90,0x90], "区域 NO_HOSTAGES 0x800"),
    (860,  [0x0F,0x85,0xEE,0x00,0x00,0x00], [0xE9,0xEF,0x00,0x00,0x00,0x90], "区域 AVOID 0x80 / TankRun"),
    (1133, [0x0F,0x85,0xF5,0xFE,0xFF,0xFF], [0x90]*6, "CNavArea::IsBlocked"),
    (1155, [0x89,0xC7], [0x31,0xFF], "僵尸边界 edi 清零"),
    (1157, [0x0F,0x85,0xDD,0xFE,0xFF,0xFF], [0x90]*6, "僵尸边界 拒绝跳转"),
    (1233, [0x0F,0x87,0x93,0xFE,0xFF,0xFF], [0x90]*6, "遮挡区 nav_obscure_range"),
    (1442, [0xE8,0x09,0x70,0xE6,0xFF], [0x31,0xC0,0x90,0x90,0x90], "最高视线探针"),
    (1489, [0x0F,0x84,0x91,0xFD,0xFF,0xFF], [0x0F,0x84,0xC8,0xFC,0xFF,0xFF], "空指针：可见路径 area==0"),
    (1648, [0x0F,0x84,0xF2,0xFC,0xFF,0xFF], [0x0F,0x84,0x7E,0x00,0x00,0x00], "空指针：扫描区==0"),
    (1774, [0x0F,0x87,0x74,0xFC,0xFF,0xFF], [0x90]*6, "安全距离 z_spawn_safety_range"),
]

ok = True
for off, expect, repl, desc in patches:
    got = list(code[off:off + len(expect)])
    if got != expect:
        print("!! %-28s +%-5d 字节不符: %s" % (desc, off, " ".join("%02X" % b for b in got)))
        ok = False
        continue
    if off == 598:
        repl = [0x90] * 28
    code[off:off + len(repl)] = bytes(repl)
    print("   %-28s +%-5d -> %s" % (desc, off, " ".join("%02X" % b for b in repl)))

print("\n全部期望字节匹配:", ok)

md = Cs(CS_ARCH_X86, CS_MODE_32)
ins = list(md.disasm(bytes(code), FUNC))
print("补丁后反汇编指令数:", len(ins), "覆盖字节:", ins[-1].address + ins[-1].size - FUNC)

targets = {}
for i in ins:
    if i.mnemonic.startswith("j") and i.op_str.startswith("0x"):
        targets.setdefault(int(i.op_str, 16), []).append(i.address)

bad = [t for t in targets if not (FUNC <= t < FUNC + SIZE)]
print("跳转目标越界:", bad if bad else "无")

# 从入口可达性
reach, stack = set(), [FUNC]
addr2i = {i.address: i for i in ins}
while stack:
    a = stack.pop()
    if a in reach or a not in addr2i:
        continue
    reach.add(a)
    i = addr2i[a]
    nxt = a + i.size
    if i.mnemonic == "ret":
        continue
    if i.mnemonic == "jmp":
        if i.op_str.startswith("0x"):
            stack.append(int(i.op_str, 16))
        continue
    if i.mnemonic.startswith("j"):
        if i.op_str.startswith("0x"):
            stack.append(int(i.op_str, 16))
        stack.append(nxt)
        continue
    stack.append(nxt)

print("\n可达指令数:", len(reach), "/", len(ins))
dead = [i.address for i in ins if i.address not in reach]
print("不可达区间起点:", ["+%d" % (d - FUNC) for d in dead])

# 可达的“拒绝”跳转（目标 0xa4a748）与“返回 edi”跳转（0xa4a74a）
print("\n可达的拒绝跳转:")
for i in ins:
    if i.address in reach and i.mnemonic.startswith("j") and i.op_str == "0xa4a748":
        print("   +%-5d %-6s %s" % (i.address - FUNC, i.mnemonic, i.op_str))
print("可达的返回跳转:")
for i in ins:
    if i.address in reach and i.mnemonic.startswith("j") and i.op_str == "0xa4a74a":
        print("   +%-5d %-6s %s" % (i.address - FUNC, i.mnemonic, i.op_str))

