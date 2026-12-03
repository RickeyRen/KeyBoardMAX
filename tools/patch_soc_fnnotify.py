"""FN 键按下 / 松开时通过厂商通道通知电脑（SoC 主板 yc500，909 v1.09）。和旧款的 patch_fnnotify.py 同一个协议。
必须打在 patch_soc_fastscan.py 之后（叠加），patch_version.py 之前。
usage: patch_soc_fnnotify.py fastscan.raw out.raw

原厂固件里 FN 只在键盘内部切换层，不给电脑发任何信号，驱动的按键测试没法直接测到。

键位动作分发 0x1018E36（r0 = 4 字节动作，r1 = 是否按下）按类型走 switch 表，类型 0x0A → 0x10183BE，
再按子类型分；子类型 1（FN，键位项 0A 01 00 00）在 0x10183E2：
    ldr r0,=0x20F00 ; ldrb r0,[r0] ; bic bit1 ; bit1 = 按下 ; strb       （0x20F00 bit1 = FN 按着）
此时 r4 = 是否按下（函数开头 mov r4,r1）。

固件里已有通知函数 0x1017AAC(a, b, c)：有线（0x20B10 == 6）且 USB 已配置（0x204CC bit1），
或 2.4G 已连上（0x203A8 == 4）时，把 [05 a b c] 写进 0x203F6、置待发送标志 0x203E0 bit3，
作为报告 ID 5（接口 1 的厂商页 0xFFFF 输入报告，3 字节）发出。原厂用它在 Fn 组合键改设置后通知官方驱动。

补丁：0x10183E2 那 4 字节（ldr r0,=0x20F00 ; ldrb r0,[r0]）换成 bl CAVE_F。CAVE_F 比较旧的 FN 位和这次的状态，
变了才调 0x1017AAC(0x3B, 按下 ? 1 : 0, 0) → 报告 [05 3B 01 00] / [05 3B 00 00]；最后照原样返回 r0 = [0x20F00]。
r1、r2、r3 原代码接着会重新赋值；r4 不动。蓝牙模式下 0x1017AAC 本身什么都不做。
"""
import sys
sys.path.insert(0, __file__.rsplit('/', 1)[0])
from thumbasm import Asm, bl_bytes

B = 0x1000200
FN_SUB1 = 0x10183E2
NOTIFY = 0x1017AAC
KEYSTATE = 0x20F00          # bit1 = FN 按着
CAVE_F, CAVE_END = 0x1033640, 0x1033680
CODE = 0x3B
ORIG = bytes.fromhex('de480078')   # ldr r0,[pc,#0x378] ; ldrb r0,[r0]
PRESSED = 4                         # 哪个寄存器里是“是否按下”（909：函数开头 mov r4,r1）


def cave_f(img=None):
    if not (ORIG[1] == 0x48 and ORIG[2:4] == b'\x00\x78' and PRESSED == 4):
        return cave_f_replay(img)
    a = Asm(CAVE_F)
    a.push([], lr=True)
    a.ldr_lit(0, KEYSTATE)
    a.ldrb(0, 0)
    a.lsls(1, 0, 30)          # 旧 FN 位 → 0/1
    a.lsrs(1, 1, 31)
    a.lsls(2, 4, 31)          # 这次是否按下（原代码也只看 bit0）
    a.lsrs(2, 2, 31)
    a.cmp_r(1, 2)
    a.beq('same')             # 状态没变（按住时重复调用）就不发
    a.adds_i3(1, 2, 0)        # r1 = 按下与否
    a.movs(0, CODE)
    a.movs(2, 0)
    a.bl(NOTIFY)
    a.label('same')
    a.ldr_lit(0, KEYSTATE)
    a.ldrb(0, 0)
    a.pop([], pc=True)
    return a.assemble()


def cave_f_replay(img):
    """别的固件：被覆盖的两句是 `ldr rA,=键状态 ; ldrb rB,[rA]`（寄存器不定），“是否按下”在 PRESSED。
    比较、通知都在保存好的寄存器上做，最后全部还原，再照做那两句。"""
    a = Asm(CAVE_F)
    a.push([0, 1, 2, 3], lr=True)
    a.lsls(2, PRESSED, 31)    # 这次是否按下（只看 bit0）；PRESSED 可能是 r0–r3，先取
    a.lsrs(2, 2, 31)
    a.ldr_lit(0, KEYSTATE)
    a.ldrb(0, 0)
    a.lsls(1, 0, 30)          # 旧 FN 位 → 0/1
    a.lsrs(1, 1, 31)
    a.cmp_r(1, 2)
    a.beq('same')
    a.adds_i3(1, 2, 0)
    a.movs(0, CODE)
    a.movs(2, 0)
    a.bl(NOTIFY)
    a.label('same')
    a.pop([0, 1, 2, 3])
    a.replay(img, FN_SUB1, 4, B)
    a.pop([], pc=True)
    return a.assemble()


def apply(img):
    o = lambda x: x - B
    cur = bytes(img[o(FN_SUB1):o(FN_SUB1) + 4])
    assert cur == ORIG, f'unexpected bytes at FN handler: {cur.hex()}'
    code = cave_f(bytes(img))
    img[o(FN_SUB1):o(FN_SUB1) + 4] = bl_bytes(FN_SUB1, CAVE_F)
    assert CAVE_F + len(code) <= CAVE_END, f'cave too big ({len(code)} bytes)'
    assert not any(img[o(CAVE_F):o(CAVE_END)]), 'cave not empty'
    img[o(CAVE_F):o(CAVE_F) + len(code)] = code
    return img, f'{o(FN_SUB1):#x}-{o(FN_SUB1) + 4:#x},{o(CAVE_F):#x}-{o(CAVE_END):#x}'


if __name__ == '__main__':
    img, r = apply(bytearray(open(sys.argv[1], 'rb').read()))
    open(sys.argv[2], 'wb').write(img)
    print('cave size', len(cave_f()))
    print('extra ranges:', r)
