#!/usr/bin/env python3
"""Verify that file-scope mutable static variables in teardown-managed engine files are reset on teardown.

Usage:
  python3 tools/verify_teardown_statics.py [--engine PATH] [--allowlist PATH]
"""
from __future__ import annotations

import argparse
from dataclasses import dataclass
from pathlib import Path
import re
import sys

REPO = Path(__file__).resolve().parents[1]
DEFAULT_ENGINE = REPO / 'engine'
DEFAULT_ALLOWLIST = REPO / 'tools' / 'teardown_static_allowlist.tsv'

ALLOWED_CATEGORIES = frozenset({
    'readonly',
    'lock',
    'process_lifetime',
    'helper_reset',
    'pending_teardown',
})

TYPE_KEYWORDS = frozenset({
    'auto', 'bool', '_Bool', 'char', 'const', 'double', 'enum', 'extern',
    'float', 'inline', '__inline', '__inline__', '__forceinline', 'int',
    'long', 'register', 'restrict', '__restrict', '__restrict__', 'short',
    'signed', 'static', 'struct', 'typedef', 'union', 'unsigned', 'void',
    'volatile', '_Atomic', '_Thread_local', '__thread', '__strong', '__weak',
    '__unsafe_unretained', '__autoreleasing', '__block', '_Nullable',
    '_Nonnull', '_Null_unspecified', '__nullable', '__nonnull', '__BODY__',
})

IDENT_RE = re.compile(r'[A-Za-z_][A-Za-z0-9_]*')


@dataclass(frozen=True)
class TargetSpec:
    source: str
    teardown_includes: tuple[str, ...] = ()
    teardown_functions: tuple[str, ...] = ()
    teardown_function_sources: tuple[tuple[str, tuple[str, ...]], ...] = ()


@dataclass(frozen=True)
class StaticVar:
    file: str
    line: int
    name: str


@dataclass(frozen=True)
class AllowEntry:
    file: str
    symbol: str
    category: str
    reason: str
    line: int


DEFAULT_TARGETS: tuple[TargetSpec, ...] = (
    TargetSpec('dm/gfx/nvn/nvn_mtl.m', ('dm/gfx/nvn/nvn_teardown.inc',)),
    TargetSpec('dm/gfx/nvn/nvn_arch_file.m'),
    TargetSpec('dm/gfx/nvn/nvn_device.m', (), ('nvn_device_teardown_drain', 'nvn_device_teardown')),
    TargetSpec('dm/gfx/nvn/nvn_mem.m', (), ('nvn_mem_teardown',)),
    TargetSpec('dm/gfx/nvn/nvn_shader.m', (), ('nvn_shader_teardown',)),
    TargetSpec('dm/gfx/nvn/nvn_tex_mtl.m', (), ('nvn_tex_mtl_teardown',)),
    TargetSpec('dm/gfx/nvn/nvn_pso.m', (), ('nvn_pso_teardown_wake', 'nvn_pso_teardown_drain', 'nvn_pso_teardown')),
    TargetSpec('dm/gfx/nvn/nvn_present.m', (), ('mtl_wake_teardown', 'nvn_present_teardown_drain', 'nvn_present_teardown_threads', 'nvn_present_teardown')),
    TargetSpec(
        'dm/gfx/nvn/nvn_fg.inc',
        (),
        (),
        (('dm/gfx/nvn/nvn_present.m', ('mtl_wake_teardown', 'nvn_present_teardown_drain', 'nvn_present_teardown_threads', 'nvn_present_teardown')),),
    ),
    TargetSpec('dm/gfx/nvn/nvn_upload.inc', ('dm/gfx/nvn/nvn_teardown.inc',)),
    TargetSpec('dm/gfx/nvn/nvn_descriptors.inc', ('dm/gfx/nvn/nvn_teardown.inc',)),
    TargetSpec('dm/gfx/nvn/nvn_args.inc', ('dm/gfx/nvn/nvn_teardown.inc',)),
    TargetSpec('dm/gfx/nvn/nvn_pass_lookahead.inc', ('dm/gfx/nvn/nvn_teardown.inc',)),
    TargetSpec('dm/gfx/nvn/nvn_pass_feedback.inc', ('dm/gfx/nvn/nvn_teardown.inc',)),
    TargetSpec('dm/gfx/nvn/nvn_draw_expand.inc', ('dm/gfx/nvn/nvn_teardown.inc',)),
    TargetSpec('dm/gfx/nvn/nvn_compute_copy.inc', ('dm/gfx/nvn/nvn_teardown.inc',)),
    TargetSpec('dm/gfx/nvn/nvn_alias_upscale.inc', ('dm/gfx/nvn/nvn_teardown.inc',)),
    TargetSpec('dm/gfx/nvn/nvn_accel.inc', ('dm/gfx/nvn/nvn_teardown.inc',), ('as_teardown',)),
    TargetSpec('dm/gfx/nvn/nvn_raytrace_dispatch.inc', ('dm/gfx/nvn/nvn_teardown.inc',), ('rtd_teardown',)),
    TargetSpec('dm/gfx/nvn/nvn_queue.inc', (), ('nq_teardown', 'nq_wake_teardown')),
    TargetSpec('dm/gfx/nvn/nvn_geometry.inc', ('dm/gfx/nvn/nvn_teardown.inc',), ('geo_teardown',)),
    TargetSpec('dm/gfx/nvn/nvn_tess.inc', ('dm/gfx/nvn/nvn_teardown.inc',), ('tess_teardown',)),
    TargetSpec('dm/gfx/nvn/nvn_wline.inc', ('dm/gfx/nvn/nvn_teardown.inc',), ('wl_teardown',)),
    TargetSpec('dm/gfx/nvn/nvn_pv_mesh.inc', ('dm/gfx/nvn/nvn_teardown.inc',), ('pvm_teardown',)),
    TargetSpec('dm/gfx/nvn/nvn_ndve.inc', ('dm/gfx/nvn/nvn_teardown.inc',), ('ndve_teardown',)),
    TargetSpec('dm/gfx/nvn/host_msl.m', (), ('host_msl_teardown',)),
    TargetSpec('dm/gfx/nvn/hle_nvn.c', ('dm/gfx/nvn/hle_nvn_teardown.inc',)),
    TargetSpec('dm/gfx/nvn/nvn_dirty.c', (), ('nvn_dirty_teardown',)),
    TargetSpec('dm/gfx/nvn/nvn_owner.m', (), ('own_teardown', 'own_defer_teardown')),
    TargetSpec('dm/gfx/vk/hle_vk.m', ('dm/gfx/vk/hle_vk_teardown.inc',)),
    TargetSpec('dm/gfx/gl/hle_gl.m', ('dm/gfx/gl/hle_gl_teardown.inc',)),
    TargetSpec('dm/host/hle_audio.c', ('dm/host/hle_audio_teardown.inc',), ('dm_audio_stop_all',)),
    TargetSpec('dm/host/audio_input_ios.m', (), ('dm_audio_input_platform_close', 'input_cleanup_locked')),
    TargetSpec('dm/host/hle_audren.c', (), ('dm_audren_stop_all', 'dm_audren_teardown_post')),
    TargetSpec('dm/host/hle_svc.c', ('dm/host/hle_svc_teardown.inc',), ('dm_guest_memory_release',)),
    TargetSpec('dm/host/hle_thread.c', ('dm/host/hle_thread_teardown.inc',), ('dm_threads_park_all',)),
    TargetSpec('dm/host/hle_oe.c', (), ('dm_oe_teardown', 'oe_teardown_extra')),
    TargetSpec('dm/host/loader.c', ('dm/host/loader_teardown.inc',), ('dm_modules_teardown',)),
    TargetSpec('dm/host/game_profile.c', (), ('dm_game_teardown',)),
)


def strip_comments_and_strings(text: str) -> str:
    """Replace C/ObjC comments and string/char literals with spaces while preserving line numbers."""
    out: list[str] = []
    i = 0
    n = len(text)
    while i < n:
        ch = text[i]
        nxt = text[i + 1] if i + 1 < n else ''
        if ch == '/' and nxt == '/':
            out.append('  ')
            i += 2
            while i < n and text[i] != '\n':
                out.append(' ')
                i += 1
        elif ch == '/' and nxt == '*':
            out.append('  ')
            i += 2
            while i < n:
                if text[i] == '*' and i + 1 < n and text[i + 1] == '/':
                    out.append('  ')
                    i += 2
                    break
                out.append('\n' if text[i] == '\n' else ' ')
                i += 1
        elif ch == '"' or ch == "'":
            quote = ch
            out.append(' ')
            i += 1
            while i < n:
                c = text[i]
                if c == '\\' and i + 1 < n:
                    out.append(' ')
                    out.append('\n' if text[i + 1] == '\n' else ' ')
                    i += 2
                    continue
                if c == quote:
                    out.append(' ')
                    i += 1
                    break
                out.append('\n' if c == '\n' else ' ')
                i += 1
        else:
            out.append(ch)
            i += 1
    return ''.join(out)


def strip_preprocessor(stripped: str) -> str:
    """Blank out preprocessor directive lines (including backslash continuations) while preserving newlines."""
    lines = stripped.splitlines(keepends=True)
    out: list[str] = []
    in_pp = False
    for line in lines:
        nl = '\n' if line.endswith('\n') else ''
        body = line[:-1] if nl else line
        if in_pp or body.lstrip().startswith('#'):
            out.append(' ' * len(body) + nl)
            in_pp = body.rstrip().endswith('\\')
        else:
            out.append(line)
    return ''.join(out)


def _remove_balanced_keyword_calls(text: str, keywords: tuple[str, ...]) -> str:
    """Remove keyword(...) or keyword((...)) constructs like __attribute__((...))."""
    pattern = re.compile(r'\b(?:' + '|'.join(re.escape(k) for k in keywords) + r')\b')
    out: list[str] = []
    pos = 0
    n = len(text)
    while pos < n:
        m = pattern.search(text, pos)
        if not m:
            out.append(text[pos:])
            break
        out.append(text[pos:m.start()])
        j = m.end()
        while j < n and text[j].isspace():
            j += 1
        if j < n and text[j] == '(':
            depth = 0
            while j < n:
                if text[j] == '(':
                    depth += 1
                elif text[j] == ')':
                    depth -= 1
                    if depth == 0:
                        j += 1
                        break
                j += 1
            out.append(' ')
            pos = j
        else:
            out.append(text[m.start():m.end()])
            pos = m.end()
    return ''.join(out)


def _strip_brace_blocks(text: str) -> str:
    """Replace {...} blocks (such as inline struct/union/enum bodies) with a placeholder token."""
    out: list[str] = []
    depth = 0
    for ch in text:
        if ch == '{':
            if depth == 0:
                out.append(' __BODY__ ')
            depth += 1
        elif ch == '}':
            if depth > 0:
                depth -= 1
            out.append(' ')
        elif depth == 0:
            out.append(ch)
        else:
            out.append('\n' if ch == '\n' else ' ')
    return ''.join(out)


def _strip_angle_generics(text: str) -> str:
    """Replace ObjC protocol/generic <...> annotations with spaces."""
    out: list[str] = []
    i = 0
    n = len(text)
    while i < n:
        if text[i] == '<':
            depth = 1
            j = i + 1
            while j < n and depth > 0:
                if text[j] == '<':
                    depth += 1
                elif text[j] == '>':
                    depth -= 1
                j += 1
            if depth == 0:
                out.append(' ')
                i = j
                continue
        out.append(text[i])
        i += 1
    return ''.join(out)


def _split_top_level_commas(text: str) -> list[tuple[str, int]]:
    """Split text by commas at depth 0, returning (chunk, line_offset) pairs."""
    parts: list[tuple[str, int]] = []
    brace = paren = bracket = angle = 0
    start = 0
    line_off = 0
    chunk_line = 0
    for i, ch in enumerate(text):
        if ch == '\n':
            line_off += 1
        elif ch == '{':
            brace += 1
        elif ch == '}' and brace > 0:
            brace -= 1
        elif ch == '(':
            paren += 1
        elif ch == ')' and paren > 0:
            paren -= 1
        elif ch == '[':
            bracket += 1
        elif ch == ']' and bracket > 0:
            bracket -= 1
        elif ch == '<' and brace == 0 and paren == 0 and bracket == 0:
            angle += 1
        elif ch == '>' and angle > 0 and brace == 0 and paren == 0 and bracket == 0:
            angle -= 1
        elif ch == ',' and brace == 0 and paren == 0 and bracket == 0 and angle == 0:
            parts.append((text[start:i], chunk_line))
            start = i + 1
            chunk_line = line_off
    parts.append((text[start:], chunk_line))
    return parts


def _strip_initializer(chunk: str) -> str:
    """Remove top-level '= ...' initializer from a declarator chunk."""
    brace = paren = bracket = 0
    for i, ch in enumerate(chunk):
        if ch == '{':
            brace += 1
        elif ch == '}' and brace > 0:
            brace -= 1
        elif ch == '(':
            paren += 1
        elif ch == ')' and paren > 0:
            paren -= 1
        elif ch == '[':
            bracket += 1
        elif ch == ']' and bracket > 0:
            bracket -= 1
        elif ch == '=' and brace == 0 and paren == 0 and bracket == 0:
            return chunk[:i]
    return chunk


def _strip_trailing_brackets(text: str) -> str:
    """Strip trailing array dimension groups like [4][8] from a declarator."""
    s = text.rstrip()
    while s.endswith(']'):
        depth = 0
        idx = len(s) - 1
        while idx >= 0:
            if s[idx] == ']':
                depth += 1
            elif s[idx] == '[':
                depth -= 1
                if depth == 0:
                    s = s[:idx].rstrip()
                    break
            idx -= 1
        else:
            break
    return s


def _find_fn_ptr_declarator(text: str) -> tuple[str, bool] | None:
    """Detect function/block/array pointer declarators like 'void (*g_cb)(int)' or 'int (*const k_p)[4]'.

    Returns (name, is_const_object) or None if not a parenthesized pointer declarator.
    Only matches a '(' at paren depth 0 so function-pointer parameters inside a function prototype
    such as 'static void f(void (^cb)(void))' are never misread as variables.
    """
    depth = 0
    open_idx = -1
    n = len(text)
    for i, ch in enumerate(text):
        if ch == '(':
            if depth == 0:
                j = i + 1
                while j < n and text[j].isspace():
                    j += 1
                if j < n and text[j] in ('*', '^'):
                    open_idx = i
                    break
            depth += 1
        elif ch == ')' and depth > 0:
            depth -= 1
    if open_idx < 0:
        return None
    depth = 0
    close_idx = -1
    for i in range(open_idx, n):
        if text[i] == '(':
            depth += 1
        elif text[i] == ')':
            depth -= 1
            if depth == 0:
                close_idx = i
                break
    if close_idx < 0:
        return None
    after = text[close_idx + 1:].lstrip()
    if not after or after[0] not in ('(', '['):
        return None
    inner = text[open_idx + 1:close_idx]
    inner_no_arr = _strip_trailing_brackets(inner)
    # Handle nested (*(*g_fn))(int) by descending to the innermost (*...)
    nested = _find_fn_ptr_declarator(inner_no_arr)
    if nested is not None:
        return nested
    idents = list(IDENT_RE.finditer(inner_no_arr))
    if not idents:
        return None
    name_m = idents[-1]
    name = name_m.group(0)
    prefix = inner_no_arr[:name_m.start()]
    last_ptr = max(prefix.rfind('*'), prefix.rfind('^'))
    if last_ptr < 0:
        return None
    quals = set(IDENT_RE.findall(prefix[last_ptr + 1:]))
    return name, ('const' in quals)


def _parse_single_declarator(
    chunk: str,
    is_first: bool,
    inherited_base_const: bool,
) -> tuple[str | None, bool, bool]:
    """Parse one declarator from a static declaration.

    Returns (name_or_None, is_const_object, base_is_const_for_next).
    """
    lhs = _strip_initializer(chunk)
    lhs = _remove_balanced_keyword_calls(
        lhs,
        ('__attribute__', '__typeof__', 'typeof', '__asm__', 'asm', '_Alignas', 'alignas'),
    )
    lhs = _strip_brace_blocks(lhs)
    lhs = _strip_angle_generics(lhs)
    lhs = lhs.strip()
    if not lhs:
        return None, False, inherited_base_const

    # Function pointer or block pointer or pointer-to-array declarator
    fn_ptr = _find_fn_ptr_declarator(lhs)
    if fn_ptr is not None:
        name, ptr_const = fn_ptr
        base_const = inherited_base_const
        if is_first:
            before_paren = lhs[:lhs.find('(')]
            base_tokens = set(IDENT_RE.findall(before_paren))
            base_const = 'const' in base_tokens
        return name, ptr_const, base_const

    # Strip trailing array dimensions
    core = _strip_trailing_brackets(lhs)
    if not core:
        return None, False, inherited_base_const

    # If the declarator ends with ')', it is a function prototype (non-pointer), skip it
    if core.endswith(')'):
        return None, False, inherited_base_const

    idents = list(IDENT_RE.finditer(core))
    if not idents:
        return None, False, inherited_base_const

    name_m = idents[-1]
    name = name_m.group(0)
    if name in TYPE_KEYWORDS:
        return None, False, inherited_base_const

    prefix = core[:name_m.start()]
    # Pure type definition like 'static struct Foo { ... };' leaves only 'static struct Foo'
    prefix_tokens = IDENT_RE.findall(prefix)
    if is_first and prefix_tokens and prefix_tokens[-1] in ('struct', 'union', 'enum'):
        return None, False, inherited_base_const

    last_ptr = max(prefix.rfind('*'), prefix.rfind('^'))
    if last_ptr >= 0:
        first_ptr = min(
            p for p in (prefix.find('*'), prefix.find('^')) if p >= 0
        )
        base_part = prefix[:first_ptr]
        base_const = ('const' in set(IDENT_RE.findall(base_part))) if is_first else inherited_base_const
        ptr_quals = set(IDENT_RE.findall(prefix[last_ptr + 1:]))
        return name, ('const' in ptr_quals), base_const

    base_const = ('const' in set(prefix_tokens)) if is_first else inherited_base_const
    return name, base_const, base_const


def _extract_static_vars_from_stmt(stmt: str, start_line: int, rel_path: str) -> list[StaticVar]:
    """Extract mutable file-scope static variable declarations from a top-level statement."""
    if 'static' not in stmt:
        return []
    # Quick clean of first declarator head to check storage class
    parts = _split_top_level_commas(stmt)
    if not parts:
        return []
    first_lhs = _strip_initializer(parts[0][0])
    first_lhs = _remove_balanced_keyword_calls(
        first_lhs,
        ('__attribute__', '__typeof__', 'typeof', '__asm__', 'asm', '_Alignas', 'alignas'),
    )
    first_lhs = _strip_brace_blocks(first_lhs)
    first_lhs = _strip_angle_generics(first_lhs)
    head_tokens = IDENT_RE.findall(first_lhs)
    if 'static' not in head_tokens:
        return []
    if any(k in head_tokens for k in ('typedef', 'inline', '__inline', '__inline__', '__forceinline')):
        return []

    found: list[StaticVar] = []
    base_const = False
    for idx, (chunk, line_off) in enumerate(parts):
        name, is_const, base_const = _parse_single_declarator(
            chunk, is_first=(idx == 0), inherited_base_const=base_const
        )
        if name is None or is_const:
            continue
        # Compute accurate line number where the variable name appears in this chunk
        name_match = re.search(r'\b' + re.escape(name) + r'\b', _strip_initializer(chunk))
        extra_lines = chunk[:name_match.start()].count('\n') if name_match else 0
        found.append(StaticVar(file=rel_path, line=start_line + line_off + extra_lines, name=name))
    return found


def _looks_like_function_header(buf: str) -> tuple[bool, str]:
    """Check whether top-level buffer before '{' is a function definition header.

    Returns (is_func, function_name).
    """
    # If there is a top-level '=' in buf, this '{' starts an initializer, not a function body.
    paren = bracket = 0
    for ch in buf:
        if ch == '(':
            paren += 1
        elif ch == ')' and paren > 0:
            paren -= 1
        elif ch == '[':
            bracket += 1
        elif ch == ']' and bracket > 0:
            bracket -= 1
        elif ch == '=' and paren == 0 and bracket == 0:
            return False, ''

    cleaned = _remove_balanced_keyword_calls(
        buf,
        ('__attribute__', '__typeof__', 'typeof', '__asm__', 'asm'),
    ).strip()
    if not cleaned:
        return False, ''
    # ObjC method definition like '- (void)foo' or '+ (void)bar'
    if cleaned[0] in ('-', '+'):
        return True, ''
    if not cleaned.endswith(')'):
        return False, ''
    # Find the matching '(' for the trailing ')'
    depth = 0
    open_idx = -1
    for i in range(len(cleaned) - 1, -1, -1):
        if cleaned[i] == ')':
            depth += 1
        elif cleaned[i] == '(':
            depth -= 1
            if depth == 0:
                open_idx = i
                break
    if open_idx < 0:
        return False, ''
    before = cleaned[:open_idx].rstrip()
    idents = IDENT_RE.findall(before)
    fn_name = idents[-1] if idents else ''
    return True, fn_name


def scan_source_file(
    text: str,
    rel_path: str,
    teardown_functions: tuple[str, ...] = (),
) -> tuple[list[StaticVar], list[str]]:
    """Scan a C/ObjC source file for mutable file-scope static variables and teardown function bodies."""
    clean = strip_preprocessor(strip_comments_and_strings(text))
    teardown_fn_set = set(teardown_functions)
    statics: list[StaticVar] = []
    teardown_bodies: list[str] = []

    n = len(clean)
    i = 0
    line = 1
    brace_depth = 0
    paren_depth = 0
    buf_chars: list[str] = []
    stmt_start_line: int | None = None

    while i < n:
        ch = clean[i]

        # Skip ObjC top-level directives that do not end with ';' (@interface/@implementation/@protocol/@end)
        if brace_depth == 0 and paren_depth == 0 and ch == '@' and not ''.join(buf_chars).strip():
            m = re.match(r'@(?:implementation|interface|protocol|end)\b', clean[i:])
            if m:
                while i < n and clean[i] != '\n':
                    i += 1
                continue

        if ch == '\n':
            if stmt_start_line is not None:
                buf_chars.append(ch)
            line += 1
            i += 1
            continue

        if brace_depth == 0:
            if ch == '(':
                paren_depth += 1
                if stmt_start_line is None:
                    stmt_start_line = line
                buf_chars.append(ch)
                i += 1
                continue
            if ch == ')':
                if paren_depth > 0:
                    paren_depth -= 1
                if stmt_start_line is not None:
                    buf_chars.append(ch)
                i += 1
                continue
            if ch == '{' and paren_depth == 0:
                buf_str = ''.join(buf_chars)
                is_fn, fn_name = _looks_like_function_header(buf_str)
                if is_fn:
                    body_start = i
                    depth = 1
                    i += 1
                    while i < n and depth > 0:
                        c = clean[i]
                        if c == '\n':
                            line += 1
                        elif c == '{':
                            depth += 1
                        elif c == '}':
                            depth -= 1
                        i += 1
                    body_text = clean[body_start:i]
                    if fn_name and ('teardown' in fn_name.lower() or fn_name in teardown_fn_set):
                        teardown_bodies.append(body_text)
                    buf_chars.clear()
                    stmt_start_line = None
                    continue
                brace_depth += 1
                if stmt_start_line is None:
                    stmt_start_line = line
                buf_chars.append(ch)
                i += 1
                continue
            if ch == ';' and paren_depth == 0:
                if stmt_start_line is not None:
                    stmt = ''.join(buf_chars)
                    statics.extend(_extract_static_vars_from_stmt(stmt, stmt_start_line, rel_path))
                buf_chars.clear()
                stmt_start_line = None
                i += 1
                continue
            if not ch.isspace() and stmt_start_line is None:
                stmt_start_line = line
            if stmt_start_line is not None:
                buf_chars.append(ch)
            i += 1
        else:
            if ch == '{':
                brace_depth += 1
            elif ch == '}':
                brace_depth -= 1
            buf_chars.append(ch)
            i += 1

    return statics, teardown_bodies


def extract_identifiers(text: str) -> set[str]:
    """Extract all C/ObjC identifiers from code after stripping comments and string literals."""
    clean = strip_preprocessor(strip_comments_and_strings(text))
    return set(IDENT_RE.findall(clean))


def load_allowlist(path: Path) -> tuple[list[AllowEntry], list[str]]:
    """Load and validate teardown_static_allowlist.tsv. Returns (entries, format_errors)."""
    entries: list[AllowEntry] = []
    errors: list[str] = []
    seen: set[tuple[str, str]] = set()
    if not path.is_file():
        return entries, [f'{path}: allowlist file does not exist']
    for lineno, raw in enumerate(path.read_text(encoding='utf-8').splitlines(), start=1):
        line = raw.strip()
        if not line or line.startswith('#'):
            continue
        cols = raw.split('\t')
        if len(cols) != 4:
            errors.append(f'{path}:{lineno}: expected 4 tab-separated columns (file, symbol, category, reason)')
            continue
        file_col, sym_col, cat_col, reason_col = (c.strip() for c in cols)
        if lineno == 1 and file_col == 'file' and sym_col == 'symbol':
            continue
        if not file_col or not sym_col or not reason_col:
            errors.append(f'{path}:{lineno}: empty required field')
            continue
        if cat_col not in ALLOWED_CATEGORIES:
            errors.append(f'{path}:{lineno}: invalid category {cat_col!r}')
            continue
        key = (file_col, sym_col)
        if key in seen:
            errors.append(f'{path}:{lineno}: duplicate allowlist entry {file_col} {sym_col}')
            continue
        seen.add(key)
        entries.append(AllowEntry(file=file_col, symbol=sym_col, category=cat_col, reason=reason_col, line=lineno))
    return entries, errors


def verify_targets(
    engine_root: Path,
    allowlist_path: Path,
    targets: tuple[TargetSpec, ...] = DEFAULT_TARGETS,
) -> tuple[list[str], dict[str, int]]:
    """Run bidirectional verification against all targets and the allowlist.

    Returns (errors, stats).
    """
    entries, errors = load_allowlist(allowlist_path)
    allow_map: dict[tuple[str, str], AllowEntry] = {(e.file, e.symbol): e for e in entries}
    used_allow: set[tuple[str, str]] = set()
    target_files = {t.source for t in targets}

    stats = {
        'files': 0,
        'total_statics': 0,
        'covered_by_teardown': 0,
        'allowlisted': 0,
        'uncovered': 0,
        'stale_allowlist': 0,
    }

    for spec in targets:
        src_path = engine_root / spec.source
        if not src_path.is_file():
            errors.append(f'{spec.source}: missing source file under {engine_root}')
            continue
        stats['files'] += 1
        src_text = src_path.read_text(encoding='utf-8', errors='replace')
        statics, teardown_bodies = scan_source_file(src_text, spec.source, spec.teardown_functions)

        teardown_idents: set[str] = set()
        for body in teardown_bodies:
            teardown_idents.update(IDENT_RE.findall(body))
        for inc in spec.teardown_includes:
            inc_path = engine_root / inc
            if not inc_path.is_file():
                errors.append(f'{inc}: missing teardown include file under {engine_root}')
                continue
            teardown_idents.update(extract_identifiers(inc_path.read_text(encoding='utf-8', errors='replace')))
        for fn_src, fn_names in spec.teardown_function_sources:
            fn_path = engine_root / fn_src
            if not fn_path.is_file():
                errors.append(f'{fn_src}: missing teardown function source file under {engine_root}')
                continue
            _, ext_bodies = scan_source_file(
                fn_path.read_text(encoding='utf-8', errors='replace'), fn_src, fn_names
            )
            for body in ext_bodies:
                teardown_idents.update(IDENT_RE.findall(body))

        seen_in_file: set[str] = set()
        for var in statics:
            if var.name in seen_in_file:
                continue
            seen_in_file.add(var.name)
            stats['total_statics'] += 1
            key = (spec.source, var.name)
            in_teardown = var.name in teardown_idents
            if in_teardown:
                stats['covered_by_teardown'] += 1
                if key in allow_map:
                    e = allow_map[key]
                    stats['stale_allowlist'] += 1
                    errors.append(
                        f'{allowlist_path}:{e.line}: stale allowlist entry {e.file} {e.symbol} '
                        '(already referenced in teardown)'
                    )
                    used_allow.add(key)
            elif key in allow_map:
                stats['allowlisted'] += 1
                used_allow.add(key)
            else:
                stats['uncovered'] += 1
                errors.append(f'{var.file}:{var.line}: {var.name} is not referenced in teardown or allowlist')

    for key, e in allow_map.items():
        if key not in used_allow:
            stats['stale_allowlist'] += 1
            if e.file not in target_files:
                errors.append(f'{allowlist_path}:{e.line}: stale allowlist entry {e.file} {e.symbol} (file not monitored)')
            else:
                errors.append(f'{allowlist_path}:{e.line}: stale allowlist entry {e.file} {e.symbol} (symbol not found)')

    return errors, stats


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument('--engine', type=Path, default=DEFAULT_ENGINE, help='path to synced engine directory')
    ap.add_argument('--allowlist', type=Path, default=DEFAULT_ALLOWLIST, help='path to teardown_static_allowlist.tsv')
    args = ap.parse_args(argv)

    if not args.engine.is_dir():
        print(f'verify_teardown_statics.py: {args.engine} is missing, run python3 tools/engine.py sync first', file=sys.stderr)
        return 2

    errors, stats = verify_targets(args.engine, args.allowlist)
    for err in errors:
        print(err)
    print(
        f"Checked {stats['files']} files, {stats['total_statics']} mutable statics "
        f"({stats['covered_by_teardown']} in teardown, {stats['allowlisted']} allowlisted, "
        f"{stats['uncovered']} uncovered, {stats['stale_allowlist']} stale allowlist)"
    )
    return 1 if errors else 0


if __name__ == '__main__':
    sys.exit(main())
