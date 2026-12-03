"""Unicorn 测试 patch_soc_scanstat.py。usage: emu_soc_scanstat.py scanstat.raw"""
import sys, struct
from unicorn import *
from unicorn.arm_const import *
B = 0x1000200
img = open(sys.argv[1], 'rb').read()
STOP = 0x1000100
CNT, BUF, BUSY = 0x219DC + 0xE4, 0x21ADC, 0x2048D
FLAGS = range(0x20478, 0x2047F)
for a in sys.argv[2:]:               # --flags=0x…,0x…：扫键函数实际检查的忙标志（有的固件不连续）
    if a.startswith('--flags='):
        FLAGS = [int(x, 16) for x in a[8:].split(',')]
sys.argv = [a for a in sys.argv if not a.startswith('--flags=')]
SCAN = 0x10172E4

def mk():
    mu = Uc(UC_ARCH_ARM, UC_MODE_THUMB | UC_MODE_MCLASS)
    mu.mem_map(0x0, 0x10000); mu.mem_write(0, b'\x70\x47' * 0x8000)
    mu.mem_map(0x1000000, 0x50000); mu.mem_write(B, img)
    mu.mem_write(STOP, b'\x00\xbf' * 8)
    mu.mem_map(0x20000, 0x10000); mu.mem_map(0xF0000, 0x10000)
    mu.mem_write(0xF873C, struct.pack('<H', 0xFFEF))
    return mu

def call(mu, fn):
    mu.reg_write(UC_ARM_REG_SP, 0x2F000)
    for r, v in ((UC_ARM_REG_R4, 0x4444), (UC_ARM_REG_R6, 0x6666), (UC_ARM_REG_R7, 0x7777)): mu.reg_write(r, v)
    mu.reg_write(UC_ARM_REG_LR, STOP | 1)
    mu.emu_start(fn | 1, STOP, count=200000)
    return (mu.reg_read(UC_ARM_REG_SP) == 0x2F000 and mu.reg_read(UC_ARM_REG_R4) == 0x4444
            and mu.reg_read(UC_ARM_REG_R6) == 0x6666 and mu.reg_read(UC_ARM_REG_R7) == 0x7777)

fails = 0
def check(name, got, want):
    global fails
    if got != want: fails += 1
    print(f"{'OK ' if got == want else 'BAD'} {name}: got {got} want {want}")
rd = lambda mu, a, n: bytes(mu.mem_read(a, n))
cnt = lambda mu: struct.unpack('<I', rd(mu, CNT, 4))[0]

# 1. 正常扫键：每扫一次 +1，函数正常返回
mu = mk(); mu.mem_write(CNT, struct.pack('<I', 0xFFFFFFFE))
ok = all(call(mu, SCAN) for _ in range(3))
check('scan counts and wraps', (cnt(mu), ok), (1, True))
# 2. 忙标志置位时不扫、不计数
for f in FLAGS:
    mu = mk(); mu.mem_write(CNT, bytes(4)); mu.mem_write(f, b'\x01')
    ok = call(mu, SCAN)
    check(f'busy {f:#x}: no count', (cnt(mu), ok), (0, True))
# 3. 扫键结果和原补丁镜像一致（同样的 GPIO 输入，比较原始读数和稳定状态）
if len(sys.argv) > 2:
    ref = open(sys.argv[2], 'rb').read()
    def state(image):
        global img
        img = image; mu = mk()
        for _ in range(4): call(mu, SCAN)
        return rd(mu, 0x20F4A, 0x30)
    a = state(open(sys.argv[1], 'rb').read()); b = state(ref)
    img = open(sys.argv[1], 'rb').read()
    check('scan state same as reference', a == b, True)
# 4. 命令 0x3A 应答 [8..11] 带计数器，[2..4] 和原来一样
def cmd(mu, body):
    pkt = bytearray(64); pkt[:len(body)] = body; pkt[4] = 0xEE
    pkt[7] = (0xFF - sum(pkt[:7])) & 0xFF
    mu.mem_write(BUF, bytes(pkt))
    ok = call(mu, 0x10226A6)
    return rd(mu, BUF, 12), rd(mu, BUSY, 1), ok
mu = mk(); mu.mem_write(CNT, struct.pack('<I', 0x12345678))
mu.mem_write(0x219DC + 0xFD, bytes([6, 6, 2])); mu.mem_write(0x20B10, b'\x06')
buf, busy, ok = cmd(mu, [0x3A, 0])
check('0x3A reply', (buf[2:5].hex(), buf[8:12].hex(), busy, ok), ('020606', '78563412', b'\x01', True))
# 5. 其他命令不受影响：0x80 版本号、未知命令 0x3B
buf, busy, ok = cmd(mk(), [0x80])
check('0x80 still works', (buf[:3].hex(), ok), ('800901', True))
buf, busy, ok = cmd(mk(), [0x3B, 1, 2])
check('unknown 0x3B untouched', (buf[4], buf[8:12].hex(), busy, ok), (0xEE, '00000000', b'\x00', True))
print('FAILS', fails); sys.exit(1 if fails else 0)
