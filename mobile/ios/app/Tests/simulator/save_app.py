"""Saves the simulator app in a directory: save_app.py <files of the app...> <directory>"""

import os
from pathlib import Path
import shutil
import sys

*files, directory = sys.argv[1:]
out = Path(directory)
out.mkdir(parents=True, exist_ok=True)
places = [Path(file) for file in files]
places += [Path(file).resolve().parent for file in files] + [Path.cwd()]
found = {}
for place in places:
    print("looking in", place)
    walk = [(str(place.parent), [place.name], [])] if place.suffix in (".app", ".ipa") else os.walk(place, followlinks=True)
    for folder, folders, names in walk:
        for name in [*folders, *names]:
            if name.endswith((".app", ".ipa")):
                found.setdefault(name, Path(folder) / name)
        folders[:] = [name for name in folders if not name.endswith(".app")]
print("found", found)
for name, path in found.items():
    # An archive keeps the permissions, which the upload of a folder loses.
    if path.is_dir():
        shutil.make_archive(str(out / name), "tar", path.resolve().parent, path.resolve().name)
    else:
        shutil.copy(path, out / name)
saved = [path.name for path in out.iterdir()]
print("saved", saved)
if not saved:
    sys.exit("no app was saved")
