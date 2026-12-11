"""Compare one family's raw results and runner with their copies in a sealed ZIP."""

import argparse
import hashlib
import json
import lzma
import sys
import zlib
from pathlib import Path, PurePosixPath
from zipfile import BadZipFile, ZipFile


def relative(value):
    path = PurePosixPath(value)
    if path.is_absolute() or ".." in path.parts or path.as_posix() != value or value == ".":
        raise ValueError(f"expected a relative file path, got {value!r}")
    return path


def digest(stream):
    return hashlib.file_digest(stream, "sha256").hexdigest()


def unique_keys(pairs):
    fields = dict(pairs)
    if len(fields) != len(pairs):
        raise ValueError("duplicate JSON field")
    return fields


def verify(archive, root, family, runner, work, results):
    prefix = relative(root)
    directory = work.resolve(strict=True)
    with ZipFile(archive) as packet:
        members = set(packet.namelist())
        if len(members) != len(packet.infolist()):
            raise ValueError("duplicate ZIP member")
        if len(relative(family).parts) != 1:
            raise ValueError("expected one family name")
        attestation = prefix / "checks" / f"final-{family}" / "run-attestation.json"
        record = json.loads(packet.read(str(attestation)), object_pairs_hook=unique_keys)
        if (record["family"] != family or type(record["exit"]) is not int
                or record["exit"] != 0 or record["scriptPath"] != runner):
            raise ValueError("unexpected family, exit status or runner")
        with packet.open(str(prefix / relative(runner))) as script:
            runner_hash = digest(script)
        if (runner_hash != record["bootstrapSha256AtLaunch"]
                or runner_hash != record["bootstrapSha256AfterExit"]):
            raise ValueError("packaged runner differs from the recorded runner")
        mapping = record["workDirectoryReceiptMap"]
        if not set(results) <= mapping.keys():
            raise ValueError("attestation omits an expected result")
        if len(set(mapping.values())) != len(mapping):
            raise ValueError("two raw results map to the same ZIP member")
        for source, destination in mapping.items():
            original = (directory / relative(source)).resolve(strict=True)
            if not original.is_relative_to(directory) or not original.is_file():
                raise ValueError(f"invalid work file {source!r}")
            if source in results and original.stat().st_size == 0:
                raise ValueError(f"empty expected result {source!r}")
            with original.open("rb") as raw, packet.open(str(prefix / relative(destination))) as copy:
                if digest(raw) != digest(copy):
                    raise ValueError(f"receipt differs from work file {source!r}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("archive", type=Path)
    parser.add_argument("--root", required=True, help="top directory inside the ZIP")
    parser.add_argument("--family", required=True)
    parser.add_argument("--runner", required=True, help="runner path relative to the packet root")
    parser.add_argument("--work", type=Path, required=True, help="retained run directory")
    parser.add_argument("--result", action="append", required=True, help="expected nonempty raw result")
    args = parser.parse_args()
    if not hasattr(hashlib, "file_digest"):
        sys.exit("Use Python 3.11 or later to verify receipts.")
    try:
        verify(args.archive, args.root, args.family, args.runner, args.work, args.result)
    except (BadZipFile, OSError, ValueError, KeyError, TypeError, AttributeError, RuntimeError, EOFError, zlib.error, lzma.LZMAError) as error:
        parser.exit(1, f"Receipt check failed: {error}\n")
    print(f"Verified {args.family} runner and mapped work files")


if __name__ == "__main__":
    main()
