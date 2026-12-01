"""三模切换：开关 / Fn+小键盘快捷键 / 两者都用，由驱动通过新命令 0x3A 设置并保存在键盘里。

必须打在带救砖入口（patch_backdoor.py）的固件上。
usage: patch_modesrc.py in.raw out.raw [--source both|switch|hotkey] [--mode wired|24g|bt]
  --source / --mode 只决定刷机后配置页的初始值（刷机会重置配置页）。

配置结构体（RAM 0x20400，Flash 文件偏移 0x27E00，固件会自动保存）：
  [0x1F] 模式来源：0 = 两者都用，1 = 只用开关，2 = 只用快捷键
  [0x1E] 快捷键选的模式：0 = 2.4G，4 = 有线，5 = 蓝牙（沿用记住的通道）；其他值按有线处理
RAM 0x21F00：[0]=0xA5 魔数，[1]=上次读到的开关位置（“两者都用”时用来发现开关被拨动）

新命令 0x3A（BIT7 校验；0xBA 是同一条命令，经 2.4G 接收器时用，见 cave_c）：
  发送 3A 01 <来源> ...：设置模式来源并保存（当前模式不变）；发送 3A 00 ...：只读
  回复：[2]=模式来源，[3]=快捷键模式，[4]=当前实际模式（0–3 无线，4 有线，5/6 配对/休眠）
"""
import sys
sys.path.insert(0, __file__.rsplit('/', 1)[0])
from thumbasm import Asm, bl_bytes

B = 0x1000200
READ_MODE = 0x1010CA6          # 原读开关函数
BT_LOGIC = 0x1010CC4           # 原函数里“蓝牙档：取记住的通道”，返回 r0，结尾 bx lr
CONN_SUB_CHECK = 0x1011FFA     # 连接按键处理：cmp r1,#1; bne return
CMD_DEFAULT = 0x1019576        # 命令分发默认分支：strb r1,[r4]; b epilogue（r1=0，r4=0x200EC）
CAVE_A, CAVE_B, CAVE_C = 0x101F640, 0x101F6C0, 0x101F700
CAVE_END = 0x101F7C0

GPIO_IN = 0xF873C              # 开关引脚：bit4、bit3
CFG = 0x20400
CFG_MODE, CFG_SRC = 0x1E, 0x1F
LAST_HW = 0x21F00
DIRTY = 0x200DC                # 置 1 后固件会保存配置
CMDBUF = 0x20F64
STATE = 0x20338                # [0] 当前模式
CMD = 0x3A

FN_TABLES = (0x2C920, 0x2CB20, 0x2CD20, 0x2CF20)
FN_KEYS = {0x16C: 4, 0x184: 0, 0x19C: 5}   # 小键盘 / → 有线，* → 2.4G，- → 蓝牙
SOURCES = {'both': 0, 'switch': 1, 'hotkey': 2}
MODES = {'24g': 0, 'wired': 4, 'bt': 5}


def cave_a():
    """新的读模式函数。返回 0（2.4G）、1–3（蓝牙通道）或 4（有线）。"""
    a = Asm(CAVE_A)
    a.push([4], lr=True)
    # 读硬件开关位置 → r2（0 / 4 / 5）
    a.ldr_lit(3, GPIO_IN)
    a.ldrh(3, 3)
    a.movs(2, 4)
    a.lsls(1, 3, 27)          # bit4 → N
    a.bmi('hw_done')
    a.movs(2, 5)
    a.lsls(1, 3, 28)          # bit3 → N
    a.bpl('hw_done')
    a.movs(2, 0)
    a.label('hw_done')
    a.ldr_lit(4, CFG)
    a.ldrb(1, 4, CFG_SRC)
    a.cmp(1, 1)
    a.beq('use_r2')           # 只用开关
    a.cmp(1, 2)
    a.beq('use_cfg')          # 只用快捷键
    # 两者都用：开关位置变了（或刚开机）就跟开关走
    a.ldr_lit(3, LAST_HW)
    a.ldrb(0, 3)
    a.cmp(0, 0xA5)
    a.bne('take_hw')
    a.ldrb(0, 3, 1)
    a.cmp_r(0, 2)
    a.beq('use_cfg')
    a.label('take_hw')
    a.movs(0, 0xA5)
    a.strb(0, 3)
    a.strb(2, 3, 1)
    a.strb(2, 4, CFG_MODE)
    a.label('use_cfg')
    a.ldrb(2, 4, CFG_MODE)
    a.cmp(2, 0)
    a.beq('use_r2')
    a.cmp(2, 4)
    a.beq('use_r2')
    a.cmp(2, 5)
    a.beq('use_r2')
    a.movs(2, 4)              # 无效值按有线
    a.label('use_r2')
    a.cmp(2, 5)
    a.bne('ret_r2')
    a.bl(BT_LOGIC)
    a.pop([4], pc=True)
    a.label('ret_r2')
    a.adds_i3(0, 2, 0)
    a.pop([4], pc=True)
    return a.assemble()


def cave_b():
    """连接按键处理新增子类型 2：按下时记下模式并标记保存。
    进入时 r0=模式值，r1=子类型，r4=是否按下；栈上是处理函数的 {r0,r1,r4,r5,lr}。"""
    a = Asm(CAVE_B)
    a.cmp(1, 1)
    a.bne('s2')
    a.bx_lr()                 # 子类型 1：回原代码
    a.label('s2')
    a.cmp(1, 2)
    a.bne('out')
    a.cmp(4, 0)
    a.beq('out')
    a.ldr_lit(2, CFG)
    a.ldrb(3, 2, CFG_SRC)
    a.cmp(3, 1)
    a.beq('out')              # 只用开关：快捷键完全不起作用，也不触发保存
    a.strb(0, 2, CFG_MODE)
    a.ldr_lit(2, DIRTY)
    a.movs(3, 1)
    a.strb(3, 2)
    a.label('out')
    a.pop([2, 3, 4, 5], pc=True)
    return a.assemble()


def cave_c():
    """命令分发默认分支。进入时 r1=0、r4=0x200EC（[0]=忙标志，收到命令时置 1），栈上是分发函数的 {r4,lr}。"""
    a = Asm(CAVE_C)
    a.ldr_lit(0, CMDBUF)
    a.ldrb(2, 0)
    a.cmp(2, CMD)
    a.beq('ours')
    # 0xBA（= 0x3A | 0x80）同样处理：无线收到命令后只有最高位为 1 的命令才把应答发回接收器（0x1018448），
    # 经 2.4G 接收器时驱动发 0xBA
    a.cmp(2, CMD | 0x80)
    a.bne('clear')
    a.label('ours')
    # 校验和：前 8 字节相加低 8 位应为 0xFF（校验失败的包也会走默认分支）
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
    a.ldr_lit(3, CFG)
    a.ldrb(2, 0, 1)
    a.cmp(2, 1)
    a.bne('reply')
    a.ldrb(2, 0, 2)
    a.cmp(2, 2)
    a.bhi('reply')            # 只接受 0–2
    a.strb(2, 3, CFG_SRC)
    # 换切换方式时保持当前模式不变：记下现在的开关位置（不算“拨动”），快捷键模式设成当前模式
    a.ldr_lit(2, GPIO_IN)
    a.ldrh(2, 2)
    a.movs(1, 4)
    a.lsls(2, 2, 27)          # bit4 → N
    a.bmi('hw')
    a.movs(1, 5)
    a.lsls(2, 2, 1)           # bit3 → N
    a.bpl('hw')
    a.movs(1, 0)
    a.label('hw')
    a.ldr_lit(2, LAST_HW)
    a.strb(1, 2, 1)
    a.movs(1, 0xA5)
    a.strb(1, 2)
    a.ldr_lit(2, STATE)
    a.ldrb(2, 2)
    a.cmp(2, 4)
    a.beq('put')
    a.cmp(2, 0)
    a.beq('put')
    a.cmp(2, 3)
    a.bhi('dirty')            # 配对中 / 休眠：不动
    a.movs(2, 5)              # 蓝牙 1–3
    a.label('put')
    a.strb(2, 3, CFG_MODE)
    a.label('dirty')
    a.ldr_lit(2, DIRTY)
    a.movs(1, 1)
    a.strb(1, 2)
    a.label('reply')
    a.ldrb(2, 3, CFG_SRC)
    a.strb(2, 0, 2)
    a.ldrb(2, 3, CFG_MODE)
    a.strb(2, 0, 3)
    a.ldr_lit(2, STATE)
    a.ldrb(2, 2)
    a.strb(2, 0, 4)
    # 跟原厂 GET 命令一样：忙标志保持 1，主机读应答时整包回显改过的缓冲区
    a.movs(1, 0)
    a.str_(1, 4, 0x10)
    a.movs(1, 0x40)
    a.str_(1, 4, 0x0C)
    a.pop([4], pc=True)
    a.label('clear')          # 不是 0x3A 或校验失败：原来的动作，清忙标志
    a.movs(1, 0)
    a.strb(1, 4)
    a.pop([4], pc=True)
    return a.assemble()


def apply(img, source='both', mode='wired'):
    o = lambda x: x - B
    assert img[0x1F400:0x1F402] == bytes.fromhex('10b5'), 'input has no backdoor'

    def put(addr, expect, new):
        cur = bytes(img[o(addr):o(addr) + len(expect)])
        assert cur == expect, f'{addr:#x}: {cur.hex()} != {expect.hex()}'
        img[o(addr):o(addr) + len(new)] = new

    import struct
    h = lambda *v: b''.join(struct.pack('<H', x) for x in v)
    put(READ_MODE, bytes.fromhex('ca48818bc90604d4'), h(0xB500) + bl_bytes(READ_MODE + 2, CAVE_A) + h(0xBD00))
    put(CONN_SUB_CHECK, h(0x2901, 0xD13E), bl_bytes(CONN_SUB_CHECK, CAVE_B))
    put(CMD_DEFAULT, h(0x7021, 0xE7C4), bl_bytes(CMD_DEFAULT, CAVE_C))

    for addr, code in ((CAVE_A, cave_a()), (CAVE_B, cave_b()), (CAVE_C, cave_c())):
        nxt = min(x for x in (CAVE_B, CAVE_C, CAVE_END) if x > addr)
        assert addr + len(code) <= nxt, f'cave at {addr:#x} too big ({len(code)} bytes)'
        assert all(x == 0 for x in img[o(addr):o(addr) + len(code)]), 'cave not empty'
        img[o(addr):o(addr) + len(code)] = code

    for t in FN_TABLES:
        for off, m in FN_KEYS.items():
            assert img[t + off:t + off + 4] == bytes(4), hex(t + off)
            img[t + off:t + off + 4] = bytes([0x0E, 0x02, m, 0x00])

    # 配置页初始值（0x27E1E/0x27E1F 原来都是 0）
    assert img[0x27E1E:0x27E20] == bytes(2)
    img[0x27E1E] = MODES[mode]
    img[0x27E1F] = SOURCES[source]
    return img


CODE_RANGES = '0x102fa-0x102fe,0x1f400-0x1f424,0x10248-0x10249,0x10aa6-0x10aae,0x11dfa-0x11dfe,0x19376-0x1937a,0x1f440-0x1f5c0'

if __name__ == '__main__':
    args = sys.argv[1:]
    opts = {'--source': 'both', '--mode': 'wired'}
    for k in list(opts):
        if k in args:
            i = args.index(k); opts[k] = args[i + 1]; del args[i:i + 2]
    img = bytearray(open(args[0], 'rb').read())
    open(args[1], 'wb').write(apply(img, opts['--source'], opts['--mode']))
    print('ok', opts, 'cave sizes', len(cave_a()), len(cave_b()), len(cave_c()))
    print('flash.py ranges:', CODE_RANGES)
