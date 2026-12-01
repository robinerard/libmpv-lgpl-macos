#!/usr/bin/env python3
"""Fabrique des médias de test avec un ffmpeg séparé, puis les lit avec le bundle libmpv.

Usage : python test_lecture_libmpv.py --lib <dossier_lib> --ffmpeg <chemin_ffmpeg> [--out medias_test]
                                      [--hwdec no|auto-safe] [fichier_reel ...]

Dépendance : python-mpv. Lecture sans affichage (vo=null, ao=null) : le rendu OpenGL
dans MpvSurface et le son réel se vérifient à la main (voir la grille).
"""
import argparse
import locale
import os
import subprocess
import sys
import threading
import time

FPS = 25
DUR = 4


def video(size="1280x720", rate=str(FPS)):
    return ["-f", "lavfi", "-i", f"testsrc2=size={size}:rate={rate}:duration={DUR}"]


def tone(freq, layout="mono"):
    expr = "|".join([f"0.1*sin(2*PI*{freq}*t)"] * {"mono": 1, "stereo": 2, "5.1": 6}[layout])
    return ["-f", "lavfi", "-i", f"aevalsrc={expr}:c={layout}:s=48000:d={DUR}"]


def multi_mono(count):
    args, maps = [], []
    for i in range(count):
        args += tone(220 + 110 * i)
        maps += ["-map", f"{i + 1}:a"]
    return args, ["-map", "0:v"] + maps


def media_specs():
    pcm = ["-c:a", "pcm_s24le"]
    specs = []

    def add(name, args, **expect):
        specs.append((name, args, expect))

    for prof, label, pix in (("2", "422", "yuv422p10le"), ("3", "422hq", "yuv422p10le"),
                             ("4", "4444", "yuva444p10le")):
        add(f"prores_{label}.mov",
            video() + tone(440, "stereo") + ["-c:v", "prores_ks", "-profile:v", prof, "-pix_fmt", pix] + pcm,
            codec="prores")
    for prof, pix in (("dnxhr_hq", "yuv422p"), ("dnxhr_hqx", "yuv422p10le"), ("dnxhr_444", "yuv444p10le")):
        add(f"{prof}.mov",
            video("1920x1080") + tone(440, "stereo") + ["-c:v", "dnxhd", "-profile:v", prof, "-pix_fmt", pix] + pcm,
            codec="dnxhd")
    add("h264.mp4", video() + tone(440, "stereo") +
        ["-c:v", "libx264", "-pix_fmt", "yuv420p", "-g", "50", "-bf", "3", "-c:a", "aac"], codec="h264")
    add("hevc_10bit.mp4", video() + tone(440, "stereo") +
        ["-c:v", "libx265", "-pix_fmt", "yuv420p10le", "-tag:v", "hvc1", "-c:a", "aac"], codec="hevc")
    add("h264_23976_tc01.mov", video(rate="24000/1001") + tone(440, "stereo") +
        ["-c:v", "libx264", "-pix_fmt", "yuv420p", "-timecode", "01:00:00:00"] + pcm,
        codec="h264", fps=24000 / 1001)
    add("h264_51.mov", video() + tone(440, "5.1") + ["-c:v", "libx264", "-pix_fmt", "yuv420p"] + pcm,
        codec="h264", channels=6)

    inputs, maps = multi_mono(8)
    add("dnxhr_8mono.mxf", video("1920x1080") + inputs + maps +
        ["-c:v", "dnxhd", "-profile:v", "dnxhr_hq", "-pix_fmt", "yuv422p"] + pcm, codec="dnxhd", tracks=8)
    add("mpeg2_8mono.mxf", video("1920x1080") + inputs + maps +
        ["-c:v", "mpeg2video", "-pix_fmt", "yuv422p", "-b:v", "50M"] + pcm, codec="mpeg2video", tracks=8)
    add("prores_8mono.mov", video() + inputs + maps +
        ["-c:v", "prores_ks", "-profile:v", "3", "-pix_fmt", "yuv422p10le"] + pcm, codec="prores", tracks=8)
    add("jpeg2000.mxf", video("1998x1080", "24") +
        ["-c:v", "jpeg2000", "-pix_fmt", "yuv422p10le", "-frames:v", "48"], codec="jpeg2000", fps=24.0,
        duration=2.0)
    return specs


def make_media(ffmpeg, outdir):
    os.makedirs(outdir, exist_ok=True)
    files = []
    for name, args, expect in media_specs():
        path = os.path.join(outdir, name)
        if not os.path.isfile(path):
            if not ffmpeg:
                print(f"  ABSENT {name}")
                continue
            res = subprocess.run([ffmpeg, "-hide_banner", "-loglevel", "error", "-y", *args, path],
                                 capture_output=True, text=True)
            if res.returncode:
                print(f"  NON CRÉÉ {name} : {res.stderr.strip().splitlines()[-1:]}")
                if os.path.exists(path):
                    os.remove(path)
                continue
        files.append((path, expect))
    return files


def wait_for(predicate, timeout=10.0):
    end = time.time() + timeout
    while time.time() < end:
        if predicate():
            return True
        time.sleep(0.02)
    return False


def lavfi_graphs(tracks, channels):
    graphs = [("anull", "[aid1]anull[ao]")]
    if tracks >= 2:
        graphs.append(("amerge", "[aid1][aid2]amerge=inputs=2[ao]"))
        graphs.append(("amerge+pan", "[aid1][aid2]amerge=inputs=2,pan=stereo|c0=c0|c1=c1[ao]"))
    elif channels >= 2:
        graphs.append(("pan", "[aid1]pan=stereo|c0=c0|c1=c1[ao]"))
    return graphs


def test_file(mpv_module, path, expect, hwdec):
    problems = []
    log = []
    player = mpv_module.MPV(vo="null", ao="null", pause=True, hr_seek="yes", keep_open="yes",
                            hwdec=hwdec, log_handler=lambda lvl, pre, txt: log.append(f"{pre}: {txt.strip()}"),
                            loglevel="error")
    try:
        loaded = threading.Event()
        player.event_callback("file-loaded")(lambda _e: loaded.set())
        player.command("loadfile", path)
        if not loaded.wait(15) or not wait_for(lambda: player.time_pos is not None and player.video_params):
            return ["ouverture impossible"] + log[-3:], ""
        wait_for(lambda: player.container_fps or player.estimated_vf_fps, 3)
        fps = player.container_fps or player.estimated_vf_fps or 0   # certains MXF : container_fps vaut None
        duration = player.duration or 0
        tracks = [t for t in player.track_list if t["type"] == "audio"]
        wait_for(lambda: (player.video_params or {}).get("pixelformat"), 2)
        vparams = player.video_params
        channels = tracks[0].get("demux-channel-count", 0) if tracks else 0
        info = (f"{player.video_format} {vparams.get('w')}x{vparams.get('h')} "
                f"{vparams.get('pixelformat')} {fps:.3f} i/s, audio {len(tracks)} piste(s)/{channels} c., "
                f"hwdec={player.hwdec_current}")

        wanted = expect.get("codec")
        codec_name = f"{player.video_format} {player.video_codec}".lower()
        if wanted and wanted not in codec_name:
            problems.append(f"codec inattendu : {codec_name}")
        if "tracks" in expect and len(tracks) != expect["tracks"]:
            problems.append(f"{len(tracks)} pistes audio au lieu de {expect['tracks']}")
        if "channels" in expect and channels != expect["channels"]:
            problems.append(f"{channels} canaux au lieu de {expect['channels']}")
        if "fps" in expect and abs(fps - expect["fps"]) > 0.01:
            problems.append(f"cadence {fps} au lieu de {expect['fps']}")

        if fps and duration > 1.5:
            frame = 1.0 / fps
            target = round(min(duration / 2, 60.0) * fps) * frame
            player.command("seek", target, "absolute+exact")
            if not wait_for(lambda: player.time_pos is not None and abs(player.time_pos - target) < frame / 2):
                problems.append(f"seek exact : demandé {target:.4f}, obtenu {player.time_pos}")
            # time-pos affiche la cible avant la fin du seek : attendre que le seek soit terminé
            time.sleep(0.3)
            wait_for(lambda: not player.seeking)
            for step_cmd, sign in (("frame-step", 1), ("frame-step", 1), ("frame-back-step", -1)):
                before = player.time_pos
                player.command(step_cmd)
                if not wait_for(lambda: player.time_pos is not None
                                and abs((player.time_pos - before) - sign * frame) < frame / 4, 5):
                    problems.append(f"{step_cmd} : {before} -> {player.time_pos}")
                time.sleep(0.1)

        if tracks:
            for label, graph in lavfi_graphs(len(tracks), channels):
                log.clear()
                player.command("seek", 0, "absolute+exact")
                try:
                    player.lavfi_complex = graph
                    player.pause = False
                    ok = wait_for(lambda: bool(player.audio_out_params) and (player.time_pos or 0) > 0.2, 6)
                except Exception as exc:
                    ok = False
                    log.append(str(exc))
                if not ok or any("lavfi" in line.lower() for line in log):
                    problems.append(f"lavfi-complex {label} : " + (" | ".join(log[-2:]) or "pas de son décodé"))
                player.pause = True
                player.lavfi_complex = ""
                time.sleep(0.2)
        return problems, info
    finally:
        player.terminate()


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--lib", help="dossier lib/ du bundle")
    parser.add_argument("--generate-only", action="store_true", help="fabriquer les médias, sans les lire")
    parser.add_argument("--ffmpeg", help="ffmpeg séparé servant à fabriquer les médias")
    parser.add_argument("--out", default="medias_test")
    parser.add_argument("--hwdec", default="no")
    parser.add_argument("files", nargs="*", help="fichiers réels supplémentaires")
    args = parser.parse_args()

    if args.generate_only:
        if not args.ffmpeg:
            parser.error("--generate-only demande --ffmpeg")
        made = len(make_media(args.ffmpeg, args.out))
        print(f"{made}/{len(media_specs())} médias fabriqués.")
        return 0 if made == len(media_specs()) else 1
    if not args.lib:
        parser.error("--lib est obligatoire")

    libpath = os.path.join(os.path.abspath(args.lib), "libmpv.2.dylib")
    if not os.path.isfile(libpath):
        print(f"Introuvable : {libpath}")
        return 1
    # forcer python-mpv à charger CE bundle et aucun autre
    import ctypes.util
    original_find = ctypes.util.find_library
    ctypes.util.find_library = lambda name: libpath if name == "mpv" else original_find(name)
    import mpv
    locale.setlocale(locale.LC_NUMERIC, "C")
    loaded_from = getattr(mpv, "backend", None)
    print(f"libmpv demandée : {libpath}")
    if loaded_from is not None and getattr(loaded_from, "_name", libpath) != libpath:
        print(f"ARRÊT : python-mpv a chargé {loaded_from._name}")
        return 1

    use_media = bool(args.ffmpeg) or os.path.isdir(args.out)
    items = make_media(args.ffmpeg, args.out) if use_media else []
    items += [(os.path.abspath(f), {}) for f in args.files]
    if not items:
        print("Aucun média à tester.")
        return 1

    probe = mpv.MPV(vo="null", ao="null")
    print(f"{probe.mpv_version} / FFmpeg {probe.ffmpeg_version}")
    probe.terminate()

    failed = 0
    for path, expect in items:
        try:
            problems, info = test_file(mpv, os.path.abspath(path), expect, args.hwdec)
        except Exception as exc:
            problems, info = [f"exception : {exc!r}"], ""
        print(f"{'OK   ' if not problems else 'ÉCHEC'} {os.path.basename(path)}  {info}")
        for line in problems:
            print(f"        - {line}")
        failed += bool(problems)

    expected = len(media_specs()) if use_media else 0
    created = len(items) - len(args.files)
    if created < expected:
        print(f"{expected - created} média(s) de test non créé(s) : couverture incomplète.")
    print(f"\n{len(items) - failed}/{len(items)} fichiers sans problème.")
    return 1 if failed or created < expected else 0


if __name__ == "__main__":
    sys.exit(main())
