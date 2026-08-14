#!/usr/bin/env python3
"""Removes the navigator folder reference XcodeGen adds for local Swift packages.

XcodeGen writes a local package twice: once correctly as an XCLocalSwiftPackageReference,
and once as a plain folder reference inside a "Packages" group so it shows in the
navigator. Xcode 26 sees a folder reference containing Package.swift and tries to open it
as a project, which fails with

    Couldn't load project at: .../Vendor/gis-tools-geopackage
    Couldn't load project at: .../Vendor/gis-tools-geopackage/.swiftpm/xcode

and then reports "Missing package product 'GISToolsGeoPackage'". xcodebuild ignores the
folder reference, so the command line builds fine and only the IDE is broken.

The XCLocalSwiftPackageReference is what actually resolves the package, so dropping the
folder reference costs nothing but the navigator entry. Wired to options.postGenCommand
in project.yml so it runs on every `xcodegen generate`.
"""
import re
import sys
from pathlib import Path

PBXPROJ = Path(__file__).resolve().parent.parent / "TrailHealth.xcodeproj" / "project.pbxproj"


def main():
    if not PBXPROJ.exists():
        sys.exit(f"not found: {PBXPROJ}")
    text = PBXPROJ.read_text()

    # The folder references XcodeGen emits for local packages, e.g.
    #   ABC123 /* gis-tools-geopackage */ = {isa = PBXFileReference; lastKnownFileType = folder; ...};
    folder_refs = re.findall(
        r'^\t\t([0-9A-F]{24}) /\* .+? \*/ = \{isa = PBXFileReference; '
        r'lastKnownFileType = folder;.*$',
        text, re.MULTILINE)
    if not folder_refs:
        print("  no local-package folder reference found — nothing to strip")
        return

    for uuid in folder_refs:
        text = re.sub(rf'^\t\t{uuid} /\* .+? \*/ = \{{isa = PBXFileReference.*\n',
                      '', text, flags=re.MULTILINE)
        text = re.sub(rf'^\t+{uuid} /\* .+? \*/,\n', '', text, flags=re.MULTILINE)

    # The "Packages" group is now empty; drop it and the parent's reference to it.
    empty = re.search(
        r'^\t\t([0-9A-F]{24}) /\* Packages \*/ = \{\n'
        r'\t\t\tisa = PBXGroup;\n'
        r'\t\t\tchildren = \(\n'
        r'\t\t\t\);\n'
        r'(?:\t\t\t.*\n)*?\t\t\};\n',
        text, re.MULTILINE)
    if empty:
        group_uuid = empty.group(1)
        text = text[:empty.start()] + text[empty.end():]
        text = re.sub(rf'^\t+{group_uuid} /\* Packages \*/,\n', '', text, flags=re.MULTILINE)

    PBXPROJ.write_text(text)
    print(f"  stripped {len(folder_refs)} local-package folder reference(s)"
          f"{' and the empty Packages group' if empty else ''}")


if __name__ == "__main__":
    main()
