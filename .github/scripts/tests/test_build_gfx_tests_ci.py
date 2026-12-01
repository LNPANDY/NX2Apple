"""Tests for .github/scripts/build_gfx_tests_ci.py."""
import importlib.util
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
SCRIPT = ROOT / '.github/scripts/build_gfx_tests_ci.py'
SPEC = importlib.util.spec_from_file_location('build_gfx_tests_ci', SCRIPT)
assert SPEC is not None and SPEC.loader is not None
G = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(G)


SAMPLE_MAKEFILE = """
CFLAGS=-O1 -g -Wall -Wno-unused-function
t_plain: t_plain.m $(MTL_T_DEP)
\tclang $(CFLAGS) -fobjc-arc -o $@ t_plain.m $(MTL_T_SRC) $(FW)
t_no_hle: t_no_hle.m $(MTL_T_DEP)
\tclang $(CFLAGS) -fobjc-arc -o $@ t_no_hle.m $(filter-out ../nvn/hle_nvn.c,$(MTL_T_SRC)) $(FW)
t_vk_fan: t_vk_fan.m ../vk/hle_vk.m $(MTL_T_DEP)
\tclang $(CFLAGS) -I../../third_party/vulkan-headers/include -fobjc-arc -o $@ t_vk_fan.m $(MTL_T_SRC) ../nvn/nvn_mtl.m $(FW)
t_other_gfx: t_other_gfx.m $(MTL_T_DEP)
\tclang $(CFLAGS) -fobjc-arc -o $@ t_other_gfx.m ../../host/crash.c ../../host/hle_bigstack.c t_host_stubs.c $(filter-out ../nvn/nvn_mtl.m,$(GFX)) $(FW)
t_gfx_all: t_gfx_all.c $(MTL_T_DEP)
\tclang $(CFLAGS) -fobjc-arc -o $@ t_gfx_all.c ../../host/crash.c ../../host/hle_bigstack.c t_host_stubs.c $(GFX) $(FW)
t_nvn: t_nvn.c $(MTL_T_DEP)
\tclang $(CFLAGS) -DDM_TEST_NVN_SDK -fobjc-arc -o $@ t_nvn.c ../../host/crash.c ../../host/hle_bigstack.c t_host_stubs.c $(GFX) $(FW)
t_tsan: t_tsan.m $(MTL_T_DEP)
\tclang $(CFLAGS) -fobjc-arc -fsanitize=thread -o $@ t_tsan.m $(MTL_T_SRC) ../nvn/nvn_mtl.m $(FW)
t_strict: t_strict.c
\tclang -O2 -Wall -Wextra -Werror -o $@ t_strict.c
t_dirty: t_dirty.c ../nvn/nvn_dirty.c ../../host/crash.c
\tclang $(CFLAGS) -o $@ t_dirty.c ../../host/crash.c ../nvn/nvn_dirty.c
"""


class BuildGfxTestsCITests(unittest.TestCase):
    def test_rewrite_substitutes_safe_targets_and_keeps_custom_flag_targets_verbatim(self):
        src_to_obj = {
            '../../host/crash.c': '/pre/crash.o',
            '../nvn/nvn_dirty.c': '/pre/dirty.o',
            '../nvn/nvn_mtl.m': '/pre/nvn_mtl.o',
        }
        rewritten, stats = G.rewrite_makefile(
            SAMPLE_MAKEFILE,
            src_to_obj=src_to_obj,
            mtl_objs=['/pre/a.o'],
            mtl_no_hle_objs=['/pre/b.o'],
            nvn_mtl_obj='/pre/nvn_mtl.o',
        )
        self.assertEqual(stats['rewritten'], 6)
        self.assertEqual(stats['verbatim'], 3)
        self.assertIn('t_vk_fan.m $(CI_PRE_MTL_SRC) $(CI_PRE_NVN_MTL) $(FW)', rewritten)
        self.assertIn('t_other_gfx.m $(CI_PRE_MTL_NO_HLE) $(FW)', rewritten)
        self.assertIn('t_gfx_all.c $(CI_PRE_MTL_NO_HLE) $(CI_PRE_NVN_MTL) $(FW)', rewritten)
        self.assertIn('t_dirty.c /pre/crash.o /pre/dirty.o', rewritten)
        # Custom-flag targets must stay verbatim.
        self.assertIn('-DDM_TEST_NVN_SDK -fobjc-arc -o $@ t_nvn.c ../../host/crash.c', rewritten)
        self.assertIn('-fsanitize=thread -o $@ t_tsan.m $(MTL_T_SRC) ../nvn/nvn_mtl.m', rewritten)
        self.assertIn('clang -O2 -Wall -Wextra -Werror -o $@ t_strict.c', rewritten)

    def test_order_targets_preserves_every_target_and_puts_heavy_first(self):
        targets = G.discover_targets(SAMPLE_MAKEFILE)
        ordered = G.order_targets_for_make(targets, SAMPLE_MAKEFILE)
        self.assertEqual(set(ordered), set(targets))
        self.assertEqual(len(ordered), len(targets))
        # Verbatim targets (like t_tsan, t_nvn, t_strict) precede plain targets.
        self.assertLess(ordered.index('t_tsan'), ordered.index('t_plain'))
        self.assertLess(ordered.index('t_vk_fan'), ordered.index('t_plain'))

    def test_script_never_uses_pch_and_preserves_wall(self):
        text = SCRIPT.read_text(encoding='utf-8')
        self.assertNotIn('objective-c-header', text)
        self.assertNotIn("'-include-pch',", text)
        self.assertIn('-Wall', text)
        self.assertIn('-O0', text)
        with self.assertRaises(ValueError):
            G.derive_compile_only_cflags('-O1 -Wall -include-pch foo.pch')
        with self.assertRaises(ValueError):
            G.derive_compile_only_cflags('-O1 -I../nvn/include')

    def test_derive_compile_only_cflags_keeps_upstream_flags_and_switches_to_o0(self):
        upstream = '-O1 -g -Wall -Wno-unused-function -Wshadow -I../nvn/include -I../../host/gen/G/'
        got = G.derive_compile_only_cflags(upstream)
        self.assertEqual(got, '-O0 -Wall -Wno-unused-function -Wshadow -I../nvn/include -I../../host/gen/G/')

    def test_unknown_compiler_flags_force_verbatim_build(self):
        for extra in ('-I../custom/inc', '-UFOO', '-Wconversion', '-include extra.h', '-DFOO=1', '-fsanitize=address'):
            with self.subTest(extra=extra):
                recipe = f'\tclang $(CFLAGS) {extra} -fobjc-arc -o $@ t_x.m $(MTL_T_SRC) $(FW)\n'
                self.assertFalse(G.is_safe_for_precompiled_objs(recipe))


if __name__ == '__main__':
    unittest.main()
