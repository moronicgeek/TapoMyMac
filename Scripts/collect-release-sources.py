"""Collect the exact Python sources and provenance for a packaged app."""

from concurrent.futures import ThreadPoolExecutor
import ctypes
from hashlib import file_digest
from http.client import IncompleteRead
from importlib.metadata import distributions
import json
from pathlib import Path
import shutil
import sys
import tarfile
from time import sleep
from urllib.parse import quote, urlsplit
from urllib.error import HTTPError, URLError
from urllib.request import urlopen


def download(url, destination, expected=None):
    for attempt in range(3):
        try:
            with urlopen(url, timeout=90) as response, destination.open("wb") as output:
                shutil.copyfileobj(response, output)
            break
        except (URLError, TimeoutError, ConnectionError, IncompleteRead) as error:
            permanent_http_error = isinstance(error, HTTPError) and error.code not in {408, 429} and error.code < 500
            if attempt == 2 or permanent_http_error:
                reason = getattr(error, "reason", str(error))
                raise RuntimeError(f"Could not download {url}: {reason}") from error
            sleep(2 ** attempt)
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


def collect_python_component(component):
    url = component["url"]
    name = Path(urlsplit(url).path).name
    return download(url, python_sources / name, component["sha256"])


site_packages, third_party, output_dir = map(Path, sys.argv[1:])
packages_dir = output_dir / "Python-Packages"
packages_dir.mkdir(parents=True)
python_sources = output_dir / "Python-Native"
python_sources.mkdir()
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
entries.append(download(f"https://codeload.github.com/astral-sh/python-build-standalone/tar.gz/refs/tags/{build}",
                        output_dir / f"python-build-standalone-{build}.tar.gz"))
with tarfile.open(output_dir / entries[-1]["file"]) as archive:
    with archive.extractfile(f"python-build-standalone-{build}/pythonbuild/downloads.json") as manifest:
        python_components = json.load(manifest)
build_info = python["build_info"]
modules = [build_info["core"], *(module for variants in build_info["extensions"].values() for module in variants)]
runtime_notices = {Path(path).name for module in modules for path in module.get("license_paths", [])}
cpython = "cpython-" + version.rsplit(".", 1)[0]
assert python_components[cpython]["version"] == version
components = [
    component for name, component in python_components.items()
    if "-windows-" not in name
    and (name in {cpython, "tk"} or component.get("license_file") in runtime_notices)
]
with ThreadPoolExecutor(max_workers=8) as pool:
    entries.extend(pool.map(collect_python_component, components))

# The cryptography wheel has a separate, statically linked copy of OpenSSL.
sys.path.insert(0, str(site_packages))
from cryptography.hazmat.bindings.openssl.binding import Binding
from lxml import etree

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

# macOS lxml wheels statically link these libraries. Read versions from that wheel.
for library, parts in (("libxml2", etree.LIBXML_COMPILED_VERSION),
                       ("libxslt", etree.LIBXSLT_COMPILED_VERSION)):
    library_version = ".".join(map(str, parts))
    minor = ".".join(map(str, parts[:2]))
    name = f"{library}-{library_version}.tar.xz"
    entries.append(download(f"https://download.gnome.org/sources/{library}/{minor}/{name}", output_dir / name))
extension = ctypes.CDLL(etree.__file__)
iconv = ctypes.c_int.in_dll(extension, "_libiconv_version").value
iconv_source = f"libiconv-{iconv >> 8}.{iconv & 255}.tar.gz"
entries.append(download(f"https://ftp.gnu.org/gnu/libiconv/{iconv_source}", output_dir / iconv_source))
extension.zlibVersion.restype = ctypes.c_char_p
zlib_version = extension.zlibVersion().decode()
zlib_source = f"zlib-{zlib_version}.tar.gz"
if not (python_sources / zlib_source).exists():
    entries.append(download(f"https://codeload.github.com/madler/zlib/tar.gz/refs/tags/v{zlib_version}",
                            output_dir / zlib_source))
(output_dir / "Sources.json").write_text(json.dumps(entries, indent=2) + "\n")
