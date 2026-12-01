#!/bin/bash
# libmpv LGPL pour macOS (arm64 ou x86_64).
# Adapté de buildscripts/macos/build.sh de github.com/beeremy/eka-libmpv (licence MIT, voir LICENCE-scripts.txt).
# Changements : toute fonction manquante est une erreur (b_lundef=true), osdep/utils-mac.c ajouté sans Cocoa,
# bibliothèques C++/Apple liées, sorties avfoundation/audiounit désactivées, Secure Transport au lieu de mbedtls
# (FFmpeg sans --enable-version3), détection automatique de FFmpeg coupée, archives sources conservées.
#
# Usage : bash build.sh <dossier de travail>   (outils : meson ninja nasm pkg-config cmake)
set -eo pipefail

v_ffmpeg=9.1
v_mpv=0.42.0
v_libplacebo=7.387.0
v_dav1d=1.5.5
v_freetype=2.15.0
v_fribidi=1.0.18
v_harfbuzz=15.2.0
v_libunibreak=8.0
v_libass=0.17.5

here="$(cd "$(dirname "$0")" && pwd)"
arch="${RGS_ARCH:-$(uname -m)}"
case "$arch" in arm64|x86_64) ;; *) echo "architecture inconnue : $arch"; exit 1 ;; esac
[ "$(uname -m)" = "$arch" ] || { echo "construire sur une machine $arch (machine : $(uname -m))"; exit 1; }
[ -n "$1" ] || { echo "usage : bash build.sh <dossier de travail>"; exit 2; }
mkdir -p "$1"; work="$(cd "$1" && pwd)"
src="$work/src"; prefix="$work/prefix"; dist="$work/dist"; archives="$work/archives"; out="$work/out"
mkdir -p "$src" "$prefix" "$dist" "$archives"

export MACOSX_DEPLOYMENT_TARGET=12.0
export CFLAGS="-O2 -arch $arch -mmacosx-version-min=$MACOSX_DEPLOYMENT_TARGET -I$prefix/include"
export CXXFLAGS="$CFLAGS"
export LDFLAGS="-arch $arch -mmacosx-version-min=$MACOSX_DEPLOYMENT_TARGET -L$prefix/lib"
# Seules nos bibliothèques : jamais celles de Homebrew (certaines y sont construites en GPL).
export PKG_CONFIG_LIBDIR="$prefix/lib/pkgconfig"
unset PKG_CONFIG_PATH
jobs=$(sysctl -n hw.ncpu)

fetch() { # nom url
	[ -d "$src/$1" ] && return 0
	echo "== téléchargement de $1"
	local file
	file="$archives/$1-$(basename "$2")"
	curl -fL --retry 5 --retry-delay 5 -o "$file" "$2"
	mkdir -p "$src/$1"
	tar -xf "$file" -C "$src/$1" --strip-components=1
}

meson_static() { # dossier options…
	local dir="$1"; shift
	(cd "$src/$dir" && meson setup build --prefix="$prefix" --libdir=lib --buildtype=release --default-library=static \
		"$@" && ninja -C build -j"$jobs" && ninja -C build install)
}

fetch dav1d "https://code.videolan.org/videolan/dav1d/-/archive/$v_dav1d/dav1d-$v_dav1d.tar.gz"
fetch ffmpeg "https://ffmpeg.org/releases/ffmpeg-$v_ffmpeg.tar.xz"
fetch freetype "https://download.savannah.gnu.org/releases/freetype/freetype-$v_freetype.tar.xz"
fetch fribidi "https://github.com/fribidi/fribidi/releases/download/v$v_fribidi/fribidi-$v_fribidi.tar.xz"
fetch harfbuzz "https://github.com/harfbuzz/harfbuzz/releases/download/$v_harfbuzz/harfbuzz-$v_harfbuzz.tar.xz"
fetch libunibreak "https://github.com/adah1972/libunibreak/releases/download/libunibreak_${v_libunibreak/./_}/libunibreak-$v_libunibreak.tar.gz"
fetch libass "https://github.com/libass/libass/releases/download/$v_libass/libass-$v_libass.tar.xz"
fetch mpv "https://github.com/mpv-player/mpv/archive/v$v_mpv.tar.gz"
if [ ! -d "$src/libplacebo" ]; then
	git clone --depth 1 --recursive --shallow-submodules -b "v$v_libplacebo" \
		https://code.videolan.org/videolan/libplacebo.git "$src/libplacebo"
	git -C "$src/libplacebo" rev-parse HEAD > "$archives/libplacebo-commit.txt"
	tar -czf "$archives/libplacebo-$v_libplacebo.tar.gz" --exclude='.git' -C "$src" libplacebo
fi

echo "== dav1d"
meson_static dav1d -Denable_tools=false -Denable_tests=false

echo "== FFmpeg (LGPL 2.1+)"
(cd "$src/ffmpeg" && ./configure --prefix="$prefix" --enable-shared --disable-static --disable-programs \
	--disable-doc --disable-debug --disable-gpl --disable-nonfree --disable-version3 --disable-autodetect \
	--enable-pthreads --enable-zlib --enable-bzlib --enable-iconv --extra-libs=-liconv --enable-videotoolbox --enable-audiotoolbox \
	--enable-securetransport --enable-libdav1d --pkg-config-flags=--static \
	--arch="$arch" --extra-cflags="$CFLAGS" --extra-ldflags="$LDFLAGS" --install-name-dir='@rpath' \
	&& make -j"$jobs" && make install)
for flag in GPL NONFREE VERSION3; do
	grep -q "^#define CONFIG_$flag 0" "$src/ffmpeg/config.h" || { echo "FFmpeg : CONFIG_$flag actif, refusé"; exit 1; }
done

echo "== freetype, fribidi, harfbuzz, libunibreak, libass"
meson_static freetype -Dharfbuzz=disabled -Dpng=disabled -Dbrotli=disabled -Dbzip2=disabled -Dzlib=disabled
meson_static fribidi -Ddocs=false -Dtests=false -Dbin=false
meson_static harfbuzz -Dtests=disabled -Ddocs=disabled -Dglib=disabled -Dgobject=disabled -Dcairo=disabled \
	-Dicu=disabled -Dfreetype=enabled -Dutilities=disabled
(cd "$src/libunibreak" && ./configure --prefix="$prefix" --disable-shared --enable-static && make -j"$jobs" && make install)
meson_static libass -Dfontconfig=disabled -Dcoretext=enabled -Dlibunibreak=enabled -Dtest=disabled -Dprofile=disabled

echo "== libplacebo"
meson_static libplacebo -Dvulkan=disabled -Dopengl=enabled -Dd3d11=disabled -Ddemos=false -Dtests=false \
	-Dshaderc=disabled -Dglslang=disabled -Dlcms=disabled -Dxxhash=disabled -Dunwind=disabled

echo "== mpv : correction"
# Sans Cocoa, meson.build oublie osdep/utils-mac.c (cfstr_from_cstr), dont la sortie son CoreAudio a besoin.
python3 - "$src/mpv/meson.build" <<'PY'
import sys
path = sys.argv[1]
text = open(path, encoding="utf-8").read()
marker = "# RGS: utils-mac sans Cocoa"
if marker not in text:
    anchor = "jack_opt = get_option('jack').require("
    if text.count(anchor) != 1:
        sys.exit("meson.build : point d'insertion introuvable")
    fix = (marker + "\nif features['coreaudio'] and not features['cocoa']\n"
           "    sources += files('osdep/utils-mac.c')\nendif\n\n")
    open(path, "w", encoding="utf-8").write(text.replace(anchor, fix + anchor))
    print("meson.build corrigé")
PY

# Sans Cocoa (qui exige Swift depuis mpv 0.42) : l'app dessine l'image par l'API de rendu OpenGL.
echo "== mpv (LGPL)"
# b_lundef=true : mpv le met à false par défaut, ce qui laisse passer des fonctions manquantes.
(cd "$src/mpv" && LDFLAGS="$LDFLAGS -lc++ -lobjc -framework CoreFoundation -framework Foundation" \
	meson setup build --prefix="$prefix" --libdir=lib --buildtype=release --default-library=shared \
	-Db_lundef=true \
	-Dgpl=false -Dlibmpv=true -Dcplayer=false -Dtests=false -Dlua=disabled -Djavascript=disabled -Dlibarchive=disabled \
	-Dlcms2=disabled -Dmanpage-build=disabled -Dhtml-build=disabled -Dpdf-build=disabled -Dswift-build=disabled \
	-Dmacos-cocoa-cb=disabled -Dcocoa=disabled -Dgl-cocoa=disabled -Dvideotoolbox-gl=disabled -Dcoreaudio=enabled \
	-Davfoundation=disabled -Daudiounit=disabled \
	-Dx11=disabled -Dvulkan=disabled -Degl=disabled -Dsdl2-audio=disabled -Dsdl2-video=disabled \
	-Djpeg=disabled -Dzimg=disabled -Duchardet=disabled -Drubberband=disabled -Dvapoursynth=disabled \
	&& ninja -C build -j"$jobs" && ninja -C build install)
grep -Eq "#define HAVE_GPL 0" "$src/mpv/build/config.h" || { echo "mpv construit en GPL : refusé"; exit 1; }

grep -Eq "#define HAVE_COREAUDIO 1" "$src/mpv/build/config.h" || { echo "sortie son CoreAudio absente : refusé"; exit 1; }

echo "== assemblage"
rm -rf "$out" && mkdir -p "$out"
cp -L "$prefix"/lib/libmpv.2.dylib "$out/"
# Une copie par bibliothèque FFmpeg, sous le nom référencé par les autres (ex. libavcodec.63.dylib).
for file in "$prefix"/lib/lib*.dylib; do
	name="$(basename "$file")"
	case "$name" in
		libav*|libsw*) if [[ "$name" =~ ^lib[a-z]+\.[0-9]+\.dylib$ ]]; then cp -L "$file" "$out/"; fi ;;
	esac
done
for file in "$out"/*.dylib; do
	chmod u+w "$file"
	for rp in $(otool -l "$file" | awk '/cmd LC_RPATH/ {f=1} f && $1=="path" {print $2; f=0}'); do
		install_name_tool -delete_rpath "$rp" "$file"
	done
	install_name_tool -id "@rpath/$(basename "$file")" "$file"
	for dep in $(otool -L "$file" | awk 'NR>2 {print $1}'); do
		case "$dep" in
			@rpath/*|"$prefix"/*) install_name_tool -change "$dep" "@loader_path/$(basename "$dep")" "$file" ;;
		esac
	done
	codesign --force --sign - "$file"
done

for file in "$out"/*.dylib; do
	if otool -L "$file" | tail -n +3 | awk '$1 !~ /^(@loader_path|\/usr\/lib|\/System)/ {print; bad=1} END {exit bad}'; then
		:
	else
		echo "dépendance inattendue dans $(basename "$file") : refusé"; exit 1
	fi
	# Le défaut du premier bundle : des fonctions cherchées « à l'aveugle » au chargement.
	symbols="$(nm -m -u "$file")"
	if echo "$symbols" | grep "dynamically looked up"; then
		echo "fonctions sans fournisseur dans $(basename "$file") : refusé"; exit 1
	fi
done
echo "dépendances et symboles vérifiés"

echo "== sources (obligation LGPL)"
cp "$here/build.sh" "$here/verif_libmpv.py" "$here/test_lecture_libmpv.py" "$here/LICENCE-scripts.txt" "$archives/"
(cd "$archives" && shasum -a 256 * > "$work/SHA256-sources.txt")
cp "$work/SHA256-sources.txt" "$archives/"
tar -czf "$dist/sources-mpv-$arch.tar.gz" -C "$archives" .
