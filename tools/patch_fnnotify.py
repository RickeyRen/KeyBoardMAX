"""FN 键按下 / 松开时通过厂商通道通知电脑（旧款主板 yc400，Y98 634 v4.10）。

原厂固件里 FN 只在键盘内部切换层，不给电脑发任何信号，驱动的按键测试没法直接测到。
固件里已有一个通知函数 0x10120F0(a, b, c)：有线或 2.4G 连接时，把 [05 a b c]
作为报告 ID 5（接口 1 的厂商页 0xFFFF 输入报告，3 字节）排队发出，原厂用它在 Fn
组合键改设置后通知官方驱动。这个补丁在 FN 处理（键位类型 0x0A、子类型 1）里，
状态变化时额外调用一次：

    0x10120F0(0x3B, 按下 ? 1 : 0, 0)   →   报告 [05 3B 01 00] / [05 3B 00 00]

0x3B 没被官方驱动用过（它认 1、3、4–0x0B、0x0D、0x0F、0x13、0x1B、0x1D、0x21–0x24、0x2C、0x80）。
蓝牙模式下 0x10120F0 本身什么都不做，不影响。

必须打在 patch_modesrc.py 之后（叠加）。
usage: patch_fnnotify.py in.raw out.raw
"""
import struct
import sys
sys.path.insert(0, __file__.rsplit('/', 1)[0])
from thumbasm import Asm, bl_bytes

B = 0x1000200
FN_SUB1 = 0x101254A        # movs r3,#0xfd ; ldr r0,=0x20510   （r1 = 是否按下，r2 = 旧的 [0x20510]）
NOTIFY = 0x10120F0
KEYSTATE = 0x20510         # bit1 = FN 按着
CAVE_D = 0x101F7C0
CAVE_END = 0x101F800
CODE = 0x3B

CODE_RANGES_ADD = '0x1234a-0x1234e,0x1f5c0-0x1f600'


def cave_d():
    """替换原来的 movs r3,#0xfd ; ldr r0,=0x20510，返回时 r0–r3 与原来一致。"""
    a = Asm(CAVE_D)
    a.push([1, 2], lr=True)
    a.lsls(3, 2, 30)           # 旧状态 bit1 → bit31
    a.lsrs(3, 3, 31)
    a.cmp_r(3, 1)
    a.beq('same')              # 状态没变（比如按住时重复调用）就不发
    a.movs(0, CODE)
    a.movs(2, 0)
    a.bl(NOTIFY)               # r1 = 按下与否，原样传进去
    a.label('same')
    a.movs(3, 0xFD)
    a.ldr_lit(0, KEYSTATE)
    a.pop([1, 2], pc=True)
    return a.assemble()


def apply(img):
    o = lambda x: x - B
    assert img[0x1F400:0x1F402] == bytes.fromhex('10b5'), 'input has no backdoor'
    assert img[o(0x101F640):o(0x101F642)] != bytes(2), 'input has no mode-source patch'
    h = lambda *v: b''.join(struct.pack('<H', x) for x in v)
    cur = bytes(img[o(FN_SUB1):o(FN_SUB1) + 4])
    assert cur == bytes.fromhex('fd23e948'), f'unexpected bytes at FN handler: {cur.hex()}'
    img[o(FN_SUB1):o(FN_SUB1) + 4] = bl_bytes(FN_SUB1, CAVE_D)
    code = cave_d()
    assert CAVE_D + len(code) <= CAVE_END, f'cave too big ({len(code)} bytes)'
    assert all(x == 0 for x in img[o(CAVE_D):o(CAVE_D) + len(code)]), 'cave not empty'
    img[o(CAVE_D):o(CAVE_D) + len(code)] = code
    return img


if __name__ == '__main__':
    img = bytearray(open(sys.argv[1], 'rb').read())
    open(sys.argv[2], 'wb').write(apply(img))
    from patch_modesrc import CODE_RANGES
    print('ok, cave size', len(cave_d()))
    print('flash.py ranges:', CODE_RANGES + ',' + CODE_RANGES_ADD)
