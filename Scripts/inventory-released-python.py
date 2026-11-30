"""Describe the Python distributions present in one packaged release."""

import csv
from importlib.metadata import distributions
from pathlib import Path
import sys


site_packages = Path(sys.argv[1])
notice_prefixes = ("AUTHORS", "COPYING", "COPYRIGHT", "LICENSE", "LICENCE", "NOTICE")
packages = sorted(distributions(path=[str(site_packages)]), key=lambda package: package.name.casefold())
with open(sys.argv[2], "w", newline="", encoding="utf-8") as output:
    table = csv.writer(output, delimiter="\t")
    table.writerow(("Distribution", "Version", "Declared license", "Project URLs", "Notice files in site-packages"))
    for package in packages:
        metadata = package.metadata
        license_text = metadata.get("License-Expression") or metadata.get("License") or ""
        files = sorted(
            str(file) for file in (package.files or ())
            if ".." not in file.parts
            and any(part.upper().startswith(notice_prefixes) for part in file.parts)
            and (site_packages / file).is_file()
        )
        urls = metadata.get_all("Project-URL") or ([metadata["Home-page"]] if metadata.get("Home-page") else [])
        table.writerow((
            package.name, package.version, license_text.splitlines()[0] if license_text else "",
            "; ".join(urls), "; ".join(files),
        ))
