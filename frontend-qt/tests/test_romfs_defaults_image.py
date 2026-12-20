"""Regression tests for RomFS.defaults.img selection, placement, and cleanup (#1959, #1964)."""
from pathlib import Path
import struct
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from nspb_qt import post_build_cleanup as pbc  # noqa: E402
from nspb_qt import refresh_flow  # noqa: E402


def _write_minimal_romfs(path: Path, index_payload: bytes, data_payload: bytes) -> str:
    path.parent.mkdir(parents=True, exist_ok=True)
    header = b'DMROMFS1' + struct.pack('<QQQ', 32 + len(data_payload), len(index_payload), 1)
    path.write_bytes(header + data_payload + index_payload)
    digest = refresh_flow.compute_romfs_identity(path)
    assert digest is not None
    return (
        f'DMROMFSID1 title=01005CA01580E000 version=1.0.2 build=v65536 '
        f'size={digest.size} index={digest.index:016x}'
    )


class RomFSDefaultsImageTests(unittest.TestCase):
    def test_extracted_romfs_image_prefers_defaults_and_matches_expected_identity(self):
        with tempfile.TemporaryDirectory() as tmp:
            ver_dir = Path(tmp) / 'extract' / 'v65536'
            stock = ver_dir / 'RomFS.img'
            defaults = ver_dir / 'RomFS.defaults.img'
            stock_id = _write_minimal_romfs(stock, b'stock-index', b'\x11' * 64)
            defaults_id = _write_minimal_romfs(defaults, b'defaults-index-overlay', b'\x22' * 128)
            self.assertNotEqual(stock_id, defaults_id)

            self.assertEqual(pbc.extracted_romfs_image(ver_dir), defaults)
            self.assertEqual(pbc.extracted_romfs_image(ver_dir, expected_identity=defaults_id), defaults)
            self.assertEqual(pbc.extracted_romfs_image(ver_dir, expected_identity=stock_id), stock)

    def test_place_image_does_not_inherit_stale_legacy_id_for_defaults_img(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            ver_dir = root / 'work' / 'extract' / 'v65536'
            defaults = ver_dir / 'RomFS.defaults.img'
            _write_minimal_romfs(defaults, b'defaults-overlay', b'\x33' * 96)
            key_file = ver_dir / 'RomFS.defaults.key'
            key_file.write_text('stamp\n', encoding='utf-8')

            dest_dir = root / 'games' / 'Persona 5 Royal'
            dest_dir.mkdir(parents=True)
            stale_legacy_id = dest_dir / 'romfs.img.id'
            stale_legacy_id.write_text('DMROMFSID1 title=01005CA01580E000 size=1 index=0000000000000001\n', encoding='utf-8')
            dst_img = dest_dir / 'Persona 5 Royal.img'

            pbc.place_image(defaults, dst_img, unshare_hardlink=True)
            self.assertTrue(dst_img.is_file())
            self.assertFalse(Path(f'{dst_img}.id').exists())
            self.assertFalse(stale_legacy_id.exists())
            self.assertFalse(key_file.exists())

    def test_clean_work_dir_removes_romfs_defaults_artifacts(self):
        with tempfile.TemporaryDirectory() as tmp:
            work = Path(tmp) / 'work'
            ver_dir = work / 'extract' / 'v65536'
            defaults = ver_dir / 'RomFS.defaults.img'
            _write_minimal_romfs(defaults, b'defaults-clean', b'\x44' * 32)
            for name in ('RomFS.defaults.key', 'RomFS.defaults.img.id', 'RomFS.defaults.img.formats'):
                (ver_dir / name).write_text('x', encoding='utf-8')

            pbc.clean_work_dir(work, remove_extracted_romfs=True)
            self.assertFalse(defaults.exists())
            for name in ('RomFS.defaults.key', 'RomFS.defaults.img.id', 'RomFS.defaults.img.formats'):
                self.assertFalse((ver_dir / name).exists())


if __name__ == '__main__':
    unittest.main()
