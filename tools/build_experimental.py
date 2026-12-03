"""生成驱动内置的“实验性固件”目录（社区测试用）：RoyalKey/Resources/Firmware/experimental-firmware.json

对 tools/profiles/ 里每一款移植过的键盘：
1. 原厂固件不在 firmware/stock/ 就从厂商服务器下载（raw deflate，或 zip 里的 firmwareFile.bin），核对 SHA-256；
2. 跑 port_soc.py（补丁 + 全部仿真检查），没全过就停；
3. 记两份补丁（只有改过的字节，不带原厂字节）：
   - rescue：只加救砖入口（第 2 阶段：先证明“按住 Esc 插线进刷机”在这款键盘上可用）
   - full：完整增强固件（第 3 阶段）
测试状态（unverified / rescue / verified）和测过的人数写在型号配置里（test_status、testers），社区反馈后手动改。

usage: build_experimental.py      （要有 unicorn：用装了 unicorn 的 python 跑）
"""
import base64, glob, hashlib, io, json, os, re, subprocess, sys, tempfile, urllib.request, zipfile, zlib

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
T = os.path.join(ROOT, 'tools')
STOCK = os.path.join(ROOT, 'firmware', 'stock')
OUT = os.path.join(ROOT, 'RoyalKey', 'Resources', 'Firmware', 'experimental-firmware.json')
STOCK_URL = 'https://api2.rongyuan.tech:3816/download/fw_upgrade_file/'
APP_PID, BOOT_PID = 0x4015, 0x4016
STATUSES = ('unverified', 'rescue', 'verified')


def stock_image(name, sha):
    path = os.path.join(STOCK, name + '.raw')
    if not os.path.exists(path):
        os.makedirs(STOCK, exist_ok=True)
        print('downloading', name)
        req = urllib.request.Request(STOCK_URL + name, headers={'User-Agent': 'RoyalKey-build'})
        data = urllib.request.urlopen(req, timeout=60).read()
        raw = zipfile.ZipFile(io.BytesIO(data)).read('firmwareFile.bin') if data[:2] == b'PK' else zlib.decompress(data, -15)
        assert hashlib.sha256(raw).hexdigest() == sha, f'{name}: downloaded image does not match the profile'
        open(path, 'wb').write(raw)
    raw = open(path, 'rb').read()
    assert hashlib.sha256(raw).hexdigest() == sha, f'{path} does not match the profile'
    return raw


def make_patch(img, stock):
    chunks, i, n = [], 0, len(img)
    while i < n:
        if img[i] == stock[i]:
            i += 1
            continue
        j = i
        while j < n and img[j] != stock[j]:
            j += 1
        chunks.append({'o': i, 'd': base64.b64encode(img[i:j]).decode()})
        i = j
    assert chunks and all(c['o'] >= 0x10000 for c in chunks), 'patch touches the bootloader region'
    return chunks


def main():
    models = []
    profiles = sorted(glob.glob(os.path.join(T, 'profiles', '*.json')))
    by_stock = {json.load(open(p))['stock']: json.load(open(p)) for p in profiles}
    for p in profiles:
        prof = json.load(open(p))
        stock = stock_image(prof['stock'], prof['stock_sha256'])
        if 'via' in prof:
            v = by_stock[prof['via']]
            stock_image(v['stock'], v['stock_sha256'])
        with tempfile.TemporaryDirectory() as d:
            out = os.path.join(d, 'out.raw')
            r = subprocess.run([sys.executable, os.path.join(T, 'port_soc.py'), p, os.path.join(STOCK, prof['stock'] + '.raw'), out],
                               capture_output=True, text=True)
            if r.returncode != 0 or 'ALL PASS' not in r.stdout:
                sys.exit(f'{prof["name"]}: port_soc failed\n{r.stdout[-3000:]}{r.stderr[-3000:]}')
            full = open(out, 'rb').read()
            rescue = open(os.path.join(d, 'port_s1.raw'), 'rb').read()
        m = re.search(r'_v(\d)(\d\d)', prof['stock'])
        status = prof.get('test_status', 'unverified')
        assert status in STATUSES, f'{p}: test_status must be one of {STATUSES}'
        models.append({
            'devID': prof['dev_id'],
            'name': prof['name'],
            'stock': prof['stock'],
            'stockSHA256': prof['stock_sha256'],
            'stockVersion': int(m.group(1) + m.group(2), 16),       # 0x80 / getRev 读到的版本，例如 1.08 → 0x108
            'appPID': APP_PID,
            'bootPID': BOOT_PID,
            'status': status,
            'testers': prof.get('testers', 0),
            'size': len(stock),
            'rescue': {'resultSHA256': hashlib.sha256(rescue).hexdigest(), 'chunks': make_patch(rescue, stock)},
            'full': {'version': prof['version'], 'resultSHA256': hashlib.sha256(full).hexdigest(),
                     'chunks': make_patch(full, stock)},
        })
        print(f'{prof["name"]:28s} {prof["stock"]:22s} rescue {len(models[-1]["rescue"]["chunks"]):3d} runs, '
              f'full {len(models[-1]["full"]["chunks"]):3d} runs, {status}')
    ids = [m['devID'] for m in models]
    assert len(ids) == len(set(ids)), 'two profiles for the same device ID'
    json.dump({'format': 1, 'models': models}, open(OUT, 'w'), ensure_ascii=False, indent=1)
    open(OUT, 'a').write('\n')
    print('wrote', OUT, len(models), 'models')


if __name__ == '__main__':
    main()
