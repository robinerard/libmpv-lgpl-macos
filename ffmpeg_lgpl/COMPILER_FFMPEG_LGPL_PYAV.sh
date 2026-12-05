#!/bin/bash
# =================================================================================================
# COMPILER_FFMPEG_LGPL_PYAV.sh
#
# Compile FFmpeg (bibliothèques partagées, LGPL 2.1+ uniquement) puis PyAV depuis ses sources,
# lié à CE FFmpeg, et l'installe dans le venv de l'app. Un build par architecture (arm64 ou x86_64),
# sur une machine de cette architecture. Pas d'universel.
#
# Usage :   source venv/bin/activate   (ou VENV_DIR=/chemin/venv)
#           bash COMPILER_FFMPEG_LGPL_PYAV.sh            # build complet + vérifications
#           bash COMPILER_FFMPEG_LGPL_PYAV.sh --verifier # relance seulement les vérifications
#           bash COMPILER_FFMPEG_LGPL_PYAV.sh --nettoyer # supprime build et préfixe de cette archi
#
# Outils requis (compilation seulement, rien d'eux n'est lié au résultat) :
#           Xcode Command Line Tools, pkg-config, nasm, meson, ninja     (brew install pkg-config nasm meson ninja)
# =================================================================================================
set -euo pipefail

# -------------------------------------------------------------------------------------------------
# VERSIONS ÉPINGLÉES (à modifier ici seulement) — voir LISEZMOI pour la procédure de mise à jour
# -------------------------------------------------------------------------------------------------
FFMPEG_VERSION="${FFMPEG_VERSION:-8.1.2}"        # PyAV 18.x supporte FFmpeg 8.x (pas 9.x)
FFMPEG_SHA256="${FFMPEG_SHA256:-}"               # facultatif : si renseigné, le téléchargement est contrôlé
PYAV_VERSION="${PYAV_VERSION:-18.1.1}"           # dernière version exigeant Python >= 3.11 (19.x exige 3.12)
DAV1D_VERSION="${DAV1D_VERSION:-1.5.5}"          # décodeur AV1, licence BSD-2-Clause
DAV1D_SHA256="${DAV1D_SHA256:-}"

# -------------------------------------------------------------------------------------------------
# VARIABLES MODIFIABLES
# -------------------------------------------------------------------------------------------------
export MACOSX_DEPLOYMENT_TARGET="${MACOSX_DEPLOYMENT_TARGET:-13.0}"
VENV_DIR="${VENV_DIR:-${VIRTUAL_ENV:-}}"         # venv cible (par défaut : celui qui est activé)
DECODE_ONLY="${DECODE_ONLY:-0}"                  # 1 = ajoute --disable-encoders (voir LISEZMOI : tests à fournir)
TEST_MEDIA_DIR="${TEST_MEDIA_DIR:-}"             # dossier de vrais fichiers à décoder en plus (facultatif)
FORCE="${FORCE:-0}"                              # 1 = recompile FFmpeg même si déjà fait

# -------------------------------------------------------------------------------------------------
# Chemins et architecture
# -------------------------------------------------------------------------------------------------
ICI="$(cd "$(dirname "$0")" && pwd)"
ARCH="$(uname -m)"
case "$ARCH" in arm64|x86_64) ;; *) echo "Architecture non gérée : $ARCH"; exit 1 ;; esac
[ "$(uname -s)" = "Darwin" ] || { echo "Ce script ne fonctionne que sous macOS."; exit 1; }

case "$ICI" in *" "*) echo "Le chemin du dossier ne doit pas contenir d'espace : $ICI"; exit 1 ;; esac
PREFIX="$ICI/ffmpeg_lgpl_$ARCH"                  # résultat : include/ lib/ licences/ INFO_BUILD.txt
BUILD="$ICI/ffmpeg_lgpl_build_$ARCH"             # sources, archives, journaux (à conserver : obligation LGPL)
SRC="$BUILD/src"; ARCHIVES="$BUILD/archives"; LOGS="$BUILD/logs"
FICHIER_CONFIGURE="$ICI/FFMPEG_CONFIGURE_$ARCH.txt"

LIBS_FFMPEG=(avutil avcodec avformat avdevice avfilter swscale swresample)

die() { echo; echo "ÉCHEC : $*" >&2; exit 1; }
etape() { echo; echo "================ $* ================"; }

# -------------------------------------------------------------------------------------------------
# Options
# -------------------------------------------------------------------------------------------------
MODE="complet"
case "${1:-}" in
	--nettoyer) rm -rf "$BUILD" "$PREFIX"; echo "Supprimé : $BUILD et $PREFIX"; exit 0 ;;
	--verifier) MODE="verifier" ;;
	"") ;;
	*) die "option inconnue : $1" ;;
esac

# -------------------------------------------------------------------------------------------------
# Environnement : on n'utilise QUE nos propres bibliothèques (jamais Homebrew) pour la compilation
# -------------------------------------------------------------------------------------------------
unset PKG_CONFIG_PATH CPATH LIBRARY_PATH C_INCLUDE_PATH CPLUS_INCLUDE_PATH DYLD_LIBRARY_PATH DYLD_FALLBACK_LIBRARY_PATH
export PKG_CONFIG_LIBDIR="$PREFIX/lib/pkgconfig"
MARCHE="-mmacosx-version-min=$MACOSX_DEPLOYMENT_TARGET"
# headerpad : indispensable pour pouvoir modifier ensuite les chemins (install_name_tool)
export CFLAGS="-O2 -arch $ARCH $MARCHE -I$PREFIX/include"
export CXXFLAGS="$CFLAGS"
export LDFLAGS="-arch $ARCH $MARCHE -L$PREFIX/lib -Wl,-headerpad_max_install_names"
JOBS="$(sysctl -n hw.ncpu)"

# -------------------------------------------------------------------------------------------------
# Python du venv
# -------------------------------------------------------------------------------------------------
[ -n "$VENV_DIR" ] || die "aucun venv : activez-le (source venv/bin/activate) ou lancez VENV_DIR=/chemin/venv bash $0"
PY="$VENV_DIR/bin/python"
[ -x "$PY" ] || die "python introuvable : $PY"
PY_ARCH="$("$PY" -c 'import platform; print(platform.machine())')"
[ "$PY_ARCH" = "$ARCH" ] || die "le Python du venv tourne en $PY_ARCH mais la machine est $ARCH (Rosetta ?). Ouvrez un terminal natif $ARCH."
echo "Architecture : $ARCH | Python : $("$PY" -V) ($PY) | cible macOS : $MACOSX_DEPLOYMENT_TARGET"

# =================================================================================================
# Fonctions utilitaires de vérification (utilisées aussi par --verifier)
# =================================================================================================
dossier_av() { "$PY" -I -c 'import importlib.util, os; s = importlib.util.find_spec("av"); print(os.path.dirname(s.origin))'; }

# Tous les binaires Mach-O du résultat : modules PyAV (.so), dylibs copiées dans av/.dylibs, dylibs du préfixe
liste_binaires() {
	local av_dir; av_dir="$(dossier_av)"
	find "$av_dir" \( -name '*.so' -o -name '*.dylib' \) -type f
	find "$PREFIX/lib" -name '*.dylib' -type f 2>/dev/null
}

verif_otool() {   # (e) aucun chemin Homebrew ou absolu
	local f dep mauvais=0
	while IFS= read -r f; do
		while IFS= read -r dep; do
			case "$dep" in
				@rpath/*|@loader_path/*|@executable_path/*|/usr/lib/*|/System/*) ;;
				*) echo "  ÉCHEC  $f dépend de : $dep"; mauvais=1 ;;
			esac
		done < <(otool -L "$f" | tail -n +2 | awk '{print $1}')
		# LC_RPATH absolus (ex. dossier du projet) interdits dans le résultat installé
		if grep -E '^(/opt/homebrew|/usr/local|/Users/)' >/dev/null < <(otool -l "$f" | awk '/LC_RPATH/{r=1} r&&/path /{print $2; r=0}'); then
			echo "  ÉCHEC  $f contient un rpath absolu :"
			otool -l "$f" | awk '/LC_RPATH/{r=1} r&&/path /{print "           " $2; r=0}'
			mauvais=1
		fi
	done < <(liste_binaires | sort -u)
	[ "$mauvais" = 0 ] || die "(e) des chemins absolus / Homebrew subsistent (voir ci-dessus)"
	echo "  OK     (e) otool -L : uniquement @rpath, @loader_path, /usr/lib, /System"
}

verif_minos() {   # (f) minos <= 13.0
	local f v mauvais=0 n=0
	while IFS= read -r f; do
		v="$(vtool -show-build "$f" 2>/dev/null | awk '/minos/{print $2} /LC_VERSION_MIN_MACOSX/{m=1} m&&/version/{print $2; m=0}' | head -n1)"
		[ -n "$v" ] || { echo "  ÉCHEC  $f : minos illisible (vtool)"; mauvais=1; continue; }
		n=$((n+1))
		if [ "$(printf '%s\n%s\n' "$v" "$MACOSX_DEPLOYMENT_TARGET" | sort -V | tail -n1)" != "$MACOSX_DEPLOYMENT_TARGET" ]; then
			echo "  ÉCHEC  $f : minos $v > $MACOSX_DEPLOYMENT_TARGET"; mauvais=1
		fi
	done < <(liste_binaires | sort -u)
	[ "$mauvais" = 0 ] || die "(f) minos trop élevé ou illisible"
	echo "  OK     (f) vtool : minos <= $MACOSX_DEPLOYMENT_TARGET sur $n binaires"
}

verif_strings() {   # (c) pas de GPL / nonfree / version3 dans les chaînes de configuration + pas de x264/x265
	local f mauvais=0
	while IFS= read -r f; do
		if grep -q -E -- '--enable-(gpl|nonfree|version3)' < <(strings -a "$f"); then
			echo "  ÉCHEC  $f contient --enable-gpl / --enable-nonfree / --enable-version3"; mauvais=1
		fi
	done < <(liste_binaires | sort -u)
	[ "$mauvais" = 0 ] || die "(c) configuration GPL/non libre détectée"
	local nb_gpl
	nb_gpl="$(find "$(dossier_av)" "$PREFIX" \( -name 'libx264*' -o -name 'libx265*' \) | wc -l)"
	[ "$nb_gpl" -eq 0 ] || die "(c) des fichiers libx264*/libx265* sont présents"
	echo "  OK     (c) strings : ni --enable-gpl, ni --enable-nonfree, ni --enable-version3 ; pas de libx264/libx265"
}

verif_symboles_apple() {   # (h) symboles Apple importés : aucun introduit après la cible (13.0)
	local sdk liste frameworks f
	sdk="$(xcrun --sdk macosx --show-sdk-path)"
	liste="$(mktemp)"; frameworks="$(mktemp)"
	while IFS= read -r f; do
		{ nm -u "$f" 2>/dev/null | grep -E '^_(VT|CM|CV|CF|kVT|kCM|kCV|kCF|Audio|AU|kAudio)' || true; } >> "$liste"
		{ otool -L "$f" | grep -o '/System/Library/Frameworks/[^/]*\.framework' || true; } >> "$frameworks"
	done < <(liste_binaires | sort -u)
	"$PY" -I - "$sdk" "$MACOSX_DEPLOYMENT_TARGET" "$liste" "$frameworks" <<'PYEOF' || { rm -f "$liste" "$frameworks"; die "(h) symbole Apple trop récent pour macOS $MACOSX_DEPLOYMENT_TARGET (voir ci-dessus) : désactiver la fonction FFmpeg concernée dans CONFIGURE_ARGS, ne pas relever la cible"; }
import os, re, sys
sdk, cible, f_liste, f_fw = sys.argv[1:5]
def ver(x):
    return tuple(int(p) for p in x.split("."))
syms = sorted({l.strip() for l in open(f_liste) if l.strip()})
fws = sorted({l.strip() for l in open(f_fw) if l.strip()})
RX_COM = re.compile(r"/\*.*?\*/|//[^\n]*", re.S)           # commentaires : ignorés
RX_PRE = re.compile(r"^[ \t]*#(?:[^\n\\]|\\\n|\\.)*$", re.M)  # lignes de préprocesseur : ignorées
textes = []
for fw in fws:
    d = os.path.join(sdk, fw.lstrip("/"), "Headers")
    for racine, _, fichiers in os.walk(d):
        for n in fichiers:
            if n.endswith(".h"):
                try:
                    t = open(os.path.join(racine, n), errors="ignore").read()
                except OSError:
                    continue
                textes.append(RX_PRE.sub(" ", RX_COM.sub(" ", t)))
# Premier marqueur de disponibilité de la déclaration (jamais la version de dépréciation, qui vient après)
PAT = re.compile(
    r"macos\(\s*([0-9]+(?:\.[0-9]+)?)"
    r"|STARTING\(\s*([0-9]+)_([0-9]+)"
    r"|__MAC_([0-9]+)_([0-9]+)"
    r"|MAC_OS_X_VERSION_([0-9]+)_([0-9]+)"
)
def premier(bloc):
    m = PAT.search(bloc)
    if not m:
        return None
    g = m.groups()
    if g[0]:
        return g[0]
    for i in (1, 3, 5):
        if g[i]:
            return g[i] + "." + g[i + 1]
def introduit(nom):
    nom = nom.lstrip("_")
    # déclaration : nom suivi de « ( », « ; », « [ », « = » ou d'une macro de disponibilité
    motif = re.compile(r"\b" + re.escape(nom) + r"\b(?=\s*(?:\(|;|\[|=|[A-Z_]{3,}))")
    meilleur = None
    for t in textes:
        for m in motif.finditer(t):
            debut = max(t.rfind(";", 0, m.start()), t.rfind("}", 0, m.start())) + 1
            fin = t.find(";", m.end())
            bloc = t[debut:(fin if fin != -1 else m.end() + 600)]
            v = premier(bloc)
            if v and (meilleur is None or ver(v) > ver(meilleur)):
                meilleur = v
    return meilleur
trop_recents, inconnus = [], []
for s in syms:
    v = introduit(s)
    if v is None:
        inconnus.append(s)
    elif ver(v) > ver(cible):
        trop_recents.append((s, v))
print(f"  {len(syms)} symboles Apple importés, SDK {sdk}")
for s, v in trop_recents:
    print(f"  ÉCHEC  {s} : introduit dans macOS {v} > {cible}")
if inconnus:
    print(f"  INFO   {len(inconnus)} symboles sans indication de version dans les en-têtes (considérés anciens) :")
    print("         " + " ".join(inconnus[:40]) + (" ..." if len(inconnus) > 40 else ""))
sys.exit(1 if trop_recents else 0)
PYEOF
	rm -f "$liste" "$frameworks"
	echo "  OK     (h) symboles Apple : aucun introduit après macOS $MACOSX_DEPLOYMENT_TARGET d'après les en-têtes du SDK"
}

lancer_verifications() {
	etape "Vérifications"
	verif_strings
	verif_otool
	verif_minos
	verif_symboles_apple
	local opts=()
	[ "$DECODE_ONLY" = 1 ] && opts+=(--no-encode)
	[ -n "$TEST_MEDIA_DIR" ] && opts+=(--media-dir "$TEST_MEDIA_DIR")
	# -I : ignore PYTHONPATH et le dossier courant ; aucune variable DYLD : on teste l'installation telle quelle
	"$PY" -I "$ICI/verif_pyav_lgpl.py" ${opts[@]+"${opts[@]}"} || die "(a, b, d, g) vérifications Python en échec (voir ci-dessus)"
	echo
	echo "pip show av :"; "$PY" -m pip show av | grep -E '^(Name|Version|Location)'
}

if [ "$MODE" = "verifier" ]; then lancer_verifications; exit 0; fi

# =================================================================================================
# Outils
# =================================================================================================
etape "Outils de compilation"
for t in clang make pkg-config nasm meson ninja otool vtool install_name_tool codesign strings curl shasum; do
	command -v "$t" >/dev/null 2>&1 || die "outil manquant : $t   (brew install pkg-config nasm meson ninja ; xcode-select --install)"
done
mkdir -p "$SRC" "$ARCHIVES" "$LOGS" "$PREFIX"

fetch() {   # nom url sha256_attendu(facultatif)
	local nom="$1" url="$2" attendu="$3" fichier
	fichier="$ARCHIVES/$(basename "$url")"
	if [ ! -f "$fichier" ]; then
		echo "Téléchargement : $url"
		curl -fL --retry 5 --retry-delay 5 -o "$fichier.part" "$url" && mv "$fichier.part" "$fichier"
	fi
	local somme; somme="$(shasum -a 256 "$fichier" | awk '{print $1}')"
	if [ -n "$attendu" ] && [ "$somme" != "$attendu" ]; then
		rm -f "$fichier"; die "$nom : SHA-256 inattendu ($somme au lieu de $attendu)"
	fi
	echo "$nom : $(basename "$fichier")  sha256=$somme"
	rm -rf "${SRC:?}/$nom"; mkdir -p "$SRC/$nom"
	tar -xf "$fichier" -C "$SRC/$nom" --strip-components=1
	printf -v "SHA_$nom" '%s' "$somme"
	printf -v "FICHIER_$nom" '%s' "$(basename "$fichier")"
}

# =================================================================================================
# 1. dav1d (statique, lié dans libavcodec : pas de dylib supplémentaire à embarquer)
# =================================================================================================
CONFIG_REV=2                                      # à incrémenter quand la ligne configure change
TAMPON="$PREFIX/.ok_ffmpeg_${FFMPEG_VERSION}_rev${CONFIG_REV}_dav1d_${DAV1D_VERSION}_${MACOSX_DEPLOYMENT_TARGET}_decode${DECODE_ONLY}"
if [ "$FORCE" != 1 ] && [ -f "$TAMPON" ]; then
	etape "FFmpeg $FFMPEG_VERSION déjà compilé pour cette configuration (FORCE=1 pour refaire)"
	# on relit quand même les empreintes pour INFO_BUILD.txt
	fetch ffmpeg "https://ffmpeg.org/releases/ffmpeg-$FFMPEG_VERSION.tar.xz" "$FFMPEG_SHA256"
	fetch dav1d "https://code.videolan.org/videolan/dav1d/-/archive/$DAV1D_VERSION/dav1d-$DAV1D_VERSION.tar.gz" "$DAV1D_SHA256"
else
	rm -f "$PREFIX"/.ok_*
	etape "dav1d $DAV1D_VERSION"
	fetch dav1d "https://code.videolan.org/videolan/dav1d/-/archive/$DAV1D_VERSION/dav1d-$DAV1D_VERSION.tar.gz" "$DAV1D_SHA256"
	( cd "$SRC/dav1d" && meson setup build --prefix="$PREFIX" --libdir=lib --buildtype=release --default-library=static \
		-Denable_tools=false -Denable_tests=false \
		&& ninja -C build -j"$JOBS" && ninja -C build install ) > "$LOGS/dav1d.log" 2>&1 \
		|| { tail -n 40 "$LOGS/dav1d.log"; die "dav1d (journal : $LOGS/dav1d.log)"; }

	# =============================================================================================
	# 2. FFmpeg — LGPL uniquement, décodage + VideoToolbox/AudioToolbox
	# =============================================================================================
	etape "FFmpeg $FFMPEG_VERSION (LGPL 2.1+)"
	fetch ffmpeg "https://ffmpeg.org/releases/ffmpeg-$FFMPEG_VERSION.tar.xz" "$FFMPEG_SHA256"

	CONFIGURE_ARGS=(
		--prefix="$PREFIX"
		--enable-shared --disable-static
		--disable-programs --disable-doc --disable-debug
		--disable-gpl --disable-nonfree --disable-version3     # LGPL 2.1+ : jamais ces trois options
		--disable-autodetect                                   # rien n'est lié « par hasard » (Homebrew, etc.)
		--enable-pthreads
		--enable-zlib --enable-bzlib                           # bibliothèques du système macOS
		--enable-iconv --extra-libs=-liconv                    # libiconv du système (/usr/lib)
		--enable-videotoolbox --enable-audiotoolbox            # frameworks Apple
		--enable-libdav1d                                      # AV1 (BSD), statique
		--disable-filter=transpose_vt                          # exige VTPixelRotationSession : symbole absent des macOS plus anciens
		--pkg-config-flags=--static
		--arch="$ARCH"
		--extra-cflags="$CFLAGS"
		--extra-ldflags="$LDFLAGS"
		--install-name-dir='@rpath'                            # libavcodec.62.dylib → @rpath/libavcodec.62.dylib
	)
	[ "$DECODE_ONLY" = 1 ] && CONFIGURE_ARGS+=(--disable-encoders)

	( cd "$SRC/ffmpeg" && ./configure "${CONFIGURE_ARGS[@]}" && make -j"$JOBS" && make install ) > "$LOGS/ffmpeg.log" 2>&1 \
		|| { tail -n 60 "$LOGS/ffmpeg.log"; die "FFmpeg (journal : $LOGS/ffmpeg.log)"; }

	for flag in GPL NONFREE VERSION3; do
		grep -q "^#define CONFIG_$flag 0" "$SRC/ffmpeg/config.h" || die "FFmpeg : CONFIG_$flag actif, refusé"
	done
	for dispo in LIBX264 LIBX265 LIBFDK_AAC; do
		if grep -q "^#define CONFIG_$dispo 1" "$SRC/ffmpeg/config.h"; then die "FFmpeg : CONFIG_$dispo actif, refusé"; fi
	done

	# --- Obligation d'information LGPL : ligne configure exacte + versions des sources -----------------
	{
		echo "# Ligne ./configure exécutée pour FFmpeg $FFMPEG_VERSION ($ARCH) — générée par COMPILER_FFMPEG_LGPL_PYAV.sh"
		printf './configure'; printf ' %q' "${CONFIGURE_ARGS[@]}"; echo
		echo
		echo "# Chaîne de configuration enregistrée par FFmpeg lui-même (config.h) :"
		grep '^#define FFMPEG_CONFIGURATION' "$SRC/ffmpeg/config.h"
	} > "$FICHIER_CONFIGURE"
	mkdir -p "$PREFIX/licences"
	cp "$SRC/ffmpeg/COPYING.LGPLv2.1" "$SRC/ffmpeg/LICENSE.md" "$PREFIX/licences/" 2>/dev/null || true
	cp "$SRC/dav1d/COPYING" "$PREFIX/licences/dav1d-COPYING.txt" 2>/dev/null || true
	touch "$TAMPON"
fi

# shellcheck disable=SC2154  # SHA_* et FICHIER_* sont créés par fetch() via printf -v
# --- Fichier d'information (versions, empreintes, ligne configure), toujours régénéré ----------------
{
	echo "FFmpeg LGPL pour PyAV — informations de construction"
	echo "Date              : $(date -u +%Y-%m-%dT%H:%M:%SZ)"
	echo "Machine           : $(uname -m), macOS $(sw_vers -productVersion), cible minimale $MACOSX_DEPLOYMENT_TARGET"
	echo "Compilateur       : $(clang --version | head -n1)"
	echo "FFmpeg            : $FFMPEG_VERSION   ($FICHIER_ffmpeg, sha256 $SHA_ffmpeg)"
	echo "                    https://ffmpeg.org/releases/$FICHIER_ffmpeg"
	echo "dav1d             : $DAV1D_VERSION   ($FICHIER_dav1d, sha256 $SHA_dav1d)"
	echo "                    https://code.videolan.org/videolan/dav1d/-/archive/$DAV1D_VERSION/$FICHIER_dav1d"
	echo "PyAV              : $PYAV_VERSION   (sdist PyPI, compilé depuis les sources, sans modification)"
	echo "Licence FFmpeg    : LGPL version 2.1 ou ultérieure (sans --enable-gpl / --enable-version3 / --enable-nonfree)"
	echo "Décodage seul     : $([ "$DECODE_ONLY" = 1 ] && echo oui || echo non)"
	echo
	cat "$FICHIER_CONFIGURE"
} > "$PREFIX/INFO_BUILD.txt"

# =================================================================================================
# 3. PyAV depuis les sources, lié à ce FFmpeg
# =================================================================================================
etape "PyAV $PYAV_VERSION depuis les sources"
export ARCHFLAGS="-arch $ARCH"     # Python.org est universel : sans cela, l'éditeur de liens refuserait nos dylibs mono-architecture
"$PY" -m pip install --upgrade pip >/dev/null 2>&1 || true
"$PY" -m pip uninstall -y av >/dev/null 2>&1 || true
"$PY" -m pip install --no-binary av --no-cache-dir --force-reinstall --no-deps "av==$PYAV_VERSION" \
	> "$LOGS/pyav.log" 2>&1 || { tail -n 60 "$LOGS/pyav.log"; die "pip install av (journal : $LOGS/pyav.log)"; }
echo "PyAV installé : $("$PY" -m pip show av | awk '/^Version/{print $2}')"

# =================================================================================================
# 4. Relocalisation : bibliothèques FFmpeg copiées dans av/.dylibs (même disposition que les roues PyPI)
#    et chemins @loader_path : le venv ne dépend plus du dossier du projet, PyInstaller suit la chaîne.
# =================================================================================================
etape "Relocalisation dans av/.dylibs"
AV_DIR="$(dossier_av)"
DYLIBS="$AV_DIR/.dylibs"
rm -rf "$DYLIBS"; mkdir -p "$DYLIBS"

a_rpath() { grep -x -F -- "$2" >/dev/null < <(otool -l "$1" | awk '/LC_RPATH/{r=1} r&&/path /{print $2; r=0}'); }
ajoute_rpath() { a_rpath "$1" "$2" || install_name_tool -add_rpath "$2" "$1"; }
retire_rpath() { ! a_rpath "$1" "$2" || install_name_tool -delete_rpath "$2" "$1"; }

for f in "$PREFIX"/lib/lib*.dylib; do
	[ -L "$f" ] && continue                                   # seulement les vrais fichiers (pas les liens libxxx.dylib)
	id="$(otool -D "$f" | tail -n1)"; nom="${id##*/}"          # ex. @rpath/libavcodec.62.dylib → libavcodec.62.dylib
	cp "$f" "$DYLIBS/$nom"; chmod u+w "$DYLIBS/$nom"
	ajoute_rpath "$DYLIBS/$nom" "@loader_path"                 # les dylibs se retrouvent entre elles
	codesign --force --sign - "$DYLIBS/$nom" >/dev/null 2>&1
	echo "  $nom"
done
for lib in "${LIBS_FFMPEG[@]}"; do ls "$DYLIBS"/lib$lib.*.dylib >/dev/null 2>&1 || die "lib$lib absente de $DYLIBS"; done

nb=0
while IFS= read -r so; do
	rel="${so#"$AV_DIR"/}"; profondeur="$(printf '%s' "$rel" | awk -F/ '{print NF-1}')"
	chemin="@loader_path/"
	for ((k = 0; k < profondeur; k++)); do chemin="${chemin}../"; done
	chemin="${chemin}.dylibs"
	retire_rpath "$so" "$PREFIX/lib"
	ajoute_rpath "$so" "$chemin"
	codesign --force --sign - "$so" >/dev/null 2>&1           # install_name_tool invalide la signature (obligatoire sur arm64)
	nb=$((nb+1))
done < <(find "$AV_DIR" -name '*.so' -type f)
echo "  $nb modules PyAV (.so) mis à jour"

lancer_verifications

etape "TERMINÉ"
echo "Préfixe FFmpeg          : $PREFIX"
echo "Ligne configure exacte  : $FICHIER_CONFIGURE   (copie dans $PREFIX/INFO_BUILD.txt)"
echo "Sources à conserver     : $ARCHIVES"
echo "PyAV et ses dylibs      : $DYLIBS"
