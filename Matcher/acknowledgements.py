"""Bundle the license and notice files from the locked matcher build."""

import json
import re
import subprocess
import sys
from collections import defaultdict
from pathlib import Path


matcher = Path(__file__).resolve().parent
host = next(line.split()[1] for line in subprocess.check_output(
    ["rustc", "-vV"], text=True
).splitlines() if line.startswith("host: "))
metadata = json.loads(subprocess.check_output([
    "cargo", "metadata", "--format-version", "1", "--locked", "--offline",
    "--filter-platform", host, "--manifest-path", str(matcher / "Cargo.toml"),
]))
resolved = {node["id"] for node in metadata["resolve"]["nodes"]}
notice_name = re.compile(r"(licen[cs]e|copying|copyright|notice|unlicense)([._-].*)?", re.I)
notices = defaultdict(list)
packages = []

for package in sorted(metadata["packages"], key=lambda p: (p["name"], p["version"], p["id"])):
    if package["id"] not in resolved or package["source"] is None:
        continue
    name = f"{package['name']} {package['version']}"
    root = Path(package["manifest_path"]).parent
    files = {
        path: str(path.relative_to(root)) for path in root.rglob("*")
        if (notice_name.fullmatch(path.name) or "licenses" in path.relative_to(root).parts[:-1])
        and path.is_file()
    }
    if package["license_file"]:
        path = root / package["license_file"]
        files[path] = package["license_file"]
    if name == "whatlang 0.18.0" and not files:
        # The published crate omits LICENSE from its include list.
        files[matcher / "LICENSE.whatlang-0.18.0.txt"] = "LICENSE (upstream)"
    if not files:
        sys.exit(f"No license or notice files found for {name}")
    packages.append(f"{name} — {package['license'] or package['license_file']}")
    for path, label in sorted(files.items()):
        data = path.read_bytes()
        try:
            text = data.decode("utf-8")
        except UnicodeDecodeError:
            text = data.decode("latin-1")
        notices[text.rstrip()].append(f"{name} · {label}")

with Path(sys.argv[1]).open("w", encoding="utf-8") as output:
    output.write("Namebot\n\n" + (matcher.parent / "LICENSE").read_text())
    output.write("\n\nMatcher dependencies\n\n" + "\n".join(packages))
    for text, sources in notices.items():
        output.write("\n\n" + "—" * 56 + "\n" + "\n".join(sources) + "\n\n" + text)
    output.write("\n")
