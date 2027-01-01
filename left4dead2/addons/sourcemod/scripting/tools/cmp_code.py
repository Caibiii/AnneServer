import re, sys, difflib

def strip(path):
    src = open(path, encoding='utf-8', errors='replace').read()
    src = src.replace('\r\n', '\n')
    out = []
    i, n = 0, len(src)
    while i < n:
        c = src[i]
        if c == '"':                       # 字符串原样保留
            j = i + 1
            while j < n:
                if src[j] == '\\':
                    j += 2
                    continue
                if src[j] == '"':
                    j += 1
                    break
                j += 1
            out.append(src[i:j]); i = j; continue
        if src.startswith('//', i):        # 行注释
            while i < n and src[i] != '\n':
                i += 1
            continue
        if src.startswith('/*', i):        # 块注释
            k = src.find('*/', i + 2)
            i = n if k < 0 else k + 2
            continue
        out.append(c); i += 1
    text = ''.join(out)
    lines = []
    for ln in text.split('\n'):
        ln = re.sub(r'[ \t]+', ' ', ln).strip()
        if ln:
            lines.append(ln)
    return lines

a = strip(sys.argv[1]); b = strip(sys.argv[2])
print('old lines', len(a), 'new lines', len(b))
diff = list(difflib.unified_diff(a, b, 'old', 'new', lineterm='', n=0))
print('diff hunks lines:', len(diff))
for d in diff:
    print(d)
