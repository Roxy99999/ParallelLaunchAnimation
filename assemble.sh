#!/bin/bash
# 手工组装 rootless deb：Theos 只负责编译，这里精确控制每个文件的位置。
set -u

ROOT="$(pwd)"
STAGE="$ROOT/final_stage"
JB="$STAGE/var/jb"
DLIB_DIR="$JB/Library/MobileSubstrate/DynamicLibraries"

rm -rf "$STAGE"
mkdir -p "$DLIB_DIR" "$STAGE/DEBIAN"

DYLIB="$ROOT/.theos/obj/debug/ParallelLaunchAnimation.dylib"
if [ ! -f "$DYLIB" ]; then echo "::error::missing dylib: $DYLIB"; exit 1; fi

RPATHS=$(otool -l "$DYLIB" 2>/dev/null | awk '/LC_RPATH/{f=1} f&&/path /{print $2; f=0}')
echo "dylib rpath: $RPATHS"
if ! echo "$RPATHS" | grep -q "/var/jb/usr/lib"; then
  echo "::error::dylib missing LC_RPATH /var/jb/usr/lib"
  exit 1
fi

echo "=== dylib 架构 ==="
lipo -info "$DYLIB" 2>&1 | while IFS= read -r line; do echo "::notice::[ARCH] $line"; done
if ! lipo -info "$DYLIB" 2>/dev/null | grep -q "arm64e"; then
  echo "::error::dylib missing arm64e slice — will NOT inject into A14 SpringBoard."
  exit 1
fi

cp "$DYLIB" "$DLIB_DIR/" || exit 1
cp "$ROOT/ParallelLaunchAnimation.plist" "$DLIB_DIR/" || exit 1
cp "$ROOT/control" "$STAGE/DEBIAN/control" || exit 1
printf '\n' >> "$STAGE/DEBIAN/control"

chmod -R 755 "$STAGE/var"
find "$STAGE" -type f -exec chmod 644 {} \;
chmod 755 "$DLIB_DIR/ParallelLaunchAnimation.dylib"

DEB_OUT="$ROOT/ParallelLaunchAnimation.deb"
DPKG_ERR=$(dpkg-deb -b "$STAGE" "$DEB_OUT" 2>&1)
DPKG_RC=$?
echo "$DPKG_ERR" | while IFS= read -r line; do echo "::notice::[DPKGERR] $line"; done
if [ $DPKG_RC -ne 0 ]; then echo "::error::dpkg-deb failed rc=$DPKG_RC"; exit 1; fi

echo "=== 关键文件校验 ==="
LIST=$(dpkg-deb -c "$DEB_OUT")
for key in \
  "var/jb/Library/MobileSubstrate/DynamicLibraries/ParallelLaunchAnimation.dylib" \
  "var/jb/Library/MobileSubstrate/DynamicLibraries/ParallelLaunchAnimation.plist"; do
  if echo "$LIST" | grep -q "$key"; then
    echo "::notice::[OK] $key"
  else
    echo "::error::[MISSING] $key"
    exit 1
  fi
done
echo "::notice::[CONTROL] $(dpkg-deb -f "$DEB_OUT" Package) $(dpkg-deb -f "$DEB_OUT" Version) $(dpkg-deb -f "$DEB_OUT" Maintainer)"
echo "DEB_SIZE=$(wc -c < "$DEB_OUT")"
