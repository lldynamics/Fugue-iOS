#!/usr/bin/env python3
"""Generates iOSBox String Catalogs from per-language JSON files in scripts/l10n/.

Source language is zh-Hans (the strings in code). Target languages live in scripts/l10n/<lang>.json
(e.g., en.json, en-US.json, zh-Hant.json, ja.json). Source InfoPlist and AppShortcuts metadata
live in scripts/l10n/zh-Hans.json.

Usage:
  # Extract keys directly from Xcode DerivedData intermediates and generate all catalogs:
  python3 scripts/generate_string_catalogs.py --extract-from ~/Library/Developer/Xcode/DerivedData/iOSBox-*/Build/Intermediates.noindex

  # Or use a pre-extracted keys JSON file (legacy positional form also supported):
  python3 scripts/generate_string_catalogs.py iOSBox /path/to/keys.json
  python3 scripts/generate_string_catalogs.py --keys /path/to/keys.json

  # Validate only without rewriting .xcstrings:
  python3 scripts/generate_string_catalogs.py --keys /path/to/keys.json --check
"""
import argparse
import json
import pathlib
import re
import sys

CJK = re.compile(r"[\u4e00-\u9fff\u3000-\u303f\uff00-\uffef]")
HAN = re.compile(r"[\u4e00-\u9fff]")

# Matches printf/NSString format specifiers, skipping escaped "%%".
SPEC_TOKEN = re.compile(
    r"%%|%(?:(?P<pos>\d+)\$)?(?P<flags>[-+#0 ]*)(?P<width>\d+|\*)?(?:\.(?P<prec>\d+|\*))?(?P<type>lld|ld|llu|lu|zd|zu|d|i|u|x|X|o|@|lf|f|e|E|g|G|c|s)"
)
APP_TOKEN = re.compile(r"\$\{([A-Za-z0-9_]+)\}")

# Targets whose compiled .stringsdata belong to the shipped app and extensions.
SHIPPED_TARGET_BUILDS = (
    "iOSBox.build",
    "iOSBoxShare.build",
    "iOSBoxWidgets.build",
    "FugueExtensionShared.build",
    "FugueExtensionShared-t.build",
    "FugueCore.build",
    "FugueCore-t.build",
    "FugueLLM.build",
    "FugueLLM-t.build",
    "FuguePersistence.build",
    "FuguePersistence-t.build",
)

# Both extensions link FugueExtensionShared; Share also links FugueCore and FugueLLM.
# These packages use the enclosing app/extension bundle for Localizable strings.
EXTENSION_TARGET_BUILDS = tuple(
    target for target in SHIPPED_TARGET_BUILDS
    if target.startswith(("iOSBoxShare.", "iOSBoxWidgets.", "FugueExtensionShared", "FugueCore", "FugueLLM"))
)
EXTENSION_CATALOG = "../ExtensionResources/Localizable.xcstrings"

# Deprecated permission keys that must never reappear in InfoPlist.xcstrings.
FORBIDDEN_INFO_PLIST_KEYS = {
    "NSCalendarsWriteOnlyAccessUsageDescription",
}


def non_encodable_han(text: str, codec: str) -> list[str]:
    bad = []
    for ch in sorted(set(HAN.findall(text))):
        try:
            ch.encode(codec)
        except UnicodeEncodeError:
            bad.append(ch)
    return bad


def verify_pbxproj_known_regions(pbxproj_path: pathlib.Path, expected_langs: list[str]) -> list[str]:
    if not pbxproj_path.exists():
        return []
    text = pbxproj_path.read_text(encoding="utf-8")
    m = re.search(r"knownRegions\s*=\s*\((.*?)\);", text, re.S)
    if not m:
        return [f"Could not locate knownRegions in {pbxproj_path}"]
    regions = {tok.strip().strip('"') for tok in m.group(1).split(",") if tok.strip()}
    missing = [lang for lang in expected_langs if lang not in regions]
    if missing:
        return [f"{pbxproj_path.name} knownRegions missing languages: {', '.join(missing)}"]
    return []


def unit(value: str) -> dict:
    return {"stringUnit": {"state": "translated", "value": value}}


def parse_specifiers(text: str):
    """Return ({1-based position: type}, percent_literal_count, sorted_app_tokens)."""
    pos_types = {}
    auto_pos = 1
    percent_count = 0
    for m in SPEC_TOKEN.finditer(text):
        if m.group(0) == "%%":
            percent_count += 1
            continue
        pos = int(m.group("pos")) if m.group("pos") else auto_pos
        if not m.group("pos"):
            auto_pos += 1
        spec_type = m.group("type")
        if pos in pos_types and pos_types[pos] != spec_type:
            return None, percent_count, sorted(APP_TOKEN.findall(text))
        pos_types[pos] = spec_type
    return pos_types, percent_count, sorted(APP_TOKEN.findall(text))


def specifiers_compatible(source: str, translation: str) -> bool:
    src_map, src_pct, src_tok = parse_specifiers(source)
    dst_map, dst_pct, dst_tok = parse_specifiers(translation)
    if src_map is None or dst_map is None:
        return False
    return src_map == dst_map and src_pct == dst_pct and src_tok == dst_tok


def extract_tables_from_intermediates(
    root: pathlib.Path, targets=SHIPPED_TARGET_BUILDS, required_targets=()
) -> dict[str, set[str]]:
    """Scan shipped targets' .stringsdata files under a DerivedData or Intermediates path."""
    tables = {}
    matched_files = 0
    found_targets = set()
    for sd in root.rglob("*.stringsdata"):
        target = next((part for part in reversed(sd.parts) if part.endswith(".build")), None)
        if target not in targets:
            continue
        matched_files += 1
        found_targets.add(target)
        data = json.loads(sd.read_text(encoding="utf-8"))
        for table, entries in data.get("tables", {}).items():
            keys = tables.setdefault(table, set())
            keys.update(entry["key"] for entry in entries if "key" in entry)
    if matched_files == 0:
        raise RuntimeError(
            f"No shipped target .stringsdata files found under {root} "
            f"(expected one of {', '.join(targets)})"
        )
    if missing_targets := set(required_targets) - found_targets:
        raise RuntimeError(f"Missing string extraction for: {', '.join(sorted(missing_targets))}")
    return tables


def validate_feature_catalogs(root, compiled_tables, target_langs):
    """Feature-specific .xcstrings are maintained directly, including their translations."""
    generated = {"Localizable", "AppShortcuts", "InfoPlist"}
    tables = {p.stem for p in root.glob("*.xcstrings")} - generated
    if compiled_tables is not None:
        tables.update(compiled_tables.keys() - generated)
    problems = []
    for table in sorted(tables):
        path = root / f"{table}.xcstrings"
        if not path.is_file():
            problems.append(f"Missing catalog: {path}")
            continue
        catalog = json.loads(path.read_text(encoding="utf-8"))
        strings = catalog["strings"]
        if catalog.get("sourceLanguage") != "zh-Hans":
            problems.append(f"{table}: expected zh-Hans source language")
        if compiled_tables is not None:
            compiled = compiled_tables.get(table, set())
            for key in sorted(compiled - strings.keys()):
                problems.append(f"{table}: missing compiled key {key!r}")
            for key in sorted(strings.keys() - compiled):
                problems.append(f"{table}: stale key {key!r}")
        for key, entry in strings.items():
            for lang in ["zh-Hans", *target_langs]:
                unit = entry.get("localizations", {}).get(lang, {}).get("stringUnit", {})
                value = unit.get("value")
                if not value or unit.get("state") != "translated":
                    problems.append(f"{table}[{lang}]: missing translation for {key!r}")
                elif not specifiers_compatible(key, value) or (lang == "zh-Hans" and key != value):
                    problems.append(f"{table}[{lang}]: source or format mismatch for {key!r}")
                elif lang in ("en", "en-US") and HAN.search(value):
                    problems.append(f"{table}[{lang}]: untranslated characters in {key!r}")
    return problems


def load_language_pack(l10n_dir: pathlib.Path, lang: str, seen=None) -> dict:
    seen = set() if seen is None else set(seen)
    if lang in seen:
        raise RuntimeError(f"Circular language inheritance detected: {lang}")
    seen.add(lang)

    path = l10n_dir / f"{lang}.json"
    if not path.exists():
        raise FileNotFoundError(f"Missing language file: {path}")
    raw = json.loads(path.read_text(encoding="utf-8"))

    result = {
        "localizable": {},
        "plurals": {},
        "infoPlist": {},
        "appShortcuts": {},
    }
    parent = raw.get("inherits")
    if parent:
        base = load_language_pack(l10n_dir, parent, seen)
        for section in result:
            result[section].update(base[section])

    for section in result:
        result[section].update(raw.get(section, {}))
    return result


def discover_target_languages(l10n_dir: pathlib.Path) -> list[str]:
    langs = []
    for p in sorted(l10n_dir.glob("*.json")):
        if p.stem != "zh-Hans":
            langs.append(p.stem)
    return langs


def build_localizable_catalog(keys: list[str], packs: dict[str, dict]):
    strings = {}
    problems = []
    unused_by_lang = {}

    for lang, pack in packs.items():
        unused = sorted(set(pack["localizable"]) - set(keys))
        if unused:
            unused_by_lang[lang] = unused

    for key in keys:
        # Explicit zh-Hans entries ensure Xcode emits zh-Hans.lproj/Localizable.strings
        # even though project developmentRegion = en.
        localizations = {"zh-Hans": unit(key)}
        for lang, pack in packs.items():
            loc_map = pack["localizable"]
            plurals = pack["plurals"]

            if key in loc_map:
                translated = loc_map[key]
            elif not CJK.search(key):
                translated = key  # format-only / ASCII / URL keys are identical
            else:
                problems.append(f"[{lang}] missing translation: {key!r}")
                continue

            if not isinstance(translated, str) or not translated:
                problems.append(f"[{lang}] empty translation: {key!r}")
                continue

            if not specifiers_compatible(key, translated):
                problems.append(f"[{lang}] format mismatch: {key!r} -> {translated!r}")

            if lang in ("en", "en-US") and HAN.search(translated):
                problems.append(f"[{lang}] contains Chinese characters: {key!r} -> {translated!r}")
            elif lang == "zh-Hant":
                bad = non_encodable_han(translated, "big5")
                if bad:
                    problems.append(f"[zh-Hant] contains non-Big5 Simplified char(s) {''.join(bad)}: {key!r} -> {translated!r}")
            elif lang == "ja":
                bad = non_encodable_han(translated, "cp932")
                if bad:
                    problems.append(f"[ja] contains non-JIS Han char(s) {''.join(bad)}: {key!r} -> {translated!r}")

            entry = unit(translated)
            if key in plurals:
                forms = plurals[key]
                for form, value in forms.items():
                    if not specifiers_compatible(key, value):
                        problems.append(f"[{lang}] plural format mismatch: {key!r} ({form}) -> {value!r}")
                    if lang in ("en", "en-US") and HAN.search(value):
                        problems.append(f"[{lang}] plural contains Chinese: {key!r} ({form}) -> {value!r}")
                entry = {"variations": {"plural": {form: unit(value) for form, value in sorted(forms.items())}}}

            localizations[lang] = entry

        strings[key] = {"localizations": dict(sorted(localizations.items()))}

    catalog = {"sourceLanguage": "zh-Hans", "strings": strings, "version": "1.0"}
    return catalog, problems, unused_by_lang


def build_info_plist_catalog(zh_hans: dict, packs: dict[str, dict]):
    problems = []
    source_entries = zh_hans["infoPlist"]
    present_forbidden = FORBIDDEN_INFO_PLIST_KEYS.intersection(source_entries.keys())
    if present_forbidden:
        problems.append(f"Deprecated InfoPlist keys present: {sorted(present_forbidden)}")
    strings = {}
    for key in sorted(source_entries):
        localizations = {"zh-Hans": unit(source_entries[key])}
        for lang, pack in packs.items():
            val = pack["infoPlist"].get(key)
            if not val:
                problems.append(f"[{lang}] missing InfoPlist key: {key!r}")
                continue
            if lang in ("en", "en-US") and HAN.search(val):
                problems.append(f"[{lang}] InfoPlist contains Chinese: {key!r} -> {val!r}")
            elif lang == "zh-Hant":
                bad = non_encodable_han(val, "big5")
                if bad:
                    problems.append(f"[zh-Hant] InfoPlist contains non-Big5 char(s) {''.join(bad)}: {key!r}")
            elif lang == "ja":
                bad = non_encodable_han(val, "cp932")
                if bad:
                    problems.append(f"[ja] InfoPlist contains non-JIS char(s) {''.join(bad)}: {key!r}")
            localizations[lang] = unit(val)
        strings[key] = {"localizations": dict(sorted(localizations.items()))}
    return {"sourceLanguage": "zh-Hans", "strings": strings, "version": "1.0"}, problems


def build_app_shortcuts_catalog(zh_hans: dict, packs: dict[str, dict]):
    problems = []
    source_entries = zh_hans["appShortcuts"]
    strings = {}
    for key in sorted(source_entries):
        src_phrases = source_entries[key]
        src_tokens = {tok for phrase in src_phrases for tok in APP_TOKEN.findall(phrase)}
        localizations = {
            "zh-Hans": {"stringSet": {"state": "translated", "values": src_phrases}}
        }
        for lang, pack in packs.items():
            phrases = pack["appShortcuts"].get(key)
            if not phrases or not isinstance(phrases, list):
                problems.append(f"[{lang}] missing AppShortcuts key: {key!r}")
                continue
            for phrase in phrases:
                if "${applicationName}" not in phrase:
                    problems.append(f"[{lang}] AppShortcut missing ${{applicationName}}: {phrase!r}")
                if lang in ("en", "en-US") and HAN.search(phrase):
                    problems.append(f"[{lang}] AppShortcut contains Chinese: {phrase!r}")
            dst_tokens = {tok for phrase in phrases for tok in APP_TOKEN.findall(phrase)}
            if src_tokens != dst_tokens:
                problems.append(
                    f"[{lang}] AppShortcuts token mismatch for {key!r}: expected {sorted(src_tokens)}, got {sorted(dst_tokens)}"
                )
            localizations[lang] = {"stringSet": {"state": "translated", "values": phrases}}
        strings[key] = {
            "extractionState": "extracted_with_value",
            "localizations": dict(sorted(localizations.items())),
        }
    return {"sourceLanguage": "zh-Hans", "strings": strings, "version": "1.0"}, problems


def main(argv=None):
    repo_root = pathlib.Path(__file__).resolve().parent.parent
    parser = argparse.ArgumentParser(description="Generate Xcode String Catalogs from scripts/l10n/*.json")
    parser.add_argument("positional_root", nargs="?", help="Legacy positional arg: iOSBox directory")
    parser.add_argument("positional_keys", nargs="?", help="Legacy positional arg: keys JSON file")
    parser.add_argument("--root", type=pathlib.Path, help="Directory where .xcstrings files live (default: iOSBox)")
    parser.add_argument("--l10n-dir", type=pathlib.Path, default=repo_root / "scripts" / "l10n")
    parser.add_argument("--keys", type=pathlib.Path, help="Path to JSON array of extracted Localizable keys")
    parser.add_argument("--extract-from", type=pathlib.Path, help="DerivedData / Intermediates directory to scan for .stringsdata")
    parser.add_argument("--langs", help="Comma-separated target languages (default: all in scripts/l10n except zh-Hans)")
    parser.add_argument("--check", action="store_true", help="Validate without writing output files")
    parser.add_argument(
        "--verify-synced",
        action="store_true",
        help="Validate and fail if committed .xcstrings files differ from generated output or pbxproj knownRegions is incomplete",
    )
    parser.add_argument(
        "--prune-unused",
        action="store_true",
        help="Remove unused localizable keys from scripts/l10n/<lang>.json (requires --extract-from)",
    )
    args = parser.parse_args(argv)

    if args.verify_synced and not args.extract_from:
        parser.error("--verify-synced requires --extract-from to verify every compiled table")
    if args.prune_unused and not args.extract_from:
        parser.error("--prune-unused requires --extract-from so only compiled keys are used as the source of truth")

    root = args.root or (pathlib.Path(args.positional_root) if args.positional_root else repo_root / "iOSBox")
    keys_path = args.keys or (pathlib.Path(args.positional_keys) if args.positional_keys else None)

    compiled_tables = None
    if args.extract_from:
        compiled_tables = extract_tables_from_intermediates(args.extract_from)
        keys = sorted(compiled_tables["Localizable"])
    elif keys_path:
        keys = json.loads(keys_path.read_text(encoding="utf-8"))
    else:
        existing = root / "Localizable.xcstrings"
        if not existing.exists():
            parser.error("Provide --extract-from or --keys (or existing Localizable.xcstrings)")
        keys = sorted(json.loads(existing.read_text(encoding="utf-8")).get("strings", {}).keys())

    zh_hans = load_language_pack(args.l10n_dir, "zh-Hans")
    target_langs = (
        [x.strip() for x in args.langs.split(",") if x.strip()]
        if args.langs
        else discover_target_languages(args.l10n_dir)
    )
    packs = {lang: load_language_pack(args.l10n_dir, lang) for lang in target_langs}

    localizable, loc_problems, unused_by_lang = build_localizable_catalog(keys, packs)
    info_plist, info_problems = build_info_plist_catalog(zh_hans, packs)
    app_shortcuts, sc_problems = build_app_shortcuts_catalog(zh_hans, packs)

    all_problems = loc_problems + info_problems + sc_problems
    extension_catalog = None
    if compiled_tables is not None:
        extension_keys = extract_tables_from_intermediates(
            args.extract_from, EXTENSION_TARGET_BUILDS,
            required_targets=("iOSBoxShare.build", "iOSBoxWidgets.build"),
        )["Localizable"]
        extension_catalog = {
            **localizable,
            "strings": {key: localizable["strings"][key] for key in sorted(extension_keys) if key in localizable["strings"]},
        }
    all_problems.extend(validate_feature_catalogs(root, compiled_tables, target_langs))
    if compiled_tables is not None and set(app_shortcuts["strings"]) != compiled_tables.get("AppShortcuts", set()):
        all_problems.append("AppShortcuts.xcstrings keys differ from the compiled shortcut phrases")
    if args.verify_synced and not args.prune_unused:
        for lang, unused in unused_by_lang.items():
            all_problems.append(f"[{lang}]: {len(unused)} unused translation(s): {unused[:5]}")
    if args.verify_synced or args.check:
        all_problems.extend(
            verify_pbxproj_known_regions(
                repo_root / "iOSBox.xcodeproj" / "project.pbxproj",
                ["zh-Hans", *target_langs],
            )
        )
    if all_problems:
        print("\n".join(all_problems[:100]))
        if len(all_problems) > 100:
            print(f"... and {len(all_problems) - 100} more problems")
        sys.exit(1)

    if args.prune_unused:
        pruned_total = 0
        for lang, unused in sorted(unused_by_lang.items()):
            if not unused:
                continue
            lang_path = args.l10n_dir / f"{lang}.json"
            raw = json.loads(lang_path.read_text(encoding="utf-8"))
            loc = raw.get("localizable", {})
            removed = 0
            for key in unused:
                if key in loc:
                    del loc[key]
                    removed += 1
            if removed > 0:
                raw["localizable"] = loc
                lang_path.write_text(
                    json.dumps(raw, ensure_ascii=False, indent=2, sort_keys=True) + "\n",
                    encoding="utf-8",
                )
                pruned_total += removed
                print(f"pruned [{lang}]: removed {removed} unused translation(s)")
        if pruned_total == 0:
            print("prune: no unused translations found")
    else:
        for lang, unused in sorted(unused_by_lang.items()):
            print(f"note [{lang}]: {len(unused)} unused translation(s): {unused[:10]}")

    outputs = {
        "Localizable.xcstrings": json.dumps(localizable, ensure_ascii=False, indent=2, sort_keys=True) + "\n",
        "InfoPlist.xcstrings": json.dumps(info_plist, ensure_ascii=False, indent=2, sort_keys=True) + "\n",
        "AppShortcuts.xcstrings": json.dumps(app_shortcuts, ensure_ascii=False, indent=2, sort_keys=True) + "\n",
    }

    feature_count = len(list(root.glob("*.xcstrings"))) - len(outputs)
    if extension_catalog is not None:
        outputs[EXTENSION_CATALOG] = json.dumps(extension_catalog, ensure_ascii=False, indent=2, sort_keys=True) + "\n"

    if args.verify_synced:
        drift = []
        for filename, expected_text in outputs.items():
            target_path = root / filename
            if not target_path.exists():
                drift.append(f"Missing catalog: {target_path}")
                continue
            actual_text = target_path.read_text(encoding="utf-8")
            if actual_text != expected_text:
                actual_keys = set(json.loads(actual_text).get("strings", {}).keys())
                expected_keys = set(json.loads(expected_text).get("strings", {}).keys())
                missing_k = sorted(expected_keys - actual_keys)
                extra_k = sorted(actual_keys - expected_keys)
                drift.append(
                    f"{filename} is out of sync with scripts/l10n/ "
                    f"(missing keys: {len(missing_k)} {missing_k[:5]}, extra keys: {len(extra_k)} {extra_k[:5]}). "
                    f"Re-run scripts/generate_string_catalogs.py."
                )
        if drift:
            print("\n".join(drift))
            sys.exit(1)
        print(
            f"SYNCED OK: {len(localizable['strings'])} localizable, "
            f"{len(info_plist['strings'])} infoPlist, "
            f"{len(app_shortcuts['strings'])} appShortcuts, and "
            f"{feature_count} feature tables across zh-Hans, {', '.join(target_langs)}"
        )
        return

    if args.check:
        print(
            f"OK: validated {len(localizable['strings'])} localizable, "
            f"{len(info_plist['strings'])} infoPlist, "
            f"{len(app_shortcuts['strings'])} appShortcuts across zh-Hans + {', '.join(target_langs)}"
        )
        return

    for filename, content in outputs.items():
        path = root / filename
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(content, encoding="utf-8")
    print(
        f"wrote {len(localizable['strings'])} strings, {len(info_plist['strings'])} infoPlist, "
        f"{len(app_shortcuts['strings'])} appShortcuts for languages: zh-Hans, {', '.join(target_langs)}"
    )


if __name__ == "__main__":
    main()
