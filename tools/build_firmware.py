"""从原厂固件一步步打全部补丁，跑全部仿真，检查改动范围，生成驱动内置的改进固件。
usage: build_firmware.py    （需要装了 unicorn 的 Python；输出写到 RoyalKey/Resources/Firmware/）

改补丁或加功能后：把对应 VERSION 加 1，重新跑这个脚本，再把 ImprovedFirmware.swift 里的
version / sha256 改成脚本最后打印的值。
"""
import hashlib, json, os, subprocess, sys, tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
T = os.path.join(ROOT, 'tools')
STOCK = os.path.join(ROOT, 'firmware', 'stock')
OUT = os.path.join(ROOT, 'RoyalKey', 'Resources', 'Firmware')
PY = sys.executable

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


def main():
    for name, sha in STOCK_SHA.items():
        assert hashlib.sha256(open(os.path.join(STOCK, name), 'rb').read()).hexdigest() == sha, f'{name} is not the official image'
    os.makedirs(OUT, exist_ok=True)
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

        for fname, data, ver, base in (('yc400-634-improved.bin', old, OLD_VERSION, '634_v410'),
                                       ('yc500-909-improved.bin', soc, SOC_VERSION, '909_v109')):
            open(os.path.join(OUT, fname), 'wb').write(data)
            manifest[fname] = {'version': ver, 'base': base, 'sha256': hashlib.sha256(data).hexdigest(), 'size': len(data)}
    print(json.dumps(manifest, indent=2))


main()
