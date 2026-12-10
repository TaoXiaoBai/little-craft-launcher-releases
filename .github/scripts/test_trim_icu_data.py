#!/usr/bin/env python3
"""Checks for the ICU data trim; the real trim runs when ICU 73 tools and libraries are present."""

import importlib.util
import os
from pathlib import Path
import shutil
import tempfile
import unittest

SCRIPT_ROOT = Path(__file__).resolve().parent
SPEC = importlib.util.spec_from_file_location("trim_icu_data", SCRIPT_ROOT / "trim_icu_data.py")
TRIM = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(TRIM)


class TrimIcuDataTests(unittest.TestCase):
    def test_only_other_languages_non_collation_bundles_are_removed(self):
        for item in ("de.res", "de_AT.res", "lang/ja.res", "curr/sv_SE.res", "zone/yue_Hant.res",
                     "unit/fil.res", "brkitr/el.res", "rbnf/ru.res", "region/es_419.res", "de_.res"):
            self.assertTrue(TRIM.removable(item), item)
        for item in ("root.res", "en.res", "en_US_POSIX.res", "zh.res", "zh_Hant_HK.res", "coll/sv.res",
                     "coll/ja.res", "coll/de__PHONEBOOK.res", "lang/zh_Hans.res", "res_index.res",
                     "coll/res_index.res", "pool.res", "supplementalData.res", "zoneinfo64.res",
                     "brkitr/word.brk", "brkitr/cjdict.dict", "gb18030.cnv", "translit/el_Latn.res",
                     "nfkc.nrm", "uprops.icu", "coll/ucadata.icu", "metaZones.res"):
            self.assertFalse(TRIM.removable(item), item)

    def test_index_drops_removed_locales_and_keeps_no_fallback(self):
        dump = ("// header\nres_index{\n    AliasLocales{\n        in { \"\" }\n        zh_CN { \"\" }\n    }\n"
                "    CLDRVersion { \"43.1\" }\n    InstalledLocales{\n        de { \"\" }\n        en { \"\" }\n"
                "        zh { \"\" }\n    }\n}\n")
        text = TRIM.filter_index(dump, {"de", "in"})
        self.assertIn("res_index:table(nofallback){", text)
        self.assertIn("zh_CN", text)
        self.assertIn('CLDRVersion { "43.1" }', text)
        self.assertNotIn("de {", text)
        self.assertNotIn("in {", text)
        with self.assertRaises(ValueError):
            TRIM.filter_index("unexpected", set())

    @unittest.skipUnless(os.environ.get("MCL_ICU73_LIBRARY_DIR") and
                         all(shutil.which(tool) for tool in ("icupkg", "derb", "genrb", "gcc", "strip", "readelf")),
                         "Set MCL_ICU73_LIBRARY_DIR to Qt's ICU 73 libraries and install icu-devtools.")
    def test_real_trim_keeps_sorting_and_shrinks_data(self):
        source = Path(os.environ["MCL_ICU73_LIBRARY_DIR"])
        with tempfile.TemporaryDirectory() as directory:
            libraries = Path(directory)
            for name in ("libicudata.so.73", "libicuuc.so.73", "libicui18n.so.73"):
                shutil.copyfile(source / name, libraries / name)
            before = (libraries / "libicudata.so.73").stat().st_size
            record = TRIM.trim_bundled_icu(libraries)
            self.assertLess((libraries / "libicudata.so.73").stat().st_size, before * 0.6)
            self.assertEqual(record["collation"], "all languages")
            self.assertGreater(record["removedItems"], 1000)


if __name__ == "__main__":
    unittest.main()
