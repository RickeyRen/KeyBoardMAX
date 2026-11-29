"""从原厂驱动模块里提取 Y98 的键盘布局和默认键位矩阵，生成 RoyalKey/Resources/y98.json"""
import re, json, sys, pathlib
root = pathlib.Path(__file__).resolve().parent.parent
mods = root / '原厂驱动解包' / 'modules'
layout_js = (mods / 'jRpm.js').read_text()
matrix_js = (mods / 'gnUl.js').read_text()
m = re.search(r'deltX:(\d+),deltY:(\d+),layout:\[(.*?)\]\}', layout_js, re.S)
keys = []
for k in re.finditer(r'\{([^{}]*)\}', m.group(3)):
    body = k.group(1)
    def f(name, cast=int):
        mm = re.search(name + r':("(?:[^"\\]|\\.)*"|-?[\d.]+)', body)
        if not mm: return None
        v = mm.group(1)
        return json.loads(v) if v.startswith('"') else cast(float(v))
    hid = f('value')
    # 原厂布局 y 轴向下为负；FN 这类硬件键的 value 是 32 位功能码（如 0x0A010000），不在键位表里
    keys.append({'name': f('keyName'), 'hid': hid if 0 <= hid <= 255 else 0,
                 'x': f('x'), 'y': -f('y'), 'w': f('w'), 'h': f('h')})
matrix = [int(x) for x in re.search(r'defaultMatrix_yc400_d98=\[([0-9,]+)\]', matrix_js).group(1).split(',')]
out = {'deltX': int(m.group(1)), 'deltY': int(m.group(2)), 'keys': keys, 'defaultMatrix': matrix}
(root / 'RoyalKey' / 'Resources' / 'y98.json').write_text(json.dumps(out, ensure_ascii=False, indent=1))
print(len(keys), 'keys,', len(matrix), 'matrix bytes')
missing = [k['name'] for k in keys if k['hid'] not in matrix[2::4]]
print('不在矩阵里的键:', missing)
