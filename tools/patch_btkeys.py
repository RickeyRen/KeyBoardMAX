"""旧款主板（634 v4.10）：Fn+Q/W/E（蓝牙通道 1–3、长按配对）和 Fn+R（2.4G）认实际模式，不再只认三模开关（4.10.13）。
必须打在 patch_modesrc.py 之后（用它的读模式函数 CAVE_A）。
usage: patch_btkeys.py in.raw out.raw

原厂连接按键处理 0x1011FEA，子类型 0（`0E 00 v`）按 v 分 4 路（0x1012014 的 switch 表）：
  v=0 Fn+R → 0x101201E，v=1/2/3 Fn+Q/W/E → 0x101203A / 0x101205A / 0x101207E
每一路先直接读开关引脚（GPIO 0xF873C bit4 / bit3），开关不在对应档位就返回（Fn+E 不在档时跳 0x10120BE 只记长按标志），
在档时：按下且当前模式不是 v → 0x20339 = v（主循环切过去）；再把“按着”标志写进 0x2059C（长按配对靠它）。

问题：用快捷键（Fn+-）切到蓝牙时开关不在蓝牙档，Fn+Q/W/E 全部没反应，选不了通道、也进不了配对。
补丁：每一路开头那 12 字节的开关检查换成
  bl CAVE_Q; cmp r0,#0; bne <原来的失败目标>; nop; nop
CAVE_Q（进来时 r0 = v，switch 辅助函数不动 r0）调读模式函数 CAVE_A 得到实际模式（0 = 2.4G，1–3 = 蓝牙通道，4 = 有线）：
  v=0 要求实际模式是 2.4G，v=1–3 要求实际模式是蓝牙；满足返回 0。
“只用开关”时 CAVE_A 就是读开关，行为和原厂完全一样；“只用快捷键 / 两者都用”时跟快捷键选的模式走。
CAVE_A 在“两者都用”下会顺手记下开关位置，主循环本来就一直在调它，没有新的副作用。r4、r5 保留，r1 之后不再用。
"""
import struct
import sys
sys.path.insert(0, __file__.rsplit('/', 1)[0])
from thumbasm import Asm, bl_bytes
import patch_modesrc as ms

B = 0x1000200
SITES = {0x101201E: 0x101207C, 0x101203A: 0x101207C, 0x101205A: 0x101207C, 0x101207E: 0x10120BE}
CAVE_Q, CAVE_END = 0x101FC00, 0x101FC40


def cave_q():
    a = Asm(CAVE_Q)
    a.push([0], lr=True)
    a.bl(ms.CAVE_A)               # r0 = 实际模式
    a.pop([1])                    # r1 = v
    a.cmp(1, 0)
    a.bne('bt')
    a.pop([], pc=True)            # Fn+R：模式 0 才返回 0
    a.label('bt')
    a.lsrs(1, 0, 2)               # 1–3 → 0；4 及以上 → 非 0
    a.cmp(0, 0)
    a.bne('chk')
    a.movs(1, 1)                  # 模式 0（2.4G）也不行
    a.label('chk')
    a.adds_i3(0, 1, 0)
    a.pop([], pc=True)
    return a.assemble()


def site_bytes(at, fail):
    off = fail - (at + 6 + 4)     # bne 在 at+6，PC = at+10
    assert -256 <= off < 256 and off % 2 == 0
    h = lambda *v: b''.join(struct.pack('<H', x) for x in v)
    return bl_bytes(at, CAVE_Q) + h(0x2800, 0xD100 | ((off >> 1) & 0xFF), 0xBF00, 0xBF00)


def apply(img):
    o = lambda x: x - B
    for at, fail in SITES.items():
        cur = bytes(img[o(at):o(at) + 12])
        assert cur[0:4] == bytes.fromhex('888bc006') and cur[6:10] == bytes.fromhex('888b0007'), f'{at:#x}: {cur.hex()}'
        for i in (4, 10):              # 两个条件跳转都指向 fail
            h = struct.unpack('<H', cur[i:i + 2])[0]
            assert h >> 9 == 0x6A, f'{at + i:#x} not bmi/bpl'
            tgt = at + i + 4 + (((h & 0xFF) ^ 0x80) - 0x80) * 2
            assert tgt == fail, f'{at + i:#x} -> {tgt:#x}, want {fail:#x}'
        img[o(at):o(at) + 12] = site_bytes(at, fail)
    code = cave_q()
    assert CAVE_Q + len(code) <= CAVE_END, f'cave too big ({len(code)})'
    assert not any(img[o(CAVE_Q):o(CAVE_END)]), 'cave not empty'
    img[o(CAVE_Q):o(CAVE_Q) + len(code)] = code
    ranges = [(a, 12) for a in SITES] + [(CAVE_Q, CAVE_END - CAVE_Q)]
    return img, ','.join(f'{a - B:#x}-{a - B + n:#x}' for a, n in ranges)


if __name__ == '__main__':
    img, r = apply(bytearray(open(sys.argv[1], 'rb').read()))
    open(sys.argv[2], 'wb').write(img)
    print('cave size', len(cave_q()))
    print('extra ranges:', r)
