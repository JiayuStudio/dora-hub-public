"""Shared storage for the public application and its subprocesses."""
import os
from pathlib import Path

LIBRARY = Path(os.environ.get("DORA_PUBLIC_LIBRARY") or
               Path.home() / "Library/Application Support/Dora Hub Public")


def selected_tool(library, name):
    """A machine may provide a runtime only after its owner selects it."""
    marker = library / "local-tools" / (name + ".path")
    try:
        if marker.is_symlink() or not marker.is_file():
            return None
        tool = Path(marker.read_text(encoding="utf-8").strip())
        if tool.is_absolute() and tool.name == name and tool.is_file() and os.access(tool, os.X_OK):
            return tool
    except OSError:
        pass
    return None
