#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
# Fail if the mobile and desktop HLS implementations drift apart.
python3 - <<'CHECK'
from pathlib import Path
def download_code(path, stop):
    code = Path(path).read_text()
    return code[code.index("    private func assemble"):code.index(stop)]
mac = download_code("macOS/Sources/Downloads.swift", "        let helper = Bundle.main")
ios = download_code("LectureStream/Downloads.swift", "        try await Self.remux")
if mac != ios:
    raise SystemExit("Mobile and desktop HLS download code differ")
print("HLS download code matches macOS")
CHECK
bash scripts/build-av.sh macosx
base="$PWD/build/av-macosx"
# Compile the mobile store and its actual C bridge on the Mac test runner.
sed '/^struct DownloadOptionsView:/,$d' LectureStream/Downloads.swift > build/MobileStore.swift
sed -e 's/inputs: inputs, destination: output, helper: helper/inputs: inputs, destination: output/' \
    -e '/let helper = URL/d' macOS/Tests/DownloadChecks.swift > build/MobileChecks.swift
xcrun clang -I"$base/include" -c LectureStream/Remux.c -o build/Remux.o
xcrun swiftc -swift-version 5 -import-objc-header LectureStream/Remux.h \
  LectureStream/Models.swift build/MobileStore.swift build/MobileChecks.swift build/Remux.o \
  -L"$base/lib" -lavformat -lavcodec -lavutil -lz -liconv -lbz2 \
  -framework CoreFoundation -framework CoreVideo -framework CoreMedia -framework VideoToolbox \
  -framework AudioToolbox -framework Security -o build/MobileChecks
base64 -D -i macOS/Tests/lecture.ts.b64 -o build/sample.ts
build/MobileChecks embedded "$PWD/build/sample.ts"
