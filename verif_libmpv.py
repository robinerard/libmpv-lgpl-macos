#!/usr/bin/env python3
"""Contrôle d'un bundle libmpv LGPL.

Usage : python verif_libmpv.py <dossier_lib> [arm64|x86_64]

Contrôles statiques (macOS : otool, lipo, nm) : architecture, minos <= 13.0, dépendances,
rpath, identifiant, symboles. Contrôles dynamiques (ctypes) : chargement, licence, codecs,
démuxeurs, filtres, configuration mpv. Le Python utilisé doit avoir la même
architecture que le bundle (Intel sur Apple Silicon : arch -x86_64 python ...).
"""
import ctypes
import locale
import os
import platform
import re
import subprocess
import sys

MINOS_MAX = (13, 0)
DECODERS = ["h264", "hevc", "prores", "dnxhd", "jpeg2000", "mjpeg", "mpeg2video", "mpeg4",
            "dvvideo", "rawvideo", "v210", "png", "qtrle", "cfhd", "libdav1d",
            "aac", "ac3", "eac3", "mp3", "flac", "alac",
            "pcm_s16le", "pcm_s16be", "pcm_s24le", "pcm_s24be", "pcm_s32le", "pcm_f32le"]
DEMUXERS = ["mov", "mxf", "wav", "w64", "aiff", "caf", "mp3", "flac", "matroska", "mpegts", "avi"]
FILTERS = ["abuffer", "abuffersink", "buffer", "buffersink", "amerge", "pan", "anull", "aformat",
           "aresample", "amix", "channelmap", "channelsplit", "join", "volume", "atempo",
           "asplit", "scale", "format", "null", "astats", "asetnsamples", "ametadata",
           "ebur128", "alimiter"]
FORBIDDEN_CONFIG = ["--enable-gpl", "--enable-nonfree", "--enable-libx264", "--enable-libx265",
                    "--enable-librubberband"]
LGPL_OK = ("LGPL version 2.1 or later", "LGPL version 3 or later")
FORBIDDEN_FILES = ["x264", "x265", "readline", "rubberband"]

errors = []


def check(ok, label):
    print(("  OK    " if ok else "  ÉCHEC ") + label)
    if not ok:
        errors.append(label)


def run(*cmd):
    return subprocess.run(cmd, capture_output=True, text=True, check=True).stdout


def static_checks(libdir, files, arch):
    print("\n[Contrôles statiques]")
    for name in files:
        path = os.path.join(libdir, name)
        archs = run("lipo", "-archs", path).split()
        if arch:
            check(arch in archs, f"{name} : architecture {' '.join(archs)}")

        load = run("otool", *(["-arch", arch] if arch else []), "-l", path)
        # arm64 : LC_BUILD_VERSION (minos) ; vieux x86_64 : LC_VERSION_MIN_MACOSX (version)
        found = re.findall(r"cmd LC_BUILD_VERSION.*?\bminos (\d+)\.(\d+)", load, re.S)
        if not found:
            found = re.findall(r"cmd LC_VERSION_MIN_MACOSX.*?\bversion (\d+)\.(\d+)", load, re.S)
        minos = tuple(map(int, found[0])) if found else None
        check(minos is not None and minos <= MINOS_MAX,
              f"{name} : minos {'.'.join(map(str, minos)) if minos else 'introuvable'}")

        rpaths = re.findall(r"cmd LC_RPATH\s+cmdsize \d+\s+path (.+?) \(offset", load)
        check(rpaths in ([], ["@loader_path"]), f"{name} : rpath {rpaths}")

        deps = [l.split(" (")[0].strip() for l in
                run("otool", *(["-arch", arch] if arch else []), "-L", path).splitlines()[1:]]
        own_id = deps[0] if deps else ""
        if name == "libmpv.2.dylib":
            check(own_id in ("@loader_path/libmpv.2.dylib", "@rpath/libmpv.2.dylib"),
                  f"{name} : identifiant {own_id}")
        bad = []
        for dep in deps[1:]:
            if dep.startswith(("/usr/lib/", "/System/")):
                continue
            if dep.startswith(("@rpath/", "@loader_path/")) and \
                    os.path.isfile(os.path.join(libdir, dep.split("/", 1)[1])):
                continue
            bad.append(dep)
        check(not bad, f"{name} : dépendances" + (f" non résolues ou externes {bad}" if bad else ""))

        # fonctions sans fournisseur désigné : cause du « symbol not found in flat namespace »
        loose = [l.strip() for l in run("nm", *(["-arch", arch] if arch else []), "-m", "-u", path).splitlines()
                 if "dynamically looked up" in l]
        check(not loose, f"{name} : symboles" + (f" sans fournisseur {loose[:5]}" if loose else ""))

        sig = subprocess.run(["codesign", "--verify", path], capture_output=True)
        check(sig.returncode == 0, f"{name} : signature")


def find_lib(libdir, name, ext):
    """libavcodec.dylib ou libavcodec.63.dylib."""
    pattern = re.compile(rf"lib{name}(\.\d+)*{re.escape(ext)}$")
    found = sorted(f for f in os.listdir(libdir) if pattern.match(f))
    return found[0] if found else f"lib{name}{ext}"


def load_lib(libdir, name):
    return ctypes.CDLL(os.path.join(libdir, name), mode=ctypes.RTLD_GLOBAL)


def text_func(lib, name):
    func = getattr(lib, name)
    func.restype = ctypes.c_char_p
    func.argtypes = []
    return func().decode("utf-8", "replace")


def lookup(lib, name, items):
    func = getattr(lib, name)
    func.restype = ctypes.c_void_p
    func.argtypes = [ctypes.c_char_p]
    return [i for i in items if not func(i.encode())]


def dynamic_checks(libdir, mpv_name, ext):
    print("\n[Chargement et composants]")
    try:
        mpv = load_lib(libdir, mpv_name)
        check(True, f"ctypes.CDLL({mpv_name})")
        util, codec, fmt, filt = (load_lib(libdir, find_lib(libdir, n, ext))
                                  for n in ("avutil", "avcodec", "avformat", "avfilter"))
    except OSError as exc:
        check(False, f"chargement : {exc}")
        return

    for lib, prefix in ((util, "avutil"), (codec, "avcodec"), (fmt, "avformat"), (filt, "avfilter")):
        lic = text_func(lib, f"{prefix}_license")
        check(lic in LGPL_OK, f"{prefix} : {lic}")
        conf = text_func(lib, f"{prefix}_configuration")
        bad = [f for f in FORBIDDEN_CONFIG if f in conf.split()]
        check(not bad, f"{prefix} : configuration sans option GPL/nonfree" + (f" {bad}" if bad else ""))

    for label, lib, func, items in (
            ("décodeurs", codec, "avcodec_find_decoder_by_name", DECODERS),
            ("démuxeurs", fmt, "av_find_input_format", DEMUXERS),
            ("filtres", filt, "avfilter_get_by_name", FILTERS)):
        missing = lookup(lib, func, items)
        check(not missing, f"{label} ({len(items)} demandés)" + (f" ABSENTS : {missing}" if missing else ""))

    print("\n[mpv]")
    locale.setlocale(locale.LC_NUMERIC, "C")
    mpv.mpv_create.restype = ctypes.c_void_p
    mpv.mpv_initialize.argtypes = [ctypes.c_void_p]
    mpv.mpv_set_option_string.argtypes = [ctypes.c_void_p, ctypes.c_char_p, ctypes.c_char_p]
    mpv.mpv_get_property_string.restype = ctypes.c_void_p
    mpv.mpv_get_property_string.argtypes = [ctypes.c_void_p, ctypes.c_char_p]
    mpv.mpv_free.argtypes = [ctypes.c_void_p]
    mpv.mpv_terminate_destroy.argtypes = [ctypes.c_void_p]
    handle = mpv.mpv_create()
    check(bool(handle), "mpv_create")
    if not handle:
        return
    for key, val in ((b"vo", b"null"), (b"ao", b"null")):
        mpv.mpv_set_option_string(handle, key, val)
    check(mpv.mpv_initialize(handle) >= 0, "mpv_initialize")

    def prop(name):
        ptr = mpv.mpv_get_property_string(handle, name.encode())
        if not ptr:
            return ""
        value = ctypes.string_at(ptr).decode("utf-8", "replace")
        mpv.mpv_free(ptr)
        return value

    print("  info  " + prop("mpv-version") + " / FFmpeg " + prop("ffmpeg-version"))
    conf = prop("mpv-configuration")
    check("-Dgpl=false" in conf, "mpv compilé avec -Dgpl=false")
    for flag in ("-Dlibplacebo=disabled", "-Dlua=disabled", "-Drubberband=disabled"):
        print(f"  info  {flag} : {'présent' if flag in conf else 'absent de la configuration'}")
    for symbol in ("mpv_render_context_create", "mpv_render_context_render",
                   "mpv_render_context_report_swap", "mpv_render_context_free"):
        check(hasattr(mpv, symbol), f"API de rendu : {symbol}")
    mpv.mpv_terminate_destroy(handle)


def main():
    if len(sys.argv) < 2:
        print(__doc__)
        return 2
    libdir = os.path.abspath(sys.argv[1])
    arch = sys.argv[2] if len(sys.argv) > 2 else ""
    ext = ".dylib"
    mpv_name = "libmpv.2.dylib"
    if not os.path.isfile(os.path.join(libdir, mpv_name)):
        print(f"{mpv_name} introuvable dans {libdir}")
        return 1
    files = sorted(f for f in os.listdir(libdir) if f.endswith(ext))
    print(f"Bundle : {libdir} ({len(files)} bibliothèques)")

    print("\n[Fichiers interdits]")
    bad = [f for f in files if any(w in f.lower() for w in FORBIDDEN_FILES)]
    check(not bad, "aucun x264 / x265 / readline / rubberband" + (f" : {bad}" if bad else ""))

    if sys.platform == "darwin":
        static_checks(libdir, files, arch)
    else:
        check(False, "contrôles statiques : à lancer sur macOS")

    if arch and platform.machine() != arch:
        check(False, f"Python {platform.machine()} : relancer avec un Python {arch} pour le test de chargement")
    else:
        dynamic_checks(libdir, mpv_name, ext)

    print()
    if errors:
        print(f"{len(errors)} échec(s).")
        return 1
    print("Tous les contrôles sont passés.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
