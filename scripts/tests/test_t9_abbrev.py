import sys
import unittest
import tempfile
from unittest.mock import patch
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import build_t9_abbrev as generator
from build_t9_abbrev import top_entries


class AbbrevTest(unittest.TestCase):
    def test_keep_pronunciation_and_weight(self):
        rows = ['你好\tni hao\t1', '中国\tzhong guo\t2e2', '你好\tni hao\t300']
        self.assertEqual(list(top_entries(rows, 2)), [('你好', 'ni_hao', 300), ('中国', 'zhong_guo', 200)])

    def test_polyphones_and_stable_order(self):
        rows = ['行\txing\t10', '行\thang\t10', '行\theng\t9', '好\thao\t10']
        self.assertEqual(list(top_entries(rows, 2)), [('行', 'xing', 10), ('行', 'hang', 10)])

    def test_reject_partial_export(self):
        with self.assertRaises(ValueError):
            list(top_entries(['# syllabary:', 'A\tA\t50', '汉\than1\t100', '好\thao\t1'], 2))

    def test_cache_replaces_stale_pinyin_files_only(self):
        with tempfile.TemporaryDirectory() as tmp:
            shared = Path(tmp) / 'SharedSupport'
            output = shared / 'build'
            output.mkdir(parents=True)
            pinyin = shared.parent / 'space/schemas/bim-pinyin/build'
            pinyin.mkdir(parents=True)
            main = pinyin / 'bim_t9.prism.bin'
            main.write_bytes(b'main')
            for name in generator.OUTPUTS:
                (output / name).write_bytes(name.encode())
            (pinyin / generator.SCHEMA).write_bytes(b'old')
            with patch.object(generator, 'SHARED', shared):
                generator.sync_pinyin(output)
                for name in generator.OUTPUTS:
                    self.assertEqual((pinyin / name).read_bytes(), name.encode())
                modified = (pinyin / generator.SCHEMA).stat().st_mtime_ns
                generator.sync_pinyin(output)
                self.assertEqual((pinyin / generator.SCHEMA).stat().st_mtime_ns, modified)
            self.assertEqual(main.read_bytes(), b'main')


if __name__ == '__main__':
    unittest.main()
