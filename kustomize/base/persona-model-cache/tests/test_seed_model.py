"""seed()가 어떤 모델을 받고 거부하는지 검사한다. 가짜 hub와 임시 폴더만 쓰고 네트워크는 쓰지 않는다.

실행: python3 -B -m unittest discover -s kustomize/base/persona-model-cache/tests -v
(-B는 Kustomize 폴더에 __pycache__를 남기지 않기 위해서다.)
"""

from __future__ import annotations

import hashlib
import sys
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

import seed_model  # noqa: E402  (위에서 경로를 더한 뒤에만 찾을 수 있다)

MODEL_ID = "example/model"
REVISION = "1" * 40
# generation_config.json이 없는 최소 모델이다.
MINIMAL_MODEL = {
    "config.json": b"{}",
    "tokenizer.json": b"{}",
    "tokenizer_config.json": b"{}",
    "model.safetensors": b"weights",
}


class FakeHub:
    """upstream 파일 목록을 알려 주고 다운로드를 흉내 낸다. corrupt에 적은 파일은 같은 크기의 다른 내용으로 준다."""

    def __init__(self, files: dict[str, bytes], corrupt: str | None = None) -> None:
        self.files = files
        self.corrupt = corrupt
        self.download_count = 0

    def model_info(self, model_id: str, revision: str, files_metadata: bool) -> SimpleNamespace:
        siblings = []
        for name, content in self.files.items():
            is_weight = name.endswith(".safetensors")
            siblings.append(
                SimpleNamespace(
                    rfilename=name,
                    size=len(content),
                    lfs=SimpleNamespace(sha256=hashlib.sha256(content).hexdigest()) if is_weight else None,
                    blob_id=hashlib.sha1(b"blob %d\0" % len(content) + content).hexdigest(),
                )
            )
        return SimpleNamespace(sha=revision, siblings=siblings)

    def download(self, repo_id: str, revision: str, local_dir: str) -> None:
        self.download_count += 1
        for name, content in self.files.items():
            body = b"x" * len(content) if name == self.corrupt else content
            (Path(local_dir) / name).write_bytes(body)


class SeedModelTest(unittest.TestCase):
    def setUp(self) -> None:
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.target = Path(temporary.name)
        self.final = self.target / MODEL_ID / REVISION

    def seed(self, hub: FakeHub) -> dict[str, object]:
        return seed_model.seed(MODEL_ID, REVISION, self.target, hub, hub.download)

    def test_model_without_generation_config_is_seeded(self) -> None:
        report = self.seed(FakeHub(MINIMAL_MODEL))

        self.assertEqual(report["result"], "seeded")
        self.assertEqual((self.final / "model.safetensors").read_bytes(), b"weights")
        self.assertTrue((self.final / seed_model.MARKER_NAME).is_file())

    def test_missing_required_file_is_rejected_before_download(self) -> None:
        for missing in MINIMAL_MODEL:
            with self.subTest(missing=missing):
                hub = FakeHub({name: body for name, body in MINIMAL_MODEL.items() if name != missing})

                with self.assertRaisesRegex(seed_model.SeedError, missing):
                    self.seed(hub)

                self.assertEqual(hub.download_count, 0)

    def test_corrupt_file_never_becomes_a_completed_model(self) -> None:
        # 선택 파일도 upstream에 있으면 필수 파일과 똑같이 대조해야 한다.
        files = {**MINIMAL_MODEL, "generation_config.json": b"{}"}
        for corrupt in ("model.safetensors", "generation_config.json"):
            with self.subTest(corrupt=corrupt):
                with self.assertRaisesRegex(seed_model.SeedError, corrupt):
                    self.seed(FakeHub(files, corrupt=corrupt))

                self.assertFalse(self.final.exists())

    def test_existing_model_is_verified_without_download_or_overwrite(self) -> None:
        self.seed(FakeHub(MINIMAL_MODEL))
        hub = FakeHub(MINIMAL_MODEL)

        self.assertEqual(self.seed(hub)["result"], "already_seeded")

        (self.final / "model.safetensors").write_bytes(b"damaged")
        with self.assertRaises(seed_model.SeedError):
            self.seed(hub)
        self.assertEqual((self.final / "model.safetensors").read_bytes(), b"damaged")
        self.assertEqual(hub.download_count, 0)


if __name__ == "__main__":
    unittest.main()
