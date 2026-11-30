"""Y98/D98 SoC 版（909_v109）救砖入口：上电时按住 Esc 进刷机模式（刷机设备产品 ID 0x4016）。
usage: patch_soc_backdoor.py 909.raw out.raw

挂点：main（0x10104FC）里 `bl 0x10160E4`（读三模开关，存入当前模式 0x20B10），位于 0x1010558。
此时 GPIO 已初始化（0x10168AE），灯光和主循环都还没启动。
新代码：
  先把第 0 列的读数设成 0xFF（没按），防止扫键函数因为忙标志提前返回时误判；
  扫两次键盘（0x10172E4）；第 0 列第 0 行（Esc，低电平有效）读到 0 → 调 0x1021918 进刷机模式；
  否则照常调 0x10160E4。
"""
import sys
sys.path.insert(0, __file__.rsplit('/', 1)[0])
from thumbasm import Asm, bl_bytes

B = 0x1000200
HOOK = 0x1010558
READ_MODE_STORE = 0x10160E4
SCAN = 0x10172E4
ENTER_BOOT = 0x1021918
RAW = 0x20F4A            # 每列原始读数（稳定状态 0x20F5F - 0x15）
CAVE = 0x1033300
CAVE_END = 0x1033400
OFFICIAL_SHA = '26c7d8f1e2129bc192c57953d3fd3bf8057eaf844eaf057d67e42fec5c187c54'


def cave():
    a = Asm(CAVE)
    a.push([4], lr=True)
    a.ldr_lit(4, RAW)
    a.movs(0, 0xFF)
    a.strb(0, 4)
    a.bl(SCAN)
    a.bl(SCAN)
    a.ldrb(0, 4)
    a.lsls(0, 0, 31)          # bit0 → N（1 = 没按）
    a.bmi('normal')
    a.bl(ENTER_BOOT)
    a.label('normal')
    a.bl(READ_MODE_STORE)
    a.pop([4], pc=True)
    return a.assemble()


def apply(img):
    import hashlib
    assert hashlib.sha256(img).hexdigest() == OFFICIAL_SHA, 'input is not official 909_v109'
    o = lambda x: x - B
    assert img[o(HOOK):o(HOOK) + 4] == bl_bytes(HOOK, READ_MODE_STORE), 'hook site changed'
    code = cave()
    assert CAVE + len(code) <= CAVE_END
    assert not any(img[o(CAVE):o(CAVE_END)]), 'cave not empty'
    img[o(CAVE):o(CAVE) + len(code)] = code
    img[o(HOOK):o(HOOK) + 4] = bl_bytes(HOOK, CAVE)
    return img


RANGES = f'{HOOK - B:#x}-{HOOK - B + 4:#x},{CAVE - B:#x}-{CAVE - B + 0x40:#x}'

if __name__ == '__main__':
    img = bytearray(open(sys.argv[1], 'rb').read())
    open(sys.argv[2], 'wb').write(apply(img))
    print('ok, cave', len(cave()), 'bytes; flash_soc.py ranges:', RANGES)
