"""Y98/D98 SoC 版（909_v109）：三模切换方式（开关 / Fn+小键盘 / 两者都用），驱动用命令 0x3A 设置。
必须打在 patch_soc_backdoor.py 的输出上。
usage: patch_soc_modesrc.py backdoor.raw out.raw [--default both|switch|hotkey]
  --default：配置里还没设过（0xFF，包括恢复出厂后）时用的切换方式。开关坏掉的键盘用 hotkey。

这块板子的模式编号：5 = 2.4G，6 = 有线，0–4 = 蓝牙通道（配置 +0x1E）；这里用 7 表示“蓝牙，沿用记住的通道”。
开关引脚（GPIO 0xF873C）：第 3 位 = 1、第 4 位 = 0 → 有线；第 3 位 = 0、第 4 位 = 1 → 2.4G；其他 → 蓝牙。

配置结构体 0x219DC（0x100 字节，整体存 Flash 0x1040000，原厂 +0xA0 以后是各灯效的颜色，+0xE2 以后没人用，默认全 0xFF）：
  +0xFF 切换方式：0 两者都用，1 只用开关，2 只用快捷键；其他值 → --default
  +0xFE 快捷键选的模式：5 / 6 / 7；其他值 → 6（有线）
  +0xFD 上次看到的开关位置（5 / 6 / 7），“两者都用”时用来发现开关被拨动；随配置一起保存，所以关机时拨过也能发现
保存标志 0x20478（置 1 后主循环把配置写回 Flash）。

命令 0x3A（BIT7 校验，分发函数已先验过）：
  3A 00 …：只读；3A 01 <方式> …：设置并保存（当前模式不变）
  应答：[2] 方式（已套用默认值），[3] 快捷键模式，[4] 当前模式（0x20B10：0–4 蓝牙，5 2.4G，6 有线）
"""
import sys, hashlib
sys.path.insert(0, __file__.rsplit('/', 1)[0])
from thumbasm import Asm, bl_bytes

B = 0x1000200
READ_MODE = 0x1015232          # 原读开关函数，返回模式
CONN_SUB = 0x10178AA           # 连接按键处理里 `cmp r0,#1; bne 返回`，下一句 `b 0x1017A4E` 是子类型 1
CMD_DEFAULT = 0x1022852        # 命令分发默认分支 `movs r0,#0; ldr r1,=忙标志`，下一句 `strb r0,[r1]`
HW_FN, CAVE_A, CAVE_B, CAVE_C = 0x1033340, 0x1033380, 0x10333E0, 0x1033420
CAVE_END = 0x10334C0

GPIO_IN = 0xF873C
CFG = 0x219DC
CFGX = CFG + 0xE0              # ldrb 立即数偏移最多 31，用 +0xE0 作基址
X_LAST, X_MODE, X_SRC = 0x1D, 0x1E, 0x1F
BT_CH = 0x1E                   # CFG + 0x1E：记住的蓝牙通道
DIRTY = 0x20478
BUSY = 0x2048D
CMDBUF = 0x21ADC
CUR_MODE = 0x20B10
RESP_A, RESP_B = 0x204A4, 0x204A0   # GET 命令应答时：[0x204A4] = 0，[0x204A0] = 0x40
CMD = 0x3A
M_24G, M_WIRED, M_BT = 5, 6, 7

FN_TABLES = (0x44880, 0x44A80, 0x44C80, 0x44E80)
FN_KEYS = {0x16C: M_WIRED, 0x184: M_24G, 0x19C: M_BT}   # 小键盘 / * -
SOURCES = {'both': 0, 'switch': 1, 'hotkey': 2}
BACKDOOR_SHA = '38b43270c9b96f9f'


def hw_fn():
    """返回 r0 = 开关位置（5 / 6 / 7），只动 r0、r3。"""
    a = Asm(HW_FN)
    a.ldr_lit(3, GPIO_IN)
    a.ldrh(3, 3)
    a.movs(0, M_BT)
    a.lsls(3, 3, 27)          # bit4 → N，bit3 → bit30
    a.bmi('b4')
    a.lsls(3, 3, 1)           # bit3 → N
    a.bpl('done')             # 两位都是 0：蓝牙
    a.movs(0, M_WIRED)        # bit3 = 1、bit4 = 0
    a.bx_lr()
    a.label('b4')
    a.lsls(3, 3, 1)
    a.bmi('done')             # 两位都是 1：蓝牙
    a.movs(0, M_24G)          # bit4 = 1、bit3 = 0
    a.label('done')
    a.bx_lr()
    return a.assemble()


def src_in(a, rd, base, default, label):
    """rd = 切换方式（0xFF 等非法值换成默认值）"""
    a.ldrb(rd, base, X_SRC)
    a.cmp(rd, 2)
    a.bls(label)
    a.movs(rd, default)
    a.label(label)


def cave_a(default):
    """新的读开关函数，返回模式（0–4 蓝牙通道，5 2.4G，6 有线）。"""
    a = Asm(CAVE_A)
    a.push([4], lr=True)
    a.bl(HW_FN)
    a.adds_i3(2, 0, 0)        # r2 = 开关位置
    a.ldr_lit(4, CFGX)
    src_in(a, 1, 4, default, 'src_ok')
    a.cmp(1, 1)
    a.beq('use_r2')           # 只用开关
    a.cmp(1, 2)
    a.beq('use_cfg')          # 只用快捷键
    a.ldrb(0, 4, X_LAST)      # 两者都用：开关位置变了就跟开关走
    a.cmp_r(0, 2)
    a.beq('use_cfg')
    a.strb(2, 4, X_LAST)
    a.strb(2, 4, X_MODE)
    a.label('use_cfg')
    a.ldrb(2, 4, X_MODE)
    a.cmp(2, M_24G)
    a.beq('use_r2')
    a.cmp(2, M_WIRED)
    a.beq('use_r2')
    a.cmp(2, M_BT)
    a.beq('use_r2')
    a.movs(2, M_WIRED)
    a.label('use_r2')
    a.cmp(2, M_BT)
    a.bne('ret_r2')
    a.ldr_lit(3, CFG)         # 蓝牙：和原厂一样取记住的通道，不小于 5 时用 0
    a.ldrb(0, 3, BT_CH)
    a.cmp(0, 4)
    a.bls('done')
    a.movs(0, 0)
    a.b('done')
    a.label('ret_r2')
    a.adds_i3(0, 2, 0)
    a.label('done')
    a.pop([4], pc=True)
    return a.assemble()


def cave_b(default):
    """连接按键子类型 2。进入时 r0 = 子类型，r4 = 是否按下，[sp] = 动作字节（栈上是处理函数的 {r0,r1,r4,lr}）。"""
    a = Asm(CAVE_B)
    a.cmp(0, 1)
    a.bne('s2')
    a.bx_lr()                 # 子类型 1：回原代码（下一句 b 0x1017A4E）
    a.label('s2')
    a.cmp(0, 2)
    a.bne('out')
    a.cmp(4, 0)
    a.beq('out')
    a.ldr_lit(2, CFGX)
    src_in(a, 3, 2, default, 'src_ok')
    a.cmp(3, 1)
    a.beq('out')              # 只用开关：快捷键不起作用，也不保存
    a.add_sp(1, 0)
    a.ldrb(1, 1, 2)           # 动作字节 [2] = 模式
    a.strb(1, 2, X_MODE)
    a.ldr_lit(2, DIRTY)
    a.movs(3, 1)
    a.strb(3, 2)
    a.label('out')
    a.pop([2, 3, 4], pc=True)
    return a.assemble()


def cave_c(default):
    """命令分发默认分支。返回 r0 = 忙标志的新值、r1 = 忙标志地址（回去后执行原来的 strb r0,[r1]）。
    0x3A 时忙标志保持 1：跟原厂 GET 命令一样，主机读应答时整包回显改过的缓冲区。"""
    a = Asm(CAVE_C)
    a.push([], lr=True)
    a.ldr_lit(3, CMDBUF)
    a.ldrb(0, 3)
    a.cmp(0, CMD)
    a.bne('other')
    a.ldr_lit(2, CFGX)
    a.ldrb(0, 3, 1)
    a.cmp(0, 1)
    a.bne('reply')
    a.ldrb(0, 3, 2)
    a.cmp(0, 2)
    a.bhi('reply')            # 只接受 0–2
    a.strb(0, 2, X_SRC)
    # 换方式时当前模式不变：记下现在的开关位置，快捷键模式设成当前模式
    a.push([3])
    a.bl(HW_FN)
    a.pop([3])
    a.strb(0, 2, X_LAST)
    a.ldr_lit(0, CUR_MODE)
    a.ldrb(0, 0)
    a.cmp(0, M_24G)
    a.beq('put')
    a.cmp(0, M_WIRED)
    a.beq('put')
    a.cmp(0, 4)
    a.bhi('dirty')
    a.movs(0, M_BT)
    a.label('put')
    a.strb(0, 2, X_MODE)
    a.label('dirty')
    a.ldr_lit(0, DIRTY)
    a.movs(1, 1)
    a.strb(1, 0)
    a.label('reply')
    src_in(a, 0, 2, default, 'src_ok')
    a.strb(0, 3, 2)
    a.ldrb(0, 2, X_MODE)
    a.strb(0, 3, 3)
    a.ldr_lit(0, CUR_MODE)
    a.ldrb(0, 0)
    a.strb(0, 3, 4)
    a.ldr_lit(0, RESP_A)
    a.movs(1, 0)
    a.str_(1, 0)
    a.ldr_lit(0, RESP_B)
    a.movs(1, 0x40)
    a.str_(1, 0)
    a.movs(0, 1)
    a.b('ret')
    a.label('other')
    a.movs(0, 0)
    a.label('ret')
    a.ldr_lit(1, BUSY)
    a.pop([], pc=True)
    return a.assemble()


def apply(img, default='both'):
    import struct
    dflt = SOURCES[default]
    assert hashlib.sha256(img).hexdigest().startswith(BACKDOOR_SHA), 'input is not the backdoor image'
    o = lambda x: x - B
    h = lambda *v: b''.join(struct.pack('<H', x) for x in v)

    def put(addr, expect, new):
        cur = bytes(img[o(addr):o(addr) + len(expect)])
        assert cur == expect, f'{addr:#x}: {cur.hex()} != {expect.hex()}'
        img[o(addr):o(addr) + len(new)] = new

    put(READ_MODE, bytes.fromhex('1a482030808b0821'), h(0xB500) + bl_bytes(READ_MODE + 2, CAVE_A) + h(0xBD00))
    put(CONN_SUB, h(0x2801, 0xD17E), bl_bytes(CONN_SUB, CAVE_B))
    put(CMD_DEFAULT, bytes.fromhex('00205949'), bl_bytes(CMD_DEFAULT, CAVE_C))

    caves = [(HW_FN, hw_fn()), (CAVE_A, cave_a(dflt)), (CAVE_B, cave_b(dflt)), (CAVE_C, cave_c(dflt))]
    starts = [c[0] for c in caves] + [CAVE_END]
    for (addr, code), nxt in zip(caves, starts[1:]):
        assert addr + len(code) <= nxt, f'cave {addr:#x} too big ({len(code)})'
        assert not any(img[o(addr):o(addr) + len(code)]), f'cave {addr:#x} not empty'
        img[o(addr):o(addr) + len(code)] = code

    for t in FN_TABLES:
        for off, m in FN_KEYS.items():
            assert img[t + off:t + off + 4] == bytes(4), hex(t + off)
            img[t + off:t + off + 4] = bytes([0x0E, 0x02, m, 0x00])
    return img


RANGES = ('0x10358-0x1035c,0x33100-0x33140,'                       # 救砖入口
          f'{READ_MODE - B:#x}-{READ_MODE - B + 8:#x},{CONN_SUB - B:#x}-{CONN_SUB - B + 4:#x},'
          f'{CMD_DEFAULT - B:#x}-{CMD_DEFAULT - B + 4:#x},{HW_FN - B:#x}-{CAVE_END - B:#x},'
          + ','.join(f'{t + 0x16c:#x}-{t + 0x1a0:#x}' for t in FN_TABLES))

if __name__ == '__main__':
    args = sys.argv[1:]
    default = 'both'
    if '--default' in args:
        i = args.index('--default'); default = args[i + 1]; del args[i:i + 2]
    img = bytearray(open(args[0], 'rb').read())
    open(args[1], 'wb').write(apply(img, default))
    print('ok default', default, 'sizes', len(hw_fn()), len(cave_a(0)), len(cave_b(0)), len(cave_c(0)))
    print('flash_soc.py ranges:', RANGES)
