#!/usr/bin/env python3
"""Writes Sources/QuickbarCore/Resources/emoji.json from Unicode data. Run by hand after raising a version below.

emoji-test.txt gives the order and the fully qualified forms, the CLDR English annotations give names and keywords.
Raise the versions only to what the emoji font of the oldest supported macOS can draw.

Usage: make-emoji.py [--accept-new]. Every download has to have its SHA-256 below. After raising a version, --accept-new
takes the new files and prints their hashes. Look at the changes to emoji.json, then put the hashes below.
"""

import argparse
import hashlib
import json
import sys
import urllib.request
from pathlib import Path

EMOJI = "17.0.0"
CLDR = "48.0.0"

EMOJI_TEST = f"https://www.unicode.org/Public/{EMOJI}/emoji/emoji-test.txt"
CLDR_JSON = f"https://raw.githubusercontent.com/unicode-org/cldr-json/{CLDR}/cldr-json"
ANNOTATIONS = f"{CLDR_JSON}/cldr-annotations-full/annotations/en/annotations.json"
DERIVED_ANNOTATIONS = f"{CLDR_JSON}/cldr-annotations-derived-full/annotationsDerived/en/annotations.json"
SHA256 = {
    EMOJI_TEST: "1d8a944f88d7952f7ef7c5167fef3c67995bcae24543949710231b03a201acda",
    ANNOTATIONS: "f22083cb86dffb63a643d5bacb5d9899f82d2fa5d388ad4f3aed72184acef505",
    DERIVED_ANNOTATIONS: "15c9457afa703a32dcc78d54626418a91e820fe0ddd67b7d491c4c4d9f5846ab",
}
OUTPUT = Path(__file__).resolve().parent.parent / "Sources/QuickbarCore/Resources/emoji.json"

SKIN_TONES = {chr(code) for code in range(0x1F3FB, 0x1F400)}
VARIATION = "\ufe0f"


def download(url, accept_new=False):
    with urllib.request.urlopen(url, timeout=60) as response:
        data = response.read()
    found = hashlib.sha256(data).hexdigest()
    if found != SHA256[url]:
        if not accept_new:
            sys.exit(f"error: {url} is not the file this script was made with. Nothing was written.\n"
                     f"  expected SHA-256 {SHA256[url]}\n  found            {found}\n"
                     "If the change is meant, such as after raising a version, run it again with --accept-new.")
        print(f"accepted a new file, SHA-256 {found}, {url}")
    return data.decode("utf-8")


def symbols(text):
    """The fully qualified emoji without skin tones, in the order of the emoji keyboard."""
    for line in text.splitlines():
        fields = line.split("#")[0].split(";")
        if len(fields) != 2 or fields[1].strip() != "fully-qualified":
            continue
        symbol = "".join(chr(int(code, 16)) for code in fields[0].split())
        if not SKIN_TONES & set(symbol):
            yield symbol


def annotations(accept_new):
    """By emoji without variation selectors, which CLDR leaves out in most places."""
    base = json.loads(download(ANNOTATIONS, accept_new))
    derived = json.loads(download(DERIVED_ANNOTATIONS, accept_new))
    entries = {**derived["annotationsDerived"]["annotations"], **base["annotations"]["annotations"]}
    return {symbol.replace(VARIATION, ""): entry for symbol, entry in entries.items()}


def main():
    parser = argparse.ArgumentParser(description="Writes emoji.json from Unicode data.")
    parser.add_argument("--accept-new", action="store_true", help="take downloads with another hash, and print it")
    accept_new = parser.parse_args().accept_new
    known = annotations(accept_new)
    lines = []
    for symbol in symbols(download(EMOJI_TEST, accept_new)):
        entry = known[symbol.replace(VARIATION, "")]
        name = entry["tts"][0]
        keywords = [word for word in dict.fromkeys(entry.get("default", [])) if word != name]
        lines.append(json.dumps({"symbol": symbol, "name": name, "keywords": keywords}, ensure_ascii=False))
    source = f"Unicode Emoji {EMOJI}, Unicode CLDR {CLDR} English annotations, https://www.unicode.org/license.txt"
    body = ",\n".join(lines)
    OUTPUT.write_text(f'{{"source": {json.dumps(source)}, "emoji": [\n{body}\n]}}\n', encoding="utf-8")
    print(f"{len(lines)} emoji written to {OUTPUT}")


if __name__ == "__main__":
    main()
