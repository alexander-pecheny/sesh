"""Fetches the tree-sitter grammars in Grammars/grammars.tsv at their pinned tags and makes
Grammars/ a Swift package of them: one C target per grammar, and a Swift target that names each
language and carries its highlight queries (ADR 0027).

The generated parsers come to about 100 MB, so they are fetched, checked against
Grammars/grammars.sha256 and cached in ~/.cache/sesh/grammars rather than committed.
"""

import hashlib
import io
import shutil
import sys
import tarfile
import urllib.request
from pathlib import Path

root = Path(__file__).resolve().parent.parent / "Grammars"
cache = Path.home() / ".cache" / "sesh" / "grammars"
pins_file = root / "grammars.sha256"


def rows():
    for line in (root / "grammars.tsv").read_text().splitlines():
        if line and not line.startswith("#"):
            yield line.split("\t")


def archive(repo, tag, pins):
    """The repository at `tag`, checked against its pinned hash, from the cache when it is there."""
    key = f"{repo}@{tag}"
    file = cache / (key.replace("/", "_") + ".tar.gz")
    if not file.exists():
        cache.mkdir(parents=True, exist_ok=True)
        url = f"https://github.com/{repo}/archive/refs/tags/{tag}.tar.gz"
        with urllib.request.urlopen(url) as response:
            file.write_bytes(response.read())
    data = file.read_bytes()
    digest = hashlib.sha256(data).hexdigest()
    if key not in pins:
        sys.exit(f"no hash pinned for {key}; it is {digest}")
    if pins[key] != digest:
        sys.exit(f"{key} does not match its pinned hash")
    tar = tarfile.open(fileobj=io.BytesIO(data))
    prefix = tar.getnames()[0].split("/")[0]
    return tar, prefix


def read(tar, prefix, path):
    return tar.extractfile(f"{prefix}/{path}").read().decode()


def extract(tar, prefix, inside, target):
    """Copies the members under `inside` to `target`, keeping their layout."""
    start = f"{prefix}/{inside}/"
    for member in tar.getmembers():
        if member.isfile() and member.name.startswith(start):
            out = target / member.name[len(start):]
            out.parent.mkdir(parents=True, exist_ok=True)
            out.write_bytes(tar.extractfile(member).read())


def main():
    made = root / "Package.swift"
    inputs = [root / "grammars.tsv", pins_file, Path(__file__)]
    if made.exists() and all(made.stat().st_mtime >= i.stat().st_mtime for i in inputs):
        return
    pins = dict(line.split() for line in pins_file.read_text().splitlines() if line and not line.startswith("#"))
    grammars = list(rows())
    for generated in ["Parsers", "Sources", "Package.swift"]:
        path = root / generated
        if path.is_dir():
            shutil.rmtree(path)
        elif path.exists():
            path.unlink()
    queries = root / "Sources" / "Grammars" / "Queries"
    queries.mkdir(parents=True)
    opened = {}
    for name, repo, tag, folder, _ in grammars:
        opened[name] = archive(repo, tag, pins)
    for name, repo, tag, folder, highlights in grammars:
        tar, prefix = opened[name]
        base = "" if folder == "." else folder + "/"
        target = root / "Parsers" / name
        extract(tar, prefix, base + "src", target / "src")
        # Some scanners include "../../common/scanner.h" from beside the repository's folders.
        if any(m.startswith(f"{prefix}/common/") for m in tar.getnames()):
            extract(tar, prefix, "common", root / "Parsers" / "common")
        (target / "include").mkdir()
        (target / "include" / f"tree_sitter_{name}.h").write_text(
            f"typedef struct TSLanguage TSLanguage;\nconst TSLanguage *tree_sitter_{name}(void);\n")
        parts = []
        for spec in highlights.split():
            if spec.startswith("@"):
                other, _, path = spec[1:].partition(":")
                other_tar, other_prefix = opened[other]
                row = next(r for r in grammars if r[0] == other)
                parts.append(read(other_tar, other_prefix, path or row[4].split()[-1]))
            else:
                parts.append(read(tar, prefix, spec))
        (queries / f"{name}.scm").write_text("\n".join(parts))
    targets = []
    for name, *_ in grammars:
        scanner = (root / "Parsers" / name / "src" / "scanner.c").exists()
        sources = '["src/parser.c"' + (', "src/scanner.c"' if scanner else "") + "]"
        targets.append(f'        .target(name: "TreeSitter_{name}", path: "Parsers/{name}", sources: {sources},\n'
                       f'                cSettings: [.headerSearchPath("src"), .unsafeFlags(["-w"])]),')
    names = ", ".join(f'"TreeSitter_{name}"' for name, *_ in grammars)
    (root / "Package.swift").write_text(f"""// swift-tools-version:5.9
// Written by scripts/grammars.py.
import PackageDescription

let package = Package(
    name: "Grammars",
    platforms: [.macOS(.v14)],
    products: [.library(name: "Grammars", targets: ["Grammars"])],
    targets: [
{chr(10).join(targets)}
        .target(name: "Grammars", dependencies: [{names}], resources: [.copy("Queries")]),
    ]
)
""")
    imports = "\n".join(f"import TreeSitter_{name}" for name, *_ in grammars)
    entries = "\n".join(f'        "{name}": tree_sitter_{name}(),' for name, *_ in grammars)
    (root / "Sources" / "Grammars" / "Grammars.swift").write_text(f"""// Written by scripts/grammars.py.
import Foundation
{imports}

public enum Grammars {{
    /// Each language by name, as a tree-sitter language.
    public static let languages: [String: OpaquePointer?] = [
{entries}
    ]

    /// The highlight queries of a language.
    public static func highlights(_ name: String) -> Data? {{
        Bundle.module.url(forResource: name, withExtension: "scm", subdirectory: "Queries").flatMap {{ try? Data(contentsOf: $0) }}
    }}
}}
""")
    print(f"{len(grammars)} grammars in {root}")


if __name__ == "__main__":
    main()
