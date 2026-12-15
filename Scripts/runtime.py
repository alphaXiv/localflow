import platform
import shutil
import sys
from importlib.metadata import distribution
from pathlib import Path

from packaging.requirements import Requirement

if sys.platform != "darwin" or platform.machine() != "arm64" or sys.version_info[:2] != (3, 12):
    sys.exit("LocalFlow needs arm64 macOS and Python 3.12")

root = Path(sys.argv[1])
stdlib = Path("lib/python3.12")
site = root / stdlib / "site-packages"

(root / "bin").mkdir(parents=True)
shutil.copy2(sys.executable, root / "bin/python3")
shutil.copytree(
    Path(sys.base_prefix) / stdlib,
    root / stdlib,
    ignore=shutil.ignore_patterns(
        "site-packages", "__pycache__", "config-3.12-*", "tkinter", "_tkinter*",
        "idlelib", "ensurepip", "venv", "turtledemo",
    ),
)

# uv records the build machine's absolute interpreter path in this module.
config = root / stdlib / "_sysconfigdata__darwin_darwin.py"
source = config.read_text().replace(sys.base_prefix, '" + sys.base_prefix + "')
config.write_text("import sys\n" + source)

for line in sys.stdin:
    requirement = Requirement(line.strip())
    if requirement.marker and not requirement.marker.evaluate():
        continue

    package = distribution(requirement.name)
    if package.version not in requirement.specifier:
        sys.exit(f"Expected {requirement}, found {package.version}")

    for path in package.files:
        if path.is_absolute() or ".." in path.parts or path.parts[0] == "build":
            continue
        if {"__pycache__", "test", "tests"}.intersection(path.parts):
            continue
        if path.is_relative_to("mlx/include") or path.is_relative_to("mlx/lib/cmake"):
            continue

        # Omit the eager transcribe import, which pulls in Numba for word alignment.
        if path.parts[0] == "mlx_whisper" and path.parts[1] not in {
            "audio.py", "decoding.py", "load_models.py", "tokenizer.py", "whisper.py", "assets",
        }:
            continue

        target = site / path
        target.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(path.locate(), target)

# These wheels declare their licenses but omit the text included by their peers.
for name, provider in [("mlx_whisper", "mlx"), ("tokenizers", "transformers")]:
    metadata, = site.glob(f"{name}-*.dist-info")
    license_file, = site.glob(f"{provider}-*.dist-info/licenses/LICENSE")
    (metadata / "LICENSE").symlink_to(Path("..") / license_file.relative_to(site))
