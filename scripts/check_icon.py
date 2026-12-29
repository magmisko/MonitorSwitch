#!/usr/bin/env python3
"""Check that the app icon source is complete. actool replaces a broken .icon with a plain one without an error."""
import json
import pathlib
import sys


def problems(icon):
    try:
        groups = json.loads((icon / "icon.json").read_text())["groups"]
        names = [layer["image-name"] for group in groups for layer in group["layers"]]
    except (OSError, ValueError, KeyError, TypeError) as error:
        return [f"{icon}/icon.json cannot be used: {error!r}"]
    if not names:
        return [f"{icon}/icon.json has no layers"]
    return [f"{icon}/Assets/{name} is missing" for name in names if not (icon / "Assets" / name).is_file()]


if __name__ == "__main__":
    found = problems(pathlib.Path(sys.argv[1]))
    for line in found:
        print(line, file=sys.stderr)
    sys.exit(1 if found else 0)
