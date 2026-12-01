#!/usr/bin/env python3
"""Compile every dm/gfx/tests target in CI with shared precompiled objects and a single make -j.

Compile-only check (binaries are not run on GitHub macOS runners without Metal 4):
- Uses -O0 while preserving every warning flag (-Wall -Wno-unused-function, and every
  target's own -Werror/-Wextra/-O2/-fsanitize/-D flags untouched). Optimizer warnings
  at -O2 are already covered by the three dmhost profile builds in the same CI job.
- Never uses precompiled headers (.pch), so missing #include errors are never masked.
- Precompiles shared MTL_T_SRC sources plus ../nvn/nvn_mtl.m once into a temporary folder,
  substituting them only into recipes whose flags match exactly.
- Builds every discovered t_* target in one unified `make -j` invocation and verifies
  that every single target binary was produced.
"""
from __future__ import annotations

import argparse
import concurrent.futures
import os
import re
import subprocess
import sys
import tempfile
from pathlib import Path

TARGET_HEADER_RE = re.compile(r'^(t_[a-z0-9_]*):', re.MULTILINE)
RULE_RE = re.compile(r'^(t_[a-z0-9_]*):([^\n]*)\n((?:\t[^\n]*\n)+)', re.MULTILINE)

# Only these extra compiler options beyond `$(CFLAGS)` are compatible with the shared precompiled objects.
# Any unknown `-I`, `-U`, `-D`, `-W`, `-include`, `-fsanitize`, `-O`, `-std=` etc. keeps the rule verbatim.
ALLOWED_EXTRA_FLAGS = frozenset({
    '-fobjc-arc',
    '-I../../third_party/vulkan-headers/include',
})
OPT_FLAG_RE = re.compile(r'^-O(?:[0123sgz]|fast)?$')

NO_HLE_EXPR = '$(filter-out ../nvn/hle_nvn.c,$(MTL_T_SRC))'
GFX_NO_MTL_EXPR = '../../host/crash.c ../../host/hle_bigstack.c t_host_stubs.c $(filter-out ../nvn/nvn_mtl.m,$(GFX))'
GFX_ALL_EXPR = '../../host/crash.c ../../host/hle_bigstack.c t_host_stubs.c $(GFX)'


def discover_targets(makefile_text: str) -> list[str]:
    """Return all sorted unique t_* target names defined in dm/gfx/tests/Makefile."""
    targets = sorted(set(TARGET_HEADER_RE.findall(makefile_text)))
    if not targets:
        raise ValueError('No t_* targets found in dm/gfx/tests/Makefile')
    return targets


def derive_compile_only_cflags(upstream_cflags: str) -> str:
    """Keep every upstream warning and include flag while switching compile-only optimization to -O0."""
    tokens = upstream_cflags.split()
    kept = [tok for tok in tokens if tok != '-g' and not OPT_FLAG_RE.match(tok)]
    if not kept:
        raise ValueError(f'Upstream CFLAGS resolved to empty: {upstream_cflags!r}')
    result = ' '.join(['-O0', *kept])
    if '-Wall' not in result.split():
        raise ValueError(f'Derived CFLAGS unexpectedly dropped -Wall: {result!r}')
    if '-include-pch' in result:
        raise ValueError(f'Precompiled headers are forbidden: {result!r}')
    return result


def is_safe_for_precompiled_objs(recipe_body: str) -> bool:
    """True only when the recipe is a single `clang $(CFLAGS) ...` build with whitelisted extra flags."""
    lines = [line.strip() for line in recipe_body.splitlines() if line.strip()]
    if len(lines) != 1:
        return False
    cmd = lines[0]
    if not cmd.startswith('clang $(CFLAGS) '):
        return False
    # Strip known composite make expressions before checking individual flag tokens.
    stripped = cmd.replace(NO_HLE_EXPR, ' ').replace('$(MTL_T_SRC)', ' ').replace(GFX_NO_MTL_EXPR, ' ').replace(GFX_ALL_EXPR, ' ')
    tokens = stripped.split()[2:]
    idx = 0
    while idx < len(tokens):
        tok = tokens[idx]
        if tok in ('-o', '-framework'):
            idx += 2
            continue
        if tok.startswith('-'):
            if tok not in ALLOWED_EXTRA_FLAGS:
                return False
        idx += 1
    return True


def rewrite_makefile(
    makefile_text: str,
    src_to_obj: dict[str, str],
    mtl_objs: list[str],
    mtl_no_hle_objs: list[str],
    nvn_mtl_obj: str,
) -> tuple[str, dict[str, int]]:
    """Produce a temporary Makefile that substitutes exact-flag shared objects into safe rules."""
    stats = {'rewritten': 0, 'verbatim': 0}

    def replace_rule(match: re.Match[str]) -> str:
        name, deps, body = match.group(1), match.group(2), match.group(3)
        if not is_safe_for_precompiled_objs(body):
            stats['verbatim'] += 1
            return match.group(0)

        line = body.strip()
        orig_line = line
        has_arc = '-fobjc-arc' in line

        # Replace composite source lists first.
        line = line.replace(NO_HLE_EXPR, '$(CI_PRE_MTL_NO_HLE)')
        line = line.replace('$(MTL_T_SRC)', '$(CI_PRE_MTL_SRC)')
        line = line.replace(GFX_NO_MTL_EXPR, '$(CI_PRE_MTL_NO_HLE)')
        line = line.replace(GFX_ALL_EXPR, '$(CI_PRE_MTL_NO_HLE) $(CI_PRE_NVN_MTL)')

        # Replace standalone shared source tokens when compiler flags match exactly.
        # ObjC (.m) precompiled objects were built with -fobjc-arc, so substitute them only in -fobjc-arc rules.
        # C (.c) and assembly (.S) precompiled objects never depend on -fobjc-arc.
        tokens = line.split()
        out_tokens: list[str] = []
        primary_sources = {f'{name}.c', f'{name}.m'}
        for tok in tokens:
            if tok in primary_sources:
                out_tokens.append(tok)
                continue
            if tok == '../nvn/nvn_mtl.m' and has_arc:
                out_tokens.append('$(CI_PRE_NVN_MTL)')
                continue
            if tok in src_to_obj:
                if tok.endswith('.m') and not has_arc:
                    out_tokens.append(tok)
                else:
                    out_tokens.append(src_to_obj[tok])
                continue
            out_tokens.append(tok)

        new_line = ' '.join(out_tokens)
        if new_line != orig_line:
            stats['rewritten'] += 1
        else:
            stats['verbatim'] += 1
        return f'{name}:{deps}\n\t{new_line}\n'

    rewritten_body = RULE_RE.sub(replace_rule, makefile_text)
    header = (
        f'CI_PRE_MTL_SRC = {" ".join(mtl_objs)}\n'
        f'CI_PRE_MTL_NO_HLE = {" ".join(mtl_no_hle_objs)}\n'
        f'CI_PRE_NVN_MTL = {nvn_mtl_obj}\n'
    )
    return header + rewritten_body, stats


def order_targets_for_make(all_targets: list[str], makefile_text: str) -> list[str]:
    """Schedule heavier targets (verbatim/sanitizer/Vulkan/registration) first to minimize tail latency."""
    weights: dict[str, int] = {}
    for m in RULE_RE.finditer(makefile_text):
        name, deps, body = m.group(1), m.group(2), m.group(3)
        rule_text = f'{deps} {body}'
        w = 10
        if not is_safe_for_precompiled_objs(body):
            w = 100
        elif 'hle_vk.m' in rule_text or 'REGISTRATION_SRC' in rule_text or 'hle_gl.m' in rule_text:
            w = 50
        weights[name] = w
    ordered = sorted(all_targets, key=lambda t: (-weights.get(t, 10), t))
    if set(ordered) != set(all_targets) or len(ordered) != len(all_targets):
        raise AssertionError('Target ordering lost or duplicated a target')
    return ordered


def query_make_var(makefile_text: str, game: str, var_name: str, cwd: Path) -> list[str]:
    out = subprocess.check_output(
        ['make', f'GAME={game}', '-s', '-f', '-', f'__print_{var_name}'],
        cwd=cwd,
        input=makefile_text + f'\n__print_{var_name}:\n\t@echo $({var_name})\n',
        text=True,
    )
    return out.strip().split()


def build_all(tests_dir: Path, game: str, ncpu: int) -> int:
    makefile_path = tests_dir / 'Makefile'
    makefile_text = makefile_path.read_text(encoding='utf-8')
    all_targets = discover_targets(makefile_text)
    print(' '.join(all_targets), flush=True)

    # Compile-only check: read upstream CFLAGS from Makefile and switch only optimization/debug flags to -O0
    # so every upstream warning and include flag stays intact without duplicating -O2 codegen work.
    upstream_cflags = ' '.join(query_make_var(makefile_text, game, 'CFLAGS', tests_dir))
    cflags = derive_compile_only_cflags(upstream_cflags)

    mtl_srcs = query_make_var(makefile_text, game, 'MTL_T_SRC', tests_dir)
    if not mtl_srcs:
        raise RuntimeError('Failed to resolve MTL_T_SRC from dm/gfx/tests/Makefile')

    shared_srcs = list(dict.fromkeys([*mtl_srcs, '../nvn/nvn_mtl.m']))

    with tempfile.TemporaryDirectory(prefix='gfx-preobj-') as preobj_str:
        preobj = Path(preobj_str)

        def compile_one(item: tuple[int, str]) -> tuple[str, str]:
            idx, src = item
            obj = str(preobj / f'shared_{idx}.o')
            cmd = ['clang', *cflags.split()]
            if src.endswith('.m'):
                cmd.append('-fobjc-arc')
            cmd += ['-c', src, '-o', obj]
            subprocess.run(cmd, cwd=tests_dir, check=True)
            return src, obj

        with concurrent.futures.ThreadPoolExecutor(max_workers=ncpu) as pool:
            compiled = list(pool.map(compile_one, enumerate(shared_srcs)))

        src_to_obj = dict(compiled)
        mtl_objs = [src_to_obj[s] for s in mtl_srcs]
        mtl_no_hle_objs = [src_to_obj[s] for s in mtl_srcs if s != '../nvn/hle_nvn.c']
        nvn_mtl_obj = src_to_obj['../nvn/nvn_mtl.m']

        fast_mf_text, stats = rewrite_makefile(
            makefile_text,
            src_to_obj=src_to_obj,
            mtl_objs=mtl_objs,
            mtl_no_hle_objs=mtl_no_hle_objs,
            nvn_mtl_obj=nvn_mtl_obj,
        )
        fast_mf_path = preobj / 'Makefile.ci'
        fast_mf_path.write_text(fast_mf_text, encoding='utf-8')

        ordered_targets = order_targets_for_make(all_targets, makefile_text)
        print(
            f'precompiled {len(shared_srcs)} shared objects (including ../nvn/nvn_mtl.m) for '
            f'{stats["rewritten"]} targets ({stats["verbatim"]} verbatim), building all '
            f'{len(ordered_targets)} targets in one make -j{ncpu}',
            flush=True,
        )

        subprocess.run(
            ['make', '-f', str(fast_mf_path), f'GAME={game}', f'-j{ncpu}', f'CFLAGS={cflags}', *ordered_targets],
            cwd=tests_dir,
            check=True,
        )

    missing_bins = [t for t in all_targets if not (tests_dir / t).is_file()]
    if missing_bins:
        print(f'::error::Missing compiled gfx test binaries: {missing_bins}', flush=True)
        return 1
    print(f'Verified all {len(all_targets)} gfx test binaries compiled cleanly', flush=True)
    return 0


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description='Compile all dm/gfx/tests targets for CI.')
    parser.add_argument('--game', required=True, help='Base game title ID (GAME=...)')
    parser.add_argument('--tests-dir', default='.', help='Path to dm/gfx/tests directory')
    parser.add_argument('--jobs', type=int, default=os.cpu_count() or 4, help='Parallel compile jobs')
    args = parser.parse_args(argv)
    return build_all(Path(args.tests_dir), args.game, max(1, args.jobs))


if __name__ == '__main__':
    sys.exit(main())
