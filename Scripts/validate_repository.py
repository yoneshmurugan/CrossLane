#!/usr/bin/env python3
"""Dependency-free structural checks; these do not replace xcodebuild/XCTest."""
from pathlib import Path
import re
import subprocess
import sys
import xml.etree.ElementTree as ET

ROOT = Path(__file__).resolve().parents[1]
ERRORS: list[str] = []


def check(condition: bool, message: str) -> None:
    if not condition:
        ERRORS.append(message)


def swift_delimiters(path: Path) -> None:
    text = path.read_text()
    stack: list[tuple[str, int]] = []
    pairs = {")": "(", "]": "[", "}": "{"}
    i = 0
    line = 1
    state = "code"
    block_depth = 0
    while i < len(text):
        c = text[i]
        n = text[i + 1] if i + 1 < len(text) else ""
        if c == "\n":
            line += 1
        if state == "line-comment":
            if c == "\n":
                state = "code"
            i += 1
            continue
        if state == "block-comment":
            if c == "/" and n == "*":
                block_depth += 1
                i += 2
            elif c == "*" and n == "/":
                block_depth -= 1
                i += 2
                if block_depth == 0:
                    state = "code"
            else:
                i += 1
            continue
        if state in ("string", "multiline"):
            if state == "string" and c == "\\":
                i += 2
                continue
            if state == "multiline" and text.startswith('"""', i):
                state = "code"
                i += 3
                continue
            if state == "string" and c == '"':
                state = "code"
            i += 1
            continue
        if c == "/" and n == "/":
            state = "line-comment"
            i += 2
            continue
        if c == "/" and n == "*":
            state = "block-comment"
            block_depth = 1
            i += 2
            continue
        if text.startswith('"""', i):
            state = "multiline"
            i += 3
            continue
        if c == '"':
            state = "string"
            i += 1
            continue
        if c in "([{":
            stack.append((c, line))
        elif c in ")]}":
            check(bool(stack) and stack[-1][0] == pairs[c],
                  f"{path.relative_to(ROOT)}:{line}: unmatched {c}")
            if stack and stack[-1][0] == pairs[c]:
                stack.pop()
        i += 1
    check(state not in ("string", "multiline", "block-comment"),
          f"{path.relative_to(ROOT)}: unterminated {state}")
    for delimiter, opening_line in stack:
        check(False, f"{path.relative_to(ROOT)}:{opening_line}: unclosed {delimiter}")


def validate_object_types(text: str) -> None:
    """Validate section `isa` fields and required configuration dictionaries."""
    section: str | None = None
    object_line = 0
    object_body: list[str] = []

    def flush() -> None:
        if section is None or object_line == 0:
            return
        body = "\n".join(object_body)
        check(re.search(rf"\bisa\s*=\s*{re.escape(section)}\s*;", body) is not None,
              f"project.pbxproj:{object_line}: object does not declare isa = {section}")
        if section == "XCBuildConfiguration":
            check(re.search(r"\bbuildSettings\s*=\s*\{", body) is not None,
                  f"project.pbxproj:{object_line}: build configuration is missing its buildSettings dictionary")

    for line_number, line in enumerate(text.splitlines(), start=1):
        begin = re.match(r"/\* Begin (\w+) section \*/", line)
        end = re.match(r"/\* End (\w+) section \*/", line)
        if begin:
            flush()
            section = begin.group(1)
            object_line = 0
            object_body = []
            continue
        if end:
            flush()
            section = None
            object_line = 0
            object_body = []
            continue
        if section is None:
            continue
        if re.match(r"^\t\t[A-F0-9]{24}\s+/\*.*?\*/\s+=", line):
            flush()
            object_line = line_number
            object_body = [line]
        elif object_line:
            object_body.append(line)
    flush()


def validate_project() -> None:
    path = ROOT / "Crosslane.xcodeproj" / "project.pbxproj"
    check(path.exists(), "Crosslane.xcodeproj/project.pbxproj is missing")
    if not path.exists():
        return
    original = path.read_bytes()
    subprocess.run([sys.executable, str(ROOT / "Scripts" / "generate_xcode_project.py")],
                   cwd=ROOT, check=True, capture_output=True)
    check(path.read_bytes() == original, "project.pbxproj is not deterministic; rerun the generator")
    text = path.read_text()
    validate_object_types(text)
    without_comments = re.sub(r"/\*.*?\*/", "", text, flags=re.S)
    defined = set(re.findall(r"^\s*([A-F0-9]{24})\s+/\*.*?\*/\s+=", text, flags=re.M))
    referenced = set(re.findall(r"\b[A-F0-9]{24}\b", without_comments))
    for ident in sorted(referenced - defined):
        ERRORS.append(f"project.pbxproj references undefined object {ident}")
    for folder in ("App", "Extension"):
        for source in (ROOT / folder).glob("*.swift"):
            check(f"{source.name} in Sources" in text,
                  f"{source.relative_to(ROOT)} is not in a Sources build phase")
    for bundle_id in ("com.yonesh.crosslane", "com.yonesh.crosslane.proxy"):
        check(bundle_id in text, f"missing bundle ID {bundle_id}")
    check('dstPath = "$(SYSTEM_EXTENSIONS_FOLDER_PATH)"' in text and "dstSubfolderSpec = 16" in text,
          "system-extension embed phase is incomplete")


def main() -> int:
    for pattern in ("App/*.plist", "App/*.entitlements", "Extension/*.plist", "Extension/*.entitlements", "Crosslane.xcodeproj/xcshareddata/xcschemes/*.xcscheme"):
        for path in ROOT.glob(pattern):
            try:
                ET.parse(path)
            except Exception as error:
                ERRORS.append(f"{path.relative_to(ROOT)}: invalid XML: {error}")
    for folder in ("App", "Extension", "Packages", "Tools"):
        for path in (ROOT / folder).rglob("*.swift"):
            swift_delimiters(path)
            if "/Tests/" not in str(path):
                check(not re.search(r'"en[05]"', path.read_text()),
                      f"{path.relative_to(ROOT)} hard-codes an interface name")
    validate_project()
    if ERRORS:
        print("Structural validation failed:", file=sys.stderr)
        for error in ERRORS:
            print(f" - {error}", file=sys.stderr)
        return 1
    print("Structural validation passed (XML, Swift delimiters, project object types/build settings/references, source membership).")
    print("NOT run: Swift compilation, XCTest, codesigning, notarization, or on-Mac integration.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
