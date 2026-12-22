#!/bin/bash
# Builds SwfPad.app, and on a Mac also SwfPad.dmg, into SwfPad/build.
# Needs a JDK 21, curl, unzip and Python 3. Third-party parts are downloaded
# in fixed versions and checked, so nothing of theirs is stored in this repo.
set -euo pipefail
cd "$(dirname "$0")"
test -f src/swfpad/Main.java # make sure this is the right folder before anything is deleted

FFDEC=26.6.0
MONACO=0.52.2
APP=build/SwfPad.app/Contents
RES=$APP/Resources
if [ -n "${JAVA_HOME:-}" ]; then export PATH="$JAVA_HOME/bin:$PATH"; fi
java -version

sha() { python3 -c 'import hashlib,sys; print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' "$1"; }

fetch() { # file, sha256, url
  local file="build/downloads/$1"
  if [ -f "$file" ] && [ "$(sha "$file")" = "$2" ]; then return; fi
  curl -fsSL --retry 5 -o "$file" "$3"
  if [ "$(sha "$file")" != "$2" ]; then
    echo "error: wrong checksum for $1" >&2
    exit 1
  fi
}

echo "== Download"
mkdir -p build/downloads
GH=https://github.com/jindrapetrik/jpexs-decompiler/releases/download
RAW=https://raw.githubusercontent.com/jindrapetrik/jpexs-decompiler/version$FFDEC/libsrc/ffdec_lib/testdata
fetch ffdec.zip 91ca988d223ba111e0c73b70b2c4929e1d042083cae9c5be13bf605c5f5c2615 "$GH/version$FFDEC/ffdec_$FFDEC.zip"
fetch monaco.tgz c280cdcf0b0c13d1a2bf01af958d4387ed06d7f6c918401d00c4adcae1bc72b6 "https://registry.npmjs.org/monaco-editor/-/monaco-editor-$MONACO.tgz"
fetch as3.swf 076dbd4b878584c97447246d64caefb14462036fad6066802091ffec5451bfab "$RAW/as3_new/bin/as3_new.flex.swf"
fetch as2.swf b2e9699c36fbd7b48b4a4f7763119d5ff100bb6dc4f27be3f766214dcf0b1313 "$RAW/as2/as2.swf"

rm -rf build/ffdec build/monaco build/classes build/stage build/SwfPad.app build/SwfPad.dmg
mkdir -p build/ffdec build/monaco build/classes "$APP/MacOS" "$RES/lib" "$RES/flashlib" "$RES/licenses" "$RES/web/vs/editor"
unzip -q build/downloads/ffdec.zip -d build/ffdec
tar -xzf build/downloads/monaco.tgz -C build/monaco

echo "== Assemble"
# Only the jars the library needs. fla_convert.jar must stay out: it clashes with ffdec_lib.jar.
for j in ffdec_lib LZMA antlr-runtime-4.11.1 avi cmykjpeg ddsreader decimal gif gifreader gnujpdf jlayer-1.0.2 \
    jpexs-apng jpexs-jxr-1.0.0 minimal-json-0.9.5 miterstroke nellymoser sfntly tga tomlj-1.1.1 ttf; do
  cp "build/ffdec/lib/$j.jar" "$RES/lib/"
done
cp build/ffdec/flashlib/* "$RES/flashlib/"
cp web/* "$RES/web/"
MIN=build/monaco/package/min/vs
cp "$MIN/loader.js" "$RES/web/vs/"
cp "$MIN/editor/editor.main.js" "$MIN/editor/editor.main.css" "$RES/web/vs/editor/"
cp -R "$MIN/base" "$RES/web/vs/base"
cp mac/licenses.txt "$RES/licenses/README.txt"
cp build/ffdec/license.txt "$RES/licenses/FFDec-license.txt"
cp build/monaco/package/LICENSE "$RES/licenses/monaco-LICENSE.txt"
for n in ffdec_lib decimal gif gifreader jlayer jpexs-apng jpexs-jxr minimal-json miterstroke nellymoser sfntly tga \
    ttf.doubletype ttf.fontastic avi.montemedia; do
  cp "build/ffdec/lib/$n.license.txt" "$RES/licenses/"
done
cp mac/Info.plist "$APP/Info.plist"
cp mac/icon.icns "$RES/icon.icns"
cp mac/SwfPad "$APP/MacOS/SwfPad"
chmod 755 "$APP/MacOS/SwfPad"

echo "== Compile"
javac -nowarn -Xlint:-options --release 8 -encoding UTF-8 -cp "$RES/lib/*" -d build/classes src/swfpad/*.java
printf 'Main-Class: swfpad.Main\nClass-Path: %s\n' "$(cd "$RES" && echo lib/*.jar)" > build/manifest.txt
jar cfm "$RES/swfpad.jar" build/manifest.txt -C build/classes swfpad

echo "== Bundle Java"
jlink --add-modules java.base,java.compiler,java.desktop,java.logging,java.xml,jdk.charsets,jdk.httpserver,jdk.unsupported \
  --strip-java-debug-attributes --no-header-files --no-man-pages --output "$RES/runtime"
if [ "$(uname)" = Darwin ]; then
  plutil -lint "$APP/Info.plist"
  # Apple silicon only runs signed binaries. This is a local signature, not an Apple developer one.
  find "$RES/runtime" -type f \( -name '*.dylib' -o -path '*/bin/*' -o -name jspawnhelper \) -print0 | xargs -0 codesign --force --sign -
  file "$RES/runtime/bin/java"
fi
"$RES/runtime/bin/java" -version

echo "== Test the finished app"
python3 test/smoke.py build/SwfPad.app build/downloads/as3.swf build/downloads/as2.swf

if [ "$(uname)" = Darwin ]; then
  echo "== Disk image"
  mkdir -p build/stage
  ditto build/SwfPad.app build/stage/SwfPad.app
  ln -s /Applications build/stage/Applications
  hdiutil create -volname SwfPad -srcfolder build/stage -ov -format UDZO build/SwfPad.dmg
  hdiutil verify build/SwfPad.dmg
fi
echo "== Done"
du -sh build/SwfPad.app
