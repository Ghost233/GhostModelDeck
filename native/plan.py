import argparse, json, sys, tempfile, subprocess
from pathlib import Path
engine = Path(sys.argv[1])
sys.path.insert(0, str(engine))
from install import gguf
from server import serve_options
def plan(req):
    parser = argparse.ArgumentParser(allow_abbrev=False)
    serve_options.add_serve_arguments(parser)
    args = parser.parse_args(req["args"])
    with tempfile.TemporaryDirectory(prefix="gmd-plan-") as tmp:
        root = Path(tmp)
        draft = Path(req["draft"])
        (root / "draft").symlink_to(draft)
        targets = [Path(p) for p in req["files"]]
        target = root / "target"
        target.mkdir()
        for file in targets:
            (target / file.name).symlink_to(file)
        projector = req.get("projector")
        if req["format"] == "GGUF":
            vision = "gguf" if projector else "none"
            source = "gguf"
            if projector:
                (root / "vision").mkdir()
                (root / "vision/mmproj.gguf").symlink_to(projector)
            cfg = gguf.model_config(gguf.Metadata(targets[0]), gguf.Metadata(Path(projector), tensors=True) if projector else None)
        else:
            source = "mlx-affine"
            vision = "safetensors" if req["vision"] else "none"
            cfg = json.loads((targets[0].parent / "config.json").read_text())
            if req["vision"]: (root / "vision").symlink_to(target)
        (root / "config.json").write_text(json.dumps(cfg))
        (root / "model.json").write_text(json.dumps(dict(version=1,model="local/preview",target_format=source,vision_format=vision)))
        cmd = [sys.argv[2], sys.argv[3], tmp, *serve_options.engine_argv(args)]
        return subprocess.run(cmd,timeout=12).returncode
try:
    sys.exit(plan(json.load(sys.stdin)))
except Exception as exc:
    print(str(exc),file=sys.stderr)
    sys.exit(1)
