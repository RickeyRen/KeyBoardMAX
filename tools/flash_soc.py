"""Y98/D98 SoC 版（产品 ID 0x4015，yc500_*_soc）刷机，协议同 flash.py（原厂 YZWCommon.upgrade）。
usage: flash_soc.py <raw image> <official 909_v109 raw> [allowed code ranges]"""
import hid, time, sys, hashlib

STOCK_SHA = "26c7d8f1e2129bc192c57953d3fd3bf8057eaf844eaf057d67e42fec5c187c54"
DATA_REGIONS = []   # 数据区还没分析，暂时只允许原版或指定范围
APP = 0x10000

def log(*a): print(time.strftime("%H:%M:%S"), *a, flush=True)

def cfg_path():
    for d in hid.enumerate(0x3151, 0x4015):
        if d['usage_page'] == 0xFFFF and d['usage'] == 2: return d['path']

def boot_devs():
    return [d for vid in (0x3151, 0x0461) for pid in (0x4001, 0x4016) for d in hid.enumerate(vid, pid)]

def q(h, cmd):
    b = [0]*64; b[0] = cmd; b[7] = (255 - (sum(b[:7]) & 255)) & 255
    h.send_feature_report([0]+b); time.sleep(0.05)
    return bytes(h.get_feature_report(0, 65))

def check_image(raw, stock, extra=()):
    assert len(raw) == len(stock), "size differs from stock"
    allowed = DATA_REGIONS + list(extra)
    for i in range(len(raw)):
        if raw[i] != stock[i]:
            assert any(a <= i < b for a, b in allowed), f"byte 0x{i:X} outside allowed regions"
    assert raw[1:4] == b"\x48\x00\x47" and raw[APP+1:APP+4] == b"\x48\x00\x47", "entry stub missing"

def main():
    img = open(sys.argv[1], 'rb').read()
    stock = open(sys.argv[2], 'rb').read()
    assert hashlib.sha256(stock).hexdigest() == STOCK_SHA, "reference is not official 909_v109"
    extra = [tuple(int(x, 16) for x in r.split('-')) for r in sys.argv[3].split(',')] if len(sys.argv) > 3 else []
    if extra: log("code patch ranges:", ", ".join(f"0x{a:X}-0x{b:X}" for a, b in extra))
    check_image(img, stock, extra)
    payload = img[APP:]
    n = (len(payload) + 63) // 64
    s = sum(payload)
    log(f"image sha={hashlib.sha256(img).hexdigest()[:16]} payload={len(payload)} packets={n} sum=0x{s:06X}",
        "(stock)" if img == stock else "(patched)")

    if not boot_devs():
        p = cfg_path(); assert p, "keyboard config interface not found"
        h = hid.device(); h.open_path(p)
        log("rev", q(h, 0x80)[:8].hex(' '), "| sidelight", q(h, 0x88)[:8].hex(' '))
        time.sleep(0.5)
        log("enter boot")
        h.send_feature_report([0] + [0x7F,0x55,0xAA,0x55,0xAA,0x00,0x00,0x82] + [0]*56)
        h.close()
        time.sleep(1)
    devs = []
    for _ in range(100):
        devs = boot_devs()
        if devs: break
        time.sleep(0.5)
    assert devs, "boot device did not appear"
    for d in devs: log("boot dev", hex(d['vendor_id']), hex(d['product_id']), hex(d['usage_page']), d['usage'])
    pick = [d for d in devs if d['usage_page'] == 0xFF01 and d['usage'] == 1] or devs
    time.sleep(1)
    h = hid.device(); h.open_path(pick[0]['path'])

    le16 = list(n.to_bytes(2, 'little')); len24 = list(len(payload).to_bytes(4, 'little')[:3])
    start = [0xBA, 0xC0] + le16 + len24
    for attempt in range(10):
        h.send_feature_report([0] + start + [0]*(64-len(start)))
        time.sleep(0.005)
        try:
            r = bytes(h.get_feature_report(0, 65))
            log("start resp", r[:12].hex(' '))
            if r: break
        except Exception as e:
            log("start read failed", e)
        time.sleep(1)
    time.sleep(1)
    t0 = time.time()
    for i in range(n):
        chunk = list(payload[i*64:(i+1)*64]); chunk += [0]*(64-len(chunk))
        time.sleep(0.010)
        w = h.send_feature_report([0] + chunk)
        if w < 0: raise SystemExit(f"write failed at packet {i}")
        if i % 200 == 0: log(f"packet {i}/{n}")
    log(f"data sent in {time.time()-t0:.1f}s")
    end = [0xBA, 0xC2] + le16 + list(s.to_bytes(4, 'little')[:3]) + len24
    time.sleep(0.010)
    h.send_feature_report([0] + end + [0]*(64-len(end)))
    time.sleep(0.005)
    try:
        r = bytes(h.get_feature_report(0, 65)); log("end resp", r[:12].hex(' '))
    except Exception as e:
        log("end read failed", e)
    h.close()

    for _ in range(60):
        time.sleep(1)
        p = cfg_path()
        if p:
            time.sleep(2)
            h = hid.device(); h.open_path(p)
            log("back in app mode. rev", q(h, 0x80)[:8].hex(' '), "| sidelight", q(h, 0x88)[:8].hex(' '))
            h.close(); return
    log("keyboard did not come back as 0x4015 within 60s; boot devs:", [hex(d['product_id']) for d in boot_devs()])

main()
