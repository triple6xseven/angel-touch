#!/usr/bin/env python3
"""Generate the private EditorView adapter for the isolated activity fixture."""

import argparse
import hashlib
import os
from pathlib import Path
import re
import stat

ADAPTER = Path(__file__).resolve().parent
ROOT = ADAPTER.parents[2]
OUTPUT = Path("build", "ActivityFixture")
EDITOR = ROOT / "App" / "EditorView.swift"
TEMPLATE = ADAPTER / "Host.swift.inc"
DOCK = "        .activityDock(items: activityItems, scope: desk.workspaceEpoch, blocked: desk.busy != nil)\n"
BUSY = "        .overlay {\n            if let busy = desk.busy, desk.isProjectOpen { busyOverlay(busy) }"
INSET = "        .safeAreaInset(edge: .top, spacing: 0) {\n"
STACK = "            VStack(spacing: 0) {\n"
BATCH = """                if homeVisible {
                    HStack { Spacer(minLength: 0); batchStatus }.padding(.horizontal, 12)
                }
"""

# Only the two regions being removed are pinned to a7cb738. Fail on new
# controls in these regions so the owner can explicitly preserve their routes.
INSET_SHA = "21655687333e78056b3c390c38ec8edb6482f38e1317b171f832b5324bb61b2f"
STRIP_SHA = "4fc9c83eec2138e8d4af56ec23ec4b03b69f7ab53949abdeb7ed69238f41d561"


def require_once(source, anchor):
    if source.count(anchor) != 1:
        raise ValueError(f"Expected exactly one host anchor {anchor.strip()!r}")


def once(source, anchor, replacement):
    require_once(source, anchor)
    return source.replace(anchor, replacement, 1)


def region(source, start, end, expected, replacement):
    if source.count(start) != 1 or source.count(end) != 1:
        raise ValueError("Activity host boundaries have changed")
    left, right = source.index(start), source.index(end)
    if left >= right or hashlib.sha256(source[left:right].encode()).hexdigest() != expected:
        raise ValueError("Review updated host controls before replacing " + start.strip())
    return source[:left] + replacement + source[right:]


def mount(source):
    """Keep #54's original route and share its services across live windows."""
    retained = ""
    workspace = "    var editor: some View { EditorView() }\n"
    if "EditorWorkspaceServices" in source or "EditorWorkspaceScene" in source:
        for marker in ("final class EditorWorkspaceServices: ObservableObject {",
                       "struct EditorWorkspaceScene: View {", "if services.primaryScene == identifier {",
                       ".onAppear { services.claimScene(identifier) }",
                       ".onDisappear { services.releaseScene(identifier) }",
                       "EditorView(services: services)", "init(services: EditorWorkspaceServices)",
                       ".modifier(OptionalBatchLifecycle(controller: services.batch))\n" + INSET):
            require_once(source, marker)
        # Detach only the reviewed tile. All other inset content must still
        # match the original hash, including any newly introduced controls.
        source = once(source, INSET + STACK + BATCH, INSET + STACK)
        retained = INSET + STACK + BATCH + "            }\n        }\n"
        workspace = """    private lazy var services = EditorWorkspaceServices()
    var editor: some View { EditorWorkspaceScene(services: services) }
"""
    source = region(source, INSET, BUSY, INSET_SHA, retained + DOCK)
    return source + """
@MainActor
final class ActivityFixtureWorkspace: ObservableObject {
""" + workspace + "}\n"


def render(source, template):
    if (".activityDock(" in source or "ActivityFixtureWorkspace" in source or "--activity-live" in source
            or "--activity-live" in template or template.count("private var activityItems:") != 1):
        raise ValueError("Missing or duplicate activity integration")
    source = mount(source)
    source = once(source, "                scanStrip(compact: phoneLandscape)\n", "")
    source = region(source, "    @ViewBuilder private func scanStrip(compact: Bool) -> some View {\n",
                    "    private var brand: some View {\n", STRIP_SHA, template.rstrip() + "\n\n")
    token = "    private var scanToken: UUID?\n"
    source = once(source, token, token + "    fileprivate var activityScanID: UUID? { scanToken }\n")
    review = "    struct CropReview {\n"
    source = once(source, review, review + "        let activityID = UUID()\n")
    require_once(source, "let startupTest = ProcessInfo.processInfo.arguments")
    require_once(source, "await fastCrop.restore()")
    restored = re.search(r"^            await fastCrop\.restore\(\)\n\n?#if DEBUG\n", source, re.MULTILINE)
    if not restored:
        raise ValueError("Expected a Debug block immediately after fast crop restore")
    return source[:restored.end()] + """            if startupTest.contains("--activity-live") {
                desk.note = "Workspace update"
                fastCrop.issue = "Fast crop"
            }
""" + source[restored.end():]


def target(out):
    """Return a strictly relative output path before any directory is created."""
    path = Path(out)
    if path.is_absolute():
        path = path.relative_to(ROOT)
    child = path.relative_to(OUTPUT)
    if child.suffix != ".swift" or any(
        not re.fullmatch(r"[A-Za-z0-9_][A-Za-z0-9_.-]*", part) or part.endswith(".")
        for part in child.parts
    ):
        raise ValueError("Use a new Swift source strictly inside build/ActivityFixture")
    if os.path.lexists(ROOT / path):
        raise FileExistsError(f"Refusing to overwrite {path}")
    return path


def create(out, source):
    path = target(out)
    data = source.encode("utf-8")
    if os.name == "nt":
        # On Windows, reject every reparse point, including directory junctions.
        parent = ROOT
        for part in path.parts[:-1]:
            parent /= part
            parent.mkdir(exist_ok=True)
            info = parent.lstat()
            if not stat.S_ISDIR(info.st_mode) or info.st_file_attributes & stat.FILE_ATTRIBUTE_REPARSE_POINT:
                raise ValueError("Expected ordinary fixture directories")
        with (parent / path.name).open("xb") as stream:
            stream.write(data)
        return

    # Pin each parent through openat. Never open an existing output, even
    # when a symlink is swapped in after argument validation.
    flags = os.O_DIRECTORY | os.O_RDONLY | os.O_NOFOLLOW
    directory = os.open(ROOT, flags)
    try:
        for part in path.parts[:-1]:
            try:
                os.mkdir(part, 0o700, dir_fd=directory)
            except FileExistsError:
                pass
            child = os.open(part, flags, dir_fd=directory)
            os.close(directory)
            directory = child
        fd = os.open(path.name, os.O_CREAT | os.O_EXCL | os.O_WRONLY | os.O_NOFOLLOW,
                     0o600, dir_fd=directory)
        with os.fdopen(fd, "wb") as stream:
            stream.write(data)
    finally:
        os.close(directory)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--out", required=True, type=Path)
    args = parser.parse_args()
    try:
        if Path.cwd().resolve() != ROOT:
            raise ValueError("Run from the repository root")
        source = render(EDITOR.read_text(encoding="utf-8"), TEMPLATE.read_text(encoding="utf-8"))
        create(args.out, source)
    except (OSError, ValueError) as error:
        parser.error(str(error))


if __name__ == "__main__":
    main()
