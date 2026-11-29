# Retries creating the Always Free Ampere VM in Toronto until capacity frees up.
# Needs the OCI CLI set up (~/.oci/config). Runs on Windows or Linux (GitHub Actions).
# Stops on success, when the instance already exists, on any non-capacity error, or after -MaxMinutes.
param(
    [int]$IntervalSeconds = 120,          # wait between rounds
    [int]$MaxMinutes = 0,                 # 0 = keep trying forever
    [switch]$NoFallback,                  # only try 2 OCPU / 12 GB, never 1 / 6
    [string]$PublicKeyFile = (Join-Path $PSScriptRoot 'ssh-key-2026-11-20.pub')
)

$Name      = 'instance-20261129-1202'
$Shape     = 'VM.Standard.A1.Flex'
$SubnetName = 'subnet-20261119-2007'
$ImageLike = '*26.04-Minimal-aarch64-2026.11.05-0'
$BootGB    = 200
$Sizes     = @(@{ ocpus = 2; memoryInGBs = 12 })
if (-not $NoFallback) { $Sizes += @{ ocpus = 1; memoryInGBs = 6 } }
$deadline  = if ($MaxMinutes -gt 0) { (Get-Date).AddMinutes($MaxMinutes) } else { [datetime]::MaxValue }

# stdout (JSON) and stderr (warnings/errors) kept apart so warnings never break JSON parsing.
function Invoke-Oci {
    $errFile = New-TemporaryFile
    $out = & oci @args 2> $errFile | Out-String
    $ok = ($LASTEXITCODE -eq 0); $err = Get-Content $errFile -Raw; Remove-Item $errFile
    @{ ok = $ok; text = $out; err = "$err" }
}
function Get-OciData { $r = Invoke-Oci @args; if (-not $r.ok) { throw $r.err }; if ($r.text.Trim()) { ($r.text | ConvertFrom-Json).data } }
function Get-Live($items) { @($items | Where-Object { $_.'lifecycle-state' -notin 'TERMINATED', 'TERMINATING' }) }

if ($env:APPDATA) { $env:PATH += ";$env:APPDATA\Python\Python312\Scripts" }   # Windows: where pip --user put oci.exe
if (-not (Get-Command oci -ErrorAction SilentlyContinue)) { throw 'OCI CLI not found. Install it and run: oci setup config' }
if (-not (Test-Path $PublicKeyFile)) { throw "Public key not found: $PublicKeyFile" }

# Look up everything by name so no OCIDs are hardcoded. Root compartment = tenancy.
$tenancy = (Select-String -Path (Join-Path $HOME '.oci/config') -Pattern '^\s*tenancy\s*=\s*(\S+)' | Select-Object -First 1).Matches.Groups[1].Value
$ad      = (Get-OciData iam availability-domain list --compartment-id $tenancy | Where-Object name -like '*AD-1').name
$subnet  = (Get-OciData network subnet list --compartment-id $tenancy --display-name $SubnetName --all).id
$image   = (Get-OciData compute image list --compartment-id $tenancy --operating-system 'Canonical Ubuntu' --shape $Shape --all |
            Where-Object 'display-name' -like $ImageLike | Select-Object -First 1).id
if (-not ($tenancy -and $ad -and $subnet -and $image)) { throw "Lookup failed: tenancy=$tenancy ad=$ad subnet=$subnet image=$image" }
Write-Host "AD=$ad`nSubnet=$subnet`nImage=$image"

# Settings files for the launch (JSON is easier via file:// than PowerShell quoting).
$tmp = Join-Path ([IO.Path]::GetTempPath()) 'oci-create-vm'; New-Item -ItemType Directory -Force $tmp | Out-Null
$agentFile = Join-Path $tmp 'agent.json'
$shapeFile = Join-Path $tmp 'shape.json'
'{"isMonitoringDisabled": true, "isManagementDisabled": true, "areAllPluginsDisabled": true}' | Set-Content $agentFile

for ($round = 1; (Get-Date) -lt $deadline; $round++) {
    # Guards: never create a duplicate, never go past the 200 GB Always Free storage.
    if (Get-Live (Get-OciData compute instance list --compartment-id $tenancy --display-name $Name --all)) {
        Write-Host "An instance named $Name already exists. Stopping."; exit 0
    }
    $usedGB = ((Get-Live (Get-OciData bv boot-volume list --compartment-id $tenancy --availability-domain $ad)) +
               (Get-Live (Get-OciData bv volume list --compartment-id $tenancy --all)) | Measure-Object 'size-in-gbs' -Sum).Sum
    if ($usedGB + $BootGB -gt 200) { Write-Host "Volumes already use $usedGB GB; another $BootGB GB would leave Always Free. Stopping."; exit 1 }

    foreach ($s in $Sizes) {
        ($s | ConvertTo-Json -Compress) | Set-Content $shapeFile
        Write-Host ("[{0:HH:mm:ss}] Round {1}: trying {2} OCPU / {3} GB..." -f (Get-Date), $round, $s.ocpus, $s.memoryInGBs)
        $r = Invoke-Oci compute instance launch --compartment-id $tenancy --availability-domain $ad `
            --display-name $Name --shape $Shape --shape-config "file://$shapeFile" `
            --image-id $image --subnet-id $subnet --assign-public-ip true `
            --boot-volume-size-in-gbs $BootGB --ssh-authorized-keys-file $PublicKeyFile `
            --agent-config "file://$agentFile" --wait-for-state RUNNING --max-wait-seconds 900

        if ($r.ok) {
            $id = (($r.text | ConvertFrom-Json).data).id
            $ip = (Get-OciData compute instance list-vnics --instance-id $id)[0].'public-ip'
            $msg = "CREATED: $Name ($($s.ocpus) OCPU / $($s.memoryInGBs) GB, $BootGB GB boot). Public IP: $ip"
            Write-Host "`n$msg`nssh -i <your ssh-key-2026-11-20 (1).key> ubuntu@$ip"
            if ($env:GITHUB_OUTPUT) { "created=true`nip=$ip`nsize=$($s.ocpus) OCPU / $($s.memoryInGBs) GB" | Add-Content $env:GITHUB_OUTPUT }
            if ($env:GITHUB_STEP_SUMMARY) { "### $msg" | Add-Content $env:GITHUB_STEP_SUMMARY }
            if ($env:APPDATA) { [console]::beep(880, 600) }
            exit 0
        }
        if ($r.err -match 'capacity') { Write-Host '  Out of capacity.'; continue }
        if ($r.err -match 'TooManyRequests|"status": 429') { Write-Host '  Rate limited; backing off.'; Start-Sleep 300; break }
        Write-Host "  Unexpected error, stopping:`n$($r.err)"; exit 1
    }
    Start-Sleep $IntervalSeconds
}
Write-Host "Time limit reached without capacity. Will try again next run."
exit 0   # explicit: otherwise the last failed oci call's exit code leaks out and marks the run failed
