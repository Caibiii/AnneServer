import re, sys

def parse(path):
    s = open(path, encoding="utf-8-sig").read()
    out, i, n = [], 0, len(s)
    while i < n:
        c = s[i]
        if c in " \t\r\n":
            i += 1
            continue
        if s.startswith("//", i):
            j = s.find("\n", i)
            i = n if j < 0 else j + 1
            continue
        if c == '"':
            j = i + 1
            buf = []
            while j < n and s[j] != '"':
                if s[j] == "\\":
                    buf.append(s[j:j+2]); j += 2; continue
                buf.append(s[j]); j += 1
            out.append(("str", "".join(buf)))
            i = j + 1
            continue
        if c == "{":
            out.append(("{", None)); i += 1; continue
        if c == "}":
            out.append(("}", None)); i += 1; continue
        raise SystemExit("unexpected char %r at %d" % (c, i))
    return out

def tree(tokens):
    pos = [0]
    def walk():
        d = {}
        while pos[0] < len(tokens):
            t, v = tokens[pos[0]]
            if t == "}":
                pos[0] += 1
                return d
            if t != "str":
                raise SystemExit("expect key, got %r" % (t,))
            pos[0] += 1
            if pos[0] < len(tokens) and tokens[pos[0]][0] == "{":
                pos[0] += 1
                d[v] = walk()
            else:
                d[v] = tokens[pos[0]][1]
                pos[0] += 1
        return d
    return walk()

path = sys.argv[1]
root = tree(parse(path))
gd = root["Games"]["left4dead2"]
print("sections:", list(gd.keys()))
addr = gd.get("Addresses", {})
sig = gd.get("Signatures", {})
print("\nAddresses:", len(addr))
for k, v in addr.items():
    if isinstance(v, dict) and "linux" in v and isinstance(v["linux"], dict):
        print("  %-52s offset=%-5s sig=%s read=%s" % (k, v["linux"].get("offset", "-"), v["linux"].get("signature", "-"), v.get("read", "-")))
    else:
        print("  %-52s %s" % (k, v))
print("\nSignatures:", len(sig))
for k in sig:
    print("  " + k)

need_addr = ["ZombieManager::CanZombieSpawnHere::" + s for s in
             ["TransEDI","TransJmp","AreaFlag54","HullCheck","ClassNone","ClassBypass","AreaAttrSafe",
              "AreaAvoid","IsBlocked","BorderEDI","BorderJmp","ObscureRange","TopProbe","NullVis","NullScan","SafetyDist"]]
need_sig = ["ZombieManager::CanZombieSpawnHere","TheZombieManager",
            "NextBotCreatePlayerBot<Smoker>","NextBotCreatePlayerBot<Boomer>","NextBotCreatePlayerBot<Hunter>",
            "NextBotCreatePlayerBot<Spitter>","NextBotCreatePlayerBot<Jockey>","NextBotCreatePlayerBot<Charger>",
            "CDirectorChallengeMode::AggresiveSpecials","CDirectorChallengeMode::SpecialsShouldAssault",
            "CDirectorChallengeMode::SpecialsShouldRetreatToCover","Infected::AttackSurvivorTeam"]
miss = [k for k in need_addr if k not in addr] + [k for k in need_sig if k not in sig]
print("\n缺失:", miss if miss else "无")
