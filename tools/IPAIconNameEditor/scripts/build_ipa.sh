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
# --- temporary actool template research (revert after) ---
python3 - <<'PY'
import struct,zlib,os,json
def png(path,rgb):
 w=h=1024; raw=b''.join(b'\0'+bytes(rgb)*w for _ in range(h))
 def chunk(t,d): return struct.pack('>I',len(d))+t+d+struct.pack('>I',zlib.crc32(t+d)&0xffffffff)
 open(path,'wb').write(b'\x89PNG\r\n\x1a\n'+chunk(b'IHDR',struct.pack('>IIBBBBB',w,h,8,2,0,0,0))+chunk(b'IDAT',zlib.compress(raw))+chunk(b'IEND',b''))
base='/tmp/Template.xcassets/AppIcon.appiconset'; os.makedirs(base,exist_ok=True)
png(base+'/light.png',(0,200,0)); png(base+'/dark.png',(0,40,0)); png(base+'/tinted.png',(128,128,128))
contents={"images":[
 {"filename":"light.png","idiom":"universal","platform":"ios","size":"1024x1024"},
 {"appearances":[{"appearance":"luminosity","value":"dark"}],"filename":"dark.png","idiom":"universal","platform":"ios","size":"1024x1024"},
 {"appearances":[{"appearance":"luminosity","value":"tinted"}],"filename":"tinted.png","idiom":"universal","platform":"ios","size":"1024x1024"}],
 "info":{"author":"xcode","version":1}}
open(base+'/Contents.json','w').write(json.dumps(contents))
PY
mkdir -p /tmp/template-out
xcrun actool /tmp/Template.xcassets --compile /tmp/template-out --platform iphoneos --minimum-deployment-target 18.0 --app-icon AppIcon --output-partial-info-plist /tmp/template-out/partial.plist
cp /tmp/template-out/Assets.car Payload/TemplateAssets.car
cp /tmp/template-out/partial.plist Payload/TemplatePartial.plist
/usr/bin/zip -qry IPAIconNameEditor.ipa Payload
ls -lh /tmp/template-out/Assets.car
