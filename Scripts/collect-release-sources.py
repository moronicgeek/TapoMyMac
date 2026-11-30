"""Collect the exact Python sources and provenance for a packaged app."""

from concurrent.futures import ThreadPoolExecutor
from hashlib import file_digest
from importlib.metadata import distributions
import json
from pathlib import Path
import shutil
import sys
import tarfile
from urllib.parse import quote, urlsplit
from urllib.request import urlopen


def download(url, destination, expected=None):
    with urlopen(url, timeout=90) as response, destination.open("wb") as output:
        shutil.copyfileobj(response, output)
    with destination.open("rb") as source:
        digest = file_digest(source, "sha256").hexdigest()
    if expected is not None and digest != expected:
        raise ValueError(f"SHA-256 mismatch for {destination.name}")
    return {"file": str(destination.relative_to(output_dir)), "url": url, "sha256": digest}


def collect_package(package):
    if package.name.casefold() == "av":
        return None  # The exact source and recipe are already under ThirdParty/PyAV.
    index_url = f"https://pypi.org/pypi/{quote(package.name)}/{quote(package.version)}/json"
    with urlopen(index_url, timeout=30) as response:
        candidates = json.load(response)["urls"]
    sources = [item for item in candidates if item["packagetype"] == "sdist"]
    if not sources and (package.name, package.version) == ("rtp", "0.0.4"):
        # This release is wheel-only. Its universal wheel contains the Python source and license.
        sources = [item for item in candidates if item["filename"] == "rtp-0.0.4-py3-none-any.whl"]
    if len(sources) != 1:
        raise ValueError(f"Expected one source distribution for {package.name} {package.version}")
    source = sources[0]
    name = source["filename"]
    if Path(name).name != name or urlsplit(source["url"]).hostname != "files.pythonhosted.org":
        raise ValueError(f"Unexpected source location for {package.name}")
    return download(source["url"], packages_dir / name, source["digests"]["sha256"])


site_packages, third_party, output_dir = map(Path, sys.argv[1:])
packages_dir = output_dir / "Python-Packages"
packages_dir.mkdir(parents=True)
shutil.copytree(third_party, output_dir / "ThirdParty")
python = json.loads((third_party / "Python" / "PYTHON.json").read_text())
version = python["python_version"]
build_sources = next(
    line.split(": ", 1)[1]
    for line in (third_party / "Python" / "BUILD.txt").read_text().splitlines()
    if line.startswith("Build sources: ")
)
build = build_sources.rsplit("/", 1)[1]

packages = sorted(distributions(path=[str(site_packages)]), key=lambda package: package.name.casefold())
(output_dir / "Python-Requirements.txt").write_text(
    "".join(f"{package.name}=={package.version}\n" for package in packages)
)
with ThreadPoolExecutor(max_workers=8) as pool:
    entries = [entry for entry in pool.map(collect_package, packages) if entry is not None]
entries.append(download(f"https://www.python.org/ftp/python/{version}/Python-{version}.tar.xz",
                        output_dir / f"Python-{version}.tar.xz"))
entries.append(download(f"https://codeload.github.com/astral-sh/python-build-standalone/tar.gz/refs/tags/{build}",
                        output_dir / f"python-build-standalone-{build}.tar.gz"))

# The cryptography wheel has a separate, statically linked copy of OpenSSL.
sys.path.insert(0, str(site_packages))
from cryptography.hazmat.bindings.openssl.binding import Binding

binding = Binding()
openssl_version = binding.ffi.string(binding.lib.OpenSSL_version(0)).decode().split()[1]
entries.append(download(f"https://codeload.github.com/openssl/openssl/tar.gz/refs/tags/openssl-{openssl_version}",
                        output_dir / f"openssl-{openssl_version}.tar.gz"))
with tarfile.open(output_dir / entries[-1]["file"]) as archive:
    license_path = f"openssl-openssl-{openssl_version}/LICENSE.txt"
    with archive.extractfile(license_path) as license_file:
        notice = license_file.read()
    (third_party / "OpenSSL-LICENSE.txt").write_bytes(notice)
    (output_dir / "ThirdParty" / "OpenSSL-LICENSE.txt").write_bytes(notice)
(output_dir / "Sources.json").write_text(json.dumps(entries, indent=2) + "\n")
