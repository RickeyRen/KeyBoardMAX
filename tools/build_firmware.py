"""从原厂固件一步步打全部补丁，跑全部仿真，检查改动范围，生成增强固件的更新清单。
usage: build_firmware.py    （需要装了 unicorn 的 Python）

原厂固件不进仓库：firmware/stock/ 里没有时从厂商服务器下载（和原厂驱动用的同一个地址），核对 SHA-256。

输出：
- updates/firmware/manifest.json：更新清单。每块主板一份“补丁”（只有我们改过的字节，不含原厂代码）+ 更新日志。
  驱动从厂商服务器取原厂固件，在本机打上补丁，核对结果的 SHA-256 后才刷。
  有签名私钥（~/.private_keys/royalkey-firmware-ed25519.key）时同时写 manifest.json.sig，驱动只接受签名对的在线清单。
- RoyalKey/Resources/Firmware/firmware-manifest.json：同一份清单，编进驱动（离线也能刷当时最新的版本）。
- build/firmware/*.bin：完整镜像，只给 tools/flash*.py 调试用，不进仓库、不分发。

发新版：把对应 VERSION 加 1，在 firmware/changelog.json 对应主板最前面加一条同版本号的更新日志，重新跑这个脚本，
提交 updates/ 和 Resources 里的清单；公开仓库推上去以后，用户的驱动就能检查到更新。
"""
import base64, hashlib, json, os, subprocess, sys, tempfile, urllib.request, zlib

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
T = os.path.join(ROOT, 'tools')
STOCK = os.path.join(ROOT, 'firmware', 'stock')
BUNDLED = os.path.join(ROOT, 'RoyalKey', 'Resources', 'Firmware', 'firmware-manifest.json')
UPDATES = os.path.join(ROOT, 'updates', 'firmware')
BINS = os.path.join(ROOT, 'build', 'firmware')
CHANGELOG = os.path.join(ROOT, 'firmware', 'changelog.json')
SIGNING_KEY = os.path.expanduser('~/.private_keys/royalkey-firmware-ed25519.key')
STOCK_URL = 'https://api2.rongyuan.tech:3816/download/fw_upgrade_file/'
PY = sys.executable
# 清单需要的最低驱动 build 号（CFBundleVersion）。清单格式或刷机流程有不兼容的改动时调高，旧驱动会提示先更新驱动
MIN_DRIVER_BUILD = 2

OLD_VERSION = 13     # 旧款主板（634 v4.10）：救砖 + 三模切换方式 + FN 通知 + 扫键计数 + 1000 Hz 以上扫键 + 0xBA（经 2.4G 接收器也能用 0x3A）+ 0x3B/0x3C 分段读写键位表（2.4G 下改键）+ Fn+Q/W/E/R 认实际模式（快捷键切的蓝牙也能选通道、配对）
SOC_VERSION = 2      # SoC 主板（909 v1.09）：救砖 + 三模切换方式 + 扫键计数 + 1 ms 扫键 / 有线 1000 Hz + FN 通知
STOCK_SHA = {'634_v410.raw': '5aa44b75ada9c431fe972bcb91e8604ec04bff775dd586d923aca28ef244b6c1',
             '909_v109.raw': '26c7d8f1e2129bc192c57953d3fd3bf8057eaf844eaf057d67e42fec5c187c54'}


def run(*args):
    r = subprocess.run([PY, *args], capture_output=True, text=True, cwd=T)
    if r.returncode != 0 or 'BAD' in r.stdout:
        print(r.stdout, r.stderr)
        raise SystemExit(f'failed: {" ".join(args)}')
    return r.stdout


def ranges_from(out, key):
    for line in out.splitlines():
        if line.startswith(key):
            return line.split(key, 1)[1].strip()
    raise SystemExit(f'no "{key}" in output')


def check_ranges(img, stock, ranges, data_regions=()):
    allowed = list(data_regions) + [tuple(int(x, 16) for x in r.split('-')) for r in ranges.split(',') if r]
    bad = [i for i in range(len(img)) if img[i] != stock[i] and not any(a <= i < b for a, b in allowed)]
    assert len(img) == len(stock), 'size differs from stock'
    assert not bad, f'bytes changed outside declared ranges: {[hex(i) for i in bad[:8]]}'
    assert img[1:4] == b'\x48\x00\x47' and img[0x10001:0x10004] == b'\x48\x00\x47', 'entry stub missing'


def fetch_stock():
    """原厂固件：本地没有就从厂商服务器下载（raw deflate），解压后核对 SHA-256"""
    os.makedirs(STOCK, exist_ok=True)
    for name, sha in STOCK_SHA.items():
        path = os.path.join(STOCK, name)
        if not os.path.exists(path):
            url = STOCK_URL + name.removesuffix('.raw')
            print('downloading', url)
            req = urllib.request.Request(url, headers={'User-Agent': 'RoyalKey-build'})
            data = zlib.decompress(urllib.request.urlopen(req, timeout=60).read(), -15)
            assert hashlib.sha256(data).hexdigest() == sha, f'{url} is not the expected official image'
            open(path, 'wb').write(data)
        assert hashlib.sha256(open(path, 'rb').read()).hexdigest() == sha, f'{name} is not the official image'


def make_patch(img, stock):
    """只记下和原厂不同的字节（连续的一段一条），不带任何原厂字节"""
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
    assert all(c['o'] >= 0x10000 for c in chunks), 'patch touches the bootloader region'
    return chunks


def board_entry(board, ver, base, img, stock, changelog):
    log = changelog[board]
    assert log and log[0]['version'] == ver, f'firmware/changelog.json: {board} 最前面要有版本 {ver} 的更新日志'
    assert all(a['version'] > b['version'] for a, b in zip(log, log[1:])), f'{board} 更新日志要按版本从新到旧排'
    return {
        'latest': {
            'version': ver,
            'date': log[0]['date'],
            'base': base,
            'baseSHA256': STOCK_SHA[base + '.raw'],
            'size': len(img),
            'resultSHA256': hashlib.sha256(img).hexdigest(),
            'minDriverBuild': MIN_DRIVER_BUILD,
            'chunks': make_patch(img, stock),
        },
        'changelog': log,
    }


def write_manifest(entries):
    data = (json.dumps({'format': 1, 'boards': entries}, ensure_ascii=False, indent=1) + '\n').encode()
    os.makedirs(UPDATES, exist_ok=True)
    os.makedirs(os.path.dirname(BUNDLED), exist_ok=True)
    out = os.path.join(UPDATES, 'manifest.json')
    for p in (out, BUNDLED):
        open(p, 'wb').write(data)
    sig = out + '.sig'
    if os.path.exists(SIGNING_KEY):
        r = subprocess.run(['swift', os.path.join(T, 'sign_manifest.swift'), 'sign', SIGNING_KEY, out, sig], capture_output=True, text=True)
        if r.returncode != 0:
            print(r.stdout, r.stderr)
            raise SystemExit('signing failed')
        print('signed', sig)
    else:
        if os.path.exists(sig):
            os.remove(sig)      # 旧签名对不上新清单，留着只会让驱动报“签名不对”
        print(f'WARNING: 没有签名私钥 {SIGNING_KEY}：清单没签名，驱动只会用内置的这份，不会接受在线更新')


def main():
    fetch_stock()
    changelog = json.load(open(CHANGELOG))
    os.makedirs(BINS, exist_ok=True)
    manifest = {}
    with tempfile.TemporaryDirectory() as d:
        p = lambda n: os.path.join(d, n)
        # ---- 旧款主板 ----
        stock = os.path.join(STOCK, '634_v410.raw')
        run('patch_backdoor.py', stock, p('o1.raw'))
        # 不再改定时周期：实测原厂 122.6 Hz，缩短周期最多到约 195 Hz 且灯效跟着变快（见 patch_scanstat.py）
        r = ranges_from(run('patch_modesrc.py', p('o1.raw'), p('o3.raw')), 'flash.py ranges:')
        run('patch_fnnotify.py', p('o3.raw'), p('o4.raw'))
        r += ',' + open(os.path.join(T, 'patch_fnnotify.py')).read().split("CODE_RANGES_ADD = '")[1].split("'")[0]
        r += ',' + ranges_from(run('patch_version.py', 'old', p('o4.raw'), p('o5.raw'), str(OLD_VERSION)), 'extra ranges:')
        r += ',' + ranges_from(run('patch_scanstat.py', p('o5.raw'), p('o6.raw')), 'extra ranges:')
        r += ',' + ranges_from(run('patch_scan1k.py', p('o6.raw'), p('o7.raw')), 'extra ranges:')
        r += ',' + ranges_from(run('patch_keychunk.py', p('o7.raw'), p('o8.raw')), 'extra ranges:')
        r += ',' + ranges_from(run('patch_btkeys.py', p('o8.raw'), p('old.raw')), 'extra ranges:')
        run('emu_backdoor.py', p('old.raw'))
        run('emu_modesrc.py', p('old.raw'))
        run('emu_fnnotify.py', p('old.raw'), p('o3.raw'))
        run('emu_version.py', 'old', p('o5.raw'), p('o4.raw'), str(OLD_VERSION))
        run('emu_scanstat.py', p('o6.raw'), p('o5.raw'))
        run('emu_scan1k.py', p('old.raw'), p('o6.raw'))
        run('emu_keychunk.py', p('old.raw'))
        run('emu_btkeys.py', p('old.raw'), stock)
        old = open(p('old.raw'), 'rb').read()
        check_ranges(old, open(stock, 'rb').read(), r, [(0x27E00, 0x29000), (0x2C100, 0x2D100)])

        # ---- SoC 主板 ----
        stock = os.path.join(STOCK, '909_v109.raw')
        run('patch_soc_backdoor.py', stock, p('s1.raw'))
        run('patch_soc_modesrc.py', p('s1.raw'), p('s2.raw'), '--default', 'hotkey')
        run('patch_soc_scanstat.py', p('s2.raw'), p('s3.raw'))
        r = ranges_from(run('patch_soc_fastscan.py', p('s3.raw'), p('s4.raw')), 'flash_soc.py ranges:')
        r += ',' + ranges_from(run('patch_soc_fnnotify.py', p('s4.raw'), p('s5.raw')), 'extra ranges:')
        r += ',' + ranges_from(run('patch_version.py', 'soc', p('s5.raw'), p('soc.raw'), str(SOC_VERSION)), 'extra ranges:')
        run('emu_soc_backdoor.py', p('soc.raw'))
        run('emu_soc_modesrc.py', p('soc.raw'), 'hotkey')
        run('emu_soc_scanstat.py', p('soc.raw'))
        run('emu_soc_fastscan.py', p('s4.raw'), p('s3.raw'))
        run('emu_soc_fnnotify.py', p('soc.raw'), p('s4.raw'))
        run('emu_version.py', 'soc', p('soc.raw'), p('s5.raw'), str(SOC_VERSION))
        soc = open(p('soc.raw'), 'rb').read()
        check_ranges(soc, open(stock, 'rb').read(), r)

        entries = {}
        for board, data, ver, base in (('yc400', old, OLD_VERSION, '634_v410'), ('yc500', soc, SOC_VERSION, '909_v109')):
            stock_img = open(os.path.join(STOCK, base + '.raw'), 'rb').read()
            open(os.path.join(BINS, f'{board}-{base}-improved-v{ver}.bin'), 'wb').write(data)
            entries[board] = board_entry(board, ver, base, data, stock_img, changelog)
            manifest[board] = {'version': ver, 'base': base, 'sha256': hashlib.sha256(data).hexdigest(),
                               'chunks': len(entries[board]['latest']['chunks'])}
        write_manifest(entries)
    print(json.dumps(manifest, indent=2))


main()
