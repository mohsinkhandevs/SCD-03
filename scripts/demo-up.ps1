<#
.SYNOPSIS
  Bring the RAHBAR demo stack up after a reboot with ONE command.
.DESCRIPTION
  Idempotent. Starts minikube if needed, waits for every pod in namespace
  `rahbar`, ensures Ollama is running with the required models, starts the
  UI/API/Ingress port-forwards, verifies /readyz and Chroma chunk count
  through the API (without heavy in-pod Python processes), pre-warms Ollama
  with one real question, and prints a summary. Uses `minikube start` only;
  it never deletes anything.
  Usage:  .\scripts\demo-up.ps1 [-OpenBrowser]
#>
param(
  [switch]$OpenBrowser
)

$ErrorActionPreference = 'Continue'
$ns = 'rahbar'
$mk = 'C:\Program Files\Kubernetes\Minikube'
if (-not (Get-Command minikube -ErrorAction SilentlyContinue)) { $env:Path += ";$mk" }
$fail = 0
function Pass($m) { Write-Host "[PASS] $m" -ForegroundColor Green }
function Fail($m) { Write-Host "[FAIL] $m" -ForegroundColor Red; $script:fail++ }
function Info($m) { Write-Host "[....] $m" -ForegroundColor Cyan }

# 1. Docker Desktop
docker info *> $null
if ($LASTEXITCODE -ne 0) {
  Fail 'Docker Desktop is not running. Start Docker Desktop, wait for the whale icon to settle, then re-run this script.'
  exit 1
}
Pass 'Docker Desktop is running'

# 2. minikube
$st = (minikube status --format '{{.Host}}/{{.Kubelet}}/{{.APIServer}}' 2>$null)
if ($st -ne 'Running/Running/Running') {
  Info "minikube is '$st' - running 'minikube start' (1-3 minutes)"
  minikube start | Out-Host
}
$st = (minikube status --format '{{.Host}}/{{.Kubelet}}/{{.APIServer}}' 2>$null)
if ($st -eq 'Running/Running/Running') { Pass 'minikube is Running' } else { Fail "minikube status: $st"; exit 1 }

# 3. wait for pods (timeout 10 min). Completed Job pods are ignored.
Info 'waiting for all rahbar pods to be Running and api to be 3/3 Ready (timeout 10 min)'
$deadline = (Get-Date).AddMinutes(10)
$ok = $false
while ((Get-Date) -lt $deadline) {
  $pods = kubectl get pods -n $ns -o json 2>$null | ConvertFrom-Json
  if ($pods -and $pods.items) {
    $live = $pods.items | Where-Object { $_.status.phase -ne 'Succeeded' }
    $notReady = $live | Where-Object {
      -not ($_.status.phase -eq 'Running' -and (($_.status.containerStatuses | Where-Object { -not $_.ready }).Count -eq 0))
    }
    $apiReady = ($live | Where-Object { $_.metadata.labels.app -eq 'api' -and $_.status.phase -eq 'Running' -and (($_.status.containerStatuses | Where-Object { -not $_.ready }).Count -eq 0) }).Count
    if (@($notReady).Count -eq 0 -and $apiReady -ge 3) { $ok = $true; break }
  }
  Start-Sleep -Seconds 10
}
kubectl get pods -n $ns | Out-Host
if ($ok) { Pass 'all pods Running; api >= 3 Ready' } else { Fail 'pods not all Ready within 10 min (wait 2 more minutes and re-run; see docs/DEMO.md troubleshooting)' }

# 4. Ollama models present + reachable (no heavy chromadb imports inside 128Mi API pods)
$provider = kubectl get cm rahbar-config -n $ns -o jsonpath='{.data.LLM_PROVIDER}'
if ($provider -eq 'ollama-host') {
  $tags = $null
  try { $tags = (Invoke-RestMethod http://127.0.0.1:11434/api/tags -TimeoutSec 10).models.name -join ' ' } catch { }
  if (-not $tags -and (Get-Command ollama -ErrorAction SilentlyContinue)) {
    Info 'host Ollama not answering yet - starting ollama serve'
    Start-Process -WindowStyle Hidden -FilePath ollama -ArgumentList 'serve' | Out-Null
    Start-Sleep -Seconds 4
    try { $tags = (Invoke-RestMethod http://127.0.0.1:11434/api/tags -TimeoutSec 10).models.name -join ' ' } catch { }
  }
  if (-not $tags) { Fail 'host Ollama is not answering on 127.0.0.1:11434 - start the Ollama app and re-run' }
  foreach ($m in 'nomic-embed-text', 'llama3.2:3b') {
    if ($tags -match [regex]::Escape($m)) { Pass "host Ollama has model $m" }
    else { Info "host Ollama model $m missing - pulling"; ollama pull $m | Out-Host; Fail "model $m was missing: re-run demo-up after the pull" }
  }
  $reach = kubectl exec deploy/api -n $ns -- python -c "import urllib.request;print(urllib.request.urlopen('http://host.minikube.internal:11434/api/tags',timeout=8).status)" 2>$null
  if ($reach -eq '200') { Pass 'api pod reaches the host Ollama (GPU) through host.minikube.internal:11434' } else { Fail 'api pod cannot reach host.minikube.internal:11434 - see docs/DEMO.md (GPU mode)' }
} else {
  $models = kubectl exec deploy/ollama -n $ns -- ollama list 2>$null | Out-String
  foreach ($m in 'nomic-embed-text', 'llama3.2:3b') {
    if ($models -match [regex]::Escape($m)) { Pass "Ollama has model $m" }
    else {
      Info "Ollama model $m missing - pulling (several minutes)"
      kubectl exec deploy/ollama -n $ns -- ollama pull $m | Out-Host
      $models = kubectl exec deploy/ollama -n $ns -- ollama list 2>$null | Out-String
      if ($models -match [regex]::Escape($m)) { Pass "Ollama has model $m" } else { Fail "Ollama model $m could not be pulled" }
    }
  }
}

# 5. port-forwards (UI :3000, API :8000, Ingress :8080)
function Start-Forward($svc, $local, $remote, $fwdNs = $ns) {
  $existing = Get-NetTCPConnection -LocalPort $local -State Listen -ErrorAction SilentlyContinue
  if ($existing) {
    $alive = $false
    try { Invoke-WebRequest -UseBasicParsing "http://localhost:$local/" -TimeoutSec 5 | Out-Null; $alive = $true } catch { if ($_.Exception.Response) { $alive = $true } }
    if ($alive) { Pass "port-forward on :$local already working"; return }
    $existing | ForEach-Object { Stop-Process -Id $_.OwningProcess -Force -ErrorAction SilentlyContinue }
  }
  Start-Process -WindowStyle Hidden -FilePath kubectl -ArgumentList "port-forward svc/$svc ${local}:${remote} -n $fwdNs" | Out-Null
  Start-Sleep -Seconds 3
  if (Get-NetTCPConnection -LocalPort $local -State Listen -ErrorAction SilentlyContinue) { Pass "port-forward svc/$svc -> http://localhost:$local" } else { Fail "port-forward svc/$svc failed" }
}
Start-Forward 'ui' 3000 80
Start-Forward 'api' 8000 8000
Start-Forward 'ingress-nginx-controller' 8080 80 'ingress-nginx'

# 5b. verify API readiness (Chroma count + Redis + embedding pin) and UI proxy
try {
  $rz = Invoke-RestMethod http://localhost:8000/readyz -TimeoutSec 10
  if ($rz.status -eq 'ready' -and [int]$rz.collection_count -gt 0) {
    Pass "API /readyz -> ready ($($rz.collection_count) chunks, $($rz.embed_model))"
  } else {
    Fail "API /readyz not ready: $($rz | ConvertTo-Json -Compress)"
  }
} catch {
  Fail "API /readyz check failed: $($_.Exception.Message)"
}

try {
  $uiRes = Invoke-WebRequest -UseBasicParsing http://localhost:3000/ -TimeoutSec 10
  $uiReady = Invoke-RestMethod http://localhost:3000/api/readyz -TimeoutSec 10
  if ($uiRes.StatusCode -eq 200 -and $uiReady.status -eq 'ready') {
    Pass 'Chat UI :3000 and /api/readyz proxy responding cleanly'
  } else {
    Fail "Chat UI proxy check failed (status=$($uiRes.StatusCode), api=$($uiReady.status))"
  }
} catch {
  Fail "Chat UI :3000 check failed: $($_.Exception.Message)"
}

# 6. pre-warm Ollama with one real question
Info 'pre-warming Ollama with one real question (first call loads the model into RAM: can take 30-90 s)'
$sw = [Diagnostics.Stopwatch]::StartNew()
try {
  $body = @{ question = 'What is the tuition fee per credit hour?'; follow_up = $true } | ConvertTo-Json
  $r = Invoke-RestMethod -Uri 'http://localhost:8000/chat' -Method Post -ContentType 'application/json' -Body $body -TimeoutSec 300
  $sw.Stop()
  Pass ("pre-warm answered in {0:N1} s (answered_from_context={1})" -f $sw.Elapsed.TotalSeconds, $r.answer.answered_from_context)
} catch { Fail "pre-warm question failed: $($_.Exception.Message)" }

# 6b. metrics-server needs ~1-2 minutes after a start before the HPA shows a percentage
Info 'waiting for the HPA to show a real CPU percentage (max 3 min)'
$hpaOk = $false
for ($i = 0; $i -lt 18; $i++) {
  $h = kubectl get hpa api -n $ns --no-headers 2>$null
  if ($h -and $h -notmatch '<unknown>') { $hpaOk = $true; break }
  Start-Sleep -Seconds 10
}
if ($hpaOk) { Pass "HPA reads a real value: $($h -replace '\s+',' ')" } else { Write-Host '[WARN] HPA still shows <unknown>; metrics-server is slow - re-check with: kubectl get hpa -n rahbar' -ForegroundColor Yellow }

# 7. summary
Write-Host ''
kubectl get pods,hpa -n $ns | Out-Host
Write-Host ''
Write-Host 'Chat UI      : http://localhost:3000' -ForegroundColor Yellow
Write-Host 'API Swagger  : http://localhost:8000/docs' -ForegroundColor Yellow
Write-Host 'Metrics      : http://localhost:8000/metrics' -ForegroundColor Yellow
Write-Host 'Ingress      : http://localhost:8080  (Host: rahbar.local)' -ForegroundColor Yellow

if ($fail -eq 0) {
  Write-Host 'RESULT: PASS - demo stack is up' -ForegroundColor Green
  if ($OpenBrowser) { Start-Process 'http://localhost:3000' }
  exit 0
} else {
  Write-Host "RESULT: FAIL ($fail problem(s))" -ForegroundColor Red
  exit 1
}
