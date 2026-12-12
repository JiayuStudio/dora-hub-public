"""Create the uploadable source ZIP in a separate local directory."""
import argparse
from pathlib import Path
import stat
from zipfile import ZipFile, ZipInfo, ZIP_DEFLATED

ROOT = Path(__file__).resolve().parents[1]
SOURCE_DIRS = ["Sources", "ThirdParty", "Scripts", "Tests", "Resources", "Review", "MCP", "Docs"]
ROOT_FILES = ["README.md", "CHANGELOG.md", "THIRD_PARTY.md", ".gitignore"]
EXCLUDED = {"__pycache__", ".git", ".build", "build", "dist", "obj"}

def source_files():
    for name in ROOT_FILES:
        yield ROOT/name
    for folder in SOURCE_DIRS:
        for file in sorted((ROOT/folder).rglob("*")):
            if file.is_symlink():
                raise ValueError(f"Unexpected symbolic link: {file.name}")
            if file.is_file() and not any(part in EXCLUDED or part.lower()==".ds_store" for part in file.relative_to(ROOT).parts):
                if file.suffix in (".o",".a",".pyc",".dylib",".dmg",".zip") or file.name in ("auth.json","api-key","bridge-token"):
                    raise ValueError(f"Unexpected generated or runtime file: {file.name}")
                yield file

def main():
    ap=argparse.ArgumentParser(description=__doc__);ap.add_argument("archive",type=Path)
    out=ap.parse_args().archive.resolve()
    if out.is_relative_to(ROOT):
        raise ValueError("Choose an archive destination outside the source tree.")
    out.parent.mkdir(parents=True,exist_ok=True)
    with ZipFile(out,"w",compression=ZIP_DEFLATED) as z:
        for file in source_files():
            info=ZipInfo("Dora Hub Public/"+file.relative_to(ROOT).as_posix(),date_time=(2026,1,1,0,0,0))
            info.create_system=3;info.external_attr=((stat.S_IFREG | (0o755 if file.suffix in (".sh", ".command") else 0o644))<<16)
            content = file.read_bytes()
            if file == ROOT/"README.md":
                # The lean source archive omits the movie and other website assets.
                content = content.replace(b'Website/media/', b'https://dorahub.jiayustudio.dpdns.org/media/')
            z.writestr(info, content, compress_type=ZIP_DEFLATED)
    with ZipFile(out) as z:
        assert z.testzip() is None
        print(f"{len(z.namelist())} source files in {out.name}")

if __name__=="__main__":
    main()
