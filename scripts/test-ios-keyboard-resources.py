#!/usr/bin/env python3
"""用合成文件检查精简与完整两种 iOS 键盘资源配置的模型锁、字典锁和构建后校验，不需要下载或启动 Xcode。"""
import hashlib
import os
import shutil
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "platforms/ios/scripts"))
import keyboard_resources as resources  # noqa: E402


def _artifact(name, payload=b"abc", file_name=None):
    item = {"name": name, "size": len(payload), "sha256": hashlib.sha256(payload).hexdigest()}
    if file_name is not None:
        item["file"] = file_name
    return item


class KeyboardResourcesTests(unittest.TestCase):
    def setUp(self):
        root = tempfile.TemporaryDirectory()
        self.addCleanup(root.cleanup)
        self.stage = Path(root.name) / "stage"
        self.bundle = Path(root.name) / "keyboard.appex"

        self.dict_names = (
            "msime-pinyin.db", "msime-wubi.db", "msime-english.db", "msime-scowl_Copyright.txt",
            "msime-bigram.bin", "msime-trigram.bin", "msime-others.db", "msime-japanese.dat",
            "msime-mozc_dictionary_oss_README.txt", "msime-mozc_LICENSE.txt",
            "msime-dictionary-manifest.json", "sentence-model.safetensors",
        )
        self.lang_names = (
            "msime-cantonese.db", "msime-zhuyin.db", "msime-stroke.db",
            "msime-rime_cantonese_LICENSE.txt", "msime-libchewing_data_LICENSE.txt",
            "msime-rime_stroke_LICENSE.txt",
        )
        self.model_files = ("lm_step.ort", "model.json", "vocab.json")

        for key in (
            "EngineResources/msime-pinyin.db",
            "glide-lexicon/msime-glide.bin",
            "grammar-models/compact.gram",
            *(f"rerank-model-small/{f}" for f in self.model_files),
        ):
            file = self.stage / key
            file.parent.mkdir(parents=True, exist_ok=True)
            file.write_bytes(b"abc")
        shutil.copytree(self.stage, self.bundle)

        def model(lock_name, _field, name):
            if lock_name == "rerank-model.lock.json":
                return [_artifact(f"{name}-{f}", file_name=f) for f in self.model_files]
            return [_artifact("compact.gram")]

        def lock_artifacts(lock_name):
            names = self.dict_names if lock_name == "desktop-dictionary.lock.json" else self.lang_names
            return [_artifact(n) for n in names]

        for attr, fn in (("model", model), ("lock_artifacts", lock_artifacts)):
            patched = patch.object(resources, attr, fn)
            patched.start()
            self.addCleanup(patched.stop)

    def _populate_full(self):
        for root in (self.stage, self.bundle):
            for name in self.dict_names:
                p = root / "EngineResources" / name
                p.parent.mkdir(parents=True, exist_ok=True)
                p.write_bytes(b"abc")
            for name in self.model_files:
                p = root / "rerank-model" / name
                p.parent.mkdir(parents=True, exist_ok=True)
                p.write_bytes(b"abc")
            for name in self.lang_names:
                p = root / "language-dictionaries" / name
                p.parent.mkdir(parents=True, exist_ok=True)
                p.write_bytes(b"abc")

    def verify(self, profile="slim", require_languages=False):
        resources.verify(self.stage, self.bundle, profile=profile, require_languages=require_languages)

    def test_slim_compact_only_and_rejects_large_or_languages(self):
        self.verify("slim")
        (self.bundle / "rerank-model").mkdir()
        self.verify("slim")
        (self.bundle / "rerank-model/lm_step.ort").write_bytes(b"abc")
        with self.assertRaisesRegex(SystemExit, "rerank-model"):
            self.verify("slim")
        shutil.rmtree(self.bundle / "rerank-model")
        (self.bundle / "language-dictionaries").mkdir()
        (self.bundle / "language-dictionaries/msime-cantonese.db").write_bytes(b"abc")
        with self.assertRaisesRegex(SystemExit, "附加语言词典"):
            self.verify("slim")

    def test_missing_or_corrupted_model(self):
        file = self.bundle / "rerank-model-small/model.json"
        file.unlink()
        with self.assertRaisesRegex(SystemExit, "model.json"):
            self.verify("slim")
        file.write_bytes(b"bad")
        (self.stage / "rerank-model-small/model.json").write_bytes(b"bad")
        with self.assertRaisesRegex(SystemExit, "model.json"):
            self.verify("slim")

    def test_stale_or_extra_file(self):
        file = self.bundle / "glide-lexicon/msime-glide.bin"
        file.write_bytes(b"old")
        with self.assertRaisesRegex(SystemExit, "msime-glide.bin"):
            self.verify("slim")
        file.write_bytes(b"abc")
        (self.bundle / "grammar-models/old.gram").touch()
        with self.assertRaisesRegex(SystemExit, "old.gram"):
            self.verify("slim")

    @patch.dict(os.environ, {"MSIME_IOS_OMIT_ON_DEMAND": "1"})
    def test_slim_rejects_stale_dictionary_even_if_also_staged(self):
        for root in (self.stage, self.bundle):
            (root / "EngineResources/msime-wubi.db").write_bytes(b"old")
        with self.assertRaisesRegex(SystemExit, "msime-wubi.db"):
            resources.verify(self.stage, self.bundle)

    def test_full_profile_passes_and_rejects_missing_or_mismatched_assets(self):
        self._populate_full()
        self.verify("full", require_languages=True)

        # 缺 12 个词典锁之一失败
        (self.bundle / "EngineResources/msime-japanese.dat").unlink()
        with self.assertRaisesRegex(SystemExit, "msime-japanese.dat"):
            self.verify("full", require_languages=True)
        (self.bundle / "EngineResources/msime-japanese.dat").write_bytes(b"abc")

        # 缺大模型任一文件失败
        (self.bundle / "rerank-model/lm_step.ort").unlink()
        with self.assertRaisesRegex(SystemExit, "lm_step.ort"):
            self.verify("full", require_languages=True)
        (self.bundle / "rerank-model/lm_step.ort").write_bytes(b"abc")

        # 缺语言文件且要求齐全时失败
        (self.bundle / "language-dictionaries/msime-stroke.db").unlink()
        with self.assertRaisesRegex(SystemExit, "msime-stroke.db"):
            self.verify("full", require_languages=True)
        (self.bundle / "language-dictionaries/msime-stroke.db").write_bytes(b"bad")
        with self.assertRaisesRegex(SystemExit, "msime-stroke.db"):
            self.verify("full", require_languages=True)
        (self.bundle / "language-dictionaries/msime-stroke.db").write_bytes(b"abc")

        # 混用旧滑行索引失败
        (self.bundle / "glide-lexicon/msime-glide.bin").write_bytes(b"stale")
        with self.assertRaisesRegex(SystemExit, "msime-glide.bin"):
            self.verify("full", require_languages=True)

    def test_profile_switch_full_to_slim_and_slim_to_full(self):
        # 完整转精简：必须移除 rerank-model、附加语言与瘦包排除项后才能通过 slim 校验
        self._populate_full()
        self.verify("full", require_languages=True)
        with self.assertRaisesRegex(SystemExit, "rerank-model"):
            self.verify("slim")
        for root in (self.stage, self.bundle):
            shutil.rmtree(root / "rerank-model")
            shutil.rmtree(root / "language-dictionaries")
            for excluded in resources.SLIM_EXCLUDED_ENGINE_FILES:
                (root / "EngineResources" / excluded).unlink()
        self.verify("slim")

        # 精简转完整：仅靠瘦包目录跑 full 校验必须拒绝
        with self.assertRaisesRegex(SystemExit, "模型缺失"):
            self.verify("full", require_languages=True)


if __name__ == "__main__":
    unittest.main()
