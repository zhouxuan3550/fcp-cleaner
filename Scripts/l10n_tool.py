#!/usr/bin/env python3
"""String Catalog 维护与门禁（零第三方依赖，python3 -I 可直接运行）。

  l10n_tool.py add <mapping.json>   合并新增键：{"中文键": "English"}。已存在的键保留原翻译。

  l10n_tool.py check                门禁：
                                     1) 目录内每个键都有非空 en 翻译，且占位符个数一致；
                                     2) 源码里每个本地化字面量（String(localized:) / Text / Button /
                                        Toggle / Label / Picker / TextField / .help /
                                        .accessibilityLabel 等）都必须在目录内；
                                     3) 协议常量「FCP Cleaner 验证中 」不得进入目录。

设计约定（与现有 421+ 键的目录保持一致）：
  - 目录以 zh-Hans 为源语言，键就是界面上的简体中文原文；
  - 带参数的文案一律写成 String(format: String(localized: "… %@"), …)，
    不使用插值键（Swift 插值的键格式取决于实参类型，无法静态核对）；
  - 仅由标点/符号组成的字面量（如 "·" "—"）无需翻译，自动豁免。
"""
import glob
import json
import os
import re
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
APP_CATALOG = os.path.join(ROOT, 'Sources/FCPLibraryCleanerApp/Localizable.xcstrings')
PROTOCOL_CONSTANT = 'FCP Cleaner 验证中 '

INITIALIZERS = ('Text(', 'Button(', 'Toggle(', 'Label(', 'Section(', 'Picker(',
                'TextField(', 'SecureField(', 'LocalizedStringKey(', 'NSLocalizedString(',
                'Menu(', 'Stepper(', 'Link(', 'DatePicker(', 'NavigationLink(',
                '.help(', '.accessibilityLabel(', '.accessibilityHint(',
                '.alert(', '.confirmationDialog(')
ESCAPES = {'n': '\n', 't': '\t', 'r': '\r', '"': '"', '\\': '\\', '0': '\0', "'": "'"}
INTERP = '\x00EXPR\x00'


def _lex_string(src, i):
    """src[i] 是开引号；返回 (值, 下一个下标)。插值记为 INTERP。"""
    n = len(src)
    if src.startswith('"""', i):
        j = i + 3
        while j < n and src[j] == '\n':
            j += 1
        out = []
        while j < n:
            if src.startswith('"""', j):
                k = j
                while k < n and src[k] == '"':
                    k += 1
                if k - j > 3:
                    out.append('"' * (k - j - 3))
                    j = k
                    continue
                return ''.join(out), j + 3
            if src.startswith('\\(', j):
                _, j = _skip_interpolation(src, j)
                out.append(INTERP)
                continue
            if src[j] == '\\' and j + 1 < n:
                out.append(ESCAPES.get(src[j + 1], src[j + 1]))
                j += 2
                continue
            out.append(src[j])
            j += 1
        return ''.join(out), n
    j = i + 1
    out = []
    while j < n:
        c = src[j]
        if c == '"':
            return ''.join(out), j + 1
        if src.startswith('\\(', j):
            _, j = _skip_interpolation(src, j)
            out.append(INTERP)
            continue
        if c == '\\' and j + 1 < n:
            if src[j + 1] == '\n':
                j += 2
                continue
            out.append(ESCAPES.get(src[j + 1], src[j + 1]))
            j += 2
            continue
        out.append(c)
        j += 1
    return ''.join(out), n


def _skip_interpolation(src, j):
    """src[j:] 形如 '\\('；返回 ('', 匹配的右括号之后下标)。"""
    depth = 1
    k = j + 2
    n = len(src)
    while k < n and depth > 0:
        if src[k] == '"':
            _, k = _lex_string(src, k)
            continue
            # raw / multiline 的闭引号由 _lex_string 处理
        if src[k] == '(':
            depth += 1
        elif src[k] == ')':
            depth -= 1
        k += 1
    return '', k


def literals(path):
    """产出 ({value, interpolated, context})；context 是字面量之前最近的代码文本。"""
    src = open(path, encoding='utf-8').read()
    i, n = 0, len(src)
    recent = []
    while i < n:
        c = src[i]
        if c == '/' and src.startswith('//', i):
            j = src.find('\n', i)
            i = n if j < 0 else j
            continue
        if c == '/' and src.startswith('/*', i):
            depth, j = 1, i + 2
            while j < n and depth > 0:
                if src.startswith('/*', j):
                    depth += 1
                    j += 2
                elif src.startswith('*/', j):
                    depth -= 1
                    j += 2
                else:
                    j += 1
            i = j
            continue
        if c == '#':
            j = i + 1
            while j < n and src[j] == '#':
                j += 1
            if j < n and src[j] == '"':  # 原始字符串：整体跳过
                close = '"' + '#' * (j - i)
                k = src.find(close, j + 1)
                i = n if k < 0 else k + len(close)
                continue
        if c == '"':
            value, j = _lex_string(src, i)
            yield {'value': value, 'interpolated': INTERP in value,
                   'context': ''.join(recent)[-80:].strip()}
            recent = []
            i = j
            continue
        recent.append(c if not c.isspace() else ' ')
        if len(recent) > 200:
            del recent[:100]
        i += 1


def key_kind(lit):
    """该字面量若作为本地化键实参，返回初始器种类；否则 None。"""
    m = re.search(r'([A-Za-z_.]+:\s*|[A-Za-z_.]+\()\s*$', lit['context'])
    if not m:
        return None
    head = m.group(1).strip()
    if head in ('String(localized:',):
        return head
    if head in INITIALIZERS:
        return head
    return None


def _needs_translation(value):
    return any(ch.isalpha() for ch in value)


def _placeholder_count(s):
    return len(re.findall(r'%(?:\d+\$)?(?:@|lld|ld|d|lu|llu|\.?\d*f)', s))


def _load(path):
    with open(path, encoding='utf-8') as handle:
        return json.load(handle)


def english_of(entry):
    return ((entry.get('localizations') or {}).get('en') or {}).get('stringUnit') or {}


def cmd_add(mapping_path):
    mapping = _load(mapping_path)
    catalog = _load(APP_CATALOG)
    strings = catalog['strings']
    added = [k for k in mapping if k not in strings]
    if not added:
        print('l10n add: 没有新键')
        return 0
    lines = []
    for key in added:
        value = mapping[key]
        if _placeholder_count(key) != _placeholder_count(value):
            print(f'占位符不一致，拒绝新增：{key!r} -> {value!r}')
            return 1
        lines.append('    %s : {\n      "localizations" : {\n        "en" : { "stringUnit" : { "state" : "translated", "value" : %s } }\n      }\n    },\n'
                     % (json.dumps(key, ensure_ascii=False), json.dumps(value, ensure_ascii=False)))
    text = open(APP_CATALOG, encoding='utf-8').read()
    anchors = re.findall(r'^  "strings"[ \t]*:[ \t]*\{\n', text, flags=re.MULTILINE)
    if len(anchors) != 1:
        print('目录锚点不唯一，拒绝写入')
        return 1
    anchor = anchors[0]
    text = text.replace(anchor, anchor + ''.join(lines), 1)
    with open(APP_CATALOG, 'w', encoding='utf-8') as handle:
        handle.write(text)
    # 回读验证：解析成功、键数增加、新键全部可取
    after = _load(APP_CATALOG)['strings']
    missing = [k for k in added if english_of(after.get(k, {})).get('value') != mapping[k]]
    if missing or len(after) != len(strings) + len(added):
        print(f'回读验证失败：missing={missing}')
        return 1
    print(f'l10n add: 新增 {len(added)} 键（{len(strings)} -> {len(after)}）')
    return 0


def cmd_check():
    problems = []
    catalog = _load(APP_CATALOG)['strings']
    for key, entry in catalog.items():
        unit = english_of(entry)
        value = unit.get('value', '')
        if not value.strip():
            problems.append(f'缺 en 翻译：{key!r}')
        elif _placeholder_count(key) != _placeholder_count(value):
            problems.append(f'占位符不一致：{key!r} -> {value!r}')
    if PROTOCOL_CONSTANT in catalog:
        problems.append('协议常量不得进入 String Catalog')
    if catalog and _load(APP_CATALOG).get('sourceLanguage') != 'zh-Hans':
        problems.append('sourceLanguage 必须是 zh-Hans')

    scanned = 0
    sources = sorted(glob.glob(os.path.join(ROOT, 'Sources/FCPLibraryCleanerApp/**/*.swift'), recursive=True))
    for path in sources:
        for lit in literals(path):
            kind = key_kind(lit)
            if not kind:
                continue
            value = lit['value']
            if not _needs_translation(value):
                continue
            scanned += 1
            rel = os.path.relpath(path, ROOT)
            if lit['interpolated']:
                if kind == 'String(localized:':
                    problems.append(f'{rel}: String(localized:) 使用了插值键，请改用 String(format: … %@) 形式：{value!r}')
                continue
            if value not in catalog:
                problems.append(f'{rel}: 源码有而目录无：{value!r}（{kind}）')

    extension_dir = os.path.join(ROOT, 'WorkflowExtension')
    extension_catalog_path = os.path.join(extension_dir, 'Localizable.xcstrings')
    extension_catalog = _load(extension_catalog_path)['strings'] if os.path.exists(extension_catalog_path) else {}
    for path in sorted(glob.glob(os.path.join(extension_dir, '*.swift'))):
        for lit in literals(path):
            kind = key_kind(lit)
            if not kind or not _needs_translation(lit['value']) or lit['interpolated']:
                continue
            scanned += 1
            rel = os.path.relpath(path, ROOT)
            unit = english_of(extension_catalog.get(lit['value'], {}))
            if not unit.get('value', '').strip():
                problems.append(f'{rel}: WorkflowExtension 缺 en 翻译：{lit["value"]!r}（{kind}）')

    for problem in problems:
        print('l10n:', problem)
    print(f'l10n check: {len(catalog)} 键 / 扫描 {scanned} 处本地化字面量 / {len(problems)} 个问题')
    return 1 if problems else 0


def main(argv):
    if len(argv) == 2 and argv[1] == 'check':
        return cmd_check()
    if len(argv) == 3 and argv[1] == 'add':
        return cmd_add(argv[2])
    print(__doc__)
    return 2


if __name__ == '__main__':
    sys.exit(main(sys.argv))
