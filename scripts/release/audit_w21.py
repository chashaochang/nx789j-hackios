"""Verify the selected W20/W21 changes against a pinned offline build comparison."""
import argparse
import json
from pathlib import Path
import subprocess
import tempfile

import audit_114g
import audit_kernel_overlays as k

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--source-root", type=Path, required=True, help="local v76 tree")
    args = ap.parse_args()
    profile = json.loads((HERE / "w21-review.json").read_text())
    with tempfile.TemporaryDirectory() as tmp:
        work = Path(tmp)
        k.replay(args.source_root, json.loads((HERE / "kernel-review.json").read_text()), work)
        _, recovered = audit_114g.sources(json.loads(audit_114g.PROFILE.read_text()), args.source_root)
        checked = {name: (work / name).read_bytes() for name in k.TARGETS}
        checked.update({p[len(k.PREFIX):]: data for p, data in recovered.items() if p.startswith(k.PREFIX)})
        for patch, paths in profile["steps"].items():
            delta = k.check(k.read(ROOT, patch), profile["patch_sha256"][patch], patch)
            for name in paths:
                if name not in checked:
                    source = k.read(ROOT, k.PREFIX + name)
                    (work / name).parent.mkdir(parents=True, exist_ok=True)
                    (work / name).write_bytes(source)
                if patch.endswith("w20d.patch"):
                    k.check((work / name).read_bytes(), profile["before_w20d"][name], name)
                k.apply(work, name, delta, zero_context=patch.endswith("w20d.patch"))
                checked[name] = (work / name).read_bytes()
        if set(checked) != set(profile["targets"]) or len(checked) != 30:
            raise ValueError("unexpected W20 source list")
        for name, data in checked.items():
            k.check(data, profile["targets"][name], name)
        w22 = "patches/xnu-12377/w22-gamemode.patch"
        w22_delta = k.read(ROOT, w22)
        w22_files = {"bsd/dev/hakios_dada_cpu.c", "bsd/dev/hakios_dada_gpu.c"}
        power = "patches/xnu-12377/w21-power.patch"
        delta = k.check(k.read(ROOT, power), profile["patch_sha256"][power], power)
        for name, pair in profile["power"].items():
            raw_cur = k.read(ROOT, k.PREFIX + name)
            if name in w22_files:
                (work / name).parent.mkdir(parents=True, exist_ok=True)
                (work / name).write_bytes(raw_cur)
                subprocess.run(["git", "apply", "--no-index", "--reverse", "--include=" + name, "-"],
                               input=w22_delta, cwd=work, check=True)
                k.check((work / name).read_bytes(), pair["current"], name)
                subprocess.run(["git", "apply", "--no-index", "--include=" + name, "-"],
                               input=w22_delta, cwd=work, check=True)
                k.check((work / name).read_bytes(), k.digest(raw_cur), name)
                subprocess.run(["git", "apply", "--no-index", "--reverse", "--include=" + name, "-"],
                               input=w22_delta, cwd=work, check=True)
                current = k.check((work / name).read_bytes(), pair["current"], name)
            else:
                current = k.check(raw_cur, pair["current"], name)
            (work / name).write_bytes(current)
            subprocess.run(["git", "apply", "--no-index", "--reverse", "--include=" + name, "-"],
                           input=delta, cwd=work, check=True)
            k.check((work / name).read_bytes(), pair["before"], name)
            k.apply(work, name, delta)
            k.check((work / name).read_bytes(), pair["current"], name)
        if len(profile["power"]) != 6:
            raise ValueError("incomplete W21 input set")
    print("W21: 30 of 33 differing files replayed, 3 excluded. Six power sources verified both ways.")


if __name__ == "__main__":
    main()
