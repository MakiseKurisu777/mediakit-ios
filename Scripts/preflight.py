#!/usr/bin/env python3
"""检查 project.pbxproj 的引用完整性，防止手改工程文件后出现悬空 ID。"""

import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
PROJECT = ROOT / "MediaKit.xcodeproj" / "project.pbxproj"


def main() -> int:
    text = PROJECT.read_text(encoding="utf-8")
    defined = set(re.findall(r"^\s*([0-9A-F]{24})\s*=\s*\{", text, re.M))
    problems = []

    for ident in set(re.findall(r"fileRef\s*=\s*([0-9A-F]{24})", text)):
        if ident not in defined:
            problems.append(f"fileRef 指向未定义对象: {ident}")

    for block in re.findall(r"children\s*=\s*\((.*?)\);", text, re.S):
        for ident in re.findall(r"([0-9A-F]{24})", block):
            if ident not in defined:
                problems.append(f"group children 指向未定义对象: {ident}")

    for block in re.findall(r"isa = PBXSourcesBuildPhase;.*?files = \((.*?)\);", text, re.S):
        for ident in re.findall(r"([0-9A-F]{24})", block):
            if ident not in defined:
                problems.append(f"sources 阶段指向未定义对象: {ident}")

    swift_files = {p.name for p in (ROOT / "HLSDownload").glob("*.swift")}
    referenced = set(re.findall(r"path = ([A-Za-z0-9_+]+\.swift);", text))
    missing = sorted(swift_files - referenced)
    for name in missing:
        problems.append(f"源码目录里有文件没加进工程: {name}")

    if problems:
        print("preflight 失败:")
        for item in problems:
            print("  -", item)
        return 1

    print(f"preflight 通过：{len(defined)} 个对象，{len(swift_files)} 个 Swift 文件已登记")
    return 0


if __name__ == "__main__":
    sys.exit(main())
