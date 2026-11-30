#!/usr/bin/env python3
"""Overlay a host directory tree into an ext4 image with debugfs.

The base rootfs image is kept intact (including ownership of the Debian
tree); only the files in SOURCE are written.  Ownership and modes are set
explicitly because the build runs as a normal user:

  * --uid/--gid set the default owner of the source tree.
  * --override PREFIX:UID:GID overrides the owner for a path relative to
    the target root (for example lib:0:0 under /opt/rkllm-web).

debugfs writes into an existing image without requiring root.  Duplicate
mkdir commands are harmless and are tolerated.
"""
import argparse
import os
import stat
import subprocess
import sys
import tempfile


def parse_override(value: str):
    parts = value.split(":")
    if len(parts) != 3:
        raise argparse.ArgumentTypeError("expected PREFIX:UID:GID")
    prefix, uid, gid = parts
    return prefix.strip("/"), int(uid), int(gid)


def owner_for(rel: str, default_uid: int, default_gid: int, overrides):
    for prefix, uid, gid in overrides:
        if rel == prefix or rel.startswith(prefix + "/"):
            return uid, gid
    return default_uid, default_gid


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--image", required=True)
    parser.add_argument("--source", required=True)
    parser.add_argument("--target", required=True)
    parser.add_argument("--uid", type=int, default=0)
    parser.add_argument("--gid", type=int, default=0)
    parser.add_argument("--override", action="append", type=parse_override,
                        default=[])
    parser.add_argument("--log")
    args = parser.parse_args()

    source = os.path.abspath(args.source)
    target = "/" + args.target.strip("/")
    if not os.path.isdir(source):
        print(f"rootfs-overlay: source missing: {source}", file=sys.stderr)
        return 1

    commands = []

    # Create the target path's ancestors.  They already exist in the base
    # image; the duplicate mkdir errors are harmless.  Do not change the
    # metadata of ancestors, only of the target root and below.
    cur = ""
    for part in target.strip("/").split("/"):
        cur += "/" + part
        commands.append(f"mkdir {cur}")

    for root, dirs, files in os.walk(source):
        rel_dir = os.path.relpath(root, source)
        rel_dir = "" if rel_dir == "." else rel_dir.replace(os.sep, "/")
        target_dir = target + ("" if not rel_dir else "/" + rel_dir)
        st = os.stat(root, follow_symlinks=False)
        uid, gid = owner_for(rel_dir, args.uid, args.gid, args.override)
        commands.append(f"mkdir {target_dir}")
        # sif mode expects the full inode mode, including the file-type
        # bits (040xxx for directories, 0100xxx for regular files).
        commands.append(f"sif {target_dir} mode 0{st.st_mode:o}")
        commands.append(f"sif {target_dir} uid {uid}")
        commands.append(f"sif {target_dir} gid {gid}")

        # os.walk lists symlinks-to-directories in dirs; handle them as
        # links and do not recurse into them.
        dirs[:] = sorted(dirs)
        for name in list(dirs):
            path = os.path.join(root, name)
            if not os.path.islink(path):
                continue
            dirs.remove(name)
            rel = f"{rel_dir}/{name}" if rel_dir else name
            tpath = f"{target_dir}/{name}"
            link = os.readlink(path)
            uid, gid = owner_for(rel, args.uid, args.gid, args.override)
            # debugfs symlink syntax is: symlink <link_name> <target>.
            commands.append(f"symlink {tpath} {link}")
            commands.append(f"sif {tpath} uid {uid}")
            commands.append(f"sif {tpath} gid {gid}")

        for name in sorted(files):
            path = os.path.join(root, name)
            rel = f"{rel_dir}/{name}" if rel_dir else name
            tpath = f"{target_dir}/{name}"
            uid, gid = owner_for(rel, args.uid, args.gid, args.override)
            if os.path.islink(path):
                link = os.readlink(path)
                commands.append(f"symlink {tpath} {link}")
            else:
                st_file = os.stat(path, follow_symlinks=False)
                commands.append(f"write {path} {tpath}")
                commands.append(f"sif {tpath} mode 0{st_file.st_mode:o}")
            commands.append(f"sif {tpath} uid {uid}")
            commands.append(f"sif {tpath} gid {gid}")

    with tempfile.NamedTemporaryFile("w", delete=False,
                                     prefix="rootfs-overlay-",
                                     suffix=".debugfs") as cmdfile:
        cmdfile.write("\n".join(commands) + "\n")
        cmd_path = cmdfile.name

    log_path = args.log or cmd_path + ".log"
    try:
        with open(log_path, "w") as log:
            p = subprocess.run(["debugfs", "-w", "-f", cmd_path, args.image],
                               stdout=log, stderr=subprocess.STDOUT)
    finally:
        os.unlink(cmd_path)

    if p.returncode != 0:
        print(f"rootfs-overlay: debugfs failed ({p.returncode}); "
              f"see {log_path}", file=sys.stderr)
        return p.returncode

    print(f"overlaid {source} -> {target} into {args.image} "
          f"({len(commands)} debugfs commands, log {log_path})")
    return 0


if __name__ == "__main__":
    sys.exit(main())
