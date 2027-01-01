#!/bin/zsh
set -euo pipefail

# One-click deploy script for RawHDRBridge (Windows Rust LAN Companion Server)
# Usage: ./BridgeServer/deploy-win.sh <ssh-host> <lan-ip> [photo-root] [port]
# Example: ./BridgeServer/deploy-win.sh win 192.168.1.100 'C:\Users\YourName\Pictures' 19470

SSH_HOST="${1:?Usage: $0 <ssh-host> <lan-ip> [photo-root] [port]}"
LAN_IP="${2:?Usage: $0 <ssh-host> <lan-ip> [photo-root] [port]}"
PHOTO_ROOT="${3:-}"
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
PREP_PS=$(python3 -c 'import base64; s="$dir = Join-Path $env:USERPROFILE \"RawHDRBridge\"; New-Item -ItemType Directory -Force -Path $dir | Out-Null; Stop-Process -Name raw-hdr-bridge -Force -ErrorAction SilentlyContinue; exit 0"; print(base64.b64encode(s.encode("utf-16le")).decode())')
ssh "$SSH_HOST" "powershell -NoProfile -EncodedCommand $PREP_PS"
scp "$EXE_PATH" "${SSH_HOST}:RawHDRBridge/raw-hdr-bridge.exe"

echo "\n4) Registering Windows startup Scheduled Task & starting service (port $PORT)..."
START_PS=$(python3 - "$PHOTO_ROOT" "$PORT" << 'PY'
import base64, sys
photo_root, port = sys.argv[1], sys.argv[2]
root_expr = f'"{photo_root}"' if photo_root else '(Join-Path $env:USERPROFILE "Pictures")'
script = f'''
$taskName = "RawHDRBridge"
$dir = Join-Path $env:USERPROFILE "RawHDRBridge"
$exe = Join-Path $dir "raw-hdr-bridge.exe"
$root = {root_expr}
$args = "--bind 0.0.0.0:{port} --root `"$root`""
try {{
  if (-not (Get-NetFirewallRule -DisplayName "RawHDRBridge" -ErrorAction SilentlyContinue)) {{
    New-NetFirewallRule -DisplayName "RawHDRBridge" -Direction Inbound -Protocol TCP -LocalPort {port} -Profile Private -Action Allow -ErrorAction Stop | Out-Null
  }}
}} catch {{
  Write-Output "FIREWALL_NOTE: non-admin"
}}
Unregister-ScheduledTask -TaskName $taskName -Confirm:$false -ErrorAction SilentlyContinue
$action = New-ScheduledTaskAction -Execute $exe -Argument $args -WorkingDirectory $dir
$triggerBoot = New-ScheduledTaskTrigger -AtStartup
$triggerLogon = New-ScheduledTaskTrigger -AtLogOn -User $env:USERNAME
$settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit (New-TimeSpan -Seconds 0) -RestartCount 3 -RestartInterval (New-TimeSpan -Minutes 1) -MultipleInstances IgnoreNew -Hidden
$principal = New-ScheduledTaskPrincipal -UserId $env:USERNAME -LogonType S4U -RunLevel Highest
Register-ScheduledTask -TaskName $taskName -Action $action -Trigger @($triggerBoot, $triggerLogon) -Settings $settings -Principal $principal -Description "RawHDRViewer high-speed LAN RAW bridge server" | Out-Null
Start-ScheduledTask -TaskName $taskName
Start-Sleep -Seconds 2
Get-Content (Join-Path $dir "bridge-config.json")
'''
print(base64.b64encode(script.encode("utf-16le")).decode())
PY
)
ssh "$SSH_HOST" "powershell -NoProfile -EncodedCommand $START_PS" > /tmp/raw_hdr_bridge_win_cfg.json

echo "\n5) Pairing token automatically into Mac RawHDRViewer..."
python3 - "$LAN_IP" "$PORT" << 'PY'
import json, os, sys
lan_ip, port = sys.argv[1], sys.argv[2]
with open('/tmp/raw_hdr_bridge_win_cfg.json') as f:
    raw = f.read()
start = raw.find('{')
if start < 0:
    raise SystemExit(f"Failed to read bridge-config.json from Windows:\n{raw}")
cfg = json.loads(raw[start:])
mac_dir = os.path.expanduser('~/Library/Application Support/RawHDRViewer')
os.makedirs(mac_dir, exist_ok=True)
out_path = os.path.join(mac_dir, 'bridges.json')
entry = {
    'id': 'win-lan-primary',
    'name': cfg.get('hostName', 'LAN-Bridge'),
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
curl -fsS --max-time 5 -H "Authorization: Bearer $TOKEN" "http://${LAN_IP}:${PORT}/api/v1/info"
echo "\n✅ Deployment complete!"
