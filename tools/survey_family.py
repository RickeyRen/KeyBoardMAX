"""同家族原厂固件普查：和 909_v109 / 634_v410 比共享代码、引导程序、增强补丁点能否定位。
usage: survey_family.py <下载目录> <firmware/stock 目录> <updates/firmware/manifest.json> <设备表.tsv>
设备表每行：dev_id<TAB>usb<TAB>名称<TAB>fw_upgrade_file/xxx。下载的原厂固件只放临时目录，不进仓库。见 固件调研.md 2026-12-03 普查。"""
import sys, os, zlib, json, hashlib, base64, collections
import zipfile, io
dl, stockdir, manifest, tsv = sys.argv[1:5]
MAN = json.load(open(manifest))['boards']
REFS = {282912: ('yc500', open(stockdir+'/909_v109.raw','rb').read()), 184608: ('yc400', open(stockdir+'/634_v410.raw','rb').read())}
names = {}
for line in open(tsv):
    i, usb, name, p = line.rstrip('\n').split('\t'); names[p.split('/')[-1]] = (i, usb, name)
CAVE = 0x33100
def isbl(b, k):  # Thumb BL first halfword at k
    return k+3 < len(b) and (b[k+1] & 0xF8) == 0xF0 and (b[k+3] & 0xD0) == 0xD0
def mask(b):
    m = bytearray(b); k = 0
    while k < len(b) - 3:
        if isbl(b, k): m[k:k+4] = b'\0\0\0\0'; k += 4
        else: k += 2
    return bytes(m)

# 合并相邻改动点：一个“补丁点” = 改动处前后 24 字节
def site_windows(man):
    out = []
    for c in man['chunks']:
        if c['o'] >= CAVE: continue
        n0 = len(base64.b64decode(c['d']))
        if all(x in (0, 0xFF) for x in REFRAW[c['o']:c['o']+n0]): continue
        n = len(base64.b64decode(c['d']))
        out.append((c['o'], n))
    return out
W = 24
def locate(refm, tgtm, o, n):
    a, b = max(0x10000, o - W), o + n + W
    pat = refm[a:b]
    votes = collections.Counter()
    for k in range(0, len(pat) - 8, 4):
        s = pat[k:k+8]
        if s.count(0) > 4: continue
        p = tgtm.find(s)
        cnt = 0
        while p != -1 and cnt < 5:
            votes[p - k] += 1; p = tgtm.find(s, p + 1); cnt += 1
    if not votes: return None, 0
    pos, v = votes.most_common(1)[0]
    # 打分：窗口里（不含改动本身）逐字节一致比例
    seg = tgtm[pos:pos + len(pat)]
    if len(seg) < len(pat): return None, 0
    same = sum(1 for x, y in zip(seg, pat) if x == y)
    return pos + (o - a), same / len(pat)
def unpack(data):
    if data[:2] == b'PK':
        z = zipfile.ZipFile(io.BytesIO(data))
        names_ = z.namelist()
        return z.read('firmwareFile.bin') if 'firmwareFile.bin' in names_ else None
    try: return zlib.decompress(data, -15)
    except Exception: return None
rows = []
for fn in sorted(os.listdir(dl)):
    raw = unpack(open(os.path.join(dl, fn), 'rb').read())
    i, usb, name = names.get(fn, ('?', '?', '?'))
    if raw is None:
        rows.append((fn, name, 'unpack-fail')); continue
    if len(raw) not in REFS:
        rows.append((fn, name, usb, 'size', len(raw))); continue
    board, ref = REFS[len(raw)]
    global REFRAW; REFRAW = ref
    man = MAN[board]['latest']; win = site_windows(man); refm = mask(ref)
    refset = set(ref[i:i+16] for i in range(0x10000, CAVE, 16))
    entry = raw[1:4] == b'\x48\x00\x47' and len(raw) > 0x10004 and raw[0x10001:0x10004] == b'\x48\x00\x47'
    boot_same = raw[:0x3400] == ref[:0x3400]
    boot_diff = sum(1 for x, y in zip(raw[:0x3400], ref[:0x3400]) if x != y)
    tset = set(raw[k:k+16] for k in range(0x10000, len(raw) - 16))
    shared = sum(1 for c in refset if c in tset) / len(refset)
    tm = mask(raw)
    found = exact = 0; offs = []; scores = []
    for o, n in win:
        p, score = locate(refm, tm, o, n)
        scores.append(round(score,2))
        if p is not None and score >= 0.85:
            found += 1; offs.append(p - o)
            if raw[p:p+n] == ref[o:o+n]: exact += 1
    shift = collections.Counter(offs).most_common(2)
    tail = raw[CAVE:CAVE+0x600] if len(raw) >= CAVE + 0x600 else b''
    cave_free = bool(tail) and all(x in (0, 0xFF) for x in tail)
    rows.append((board, round(shared*100), f'{sum(1 for x in scores if x>=0.8)}/{len(win)}', name, usb, 'boot_same' if boot_same else f'boot_diff={boot_diff}', [hex(o+0x1000200) for o,_ in win] if fn in ('1343_v101','655_v515') else ''))
for r in rows: print(r)
