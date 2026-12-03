"""Y98/D98 SoC 版（909_v109）：扫键计数器，驱动据此算出实际扫描率。
必须打在 patch_soc_modesrc.py 的输出上（叠加）。
usage: patch_soc_scanstat.py modesrc.raw out.raw

- 扫键函数 0x10172E4 先检查 7 个忙标志，都为 0 才真正扫键。真正扫键的第一句是 0x101731E 的
  `movs r5,#0 ; nop`（4 字节），改成 bl 到新代码：计数器 +1，再执行原来的 movs r5,#0（并保持 r0 = 0）。
- 计数器（32 位）放在配置结构体 0x219DC + 0xE4：原厂 +0xE2 以后没人用（默认 0xFF），这块内存肯定归固件管。
  配置写回 Flash 时它会被一起存进去，无害；开机从 Flash 载入后起点是任意值，驱动只看差值。
- 命令 0x3A 的应答在 [8..11] 带上计数器（小端）。不放 [5..7]：[7] 是请求的校验位。
  做法是把命令分发里 bl 到 0x3A 处理代码的那条指令，改成 bl 到一段包装：先调原处理，是 0x3A 就补上计数。
"""
import sys, struct
sys.path.insert(0, __file__.rsplit('/', 1)[0])
from thumbasm import Asm, bl_bytes
import patch_soc_modesrc as ms

B = 0x1000200
SCAN_HOOK = 0x101731E
CNT = ms.CFG + 0xE4
CAVE_S, CAVE_T, CAVE_END = 0x10334C0, 0x10334E0, 0x1033540


SCAN_ORIG = bytes.fromhex('002500bf')   # 挂点原来的 4 字节（909：movs r5,#0 ; nop）


def cave_s(img=None):
    if SCAN_ORIG != b'\x00\x25\x00\xbf':
        return cave_s_replay(img)
    a = Asm(CAVE_S)
    a.push([1, 2], lr=True)
    a.ldr_lit(1, CNT)
    a.ldr_(2, 1)
    a.adds_i8(2, 1)
    a.str_(2, 1)
    a.movs(5, 0)
    a.movs(0, 0)
    a.pop([1, 2], pc=True)
    return a.assemble()


def cave_s_replay(img):
    """别的固件：挂点是别的指令（比如两句 PC 相对取数）。计数 +1，寄存器全部还原，再照做被覆盖的两句。"""
    a = Asm(CAVE_S)
    a.push([0, 1, 2, 3], lr=True)
    a.ldr_lit(1, CNT)
    a.ldr_(2, 1)
    a.adds_i8(2, 1)
    a.str_(2, 1)
    a.pop([0, 1, 2, 3])
    a.replay(img, SCAN_HOOK, 4, B)
    a.pop([], pc=True)
    return a.assemble()


def cave_t():
    """包装 0x3A 处理：返回时 r0 / r1 和原处理一致（回去执行 strb r0,[r1]）。"""
    a = Asm(CAVE_T)
    a.push([], lr=True)
    a.bl(ms.CAVE_C)
    a.push([0, 1])
    a.ldr_lit(3, ms.CMDBUF)
    a.ldrb(2, 3)
    a.cmp(2, ms.CMD)
    a.bne('done')
    a.ldr_lit(2, CNT)
    a.ldr_(2, 2)
    a.strb(2, 3, 8)
    a.lsrs(2, 2, 8)
    a.strb(2, 3, 9)
    a.lsrs(2, 2, 8)
    a.strb(2, 3, 10)
    a.lsrs(2, 2, 8)
    a.strb(2, 3, 11)
    a.label('done')
    a.pop([0, 1])
    a.pop([], pc=True)
    return a.assemble()


def apply(img):
    o = lambda x: x - B
    def put(addr, expect, new):
        cur = bytes(img[o(addr):o(addr) + len(expect)])
        assert cur == expect, f'{addr:#x}: {cur.hex()} != {expect.hex()}'
        img[o(addr):o(addr) + len(new)] = new
    s = cave_s(bytes(img))
    put(SCAN_HOOK, SCAN_ORIG, bl_bytes(SCAN_HOOK, CAVE_S))
    put(ms.CMD_DEFAULT, bl_bytes(ms.CMD_DEFAULT, ms.CAVE_C), bl_bytes(ms.CMD_DEFAULT, CAVE_T))
    for addr, code, nxt in ((CAVE_S, s, CAVE_T), (CAVE_T, cave_t(), CAVE_END)):
        assert addr + len(code) <= nxt, f'cave {addr:#x} too big ({len(code)})'
        assert not any(img[o(addr):o(addr) + len(code)]), f'cave {addr:#x} not empty'
        img[o(addr):o(addr) + len(code)] = code
    return img


RANGES = ms.RANGES + f',{SCAN_HOOK - B:#x}-{SCAN_HOOK - B + 4:#x},{CAVE_S - B:#x}-{CAVE_END - B:#x}'

if __name__ == '__main__':
    img = bytearray(open(sys.argv[1], 'rb').read())
    open(sys.argv[2], 'wb').write(apply(img))
    print('ok sizes', len(cave_s()), len(cave_t()))
    print('flash_soc.py ranges:', RANGES)
