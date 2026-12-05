#!/usr/bin/env python3
"""Vérifications Python de COMPILER_FFMPEG_LGPL_PYAV.sh (points a, b, d, g + licence).

Peut être relancé seul, à tout moment, dans le venv de l'app :
    python verif_pyav_lgpl.py [--media-dir DOSSIER] [--no-encode]

--media-dir : dossier de fichiers de test à ouvrir et décoder en plus (ex. de vrais ProRes/MXF).
--no-encode : ne pas générer de fichiers (build « décodage seulement ») ; le test (g) se fait alors
              uniquement sur les fichiers de --media-dir.
Code de sortie : 0 si tout est OK, 1 au moindre échec.
"""
import argparse
import ctypes
import glob
import os
import sys
import tempfile
from fractions import Fraction

echecs = []


def ok(msg):
    print(f"  OK     {msg}")


def ko(msg):
    print(f"  ÉCHEC  {msg}")
    echecs.append(msg)


def verifie(cond, msg):
    (ok if cond else ko)(msg)


def titre(msg):
    print(f"\n== {msg}")


# ----------------------------------------------------------------------------------------------
# (a) import de PyAV
# ----------------------------------------------------------------------------------------------
titre("(a) import de PyAV")
try:
    import av
    import av.filter
    from av.codec.hwaccel import HWAccel, hwdevices_available
except Exception as e:  # noqa: BLE001
    print(f"  ÉCHEC  import av impossible : {e!r}")
    sys.exit(1)
print(f"  av {av.__version__} ({av.__file__})")
print(f"  library_versions : {av.library_versions}")
ok("import av")

# ----------------------------------------------------------------------------------------------
# Licence réellement annoncée par les bibliothèques chargées (en plus de la chaîne de configuration)
# ----------------------------------------------------------------------------------------------
titre("licence et configuration de libavutil")
dossier_dylibs = os.path.join(os.path.dirname(av.__file__), ".dylibs")
cand = sorted(glob.glob(os.path.join(dossier_dylibs, "libavutil.*.dylib")))
if not cand:
    ko(f"libavutil introuvable dans {dossier_dylibs}")
else:
    lib = ctypes.CDLL(cand[0])
    lib.avutil_license.restype = ctypes.c_char_p
    lib.avutil_configuration.restype = ctypes.c_char_p
    licence = lib.avutil_license().decode()
    config = lib.avutil_configuration().decode()
    print(f"  {cand[0]}\n  licence : {licence}\n  configuration : {config}")
    verifie(licence.startswith("LGPL version 2.1"), "licence annoncée = LGPL 2.1 ou plus (pas GPL, pas version 3)")
    for interdit in ("--enable-gpl", "--enable-nonfree", "--enable-version3"):
        verifie(interdit not in config, f"« {interdit} » absent de la configuration")

# ----------------------------------------------------------------------------------------------
# (b) pas de codec GPL / non libre
# ----------------------------------------------------------------------------------------------
titre("(b) codecs GPL / non libres absents")
for nom in ("libx264", "libx264rgb", "libx265", "libfdk_aac", "libxvid", "libvidstab", "libvo_amrwbenc"):
    verifie(nom not in av.codecs_available, f"{nom} n'est pas dans av.codecs_available")
verifie("rubberband" not in av.filter.filters_available, "le filtre rubberband (GPL) n'existe pas")

# ----------------------------------------------------------------------------------------------
# Codecs et démuxeurs exigés par l'app
# ----------------------------------------------------------------------------------------------
titre("décodeurs et démuxeurs exigés")
DECODEURS = [
    "prores", "h264", "hevc", "mpeg2video", "dnxhd", "mjpeg", "vp9", "libdav1d",
    "aac", "mp3float", "ac3", "eac3", "flac", "opus", "vorbis", "alac",
    "pcm_u8", "pcm_s16le", "pcm_s16be", "pcm_s24le", "pcm_s24be", "pcm_s32le", "pcm_s32be",
    "pcm_f32le", "pcm_f32be", "pcm_f64le",
]
for nom in DECODEURS:
    try:
        av.Codec(nom, "r")
        ok(f"décodeur {nom}")
    except Exception:  # noqa: BLE001
        ko(f"décodeur {nom} absent")
formats = {t for n in av.formats_available for t in n.split(",")}
for nom in ("mov", "mp4", "mxf", "matroska", "avi", "wav", "mpegts", "mp3", "flac", "ogg"):
    verifie(nom in formats, f"démuxeur {nom}")
for nom in ("libswscale", "libswresample"):
    verifie(nom in av.library_versions, f"{nom} présente")

# ----------------------------------------------------------------------------------------------
# (d) VideoToolbox
# ----------------------------------------------------------------------------------------------
titre("(d) décodage matériel")
devices = [d.decode() if isinstance(d, bytes) else d for d in hwdevices_available()]
print(f"  hwdevices_available : {devices}")
verifie("videotoolbox" in devices, "« videotoolbox » dans hwdevices_available()")

# ----------------------------------------------------------------------------------------------
# (g) tests de décodage
# ----------------------------------------------------------------------------------------------
parser = argparse.ArgumentParser()
parser.add_argument("--media-dir")
parser.add_argument("--no-encode", action="store_true")
args = parser.parse_args()


def remplir(frame):
    for p in frame.planes:
        p.update(bytes([128]) * p.buffer_size)


def ecrire_video(chemin, codec, w, h, pix_fmt, n=30, debit=None):
    with av.open(chemin, "w") as out:
        st = out.add_stream(codec, rate=25)
        st.width, st.height, st.pix_fmt = w, h, pix_fmt
        if debit:
            st.bit_rate = debit
        for i in range(n):
            f = av.VideoFrame(w, h, pix_fmt)
            remplir(f)
            f.pts = i
            for pk in st.encode(f):
                out.mux(pk)
        for pk in st.encode(None):
            out.mux(pk)


def ecrire_audio(chemin, codec, layout, fmt, debit=None, rate=48000, secondes=1):
    with av.open(chemin, "w") as out:
        st = out.add_stream(codec, rate=rate)
        st.layout, st.format = layout, fmt
        if debit:
            st.bit_rate = debit
        n = 1024
        for i in range(rate * secondes // n):
            f = av.AudioFrame(format=fmt, layout=layout, samples=n)
            f.sample_rate = rate
            f.pts = i * n
            f.time_base = Fraction(1, rate)
            remplir(f)
            for pk in st.encode(f):
                out.mux(pk)
        for pk in st.encode(None):
            out.mux(pk)


def decoder(chemin, type_flux, hw=False):
    """Retourne (nombre d'images/blocs décodés, nom du décodeur, est_hwaccel, détail)."""
    kw = {}
    if hw:
        kw["hwaccel"] = HWAccel(device_type="videotoolbox", allow_software_fallback=True)
    with av.open(chemin, **kw) as c:
        flux = c.streams.video[0] if type_flux == "video" else c.streams.audio[0]
        n = 0
        for _ in c.decode(flux):
            n += 1
        cc = flux.codec_context
        if type_flux == "video":
            detail = f"{cc.width}x{cc.height}"
        else:
            detail = f"{cc.layout.nb_channels} canaux, {cc.format.name}"
        return n, cc.name, cc.is_hwaccel, detail


TOLERE_VT = os.environ.get("RGS_TOLERE_VT") == "1"   # machines virtuelles (GitHub) : pas d'encodeur VideoToolbox


def genere_ou_ignore(nom, fonction_ecriture):
    """Écrit le fichier de test. Retourne False (sans échec) si l'encodeur VideoToolbox est
    indisponible et que RGS_TOLERE_VT=1 ; sinon l'erreur remonte et compte comme échec."""
    try:
        fonction_ecriture()
        return True
    except Exception as e:  # noqa: BLE001
        if not TOLERE_VT:
            raise
        print(f"  IGNORÉ {nom} : encodeur VideoToolbox indisponible ici ({e!r}) -> à tester sur un vrai Mac")
        return False


def teste(nom, fonction):
    try:
        fonction()
    except Exception as e:  # noqa: BLE001
        ko(f"{nom} : {e!r}")


titre("(g) tests de décodage")
tmp = tempfile.mkdtemp(prefix="pyav_lgpl_")
print(f"  fichiers de test dans {tmp}")

if not args.no_encode:
    def t_prores():
        p = os.path.join(tmp, "prores.mov")
        ecrire_video(p, "prores_ks", 1280, 720, "yuv422p10le")
        n, nom, _, d = decoder(p, "video")
        verifie(n > 0 and nom == "prores", f"ProRes {d} : {n} images décodées ({nom})")

    def t_h264():
        p = os.path.join(tmp, "h264_720p.mp4")
        if not genere_ou_ignore("H.264", lambda: ecrire_video(p, "h264_videotoolbox", 1280, 720, "yuv420p", debit=4_000_000)):
            return
        n, nom, _, d = decoder(p, "video")
        verifie(n > 0 and nom == "h264", f"H.264 {d} logiciel : {n} images décodées ({nom})")
        n, nom, hw, d = decoder(p, "video", hw=True)
        verifie(n > 0, f"H.264 {d} avec hwaccel : {n} images décodées")
        verifie(hw, "H.264 : codec_context.is_hwaccel est vrai (VideoToolbox réellement utilisé)")

    def t_hevc():
        p = os.path.join(tmp, "hevc_720p.mp4")
        if not genere_ou_ignore("HEVC", lambda: ecrire_video(p, "hevc_videotoolbox", 1280, 720, "yuv420p", debit=4_000_000)):
            return
        n, nom, _, d = decoder(p, "video")
        verifie(n > 0 and nom == "hevc", f"HEVC {d} logiciel : {n} images décodées ({nom})")
        n, nom, hw, d = decoder(p, "video", hw=True)
        verifie(n > 0, f"HEVC {d} avec hwaccel : {n} images décodées")
        verifie(hw, "HEVC : codec_context.is_hwaccel est vrai (VideoToolbox réellement utilisé)")

    def t_aac():
        p = os.path.join(tmp, "aac.m4a")
        ecrire_audio(p, "aac", "stereo", "fltp", debit=128000)
        n, nom, _, d = decoder(p, "audio")
        verifie(n > 0 and nom.startswith("aac"), f"AAC {d} : {n} blocs décodés ({nom})")

    def t_pcm8():
        p = os.path.join(tmp, "pcm_8ch.wav")
        ecrire_audio(p, "pcm_s24le", "7.1", "s32")
        n, nom, _, d = decoder(p, "audio")
        verifie(n > 0 and "8 canaux" in d, f"PCM 24 bits {d} : {n} blocs décodés ({nom})")

    for nom_t, fct in (("ProRes", t_prores), ("H.264", t_h264), ("HEVC", t_hevc), ("AAC", t_aac), ("PCM 8 canaux", t_pcm8)):
        teste(nom_t, fct)
else:
    print("  génération désactivée (--no-encode)")

if args.media_dir:
    fichiers = sorted(f for f in glob.glob(os.path.join(args.media_dir, "*")) if os.path.isfile(f))
    verifie(bool(fichiers), f"fichiers présents dans {args.media_dir}")
    for f in fichiers:
        def t_fichier(f=f):
            with av.open(f) as c:
                types = ("video" if c.streams.video else None, "audio" if c.streams.audio else None)
            for t in filter(None, types):
                n, nom, hw, d = decoder(f, t, hw=(t == "video"))
                verifie(n > 0, f"{os.path.basename(f)} [{t}] {nom} {d} : {n} décodés (hwaccel={hw})")
        teste(os.path.basename(f), t_fichier)
elif args.no_encode:
    ko("--no-encode sans --media-dir : aucun test de décodage possible")

print()
if echecs:
    print(f"RÉSULTAT : {len(echecs)} ÉCHEC(S)")
    for e in echecs:
        print(f"   - {e}")
    sys.exit(1)
print("RÉSULTAT : tout est OK")
