<#
.SYNOPSIS
    Machine de developpement AWS pour Claude Code :
    Claude Desktop en SSH (via SSM, aucun port ouvert) + bureau graphique Amazon DCV.

.DESCRIPTION
    Actions :
      Create    Cree tout : connexion au bon compte, role IAM, groupe de securite sans port entrant,
                instance Ubuntu 24.04 (Docker, bureau XFCE, DCV, arret auto, menage hebdomadaire),
                cle SSH, ~/.ssh/config, budget.
      Join      Configure un autre PC pour une VM existante : cle SSH propre au PC, ~/.ssh/config.
      Start     Demarre la machine (et reconnecte le compte AWS si la session SSO a expire).
      Stop      Arrete la machine (seul le disque reste facture).
      Status    Affiche l'etat de la machine.
      Cost      Cout du mois en cours : VM AWS (estimation a jour + montant facture) et, si configure,
                abonnement Azure (-AzureSubscription, -AzureResourceGroup : memorises apres le premier appel).
      Dcv       Demarre si besoin, ouvre le tunnel DCV et le bureau dans le navigateur.
      OpenCode  Demarre si besoin, installe ou met a jour OpenCode 2 sur la VM pour l'application OpenCode
                (connexion par SSH). Avec -DeepSeekResource et -DeepSeekDeployment : declare le fournisseur
                Azure DeepSeek et cree les agents orchestrateur (Opus) et executant (DeepSeek).
      Password  Change le mot de passe du bureau DCV (utilisateur ubuntu).
      Resize    Change le type d'instance (ex. -InstanceType c8a.4xlarge).
      Idle      Change le delai d'arret automatique (ex. -IdleMinutes 60).
      Remove    Supprime la machine, son disque et les ressources creees.

    Arret automatique : la VM s'eteint quand Claude n'a plus rien fait depuis -IdleMinutes minutes
    (fin de reponse ou attente d'une validation). Elle reste allumee tant qu'une boucle /loop tourne,
    que le bureau DCV est ouvert, que le CPU travaille (build, tests) ou apres "devbox-hold 2h" sur la VM.

    Les parametres de la creation (profil, compte, region, ID d'instance) sont memorises dans
    %USERPROFILE%\.devbox\<Name>.json : les actions suivantes n'ont besoin d'aucun parametre.

.EXAMPLE
    .\DevBox.ps1 -Action Create -AwsProfile devbox -AccountId 123456789012 -BudgetEmail moi@exemple.com
.EXAMPLE
    .\DevBox.ps1 -Action Join -AwsProfile devbox -AccountId 123456789012
.EXAMPLE
    .\DevBox.ps1 -Action Dcv
.EXAMPLE
    .\DevBox.ps1 -Action Resize -InstanceType c8a.4xlarge
.EXAMPLE
    .\DevBox.ps1 -Action OpenCode
.EXAMPLE
    .\DevBox.ps1 -Action OpenCode -DeepSeekResource ma-ressource -DeepSeekDeployment DeepSeek-V4.1-Flash

.NOTES
    Si Windows bloque le script : Unblock-File .\DevBox.ps1
    ou Set-ExecutionPolicy -Scope CurrentUser RemoteSigned
#>
[CmdletBinding()]
param(
    [ValidateSet('Create', 'Join', 'Start', 'Stop', 'Status', 'Cost', 'Dcv', 'OpenCode', 'Password', 'Resize', 'Idle', 'Remove')]
    [string]$Action = 'Status',
    [string]$Name = 'devbox',
    [string]$AwsProfile = 'devbox',
    [ValidatePattern('^\d{12}$')]
    [string]$AccountId,
    [string]$Region = 'eu-west-1',
    [string]$InstanceType = 'm8a.2xlarge',
    [string[]]$FutureTypes = @('c8a.4xlarge', 'm8a.4xlarge'),
    [int]$DiskGb = 100,
    [int]$DiskThroughput = 250,
    [ValidateRange(1, 1440)]
    [int]$IdleMinutes = 15,
    [int]$BudgetUsd = 150,
    [string]$BudgetEmail,
    [string]$AzureSubscription,
    [string]$AzureResourceGroup,
    [ValidatePattern('^[A-Za-z0-9][A-Za-z0-9-]*$')]
    [string]$DeepSeekResource,
    [ValidatePattern('^[A-Za-z0-9][A-Za-z0-9._-]*$')]
    [string]$DeepSeekDeployment,
    [string]$OrchestratorModel = 'azure/claude-opus-5-5',
    [string]$ExecutorModel
)

$ErrorActionPreference = 'Stop'
$Bound = $PSBoundParameters

# --------------------------------------------------------------------------------------------
# Constantes et etat memorise
# --------------------------------------------------------------------------------------------
$StateDir       = Join-Path $env:USERPROFILE '.devbox'
$StatePath      = Join-Path $StateDir "$Name.json"
$TmpDir         = Join-Path $env:TEMP "devbox-$PID"
$SshDir         = Join-Path $env:USERPROFILE '.ssh'
$KeyPath        = Join-Path $SshDir "${Name}_ed25519"
$SshConfigPath  = Join-Path $SshDir 'config'
$UbuntuAmiParam = '/aws/service/canonical/ubuntu/server/24.04/stable/current/amd64/hvm/ebs-gp3/ami-id'
$RoleName       = "$Name-ec2-role"
$SgName         = "$Name-sg"
$BudgetName     = "$Name-ec2"
$DcvLocalPort   = 18443
$OpenCodePort   = 49374   # port par defaut du serveur OpenCode 2 sur la VM
$RepoDir        = $PSScriptRoot
$ManagedByTag   = 'DevBox'

New-Item -ItemType Directory -Force -Path $StateDir, $TmpDir, $SshDir | Out-Null

$State = $null
if (Test-Path $StatePath) { $State = Get-Content $StatePath -Raw | ConvertFrom-Json }

# Un parametre non fourni reprend la valeur memorisee. On n'affecte la variable que si l'etat
# en donne une : une variable de parametre garde ses [ValidatePattern] et toute affectation est
# revalidee, si bien qu'y remettre une chaine vide ferait echouer le script.
foreach ($key in 'AwsProfile', 'AccountId', 'Region', 'DeepSeekResource', 'DeepSeekDeployment', 'OrchestratorModel', 'ExecutorModel') {
    if ($Bound.ContainsKey($key)) { continue }
    if ($State -and ($State.PSObject.Properties.Name -contains $key) -and $State.$key) {
        Set-Variable -Name $key -Value $State.$key
    }
}

# --------------------------------------------------------------------------------------------
# Script d'initialisation de la machine (cloud-init)
# --------------------------------------------------------------------------------------------
$UserDataTemplate = @'
#!/bin/bash
# DevBox - initialisation (cloud-init)
set -euxo pipefail
exec > >(tee -a /var/log/devbox-init.log) 2>&1
export DEBIAN_FRONTEND=noninteractive
export HOME=/root
export NEEDRESTART_MODE=a
APT="apt-get -y -o DPkg::Lock::Timeout=600 -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold"

hostnamectl set-hostname __NAME__ || true
timedatectl set-timezone Europe/Paris || true

# Cle SSH du poste Windows
install -d -m 700 -o ubuntu -g ubuntu /home/ubuntu/.ssh
echo '__PUBKEY__' >> /home/ubuntu/.ssh/authorized_keys
chown ubuntu:ubuntu /home/ubuntu/.ssh/authorized_keys
chmod 600 /home/ubuntu/.ssh/authorized_keys

# Systeme, outils de dev, Docker
$APT update
$APT upgrade
$APT install git gh curl wget unzip zip jq htop btop tmux build-essential ca-certificates gnupg psmisc \
  docker.io docker-compose-v2 docker-buildx
usermod -aG docker ubuntu
systemctl enable --now docker

# Bureau leger pour les sessions virtuelles DCV (pas de gestionnaire de connexion necessaire)
$APT install --no-install-recommends xfce4 xfce4-terminal xfce4-taskmanager thunar dbus-x11 xauth \
  x11-xserver-utils x11-xkb-utils xfonts-base fonts-dejavu-core mesa-utils
systemctl set-default multi-user.target

# Amazon DCV : serveur, client web, serveur X virtuel
cd /tmp
wget -q https://d1uj6qtbmh3dt5.cloudfront.net/NICE-GPG-KEY
gpg --import NICE-GPG-KEY || true
wget -q https://d1uj6qtbmh3dt5.cloudfront.net/nice-dcv-ubuntu2404-x86_64.tgz
tar -xzf nice-dcv-ubuntu2404-x86_64.tgz
cd nice-dcv-*-ubuntu2404-x86_64
$APT install ./nice-dcv-server_*.deb ./nice-dcv-web-viewer_*.deb ./nice-xdcv_*.deb
usermod -aG video dcv
cd /

cat > /usr/local/bin/devbox-xfce-init <<'EOF'
#!/bin/bash
setxkbmap fr || true
exec startxfce4
EOF
chmod 755 /usr/local/bin/devbox-xfce-init

cat > /usr/local/bin/devbox-dcv-session <<'EOF'
#!/bin/bash
# Cree la session DCV virtuelle "dev" si elle n'existe pas
if ! dcv list-sessions 2>/dev/null | grep -q "'dev'"; then
  dcv create-session --type virtual --owner ubuntu --user ubuntu --init /usr/local/bin/devbox-xfce-init dev
fi
EOF
chmod 755 /usr/local/bin/devbox-dcv-session

cat > /etc/systemd/system/devbox-dcv-session.service <<'EOF'
[Unit]
Description=Session DCV virtuelle devbox
After=dcvserver.service
Requires=dcvserver.service

[Service]
Type=oneshot
ExecStartPre=/bin/sleep 5
ExecStart=/usr/local/bin/devbox-dcv-session
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF

# Arret automatique base sur l'activite de Claude Code
install -d -m 755 -o ubuntu -g ubuntu /var/lib/devbox /var/lib/devbox/claude

# 1. Hooks Claude Code : chaque session note son etat (occupee / terminee / boucle active)
cat > /usr/local/bin/devbox-claude-hook <<'EOF'
#!/bin/bash
# Appele par les hooks Claude Code. Usage : devbox-claude-hook busy|idle|waiting|tool|end
DIR=/var/lib/devbox/claude
input=$(cat)
sid=$(jq -r '.session_id // empty' <<< "$input" 2>/dev/null)
[ -n "$sid" ] || exit 0
f="$DIR/$sid"
loop=0
[ -f "$f" ] && loop=$(sed -n 's/^loop=//p' "$f")
case "$1" in
  end) rm -f "$f"; exit 0 ;;
  idle) state=idle ;;
  waiting) state=waiting ;;
  tool)
    state=busy
    case "$(jq -r '.tool_name // empty' <<< "$input")" in
      CronCreate) loop=1 ;;
      CronDelete) loop=0 ;;
      ScheduleWakeup)
        if [ "$(jq -r '.tool_input.stop // false' <<< "$input")" = "true" ]; then loop=0; else loop=1; fi ;;
    esac ;;
  *) state=busy ;;
esac
printf 'state=%s\nts=%s\nloop=%s\n' "$state" "$(date +%s)" "${loop:-0}" > "$f.tmp" && mv "$f.tmp" "$f"
exit 0
EOF
chmod 755 /usr/local/bin/devbox-claude-hook

install -d -m 700 -o ubuntu -g ubuntu /home/ubuntu/.claude
HOOKS_JSON='{
  "hooks": {
    "UserPromptSubmit": [{"hooks": [{"type": "command", "command": "/usr/local/bin/devbox-claude-hook busy", "timeout": 5}]}],
    "PreToolUse": [{"matcher": "*", "hooks": [{"type": "command", "command": "/usr/local/bin/devbox-claude-hook busy", "timeout": 5}]}],
    "PostToolUse": [{"matcher": "CronCreate|CronDelete|ScheduleWakeup", "hooks": [{"type": "command", "command": "/usr/local/bin/devbox-claude-hook tool", "timeout": 5}]}],
    "Notification": [{"matcher": "permission_prompt|idle_prompt", "hooks": [{"type": "command", "command": "/usr/local/bin/devbox-claude-hook waiting", "timeout": 5}]}],
    "Stop": [{"hooks": [{"type": "command", "command": "/usr/local/bin/devbox-claude-hook idle", "timeout": 5}]}],
    "SessionEnd": [{"hooks": [{"type": "command", "command": "/usr/local/bin/devbox-claude-hook end", "timeout": 5}]}]
  }
}'
SETTINGS=/home/ubuntu/.claude/settings.json
if [ -s "$SETTINGS" ]; then
  jq -s '.[0] * .[1]' "$SETTINGS" <(echo "$HOOKS_JSON") > "$SETTINGS.new" && mv "$SETTINGS.new" "$SETTINGS"
else
  echo "$HOOKS_JSON" > "$SETTINGS"
fi
chown ubuntu:ubuntu "$SETTINGS"

# 2. Suspendre l'arret automatique a la main (travail sans Claude)
cat > /usr/local/bin/devbox-hold <<'EOF'
#!/bin/bash
# Suspend l'arret automatique : devbox-hold 2h | devbox-hold 30m | devbox-hold off
HOLD=/var/lib/devbox/hold-until
case "$1" in
  off) rm -f "$HOLD"; echo "Arret automatique reactive"; exit 0 ;;
  *h) s=$(( ${1%h} * 3600 )) ;;
  *m) s=$(( ${1%m} * 60 )) ;;
  *) echo "Usage : devbox-hold 2h | 30m | off"; exit 1 ;;
esac
until=$(( $(date +%s) + s ))
echo "$until" > "$HOLD"
echo "Pas d'arret automatique avant $(date -d "@$until" +%H:%M)"
EOF
chmod 755 /usr/local/bin/devbox-hold

# 3. Arret manuel depuis la VM (terminal, ou Claude dans une session)
cat > /usr/local/bin/devbox-off <<'EOF'
#!/bin/bash
# Eteint la VM : devbox-off (tout de suite) | devbox-off 10 (dans 10 min) | devbox-off cancel
case "${1:-now}" in
  now) logger -t devbox "Arret manuel demande"; echo "Arret de la VM..."; sudo /sbin/shutdown -h now ;;
  cancel) sudo /sbin/shutdown -c && echo "Arret annule" ;;
  *[!0-9]*) echo "Usage : devbox-off | devbox-off 10 | devbox-off cancel"; exit 1 ;;
  *) sudo /sbin/shutdown -h "+$1" && echo "Arret prevu dans $1 min (devbox-off cancel pour annuler)" ;;
esac
EOF
chmod 755 /usr/local/bin/devbox-off

# 4. Verification chaque minute
cat > /usr/local/bin/devbox-idle-check <<'EOF'
#!/bin/bash
# Eteint la VM quand Claude a fini de travailler depuis LIMIT minutes,
# sauf boucle /loop active, bureau DCV ou application OpenCode connectee, charge CPU ou devbox-hold.
LIMIT=__IDLE_MINUTES__
LOOP_GRACE=120     # une boucle garde la VM allumee si elle a tourne il y a moins de 120 min
BUSY_MAX=90        # une session "occupee" sans nouvelle depuis 90 min est consideree bloquee
DIR=/var/lib/devbox/claude
LAST=/var/lib/devbox/last-active
now=$(date +%s)
active() { echo "$now" > "$LAST"; exit 0; }

[ "$(cut -d. -f1 /proc/uptime)" -lt 900 ] && active
[ -f /var/lib/devbox/hold-until ] && [ "$(cat /var/lib/devbox/hold-until)" -gt "$now" ] && active

find "$DIR" -type f -mtime +8 -delete 2>/dev/null
last=$(cat "$LAST" 2>/dev/null || echo "$now")
for f in "$DIR"/*; do
  [ -f "$f" ] || continue
  case "$f" in *.tmp) continue ;; esac
  state=$(sed -n 's/^state=//p' "$f")
  ts=$(sed -n 's/^ts=//p' "$f"); ts=${ts:-0}
  loop=$(sed -n 's/^loop=//p' "$f")
  age=$(( (now - ts) / 60 ))
  [ "$state" = "busy" ] && [ "$age" -lt "$BUSY_MAX" ] && active
  [ "$loop" = "1" ] && [ "$age" -lt "$LOOP_GRACE" ] && active
  [ "$ts" -gt "$last" ] && last=$ts
done

ss -Htn state established '( sport = :8443 or sport = :49374 )' | grep -q . && active
awk '{ exit !($1 > 1.0) }' /proc/loadavg && active

echo "$last" > "$LAST"
idle=$(( (now - last) / 60 ))
if [ "$idle" -ge "$LIMIT" ]; then
  logger -t devbox "Claude inactif depuis ${idle} min : arret"
  /sbin/shutdown -h now
fi
EOF
chmod 755 /usr/local/bin/devbox-idle-check

cat > /etc/systemd/system/devbox-idle.service <<'EOF'
[Unit]
Description=Arret automatique devbox si inactive

[Service]
Type=oneshot
ExecStart=/usr/local/bin/devbox-idle-check
EOF

cat > /etc/systemd/system/devbox-idle.timer <<'EOF'
[Unit]
Description=Verification d'inactivite devbox chaque minute

[Timer]
OnBootSec=2min
OnUnitActiveSec=1min

[Install]
WantedBy=timers.target
EOF

systemctl daemon-reload
systemctl enable --now dcvserver
systemctl enable devbox-dcv-session.service
systemctl start devbox-dcv-session.service || echo "Session DCV creee plus tard par DevBox.ps1 -Action Dcv"
systemctl enable --now devbox-idle.timer

# >>> menage : logs Docker limites, journaux plafonnes, menage hebdomadaire (devbox-menage)
install -d /etc/docker /etc/systemd/journald.conf.d
[ -e /etc/docker/daemon.json ] || cat > /etc/docker/daemon.json <<'EOF'
{ "log-driver": "json-file", "log-opts": { "max-size": "10m", "max-file": "3" } }
EOF
# Sans conteneur en marche, Docker relit sa configuration tout de suite ; sinon au prochain demarrage
[ -n "$(docker ps -q 2>/dev/null)" ] || systemctl restart docker
printf '[Journal]\nSystemMaxUse=200M\n' > /etc/systemd/journald.conf.d/devbox.conf
systemctl restart systemd-journald

cat > /usr/local/bin/devbox-menage <<'EOF'
#!/bin/bash
# Menage hebdomadaire (devbox-menage.timer). devbox-menage --test : simulation, rien n'est supprime.
# Supprime le cache de build Docker inutilise depuis 7 jours, les images de plus de 30 jours sans conteneur,
# les volumes anonymes orphelins, et les worktrees git propres, inactifs depuis 7 jours, non ouverts,
# dont les commits sont sur GitHub ou dont la PR est fusionnee. Ne touche ni aux branches ni aux volumes nommes.
TEST=0; [ "${1:-}" = "--test" ] && TEST=1
JOURS=7
PW=mcr.microsoft.com/playwright/mcp
libre() { df --output=avail -BM / | tail -1 | tr -dc 0-9; }
avant=$(libre)
if [ "$TEST" -eq 1 ]; then
  echo "== Docker (le menage ne retire que le cache de plus de 7 jours et les images de plus de 30 jours)"
  docker system df | awk 'NR==1 || /Images|Local Volumes|Build Cache/'
  echo; echo "== Worktrees"
else
  docker builder prune -af --filter until=168h >/dev/null 2>&1
  docker image prune -af --filter until=720h >/dev/null 2>&1
  docker volume prune -f >/dev/null 2>&1
  # Le navigateur de Claude ne tourne que pendant les sessions : on garde son image prete
  docker image inspect "$PW" >/dev/null 2>&1 || docker pull -q "$PW" >/dev/null 2>&1
fi
limite=$(( $(date +%s) - JOURS * 86400 ))
cwds=$(for p in /proc/[0-9]*/cwd; do readlink "$p" 2>/dev/null; done | sort -u)
sup=0; gar=0
for gd in /home/ubuntu/projets/*/.git /home/ubuntu/*/.git; do
  [ -d "$gd" ] || continue
  repo=${gd%/.git}
  [ "$(git -C "$repo" worktree list 2>/dev/null | wc -l)" -gt 1 ] || continue
  timeout 60 git -C "$repo" fetch -q origin 2>/dev/null
  fus=$(cd "$repo" && timeout 60 gh pr list --state merged --limit 1000 --json headRefName --jq '.[].headRefName' 2>/dev/null)
  while read -r wt; do
    [ "$wt" = "$repo" ] && continue
    [ -d "$wt" ] || continue
    git -C "$wt" rev-parse -q --verify HEAD >/dev/null 2>&1 || continue
    nom="$(basename "$repo")/$(basename "$wt")"
    # Activite lue avant git status, qui peut reecrire l'index
    act=$(git -C "$wt" log -1 --format=%ct 2>/dev/null || echo 0)
    rl="$(git -C "$wt" rev-parse --absolute-git-dir)/logs/HEAD"
    [ -f "$rl" ] && [ "$(stat -c %Y "$rl")" -gt "$act" ] && act=$(stat -c %Y "$rl")
    r=""
    if printf '%s\n' "$cwds" | grep -qxF -e "$wt" || printf '%s\n' "$cwds" | grep -qF "$wt/"; then r="ouvert dans une session"
    elif [ "$act" -gt "$limite" ]; then r="actif il y a moins de $JOURS jours"
    elif [ -n "$(git -C "$wt" status --porcelain 2>/dev/null)" ]; then r="fichiers modifies non commites"
    else
      n=$(git -C "$wt" rev-list --count HEAD --not --remotes 2>/dev/null || echo 1)
      b=$(git -C "$wt" symbolic-ref -q --short HEAD)
      if [ "$n" != "0" ] && ! { [ -n "$b" ] && printf '%s\n' "$fus" | grep -qxF "$b"; }; then
        r="$n commit(s) absents de GitHub, pas de PR fusionnee"
      fi
    fi
    if [ -n "$r" ]; then gar=$((gar+1)); [ "$TEST" -eq 1 ] && echo "  garde         $nom ($r)"
    elif [ "$TEST" -eq 1 ]; then sup=$((sup+1)); echo "  supprimerait  $nom"
    elif git -C "$repo" worktree remove "$wt" >/dev/null 2>&1; then sup=$((sup+1))
    else gar=$((gar+1)); fi
  done < <(git -C "$repo" worktree list --porcelain | sed -n 's/^worktree //p')
  [ "$TEST" -eq 1 ] || git -C "$repo" worktree prune
done
if [ "$TEST" -eq 1 ]; then echo; echo "Worktrees : $sup a supprimer, $gar a garder"; exit 0; fi
apres=$(libre)
msg="Menage fait : $sup worktree(s) supprime(s), $gar garde(s), $(( (apres - avant) / 1024 )) Go liberes, $(( apres / 1024 )) Go libres"
echo "$msg"; logger -t devbox-menage "$msg"
EOF
chmod 755 /usr/local/bin/devbox-menage

cat > /etc/systemd/system/devbox-menage.service <<'EOF'
[Unit]
Description=Menage devbox (Docker, worktrees fusionnes)
After=docker.service network-online.target
Wants=network-online.target

[Service]
Type=oneshot
User=ubuntu
Environment=HOME=/home/ubuntu
ExecStart=/usr/local/bin/devbox-menage
Nice=19
IOSchedulingClass=idle
EOF

cat > /etc/systemd/system/devbox-menage.timer <<'EOF'
[Unit]
Description=Menage devbox chaque semaine

[Timer]
OnCalendar=weekly
Persistent=true
RandomizedDelaySec=30min

[Install]
WantedBy=timers.target
EOF
systemctl daemon-reload
systemctl enable --now devbox-menage.timer
# <<< menage

# Navigateur dans le bureau (facultatif)
snap install firefox || true

# Claude Code en ligne de commande + navigateur Playwright utilisable par Claude (facultatif)
sudo -u ubuntu -H bash -c 'curl -fsSL https://claude.ai/install.sh | bash' || true
docker pull mcr.microsoft.com/playwright/mcp || true
sudo -u ubuntu -H /home/ubuntu/.local/bin/claude mcp add --scope user playwright -- \
  docker run -i --rm --init --network host mcr.microsoft.com/playwright/mcp || true

# Consignes globales pour Claude : la VM est partagee entre plusieurs sessions
if [ ! -f /home/ubuntu/.claude/CLAUDE.md ]; then
  cat > /home/ubuntu/.claude/CLAUDE.md <<'EOF'
## Ressources de la VM (partagee entre plusieurs sessions Claude)
- Avant un job lourd (tests, mutation testing, build), regarde la charge avec `uptime` : si elle depasse le nombre de coeurs (`nproc`), attends ou reduis.
- Parallelisme maximum : 2 workers (`pytest -n 2`, `mutmut run --max-children 2`, `make -j2`), jamais `-n auto`.
- Une seule campagne de mutation testing a la fois sur toute la VM.
- Arrete les conteneurs Docker de test quand tu as fini (`docker compose down`).
EOF
  chown ubuntu:ubuntu /home/ubuntu/.claude/CLAUDE.md
fi

mkdir -p /var/lib/devbox
touch /var/lib/devbox/ready
echo "DevBox prete"
'@

# --------------------------------------------------------------------------------------------
# Utilitaires
# --------------------------------------------------------------------------------------------
function Write-Step([string]$Message) { Write-Host "`n==> $Message" -ForegroundColor Cyan }
function Write-Ok([string]$Message)   { Write-Host "    $Message" -ForegroundColor Green }
function Write-Info([string]$Message) { Write-Host "    $Message" }

function Invoke-Aws {
    param(
        [Parameter(Mandatory)][string[]]$Arguments,
        [switch]$AllowFail,
        [switch]$AllowNotFound,
        [switch]$Raw,
        [switch]$NoProfile,
        [switch]$NoRegion,
        [string]$RegionOverride
    )
    $all = @($Arguments)
    if (-not $NoProfile) { $all += @('--profile', $script:AwsProfile) }
    if (-not $NoRegion) {
        $r = $script:Region
        if ($RegionOverride) { $r = $RegionOverride }
        $all += @('--region', $r)
    }
    if ($all -notcontains '--output') { $all += @('--output', 'json') }

    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try { $out = & aws @all 2>&1 } finally { $ErrorActionPreference = $prev }
    $code = $LASTEXITCODE

    $stdout = ($out | Where-Object { $_ -isnot [System.Management.Automation.ErrorRecord] }) -join "`n"
    $stderr = ($out | Where-Object { $_ -is [System.Management.Automation.ErrorRecord] } |
        ForEach-Object { if ($_.Exception.Message) { $_.Exception.Message } else { $_.ToString() } } |
        Where-Object { $_ -match '\S' }) -join "`n"
    if ($code -ne 0) {
        if ($AllowFail) { return $null }
        if (-not $stderr) { $stderr = $stdout }
        if ($AllowNotFound -and $stderr -match 'NotFound|NoSuchEntity|InvalidInstanceID\.NotFound|InvalidGroup\.NotFound|InvalidParameterValue.*not found') { return $null }
        throw "aws $($Arguments[0..1] -join ' ') a echoue (code $code) : $($stderr.Trim())"
    }
    if ($Raw) { return $stdout.Trim() }
    if ([string]::IsNullOrWhiteSpace($stdout)) { return $null }
    $parsed = $stdout | ConvertFrom-Json
    return $parsed
}

function Write-TempJson([string]$FileName, $Object) {
    $path = Join-Path $TmpDir $FileName
    $json = ConvertTo-Json -InputObject $Object -Depth 10 -Compress
    [IO.File]::WriteAllText($path, $json, (New-Object System.Text.UTF8Encoding $false))
    return "file://$path"
}

function Save-State([hashtable]$Data) {
    $obj = [ordered]@{}
    if ($script:State) { $script:State.PSObject.Properties | ForEach-Object { $obj[$_.Name] = $_.Value } }
    foreach ($k in $Data.Keys) { $obj[$k] = $Data[$k] }
    $json = ConvertTo-Json -InputObject ([pscustomobject]$obj) -Depth 5
    [IO.File]::WriteAllText($StatePath, $json, (New-Object System.Text.UTF8Encoding $false))
    $script:State = [pscustomobject]$obj
}

# Lance une commande interactive directement dans la console (assistant AWS, saisie de mot de passe).
# L'operateur & ne convient pas : dans une fonction dont la sortie est capturee, PowerShell redirige
# la sortie du programme et l'AWS CLI refuse alors de demarrer ("No Windows console found").
function Invoke-Interactive([string]$FilePath, [string[]]$ArgumentList) {
    $p = Start-Process -FilePath $FilePath -ArgumentList $ArgumentList -NoNewWindow -PassThru
    $null = $p.Handle
    $p.WaitForExit()
    return $p.ExitCode
}

function Set-DcvPassword {
    $code = Invoke-Interactive 'ssh' @('-t', $Name, 'sudo passwd ubuntu')
    if ($code -ne 0) { Write-Warning "Mot de passe non change. Reessaie avec : .\DevBox.ps1 -Action Password" }
}

function Update-SessionPath {
    $extra = @("$env:ProgramFiles\Amazon\AWSCLIV2", "$env:ProgramFiles\Amazon\SessionManagerPlugin\bin")
    foreach ($p in $extra) {
        if ((Test-Path $p) -and ($env:Path -notlike "*$p*")) { $env:Path += ";$p" }
    }
}

# --------------------------------------------------------------------------------------------
# Prerequis et connexion au compte
# --------------------------------------------------------------------------------------------
function Assert-Prerequisites {
    Write-Step 'Verification des outils'
    Update-SessionPath

    if (-not (Get-Command aws -ErrorAction SilentlyContinue)) {
        Write-Info 'AWS CLI v2 absente, installation via winget...'
        winget install -e --id Amazon.AWSCLI --accept-source-agreements --accept-package-agreements
        Update-SessionPath
        if (-not (Get-Command aws -ErrorAction SilentlyContinue)) {
            throw 'AWS CLI introuvable. Installe-la (https://awscli.amazonaws.com/AWSCLIV2.msi) puis relance.'
        }
    }
    $version = Invoke-Aws -Arguments @('--version') -NoProfile -NoRegion -Raw
    if ($version -notmatch 'aws-cli/2') { throw "AWS CLI v2 requise (detectee : $version)." }

    if (-not (Get-Command session-manager-plugin -ErrorAction SilentlyContinue)) {
        Write-Info 'Plugin Session Manager absent, installation via winget...'
        winget install -e --id Amazon.SessionManagerPlugin --accept-source-agreements --accept-package-agreements
        Update-SessionPath
        if (-not (Get-Command session-manager-plugin -ErrorAction SilentlyContinue)) {
            throw 'Plugin Session Manager introuvable. Installe-le : https://s3.amazonaws.com/session-manager-downloads/plugin/latest/windows/SessionManagerPluginSetup.exe'
        }
    }

    if (-not (Get-Command ssh -ErrorAction SilentlyContinue) -or -not (Get-Command ssh-keygen -ErrorAction SilentlyContinue)) {
        throw 'Client OpenSSH absent. En administrateur : Add-WindowsCapability -Online -Name OpenSSH.Client~~~~0.0.1.0'
    }
    Write-Ok 'AWS CLI v2, plugin Session Manager et OpenSSH presents'
}

function Connect-AwsAccount([switch]$ConfirmAccount) {
    Write-Step "Connexion au compte AWS (profil '$AwsProfile')"

    $profiles = @((Invoke-Aws -Arguments @('configure', 'list-profiles') -NoProfile -NoRegion -Raw -AllowFail) -split "`r?`n")
    if ($profiles -notcontains $AwsProfile) {
        Write-Info "Le profil '$AwsProfile' n'existe pas encore."
        $choice = Read-Host "Type de connexion : [1] IAM Identity Center / SSO (recommande)  [2] Cles d'acces IAM"
        if ($choice -eq '2') { $code = Invoke-Interactive 'aws' @('configure', '--profile', $AwsProfile) }
        else {
            Write-Info "Choisis le compte et le role cibles quand l'assistant les propose."
            $code = Invoke-Interactive 'aws' @('configure', 'sso', '--profile', $AwsProfile)
        }
        if ($code -ne 0) { throw 'Configuration du profil annulee.' }
        Invoke-Aws -Arguments @('configure', 'set', 'region', $Region, '--profile', $AwsProfile) -NoProfile -NoRegion -Raw | Out-Null
    }

    $id = Invoke-Aws -Arguments @('sts', 'get-caller-identity') -AllowFail
    if (-not $id) {
        $ssoSession = Invoke-Aws -Arguments @('configure', 'get', 'sso_session', '--profile', $AwsProfile) -NoProfile -NoRegion -Raw -AllowFail
        $ssoUrl     = Invoke-Aws -Arguments @('configure', 'get', 'sso_start_url', '--profile', $AwsProfile) -NoProfile -NoRegion -Raw -AllowFail
        if (-not ($ssoSession -or $ssoUrl)) {
            throw "Identifiants refuses pour le profil '$AwsProfile'. Verifie-les : aws configure --profile $AwsProfile"
        }
        Write-Info 'Session SSO absente ou expiree : ouverture du navigateur pour te reconnecter...'
        $code = Invoke-Interactive 'aws' @('sso', 'login', '--profile', $AwsProfile)
        if ($code -ne 0) { throw 'Connexion SSO echouee.' }
        $id = Invoke-Aws -Arguments @('sts', 'get-caller-identity')
    }

    if ($AccountId -and $id.Account -ne $AccountId) {
        throw ("Mauvais compte AWS : le profil '$AwsProfile' pointe sur $($id.Account), attendu $AccountId. " +
               "Reconfigure le profil (aws configure sso --profile $AwsProfile) ou corrige -AccountId.")
    }

    $alias = Invoke-Aws -Arguments @('iam', 'list-account-aliases', '--query', 'AccountAliases[0]', '--output', 'text') -Raw -AllowFail
    $label = $id.Account
    if ($alias -and $alias -ne 'None') { $label = "$label ($alias)" }
    Write-Ok "Compte $label"
    Write-Ok "Identite $($id.Arn)"

    if ($ConfirmAccount -and -not $AccountId) {
        $answer = Read-Host "Creer la machine dans le compte $label ? (o/N)"
        if ($answer -notmatch '^(o|oui|y|yes)$') { throw 'Annule. Relance avec le bon profil (-AwsProfile) ou precise -AccountId.' }
    }
    return [string]$id.Account
}

# --------------------------------------------------------------------------------------------
# Briques de creation
# --------------------------------------------------------------------------------------------
function Assert-DevBoxTags($Tags, [string]$Resource) {
    $tags = @($Tags | Where-Object { $_ })
    $project = @($tags | Where-Object { $_.Key -eq 'Project' } | Select-Object -First 1)
    $managedBy = @($tags | Where-Object { $_.Key -eq 'ManagedBy' } | Select-Object -First 1)
    if ($project.Count -ne 1 -or $project[0].Value -ne $Name -or
        $managedBy.Count -ne 1 -or $managedBy[0].Value -ne $ManagedByTag) {
        throw "$Resource ne porte pas les tags Project=$Name et ManagedBy=$ManagedByTag. Ressource refusee pour eviter d'adopter ou de supprimer une ressource etrangere."
    }
}

function Get-InstanceState([string]$Id) {
    $s = Invoke-Aws -Arguments @('ec2', 'describe-instances', '--instance-ids', $Id,
        '--query', 'Reservations[0].Instances[0].State.Name', '--output', 'text') -Raw -AllowFail
    if (-not $s -or $s -eq 'None') { return $null }
    return $s
}

function Get-InstanceIdOrThrow {
    if (-not $State -or -not $State.InstanceId) {
        throw "Aucune machine '$Name' enregistree sur ce PC. Cree-la (-Action Create) ou rattache ce PC a une VM existante (-Action Join)."
    }
    return [string]$State.InstanceId
}

function Select-Subnet {
    Write-Step 'Reseau'
    $vpcId = Invoke-Aws -Arguments @('ec2', 'describe-vpcs', '--filters', 'Name=isDefault,Values=true',
        '--query', 'Vpcs[0].VpcId', '--output', 'text') -Raw
    if (-not $vpcId -or $vpcId -eq 'None') {
        Write-Info "Pas de VPC par defaut dans $Region, creation..."
        $vpcId = (Invoke-Aws -Arguments @('ec2', 'create-default-vpc')).Vpc.VpcId
    }

    $azs = @(Invoke-Aws -Arguments @('ec2', 'describe-instance-type-offerings', '--location-type', 'availability-zone',
        '--filters', "Name=instance-type,Values=$InstanceType", '--query', 'InstanceTypeOfferings[].Location'))
    if ($azs.Count -eq 0) { throw "$InstanceType n'est proposee dans aucune zone de $Region." }

    foreach ($t in $FutureTypes) {
        $tAzs = @(Invoke-Aws -Arguments @('ec2', 'describe-instance-type-offerings', '--location-type', 'availability-zone',
            '--filters', "Name=instance-type,Values=$t", '--query', 'InstanceTypeOfferings[].Location'))
        $common = @($azs | Where-Object { $tAzs -contains $_ })
        if ($common.Count -gt 0) { $azs = $common }
        else { Write-Warning "$t n'existe dans aucune zone compatible : passage vers $t impossible plus tard." }
    }

    $subnets = @(Invoke-Aws -Arguments @('ec2', 'describe-subnets',
        '--filters', "Name=vpc-id,Values=$vpcId", 'Name=default-for-az,Values=true',
        '--query', 'Subnets[].{Id:SubnetId,Az:AvailabilityZone}'))
    $subnet = $subnets | Where-Object { $azs -contains $_.Az } | Sort-Object Az | Select-Object -First 1
    if (-not $subnet) { throw "Aucun sous-reseau par defaut dans les zones compatibles ($($azs -join ', '))." }

    Write-Ok "VPC $vpcId, zone $($subnet.Az) (compatible $(@($InstanceType) + $FutureTypes -join ', '))"
    return [pscustomobject]@{ VpcId = $vpcId; SubnetId = $subnet.Id; Az = $subnet.Az }
}

function Initialize-Iam {
    Write-Step 'Role IAM de la machine (SSM + licence DCV)'
    $role = Invoke-Aws -Arguments @('iam', 'get-role', '--role-name', $RoleName) -AllowNotFound
    if (-not $role) {
        $trust = @{
            Version   = '2012-10-17'
            Statement = @(@{ Effect = 'Allow'; Principal = @{ Service = 'ec2.amazonaws.com' }; Action = 'sts:AssumeRole' })
        }
        Invoke-Aws -Arguments @('iam', 'create-role', '--role-name', $RoleName,
            '--assume-role-policy-document', (Write-TempJson 'trust.json' $trust),
            '--description', 'DevBox - SSM et licence DCV',
            '--tags', "Key=Project,Value=$Name", "Key=ManagedBy,Value=$ManagedByTag") | Out-Null
        Invoke-Aws -Arguments @('iam', 'attach-role-policy', '--role-name', $RoleName,
            '--policy-arn', 'arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore') | Out-Null
        $dcv = @{
            Version   = '2012-10-17'
            Statement = @(@{ Effect = 'Allow'; Action = 's3:GetObject'; Resource = "arn:aws:s3:::dcv-license.$Region/*" })
        }
        Invoke-Aws -Arguments @('iam', 'put-role-policy', '--role-name', $RoleName,
            '--policy-name', 'dcv-license', '--policy-document', (Write-TempJson 'dcv.json' $dcv)) | Out-Null
        Write-Ok "Role $RoleName cree"
    }
    else {
        Assert-DevBoxTags $role.Role.Tags "Role IAM $RoleName"
        Write-Ok "Role $RoleName deja present et verifie"
    }

    $profileInfo = Invoke-Aws -Arguments @('iam', 'get-instance-profile', '--instance-profile-name', $RoleName) -AllowNotFound
    if (-not $profileInfo) {
        Invoke-Aws -Arguments @('iam', 'create-instance-profile', '--instance-profile-name', $RoleName,
            '--tags', "Key=Project,Value=$Name", "Key=ManagedBy,Value=$ManagedByTag") | Out-Null
        Invoke-Aws -Arguments @('iam', 'add-role-to-instance-profile', '--instance-profile-name', $RoleName, '--role-name', $RoleName) | Out-Null
        Write-Info 'Attente de la propagation IAM (15 s)...'
        Start-Sleep -Seconds 15
    }
    else {
        Assert-DevBoxTags $profileInfo.InstanceProfile.Tags "Profil IAM $RoleName"
        $profileRoles = @($profileInfo.InstanceProfile.Roles)
        if ($profileRoles.Count -ne 1 -or $profileRoles[0].RoleName -ne $RoleName) {
            throw "Profil IAM $RoleName associe a un role inattendu."
        }
        Write-Ok "Profil IAM $RoleName deja present et verifie"
    }
}

function Initialize-SecurityGroup([string]$VpcId) {
    Write-Step 'Groupe de securite'
    $query = 'SecurityGroups[0].{Id:GroupId,Tags:Tags,Ingress:IpPermissions}'
    $sg = Invoke-Aws -Arguments @('ec2', 'describe-security-groups',
        '--filters', "Name=vpc-id,Values=$VpcId", "Name=group-name,Values=$SgName", '--query', $query)
    if (-not $sg) {
        $sgId = Invoke-Aws -Arguments @('ec2', 'create-security-group', '--group-name', $SgName,
            '--description', 'DevBox - aucun port entrant, acces via SSM', '--vpc-id', $VpcId,
            '--query', 'GroupId', '--output', 'text') -Raw
        Invoke-Aws -Arguments @('ec2', 'create-tags', '--resources', $sgId, '--tags',
            "Key=Project,Value=$Name", "Key=ManagedBy,Value=$ManagedByTag") | Out-Null
        $sg = Invoke-Aws -Arguments @('ec2', 'describe-security-groups',
            '--filters', "Name=vpc-id,Values=$VpcId", "Name=group-name,Values=$SgName", '--query', $query)
    }
    Assert-DevBoxTags $sg.Tags "Groupe de securite $($sg.Id)"
    $ingress = @($sg.Ingress | Where-Object { $_ })
    if ($ingress.Count -gt 0) { throw "Groupe de securite $($sg.Id) : des regles entrantes existent. Supprime-les avant de reutiliser ce groupe." }
    Write-Ok "$($sg.Id) : proprietaire verifie, aucune regle entrante"
    return [string]$sg.Id
}

function Initialize-SshKey {
    if (-not (Test-Path $KeyPath)) {
        $v = $PSVersionTable.PSVersion
        $emptyPassphrase = '""'
        if ($v.Major -gt 7 -or ($v.Major -eq 7 -and $v.Minor -ge 3)) { $emptyPassphrase = '' }
        & ssh-keygen -t ed25519 -f $KeyPath -N $emptyPassphrase -C "$Name-$env:COMPUTERNAME" -q | Out-Null
        if ($LASTEXITCODE -ne 0) { throw 'Generation de la cle SSH echouee.' }
        Write-Ok "Cle SSH creee : $KeyPath"
    }
    return (Get-Content "$KeyPath.pub" -Raw).Trim()
}

function Set-SshConfig([string]$InstanceId) {
    $existing = ''
    if (Test-Path $SshConfigPath) { $existing = [IO.File]::ReadAllText($SshConfigPath) }
    $existing = [regex]::Replace($existing, "(?s)# >>> $([regex]::Escape($Name)) .*?# <<< $([regex]::Escape($Name))\r?\n?", '')

    $proxy = 'C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe -NoProfile -Command ' +
             "`"aws ssm start-session --target %h --document-name AWS-StartSSHSession --parameters portNumber=%p --profile $AwsProfile --region $Region`""
    $block = @(
        "# >>> $Name (gere par DevBox.ps1)",
        "Host $Name",
        "    HostName $InstanceId",
        '    User ubuntu',
        "    IdentityFile ~/.ssh/${Name}_ed25519",
        '    IdentitiesOnly yes',
        '    StrictHostKeyChecking accept-new',
        '    ServerAliveInterval 30',
        "    ProxyCommand $proxy",
        "# <<< $Name",
        ''
    ) -join "`n"

    $content = $existing.TrimEnd() 
    if ($content) { $content += "`n`n" }
    $content += $block
    [IO.File]::WriteAllText($SshConfigPath, $content, (New-Object System.Text.UTF8Encoding $false))
    Write-Ok "Entree '$Name' ajoutee a $SshConfigPath"
}

function Remove-SshConfig {
    if (-not (Test-Path $SshConfigPath)) { return }
    $existing = [IO.File]::ReadAllText($SshConfigPath)
    $cleaned = [regex]::Replace($existing, "(?s)\n*# >>> $([regex]::Escape($Name)) .*?# <<< $([regex]::Escape($Name))\r?\n?", "`n")
    [IO.File]::WriteAllText($SshConfigPath, $cleaned.TrimStart(), (New-Object System.Text.UTF8Encoding $false))
}

function ConvertTo-Date([string]$Text) {
    try { return [DateTimeOffset]::Parse($Text.Trim(), [Globalization.CultureInfo]::InvariantCulture) } catch { return $null }
}

function Wait-Ssm([string]$InstanceId, [int]$TimeoutSec = 600) {
    Write-Info "Attente de l'agent SSM..."
    # Juste apres un demarrage, AWS peut encore afficher "Online" pour la session precedente :
    # on exige un contact de l'agent posterieur au dernier demarrage de la VM.
    $launch = Invoke-Aws -Arguments @('ec2', 'describe-instances', '--instance-ids', $InstanceId,
        '--query', 'Reservations[0].Instances[0].LaunchTime', '--output', 'text') -Raw -AllowFail
    $since = if ($launch) { ConvertTo-Date $launch } else { $null }
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    while ((Get-Date) -lt $deadline) {
        $info = Invoke-Aws -Arguments @('ssm', 'describe-instance-information',
            '--filters', "Key=InstanceIds,Values=$InstanceId",
            '--query', 'InstanceInformationList[0].[PingStatus,LastPingDateTime]', '--output', 'text') -Raw -AllowFail
        $parts = @("$info".Trim() -split '\s+')
        if ($parts[0] -eq 'Online') {
            $ping = if ($parts.Count -gt 1) { ConvertTo-Date $parts[1] } else { $null }
            if (-not $since -or -not $ping -or $ping -ge $since) { Write-Ok 'Agent SSM en ligne'; return }
        }
        Start-Sleep -Seconds 10
    }
    throw "L'agent SSM ne repond pas apres $TimeoutSec s."
}

function Wait-SsmCommand([string]$CommandId, [string]$InstanceId, [int]$TimeoutSec = 300) {
    # get-command-invocation renvoie une erreur tant que la commande n'est pas enregistree :
    # on reessaie jusqu'a obtenir un statut final.
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    $status = 'introuvable'
    while ((Get-Date) -lt $deadline) {
        Start-Sleep -Seconds 3
        $s = Invoke-Aws -Arguments @('ssm', 'get-command-invocation', '--command-id', $CommandId, '--instance-id', $InstanceId,
            '--query', 'Status', '--output', 'text') -Raw -AllowFail
        if (-not $s) { continue }
        $status = $s
        if ($status -notin @('Pending', 'InProgress', 'Delayed')) { return $status }
    }
    return "$status apres $TimeoutSec s"
}

function Get-SshHint {
    # Explique un blocage SSH a partir de l'etat de l'agent SSM de la VM.
    $id = if ($State -and $State.InstanceId) { [string]$State.InstanceId } else { $null }
    if (-not $id) { return '' }
    $ping = Invoke-Aws -Arguments @('ssm', 'describe-instance-information', '--filters', "Key=InstanceIds,Values=$id",
        '--query', 'InstanceInformationList[0].PingStatus', '--output', 'text') -Raw -AllowFail
    if ($ping -eq 'Online') {
        return ("Agent SSM en ligne. Si l'erreur parle de 'publickey' : relance -Action Join sur ce PC. " +
                "Sinon, verifie que le reseau (proxy, inspection SSL) laisse passer ssm.$Region.amazonaws.com et ssmmessages.$Region.amazonaws.com.")
    }
    return ("Agent SSM injoignable (etat : $ping) : la VM est sans doute saturee ou figee. " +
            "Redemarre-la : .\DevBox.ps1 -Action Stop puis .\DevBox.ps1 -Action Start")
}

function Wait-Ssh([int]$TimeoutSec = 600) {
    Write-Info 'Attente de la connexion SSH...'
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    $nextHint = (Get-Date).AddSeconds(120)
    $lastErr = '(aucune)'
    # Les erreurs de ssh vont dans un fichier (-E) plutot que dans un tube : les processus du tunnel SSM
    # heritent de stderr, et PowerShell attendrait leur fin avant de rendre la main.
    $log = Join-Path $TmpDir 'ssh-wait.log'
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        while ((Get-Date) -lt $deadline) {
            Remove-Item $log -Force -ErrorAction SilentlyContinue
            & ssh -E $log -o ConnectTimeout=20 -o BatchMode=yes $Name 'true' | Out-Null
            if ($LASTEXITCODE -eq 0) { Write-Ok 'SSH operationnel'; return }
            if (Test-Path $log) {
                $msg = @(Get-Content $log | Where-Object { $_ -match '\S' })
                if ($msg.Count -gt 0) { $lastErr = $msg[-1].Trim() }
            }
            if ((Get-Date) -ge $nextHint) {
                Write-Info "Toujours en attente. Derniere erreur SSH : $lastErr"
                $hint = Get-SshHint
                if ($hint) { Write-Info $hint }
                Write-Info 'Ctrl+C pour abandonner.'
                $nextHint = (Get-Date).AddSeconds(120)
            }
            Start-Sleep -Seconds 10
        }
    }
    finally { $ErrorActionPreference = $prev }
    throw "Connexion SSH impossible apres $TimeoutSec s. Derniere erreur : $lastErr`n$(Get-SshHint)`nDiagnostic detaille : ssh -v $Name exit"
}

function Initialize-Budget([string]$Account) {
    Write-Step 'Alerte budget'
    if (-not $BudgetEmail) {
        Write-Info "Pas d'e-mail fourni : alerte non creee (relance Create avec -BudgetEmail pour l'ajouter)."
        return
    }
    $existing = Invoke-Aws -Arguments @('budgets', 'describe-budget', '--account-id', $Account, '--budget-name', $BudgetName) -RegionOverride 'us-east-1' -AllowFail
    if ($existing) { Write-Ok "Budget $BudgetName deja present"; return }

    $budget = @{
        BudgetName  = $BudgetName
        BudgetLimit = @{ Amount = [string]$BudgetUsd; Unit = 'USD' }
        TimeUnit    = 'MONTHLY'
        BudgetType  = 'COST'
        CostFilters = @{ Service = @('Amazon Elastic Compute Cloud - Compute'); Region = @($Region) }
    }
    $subscribers = @(@{ SubscriptionType = 'EMAIL'; Address = $BudgetEmail })
    $notifications = @(
        @{ Notification = @{ NotificationType = 'ACTUAL'; ComparisonOperator = 'GREATER_THAN'; Threshold = 80; ThresholdType = 'PERCENTAGE' }; Subscribers = $subscribers },
        @{ Notification = @{ NotificationType = 'FORECASTED'; ComparisonOperator = 'GREATER_THAN'; Threshold = 100; ThresholdType = 'PERCENTAGE' }; Subscribers = $subscribers }
    )
    try {
        Invoke-Aws -Arguments @('budgets', 'create-budget', '--account-id', $Account,
            '--budget', (Write-TempJson 'budget.json' $budget),
            '--notifications-with-subscribers', (Write-TempJson 'notifications.json' $notifications)) -RegionOverride 'us-east-1' | Out-Null
        Write-Ok "E-mail a $BudgetEmail a 80 % de $BudgetUsd USD/mois (reel) et a 100 % (prevision)"
    }
    catch { Write-Warning "Budget non cree : $($_.Exception.Message)" }
}

# --------------------------------------------------------------------------------------------
# Actions
# --------------------------------------------------------------------------------------------
function New-DevBox {
    $account = Connect-AwsAccount -ConfirmAccount

    if ($State -and $State.InstanceId) {
        $s = Get-InstanceState $State.InstanceId
        if ($s -and $s -ne 'terminated') {
            throw "La machine $($State.InstanceId) existe deja (etat : $s). Utilise -Action Start, ou -Action Remove pour repartir de zero."
        }
    }
    $others = Invoke-Aws -Arguments @('ec2', 'describe-instances',
        '--filters', "Name=tag:Name,Values=$Name", 'Name=instance-state-name,Values=pending,running,stopping,stopped',
        '--query', 'Reservations[].Instances[].InstanceId', '--output', 'text') -Raw
    if ($others) { throw "Une instance nommee '$Name' existe deja ($others). Supprime-la ou choisis un autre -Name." }

    $net  = Select-Subnet
    Initialize-Iam
    $sgId = Initialize-SecurityGroup $net.VpcId

    Write-Step 'Cle SSH et script d''initialisation'
    $pubKey = Initialize-SshKey
    $userData = $UserDataTemplate.Replace('__PUBKEY__', $pubKey).Replace('__IDLE_MINUTES__', [string]$IdleMinutes).Replace('__NAME__', $Name)
    $userData = $userData -replace "`r`n", "`n"
    $userDataPath = Join-Path $TmpDir 'user-data.sh'
    [IO.File]::WriteAllText($userDataPath, $userData, (New-Object System.Text.UTF8Encoding $false))
    if ((Get-Item $userDataPath).Length -gt 16000) { throw 'Script d''initialisation trop volumineux (> 16 Ko).' }
    Write-Ok 'Pret'

    Write-Step "Creation de l'instance $InstanceType"
    $bdm = @(@{
        DeviceName = '/dev/sda1'
        Ebs = @{ VolumeSize = $DiskGb; VolumeType = 'gp3'; Iops = 3000; Throughput = $DiskThroughput; Encrypted = $true; DeleteOnTermination = $true }
    })
    $tagList = @(@{ Key = 'Name'; Value = $Name }, @{ Key = 'Project'; Value = $Name },
        @{ Key = 'ManagedBy'; Value = $ManagedByTag })
    $tags = @(@{ ResourceType = 'instance'; Tags = $tagList }, @{ ResourceType = 'volume'; Tags = $tagList })
    $runArgs = @('ec2', 'run-instances',
        '--image-id', "resolve:ssm:$UbuntuAmiParam",
        '--instance-type', $InstanceType,
        '--subnet-id', $net.SubnetId,
        '--security-group-ids', $sgId,
        '--iam-instance-profile', "Name=$RoleName",
        '--block-device-mappings', (Write-TempJson 'bdm.json' $bdm),
        '--tag-specifications', (Write-TempJson 'tags.json' $tags),
        '--metadata-options', 'HttpTokens=required,HttpEndpoint=enabled',
        '--instance-initiated-shutdown-behavior', 'stop',
        '--user-data', "file://$userDataPath",
        '--count', '1')

    $instance = $null
    for ($i = 1; $i -le 6 -and -not $instance; $i++) {
        try { $instance = Invoke-Aws -Arguments $runArgs }
        catch {
            if ($_.Exception.Message -match 'IAM Instance Profile|iamInstanceProfile' -and $i -lt 6) {
                Write-Info 'Profil IAM pas encore propage, nouvel essai dans 10 s...'
                Start-Sleep -Seconds 10
            }
            else { throw }
        }
    }
    $instanceId = [string]$instance.Instances[0].InstanceId
    Save-State @{ AwsProfile = $AwsProfile; AccountId = $account; Region = $Region; InstanceId = $instanceId
                  InstanceType = $InstanceType; Az = $net.Az; SecurityGroupId = $sgId; CreatedAt = (Get-Date).ToString('s') }
    Write-Ok "Instance $instanceId lancee en $($net.Az)"

    Invoke-Aws -Arguments @('ec2', 'wait', 'instance-running', '--instance-ids', $instanceId) -Raw | Out-Null
    Write-Ok 'Instance demarree'
    Wait-Ssm $instanceId

    Write-Step 'Configuration SSH du poste'
    Set-SshConfig $instanceId
    Wait-Ssh

    Write-Step 'Installation du logiciel sur la machine (10 a 15 min)'
    & ssh $Name 'cloud-init status --wait > /dev/null; cloud-init status --long; test -f /var/lib/devbox/ready'
    if ($LASTEXITCODE -ne 0) {
        Write-Warning 'Initialisation incomplete. Dernieres lignes du journal :'
        & ssh $Name 'sudo tail -n 40 /var/log/devbox-init.log'
        throw "Corrige puis consulte /var/log/devbox-init.log sur la machine (ssh $Name)."
    }
    Write-Ok 'Logiciels installes'

    & ssh $Name 'test -f /var/run/reboot-required'
    if ($LASTEXITCODE -eq 0) {
        Write-Info 'Redemarrage pour appliquer les mises a jour du noyau...'
        Invoke-Aws -Arguments @('ec2', 'reboot-instances', '--instance-ids', $instanceId) | Out-Null
        Start-Sleep -Seconds 45
        Wait-Ssh
    }

    Write-Step 'Mot de passe du bureau DCV (utilisateur ubuntu)'
    Write-Info 'Choisis un mot de passe solide : il protege le bureau graphique.'
    Set-DcvPassword

    Initialize-Budget $account

    Write-Host "`nMachine prete." -ForegroundColor Green
    Write-Host @"
  Claude Desktop : onglet Code > Environnement > + Add SSH connection
                   Name : $Name   SSH Host : $Name   (laisse le port et la cle vides)
  VS Code        : Remote-SSH > $Name
  Bureau DCV     : .\DevBox.ps1 -Action Dcv
  Arret          : .\DevBox.ps1 -Action Stop   (automatique $IdleMinutes min apres la fin du travail de Claude)
  Delai d'arret  : .\DevBox.ps1 -Action Idle -IdleMinutes 60
  Menage disque  : automatique chaque semaine (simulation : ssh $Name devbox-menage --test)
  Demarrage      : .\DevBox.ps1 -Action Start
  Plus puissant  : .\DevBox.ps1 -Action Resize -InstanceType c8a.4xlarge
"@
}

function Start-DevBox([switch]$Quiet, [switch]$NoSsh) {
    $id = Get-InstanceIdOrThrow
    $s = Get-InstanceState $id
    switch ($s) {
        'running' { if (-not $Quiet) { Write-Ok 'Machine deja demarree' } }
        'pending' { Write-Info 'Demarrage en cours...' }
        'stopping' {
            Write-Info 'Arret en cours, attente avant redemarrage...'
            Invoke-Aws -Arguments @('ec2', 'wait', 'instance-stopped', '--instance-ids', $id) -Raw | Out-Null
            Invoke-Aws -Arguments @('ec2', 'start-instances', '--instance-ids', $id) | Out-Null
        }
        'stopped' {
            Write-Step 'Demarrage de la machine'
            Invoke-Aws -Arguments @('ec2', 'start-instances', '--instance-ids', $id) | Out-Null
        }
        default { throw "Etat inattendu de $id : $s" }
    }
    Invoke-Aws -Arguments @('ec2', 'wait', 'instance-running', '--instance-ids', $id) -Raw | Out-Null
    if ($NoSsh) { return }
    Wait-Ssh
    if (-not $Quiet) { Write-Ok "Connecte-toi depuis Claude Desktop (hote SSH : $Name)" }
}

function Find-DevBoxInstance {
    $list = @(Invoke-Aws -Arguments @('ec2', 'describe-instances',
        '--filters', "Name=tag:Name,Values=$Name", 'Name=instance-state-name,Values=pending,running,stopping,stopped',
        '--query', 'Reservations[].Instances[].{Id:InstanceId,Type:InstanceType,Az:Placement.AvailabilityZone,Sg:SecurityGroups[0].GroupId,State:State.Name,Tags:Tags}'))
    if ($list.Count -eq 0) { throw "Aucune VM '$Name' dans ce compte ($Region). Cree-la avec -Action Create, ou verifie -Name et -Region." }
    if ($list.Count -gt 1) { throw "Plusieurs VM nommees '$Name' : $(@($list | ForEach-Object { $_.Id }) -join ', ')." }
    Assert-DevBoxTags $list[0].Tags "Instance $($list[0].Id)"
    return $list[0]
}

function Add-AuthorizedKey([string]$InstanceId, [string]$PubKey) {
    $file = '/home/ubuntu/.ssh/authorized_keys'
    $params = @{ commands = @("grep -qxF '$PubKey' $file || echo '$PubKey' >> $file") }
    $commandId = Invoke-Aws -Arguments @('ssm', 'send-command', '--instance-ids', $InstanceId,
        '--document-name', 'AWS-RunShellScript', '--comment', "DevBox Join $env:COMPUTERNAME",
        '--parameters', (Write-TempJson 'join.json' $params),
        '--query', 'Command.CommandId', '--output', 'text') -Raw
    $status = Wait-SsmCommand $commandId $InstanceId
    if ($status -ne 'Success') { throw "Ajout de la cle sur la VM en echec (statut : $status). Relance la meme commande." }
}

function Join-DevBox {
    $account = Connect-AwsAccount -ConfirmAccount

    Write-Step "Recherche de la VM '$Name'"
    $vm = Find-DevBoxInstance
    Write-Ok "$($vm.Id) : $($vm.Type) en $($vm.Az), etat $($vm.State)"
    Save-State @{ AwsProfile = $AwsProfile; AccountId = $account; Region = $Region; InstanceId = [string]$vm.Id
                  InstanceType = [string]$vm.Type; Az = [string]$vm.Az; SecurityGroupId = [string]$vm.Sg; JoinedAt = (Get-Date).ToString('s') }

    Start-DevBox -Quiet -NoSsh
    Wait-Ssm $vm.Id

    Write-Step "Cle SSH de ce PC ($env:COMPUTERNAME)"
    $pubKey = Initialize-SshKey
    Add-AuthorizedKey $vm.Id $pubKey
    Write-Ok 'Cle ajoutee sur la VM'

    Write-Step 'Configuration SSH du poste'
    Set-SshConfig $vm.Id
    Wait-Ssh

    Write-Host "`nCe PC est pret." -ForegroundColor Green
    Write-Host @"
  Claude Desktop : onglet Code > Environnement > + Add SSH connection
                   Name : $Name   SSH Host : $Name   (laisse le port et la cle vides)
  Usage          : .\DevBox.ps1 -Action Start | Stop | Status | Dcv
"@
}

function Stop-DevBox {
    $id = Get-InstanceIdOrThrow
    $s = Get-InstanceState $id
    if ($s -eq 'stopped') { Write-Ok 'Machine deja arretee'; return }
    Write-Step 'Arret de la machine'
    Invoke-Aws -Arguments @('ec2', 'stop-instances', '--instance-ids', $id) | Out-Null
    # Un systeme fige ignore l'arret normal : on force au bout de 3 minutes.
    $forceAt = (Get-Date).AddSeconds(180)
    $deadline = (Get-Date).AddSeconds(900)
    $forced = $false
    while ((Get-Date) -lt $deadline) {
        if ((Get-InstanceState $id) -eq 'stopped') { break }
        if (-not $forced -and (Get-Date) -ge $forceAt) {
            Write-Info "Pas d'arret apres 3 min (systeme fige ?) : arret force."
            Invoke-Aws -Arguments @('ec2', 'stop-instances', '--instance-ids', $id, '--force') | Out-Null
            $forced = $true
        }
        Start-Sleep -Seconds 10
    }
    $final = Get-InstanceState $id
    if ($final -ne 'stopped') { throw "La VM n'est pas arretee (etat AWS : $final). Relance -Action Stop ou verifie dans la console AWS." }
    Write-Ok "Etat confirme par AWS : $final. Seul le disque reste facture."
}

# Tarifs a la demande eu-west-1 (USD/h), pour l'estimation de -Action Cost.
$HourlyUsd = @{ 'c8a.2xlarge' = 0.4625; 'm8a.2xlarge' = 0.54; 'c8a.4xlarge' = 0.925; 'm8a.4xlarge' = 1.09 }

# Services comptes comme "IA" dans les couts factures.
$AiServicePatternAws   = 'Bedrock|SageMaker|Comprehend|Textract|Rekognition|Transcribe|Polly|Translate|Kendra|Amazon Q|Claude|Anthropic|Llama|Mistral|Titan|Nova|Cohere|DeepSeek'
$AiServicePatternAzure = 'OpenAI|Foundry|Cognitive|Azure AI|Machine Learning|Models|Speech|Language|Vision|Document Intelligence|Bot Service'

function Write-CostLines($Lines, [string]$Currency, [string]$AiPattern, [string]$Label) {
    $Lines = @($Lines | Where-Object { $_.Cost -ge 0.005 })
    if ($Lines.Count -eq 0) { Write-Ok 'Aucun cout ce mois-ci'; return }
    foreach ($l in ($Lines | Sort-Object Cost -Descending | Select-Object -First 10)) {
        $tag = if ($l.Service -match $AiPattern) { '  [IA]' } else { '' }
        Write-Ok ("{0,-40} {1,10:N2} {2}{3}" -f $l.Service, $l.Cost, $Currency, $tag)
    }
    $ai = ($Lines | Where-Object { $_.Service -match $AiPattern } | Measure-Object Cost -Sum).Sum
    $all = ($Lines | Measure-Object Cost -Sum).Sum
    Write-Host ("    {0,-40} {1,10:N2} {2}" -f "Total $Label", $all, $Currency) -ForegroundColor Green
    Write-Host ("    {0,-40} {1,10:N2} {2}" -f "  dont IA", [double]$ai, $Currency) -ForegroundColor Cyan
}

function Show-OpenCodeUsage([bool]$VmRunning, [datetime]$Now) {
    Write-Step 'IA via OpenCode, ce mois (temps reel, tous fournisseurs)'
    if (-not $VmRunning) { Write-Info 'VM eteinte : statistiques OpenCode lues a la prochaine execution VM allumee.'; return }
    $days = $Now.Day - 1
    $log = Join-Path $TmpDir 'ssh-stats.log'
    $prevEnc = [Console]::OutputEncoding
    try {
        [Console]::OutputEncoding = New-Object System.Text.UTF8Encoding $false
        $out = @(& ssh -E $log $Name "test -x ~/.opencode/bin/opencode && ~/.opencode/bin/opencode stats --cost --models --days $days 2>/dev/null")
    }
    finally { [Console]::OutputEncoding = $prevEnc }
    if ($out.Count -eq 0) { Write-Info "OpenCode non installe sur la VM (devbox opencode), ou aucune donnee."; return }
    foreach ($line in $out) { Write-Host "    $line" }
    Write-Info "Cout calcule par OpenCode a partir des jetons consommes et des tarifs publics des modeles."
}

function Show-Cost {
    $id = Get-InstanceIdOrThrow
    $info = Invoke-Aws -Arguments @('ec2', 'describe-instances', '--instance-ids', $id, '--query',
        'Reservations[0].Instances[0].{Type:InstanceType,State:State.Name,Launch:LaunchTime,Mon:Monitoring.State}')
    $vol = Invoke-Aws -Arguments @('ec2', 'describe-volumes', '--filters', "Name=attachment.instance-id,Values=$id",
        '--query', 'Volumes[0].{Size:Size,Thr:Throughput}') -AllowFail
    $now = [DateTime]::UtcNow
    $monthStart = New-Object DateTime ($now.Year, $now.Month, 1, 0, 0, 0, [DateTimeKind]::Utc)
    $daysInMonth = [DateTime]::DaysInMonth($now.Year, $now.Month)
    $rate = $HourlyUsd[[string]$info.Type]
    $fmt = { param($v) '{0:N2} $' -f $v }

    Write-Step "Couts de la VM $Name ($($info.Type)) depuis le $($monthStart.ToString('dd/MM'))"

    # Heures allumee : CloudWatch publie un point CPU toutes les 5 min (1 min en surveillance detaillee)
    # tant que la VM tourne. Donnee a jour a ~10 min pres, y compris VM eteinte.
    $stats = Invoke-Aws -Arguments @('cloudwatch', 'get-metric-statistics', '--namespace', 'AWS/EC2', '--metric-name', 'CPUUtilization',
        '--dimensions', "Name=InstanceId,Value=$id", '--start-time', $monthStart.ToString('yyyy-MM-ddTHH:mm:ssZ'),
        '--end-time', $now.ToString('yyyy-MM-ddTHH:mm:ssZ'), '--period', '86400', '--statistics', 'SampleCount') -AllowFail
    if ($null -eq $stats) {
        Write-Warning "Lecture CloudWatch refusee : ajoute la permission (README, section 'Suivre les couts')."
        $hours = $null
    }
    else {
        $perHour = if ($info.Mon -eq 'enabled') { 60 } else { 12 }
        $samples = 0
        foreach ($d in @($stats.Datapoints)) { $samples += [double]$d.SampleCount }
        $hours = $samples / $perHour
    }

    $total = 0.0
    if ($null -ne $hours) {
        Write-Ok ("Heures allumee ce mois   : {0:N1} h" -f $hours)
        if ($rate) {
            $vm = $hours * $rate
            $ip = $hours * 0.005
            $total += $vm + $ip
            Write-Ok ("Instance ({0} $/h)    : {1}" -f $rate, (& $fmt $vm))
            Write-Ok ("IPv4 publique            : {0}" -f (& $fmt $ip))
        }
        else {
            Write-Info "Tarif de $($info.Type) inconnu du script : estimation de l'instance non calculee."
        }
    }
    if ($vol) {
        $diskMonth = 0.088 * [double]$vol.Size + 0.044 * [Math]::Max(0, [double]$vol.Thr - 125)
        $disk = $diskMonth * (($now - $monthStart).TotalDays / $daysInMonth)
        $total += $disk
        Write-Ok ("Disque ({0} Go, prorata) : {1}  ({2}/mois)" -f $vol.Size, (& $fmt $disk), (& $fmt $diskMonth))
    }
    if ($total -gt 0) { Write-Host ("    Total estime            : {0}" -f (& $fmt $total)) -ForegroundColor Green }

    if ($info.State -eq 'running' -and $info.Launch) {
        $since = ConvertTo-Date ([string]$info.Launch)
        if ($since) {
            $h = ([DateTimeOffset]::UtcNow - $since).TotalHours
            $cost = if ($rate) { ' (~' + (& $fmt ($h * ($rate + 0.005))) + ')' } else { '' }
            Write-Info ("Allumee depuis {0:N1} h{1}" -f $h, $cost)
        }
    }

    Write-Info "Estimation sur le tarif actuel du type de VM."

    # Montant reellement facture (tout le compte AWS) par service, avec ~24 h de decalage. 0,01 $ par appel.
    Write-Step 'Facture AWS du mois, par service (decalage ~24 h)'
    $end = $now.AddDays(1).ToString('yyyy-MM-dd')
    $ce = Invoke-Aws -Arguments @('ce', 'get-cost-and-usage', '--time-period', "Start=$($monthStart.ToString('yyyy-MM-dd')),End=$end",
        '--granularity', 'MONTHLY', '--metrics', 'UnblendedCost', '--group-by', 'Type=DIMENSION,Key=SERVICE') -RegionOverride 'us-east-1' -AllowFail
    if ($ce -and $ce.ResultsByTime) {
        $lines = @(foreach ($r in @($ce.ResultsByTime)) {
            foreach ($g in @($r.Groups)) {
                [pscustomobject]@{
                    Service = [string]@($g.Keys)[0]
                    Cost    = [double]::Parse([string]$g.Metrics.UnblendedCost.Amount, [Globalization.CultureInfo]::InvariantCulture)
                }
            }
        })
        Write-CostLines $lines '$' $AiServicePatternAws 'AWS'
    }
    else {
        Write-Info "Indisponible (permission ce:GetCostAndUsage, ou Cost Explorer pas encore active sur le compte)."
    }

    Show-OpenCodeUsage ($info.State -eq 'running') $now
    Show-AzureCost
}

function Invoke-Az([string[]]$Arguments, [switch]$AllowFail) {
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try { $out = & az @Arguments --only-show-errors -o json 2>&1 } finally { $ErrorActionPreference = $prev }
    $code = $LASTEXITCODE
    $stdout = ($out | Where-Object { $_ -isnot [System.Management.Automation.ErrorRecord] }) -join "`n"
    $stderr = ($out | Where-Object { $_ -is [System.Management.Automation.ErrorRecord] } |
        ForEach-Object { $_.Exception.Message } | Where-Object { $_ -match '\S' }) -join "`n"
    if ($code -ne 0) {
        if ($AllowFail) { return $null }
        throw "az $($Arguments[0..1] -join ' ') a echoue : $stderr"
    }
    if ([string]::IsNullOrWhiteSpace($stdout)) { return $null }
    return ($stdout | ConvertFrom-Json)
}

function Connect-Azure {
    $wbin = "$env:ProgramFiles\Microsoft SDKs\Azure\CLI2\wbin"
    if (-not (Get-Command az -ErrorAction SilentlyContinue) -and (Test-Path $wbin)) { $env:Path += ";$wbin" }
    if (-not (Get-Command az -ErrorAction SilentlyContinue)) {
        Write-Info 'Azure CLI absente, installation via winget...'
        winget install -e --id Microsoft.AzureCLI --accept-source-agreements --accept-package-agreements
        if (Test-Path $wbin) { $env:Path += ";$wbin" }
        if (-not (Get-Command az -ErrorAction SilentlyContinue)) {
            throw 'Azure CLI introuvable. Installe-la (https://aka.ms/installazurecliwindows) puis relance.'
        }
    }
    if (-not (Invoke-Az @('account', 'show') -AllowFail)) {
        Write-Info 'Connexion a Azure (navigateur)...'
        $az = (Get-Command az -CommandType Application | Select-Object -First 1).Source
        if ((Invoke-Interactive $az @('login', '--only-show-errors', '-o', 'none')) -ne 0) { throw 'Connexion Azure echouee.' }
    }
}

function Show-AzureCost {
    $sub = if ($AzureSubscription) { $AzureSubscription } elseif ($State -and $State.AzureSubscription) { [string]$State.AzureSubscription } else { $null }
    $rg = if ($AzureResourceGroup) { $AzureResourceGroup } elseif ($State -and $State.AzureResourceGroup) { [string]$State.AzureResourceGroup } else { $null }
    if (-not $sub) {
        Write-Info 'Azure : non configure. Une fois : .\DevBox.ps1 -Action Cost -AzureSubscription <nom ou ID> [-AzureResourceGroup <groupe>]'
        return
    }
    Connect-Azure
    $acc = Invoke-Az @('account', 'show', '--subscription', $sub) -AllowFail
    if (-not $acc) { Write-Warning "Abonnement Azure '$sub' introuvable pour ce compte (liste : az account list -o table)."; return }
    $save = @{ AzureSubscription = [string]$acc.id }
    if ($rg) { $save.AzureResourceGroup = $rg }
    Save-State $save

    $scope = "/subscriptions/$($acc.id)"
    $label = [string]$acc.name
    if ($rg) { $scope += "/resourceGroups/$rg"; $label += " / $rg" }
    Write-Step "Facture Azure du mois, par service ($label, decalage de quelques heures)"

    # Cost Management : montant reel, avec quelques heures de decalage (jusqu'a ~24 h).
    $body = @{
        type      = 'ActualCost'
        timeframe = 'MonthToDate'
        dataset   = @{
            granularity = 'None'
            aggregation = @{ totalCost = @{ name = 'Cost'; 'function' = 'Sum' } }
            grouping    = @(@{ type = 'Dimension'; name = 'ServiceName' })
        }
    }
    $file = (Write-TempJson 'azure-cost.json' $body) -replace '^file://', ''
    $res = Invoke-Az @('rest', '--method', 'post',
        '--url', "https://management.azure.com$scope/providers/Microsoft.CostManagement/query?api-version=2023-11-01",
        '--body', "@$file") -AllowFail
    if (-not $res) { Write-Warning "Lecture des couts Azure refusee : il faut le role 'Lecteur de gestion des couts' (Cost Management Reader) sur $label."; return }

    $cols = @($res.properties.columns | ForEach-Object { [string]$_.name })
    $iCost = [Array]::IndexOf($cols, 'Cost'); if ($iCost -lt 0) { $iCost = [Array]::IndexOf($cols, 'PreTaxCost') }
    $iSvc = [Array]::IndexOf($cols, 'ServiceName')
    $iCur = [Array]::IndexOf($cols, 'Currency')
    $lines = @(foreach ($row in @($res.properties.rows)) {
        [pscustomobject]@{
            Service  = if ($iSvc -ge 0) { [string]$row[$iSvc] } else { 'Total' }
            Cost     = [double]$row[$iCost]
            Currency = if ($iCur -ge 0) { [string]$row[$iCur] } else { '' }
        }
    })
    $cur = if ($lines.Count -gt 0) { $lines[0].Currency } else { '' }
    Write-CostLines $lines $cur $AiServicePatternAzure 'Azure'
}

function Show-Status {
    $id = Get-InstanceIdOrThrow
    $info = Invoke-Aws -Arguments @('ec2', 'describe-instances', '--instance-ids', $id,
        '--query', 'Reservations[0].Instances[0].{State:State.Name,Type:InstanceType,Az:Placement.AvailabilityZone,Launch:LaunchTime}') -AllowFail
    Write-Step "Machine $Name"
    if (-not $info) { Write-Info "Instance $id introuvable (supprimee ?)."; return }
    Write-Info "Instance : $id"
    Write-Info "Etat     : $($info.State)"
    Write-Info "Type     : $($info.Type) ($($info.Az))"
    Write-Info "Compte   : $AccountId / profil $AwsProfile"
    if ($info.State -eq 'running') { Write-Info "Demarree : $($info.Launch)" }
}

function Open-Dcv {
    Start-DevBox -Quiet
    $id = Get-InstanceIdOrThrow
    Write-Step 'Bureau graphique DCV'
    & ssh $Name 'sudo /usr/local/bin/devbox-dcv-session'
    if ($LASTEXITCODE -ne 0) { Write-Warning 'Creation de la session DCV en echec : verifie avec ssh devbox "sudo dcv list-sessions".' }

    $tunnel = "Write-Host 'Tunnel DCV actif sur localhost:$DcvLocalPort. Ferme cette fenetre pour le couper.'; " +
              "aws ssm start-session --target $id --document-name AWS-StartPortForwardingSession " +
              "--parameters 'portNumber=8443,localPortNumber=$DcvLocalPort' --profile $AwsProfile --region $Region"
    Start-Process -FilePath 'powershell.exe' -ArgumentList "-NoExit -NoProfile -Command `"$tunnel`""
    Start-Sleep -Seconds 8
    Start-Process "https://localhost:$DcvLocalPort/#dev"
    Write-Ok 'Bureau ouvert dans le navigateur (certificat auto-signe : accepte l''avertissement)'
    Write-Info 'Identifiant : ubuntu. Mot de passe oublie : .\DevBox.ps1 -Action Password'
    Write-Info "Client DCV natif (facultatif, plus fluide) : connexion a localhost:$DcvLocalPort"
}

# Modele d'agent du depot (opencode/agents/*.md, UTF-8), modele de langage insere, encode en base64
# pour traverser SSH sans souci d'encodage (le script lui-meme reste en ASCII).
function Get-AgentTemplate([string]$FileName, [string]$Model) {
    $path = Join-Path (Join-Path (Join-Path $RepoDir 'opencode') 'agents') $FileName
    if (-not (Test-Path $path)) { throw "Modele d'agent introuvable : $path (recupere le depot complet avec git pull)." }
    $text = ([IO.File]::ReadAllText($path, [Text.Encoding]::UTF8) -replace "`r", '').Replace('__MODEL__', $Model)
    return [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($text))
}

# Envoie la cle API Azure DeepSeek sur la VM par l'entree standard de SSH : elle n'apparait ni dans
# une ligne de commande ni dans un fichier temporaire, et n'est stockee que sur la VM (droits 600).
function Send-DeepSeekKey([switch]$Required) {
    $prompt = if ($Required) { 'Cle API de la ressource Azure DeepSeek' } else { 'Cle API de la ressource Azure DeepSeek (Entree : garder la cle actuelle)' }
    $secure = Read-Host $prompt -AsSecureString
    $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($secure)
    try { $plain = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr) } finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr) }
    if (-not $plain) { return $false }
    $log = Join-Path $TmpDir 'ssh-opencode-key.log'
    $plain | & ssh -E $log $Name "umask 077; mkdir -p ~/.config/opencode; tr -d '\r\n' > ~/.config/opencode/azure-deepseek.key"
    if ($LASTEXITCODE -ne 0) { throw "Envoi de la cle sur la VM impossible : $(Get-Content $log -Tail 1 -ErrorAction SilentlyContinue)" }
    return $true
}

function Open-OpenCode {
    $deepSeek = [bool]($DeepSeekResource -and $DeepSeekDeployment)
    if (($DeepSeekResource -or $DeepSeekDeployment) -and -not $deepSeek) {
        throw 'Pour DeepSeek, donne les deux : -DeepSeekResource <nom de la ressource Azure> -DeepSeekDeployment <nom du deploiement>.'
    }
    $executor = if ($ExecutorModel) { $ExecutorModel } elseif ($deepSeek) { "azure-deepseek/$DeepSeekDeployment#high" } else { '' }
    $orchB64 = ''; $execB64 = ''
    if ($executor) {
        $orchB64 = Get-AgentTemplate 'orchestrateur.md' $OrchestratorModel
        $execB64 = Get-AgentTemplate 'executant.md' $executor
    }

    Start-DevBox -Quiet

    Write-Step 'OpenCode 2 sur la VM'
    # Idempotent. L'application OpenCode se connecte par SSH (hote $Name) et demarre elle-meme le serveur
    # OpenCode de la VM : ce script installe ou met a jour OpenCode 2, compte une application connectee
    # comme activite pour l'arret automatique, et, si demande, declare Azure DeepSeek et les deux agents.
    $setup = @'
set -e
export PATH="$HOME/.opencode/bin:$HOME/.local/bin:$PATH"
cur=$(opencode --version 2>/dev/null | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -n 1 || true)
case "$cur" in
  2.*) ;;
  *) echo "Installation d'OpenCode 2 sur la VM..." >&2
     curl -fsSL https://opencode.ai/v2/install | bash >/dev/null ;;
esac
OC="$HOME/.opencode/bin/opencode"
[ -x "$OC" ] || OC=$(command -v opencode || true)
if [ -z "$OC" ]; then echo "opencode introuvable apres installation" >&2; exit 1; fi
CFG="$HOME/.config/opencode"
mkdir -p "$HOME/projets" "$CFG/agents"
if [ ! -f "$CFG/AGENTS.md" ] && [ -f "$HOME/.claude/CLAUDE.md" ]; then
  cp "$HOME/.claude/CLAUDE.md" "$CFG/AGENTS.md"
fi
# Anciennes versions du script : serveur en service systemd. L'application le gere maintenant elle-meme.
if [ -f /etc/systemd/system/opencode-serve.service ]; then
  sudo systemctl disable --now opencode-serve >/dev/null 2>&1 || true
  sudo rm -f /etc/systemd/system/opencode-serve.service
  sudo systemctl daemon-reload
  echo "OLD_UNIT_REMOVED"
fi
IDLE=/usr/local/bin/devbox-idle-check
if [ -f "$IDLE" ] && ! grep -q 'sport = :__PORT__' "$IDLE"; then
  sudo sed -i -e 's/ or sport = :4096 )/ )/' -e 's/( sport = :8443 )/( sport = :8443 or sport = :__PORT__ )/' "$IDLE"
fi
DS_RES='__DS_RES__'
DS_DEP='__DS_DEP__'
if [ -n "$DS_RES" ] && [ -n "$DS_DEP" ]; then
  if [ -f "$CFG/opencode.jsonc" ]; then F="$CFG/opencode.jsonc"
  elif [ -f "$CFG/opencode.json" ]; then F="$CFG/opencode.json"
  else F="$CFG/opencode.jsonc"; echo '{}' > "$F"
  fi
  if jq empty "$F" >/dev/null 2>&1; then
    T=$(mktemp)
    jq --arg res "$DS_RES" --arg dep "$DS_DEP" '.provider["azure-deepseek"] = {
      name: "Azure DeepSeek",
      npm: "@ai-sdk/openai-compatible",
      options: {
        baseURL: ("https://" + $res + ".openai.azure.com/openai/v1"),
        apiKey: "{file:~/.config/opencode/azure-deepseek.key}"
      },
      models: { ($dep): { name: "DeepSeek V4.1 Flash", limit: { context: 1000000, output: 128000 },
        cost: { input: 0.30, output: 1.20, cache_read: 0.006 } } }
    }' "$F" > "$T"
    mv "$T" "$F"
    echo "DS_PROVIDER_OK"
  else
    echo "DS_CONFIG_UNREADABLE=$F"
  fi
  [ -s "$CFG/azure-deepseek.key" ] || echo "DS_KEY_MISSING"
fi
ORCH_B64='__ORCH_B64__'
EXEC_B64='__EXEC_B64__'
if [ -n "$EXEC_B64" ]; then
  for a in orchestrateur executant; do
    f="$CFG/agents/$a.md"
    if [ -f "$f" ]; then echo "AGENT_KEPT=$a"; continue; fi
    if [ "$a" = orchestrateur ]; then b="$ORCH_B64"; else b="$EXEC_B64"; fi
    printf '%s' "$b" | base64 -d > "$f"
    echo "AGENT_CREATED=$a"
  done
fi
"$OC" service start >/dev/null 2>&1 || true
"$OC" reload >/dev/null 2>&1 || true
echo "VERSION=$("$OC" --version 2>/dev/null | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -n 1)"
echo "SETUP_OK"
'@
    $setup = ($setup -replace "`r", '').Replace('__PORT__', [string]$OpenCodePort)
    $setup = $setup.Replace('__DS_RES__', [string]$DeepSeekResource).Replace('__DS_DEP__', [string]$DeepSeekDeployment)
    $setup = $setup.Replace('__ORCH_B64__', $orchB64).Replace('__EXEC_B64__', $execB64)
    $b64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($setup))
    $log = Join-Path $TmpDir 'ssh-opencode.log'
    $out = @(& ssh -E $log $Name "echo $b64 | base64 -d > /tmp/devbox-opencode.sh && bash /tmp/devbox-opencode.sh; rc=`$?; rm -f /tmp/devbox-opencode.sh; exit `$rc")
    $text = $out -join "`n"
    if ($text -notmatch 'SETUP_OK') {
        $sshError = Get-Content $log -Tail 1 -ErrorAction SilentlyContinue
        throw "Installation d'OpenCode sur la VM en echec. $sshError"
    }
    $version = if ($text -match 'VERSION=(\d+\.\d+\.\d+)') { $Matches[1] } else { '?' }
    Write-Ok "OpenCode $version pret sur la VM"
    if ($text -match 'OLD_UNIT_REMOVED') { Write-Ok "Ancien service opencode-serve retire : l'application gere le serveur par SSH" }

    if ($deepSeek) {
        Write-Step 'Fournisseur Azure DeepSeek'
        if ($text -match 'DS_CONFIG_UNREADABLE=(\S+)') {
            Write-Warning "$($Matches[1]) contient des commentaires ou n'est pas du JSON valide : fournisseur non ajoute. Voir le README, section OpenCode."
        }
        elseif ($text -match 'DS_PROVIDER_OK') {
            Write-Ok "azure-deepseek/$DeepSeekDeployment (ressource $DeepSeekResource)"
        }
        $missing = $text -match 'DS_KEY_MISSING'
        if ($missing -or $Bound.ContainsKey('DeepSeekResource')) {
            if (Send-DeepSeekKey -Required:$missing) {
                & ssh -E $log $Name '~/.opencode/bin/opencode reload >/dev/null 2>&1 || true' | Out-Null
                Write-Ok 'Cle enregistree sur la VM uniquement (~/.config/opencode/azure-deepseek.key, droits 600)'
            }
            elseif ($missing) {
                Write-Warning "Aucune cle : relance .\DevBox.ps1 -Action OpenCode pour la saisir."
            }
        }
        Save-State @{ DeepSeekResource = $DeepSeekResource; DeepSeekDeployment = $DeepSeekDeployment }
    }

    if ($executor) {
        Write-Step 'Agents'
        foreach ($m in [regex]::Matches($text, 'AGENT_(CREATED|KEPT)=(\w+)')) {
            $agent = $m.Groups[2].Value
            if ($m.Groups[1].Value -eq 'CREATED') { Write-Ok "$agent cree" }
            else { Write-Info "$agent deja present sur la VM, conserve (pour le recreer : supprime ~/.config/opencode/agents/$agent.md puis relance)" }
        }
        Write-Info "Orchestrateur : $OrchestratorModel   Executant : $executor"
        $models = @{}
        if ($Bound.ContainsKey('OrchestratorModel')) { $models.OrchestratorModel = $OrchestratorModel }
        if ($Bound.ContainsKey('ExecutorModel')) { $models.ExecutorModel = $ExecutorModel }
        if ($models.Count) { Save-State $models }
    }

    Write-Host @"

Dans l'application OpenCode (une seule fois) :
  1. Ajouter un serveur > Ajouter le serveur SSH, commande hote : $Name, puis Se connecter
  2. Ajouter un projet > un dossier de /home/ubuntu/projets
"@
    if ($executor) {
        Write-Host @"
  3. Parametres > Preferences > Agents personnalises : active
  4. Dans la zone de saisie : agent orchestrateur, effort High (Ctrl+. pour changer d'agent)
"@
    }
    Write-Host "Ensuite : devbox start, puis ouvre l'application (elle se reconnecte a la VM allumee)."
}

function Set-DevBoxType {
    if (-not $Bound.ContainsKey('InstanceType')) { throw 'Precise le nouveau type, par exemple : -InstanceType c8a.4xlarge' }
    $id = Get-InstanceIdOrThrow
    Write-Step "Passage en $InstanceType"
    Stop-DevBox
    Invoke-Aws -Arguments @('ec2', 'modify-instance-attribute', '--instance-id', $id, '--instance-type', "Value=$InstanceType") | Out-Null
    Save-State @{ InstanceType = $InstanceType }
    Write-Ok "Type change en $InstanceType"
    Start-DevBox
}

function Set-IdleDelay {
    if (-not $Bound.ContainsKey('IdleMinutes')) { throw 'Precise le delai, par exemple : -IdleMinutes 60' }
    Start-DevBox -Quiet
    Write-Step "Delai d'arret automatique : $IdleMinutes min"
    & ssh $Name "sudo sed -i 's/^LIMIT=.*/LIMIT=$IdleMinutes/' /usr/local/bin/devbox-idle-check"
    if ($LASTEXITCODE -ne 0) { throw 'Modification impossible.' }
    Save-State @{ IdleMinutes = $IdleMinutes }
    Write-Ok "La VM s'eteindra $IdleMinutes min apres la fin du travail de Claude"
}

function Remove-DevBox {
    $id = Get-InstanceIdOrThrow
    Write-Warning "Suppression definitive de $id et de son disque. Le code non pousse sur Git sera perdu."
    $confirm = Read-Host 'Tape SUPPRIMER pour confirmer'
    if ($confirm -ne 'SUPPRIMER') { Write-Info 'Annule.'; return }

    $instance = Invoke-Aws -Arguments @('ec2', 'describe-instances', '--filters', "Name=instance-id,Values=$id",
        '--query', 'Reservations[].Instances[].{Id:InstanceId,Tags:Tags}')
    $instances = @($instance | Where-Object { $_ })
    if ($instances.Count -gt 0) { Assert-DevBoxTags $instances[0].Tags "Instance $id" }
    if ($State.SecurityGroupId) {
        $sg = Invoke-Aws -Arguments @('ec2', 'describe-security-groups', '--filters', "Name=group-id,Values=$($State.SecurityGroupId)",
            '--query', 'SecurityGroups[].{Id:GroupId,Tags:Tags}')
        $groups = @($sg | Where-Object { $_ })
        if ($groups.Count -gt 0) { Assert-DevBoxTags $groups[0].Tags "Groupe de securite $($State.SecurityGroupId)" }
    }
    $role = Invoke-Aws -Arguments @('iam', 'get-role', '--role-name', $RoleName) -AllowNotFound
    if ($role) { Assert-DevBoxTags $role.Role.Tags "Role IAM $RoleName" }
    $profile = Invoke-Aws -Arguments @('iam', 'get-instance-profile', '--instance-profile-name', $RoleName) -AllowNotFound
    if ($profile) { Assert-DevBoxTags $profile.InstanceProfile.Tags "Profil IAM $RoleName" }

    Write-Step 'Suppression de la machine'
    Invoke-Aws -Arguments @('ec2', 'terminate-instances', '--instance-ids', $id) -AllowFail | Out-Null
    Invoke-Aws -Arguments @('ec2', 'wait', 'instance-terminated', '--instance-ids', $id) -Raw -AllowFail | Out-Null
    Write-Ok "Instance $id supprimee"

    if ($State.SecurityGroupId) {
        for ($i = 0; $i -lt 6; $i++) {
            Invoke-Aws -Arguments @('ec2', 'delete-security-group', '--group-id', $State.SecurityGroupId) -Raw -AllowFail | Out-Null
            $still = Invoke-Aws -Arguments @('ec2', 'describe-security-groups', '--group-ids', $State.SecurityGroupId) -AllowFail
            if (-not $still) { break }
            Start-Sleep -Seconds 10
        }
        Write-Ok 'Groupe de securite supprime'
    }

    Invoke-Aws -Arguments @('iam', 'remove-role-from-instance-profile', '--instance-profile-name', $RoleName, '--role-name', $RoleName) -AllowFail | Out-Null
    Invoke-Aws -Arguments @('iam', 'delete-instance-profile', '--instance-profile-name', $RoleName) -AllowFail | Out-Null
    Invoke-Aws -Arguments @('iam', 'detach-role-policy', '--role-name', $RoleName, '--policy-arn', 'arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore') -AllowFail | Out-Null
    Invoke-Aws -Arguments @('iam', 'delete-role-policy', '--role-name', $RoleName, '--policy-name', 'dcv-license') -AllowFail | Out-Null
    Invoke-Aws -Arguments @('iam', 'delete-role', '--role-name', $RoleName) -AllowFail | Out-Null
    Write-Ok 'Role IAM supprime'

    Invoke-Aws -Arguments @('budgets', 'delete-budget', '--account-id', $AccountId, '--budget-name', $BudgetName) -RegionOverride 'us-east-1' -AllowFail | Out-Null
    Remove-SshConfig
    Remove-Item $StatePath -Force -ErrorAction SilentlyContinue
    Write-Ok 'Budget, entree SSH et etat local supprimes (la cle SSH est conservee)'
}

# --------------------------------------------------------------------------------------------
# Point d'entree
# --------------------------------------------------------------------------------------------
try {
    if ($Action -eq 'Status' -and -not $State) {
        Write-Host "Aucune machine '$Name' enregistree sur ce PC."
        Write-Host '  Nouvelle VM        : .\DevBox.ps1 -Action Create -AwsProfile <profil> -AccountId <12 chiffres> -BudgetEmail <e-mail>'
        Write-Host '  VM deja existante  : .\DevBox.ps1 -Action Join -AwsProfile <profil> -AccountId <12 chiffres>'
        return
    }
    Assert-Prerequisites
    if ($Action -notin @('Create', 'Join')) { Connect-AwsAccount | Out-Null }
    switch ($Action) {
        'Create'   { New-DevBox }
        'Join'     { Join-DevBox }
        'Start'    { Start-DevBox }
        'Stop'     { Stop-DevBox }
        'Status'   { Show-Status }
        'Cost'     { Show-Cost }
        'Dcv'      { Open-Dcv }
        'OpenCode' { Open-OpenCode }
        'Password' { Start-DevBox -Quiet; Set-DcvPassword }
        'Resize'   { Set-DevBoxType }
        'Idle'     { Set-IdleDelay }
        'Remove'   { Remove-DevBox }
    }
}
catch {
    Write-Host "`nERREUR : $($_.Exception.Message)" -ForegroundColor Red
    exit 1
}
finally {
    Remove-Item $TmpDir -Recurse -Force -ErrorAction SilentlyContinue
}
