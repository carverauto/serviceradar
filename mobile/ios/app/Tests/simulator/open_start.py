"""Throwaway: runs the unchanged or the changed preparation."""

from pathlib import Path
import runpy

import experiment as e

e.note("prepare")
name = "open_unchanged.py" if e.KIND == "unchanged" else "open_installation.py"
runpy.run_path(str(Path(__file__).with_name(name)), run_name="__main__")
e.note("tests may start")
