import json
from pathlib import Path
import tempfile
import unittest
import uuid

from verify_upgrade_fixtures import capture, verify, qualification_receipt


class UpgradeFixtureTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name) / self.uid()
        self.root.mkdir()
        self.support = self.root / "Library" / "Application Support"
        self.docs = self.support / "ZXCWorkspace"
        self.docs.mkdir(parents=True)
        self.photo = self.fixture("image")
        self.movie = self.fixture("video")
        self.before = capture(self.root)

    @staticmethod
    def uid():
        return str(uuid.uuid4()).upper()

    def fixture(self, kind, clips=3):
        project_id, asset = self.uid(), self.uid()
        name = "source.png" if kind == "image" else "source.mov"
        original = self.support / "ZXC-Media" / asset / "original" / name
        original.parent.mkdir(parents=True)
        original.write_bytes((kind + " sample bytes").encode())
        doc = self.docs / ("draft-" + project_id + ".json")
        doc.write_text(json.dumps({"assets": [{"id": asset, "kind": kind, "filename": name}],
                                  "clips": [{"id": self.uid(), "assetID": asset} for _ in range(clips)]}))
        return doc, original

    def native_log(self, fresh_id):
        return "\n".join(["testNativeInPlaceUpgradeOldProjectsAndFreshImport passed",
                          *["ANGEL_UPGRADE_OPENED|" + d["projectID"] + "|" + d["kind"] for d in self.before["drafts"]],
                          "ANGEL_UPGRADE_FRESH_IMPORT|" + fresh_id])

    def test_receipt_requires_actual_opened_ids_and_distinct_saved_video(self):
        fresh, _ = self.fixture("video", clips=1)
        fresh_id = fresh.stem.removeprefix("draft-")
        log = self.native_log(fresh_id)
        self.assertTrue(qualification_receipt(self.root, self.before, log)["ok"])
        with self.assertRaisesRegex(ValueError, "do not match baseline"):
            qualification_receipt(self.root, self.before, log.replace(self.before["drafts"][0]["projectID"], self.uid()))
        with self.assertRaisesRegex(ValueError, "did not pass"):
            qualification_receipt(self.root, self.before, log.replace("passed", "failed"))
        with self.assertRaisesRegex(ValueError, "distinct fresh import"):
            qualification_receipt(self.root, self.before, self.native_log(self.before["drafts"][0]["projectID"]))
        fresh.unlink()
        with self.assertRaisesRegex(ValueError, "Missing or empty fixture"):
            qualification_receipt(self.root, self.before, log)

    def test_exact_persisted_bytes_and_extra_fresh_import(self):
        self.fixture("image")  # an additional fresh picker import is allowed
        self.assertTrue(verify(self.root, self.before)["ok"])

    def test_same_size_original_mutation_rejected(self):
        original = self.movie[1]
        original.write_bytes(b"!" + original.read_bytes()[1:])
        with self.assertRaisesRegex(ValueError, "Old draft/source changed"):
            verify(self.root, self.before)

    def test_document_rewrite_rejected_on_read_only_open(self):
        with self.photo[0].open("a") as writer:
            writer.write("\n")
        with self.assertRaisesRegex(ValueError, "Old draft/source changed"):
            verify(self.root, self.before)

    def test_recreated_container_rejected_even_with_same_bytes(self):
        target = self.root.with_name(self.uid())
        self.root.rename(target)
        with self.assertRaisesRegex(ValueError, "container changed"):
            verify(target, self.before)

    def test_missing_original_is_not_a_usable_old_draft(self):
        self.movie[1].unlink()
        with self.assertRaisesRegex(ValueError, "Missing or empty fixture"):
            verify(self.root, self.before)

    def test_path_escape_in_draft_is_rejected(self):
        doc = self.photo[0]
        data = json.loads(doc.read_text())
        data["assets"][0]["filename"] = "../../outside.png"
        doc.write_text(json.dumps(data))
        with self.assertRaisesRegex(ValueError, "Invalid source basename"):
            verify(self.root, self.before)

    def test_symlink_original_rejected_even_if_bytes_match(self):
        original = self.movie[1]
        target = self.root / "other.mov"
        target.write_bytes(original.read_bytes())
        original.unlink()
        original.symlink_to(target)
        with self.assertRaisesRegex(ValueError, "Symlink"):
            verify(self.root, self.before)


if __name__ == "__main__":
    unittest.main()
