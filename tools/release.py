import glob
import hashlib
import os
import re
import shutil
import subprocess
import sys
import tarfile


def run_cmd(args, cwd=None):
    if not isinstance(args, (list, tuple)) or not args or not all(isinstance(a, str) and a for a in args):
        raise ValueError(f"Invalid command argument list: {args!r}")
    print(f"Running: {' '.join(args)}")
    result = subprocess.run(args, cwd=cwd, capture_output=True, text=True, shell=False)
    if result.returncode != 0:
        print(f"Error executing command: {result.stderr}")
        sys.exit(1)
    return result.stdout.strip()


def read_zon_version(zon_path):
    with open(zon_path, "r", encoding="utf-8") as f:
        zon_content = f.read()
    match = re.search(r'\.version\s*=\s*"([^"]+)"', zon_content)
    if not match:
        print(f"Error: could not extract .version from {zon_path}")
        sys.exit(1)
    return match.group(1)


def compute_sha256(filepath):
    sha256 = hashlib.sha256()
    with open(filepath, "rb") as f:
        while True:
            data = f.read(65536)
            if not data:
                break
            sha256.update(data)
    return sha256.hexdigest()


def main():
    zygos_dir = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
    print(f"ZYGOS Root Directory: {zygos_dir}")

    print("--- Running Test Suite ---")
    test_out = run_cmd(["zig", "build", "test", "--summary", "all"], cwd=zygos_dir)
    print(test_out)

    aot_test_out = run_cmd(["zig", "build", "aot-test", "--summary", "all"], cwd=zygos_dir)
    print(aot_test_out)

    print("All tests passed successfully!")

    version = read_zon_version(os.path.join(zygos_dir, "build.zig.zon"))
    tag_name = f"v{version}"
    print(f"Detected build.zig.zon version: {version}")

    print(f"--- Creating Git Tag {tag_name} ---")
    try:
        tags = run_cmd(["git", "tag"], cwd=zygos_dir)
        if tag_name in tags.split():
            print(f"Git tag {tag_name} already exists, skipping tag creation.")
        else:
            run_cmd(["git", "tag", "-a", tag_name, "-m", f"Release {tag_name}"], cwd=zygos_dir)
            print(f"Successfully created Git tag {tag_name}")
    except Exception as e:
        print(f"Warning: Git operations failed: {e}. If not in a git repo or no commits exist, you may create tags manually.")

    print("--- Packaging ZYGOS for release ---")
    package_name = f"zygos-{version}"
    dist_dir = os.path.join(zygos_dir, "dist")
    if os.path.exists(dist_dir):
        shutil.rmtree(dist_dir)
    os.makedirs(dist_dir)

    tar_path = os.path.join(dist_dir, f"{package_name}.tar.gz")

    license_files = sorted(
        os.path.basename(p) for p in glob.glob(os.path.join(zygos_dir, "LICENSE*")) if os.path.isfile(p)
    )
    paths_to_include = [
        "build.zig",
        "build.zig.zon",
        "build",
        "src",
        "tools",
        "c_api",
        "benchmarks",
        "README.md",
        "GOVERNANCE.md",
        "CONTRIBUTING.md",
        "CHANGELOG.md",
        "SECURITY.md",
        "VERSIONING.md",
        "PUBLISHING.md",
    ] + license_files

    seen = set()
    with tarfile.open(tar_path, "w:gz") as tar:
        for p in paths_to_include:
            if p in seen:
                continue
            seen.add(p)
            full_p = os.path.join(zygos_dir, p)
            if os.path.exists(full_p):
                arcname = os.path.join(package_name, p)
                tar.add(full_p, arcname=arcname)
                print(f"Added to archive: {p}")

    print(f"Release package generated successfully: {tar_path}")

    sha = compute_sha256(tar_path)
    print(f"Tarball SHA-256: {sha}")

    meta_path = os.path.join(dist_dir, "release_metadata.txt")
    with open(meta_path, "w", encoding="utf-8") as f:
        f.write(f"Version: {version}\n")
        f.write(f"SHA-256: {sha}\n")
        f.write(f"Tag: {tag_name}\n")

    print(f"Release metadata written to: {meta_path}")
    print("\nPackage publication ready!")


if __name__ == "__main__":
    main()
