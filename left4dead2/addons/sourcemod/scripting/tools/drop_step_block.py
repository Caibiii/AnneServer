import io, sys

path = r"C:\Users\Administrator\Documents\GitHub\L4D2-Plugins\编译环境\infected_control.sp"
with io.open(path, "r", encoding="utf-8", newline="") as f:
    lines = f.readlines()

start = None
end = None
for i, ln in enumerate(lines):
    if start is None and ln.startswith("// ===== 特感迈坎高度"):
        start = i
    if start is not None and ln.startswith("// bool ZombieManager::CanZombieSpawnHere"):
        end = i
        break

if start is None or end is None:
    print("marker not found", start, end)
    sys.exit(1)

print("deleting lines %d..%d" % (start + 1, end))
del lines[start:end]

with io.open(path, "w", encoding="utf-8", newline="") as f:
    f.writelines(lines)
print("ok")
