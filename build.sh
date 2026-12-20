#!/bin/bash
# Compila ClaudeGafas en una Mac de GitHub Actions y, si hay claves, la sube a TestFlight.
set -euo pipefail

echo "== Preparando el proyecto =="
rm -rf App build
mkdir -p App/Assets.xcassets/AppIcon.appiconset build
cp ClaudeGafasApp.swift ContentView.swift VoiceAssistant.swift ClaudeClient.swift \
   KeychainStore.swift PreguntarAClaudeIntent.swift GlassesCamera.swift DebugLog.swift NaturalVoice.swift App/

# Icono 1024x1024 (naranja con unas gafas blancas), sin transparencia.
python3 - <<'PY'
import struct, zlib
W = H = 1024
cx1, cx2, cy, r, t = 350, 674, 540, 150, 34
rows = []
for y in range(H):
    row = bytearray(b"\x00")
    for x in range(W):
        white = False
        for cx in (cx1, cx2):
            d = ((x - cx) ** 2 + (y - cy) ** 2) ** 0.5
            if r - t <= d <= r:
                white = True
        if cx1 + r - 10 <= x <= cx2 - r + 10 and cy - 60 <= y <= cy - 60 + t:
            white = True
        row += b"\xff\xff\xff" if white else b"\xd9\x77\x57"
    rows.append(bytes(row))
def chunk(kind, data):
    c = struct.pack(">I", len(data)) + kind + data
    return c + struct.pack(">I", zlib.crc32(kind + data) & 0xffffffff)
png = b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", W, H, 8, 2, 0, 0, 0))
png += chunk(b"IDAT", zlib.compress(b"".join(rows), 9)) + chunk(b"IEND", b"")
open("App/Assets.xcassets/AppIcon.appiconset/icon-1024.png", "wb").write(png)
PY

cat > App/Assets.xcassets/Contents.json <<'EOF'
{ "info" : { "author" : "xcode", "version" : 1 } }
EOF
cat > App/Assets.xcassets/AppIcon.appiconset/Contents.json <<'EOF'
{
  "images" : [
    { "filename" : "icon-1024.png", "idiom" : "universal", "platform" : "ios", "size" : "1024x1024" }
  ],
  "info" : { "author" : "xcode", "version" : 1 }
}
EOF

echo "== Generando el proyecto de Xcode =="
if ! command -v xcodegen >/dev/null; then
  if curl -fsSL -o /tmp/xcodegen.zip https://github.com/yonaskolb/XcodeGen/releases/latest/download/xcodegen.zip; then
    unzip -q -o /tmp/xcodegen.zip -d /tmp/xcodegen
    export PATH="/tmp/xcodegen/xcodegen/bin:$PATH"
  fi
  command -v xcodegen >/dev/null || brew install xcodegen
fi
xcodegen generate
xcodebuild -version

if [ -z "${ASC_KEY_ID:-}" ] || [ -z "${ASC_ISSUER_ID:-}" ] || [ -z "${ASC_KEY_P8:-}" ] || [ -z "${TEAM_ID:-}" ]; then
  echo "== Faltan los secretos de Apple: solo compruebo que compila (sin firmar) =="
  xcodebuild -project ClaudeGafas.xcodeproj -scheme ClaudeGafas -configuration Release \
    -destination 'generic/platform=iOS' CODE_SIGNING_ALLOWED=NO build
  echo "Compila bien. Añade los secretos para subirla a TestFlight."
  exit 0
fi

echo "== Firmando y subiendo a TestFlight =="
KEY_DIR="$HOME/private_keys"
mkdir -p "$KEY_DIR"
KEY_PATH="$KEY_DIR/AuthKey_${ASC_KEY_ID}.p8"
# Normaliza la clave: acepta el archivo .p8 completo, o solo su contenido en una línea.
KEY_PATH="$KEY_PATH" python3 - <<'PY'
import os, re, sys, textwrap
raw = os.environ.get("ASC_KEY_P8", "")
m = re.search(r"-----BEGIN PRIVATE KEY-----(.*?)-----END PRIVATE KEY-----", raw, re.S)
body = re.sub(r"\s+", "", m.group(1) if m else raw)
print(f"Clave: cabecera BEGIN={'sí' if m else 'no'}, {len(body)} caracteres de contenido")
if len(body) < 150 or not re.fullmatch(r"[A-Za-z0-9+/=]+", body):
    print("ERROR: el secreto ASC_KEY_P8 no parece una clave privada .p8.")
    print("Debe ser el contenido del archivo AuthKey_XXXX.p8 (empieza por -----BEGIN PRIVATE KEY-----).")
    sys.exit(1)
pem = "-----BEGIN PRIVATE KEY-----\n" + "\n".join(textwrap.wrap(body, 64)) + "\n-----END PRIVATE KEY-----\n"
open(os.environ["KEY_PATH"], "w").write(pem)
PY
AUTH=(-allowProvisioningUpdates
      -authenticationKeyPath "$KEY_PATH"
      -authenticationKeyID "$ASC_KEY_ID"
      -authenticationKeyIssuerID "$ASC_ISSUER_ID")

# Se archiva sin firmar (la cuenta no tiene iPhones registrados para perfiles de desarrollo)
# y la firma de distribución la pone el paso de exportación con la clave de App Store Connect.
xcodebuild -project ClaudeGafas.xcodeproj -scheme ClaudeGafas -configuration Release \
  -destination 'generic/platform=iOS' -archivePath build/ClaudeGafas.xcarchive \
  DEVELOPMENT_TEAM="$TEAM_ID" CURRENT_PROJECT_VERSION="${GITHUB_RUN_NUMBER:-1}" \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY="" \
  archive

# El archivo se creó sin firmar: le pegamos los permisos (entitlements) de Wi-Fi que necesita
# la cámara de las gafas, para que la firma de distribución los incluya.
APP_PATH=$(ls -d build/ClaudeGafas.xcarchive/Products/Applications/*.app)
codesign --force --sign - --entitlements App/ClaudeGafas.entitlements "$APP_PATH"
codesign -d --entitlements - "$APP_PATH" || true

cat > build/ExportOptions.plist <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>method</key><string>app-store-connect</string>
  <key>destination</key><string>upload</string>
  <key>teamID</key><string>${TEAM_ID}</string>
  <key>signingStyle</key><string>automatic</string>
  <key>manageAppVersionAndBuildNumber</key><false/>
</dict>
</plist>
EOF

xcodebuild -exportArchive -archivePath build/ClaudeGafas.xcarchive \
  -exportOptionsPlist build/ExportOptions.plist -exportPath build/export "${AUTH[@]}"

rm -f "$KEY_PATH"
echo "Listo: la app se subió a App Store Connect. En unos minutos aparece en TestFlight."
