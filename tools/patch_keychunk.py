"""旧款主板（634 v4.10）：经 2.4G 接收器也能读写键位表（4.10.12）。
必须打在 patch_modesrc.py 之后（接管它在命令分发默认分支放的 bl CAVE_C）。
usage: patch_keychunk.py in.raw out.raw

背景：经 0x2420 接收器，键盘的应答只有前 20 字节能传回电脑（2026-12-02 黑色 D98 实测），而且只有命令码最高位为 1
的命令才回应答（0x1018448）。原厂读键位表（0x89）一页 64 字节，写键位表（0x09）一页 56 字节，经无线都传不全。
所以加两条小包命令（命令码 0x3B / 0x3C，最高位置 1 的 0xBB / 0xBC 是同一条，经接收器时用）：

0x3B 读：[1]=配置档 0–2，[2]=槽位 0–124（4 字节一个槽）
  应答 [3]=状态（0 成功，1 参数不对），[4..19]=Flash 里这个配置档从这个槽位起 16 字节键位表
  （键位表在 Flash 0x1028100 + 配置档 × 512，和原厂 0x89 读的是同一处）
0x3C 写，[1]=操作：
  0 装入：[2]=配置档，把这个配置档 Flash 里的 512 字节键位表拷进写入缓冲区 0x20FA4
  1 改：[2]=槽位，[3]=字节数 1–12，数据在 [8..]，写进缓冲区 槽位 × 4 起（不超过 512）
  2 提交：[2]=配置档，必须是当前激活的配置档（RAM 0x20400[0]），置 0x200E3 = 1，
    主循环（0x101885A）就把缓冲区 512 字节写进激活配置档的 Flash，和原厂 0x09 写完第 9 页一样
  应答 [3]=状态（0 成功，1 参数不对），[4]=无线收到的命令包长度（0x20F00，有线时没意义），[8..19] 回显
校验和和原厂一样：前 8 字节相加低 8 位为 0xFF。别的命令照旧交给 patch_modesrc 的 CAVE_C。
"""
import sys
sys.path.insert(0, __file__.rsplit('/', 1)[0])
from thumbasm import Asm, bl_bytes
import patch_modesrc as ms

B = 0x1000200
CMD_DEFAULT = ms.CMD_DEFAULT
CMDBUF, CFG = ms.CMDBUF, ms.CFG
KEYMAP = 0x1028100            # Flash 键位表，配置档 × 0x200
STAGING = 0x20FA4             # 写入缓冲区（原厂 0x09 也用它）
COMMIT = 0x200E3              # 置 1 后主循环把缓冲区写进激活配置档
RXLEN = 0x20F00               # 无线命令包长度
READ, WRITE = 0x3B, 0x3C
CHUNK, PUT_MAX = 16, 12
CAVE_K, CAVE_END = 0x101FA00, 0x101FC00


def cave_k():
    """进入时 r1=0、r4=0x200EC，栈上是分发函数的 {r4,lr}（和 CAVE_C 一样）。"""
    a = Asm(CAVE_K)
    a.ldr_lit(0, CMDBUF)
    a.ldrb(2, 0)
    a.lsls(3, 2, 25)
    a.lsrs(3, 3, 25)              # 命令码去掉最高位
    a.cmp(3, READ)
    a.beq('ours')
    a.cmp(3, WRITE)
    a.beq('ours')
    a.ldr_lit(3, ms.CAVE_C | 1)   # 别的命令照旧
    a.bx(3)

    a.label('ours')
    a.movs(1, 0)
    a.movs(2, 0)
    a.label('sum')
    a.ldrb_r(3, 0, 2)
    a.adds_r(1, 1, 3)
    a.adds_i3(2, 2, 1)
    a.cmp(2, 8)
    a.blt('sum')
    a.uxtb(1, 1)
    a.cmp(1, 0xFF)
    a.bne('clear')
    a.push([5, 6, 7])
    a.movs(6, 1)                  # 状态：先当参数不对
    a.ldrb(1, 0)
    a.lsls(1, 1, 25)
    a.lsrs(1, 1, 25)
    a.cmp(1, READ)
    a.bne('write')

    # ---- 读 16 字节 ----
    a.ldrb(1, 0, 1)
    a.cmp(1, 2)
    a.bhi('done')
    a.ldrb(2, 0, 2)
    a.cmp(2, 128 - CHUNK // 4)
    a.bhi('done')
    a.lsls(1, 1, 9)
    a.lsls(2, 2, 2)
    a.adds_r(1, 1, 2)
    a.ldr_lit(2, KEYMAP)
    a.adds_r(1, 1, 2)             # r1 = Flash 源地址
    a.movs(2, 0)
    a.label('rloop')
    a.ldrb_r(3, 1, 2)
    a.adds_i3(5, 2, 4)
    a.strb_r(3, 0, 5)             # 应答 [4 + i]
    a.adds_i3(2, 2, 1)
    a.cmp(2, CHUNK)
    a.blt('rloop')
    a.movs(6, 0)
    a.b('done')

    a.label('write')
    a.ldrb(1, 0, 1)               # 操作
    a.cmp(1, 0)
    a.bne('put')
    # ---- 装入：Flash 512 字节 → 缓冲区 ----
    a.ldrb(1, 0, 2)
    a.cmp(1, 2)
    a.bhi('done')
    a.lsls(1, 1, 9)
    a.ldr_lit(2, KEYMAP)
    a.adds_r(1, 1, 2)
    a.ldr_lit(5, STAGING)
    a.movs(7, 2)
    a.lsls(7, 7, 8)               # 512
    a.movs(2, 0)
    a.label('lloop')
    a.ldrb_r(3, 1, 2)
    a.strb_r(3, 5, 2)
    a.adds_i3(2, 2, 1)
    a.cmp_r(2, 7)
    a.blt('lloop')
    a.movs(6, 0)
    a.b('done')

    a.label('put')
    a.cmp(1, 1)
    a.bne('commit')
    # ---- 改：[8..8+n) → 缓冲区[槽位 × 4 ..] ----
    a.ldrb(2, 0, 2)
    a.ldrb(3, 0, 3)
    a.cmp(3, 0)
    a.beq('done')
    a.cmp(3, PUT_MAX)
    a.bhi('done')
    a.lsls(2, 2, 2)
    a.adds_r(7, 2, 3)
    a.movs(1, 2)
    a.lsls(1, 1, 8)               # 512
    a.cmp_r(7, 1)
    a.bhi('done')
    a.ldr_lit(5, STAGING)
    a.adds_r(5, 5, 2)
    a.adds_i3(2, 0, 7)
    a.adds_i3(2, 2, 1)            # r2 = 命令 [8]
    a.movs(1, 0)
    a.label('ploop')
    a.ldrb_r(7, 2, 1)
    a.strb_r(7, 5, 1)
    a.adds_i3(1, 1, 1)
    a.cmp_r(1, 3)
    a.blt('ploop')
    a.movs(6, 0)
    a.b('done')

    a.label('commit')
    a.cmp(1, 2)
    a.bne('done')
    a.ldrb(1, 0, 2)
    a.ldr_lit(2, CFG)
    a.ldrb(2, 2)
    a.cmp_r(1, 2)
    a.bne('done')                 # 只能写激活的配置档（主循环按激活档写 Flash）
    a.ldr_lit(2, COMMIT)
    a.movs(1, 1)
    a.strb(1, 2)
    a.movs(6, 0)

    a.label('done')
    a.strb(6, 0, 3)
    a.ldrb(1, 0)
    a.lsls(1, 1, 25)
    a.lsrs(1, 1, 25)
    a.cmp(1, WRITE)
    a.bne('reply')
    a.ldr_lit(1, RXLEN)
    a.ldrb(1, 1)
    a.strb(1, 0, 4)
    a.label('reply')
    a.pop([5, 6, 7])
    # 跟原厂 GET 命令一样：忙标志保持 1，主机读应答时整包回显改过的缓冲区
    a.movs(1, 0)
    a.str_(1, 4, 0x10)
    a.movs(1, 0x40)
    a.str_(1, 4, 0x0C)
    a.pop([4], pc=True)
    a.label('clear')              # 校验失败：原来的动作，清忙标志
    a.movs(1, 0)
    a.strb(1, 4)
    a.pop([4], pc=True)
    return a.assemble()


def apply(img):
    o = lambda x: x - B
    cur = bytes(img[o(CMD_DEFAULT):o(CMD_DEFAULT) + 4])
    assert cur == bl_bytes(CMD_DEFAULT, ms.CAVE_C), f'{CMD_DEFAULT:#x}: {cur.hex()} (input must be patch_modesrc output)'
    img[o(CMD_DEFAULT):o(CMD_DEFAULT) + 4] = bl_bytes(CMD_DEFAULT, CAVE_K)
    code = cave_k()
    assert CAVE_K + len(code) <= CAVE_END, f'cave too big ({len(code)})'
    assert not any(img[o(CAVE_K):o(CAVE_K) + len(code)]), 'cave not empty'
    img[o(CAVE_K):o(CAVE_K) + len(code)] = code
    ranges = [(CMD_DEFAULT, 4), (CAVE_K, CAVE_END - CAVE_K)]
    return img, ','.join(f'{a - B:#x}-{a - B + n:#x}' for a, n in ranges)


if __name__ == '__main__':
    img, r = apply(bytearray(open(sys.argv[1], 'rb').read()))
    open(sys.argv[2], 'wb').write(img)
    print('cave size', len(cave_k()))
    print('extra ranges:', r)
