"""Exercise GameMaker runner table ordering with synthetic strings only."""
from pathlib import Path
import sys
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from nspb_qt.win import gm_shaders as gm  # noqa: E402


def block(*rows):
    return b'\0'.join(rows) + b'\0'


VS = block(gm._VS_PREC_SIG, gm._VS_COMMON_SIG, b'attribute first',
           b'attribute in_Normal', b'attribute third')
FS = block(gm._FS_PREC_SIG, gm._FS_COMMON_SIG, b'varying v_vTexcoord', b'varying second')


class RunnerTableOrder(unittest.TestCase):
    def test_adjacent_blocks_in_either_order(self):
        forward = gm.runner_builtins(VS + FS)
        self.assertEqual(len(forward), 48)
        for padding in (b'', b'\0' * 3):
            with self.subTest(padding=len(padding)):
                self.assertEqual(gm.runner_builtins(b'x\0' + FS + padding + VS), forward)

    def test_forward_block_has_priority(self):
        other = FS.replace(b'second', b'unrelated')
        self.assertEqual(gm.runner_builtins(other + VS + FS), gm.runner_builtins(VS + FS))

    def test_rejects_unrelated_or_damaged_fragment_table(self):
        for prefix in (b'', FS + b'unrelated\0', FS[:-1],
                       FS.replace(gm._FS_COMMON_SIG, b'bad header'),
                       block(gm._FS_PREC_SIG, gm._FS_COMMON_SIG, b'varying single')):
            with self.subTest(prefix=prefix), self.assertRaises(gm.GMShaderError):
                gm.runner_builtins(prefix + VS)

    def test_missing_vertex_signature_is_not_a_runner(self):
        self.assertIsNone(gm.runner_builtins(FS))


if __name__ == '__main__':
    unittest.main()
