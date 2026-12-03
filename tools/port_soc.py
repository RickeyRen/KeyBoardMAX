"""把 SoC 主板（909_v109）的增强补丁移植到同芯片的别的键盘固件。

思路：909 的补丁脚本和仿真脚本就是“配方”。移植时把脚本里出现的 909 地址自动翻译成目标固件里的对应地址：
- 代码地址：取 909 里该地址前后的指令（屏蔽 BL 偏移和 PC 相对取数的偏移），在目标固件里投票找位置，相似度不够就报错；
- RAM 地址：找 909 里所有“ldr rX,=该地址”的指令，到目标固件的对应指令看它取的是哪个地址，多数票决定；
  没有直接引用的地址，用附近有票的地址的平移量；
- 型号配置（tools/profiles/<固件>.json）可以写死个别对应关系、替换原始字节的期望值、换掉板子相关的代码（三模开关解码）。
然后在翻译后的脚本上原样打补丁、跑仿真。每一处翻译都打印出来，供人核对。

usage: port_soc.py <型号配置.json> <原厂固件（解压后）> <输出镜像> [-v]
"""
import ast, collections, contextlib, hashlib, io, json, os, sys, types

T = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, T)
from thumbasm import Asm  # noqa: E402

B = 0x1000200
REF = os.path.join(os.path.dirname(T), 'firmware', 'stock', '909_v109.raw')
REF_SHA = '26c7d8f1e2129bc192c57953d3fd3bf8057eaf844eaf057d67e42fec5c187c54'
CODE = (0x1010000, 0x1033300)       # 909 主程序（不含我们放新代码的空白区）
RAM = (0x20001, 0x22000)
MIN_SCORE = 0.85


def _isbl(b, k):
    return k + 3 < len(b) and (b[k + 1] & 0xF8) == 0xF0 and (b[k + 3] & 0xD0) == 0xD0


def _mask(b):
    m = bytearray(b)
    k = 0
    while k < len(b) - 3:
        if _isbl(b, k):
            m[k:k + 4] = bytes(4)
            k += 4
        else:
            if (b[k + 1] & 0xF8) == 0x48:      # ldr rX,[pc,#imm]：偏移随布局变，不比
                m[k] = 0
            k += 2
    return bytes(m)


class Translator:
    def __init__(self, ref, tgt, profile):
        self.ref, self.tgt = ref, tgt
        self.rm, self.tm = _mask(ref), _mask(tgt)
        self.code_map = {int(k, 16): int(v, 16) for k, v in profile.get('code', {}).items()}
        self.ram_map = {int(k, 16): int(v, 16) for k, v in profile.get('ram', {}).items()}
        self.log = []
        self.failed = []

    def find_code(self, a, before=16, after=40):
        o = a - B
        lo = max(0x10000, o - before)
        pat = self.rm[lo:o + after]
        votes = collections.Counter()
        for k in range(0, len(pat) - 8, 2):
            s = pat[k:k + 8]
            if s.count(0) > 3:
                continue
            p, n = self.tm.find(s), 0
            while p != -1 and n < 8:
                votes[p - k] += 1
                p, n = self.tm.find(s, p + 1), n + 1
        best = None
        for pos, _ in votes.most_common(4):
            seg = self.tm[pos:pos + len(pat)]
            sc = sum(x == y for x, y in zip(seg, pat)) / len(pat)
            if best is None or sc > best[1]:
                best = (pos + (o - lo) + B, sc)
        return best or (None, 0.0)

    def _bl_target(self, at):
        b = self.tgt[at - B:at - B + 4]
        if not _isbl(b, 0):
            return None
        hi, lo = b[0] | b[1] << 8, b[2] | b[3] << 8
        s = hi >> 10 & 1
        j1, j2 = lo >> 13 & 1, lo >> 11 & 1
        off = s << 24 | (1 - (j1 ^ s)) << 23 | (1 - (j2 ^ s)) << 22 | (hi & 0x3FF) << 12 | (lo & 0x7FF) << 1
        if s:
            off -= 1 << 25
        return at + 4 + off

    # 按调用关系推出来的地址（909 地址 → 规则），比按字节相似更可靠
    DERIVED = {
        0x10160E4: ('bl at', 0x1010558),          # main 挂点调用的“读开关并存当前模式”
        0x1015232: ('first bl in', 0x10160E4),    # 它调用的第一个函数就是读开关
        0x10102F8: ('vector of', 0x101E606),      # 中断表里存着定时器 2 中断函数地址的那一格
        0x101948E: ('bl after scan in', 0x101E606),   # 定时器中断里紧跟在扫键后面调用的“处理按键”
    }

    def derived(self, a):
        rule, src = self.DERIVED[a]
        if rule == 'bl at':
            return self._bl_target(self.code(src)[0])
        if rule == 'first bl in':
            f = self.code(src)[0]
            for k in range(0, 16, 2):
                t = self._bl_target(f + k)
                if t:
                    return t
            return None
        if rule == 'bl after scan in':
            f, scan = self.code(src)[0], self.code(0x10172E4)[0]
            for k in range(0, 64, 2):
                if self._bl_target(f + k) == scan:
                    return self._bl_target(f + k + 4)
            return None
        if rule == 'vector of':
            isr = self.code(src)[0] | 1
            k = self.tgt.find(isr.to_bytes(4, 'little'), 0x10000, 0x10400)
            return k + B if k >= 0 and self.tgt.count(isr.to_bytes(4, 'little'), 0x10000, 0x10400) == 1 else None

    def code(self, a):
        if a in self.code_map:
            return self.code_map[a], 'profile'
        if a in self.DERIVED:
            t = self.derived(a)
            if t is None:
                raise LookupError(f'{a:#x}: rule {self.DERIVED[a]} failed')
            return t, 'rule: ' + self.DERIVED[a][0]
        thumb = a & 1
        t, sc = self.find_code(a & ~1)
        if t is None or sc < MIN_SCORE:
            raise LookupError(f'{a:#x}: best match {t and hex(t)} score {sc:.2f}')
        return t | thumb, f'{sc:.2f}'

    def _lit(self, img, at):
        k = at - B
        if (img[k + 1] & 0xF8) != 0x48:
            return None
        la = ((at + 4) & ~3) + img[k] * 4
        return int.from_bytes(img[la - B:la - B + 4], 'little')

    def _ram_votes(self, v):
        votes = collections.Counter()
        refs = [k + B for k in range(0x10000, 0x33000, 2)
                if (self.ref[k + 1] & 0xF8) == 0x48 and self._lit(self.ref, k + B) == v]
        for at in refs[:16]:
            t, sc = self.find_code(at, 24, 24)
            if t is not None and sc >= 0.7:
                w = self._lit(self.tgt, t)
                if w is not None:
                    votes[w] += 1
        return votes

    def ram(self, v):
        if v in self.ram_map:
            return self.ram_map[v], 'profile'
        votes = self._ram_votes(v)
        if votes:
            w, n = votes.most_common(1)[0]
            if n >= 2 or len(votes) == 1:
                self.ram_map[v] = w
                return w, f'{n} votes'
        # 没有直接引用：用最近的、有票的地址的平移量
        for d in range(1, 0x40):
            for u in (v - d, v + d):
                vs = self._ram_votes(u)
                if vs and vs.most_common(1)[0][1] >= 2:
                    w = vs.most_common(1)[0][0] + (v - u)
                    self.ram_map[v] = w
                    return w, f'shift of {u:#x}'
        raise LookupError(f'RAM {v:#x}: no reference found')

    def __call__(self, v, where):
        try:
            if CODE[0] <= v < CODE[1]:
                t, how = self.code(v)
            elif RAM[0] <= v < RAM[1]:
                t, how = self.ram(v)
            else:
                return v
        except LookupError as e:
            self.failed.append(f'{where}: {e}')
            return v
        self.log.append((where, v, t, how))
        return t


def load_source(name, tr, profile, skip_lines=()):
    """读出脚本，把里面的 909 地址翻译成目标地址，字符串按配置替换"""
    path = os.path.join(T, name + '.py')
    tree = ast.parse(open(path, encoding='utf-8').read(), path)
    strs = profile.get('strings', {})
    ints = {int(k, 16): int(v, 16) for k, v in profile.get('ints', {}).get(name, {}).items()}

    class X(ast.NodeTransformer):
        def visit_Constant(self, node):
            if isinstance(node.value, bool):
                return node
            if isinstance(node.value, int):
                if node.value in ints:
                    return ast.copy_location(ast.Constant(ints[node.value]), node)
                return ast.copy_location(ast.Constant(tr(node.value, f'{name}:{node.lineno}')), node)
            if isinstance(node.value, str) and node.value in strs:
                return ast.copy_location(ast.Constant(strs[node.value]), node)
            return node
    tree = ast.fix_missing_locations(X().visit(tree))
    return compile(tree, path, 'exec')


def load_module(name, tr, profile):
    mod = types.ModuleType(name)
    mod.__file__ = os.path.join(T, name + '.py')
    sys.modules[name] = mod
    exec(load_source(name, tr, profile), mod.__dict__)
    return mod


def run_emu(name, args, tr, profile):
    code = load_source(name, tr, profile)
    out = io.StringIO()
    old = sys.argv
    sys.argv = [name + '.py'] + list(args)
    rc = 0
    try:
        with contextlib.redirect_stdout(out):
            exec(code, {'__name__': '__main__', '__file__': os.path.join(T, name + '.py')})
    except SystemExit as e:
        rc = e.code or 0
    finally:
        sys.argv = old
    text = out.getvalue()
    bad = [line for line in text.splitlines() if line.startswith('BAD')]
    return rc == 0 and not bad, text


def switch_decoder(table, gpio, hw_fn_addr):
    """按型号的三模开关解码生成 HW_FN：table 的键是 'b3b4'（GPIO 0xF873C 第 3、4 位），值是模式 5/6/7。只动 r0、r3。"""
    a = Asm(hw_fn_addr)
    a.ldr_lit(3, gpio)
    a.ldrh(3, 3)
    a.lsls(3, 3, 27)            # bit4 → bit31，bit3 → bit30
    a.lsrs(3, 3, 30)            # r3 = bit4 << 1 | bit3
    for k, mode in sorted(table.items()):
        idx = int(k[1]) << 1 | int(k[0])
        a.movs(0, mode)
        a.cmp(3, idx)
        a.beq('done')
    a.movs(0, table.get('default', 6))
    a.label('done')
    a.bx_lr()
    return a.assemble()


def check_switch(stock, patched, read_stock, read_new, gpio, cfg_bt):
    """补丁后（切换方式 = 只用开关）读开关的结果，4 种引脚组合下都必须和原厂一样"""
    import struct
    from unicorn import Uc, UC_ARCH_ARM, UC_MODE_THUMB, UC_MODE_MCLASS
    from unicorn.arm_const import UC_ARM_REG_SP, UC_ARM_REG_LR, UC_ARM_REG_R0
    res = []
    for bits in range(4):
        out = []
        for img, fn in ((stock, read_stock), (patched, read_new)):
            mu = Uc(UC_ARCH_ARM, UC_MODE_THUMB | UC_MODE_MCLASS)
            mu.mem_map(0x0, 0x10000); mu.mem_write(0, b'\x70\x47' * 0x8000)
            mu.mem_map(0x1000000, 0x50000); mu.mem_write(B, img)
            mu.mem_write(0x1000100, b'\x00\xbf' * 8)
            mu.mem_map(0x20000, 0x10000); mu.mem_map(0xF0000, 0x10000)
            mu.mem_write(cfg_bt, b'\x02')
            mu.mem_write(gpio, struct.pack('<H', 0xFFE7 | (bits & 1) << 3 | (bits >> 1) << 4))
            mu.reg_write(UC_ARM_REG_SP, 0x2F000); mu.reg_write(UC_ARM_REG_LR, 0x1000101)
            mu.emu_start(fn | 1, 0x1000100, count=10000)
            out.append(mu.reg_read(UC_ARM_REG_R0))
        res.append((f'bit3={bits & 1} bit4={bits >> 1}', out[0], out[1]))
    return all(a == b for _, a, b in res), res


def main():
    args = [x for x in sys.argv[1:] if x != '-v']
    verbose = '-v' in sys.argv
    profile = json.load(open(args[0]))
    ref = open(REF, 'rb').read()
    assert hashlib.sha256(ref).hexdigest() == REF_SHA
    stock = open(args[1], 'rb').read()
    assert hashlib.sha256(stock).hexdigest() == profile['stock_sha256'], 'stock image does not match the profile'
    assert len(stock) == len(ref) and stock[:0x3400] == ref[:0x3400], 'not the same chip / bootloader as 909'
    tr = Translator(ref, stock, profile)
    profile.setdefault('strings', {})[REF_SHA] = profile['stock_sha256']

    # 补丁模块（翻译后装进 sys.modules，互相 import 时拿到的也是翻译后的）
    bd = load_module('patch_soc_backdoor', tr, profile)
    ms = load_module('patch_soc_modesrc', tr, profile)
    ss = load_module('patch_soc_scanstat', tr, profile)
    fs = load_module('patch_soc_fastscan', tr, profile)
    fn = load_module('patch_soc_fnnotify', tr, profile)
    pv = load_module('patch_version', tr, profile)
    if 'switch_decode' in profile:
        ms.hw_fn = lambda: switch_decoder(profile['switch_decode'], ms.GPIO_IN, ms.HW_FN)
    if 'fn_tables' in profile:
        ms.FN_TABLES = tuple(int(x, 16) for x in profile['fn_tables'])
    if tr.failed:
        print('\n'.join('UNMAPPED ' + f for f in tr.failed))
        raise SystemExit('some addresses could not be translated')

    steps = {}
    img = bd.apply(bytearray(stock)); steps['s1'] = bytes(img)
    ms.BACKDOOR_SHA = hashlib.sha256(img).hexdigest()[:16]
    img = ms.apply(img, profile.get('default_source', 'switch')); steps['s2'] = bytes(img)
    img = ss.apply(img); steps['s3'] = bytes(img)
    img = fs.apply(img); steps['s4'] = bytes(img)
    img, _ = fn.apply(img); steps['s5'] = bytes(img)
    img, _ = pv.apply(img, 'soc', profile['version']); steps['soc'] = bytes(img)

    # 翻译表
    seen = set()
    print('translations (909 -> target):')
    for where, v, t, how in tr.log:
        if (v, t) in seen and not verbose:
            continue
        seen.add((v, t))
        print(f'  {v:#09x} -> {t:#09x}  [{how}]  {where}')

    d = profile.get('_scratch', os.path.dirname(os.path.abspath(args[2])))
    paths = {}
    for k, data in steps.items():
        paths[k] = os.path.join(d, f'port_{k}.raw')
        open(paths[k], 'wb').write(data)
    paths['stock'] = args[1]

    emus = [('emu_soc_backdoor', [paths['soc']]),
            ('emu_soc_scanstat', [paths['soc']]),
            ('emu_soc_fastscan', [paths['s4'], paths['s3']]),
            ('emu_soc_fnnotify', [paths['soc'], paths['s4']]),
            ('emu_version', ['soc', paths['soc'], paths['s5'], str(profile['version'])])]
    if profile.get('run_modesrc_emu', True):
        emus.insert(1, ('emu_soc_modesrc', [paths['soc'], profile.get('default_source', 'switch')]))
    ok, res = check_switch(stock, steps['soc'], tr.code(0x1015232)[0], tr.code(0x1015232)[0], ms.GPIO_IN, ms.CFG + ms.BT_CH)
    print(f'== switch decode vs stock: {"PASS" if ok else "FAIL"}  ' + '; '.join(f'{k}: {a}/{b}' for k, a, b in res))
    all_ok = ok
    for name, a in emus:
        ok, text = run_emu(name, a, tr, profile)
        all_ok &= ok
        print(f'== {name}: {"PASS" if ok else "FAIL"}')
        if verbose or not ok:
            print(text)
    if tr.failed:
        print('\n'.join('UNMAPPED ' + f for f in tr.failed))
        all_ok = False
    open(args[2], 'wb').write(img)
    print('output', args[2], hashlib.sha256(img).hexdigest())
    print('ALL PASS' if all_ok else 'SOME CHECKS FAILED')
    sys.exit(0 if all_ok else 1)


if __name__ == '__main__':
    main()
