"""改进固件的版本号：命令 0x3A 应答的第 12 字节带上版本号，驱动据此判断键盘上是不是最新的改进固件。

- 原厂固件不认 0x3A（驱动看到的是没回显或哨兵原样回来）；
- 早期改进固件认 0x3A，但第 12 字节是请求里的 0（= 版本 0）；
- 打过这个补丁的是 1、2、……（每次改固件内容就加 1，和 RoyalKey/Firmware/ImprovedFirmware.swift 保持一致）。

usage: patch_version.py old|soc in.raw out.raw VERSION
  old：旧款主板（634 v4.10），打在 patch_fnnotify.py 之后
  soc：SoC 主板（909 v1.09），打在 patch_soc_fastscan.py 之后
"""
import struct
import sys
sys.path.insert(0, __file__.rsplit('/', 1)[0])
from thumbasm import Asm, bl_bytes

B = 0x1000200
VER_OFFSET = 12

# 旧款：0x3A 处理（patch_modesrc 的 CAVE_C）最后直接 pop 分发函数的栈帧返回，没法在外面包一层，
# 所以把应答末尾的 `movs r1,#0; str r1,[r4,#0x10]`（4 字节）换成 bl 到新代码，新代码补版本号后照做这两句。
# 那里 r0 = 命令缓冲区 0x20F64，r4 = 0x200EC。
OLD_CAVE_C = (0x101F700, 0x101F7C0)
OLD_CAVE_V, OLD_CAVE_END = 0x101F800, 0x101F840

# SoC：命令分发默认分支 bl 到 scanstat 的包装 CAVE_T（正常 bl/返回），在外面再包一层。
SOC_CMD_DEFAULT, SOC_CAVE_T, SOC_CMDBUF = 0x1022852, 0x10334E0, 0x21ADC
SOC_CAVE_V, SOC_CAVE_END = 0x1033600, 0x1033640


def old_cave(ver):
    a = Asm(OLD_CAVE_V)
    a.movs(2, ver)
    a.strb(2, 0, VER_OFFSET)
    a.movs(1, 0)
    a.str_(1, 4, 0x10)
    a.bx_lr()
    return a.assemble()


def soc_cave(ver):
    a = Asm(SOC_CAVE_V)
    a.push([], lr=True)
    a.bl(SOC_CAVE_T)
    a.push([0, 1])                 # 返回后分发函数要用 r0 / r1（strb r0,[r1]）
    a.ldr_lit(3, SOC_CMDBUF)
    a.ldrb(2, 3)
    a.cmp(2, 0x3A)
    a.bne('done')
    a.movs(2, ver)
    a.strb(2, 3, VER_OFFSET)
    a.label('done')
    a.pop([0, 1])
    a.pop([], pc=True)
    return a.assemble()


def apply(img, board, ver):
    assert 1 <= ver <= 255
    o = lambda x: x - B
    def cave(addr, end, code):
        assert addr + len(code) <= end, f'cave {addr:#x} too big ({len(code)})'
        assert not any(img[o(addr):o(addr) + len(code)]), f'cave {addr:#x} not empty'
        img[o(addr):o(addr) + len(code)] = code
    if board == 'old':
        lo, hi = OLD_CAVE_C
        tail = struct.pack('<HH', 0x2100, 0x6121)
        region = bytes(img[o(lo):o(hi)])
        assert region.count(tail) == 1, 'reply tail not found exactly once (input must be modesrc/fnnotify)'
        at = lo + region.index(tail)
        img[o(at):o(at) + 4] = bl_bytes(at, OLD_CAVE_V)
        cave(OLD_CAVE_V, OLD_CAVE_END, old_cave(ver))
        ranges = [(at, 4), (OLD_CAVE_V, OLD_CAVE_END - OLD_CAVE_V)]
    elif board == 'soc':
        cur = bytes(img[o(SOC_CMD_DEFAULT):o(SOC_CMD_DEFAULT) + 4])
        assert cur == bl_bytes(SOC_CMD_DEFAULT, SOC_CAVE_T), 'input must be scanstat/fastscan'
        img[o(SOC_CMD_DEFAULT):o(SOC_CMD_DEFAULT) + 4] = bl_bytes(SOC_CMD_DEFAULT, SOC_CAVE_V)
        cave(SOC_CAVE_V, SOC_CAVE_END, soc_cave(ver))
        ranges = [(SOC_CAVE_V, SOC_CAVE_END - SOC_CAVE_V)]   # 分发那条 bl 已在 scanstat 的范围里
    else:
        raise SystemExit('board must be old or soc')
    return img, ','.join(f'{a - B:#x}-{a - B + n:#x}' for a, n in ranges)


if __name__ == '__main__':
    board, src, dst, ver = sys.argv[1], sys.argv[2], sys.argv[3], int(sys.argv[4])
    img, r = apply(bytearray(open(src, 'rb').read()), board, ver)
    open(dst, 'wb').write(img)
    print('extra ranges:', r)
