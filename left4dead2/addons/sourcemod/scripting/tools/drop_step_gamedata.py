import io

path = r"C:\Users\Administrator\Documents\GitHub\L4D2-Plugins\编译环境\gamedata\spawn_infected_nolimit.txt"
with io.open(path, "r", encoding="utf-8", newline="") as f:
    lines = f.readlines()

# 1-indexed ranges to drop: Keys 里的两条签名 + 前面的注释空行；Addresses 里的两条 + 注释
ranges = [(112, 131), (233, 244)]
assert "GetStepHeight() const" in lines[111], lines[111]
assert "PlayerLocomotion::GetStepHeight" not in lines[131], lines[131]
assert lines[232].strip() == "", repr(lines[232])
assert lines[243].strip() == "}", repr(lines[243])

for a, b in sorted(ranges, reverse=True):
    del lines[a - 1:b]

with io.open(path, "w", encoding="utf-8", newline="") as f:
    f.writelines(lines)
print("ok")
