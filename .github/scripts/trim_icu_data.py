#!/usr/bin/env python3
"""Keep only the Chinese, English and root locale data in the bundled ICU 73.2.

Qt formats dates and numbers from its own CLDR tables; the launcher's only use
of ICU locale data is collation (QString::localeAwareCompare, which follows the
system language). Collation rules therefore stay for every language, so lists
sort exactly as before everywhere. The other per-language bundles (names of
languages, regions, currencies, units and time zones, spell-out rules and
break-iterator tailorings) stay only for Chinese and English. Everything that
is not tied to one language stays too: converters, break rules and
dictionaries, normalization, Unicode properties, time zone rules and the
shared supplemental tables.

The trimmed library is a plain data object with the same SONAME and the same
exported icudt73_dat symbol that libicuuc.so.73 links against.
"""

from __future__ import annotations

import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile

DATA_SYMBOL = "icudt73_dat"
DATA_LIBRARY = "libicudata.so.73"
PACKAGE_NAME = "icudt73l.dat"
KEEP_LANGUAGES = frozenset({"en", "zh"})
LOCALE_TREES = frozenset({"", "brkitr", "curr", "lang", "rbnf", "region", "unit", "zone"})
LOCALE_ITEM = re.compile(r"([a-z]{2,3})(?:_[A-Za-z0-9_]*)?\.res\Z")
INDEX_ITEM = "res_index.res"
# Words whose order differs between pinyin, stroke and code point collation,
# plus English case/accent pairs. The self-test compares orders before/after.
SAMPLE_WORDS = ("中国", "北京", "阿里", "啊", "爸爸", "张三", "李四", "王五", "长城", "重庆", "Zebra",
                "apple", "Apple", "Äpfel", "able", "résumé", "resume", "Ångström", "zoo", "1.20.1",
                "1.9", "ćevapi", "chata", "czar", "hrad", "Ørsted", "Øl", "我的世界", "模组", "整合包",
                "İstanbul", "Ilık", "ırmak", "łódź", "lodz", "ñu", "nube", "ёж", "Мод", "かな", "漢字", "한국", "가나")
SELF_TEST_LOCALES = ("zh_CN", "zh_TW", "zh_HK", "zh_Hans", "zh_Hant", "en_US", "en_GB", "en_US_POSIX", "", "root",
                     "de_DE", "es_ES", "sv_SE", "da_DK", "cs_CZ", "pl_PL", "tr_TR", "ru_RU", "ja_JP", "ko_KR")


def require(condition: bool, message: str) -> None:
    if not condition:
        raise ValueError(message)


def removable(item: str) -> bool:
    """Return whether a data package item is a non-Chinese, non-English locale bundle."""
    tree, _, name = item.rpartition("/")
    if tree not in LOCALE_TREES or name == INDEX_ITEM:
        return False
    match = LOCALE_ITEM.fullmatch(name)
    return match is not None and match[1] not in KEEP_LANGUAGES


def filter_index(text: str, removed: set[str]) -> str:
    """Drop removed locales from a derb dump of res_index; keep everything else verbatim."""
    kept_lines = []
    # derb does not print the index's no-fallback marker; without it icupkg
    # (rightly) treats "res_index" as a child of a locale named "res".
    require(text.count("res_index{") == 1, "Unexpected ICU locale index dump.")
    text = text.replace("res_index{", "res_index:table(nofallback){", 1)
    entry = re.compile(r"\s*([A-Za-z0-9_]+)\s*\{\s*\"[^\"]*\"\s*\}\s*\Z")
    for line in text.splitlines():
        match = entry.fullmatch(line)
        if match is not None and match[1] in removed:
            continue
        kept_lines.append(line)
    return "\n".join(kept_lines) + "\n"


def run(command: list[str], **kwargs) -> subprocess.CompletedProcess:
    return subprocess.run(command, check=True, capture_output=True, **kwargs)


def data_blob(library: Path) -> bytes:
    """Return the exact icudt73_dat bytes of an ICU data library."""
    symbols = run(["readelf", "--wide", "--syms", str(library)], text=True).stdout
    found = {(int(value, 16), int(size, 0))
             for value, size in re.findall(r"\s([0-9a-f]{16})\s+(\S+)\s+OBJECT\s+GLOBAL\s+DEFAULT\s+\d+\s+"
                                           + DATA_SYMBOL + r"\s*$", symbols, re.M)}
    require(len(found) == 1, "The ICU data library does not export exactly one data symbol.")
    address, size = found.pop()
    headers = run(["readelf", "--wide", "--program-headers", str(library)], text=True).stdout
    for offset, virtual, file_size in re.findall(
            r"^\s*LOAD\s+0x([0-9a-f]+)\s+0x([0-9a-f]+)\s+0x[0-9a-f]+\s+0x([0-9a-f]+)", headers, re.M):
        offset, virtual, file_size = int(offset, 16), int(virtual, 16), int(file_size, 16)
        if virtual <= address and address + size <= virtual + file_size:
            with library.open("rb") as handle:
                handle.seek(offset + address - virtual)
                blob = handle.read(size)
            require(len(blob) == size and blob[2:4] == b"\xda\x27", "The ICU data symbol is not a data package.")
            return blob
    raise ValueError("The ICU data symbol is outside the library's loaded segments.")


def build_library(package: Path, output: Path, scratch: Path) -> None:
    source = scratch / "icudata.s"
    require(re.fullmatch(r"[A-Za-z0-9_./-]+", str(package)) is not None, "Unexpected characters in a build path.")
    source.write_text(
        ".section .rodata\n.balign 16\n"
        f".globl {DATA_SYMBOL}\n.type {DATA_SYMBOL}, @object\n{DATA_SYMBOL}:\n"
        f'.incbin "{package}"\n.size {DATA_SYMBOL}, . - {DATA_SYMBOL}\n'
        '.section .note.GNU-stack,"",@progbits\n', encoding="ascii")
    run(["gcc", "-shared", "-nostdlib", "-o", str(output), str(source),
         f"-Wl,-soname,{DATA_LIBRARY}", "-Wl,-z,noexecstack", "-Wl,--build-id=sha1", "-Wl,--hash-style=gnu"])
    run(["strip", "--strip-unneeded", str(output)])


def trimmed_package(original: Path, scratch: Path) -> tuple[Path, list[str], list[str]]:
    items = run(["icupkg", "--list", str(original)], text=True).stdout.split()
    require(len(items) > 1000 and "root.res" in items and "coll/zh.res" in items and "coll/sv.res" in items,
            "The ICU data package does not have the expected contents.")
    removed = {item for item in items if removable(item)}
    require(bool(removed), "Nothing would be removed from the ICU data package.")
    extracted = scratch / "items"
    extracted.mkdir()
    run(["icupkg", "--extract", "*", "--destdir", str(extracted), str(original)])
    removal_list = scratch / "remove.txt"
    # icupkg derives the item prefix from the package file name.
    (scratch / "trimmed").mkdir()
    package = scratch / "trimmed" / PACKAGE_NAME
    # A kept bundle may name another language's bundle as its parent (for
    # example Hong Kong Chinese spell-out rules inherit Cantonese). icupkg
    # refuses to leave such a dependency missing; keep each one it names.
    for _ in range(16):
        removal_list.write_text("\n".join(sorted(removed)) + "\n", encoding="ascii")
        attempt = subprocess.run(["icupkg", "--remove", str(removal_list), str(original), str(package)],
                                 capture_output=True, text=True)
        if attempt.returncode == 0:
            break
        missing = set(re.findall(r"depends on missing item (\S+)", attempt.stdout + attempt.stderr))
        require(bool(missing) and missing <= removed, "icupkg could not trim the ICU data package.")
        removed -= missing
        package.unlink(missing_ok=True)
    else:
        raise ValueError("The ICU data dependencies did not settle.")
    kept = sorted(set(items) - removed)
    removed = sorted(removed)
    rebuilt = scratch / "indexes"
    for tree in sorted(LOCALE_TREES):
        index = (tree + "/" if tree else "") + INDEX_ITEM
        if index not in items:
            continue
        names = {Path(item).stem for item in removed if item.rpartition("/")[0] == tree}
        dump = run(["derb", "--to-stdout", "--sourcedir", str(extracted / tree), INDEX_ITEM]).stdout.decode("utf-8")
        require("InstalledLocales" in dump, "An ICU locale index could not be read.")
        text = scratch / ("index-" + (tree or "top") + ".txt")
        text.write_text(filter_index(dump, names), encoding="utf-8")
        destination = rebuilt / tree if tree else rebuilt
        destination.mkdir(parents=True, exist_ok=True)
        run(["genrb", "--encoding", "UTF-8", "--destdir", str(destination), str(text)])
        require((destination / INDEX_ITEM).is_file(), "An ICU locale index was not rebuilt.")
        run(["icupkg", "--sourcedir", str(rebuilt), "--add", index, str(package)])
    final_items = run(["icupkg", "--list", str(package)], text=True).stdout.split()
    require(sorted(final_items) == kept, "The trimmed ICU data package does not hold exactly the kept items.")
    return package, kept, removed


SELF_TEST = r"""
import ctypes, functools, json, sys
icu = ctypes.CDLL(sys.argv[1] + "/libicui18n.so.73")
uc = ctypes.CDLL(sys.argv[1] + "/libicuuc.so.73")
icu.ucol_open_73.restype = ctypes.c_void_p
icu.ucol_open_73.argtypes = [ctypes.c_char_p, ctypes.POINTER(ctypes.c_int)]
icu.ucol_strcoll_73.restype = ctypes.c_int
icu.ucol_strcoll_73.argtypes = [ctypes.c_void_p, ctypes.c_char_p, ctypes.c_int, ctypes.c_char_p, ctypes.c_int]
icu.ucol_getLocaleByType_73.restype = ctypes.c_char_p
icu.ucol_getLocaleByType_73.argtypes = [ctypes.c_void_p, ctypes.c_int, ctypes.POINTER(ctypes.c_int)]
icu.ucol_close_73.argtypes = [ctypes.c_void_p]
words, locales = json.loads(sys.argv[2])
result = {}
for locale in locales:
    status = ctypes.c_int(0)
    collator = icu.ucol_open_73(locale.encode(), ctypes.byref(status))
    if status.value > 0 or not collator:
        result[locale] = {"error": status.value}
        continue
    def compare(left, right):
        a, b = left.encode("utf-16-le"), right.encode("utf-16-le")
        return icu.ucol_strcoll_73(collator, a, len(a) // 2, b, len(b) // 2)
    actual = icu.ucol_getLocaleByType_73(collator, 0, ctypes.byref(status))
    result[locale] = {"order": sorted(words, key=functools.cmp_to_key(compare)),
                      "actual": (actual or b"").decode()}
    icu.ucol_close_73(collator)
print(json.dumps(result, ensure_ascii=False, sort_keys=True))
"""


def collation_orders(library_directory: Path, locales=SELF_TEST_LOCALES, words=SAMPLE_WORDS) -> dict:
    environment = {key: value for key, value in os.environ.items() if not key.startswith(("ICU_", "LD_"))}
    environment["LC_ALL"] = "C.UTF-8"
    output = run([sys.executable, "-I", "-c", SELF_TEST, str(library_directory),
                  json.dumps([list(words), list(locales)])], env=environment).stdout
    return json.loads(output)


def replace_data(library: Path) -> tuple[list[str], list[str]]:
    with tempfile.TemporaryDirectory(prefix="mcl-icu-") as directory:
        scratch = Path(directory)
        (scratch / "original").mkdir()
        original = scratch / "original" / PACKAGE_NAME
        original.write_bytes(data_blob(library))
        package, kept, removed = trimmed_package(original, scratch)
        replacement = scratch / DATA_LIBRARY
        build_library(package, replacement, scratch)
        require(data_blob(replacement) == package.read_bytes(), "The rebuilt ICU library does not hold the trimmed data.")
        os.replace(replacement, library)
        library.chmod(0o755)
    return kept, removed


def trim_bundled_icu(library_directory: Path) -> dict:
    """Replace libicudata.so.73 in place and prove that sorting is unchanged."""
    library = library_directory / DATA_LIBRARY
    require(library.is_file() and not library.is_symlink(), "The bundled ICU data library is missing.")
    for name in ("libicuuc.so.73", "libicui18n.so.73"):
        require((library_directory / name).is_file(), "The bundled ICU runtime is incomplete.")
    original_bytes = library.read_bytes()
    original_data = data_blob(library)
    before = collation_orders(library_directory)
    try:
        kept, removed = replace_data(library)
        after = collation_orders(library_directory)
        require(after == before, "Trimming ICU changed how text sorts.")
        for locale, expected in (("zh_CN", "zh"), ("zh_TW", "zh@collation=stroke"), ("en_US", "root"),
                                 ("sv_SE", "sv"), ("ja_JP", "ja")):
            require(after[locale].get("actual") == expected,
                    "A collator did not open from the trimmed data.")
    except BaseException:
        library.write_bytes(original_bytes)
        raise
    # Record the data itself: linuxdeploy may still strip or re-link the file.
    return {"originalDataSha256": hashlib.sha256(original_data).hexdigest(),
            "trimmedDataSha256": hashlib.sha256(data_blob(library)).hexdigest(),
            "keptLanguages": ["root", *sorted(KEEP_LANGUAGES)], "collation": "all languages",
            "keptItems": len(kept), "removedItems": len(removed)}
