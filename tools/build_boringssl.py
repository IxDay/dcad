#!/usr/bin/env python3
"""Build the pinned BoringSSL used by the GUI's streaming HTTP client.

The anonymous free gateway only serves the official OpenCode client's TLS
ClientHello. Stock BoringSSL produces it, so the transport links this library
instead of the platform TLS stack. Keep the pin in ``tools/boringssl.pin`` and
bump it deliberately: the ClientHello is the compatibility surface.
"""

import os
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
BUILD = ROOT / "build"
SRC = BUILD / "boringssl-src"
OUT = BUILD / "boringssl"
PIN_FILE = ROOT / "tools" / "boringssl.pin"
CA_BUNDLE = ROOT / "gui" / "assets" / "cacert.pem"
CA_HEADER = BUILD / "dcad_ca_bundle.h"
URL = "https://github.com/google/boringssl.git"
WINDOWS = sys.platform == "win32"


def run(command, cwd=None):
    print("  RUN", " ".join(str(part) for part in command), flush=True)
    subprocess.run([str(part) for part in command], cwd=cwd, check=True)


def pinned_commit():
    text = PIN_FILE.read_text().strip()
    if len(text) < 40:
        raise SystemExit(f"invalid BoringSSL pin in {PIN_FILE}")
    return text


def ensure_source(pin):
    SRC.mkdir(parents=True, exist_ok=True)
    if not (SRC / ".git").exists():
        run(["git", "init"], cwd=SRC)
        run(["git", "remote", "add", "origin", URL], cwd=SRC)
    stamp = BUILD / "boringssl-src.pin"
    if stamp.exists() and stamp.read_text().strip() == pin \
            and (SRC / "include" / "openssl" / "ssl.h").exists():
        return
    run(["git", "fetch", "--depth", "1", "origin", pin], cwd=SRC)
    run(["git", "checkout", "--detach", "FETCH_HEAD"], cwd=SRC)
    stamp.write_text(pin + "\n")


def ensure_build(pin):
    stamp = BUILD / "boringssl-build.pin"
    if OUT.exists() and stamp.exists() and stamp.read_text().strip() == pin:
        return
    if OUT.exists():
        import shutil
        shutil.rmtree(OUT)
    command = ["cmake", "-S", SRC, "-B", OUT, "-DCMAKE_BUILD_TYPE=Release",
               "-DOPENSSL_NO_ASM=1", "-DBUILD_TESTING=OFF"]
    if WINDOWS:
        command += ["-G", "NMake Makefiles",
                    "-DCMAKE_MSVC_RUNTIME_LIBRARY=MultiThreaded"]
    run(command)
    run(["cmake", "--build", OUT, "--target", "ssl", "crypto", "--parallel"])
    stamp.write_text(pin + "\n")


def ensure_ca_header():
    pem = CA_BUNDLE.read_text()
    if ')DCADCA"' in pem:
        raise SystemExit("CA bundle collides with the generated raw string")
    text = ("// Generated from gui/assets/cacert.pem. Do not edit.\n"
            'static const char kDcadCaBundlePem[] = R"DCADCA(' + pem +
            ')DCADCA";\n'
            "static const unsigned long long kDcadCaBundleLength = "
            "sizeof(kDcadCaBundlePem) - 1;\n")
    if not CA_HEADER.exists() or CA_HEADER.read_text() != text:
        CA_HEADER.write_text(text)
        print("  CA ", CA_HEADER, flush=True)


def libraries():
    if WINDOWS:
        return [OUT / "ssl.lib", OUT / "crypto.lib"]
    return [OUT / "libssl.a", OUT / "libcrypto.a"]


def build():
    BUILD.mkdir(parents=True, exist_ok=True)
    pin = pinned_commit()
    ensure_source(pin)
    ensure_build(pin)
    ensure_ca_header()
    return {
        "include": SRC / "include",
        "extra_include": BUILD,
        "libraries": libraries(),
    }


if __name__ == "__main__":
    info = build()
    print(info)
