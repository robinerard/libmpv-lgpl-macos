# FFmpeg LGPL + PyAV — note d'utilisation

## Contenu
- `COMPILER_FFMPEG_LGPL_PYAV.sh` : télécharge et compile dav1d + FFmpeg (LGPL 2.1+), installe PyAV depuis les sources dans le venv, puis vérifie.
- `verif_pyav_lgpl.py` : vérifications Python (import, codecs, VideoToolbox, tests de décodage). Doit rester à côté du script.
- Générés par le script : `ffmpeg_lgpl_<arch>/` (résultat), `ffmpeg_lgpl_build_<arch>/` (sources, archives, journaux), `FFMPEG_CONFIGURE_<arch>.txt` (ligne `./configure` exacte).

## Versions épinglées (en tête du script)
| Composant | Version | Pourquoi |
|---|---|---|
| FFmpeg | 8.1.2 | PyAV 18.x supporte FFmpeg 8.x (pas 9.x) |
| PyAV | 18.1.1 | dernière version qui accepte Python 3.11 (PyAV 19 exige Python 3.12) |
| dav1d | 1.5.5 | AV1, licence BSD, lié en statique dans libavcodec |

## Lancer le build
```
cd <dossier du script>
source <ton venv>/bin/activate        # ou : VENV_DIR=/chemin/venv bash COMPILER_FFMPEG_LGPL_PYAV.sh
brew install pkg-config nasm meson ninja   # une seule fois, outils de compilation seulement
bash COMPILER_FFMPEG_LGPL_PYAV.sh
```
À faire une fois sur le Mac arm64 et une fois sur le Mac Intel (terminal natif, pas sous Rosetta). Le script refuse un Python d'une autre architecture que la machine.

Options : `--verifier` (relance seulement les vérifications), `--nettoyer`, `FORCE=1` (recompile FFmpeg), `DECODE_ONLY=1` (ajoute `--disable-encoders`), `TEST_MEDIA_DIR=/dossier` (décode aussi tes vrais fichiers : ProRes, MXF, etc.).

## Mettre à jour les versions
1. Changer `FFMPEG_VERSION` / `PYAV_VERSION` / `DAV1D_VERSION` en tête du script (ou les passer en variable d'environnement).
2. Vérifier que la version de PyAV annonce le support de la version majeure de FFmpeg (README de PyAV, « This release supports FFmpeg X.x »).
3. Relancer le script : la recompilation est automatique quand une version change.
4. Après chaque mise à jour, relire `INFO_BUILD.txt` et mettre à jour la page « Licences tierces ».

## Ce que fait le script
- Configuration FFmpeg : `--disable-gpl --disable-nonfree --disable-version3 --disable-autodetect`, zlib/bzip2/iconv du système, `--enable-videotoolbox --enable-audiotoolbox --enable-libdav1d`, `--disable-filter=transpose_vt`, `--install-name-dir=@rpath`, cible macOS 13.0, une architecture. Aucune bibliothèque externe sauf dav1d.
- Les encodeurs sont conservés par défaut (tous LGPL ; VideoToolbox et prores_ks servent à fabriquer les fichiers de test). `DECODE_ONLY=1` les retire.
- Après `pip install --no-binary av`, les dylibs FFmpeg sont copiées dans `site-packages/av/.dylibs/` (même disposition que les roues PyPI), chaque module `.so` reçoit un rpath `@loader_path/.../.dylibs`, puis tout est re-signé ad hoc (obligatoire après `install_name_tool`, surtout sur arm64). Le venv ne dépend donc plus du dossier du projet.
- Vérifications : (a) import, (b) pas de libx264/libx265, (c) `strings` : ni `--enable-gpl`, ni `--enable-nonfree`, ni `--enable-version3`, (d) `videotoolbox` dans `hwdevices_available()`, (e) `otool -L` : seulement `@rpath`, `@loader_path`, `/usr/lib`, `/System`, (f) `vtool` : minos ≤ 13.0, (h) aucun symbole Apple importé (`_VT*`, `_CM*`, `_CV*`, `_Audio*`…) introduit après macOS 13.0 d'après les en-têtes du SDK, (g) décodage ProRes, H.264 720p, HEVC 720p (logiciel puis VideoToolbox avec `is_hwaccel` vrai), AAC, PCM 8 canaux. En plus : `avutil_license()` doit répondre « LGPL version 2.1 or later », et les décodeurs/démuxeurs exigés sont listés un par un.

## Vérifier que le venv utilise ce PyAV
```
python -m pip show av          # Version: 18.1.1, Location: dans ton venv
python -I verif_pyav_lgpl.py   # (b) et la licence « LGPL version 2.1 or later » le confirment
bash COMPILER_FFMPEG_LGPL_PYAV.sh --verifier
```

## Côté app (COMPILATEUR_RGS_V8.sh)
- Les dylibs sont dans `.../site-packages/av/.dylibs/` : le chemin contient bien « av », ta recherche de `libavcodec*.dylib` devrait donc continuer à les trouver. À confirmer à l'exécution.
- Tes refus (libx264/libx265, `--enable-gpl`, `--enable-nonfree`) sont couverts. Tu peux ajouter `--enable-version3` à ta liste.

## Obligations LGPL à conserver
Livrer avec l'app : le fichier `INFO_BUILD.txt` (versions, sha256, ligne configure), les textes de licence copiés dans `ffmpeg_lgpl_<arch>/licences/`, et garder `ffmpeg_lgpl_build_<arch>/archives/` (tarballs exacts). L'utilisateur doit pouvoir remplacer les dylibs dans `av/.dylibs` ; cela interagit avec la signature de l'app (voir la page « Licences tierces »). Je ne suis pas juriste.
