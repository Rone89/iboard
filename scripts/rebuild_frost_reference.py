#!/usr/bin/env python3
"""用固定的白霜和公开旧词库重建九键离线评测资源，不改发布锁和 iOS 暂存目录。"""
import argparse
import json
from pathlib import Path
import shutil
import subprocess
import tarfile
import tempfile

from fetch_rerank_model import digest, download, matches

ROOT = Path(__file__).resolve().parents[1]
WORK = ROOT / "target/frost-reference"
REVISION = "bfe0b3f918ab"
FROST = {
    "name": "frost.tar.gz",
    "url": f"https://codeload.github.com/gaboolic/rime-frost/tar.gz/{REVISION}",
    "sha256": "e1e9be7d1cfa358560cd8cb2325450b184e92c19f7d7859228b24e7ca9083f41",
    "size": 94913330,
}
# 来自 d69df0afe2 的公开发行物。当前发布锁指向同一网址，摘要已随本地重编改变。
BASE = {
    "msime-pinyin.db": (73891840, "69a09c58978b402399c241a5553ca2beff1b8cb756e3ec635184178ccb1c140d"),
    "msime-dictionary-manifest.json": (5394, "473f0eb4b6c6d7d2f6fba0935d026f5139ef45a666a3d7e467fd6298728eb6ec"),
}
EXPECTED = {
    "EngineResources/msime-pinyin.db": "38490363639bfabeb2d8966ec658bac21fbc7ed2885f1a35b9839934ef0d9da8",
    "EngineResources/msime-dictionary-manifest.json": "86d0eda13c1c2cbfb70887e77eaeb6027c4ef1de9baf7ac51a9c0ea42dcf6673",
    "glide-lexicon/msime-glide.bin": "be4d4144c0f82c9b00d327c32563204c48c3d68141a2039affaaf37f3bc78cf4",
}


def obtain(artifact, local):
    if local is None:
        local = WORK / "cache" / artifact["name"]
        if not matches(local, artifact):
            download(artifact, local)
    if not matches(local, artifact):
        raise SystemExit(f"输入摘要或长度不符：{local}")
    return local


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--archive", type=Path, help="已下载的白霜源码压缩包")
    parser.add_argument("--base", type=Path, help="d69df0afe2 的已下载词库目录")
    args = parser.parse_args()
    WORK.mkdir(parents=True, exist_ok=True)
    lock = json.loads((ROOT / "resources/desktop-dictionary.lock.json").read_text())
    sources = {a["name"]: a for a in lock["artifacts"]}
    archive = obtain(FROST, args.archive)
    with tempfile.TemporaryDirectory(dir=WORK) as tmp:
        temp = Path(tmp)
        bundle = temp / "reference"
        engine = bundle / "EngineResources"
        engine.mkdir(parents=True)
        (bundle / "glide-lexicon").mkdir()
        for name in (*BASE, "msime-english.db", "msime-others.db", "msime-scowl_Copyright.txt"):
            artifact = sources[name].copy()
            if name in BASE:
                artifact["size"], artifact["sha256"] = BASE[name]
            source = obtain(artifact, args.base / name if args.base else None)
            shutil.copyfile(source, engine / name if name != "msime-pinyin.db" else temp / name)

        with tarfile.open(archive) as tar:
            for item in tar:
                parts = Path(item.name).parts
                if (item.isfile() and len(parts) == 3 and parts[0] == f"rime-frost-{REVISION}"
                        and parts[1] in ("cn_dicts", "cn_dicts_cell") and parts[2].endswith(".dict.yaml")):
                    dest = temp / parts[1] / parts[2]
                    dest.parent.mkdir(exist_ok=True)
                    with tar.extractfile(item) as src, dest.open("wb") as dst:
                        shutil.copyfileobj(src, dst)
        subprocess.run([
            "cargo", "run", "--quiet", "--locked", "--release", "-p", "msime-dict-builder", "--bin",
            "msime-dict-build", "--", "frost-pinyin", "--frost", temp, "--base-db", temp / "msime-pinyin.db",
            "--reading-corrections", "resources/dictionary-sources/pinyin-reading-corrections.txt",
            "--english-db", engine / "msime-english.db", "--out", engine / "msime-pinyin.db",
            "--manifest", engine / "msime-dictionary-manifest.json", "--glide-out", bundle / "glide-lexicon/msime-glide.bin",
        ], cwd=ROOT, check=True)
        for name, expected in EXPECTED.items():
            actual = digest(bundle / name)
            if actual != expected:
                raise SystemExit(f"评测资源摘要不同，未替换现有资源：{name} {actual}")
        final = WORK / "reference"
        if final.exists():
            if any(not (final / p.relative_to(bundle)).is_file() or
                   digest(p) != digest(final / p.relative_to(bundle)) for p in bundle.rglob("*") if p.is_file()):
                raise SystemExit(f"已有评测资源内容不同，请核对 {final}")
        else:
            bundle.rename(final)
        print(final / "EngineResources")


if __name__ == "__main__":
    main()
