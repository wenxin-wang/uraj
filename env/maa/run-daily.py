"""Persist the completed Depot callback emitted by maa-cli."""

import datetime
import json
import os
import re
import subprocess
import sys
import tempfile
from pathlib import Path


def depot_items(output):
    """Extract a final snapshot, never an intermediate page of recognition."""
    decoder = json.JSONDecoder()
    items = None
    for match in re.finditer(r"\bDepot: (\{)", output):
        message, _ = decoder.raw_decode(output[match.start(1) :])
        if (
            message.get("taskchain") != "Depot"
            or message.get("what") != "DepotInfo"
        ):
            continue
        details = message["details"]
        if details.get("done") is not True:
            continue
        data = json.loads(details["data"])
        if not isinstance(data, dict) or not data:
            raise ValueError("Empty or invalid Depot inventory")
        if any(
            not re.fullmatch(r"[A-Za-z0-9_]+", item_id)
            or type(count) is not int
            or count < 0
            for item_id, count in data.items()
        ):
            raise ValueError("Invalid Depot item ID or quantity")
        items = data
    # MaaCore may emit done=true even when basic-item recognition failed.
    if items is None or not re.search(r"\bDepot Completed\b", output):
        raise ValueError("No successfully completed Depot snapshot")
    return items


def save_snapshot(destination, items):
    """Replace the latest snapshot atomically in its persistent directory."""
    destination.parent.mkdir(parents=True, exist_ok=True)
    snapshot = {
        "updated_at": datetime.datetime.now(datetime.timezone.utc).isoformat(),
        "items": items,
    }
    temporary = None
    try:
        with tempfile.NamedTemporaryFile(
            mode="w",
            encoding="utf-8",
            dir=destination.parent,
            prefix=".depot-",
            delete=False,
        ) as stream:
            temporary = Path(stream.name)
            json.dump(snapshot, stream, ensure_ascii=False, indent=2)
            stream.write("\n")
            stream.flush()
            os.fsync(stream.fileno())
        os.replace(temporary, destination)
    finally:
        if temporary is not None:
            temporary.unlink(missing_ok=True)


def main():
    destination = Path(sys.argv[1])
    # maa-cli appends callbacks to --log-file and prints a separate summary.
    # A fresh file keeps earlier runs out of the parser, even after a retry.
    now = datetime.datetime.now()
    directory = destination.parent / "debug" / now.strftime("%Y/%m/%d")
    directory.mkdir(parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(
        mode="r",
        encoding="utf-8",
        dir=directory,
        prefix=now.strftime("%H-%M-%S-"),
        suffix=".log",
        delete=False,
    ) as output:
        print(f"MAA log: {output.name}", flush=True)
        process = subprocess.run(
            [*sys.argv[2:], f"--log-file={output.name}"],
            env={**os.environ, "NO_COLOR": "1"},
            check=False,
        )
        if process.returncode:
            return process.returncode if process.returncode > 0 else 1
        try:
            save_snapshot(destination, depot_items(output.read()))
        except (ValueError, KeyError, TypeError, OSError) as error:
            print(f"Depot snapshot not updated: {error}", file=sys.stderr)
            return 1
    print(f"Depot snapshot updated: {destination}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
