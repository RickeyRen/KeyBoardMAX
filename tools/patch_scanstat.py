"""旧款主板（634 v4.10）：扫键计数器，驱动据此算出实际扫描率（和 SoC 版 patch_soc_scanstat.py 同一协议）。
必须打在 patch_version.py old 之后（要接管它在 0x3A 应答末尾放的那条 bl）。
usage: patch_scanstat.py in.raw out.raw

- 0x10134BC `bl 0x1011D24`（定时器中断里正常模式的扫键）→ bl CAVE_S：计数 +1 后尾调用扫键。
- 0x3A 应答 [8..11] 带上计数（小端，驱动只看差值）：把 patch_version 放在应答末尾的
  `bl OLD_CAVE_V` 改成 bl CAVE_R，写计数后尾跳 OLD_CAVE_V（那里 r0 = 命令缓冲区 0x20F64）。
- 计数放在 RAM 0x21F04（u32）：0x21F00 起是 patch_modesrc 用的空闲区（栈顶 0x30000，原厂最高只用到 0x21B84）。

实测（2026-12-01，白色 D98）：原厂定时周期 122.6 Hz（一轮 8.16 ms）；周期改成 5024 个时钟（4.10.2）是 194.5 Hz。
定时器每格中断里固件要用 GPIO 逐位给灯驱芯片送 16 × 32 位数据（一格约 6700 条指令、1700 次 GPIO 写），
中断常常超过定时周期，所以真实扫描率远低于按周期算的 405 Hz；缩短周期到头也只有约 195 Hz，
而且灯效每轮一帧会跟着变快。见 固件调研.md。
"""
import sys
sys.path.insert(0, __file__.rsplit('/', 1)[0])
from thumbasm import Asm, bl_bytes
import patch_version as pv

B = 0x1000200
ISR_SCAN, SCAN = 0x10134BC, 0x1011D24
CNT = 0x21F04
CAVE_S, CAVE_R, CAVE_END = 0x101F840, 0x101F860, 0x101F8A0


def cave_s():
    a = Asm(CAVE_S)
    a.ldr_lit(0, CNT)
    a.ldr_(1, 0)
    a.adds_i8(1, 1)
    a.str_(1, 0)
    a.ldr_lit(0, SCAN | 1)
    a.bx(0)
    return a.assemble()


def cave_r():
    a = Asm(CAVE_R)
    a.ldr_lit(2, CNT)
    a.ldr_(2, 2)
    for i in range(4):
        a.strb(2, 0, 8 + i)
        if i < 3:
            a.lsrs(2, 2, 8)
    a.ldr_lit(2, pv.OLD_CAVE_V | 1)
    a.bx(2)
    return a.assemble()


def apply(img):
    o = lambda x: x - B
    cur = bytes(img[o(ISR_SCAN):o(ISR_SCAN) + 4])
    assert cur == bl_bytes(ISR_SCAN, SCAN), f'{ISR_SCAN:#x}: {cur.hex()}'
    img[o(ISR_SCAN):o(ISR_SCAN) + 4] = bl_bytes(ISR_SCAN, CAVE_S)
    lo, hi = pv.OLD_CAVE_C
    hits = [a for a in range(lo, hi, 2) if bytes(img[o(a):o(a) + 4]) == bl_bytes(a, pv.OLD_CAVE_V)]
    assert len(hits) == 1, 'bl OLD_CAVE_V not found exactly once (input must be patch_version old output)'
    reply = hits[0]
    img[o(reply):o(reply) + 4] = bl_bytes(reply, CAVE_R)
    for addr, code, nxt in ((CAVE_S, cave_s(), CAVE_R), (CAVE_R, cave_r(), CAVE_END)):
        assert addr + len(code) <= nxt, f'cave {addr:#x} too big ({len(code)})'
        assert not any(img[o(addr):o(addr) + len(code)]), f'cave {addr:#x} not empty'
        img[o(addr):o(addr) + len(code)] = code
    ranges = [(ISR_SCAN, 4), (reply, 4), (CAVE_S, CAVE_END - CAVE_S)]
    return img, ','.join(f'{a - B:#x}-{a - B + n:#x}' for a, n in ranges)


if __name__ == '__main__':
    img, r = apply(bytearray(open(sys.argv[1], 'rb').read()))
    open(sys.argv[2], 'wb').write(img)
    print('extra ranges:', r)
