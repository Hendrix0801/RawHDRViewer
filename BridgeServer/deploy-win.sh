#!/bin/zsh
set -euo pipefail

# One-click deploy script for RawHDRBridge (Windows Rust LAN Companion Server)
# Usage: ./BridgeServer/deploy-win.sh [ssh-host] [lan-ip] [photo-root]
# Example: ./BridgeServer/deploy-win.sh win 192.168.1.22 "C:\\Users\\Hendrix\\Pictures"

SSH_HOST="${1:-win}"
LAN_IP="${2:-192.168.1.22}"
PHOTO_ROOT="${3:-C:\\Users\\Hendrix\\Pictures}"
PORT="${4:-19470}"

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
export PATH="/opt/homebrew/bin:$HOME/.cargo/bin:$PATH"

echo "1) Cross-compiling raw-hdr-bridge.exe (x86_64-pc-windows-gnu)..."
(cd "$SCRIPT_DIR" && cargo build --release --target x86_64-pc-windows-gnu)
EXE_PATH="$SCRIPT_DIR/target/x86_64-pc-windows-gnu/release/raw-hdr-bridge.exe"
ls -lh "$EXE_PATH"

echo "\n2) Checking SSH connectivity to $SSH_HOST ($LAN_IP)..."
ssh -o ConnectTimeout=5 "$SSH_HOST" "echo Connected to %COMPUTERNAME%"

echo "\n3) Uploading raw-hdr-bridge.exe to Windows..."
ssh "$SSH_HOST" "powershell -NoProfile -Command \"New-Item -ItemType Directory -Force -Path 'C:\Users\Hendrix\RawHDRBridge' | Out-Null; Stop-Process -Name raw-hdr-bridge -Force -ErrorAction SilentlyContinue\""
scp "$EXE_PATH" "${SSH_HOST}:C:/Users/Hendrix/RawHDRBridge/raw-hdr-bridge.exe"

echo "\n4) Starting detached background service on Windows (port $PORT)..."
ssh "$SSH_HOST" "powershell -NoProfile -Command \"
  \$exe = 'C:\Users\Hendrix\RawHDRBridge\raw-hdr-bridge.exe';
  \$dir = 'C:\Users\Hendrix\RawHDRBridge';
  try {
    if (-not (Get-NetFirewallRule -DisplayName 'RawHDRBridge' -ErrorAction SilentlyContinue)) {
      New-NetFirewallRule -DisplayName 'RawHDRBridge' -Direction Inbound -Protocol TCP -LocalPort $PORT -Profile Private -Action Allow -ErrorAction Stop | Out-Null
    }
  } catch {
    Write-Output 'Note: If firewall prompts on Windows, click Allow on Private network.'
  }
  Invoke-CimMethod -ClassName Win32_Process -MethodName Create -Arguments @{ CommandLine = \"\\\"\$exe\\\" --bind 0.0.0.0:$PORT --root \\\"$PHOTO_ROOT\\\"\"; CurrentDirectory = \$dir } | Out-Null;
  Start-Sleep -Seconds 2;
  Get-Content 'C:\Users\Hendrix\RawHDRBridge\bridge-config.json'
\"" > /tmp/raw_hdr_bridge_win_cfg.json

echo "\n5) Pairing token automatically into Mac RawHDRViewer..."
python3 - "$LAN_IP" "$PORT" << 'PY'
import json, os, sys
lan_ip, port = sys.argv[1], sys.argv[2]
with open('/tmp/raw_hdr_bridge_win_cfg.json') as f:
    raw = f.read()
start = raw.find('{')
cfg = json.loads(raw[start:])
mac_dir = os.path.expanduser('~/Library/Application Support/RawHDRViewer')
os.makedirs(mac_dir, exist_ok=True)
out_path = os.path.join(mac_dir, 'bridges.json')
entry = {
    'id': 'win-lan-primary',
    'name': cfg.get('hostName', 'Windows'),
    'baseURL': f'http://{lan_ip}:{port}',
    'token': cfg['token'],
}
with open(out_path, 'w') as f:
    json.dump([entry], f, indent=2)
print(f"Saved paired bridge config to {out_path}")
print(f"Endpoint: {entry['baseURL']} | Host: {entry['name']}")
PY
rm -f /tmp/raw_hdr_bridge_win_cfg.json

echo "\n6) Verifying live HTTP health check from Mac..."
TOKEN=$(python3 -c "import json, os; print(json.load(open(os.path.expanduser('~/Library/Application Support/RawHDRViewer/bridges.json')))[0]['token'])")
curl -fsS -H "Authorization: Bearer $TOKEN" "http://${LAN_IP}:${PORT}/api/v1/info"
echo "\n✅ Deployment complete!"
