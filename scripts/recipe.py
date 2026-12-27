"""Build one pinned Apple Silicon CEF SDK, with or without size optimization."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys
from urllib.request import urlopen

VERSION = (Path(__file__).resolve().parents[1] / "CEF_VERSION").read_text().strip()
COMMIT = "89004482e7003e635a6178275ac8c294c1512103"
CHROMIUM = "158.0.8127.108"
PINS = dict(cef_commit=COMMIT, chromium=CHROMIUM,
            chromium_commit="5ff9b21a37fbc784561076fb23670ae4694bb605",
            depot_tools="132599ebbd8d22d1b1bd5ea703a6d3bc493edd71",
            automate_sha256="94d3ddd1e0d35482132f45dc101a593c9371b6eb2d8ff4af6cfe2734d2e48c6a")
OUT = Path("out/Release_GN_arm64")
FRAMEWORK = "Chromium Embedded Framework"
VARIANTS = ("baseline", "size")


def digest(path):
    with path.open("rb") as src:
        return hashlib.file_digest(src, "sha256").hexdigest()


def defines(variant):
    if variant not in VARIANTS:
        raise ValueError("Unknown variant")
    return ("is_official_build=true is_component_build=false use_sized_deallocation=true "
            "sample_profile_is_accurate=false optimize_for_size=" + str(variant == "size").lower())


def verify_args(path, variant):
    args = dict(re.findall(r"^\s*(\w+)\s*=\s*(\S+)", path.read_text(), re.M))
    expected = dict(pair.split("=") for pair in defines(variant).split())
    expected.update(is_debug="false", target_cpu='"arm64"')
    for key, value in expected.items():
        if args.get(key) != value:
            raise ValueError(f"Expected {key}={value} in {path}")
    if args.get("proprietary_codecs") == "true" or args.get("ffmpeg_branding") == '"Chrome"':
        raise ValueError("Unexpected proprietary codecs")


def verify_revisions(work):
    src = work / "chromium/src"
    for path, key in ((src, "chromium_commit"), (src / "cef", "cef_commit"),
                      (work / "depot_tools", "depot_tools")):
        revision = subprocess.check_output(["git", "-C", path, "rev-parse", "HEAD"], text=True)
        if revision.strip() != PINS[key]:
            raise ValueError(f"Unexpected revision for {key}")
    if not re.search(r"""['"]checkout_pgo_profiles['"]\s*:\s*True\b""", (src.parent / ".gclient").read_text()):
        raise ValueError("PGO profile checkout disabled")


def fetch(work, variant):
    script = work / "automate-git.py"
    with urlopen(f"https://raw.githubusercontent.com/chromiumembedded/cef/{COMMIT}/tools/automate/automate-git.py",
                 timeout=90) as response:
        script.write_bytes(response.read())
    if digest(script) != PINS["automate_sha256"]:
        raise ValueError("Unexpected CEF checkout script")
    subprocess.run([sys.executable, script, f"--download-dir={work}", "--branch=" + CHROMIUM.split(".")[2],
                    f"--checkout={COMMIT}", f"--chromium-checkout=refs/tags/{CHROMIUM}",
                    "--no-chromium-history", "--arm64-build", "--with-pgo-profiles", "--no-debug-build",
                    "--no-build", "--no-distrib"], cwd=work, check=True)
    verify_revisions(work)
    env = dict(os.environ, GN_DEFINES=defines(variant) + " symbol_level=0 treat_warnings_as_errors=false",
               GN_OUT_CONFIGS=OUT.name, CEF_ENABLE_ARM64="1", DEPOT_TOOLS_UPDATE="0")
    subprocess.run([sys.executable, "tools/gclient_hook.py"], cwd=work / "chromium/src/cef", env=env, check=True)


def package(sdk, args, variant, destination):
    verify_args(args, variant)
    binary = sdk / "Release" / (FRAMEWORK + ".framework") / FRAMEWORK
    (sdk / "args.gn").write_bytes(args.read_bytes())
    manifest = dict(PINS, variant=variant, gn_defines=defines(variant),
                    framework_sha256=digest(binary), revision=os.getenv("GITHUB_SHA"))
    (sdk / "tsubame-build.json").write_text(json.dumps(manifest, indent=2) + "\n")
    destination.mkdir(parents=True, exist_ok=True)
    archive = destination / f"cef-{VERSION.split('+')[0]}-macosarm64-{variant}.tar.gz"
    subprocess.run(["tar", "-czf", archive, "-C", sdk, "."], check=True,
                   env=dict(os.environ, COPYFILE_DISABLE="1"))
    checksum = f"{digest(archive)}  {archive.name}\n"
    (destination / (archive.name + ".sha256")).write_text(checksum)
    (destination / "args.gn").write_bytes(args.read_bytes())
    print(checksum)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("stage", choices=("config", "fetch", "verify", "distrib"))
    parser.add_argument("work", nargs="?", type=Path)
    parser.add_argument("variant", choices=VARIANTS)
    parser.add_argument("destination", nargs="?", type=Path)
    args = parser.parse_args()
    if not VERSION.endswith(f"+g{COMMIT[:7]}+chromium-{CHROMIUM}"):
        raise ValueError("CEF_VERSION and source pins disagree")
    if args.stage == "config":
        print(VERSION, defines(args.variant))
        return
    if not args.work or not args.work.is_absolute():
        parser.error("Expected an absolute checkout path")
    work = args.work
    src = work / "chromium/src"
    if args.stage == "fetch":
        fetch(work, args.variant)
    else:
        verify_revisions(work)
    gn = src / OUT / "args.gn"
    verify_args(gn, args.variant)
    if args.stage == "distrib":
        out = work / "distrib"
        subprocess.run([sys.executable, "make_distrib.py", f"--output-dir={out}", "--ninja-build",
                        "--arm64-build", "--minimal", "--no-symbols", "--no-docs", "--no-archive"],
                       cwd=src / "cef/tools", check=True)
        package(out / f"cef_binary_{VERSION}_macosarm64_minimal", gn, args.variant, args.destination)


if __name__ == "__main__":
    main()
