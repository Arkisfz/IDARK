#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
swift scripts/generate_icon.swift
rm -rf build Payload IPAIconNameEditor.ipa
xcodebuild \
  -project IPAIconNameEditor.xcodeproj \
  -scheme IPAIconNameEditor \
  -configuration Release \
  -sdk iphoneos \
  -arch arm64 \
  -derivedDataPath build/DerivedData \
  CODE_SIGNING_ALLOWED=NO \
  CODE_SIGNING_REQUIRED=NO \
  build
APP_PATH="$(find build/DerivedData/Build/Products/Release-iphoneos -maxdepth 1 -name '*.app' -print -quit)"
test -n "$APP_PATH"
mkdir Payload
cp -R "$APP_PATH" Payload/
chmod +x Payload/IPAIconNameEditor.app/IPAIconNameEditor
/usr/bin/zip -qry IPAIconNameEditor.ipa Payload
ls -lh IPAIconNameEditor.ipa
shasum -a 256 IPAIconNameEditor.ipa
