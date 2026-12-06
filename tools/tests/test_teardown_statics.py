"""Tests for tools/verify_teardown_statics.py."""
from pathlib import Path
import importlib
import subprocess
import sys
import tempfile
import unittest

TESTS = Path(__file__).resolve().parent
ROOT = TESTS.parents[1]
sys.path.insert(0, str(ROOT / 'tools'))
V = importlib.import_module('verify_teardown_statics')

TOOL = ROOT / 'tools' / 'verify_teardown_statics.py'
ENGINE = ROOT / 'engine'
ALLOWLIST = ROOT / 'tools' / 'teardown_static_allowlist.tsv'


class TeardownStaticsParserTests(unittest.TestCase):
    def _run_case(self, src: str, inc: str | None = None, allowlist: str = 'file\tsymbol\tcategory\treason\n'):
        with tempfile.TemporaryDirectory() as d:
            root = Path(d)
            (root / 'mod.m').write_text(src, encoding='utf-8')
            includes: tuple[str, ...] = ()
            if inc is not None:
                (root / 'mod_teardown.inc').write_text(inc, encoding='utf-8')
                includes = ('mod_teardown.inc',)
            al = root / 'allow.tsv'
            al.write_text(allowlist, encoding='utf-8')
            spec = V.TargetSpec('mod.m', includes)
            return V.verify_targets(root, al, (spec,))

    def test_negative_uncovered_static_fails_and_positive_fixes_pass(self):
        src = (
            'static int g_leak = 0;\n'
            'void mod_teardown(void) {\n'
            '}\n'
        )
        errors, stats = self._run_case(src)
        self.assertEqual(stats['uncovered'], 1)
        self.assertTrue(any('mod.m:1: g_leak' in e for e in errors), errors)

        # Positive fix 1: reset in teardown
        src_fixed = (
            'static int g_leak = 0;\n'
            'void mod_teardown(void) {\n'
            '    g_leak = 0;\n'
            '}\n'
        )
        errors_td, stats_td = self._run_case(src_fixed)
        self.assertEqual(errors_td, [])
        self.assertEqual(stats_td['covered_by_teardown'], 1)

        # Positive fix 2: allowlist entry
        al = 'file\tsymbol\tcategory\treason\nmod.m\tg_leak\tprocess_lifetime\tkept across game switches\n'
        errors_al, stats_al = self._run_case(src, allowlist=al)
        self.assertEqual(errors_al, [])
        self.assertEqual(stats_al['allowlisted'], 1)

    def test_const_qualifiers_and_pointers(self):
        src = (
            'static const int k_table[] = { 1, 2, 3 };\n'
            'static const char *g_ptr = 0;\n'
            'static char *const k_ptr = 0;\n'
            'static const char *const k_both = "x";\n'
            'static int *const *g_pp = 0;\n'
            'static const struct Pair { int a, b; } k_pair = { 1, 2 };\n'
            'static const struct Pair *g_pair_ptr = 0;\n'
            'void mod_teardown(void) {}\n'
        )
        statics, _ = V.scan_source_file(src, 'mod.m')
        names = [s.name for s in statics]
        self.assertEqual(names, ['g_ptr', 'g_pp', 'g_pair_ptr'])

    def test_multi_declarator_initializers_objc_and_atomic(self):
        src = (
            'static int g_x, *g_y[4] = {0}, g_z = 3;\n'
            'static struct { int a; int b; } g_cfg = { 1, 2 };\n'
            'static id<MTLTexture> g_tex;\n'
            'static __strong NSObject *g_obj;\n'
            'static _Atomic uint32_t g_flag;\n'
            'static NSMutableDictionary<NSString *, id<MTLBuffer>> *g_map;\n'
            'void mod_teardown(void) {}\n'
        )
        statics, _ = V.scan_source_file(src, 'mod.m')
        names = [s.name for s in statics]
        self.assertEqual(names, ['g_x', 'g_y', 'g_z', 'g_cfg', 'g_tex', 'g_obj', 'g_flag', 'g_map'])

    def test_skips_functions_prototypes_inline_typedef_and_local_statics(self):
        src = (
            'typedef struct Foo Foo;\n'
            'static struct PureType { int x; };\n'
            'static inline int add_one(int x) { static int local_in_inline = 0; return x + local_in_inline + 1; }\n'
            'static void proto_plain(int a, const char *b);\n'
            'static void proto_with_block(int a, void (^done)(void));\n'
            'static void (*g_cb)(int) = 0;\n'
            'static void (*const k_cb)(int) = 0;\n'
            'static void helper(void) {\n'
            '    static int local_once = 0;\n'
            '    local_once++;\n'
            '}\n'
            'void mod_teardown(void) {\n'
            '    g_cb = 0;\n'
            '}\n'
        )
        statics, _ = V.scan_source_file(src, 'mod.m')
        self.assertEqual([s.name for s in statics], ['g_cb'])
        errors, stats = self._run_case(src)
        self.assertEqual(errors, [])
        self.assertEqual(stats['covered_by_teardown'], 1)

    def test_comments_and_strings_in_teardown_do_not_count_as_reset(self):
        src = (
            'static int g_leak = 0;\n'
            'static int g_str_only = 0;\n'
            'void mod_teardown(void) {\n'
            '    // g_leak is mentioned only in a line comment\n'
            '    /* g_leak and g_str_only in a block comment */\n'
            '    const char *msg = "g_str_only g_leak";\n'
            '    (void)msg;\n'
            '}\n'
        )
        errors, stats = self._run_case(src)
        self.assertEqual(stats['uncovered'], 2)
        self.assertTrue(any('g_leak' in e for e in errors), errors)
        self.assertTrue(any('g_str_only' in e for e in errors), errors)

    def test_teardown_include_file_covers_statics(self):
        src = 'static int g_val = 1;\n#include "mod_teardown.inc"\n'
        inc = 'void mod_teardown(void) {\n    g_val = 0;\n}\n'
        errors, stats = self._run_case(src, inc=inc)
        self.assertEqual(errors, [])
        self.assertEqual(stats['covered_by_teardown'], 1)

    def test_allowlist_rejects_stale_redundant_duplicate_and_invalid_entries(self):
        src = (
            'static int g_reset = 0;\n'
            'void mod_teardown(void) {\n'
            '    g_reset = 0;\n'
            '}\n'
        )
        # Redundant entry already in teardown
        al_redundant = 'file\tsymbol\tcategory\treason\nmod.m\tg_reset\tprocess_lifetime\tredundant\n'
        errors, stats = self._run_case(src, allowlist=al_redundant)
        self.assertEqual(stats['stale_allowlist'], 1)
        self.assertTrue(any('already referenced in teardown' in e for e in errors), errors)

        # Stale entry for nonexistent symbol
        al_stale = 'file\tsymbol\tcategory\treason\nmod.m\tg_deleted\treadonly\tno longer exists\n'
        errors, stats = self._run_case(src, allowlist=al_stale)
        self.assertEqual(stats['stale_allowlist'], 1)
        self.assertTrue(any('symbol not found' in e for e in errors), errors)

        # Duplicate entry
        al_dup = (
            'file\tsymbol\tcategory\treason\n'
            'mod.m\tg_x\treadonly\tfirst\n'
            'mod.m\tg_x\treadonly\tsecond\n'
        )
        errors, _ = self._run_case('static int g_x;\nvoid mod_teardown(void) {}\n', allowlist=al_dup)
        self.assertTrue(any('duplicate allowlist entry' in e for e in errors), errors)

        # Invalid category
        al_bad_cat = 'file\tsymbol\tcategory\treason\nmod.m\tg_x\tbogus\tbad cat\n'
        errors, _ = self._run_case('static int g_x;\nvoid mod_teardown(void) {}\n', allowlist=al_bad_cat)
        self.assertTrue(any('invalid category' in e for e in errors), errors)

    def test_cli_returns_nonzero_when_engine_missing(self):
        with tempfile.TemporaryDirectory() as d:
            r = subprocess.run(
                [sys.executable, str(TOOL), '--engine', str(Path(d) / 'nope'), '--allowlist', str(ALLOWLIST)],
                capture_output=True,
                text=True,
            )
            self.assertEqual(r.returncode, 2)


class RealEngineTeardownStaticsTests(unittest.TestCase):
    def test_real_engine_passes_gate(self):
        if not (ENGINE / 'dm' / 'gfx' / 'nvn' / 'nvn_mtl.m').is_file():
            self.skipTest('engine/ is not built (python3 tools/engine.py sync)')
        errors, stats = V.verify_targets(ENGINE, ALLOWLIST)
        self.assertEqual(errors, [], '\n'.join(errors[:20]))
        self.assertEqual(stats['files'], len(V.DEFAULT_TARGETS))
        self.assertEqual(stats['uncovered'], 0)
        self.assertEqual(stats['stale_allowlist'], 0)
        self.assertGreater(stats['covered_by_teardown'], 500)


if __name__ == '__main__':
    unittest.main()
