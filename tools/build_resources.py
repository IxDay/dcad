#!/usr/bin/env python3
"""Build the launcher's embedded runtime payload.

Local development builds get an empty payload, so `dub run :gui` still reads
the checkout. CI sets DCAD_EMBED_RESOURCES=1; the resulting ZIP is linked into
dcad-launcher and contains the real GUI plus every dcad-owned file it or a
hot-loaded script needs: icons, fonts, samples, D sources, static libraries and
the daimochi project template. Platform system libraries are included when
available.
"""

import glob
import os
import shutil
import subprocess
import sys
import zipfile
from datetime import datetime, timezone
from pathlib import Path

from make_crt_lib import build as build_crt_lib
from relocate_macos import remove_signature, strip_development_rpaths

ROOT = Path(__file__).resolve().parent.parent
BUILD = ROOT / "build"
PAYLOAD = BUILD / "dcad_payload.bin"
WINDOWS = sys.platform == "win32"
MACOS = sys.platform == "darwin"


def add_tree(zf, source, prefix, written=None):
    """Store files from a directory tree under `prefix`.

    Dotfiles are included: `.dcad/config.toml` is the project-root marker.
    Hidden directories stay excluded except `.dcad`, so build caches never
    enter the payload.
    """
    if not source.exists():
        return
    for path in sorted(source.rglob("*")):
        if not path.is_file():
            continue
        parts = path.relative_to(source).parts
        if any(p.startswith(".") and p != ".dcad" for p in parts[:-1]):
            continue
        name = prefix + "/" + "/".join(parts)
        if written is not None:
            if name in written:
                continue
            written.add(name)
        zf.write(path, name)


def add_file(zf, path, name, written=None):
    if not Path(path).exists():
        return
    if written is not None:
        if name in written:
            return
        written.add(name)
    zf.write(path, name)


def copy_tree(source, target, skip=()):
    if not source.exists():
        return
    if target.exists():
        shutil.rmtree(target)
    target.parent.mkdir(parents=True, exist_ok=True)
    shutil.copytree(source, target, symlinks=True,
                    ignore=shutil.ignore_patterns(*skip))


def copy_file(source, target):
    if not source.exists():
        return
    target.parent.mkdir(parents=True, exist_ok=True)
    shutil.copy2(source, target)


def release_gui_binary():
    """Return the GUI copy used by shipped payloads.

    The checkout binary keeps Homebrew rpaths for `dub run :gui`. Release
    payloads use a sanitized copy that can only resolve the private bundled
    dylibs, so the package stays self-contained and cannot mix OCCT copies.
    """
    source = ROOT / ("dcad-gui.exe" if WINDOWS else "dcad-gui")
    if not MACOS:
        return source
    target = BUILD / "dcad-gui-release"
    shutil.copy2(source, target)
    os.chmod(target, 0o755)
    strip_development_rpaths(target)
    return target


def run_install_name_tool(cmd, **kw):
    """install_name_tool with one retry: some Mach-O files are rejected right
    after an earlier edit; re-signing normalises the file, then the edit works."""
    check = kw.pop("check", False)
    result = subprocess.run(cmd, **kw)
    if result.returncode != 0 and shutil.which("codesign"):
        subprocess.run(["codesign", "--force", "--sign", "-", str(cmd[-1])],
                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        result = subprocess.run(cmd, **kw)
    if check and result.returncode != 0:
        raise subprocess.CalledProcessError(result.returncode, cmd)
    return result


def stage_runtime_files(stage, gui_binary):
    """Keep a plain copy of the payload for the macOS .app bundle.

    LaunchServices terminates an app that execs into an unsigned binary in the
    cache, so the macOS package puts the real GUI and its resources directly in
    Contents/. The embedded ZIP still carries the same files for single-binary
    development builds and for the other platforms.
    """
    copy_tree(ROOT / "gui" / "assets", stage / "assets")
    copy_tree(ROOT / "samples", stage / "samples")
    copy_tree(ROOT / "source", stage / "source")
    copy_tree(ROOT / "gui" / "scripts", stage / "gui" / "scripts")
    copy_tree(ROOT / "project-template", stage / "project-template")
    copy_file(gui_binary, stage / "dcad-gui")
    copy_file(BUILD / "libdcad_shim.a", stage / "build" / "libdcad_shim.a")
    copy_file(ROOT / "libdcad.a", stage / "libdcad.a")
    for path, name in plugin_files():
        copy_file(path, stage / name)


def stage_plugin_inputs(stage):
    """Give build-time plugin compilation the same SDK the payload ships.

    The macOS plugin root is the staged payload rather than the source checkout,
    so the linker must find the copied D sources and static shims there too.
    """
    copy_tree(ROOT / "source", stage / "source")
    copy_file(BUILD / "libdcad_shim.a", stage / "build" / "libdcad_shim.a")
    copy_file(ROOT / "libdcad.a", stage / "libdcad.a")


def macos_libraries(stage):
    """Stage and relocate Homebrew OCCT/GLFW dylibs for an rpath-based payload."""
    lib = stage / "lib"
    lib.mkdir(parents=True, exist_ok=True)
    patterns = [
        "/opt/homebrew/opt/opencascade/lib/libTK*.dylib",
        "/usr/local/opt/opencascade/lib/libTK*.dylib",
        "/opt/homebrew/opt/glfw/lib/libglfw*.dylib",
        "/usr/local/opt/glfw/lib/libglfw*.dylib",
        "/opt/homebrew/opt/tbb/lib/libtbb*.dylib",
        "/usr/local/opt/tbb/lib/libtbb*.dylib",
        "/opt/homebrew/opt/freetype/lib/libfreetype*.dylib",
        "/usr/local/opt/freetype/lib/libfreetype*.dylib",
        "/opt/homebrew/opt/brotli/lib/libbrotli*.dylib",
        "/usr/local/opt/brotli/lib/libbrotli*.dylib",
        "/opt/homebrew/opt/libpng/lib/libpng*.dylib",
        "/usr/local/opt/libpng/lib/libpng*.dylib",
        "/opt/homebrew/opt/hwloc/lib/libhwloc*.dylib",
        "/usr/local/opt/hwloc/lib/libhwloc*.dylib",
    ]
    copied = []
    # Homebrew installs versioned dylibs plus compatibility symlinks such as
    # libTKernel.7.9.dylib -> libTKernel.7.9.3.dylib. The GUI and plugins link
    # against the symlink names, so the payload must carry every alias too.
    aliases = {}
    for pattern in patterns:
        for source in glob.glob(pattern):
            real = Path(source).resolve()
            if real.name not in aliases:
                aliases[real.name] = set()
            aliases[real.name].add(Path(source).name)
            target = lib / real.name
            if target not in copied:
                shutil.copy2(real, target)
                copied.append(target)

    if not copied:
        return False

    # Every output file (the versioned dylib and each alias) is edited by ONE
    # install_name_tool call: a second edit of an already edited dylib is what
    # the Xcode tool rejects ("link edit information does not fill the
    # __LINKEDIT segment"). Aliases are real copies rather than symlinks so ZIP
    # extraction works everywhere, and each gets its own install name;
    # otherwise dyld resolves an alias request and then loads the versioned
    # file too, creating two independent OCCT statics.
    bundled_markers = ("opencascade", "glfw", "tbb", "freetype", "brotli",
                       "libpng", "hwloc", "/lib/libTK")
    outputs = []
    for path in copied:
        names = set(aliases.get(path.name, ()))
        stem = path.name.split(".")
        if len(stem) >= 2 and path.name.startswith("libTK"):
            names.add(stem[0] + ".dylib")
        if path.name.startswith("libglfw."):
            names.add("libglfw.dylib")
        names.add(path.name)
        changes = []
        output = subprocess.run(["otool", "-L", str(path)], check=True,
                                capture_output=True, text=True).stdout
        for line in output.splitlines()[1:]:
            old = line.strip().split()[0]
            if not any(marker in old for marker in bundled_markers):
                continue
            replacement = "@rpath/" + Path(old).name
            if old != replacement:
                changes += ["-change", old, replacement]
        for name in sorted(names):
            dest = lib / name
            if dest != path:
                shutil.copy2(path, dest)     # copy before `path` is edited
            outputs.append((dest, changes))
    for dest, changes in outputs:
        remove_signature(dest)
        run_install_name_tool(["install_name_tool", "-id", "@rpath/" + dest.name,
                        *changes, str(dest)], check=True)

    # install_name_tool invalidates the Homebrew signatures. A plugin loaded
    # with dlopen resolves these staged dylibs through @rpath and dyld kills
    # the process with "Code Signature Invalid" if any one of them is stale.
    codesign = shutil.which("codesign")
    if codesign:
        for path in sorted(lib.glob("*.dylib")):
            subprocess.run([codesign, "--force", "--sign", "-", str(path)],
                           check=True, stdout=subprocess.DEVNULL,
                           stderr=subprocess.DEVNULL)

    (BUILD / "dcad_dylibs.txt").write_text(
        "\n".join(p.name for p in copied) + "\n")
    return True


def linux_library_roots():
    """Bounded directories to search for shared libraries.

    A recursive `/usr/lib/**` glob follows symlinked trees (notably `/lib`) and
    walks debug/build-id directories forever on some hosted runners. Every
    library we need lives either directly in a multiarch directory or in a
    directory named by LD_LIBRARY_PATH, so one level is enough.
    """
    roots = ["/usr/lib/*", "/usr/local/lib/*", "/usr/lib", "/usr/local/lib"]
    for part in os.environ.get("LD_LIBRARY_PATH", "").split(os.pathsep):
        part = part.rstrip("/")
        if part:
            roots.append(part)
    return roots


def linux_ldconfig_index():
    """Map sonames to paths from ldconfig, when available."""
    index = {}
    try:
        result = subprocess.run(["ldconfig", "-p"], check=False,
                                stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                text=True, timeout=10)
    except (OSError, subprocess.TimeoutExpired):
        return index
    for line in result.stdout.splitlines():
        if "=>" not in line:
            continue
        fields = line.split()
        if not fields:
            continue
        soname = fields[0]
        path = line.split("=>", 1)[1].strip()
        if soname and path:
            index.setdefault(soname, path)
    return index


def linux_libraries(stage):
    """Best-effort copy of the OCCT/GLFW runtime used by this build."""
    lib = stage / "lib"
    lib.mkdir(parents=True, exist_ok=True)
    names = [
        "TKernel", "TKMath", "TKG2d", "TKG3d", "TKGeomBase", "TKGeomAlgo",
        "TKBRep", "TKTopAlgo", "TKPrim", "TKBO", "TKBool", "TKFillet",
        "TKOffset", "TKXSBase", "TKMesh", "TKSTEP", "TKSTEPBase",
        "TKSTEPAttr", "TKSTEP209", "TKXDESTEP", "TKXDEIGES", "TKXCAF", "TKLCAF",
        "TKCDF", "TKCAF", "TKService", "TKRWMesh", "glfw", "curl",
    ]
    ldconfig = linux_ldconfig_index()
    roots = linux_library_roots()
    found = []
    for name in names:
        prefix = "lib" + name + ".so"
        matches = []
        if prefix in ldconfig:
            matches.append(ldconfig[prefix])
        for soname, path in ldconfig.items():
            if soname.startswith(prefix + "."):
                matches.append(path)
        for root in roots:
            matches += glob.glob(f"{root}/{prefix}*")
        matches = [m for m in matches if Path(m).is_file()]
        if not matches:
            continue
        source = Path(matches[0]).resolve()
        versioned = lib / source.name
        shutil.copy2(source, versioned)
        found.append(versioned)
        symlink_path = lib / prefix
        if symlink_path != versioned:
            shutil.copy2(source, symlink_path)
    return bool(found)


def windows_libraries(stage):
    lib = stage / "lib"
    occt_bin = Path("C:/dcad/occt/bin")
    occt_lib = Path("C:/dcad/occt/lib")
    if not occt_bin.is_dir():
        return False
    lib.mkdir(parents=True, exist_ok=True)
    for pattern, target in [("*.dll", occt_bin), ("*.lib", occt_lib)]:
        for path in target.glob(pattern):
            shutil.copy2(path, lib / path.name)
    return any(lib.glob("*.dll"))


# Plugins shipped in the payload so the first GUI run does not invoke ldc2.
# Each entry is (base name, project directory, entry source within it).
PRECOMPILED_PLUGINS = [
    ("dcad-coffee-table", ROOT / "samples" / "coffee-table", "table.d"),
    ("dcad-daimochi", ROOT / "project-template" / "daimochi", "main.d"),
]


def plugin_extension():
    if WINDOWS:
        return ".dll"
    if MACOS:
        return ".dylib"
    return ".so"


def plugin_files():
    """Payload paths for the precompiled plugins and their source keys."""
    for base, _, _ in PRECOMPILED_PLUGINS:
        for suffix in (plugin_extension(), ".key"):
            path = BUILD / (base + suffix)
            if path.is_file():
                yield path, path.name


def macos_finalize_plugin(path):
    """Point a precompiled plugin's OCCT imports at the payload's lib/."""
    if not MACOS or not path.is_file():
        return
    remove_signature(path)
    output = subprocess.run(["otool", "-L", str(path)], check=True,
                            capture_output=True, text=True).stdout
    changes = []
    for line in output.splitlines()[1:]:
        old = line.strip().split()[0]
        name = Path(old).name
        if name.startswith("libTK") and ("opencascade" in old or
                                          "/lib/libTK" in old):
            new = "@rpath/" + name
            if old != new:
                changes.append((old, new))
    for old, new in changes:
        run_install_name_tool(["install_name_tool", "-change", old, new, str(path)],
                       check=True)
    # A plugin that resolves OCCT through Homebrew while the host uses the
    # bundled copies meshes shapes across two independent OCCT states.
    for rpath in macho_rpaths(path):
        if (rpath.startswith("/opt/homebrew") or
                rpath.startswith("/usr/local") or
                "resource-stage" in rpath):
            run_install_name_tool(["install_name_tool", "-delete_rpath", rpath,
                            str(path)], check=False)
    if "@loader_path/lib" not in macho_rpaths(path):
        run_install_name_tool(["install_name_tool", "-add_rpath", "@loader_path/lib",
                        str(path)], check=True)
    run_install_name_tool(["install_name_tool", "-id", "@rpath/" + path.name,
                    str(path)], check=True)
    if shutil.which("codesign"):
        subprocess.run(["codesign", "--force", "--sign", "-", str(path)],
                       check=True)


def precompile_plugins(repo_root=None):
    """Compile the bundled projects once at build time using the script host."""
    smoke = ROOT / ("dcad-script-host-smoke.exe" if WINDOWS
                    else "dcad-script-host-smoke")
    if not smoke.is_file():
        print("  SKIP precompiled plugins (build dcad-script-host-smoke first)",
              flush=True)
        return
    env = os.environ.copy()
    env["DCAD_PLUGIN_EMIT"] = "1"
    if repo_root is not None:
        # Use the staged runtime as the plugin's resource root so macOS links
        # against the bundled OCCT instead of falling back to Homebrew.
        env["DCAD_SCRIPT_HOST_ROOT"] = str(repo_root)
    for base, project_dir, entry in PRECOMPILED_PLUGINS:
        subprocess.run([
            str(smoke), "--emit-plugin", str(BUILD / base),
            str(project_dir), entry,
        ], check=True, env=env)
        macos_finalize_plugin(BUILD / (base + plugin_extension()))
    verify_plugin_keys(repo_root)


def verify_plugin_keys(repo_root=None):
    """Fail the build if an emitted plugin key no longer matches its source."""
    smoke = ROOT / ("dcad-script-host-smoke.exe" if WINDOWS
                    else "dcad-script-host-smoke")
    if not smoke.is_file():
        return
    env = os.environ.copy()
    if repo_root is not None:
        env["DCAD_SCRIPT_HOST_ROOT"] = str(repo_root)
    for base, project_dir, entry in PRECOMPILED_PLUGINS:
        expected = subprocess.run([
            str(smoke), "--plugin-key", str(project_dir), entry,
        ], check=True, capture_output=True, text=True, env=env).stdout.strip()
        key = BUILD / (base + ".key")
        actual = key.read_text().strip() if key.is_file() else ""
        if actual != expected:
            raise SystemExit(
                "stale precompiled plugin key for {}: {} != {}".format(
                    base, actual, expected))


MSVC_LINK_LIBS = [
    # /MT C++ shims and D runtime objects need the static CRT, its C++ library
    # and the Win32 import libraries normally supplied by Visual Studio's LIB.
    "libcmt.lib",
    "libvcruntime.lib",
    "libucrt.lib",
    "libcpmt.lib",
    "kernel32.lib",
    "user32.lib",
    "gdi32.lib",
    "winspool.lib",
    "shell32.lib",
    "ole32.lib",
    "oleaut32.lib",
    "uuid.lib",
    "comdlg32.lib",
    "advapi32.lib",
    "oldnames.lib",
    "legacy_stdio_definitions.lib",
    # These are pulled in by legacy_stdio_definitions when printf-style wide
    # format checking is enabled in the bundled shims.
    "legacy_stdio_wide_specifiers.lib",
    "legacy_stdio_secure_open.lib",
]


def msvc_library_dirs():
    """Directories containing the MSVC and Windows SDK linker inputs."""
    dirs = []
    vc = os.environ.get("VCToolsInstallDir") or os.environ.get("VCINSTALLDIR")
    if vc:
        dirs.append(Path(vc) / "lib" / "x64")
    kit = os.environ.get("UniversalCRTSdkDir") or os.environ.get("WindowsSdkDir")
    ucrt_version = os.environ.get("UCRTVersion")
    if kit and ucrt_version:
        dirs.append(Path(kit) / "Lib" / ucrt_version / "ucrt" / "x64")
    sdk = os.environ.get("WindowsSdkDir")
    sdk_version = os.environ.get("WindowsSDKVersion") or os.environ.get("WindowsSdkDirVersion")
    if sdk and sdk_version:
        dirs.append(Path(sdk) / "Lib" / sdk_version / "um" / "x64")
    return [p for p in dirs if p.is_dir()]


def stage_msvc_libraries(tool):
    """Copy the linker inputs a bundled Windows script needs from CI's MSVC."""
    dirs = msvc_library_dirs()
    if not dirs:
        return 0
    target = tool / "lib" / "msvc"
    target.mkdir(parents=True, exist_ok=True)
    copied = 0
    for name in MSVC_LINK_LIBS:
        for directory in dirs:
            source = directory / name
            if source.is_file():
                copy_file(source, target / name)
                copied += 1
                break
    return copied


def windows_toolchain(stage):
    """Bundle a private LDC so hot reload works without a host compiler.

    CI downloads the official LDC Windows package and a portable lld-link
    (from Rust's redistributable rust-lld). Only the files ldc2 needs to compile
    a plugin are kept: the compiler, its import libraries and D sources, a COFF
    linker, and the MSVC CRT/Win32 import libraries that lld would otherwise
    find through Visual Studio. A user's PATH and Visual Studio install are not
    involved.
    """
    roots = []
    env_root = os.environ.get("DCAD_LDC_ROOT")
    if env_root:
        roots.append(Path(env_root))
    roots += sorted(Path("C:/dcad").glob("ldc2-*"), reverse=True)
    installed = shutil.which("ldc2")
    if installed:
        roots.append(Path(installed).resolve().parent.parent)

    ldc_root = next((p for p in roots if (p / "bin" / "ldc2.exe").is_file()),
                    None)
    if ldc_root is None:
        return False

    linker = Path(os.environ.get("DCAD_LLD_LINK", ""))
    if not linker.is_file():
        installed_lld = shutil.which("lld-link")
        if installed_lld:
            linker = Path(installed_lld)
    if not linker.is_file():
        fallback = Path("C:/dcad/lld/bin/lld-link.exe")
        if fallback.is_file():
            linker = fallback
    if not linker.is_file():
        return False

    tool = stage / "toolchain"
    copy_file(ldc_root / "bin" / "ldc2.exe", tool / "bin" / "ldc2.exe")
    copy_file(linker, tool / "bin" / "lld-link.exe")
    for dll in sorted((ldc_root / "bin").glob("*.dll")):
        copy_file(dll, tool / "bin" / dll.name)
    copy_tree(ldc_root / "etc" / "ldc2.conf", tool / "etc" / "ldc2.conf")
    copy_tree(ldc_root / "import", tool / "import", skip=("*.pdb",))
    copy_tree(ldc_root / "lib", tool / "lib", skip=("*.pdb",))
    (tool / "lib" / "dcad-crt-legacy.lib").write_bytes(build_crt_lib())
    stage_msvc_libraries(tool)

    licenses = tool / "licenses"
    for base in [ldc_root] + list(linker.parents)[:8]:
        for name in ["LICENSE", "LICENSE.txt", "LICENSE.md", "COPYING"]:
            source = base / name
            if source.is_file():
                copy_file(source, licenses / (base.name + "-" + name))
    return (tool / "bin" / "ldc2.exe").is_file()


def macos_ldc_root():
    """Locate the native LDC distribution used for this build."""
    roots = []
    env_root = os.environ.get("DCAD_LDC_ROOT")
    if env_root:
        roots.append(Path(env_root))
    installed = shutil.which("ldc2")
    if installed:
        resolved = Path(installed).resolve()
        roots.extend([resolved.parent.parent, resolved.parent])
    roots += [Path("/opt/homebrew/opt/ldc"), Path("/usr/local/opt/ldc")]
    for root in roots:
        if (root / "bin" / "ldc2").is_file():
            return root
    return None


def macho_rpaths(path):
    output = subprocess.run(["otool", "-l", str(path)], check=True,
                           capture_output=True, text=True).stdout
    paths = set()
    for line in output.splitlines():
        parts = line.strip().split()
        if len(parts) >= 2 and parts[0] == "path":
            paths.add(parts[1])
    return paths


def macho_dependencies(path):
    output = subprocess.run(["otool", "-L", str(path)], check=True,
                           capture_output=True, text=True).stdout
    deps = []
    for line in output.splitlines()[1:]:
        dep = line.strip().split()[0]
        if dep.startswith("@") or dep.startswith("/usr/lib/") or \
                dep.startswith("/System/"):
            continue
        if Path(dep).is_file():
            deps.append(Path(dep))
    return deps


def relocate_macho(path, lib):
    """Rewrite non-system dylib loads into the bundle's private lib/."""
    rpath = "@executable_path/../lib" if path.parent.name == "bin" \
        else "@loader_path"
    remove_signature(path)
    if rpath not in macho_rpaths(path):
        run_install_name_tool(["install_name_tool", "-add_rpath", rpath, str(path)],
                       check=True)
    for dep in macho_dependencies(path):
        target = lib / dep.name
        if not target.exists():
            copy_file(dep.resolve(), target)
            relocate_macho(target, lib)
        new = "@rpath/" + dep.name
        if str(dep) != new:
            run_install_name_tool(["install_name_tool", "-change", str(dep), new,
                            str(path)], check=True)


def is_macho(path):
    try:
        with path.open("rb") as stream:
            return stream.read(4) in (
                b"\xcf\xfa\xed\xfe", b"\xfe\xed\xfa\xcf",
                b"\xce\xfa\xed\xfe", b"\xfe\xed\xfa\xce",
                b"\xca\xfe\xba\xbe", b"\xbe\xba\xfe\xca",
            )
    except OSError:
        return False


def macos_toolchain(stage):
    """Bundle a private LDC so a released app can compile user scripts."""
    root = macos_ldc_root()
    if root is None:
        return False
    tool = stage / "toolchain"
    copy_file(root / "bin" / "ldc2", tool / "bin" / "ldc2")
    if not (tool / "bin" / "ldc2").is_file():
        return False

    conf = tool / "etc" / "ldc2.conf"
    copy_tree(root / "etc" / "ldc2.conf", conf)
    # Homebrew's config contains an absolute include path; make the bundled
    # compiler relocatable like the official LDC tarball.
    conf.mkdir(parents=True, exist_ok=True)
    (conf / "30-compiler.conf").write_text(
        '"default":\n'
        '{\n'
        '    switches ~= [\n'
        '        "-defaultlib=phobos2-ldc,druntime-ldc",\n'
        '    ];\n'
        '    post-switches ~= [\n'
        '        "-I%%ldcbinarypath%%/../import",\n'
        '    ];\n'
        '};\n', encoding="utf-8")

    imports = root / "import"
    if not imports.is_dir():
        imports = root / "include" / "dlang" / "ldc"
    copy_tree(imports, tool / "import")

    # Only the static runtime libraries the default config links are needed;
    # debug, LTO and sanitizer variants would inflate the app for no benefit.
    lib = tool / "lib"
    for name in ("libphobos2-ldc.a", "libdruntime-ldc.a",
                 "libldc_rt.builtins.a", "ldc_rt.dso.o"):
        copy_file(root / "lib" / name, lib / name)

    # The official macOS LDC binary only loads system libraries. Homebrew's
    # build also loads LLVM dylibs from its own prefix, so bring those along.
    relocate_macho(tool / "bin" / "ldc2", lib)
    codesign = shutil.which("codesign")
    if codesign:
        for path in sorted(tool.rglob("*")):
            if path.is_file() and is_macho(path):
                # Homebrew ships some runtime files read-only (notably
                # ldc_rt.dso.o). Signing an unsigned Mach-O needs write access.
                os.chmod(path, path.stat().st_mode | 0o200)
                subprocess.run([codesign, "--force", "--sign", "-", str(path)],
                               check=True, stdout=subprocess.DEVNULL,
                               stderr=subprocess.DEVNULL)

    licenses = tool / "licenses"
    for name in ["LICENSE", "LICENSE.txt", "LICENSE.md", "COPYING"]:
        copy_file(root / name, licenses / name)
    return (tool / "bin" / "ldc2").is_file()


def stage_serve_d(stage):
    """Ship the D language server next to the app when it is available.
    The editor and the agent's lsp_* tools use it; without it the app keeps
    compiler diagnostics only."""
    # DCD answers completion/hover/definition; serve-d finds it beside itself.
    for dcd in ("dcd-server", "dcd-client"):
        dname = dcd + (".exe" if WINDOWS else "")
        if (ROOT / dname).is_file():
            shutil.copy2(ROOT / dname, stage / dname)
            (stage / dname).chmod(0o755)
    name = "serve-d.exe" if WINDOWS else "serve-d"
    candidates = [os.environ.get("DCAD_SERVE_D", ""), str(ROOT / name),
                  shutil.which("serve-d") or ""]
    for c in candidates:
        if c and Path(c).is_file():
            dest = stage / name
            shutil.copy2(c, dest)
            dest.chmod(0o755)
            print("  STAGE serve-d from " + c, flush=True)
            return True
    print("  NOTE serve-d not found: the release will have no language server",
          flush=True)
    return False


def main():
    BUILD.mkdir(parents=True, exist_ok=True)
    embedded = os.environ.get("DCAD_EMBED_RESOURCES") == "1"
    stage = BUILD / "resource-stage"
    if stage.exists():
        shutil.rmtree(stage)
    stage.mkdir(parents=True)

    has_libs = False
    has_compiler = False
    gui_exe = None
    if embedded:
        gui_exe = release_gui_binary()
        if MACOS and os.environ.get("DCAD_EMBED_SYSTEM_LIBS") != "0":
            # Stage before compiling: emitted plugins must link the private
            # OCCT copies, not whichever Homebrew install is on the builder.
            print("  STAGE macOS plugin inputs", flush=True)
            stage_plugin_inputs(stage)
            print("  STAGE macOS platform libraries", flush=True)
            has_libs = macos_libraries(stage)
        print("  PRECOMPILE bundled scripts", flush=True)
        precompile_plugins(stage if MACOS else None)
        print("  PRECOMPILE bundled scripts done", flush=True)

    # Cache identity is read from this tiny member at startup. Hashing the
    # whole embedded ZIP on every launch costs hundreds of milliseconds for
    # the Windows payload; a build-time marker is both cheaper and exact.
    build_version = os.environ.get("GITHUB_SHA", "")
    if not build_version:
        build_version = "local-" + datetime.now(timezone.utc).strftime(
            "%Y%m%d%H%M%S")

    with zipfile.ZipFile(PAYLOAD, "w", zipfile.ZIP_DEFLATED, compresslevel=6) as zf:
        written = set()
        zf.writestr("dcad-version.txt", build_version + "\n")
        if embedded:
            # The shim resolves icons/fonts as <root>/assets/..., while the
            # source checkout keeps them under gui/assets.
            add_tree(zf, ROOT / "gui" / "assets", "assets", written)
            add_tree(zf, ROOT / "samples", "samples", written)
            add_tree(zf, ROOT / "source", "source", written)
            add_tree(zf, ROOT / "gui" / "scripts", "gui/scripts", written)
            add_tree(zf, ROOT / "project-template", "project-template", written)
            # The real GUI is started from the extracted cache directory, so
            # it must be part of the launcher's own payload.
            if not gui_exe.exists():
                raise SystemExit("build the GUI binary before the launcher payload")
            add_file(zf, gui_exe,
                     "dcad-gui.exe" if WINDOWS else "dcad-gui", written)
            add_file(zf, BUILD / ("dcad_shim.lib" if WINDOWS else "libdcad_shim.a"),
                     "build/" + ("dcad_shim.lib" if WINDOWS else "libdcad_shim.a"),
                     written)
            add_file(zf, ROOT / ("dcad.lib" if WINDOWS else "libdcad.a"),
                     "dcad.lib" if WINDOWS else "libdcad.a", written)
            for path, name in plugin_files():
                add_file(zf, path, name, written)

            print("  STAGE platform libraries", flush=True)
            if WINDOWS:
                has_libs = windows_libraries(stage)
                print("  STAGE private D toolchain", flush=True)
                has_compiler = windows_toolchain(stage)
            elif MACOS:
                # macOS libraries were staged before plugin emission so the
                # plugins resolve the same private copies shipped in the app.
                print("  STAGE private D toolchain", flush=True)
                has_compiler = macos_toolchain(stage)
            elif os.environ.get("DCAD_EMBED_SYSTEM_LIBS") != "0":
                has_libs = linux_libraries(stage)
            print("  STAGE platform libraries done", flush=True)

            stage_serve_d(stage)

            # `stage` already mirrors the payload root (it contains lib/).
            # Prefixing another "lib/" would produce lib/lib/*.dll, which the
            # launcher does not see when it stages DLLs next to the inner GUI.
            for path in sorted(stage.rglob("*")):
                if not path.is_file():
                    continue
                name = path.relative_to(stage).as_posix()
                if name in written:
                    continue
                zf.write(path, name)
                written.add(name)
            zf.writestr("embedded.manifest",
                        "dcad=1\nlibs=" + ("1" if has_libs else "0") +
                        "\ncompiler=" + ("1" if has_compiler else "0") + "\n")
        else:
            zf.writestr("embedded.manifest", "dcad=0\nlibs=0\n")

    # The macOS package needs the same files outside the ZIP (see
    # stage_runtime_files). Do this after the ZIP is closed so they are not
    # written twice and the launcher payload stays unchanged.
    if embedded and MACOS:
        stage_runtime_files(stage, gui_exe)

    if WINDOWS:
        rc = BUILD / "dcad_resources.rc"
        rc.write_text('1 RCDATA "' + PAYLOAD.name + '"\n')
        rc_tool = shutil.which("llvm-rc") or shutil.which("rc")
        if rc_tool is None:
            raise SystemExit("no Windows resource compiler (llvm-rc or rc) found")
        subprocess.run([rc_tool, "/FO", str(BUILD / "dcad_resources.res"),
                        str(rc)], cwd=BUILD, check=True)
    elif MACOS:
        # Apple's ld has no GNU `-b binary`; assemble an .incbin instead.
        asm = BUILD / "dcad_resources.s"
        asm.write_text(
            '.section __TEXT,__dcadpayload,regular\n'
            '.globl _binary_dcad_payload_bin_start\n'
            '_binary_dcad_payload_bin_start:\n'
            '.incbin "' + PAYLOAD.name + '"\n'
            '.globl _binary_dcad_payload_bin_end\n'
            '_binary_dcad_payload_bin_end:\n')
        subprocess.run(["cc", "-c", asm.name, "-o", "dcad_resources.o"],
                       cwd=BUILD, check=True)
    else:
        subprocess.run(["ld", "-r", "-b", "binary", "-o",
                        "dcad_resources.o", PAYLOAD.name],
                       cwd=BUILD, check=True)

    print("  ZIP ", PAYLOAD.relative_to(ROOT),
          f"({PAYLOAD.stat().st_size} bytes, libs={has_libs}, "
          f"compiler={has_compiler})", flush=True)


if __name__ == "__main__":
    main()
