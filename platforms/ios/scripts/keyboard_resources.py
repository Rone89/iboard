"""在临时目录准备 iOS 输入模型，并校验普通构建与归档内的扩展（支持精简 slim 与完整 full 双配置）。"""
import argparse
import json
import os
import shutil
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(ROOT / "scripts"))
from fetch_rerank_model import digest, download, matches

LARGE = "rerank-model"
SMALL = "rerank-model-small"
GRAMMAR = "grammar-models"
GLIDE = "glide-lexicon"
LANGUAGES = "language-dictionaries"

SLIM_EXCLUDED_ENGINE_FILES = (
    "msime-japanese.dat",
    "msime-mozc_LICENSE.txt",
    "msime-mozc_dictionary_oss_README.txt",
    "msime-wubi.db",
    "sentence-model.safetensors",
    "msime-bigram.bin",
    "msime-trigram.bin",
)


def lock_artifacts(name):
    data = json.loads((ROOT / "resources" / name).read_text(encoding="utf-8"))
    return data["artifacts"]


def model(name, field, value):
    data = json.loads((ROOT / "resources" / name).read_text(encoding="utf-8"))
    return next(m["artifacts"] for m in data["models"] if m[field] == value)


def check_model(folder, artifacts):
    for item in artifacts:
        path = folder / item.get("file", item["name"])
        if not matches(path, item):
            raise SystemExit(f"模型缺失或摘要与锁不符：{path}")


def resolve_profile(explicit=None):
    if explicit in ("slim", "full"):
        return explicit
    return "slim" if os.environ.get("MSIME_IOS_OMIT_ON_DEMAND") == "1" else "full"


def prepare(stage, rerank, grammar, glide, profile="slim", require_languages=False):
    shutil.copytree(rerank / SMALL, stage / SMALL)
    check_model(stage / SMALL, model("rerank-model.lock.json", "directory", SMALL))

    if profile == "full":
        shutil.copytree(rerank / LARGE, stage / LARGE)
        check_model(stage / LARGE, model("rerank-model.lock.json", "directory", LARGE))

        lang_dir = stage / LANGUAGES
        lang_items = lock_artifacts("language-dictionaries.lock.json")
        if require_languages:
            check_model(lang_dir, lang_items)
        elif lang_dir.is_dir():
            by_name = {item["name"]: item for item in lang_items}
            for entry in sorted(lang_dir.iterdir()):
                if entry.is_file():
                    item = by_name.get(entry.name)
                    if item is None or not matches(entry, item):
                        raise SystemExit(f"附加语言文件未在锁中或摘要不符：{entry}")
    else:
        # 保留空目录占位以适配 XcodeGen 的 `type: folder` 资源拷贝，校验阶段仍禁止目录内出现任何文件。
        (stage / LARGE).mkdir(exist_ok=True)

    compact = model("grammar-models.lock.json", "id", "baguwen-compact")
    (stage / GRAMMAR).mkdir()
    for item in compact:
        name = item["name"]
        if grammar is not None:
            # 显式来源出错必须报告，不能悄悄换成另一个目录中的旧文件。
            check_model(grammar, [item])
            source = grammar / name
        else:
            source = ROOT / "target" / GRAMMAR / name
            if not matches(source, item):
                cached = ROOT / "target/ios" / GRAMMAR / name
                if matches(cached, item):
                    source = cached
                else:
                    download(item, source)
        shutil.copyfile(source, stage / GRAMMAR / name)
    check_model(stage / GRAMMAR, compact)

    # 索引由本次已通过资源锁校验的中英文词典产生，不沿用另一次构建的词树。
    engine = stage / "EngineResources"
    (stage / GLIDE).mkdir()
    output = stage / GLIDE / "msime-glide.bin"
    subprocess.run([
        "cargo", "run", "--quiet", "--locked", "--release", "-p", "msime-engine",
        "--example", "build_glide_bin", "--", engine / "msime-pinyin.db",
        engine / "msime-english.db", output,
    ], cwd=ROOT, check=True)
    if glide is not None:
        supplied = glide / output.name
        if not supplied.is_file() or digest(supplied) != digest(output):
            raise SystemExit(f"指定的滑行索引与当前词典重建结果不符：{supplied}")
    print(f"{output.name} SHA-256 {digest(output)}")


def inventory(root):
    if not root.exists():
        return set()
    return {p.relative_to(root) for p in root.rglob("*") if p.is_file()}


def verify(stage, keyboard, profile=None, require_languages=None):
    profile = resolve_profile(profile)
    if require_languages is None:
        require_languages = os.environ.get("MSIME_REQUIRE_LANGUAGE_DICTIONARIES") == "1"

    if profile == "slim":
        if inventory(keyboard / LARGE):
            raise SystemExit("精简版扩展含有未启用的大模型 rerank-model")
        if inventory(keyboard / LANGUAGES):
            raise SystemExit("精简版扩展含有未启用的附加语言词典")
        for name in SLIM_EXCLUDED_ENGINE_FILES:
            if (keyboard / "EngineResources" / name).exists():
                raise SystemExit(f"瘦包中残留了 {name}")
        required_folders = ["EngineResources", SMALL, GRAMMAR, GLIDE]
    else:
        check_model(keyboard / "EngineResources", lock_artifacts("desktop-dictionary.lock.json"))
        check_model(keyboard / LARGE, model("rerank-model.lock.json", "directory", LARGE))
        lang_items = lock_artifacts("language-dictionaries.lock.json")
        if require_languages:
            check_model(keyboard / LANGUAGES, lang_items)
        elif inventory(keyboard / LANGUAGES):
            by_name = {item["name"]: item for item in lang_items}
            for rel in sorted(inventory(keyboard / LANGUAGES)):
                item = by_name.get(rel.as_posix())
                if item is None or not matches(keyboard / LANGUAGES / rel, item):
                    raise SystemExit(f"附加语言文件未在锁中或摘要不符：{keyboard / LANGUAGES / rel}")
        required_folders = ["EngineResources", LARGE, SMALL, GRAMMAR, GLIDE]
        if inventory(stage / LANGUAGES):
            required_folders.append(LANGUAGES)

    check_model(keyboard / SMALL, model("rerank-model.lock.json", "directory", SMALL))
    check_model(keyboard / GRAMMAR, model("grammar-models.lock.json", "id", "baguwen-compact"))
    if not (keyboard / GLIDE / "msime-glide.bin").is_file():
        raise SystemExit("键盘扩展缺少 msime-glide.bin")

    for optional_folder in ("sound-packs", "KeySounds"):
        if inventory(stage / optional_folder):
            required_folders.append(optional_folder)

    for folder in required_folders:
        source, target = stage / folder, keyboard / folder
        expected = inventory(source)
        actual = inventory(target)
        if not expected or expected != actual:
            raise SystemExit(f"{target} 资源清单不符，缺少 {sorted(expected - actual)}，多出 {sorted(actual - expected)}")
        for name in sorted(expected):
            if not (target / name).stat().st_size or digest(source / name) != digest(target / name):
                raise SystemExit(f"扩展资源为空或与暂存摘要不符：{target / name}")
    print(f"键盘词典、滑行索引、语法和重排模型校验通过（profile={profile}）：{keyboard}")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    stage_parser = commands.add_parser("prepare")
    stage_parser.add_argument("stage", type=Path)
    stage_parser.add_argument("rerank", type=Path)
    stage_parser.add_argument("--grammar", type=Path)
    stage_parser.add_argument("--glide", type=Path)
    stage_parser.add_argument("--profile", choices=("slim", "full"), default=None)
    stage_parser.add_argument("--require-languages", action="store_true")
    verify_parser = commands.add_parser("verify")
    verify_parser.add_argument("keyboard", type=Path)
    verify_parser.add_argument("--profile", choices=("slim", "full"), default=None)
    verify_parser.add_argument("--require-languages", action="store_true", default=None)
    args = parser.parse_args()
    if args.command == "prepare":
        profile = resolve_profile(args.profile)
        prepare(args.stage, args.rerank, args.grammar, args.glide, profile=profile, require_languages=args.require_languages)
    else:
        verify(ROOT / "target/ios", args.keyboard, profile=args.profile, require_languages=args.require_languages)
