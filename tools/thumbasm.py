"""极简 Thumb-1（Cortex-M0）汇编器，只支持补丁用到的指令，带标签和字面量池。

用法：
    a = Asm(base=0x101F640)
    a.label('top'); a.movs(0, 5); a.bne('top'); a.bl(0x1011D24); a.ldr_lit(1, 0x21F00)
    code = a.assemble()   # bytes，字面量放在末尾（自动 4 字节对齐）
"""
import struct

COND = {'eq': 0, 'ne': 1, 'cs': 2, 'hs': 2, 'cc': 3, 'lo': 3, 'mi': 4, 'pl': 5,
        'hi': 8, 'ls': 9, 'ge': 10, 'lt': 11, 'gt': 12, 'le': 13}


def bl_bytes(at, target):
    off = target - (at + 4)
    assert -(1 << 24) <= off < (1 << 24) and off % 2 == 0
    s = 1 if off < 0 else 0
    i1, i2 = (off >> 23) & 1, (off >> 22) & 1
    j1, j2 = (~i1 ^ s) & 1, (~i2 ^ s) & 1
    return struct.pack('<HH', 0xF000 | (s << 10) | ((off >> 12) & 0x3FF),
                       0xD000 | (j1 << 13) | (j2 << 11) | ((off >> 1) & 0x7FF))


class Asm:
    def __init__(self, base):
        assert base % 4 == 0
        self.base = base
        self.items = []      # (kind, args)
        self.labels = {}
        self.lits = []       # 字面量值，按出现顺序去重

    # ---- 伪指令 ----
    def label(self, name):
        self.items.append(('label', name))

    def _h(self, v):
        assert 0 <= v <= 0xFFFF
        self.items.append(('h', v))

    @staticmethod
    def _r(*rs):
        for r in rs:
            assert 0 <= r <= 7, f'low register expected, got r{r}'

    # ---- 指令 ----
    def movs(self, rd, imm): self._r(rd); assert 0 <= imm <= 255; self._h(0x2000 | rd << 8 | imm)
    def cmp(self, rn, imm): self._r(rn); assert 0 <= imm <= 255; self._h(0x2800 | rn << 8 | imm)
    def cmp_r(self, rn, rm): self._r(rn, rm); self._h(0x4280 | rm << 3 | rn)
    def adds_i3(self, rd, rn, imm): self._r(rd, rn); assert 0 <= imm <= 7; self._h(0x1C00 | imm << 6 | rn << 3 | rd)
    def adds_i8(self, rd, imm): self._r(rd); assert 0 <= imm <= 255; self._h(0x3000 | rd << 8 | imm)
    def adds_r(self, rd, rn, rm): self._r(rd, rn, rm); self._h(0x1800 | rm << 6 | rn << 3 | rd)
    def uxtb(self, rd, rm): self._r(rd, rm); self._h(0xB2C0 | rm << 3 | rd)
    def lsls(self, rd, rm, imm): self._r(rd, rm); assert 0 <= imm <= 31; self._h(0x0000 | imm << 6 | rm << 3 | rd)
    def lsrs(self, rd, rm, imm): self._r(rd, rm); assert 1 <= imm <= 31; self._h(0x0800 | imm << 6 | rm << 3 | rd)
    def ldrb(self, rt, rn, imm=0): self._r(rt, rn); assert 0 <= imm <= 31; self._h(0x7800 | imm << 6 | rn << 3 | rt)
    def strb(self, rt, rn, imm=0): self._r(rt, rn); assert 0 <= imm <= 31; self._h(0x7000 | imm << 6 | rn << 3 | rt)
    def ldrb_r(self, rt, rn, rm): self._r(rt, rn, rm); self._h(0x5C00 | rm << 6 | rn << 3 | rt)
    def ldrh(self, rt, rn, imm=0): self._r(rt, rn); assert imm % 2 == 0 and 0 <= imm <= 62; self._h(0x8800 | (imm // 2) << 6 | rn << 3 | rt)
    def ldr_(self, rt, rn, imm=0): self._r(rt, rn); assert imm % 4 == 0 and 0 <= imm <= 124; self._h(0x6800 | (imm // 4) << 6 | rn << 3 | rt)
    def str_(self, rt, rn, imm=0): self._r(rt, rn); assert imm % 4 == 0 and 0 <= imm <= 124; self._h(0x6000 | (imm // 4) << 6 | rn << 3 | rt)
    def strh(self, rt, rn, imm=0): self._r(rt, rn); assert imm % 2 == 0 and 0 <= imm <= 62; self._h(0x8000 | (imm // 2) << 6 | rn << 3 | rt)
    def subs_r(self, rd, rn, rm): self._r(rd, rn, rm); self._h(0x1A00 | rm << 6 | rn << 3 | rd)
    def bx(self, rm): assert 0 <= rm <= 14; self._h(0x4700 | rm << 3)
    def strb_r(self, rt, rn, rm): self._r(rt, rn, rm); self._h(0x5400 | rm << 6 | rn << 3 | rt)
    def orrs(self, rdn, rm): self._r(rdn, rm); self._h(0x4300 | rm << 3 | rdn)
    def eors(self, rdn, rm): self._r(rdn, rm); self._h(0x4040 | rm << 3 | rdn)
    def sub_sp(self, imm): assert imm % 4 == 0 and 0 <= imm <= 508; self._h(0xB080 | imm // 4)
    def add_sp_i(self, imm): assert imm % 4 == 0 and 0 <= imm <= 508; self._h(0xB000 | imm // 4)
    def add_sp(self, rd, imm=0): self._r(rd); assert imm % 4 == 0 and 0 <= imm <= 1020; self._h(0xA800 | rd << 8 | imm // 4)
    def push(self, regs, lr=False):
        m = sum(1 << r for r in regs); self._h(0xB400 | (0x100 if lr else 0) | m)
    def pop(self, regs, pc=False):
        m = sum(1 << r for r in regs); self._h(0xBC00 | (0x100 if pc else 0) | m)
    def bx_lr(self): self._h(0x4770)
    def nop(self): self._h(0xBF00)

    def ldr_lit(self, rt, value):
        self._r(rt)
        if value not in self.lits:
            self.lits.append(value)
        self.items.append(('ldr', (rt, value)))

    def raw(self, hw): assert 0 <= hw <= 0xFFFF; self._h(hw)

    def replay(self, img, at, n, base=0x1000200):
        """把原固件 at 处 n 字节的 16 位指令原样搬过来（被 bl 挂点覆盖掉的那几句）。
        PC 相对取数 `ldr rt,[pc,#imm]` 换成取同一个值的字面量；跳转和其他 PC 相关指令不支持。"""
        for k in range(0, n, 2):
            a = at + k
            hw = img[a - base] | img[a - base + 1] << 8
            # 跳转（b / bl / 条件跳转）、adr、带 pc 的高寄存器指令（mov/add/cmp/bx）都不能搬
            hi_pc = hw >> 10 == 0x11 and 15 in (hw >> 3 & 0xF, (hw & 7) | (hw >> 4 & 8))
            assert hw >> 11 not in (0x1C, 0x1E, 0x1F, 0x14) and hw >> 12 != 0xD and not hi_pc, \
                f'cannot relocate {hw:#06x} at {a:#x}'
            if hw >> 11 == 0x09:
                la = ((a + 4) & ~3) + (hw & 0xFF) * 4
                self.ldr_lit(hw >> 8 & 7, int.from_bytes(img[la - base:la - base + 4], 'little'))
            else:
                self._h(hw)

    def b(self, label): self.items.append(('b', label))
    def bl(self, target): self.items.append(('bl', target))

    def __getattr__(self, name):          # beq / bne / bmi ... 条件跳转
        if name.startswith('b') and name[1:] in COND:
            return lambda label: self.items.append(('bcond', (COND[name[1:]], label)))
        raise AttributeError(name)

    # ---- 两遍汇编 ----
    def assemble(self):
        size = {'label': 0, 'h': 2, 'ldr': 2, 'b': 2, 'bcond': 2, 'bl': 4}
        pc = self.base
        for kind, arg in self.items:
            if kind == 'label':
                assert arg not in self.labels, f'duplicate label {arg}'
                self.labels[arg] = pc
            pc += size[kind]
        code_end = pc
        lit_base = (code_end + 3) & ~3
        lit_addr = {v: lit_base + 4 * i for i, v in enumerate(self.lits)}

        out = bytearray()
        pc = self.base
        for kind, arg in self.items:
            if kind == 'h':
                out += struct.pack('<H', arg)
            elif kind == 'ldr':
                rt, v = arg
                a = lit_addr[v]
                off = a - ((pc + 4) & ~3)
                assert 0 <= off <= 1020 and off % 4 == 0, f'literal out of range at {pc:#x}'
                out += struct.pack('<H', 0x4800 | rt << 8 | off // 4)
            elif kind == 'b':
                off = self.labels[arg] - (pc + 4)
                assert -2048 <= off <= 2046 and off % 2 == 0
                out += struct.pack('<H', 0xE000 | ((off >> 1) & 0x7FF))
            elif kind == 'bcond':
                cond, lab = arg
                off = self.labels[lab] - (pc + 4)
                assert -256 <= off <= 254 and off % 2 == 0, f'branch out of range at {pc:#x}'
                out += struct.pack('<H', 0xD000 | cond << 8 | ((off >> 1) & 0xFF))
            elif kind == 'bl':
                out += bl_bytes(pc, arg)
            pc += size[kind]
        while len(out) + self.base < lit_base:
            out += struct.pack('<H', 0xBF00)
        for v in self.lits:
            out += struct.pack('<I', v)
        return bytes(out)
