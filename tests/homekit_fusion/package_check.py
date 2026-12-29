"""Actions-only package check. No publishing or artifact upload."""

import hashlib
import json
from pathlib import Path
import re
import sys
from zipfile import ZipFile, ZIP_DEFLATED

BASE = Path("custom_components/homekit_fusion")
FILES = {
    "__init__.py", "accessories.py", "bridge.py", "config_flow.py", "const.py",
    "coordinator.py", "identity.py", "manifest.json", "mapping.py", "pairing.py",
    "floorplan.py", "shared.py", "cards.js", "panel.js", "translations/en.json", "translations/zh-Hans.json",
}


def keys(tree, prefix=""):
    for key, value in tree.items():
        if isinstance(value, dict):
            yield from keys(value, prefix + key + ".")
        else:
            assert isinstance(value, str) and value.strip()
            yield prefix + key, sorted(re.findall(r"{\w+}", value))


def package(target):
    paths = list(BASE.rglob("*"))
    assert not BASE.is_symlink() and not any(path.is_symlink() for path in paths)
    assert {str(p.relative_to(BASE)) for p in paths if p.is_file()} == FILES
    manifest = json.loads((BASE / "manifest.json").read_text())
    assert manifest["domain"] == BASE.name and manifest["config_flow"]
    assert manifest["single_config_entry"] and "homekit" in manifest["after_dependencies"]
    assert not manifest.get("requirements")
    version = manifest["version"]
    assert re.fullmatch(r"\d+\.\d+\.\d+", version)
    en, zh = [json.loads((BASE / f"translations/{lang}.json").read_text())
              for lang in ("en", "zh-Hans")]
    assert dict(keys(en)) == dict(keys(zh))
    target.mkdir(parents=True, exist_ok=True)
    output = target / f"homekit_fusion-{version}.zip"
    with ZipFile(output, "w", ZIP_DEFLATED) as archive:
        for name in sorted(FILES):
            source = BASE / name
            content = source.read_text()
            assert not re.search(
                r"-----BEGIN .*PRIVATE KEY-----|X-HM://[A-Z0-9]+|\b\d{3}-\d\d-\d{3}\b"
                r"|eyJ[A-Za-z0-9_-]+\.eyJ|gh[pousr]_[A-Za-z0-9]{20,}", content
            ), name
            if name.endswith(".py"):
                compile(content, str(source), "exec")
            archive.write(source)
    with ZipFile(output) as archive:
        assert archive.testzip() is None
        assert set(archive.namelist()) == {str(BASE / name) for name in FILES}
        archive.extractall(target / "unpacked")
    print(output.name, hashlib.sha256(output.read_bytes()).hexdigest())


if __name__ == "__main__":
    package(Path(sys.argv[1]))
