# /// script
# requires-python = ">=3.12"
# dependencies = ["huggingface-hub==2.4.0"]
# ///
import argparse
import hashlib
import os
from pathlib import Path

from huggingface_hub import CommitOperationAdd, HfApi

parser = argparse.ArgumentParser(description="Verify LocalFlow models locally or publish to an empty Hugging Face model repository.")
parser.add_argument("models", type=Path, help="Folder containing qwen/ and whisper/")
parser.add_argument("--publish", action="store_true", help="Publish the checked files to LOCALFLOW_HF_REPO.")
args = parser.parse_args()

root = Path(__file__).resolve().parents[1]
manifest = root / "Engine/models.sha256"
notices = root / "Notices"
files = {
    "README.md": notices / "Models.md",
    "Apache-2.0.txt": notices / "Apache-2.0.txt",
    "Whisper-MIT.txt": notices / "Whisper-MIT.txt",
    "models.sha256": manifest,
}
for line in manifest.read_text().splitlines():
    digest, name = line.split("  ")
    path = args.models / name
    if path.is_symlink() or Path(name).is_absolute() or ".." in Path(name).parts:
        raise SystemExit(f"Unexpected model path {name}")
    with path.open("rb") as stream:
        if hashlib.file_digest(stream, "sha256").hexdigest() != digest:
            raise SystemExit(f"Checksum mismatch for {name}")
    files[name] = path

operations = [CommitOperationAdd(path_in_repo=name, path_or_fileobj=path) for name, path in files.items()]
print(f"Verified {len(operations)} files, {sum(op.upload_info.size for op in operations):,} bytes including notices.")
if not args.publish:
    raise SystemExit()

repo = os.environ["LOCALFLOW_HF_REPO"]
if repo.count("/") != 1:
    raise SystemExit("Set LOCALFLOW_HF_REPO to owner/name.")
api = HfApi(token=True)
existing = api.repo_exists(repo)
if not existing:
    api.create_repo(repo, private=True)

before = api.model_info(repo)
if existing and before.private:
    raise SystemExit("Choose a new repository or an empty public one. Existing private repositories stay private.")
if not before.sha or any(item.rfilename != ".gitattributes" for item in before.siblings):
    raise SystemExit("The model repository already contains files or has no initial revision. No upload attempted.")

commit = api.create_commit(
    repo, operations=operations, parent_commit=before.sha, commit_message="Add English dictation models for LocalFlow"
)
info = api.model_info(repo, files_metadata=True)
remote = {entry.rfilename: entry for entry in info.siblings if entry.rfilename != ".gitattributes"}
if info.sha != commit.oid or remote.keys() != files.keys():
    raise SystemExit("Unexpected remote revision or files. Check the repository before distribution.")

for op in operations:
    entry = remote[op.path_in_repo]
    if entry.lfs:
        matches = entry.lfs.sha256 == op.upload_info.sha256.hex()
    else:
        header = f"blob {op.upload_info.size}\0".encode()
        matches = entry.blob_id == hashlib.sha1(header + files[op.path_in_repo].read_bytes()).hexdigest()
    if not matches or entry.size != op.upload_info.size:
        raise SystemExit(f"Could not verify {op.path_in_repo}. Check the repository before distribution.")

if not existing:
    api.update_repo_settings(repo, private=False)
print(f"LOCALFLOW_HF_REVISION={commit.oid}")
