<#
CaTch full system test (end-to-end), PowerShell 5.1.

Runs every check against the real services on this machine, for ONE account and ONE bracelet
(plus an optional second account for the relative flow, -RelativeEmail):
the Spring REST API, STOMP realtime, Mosquitto (a simulated bracelet over MQTT), the AI fall detection
server, the background jobs (AI analysis, notifications, online/offline), PostgreSQL (read-only checks)
and, with -Adb, the mobile app on an Android emulator.

Safety
  - Only your account and your bracelet are used. No users, bracelets or pairings are created.
    With a second account (-RelativeEmail) the run invites it three times (cancel, decline, accept) and it stops
    watching at the end; the link row, its role and its refresh token are written back by the restore.
    That account gets three invitation e-mails and the fall alert of the run (they cannot be taken back).
  - Every database check runs in a READ ONLY transaction.
  - What the run changes is written back at the end in ONE transaction (section "Restore database"):
    the measurements, statistics buckets, AI analyses and notifications of the run, the test push token,
    your password hash, your refresh token (so the app stays logged in) and your verification codes.
    The restore also runs after an error or Ctrl+C. Without a database the changing steps are skipped.
  - E-mails and push notifications that were sent (reset code, fall alert) cannot be taken back.
  - Secrets (password, tokens, hashes, database password) are masked in every log line.
  - With -Adb the emulator animations are switched off during the run and switched back at the end.

Sections: Settings, Services, Without an account, Account, Account recovery, Devices, Statistics,
AI analyses, Pairing claim and factory, Relatives, Relative flow, Notifications, Realtime, Simulation run,
Background results, Relative flow after the run, After the run, UI, Relative cleanup, Restore database, Summary.

Exit code = number of FAIL results. Example commands are at the end of the file.
#>
[CmdletBinding()]
param(
    # Account e-mail; skips the question
    [string]$Email,
    # Second verified account for the relative flow (invite, cancel, decline, accept, live data, fall alert, stop watching)
    [string]$RelativeEmail,
    # Bracelet ID from GET /devices/my; skips the menu
    [string]$DeviceId,
    # auto: Docker container first, then a local psql; none: no database (the changing steps are skipped)
    [ValidateSet("auto", "docker", "local", "none")]
    [string]$DbMode,
    [string]$DbContainer,
    [string]$ApiUrl,
    [string]$AiUrl,
    [string]$MqttHost,
    [int]$MqttPort = 0,
    # Simulated readings per second and seconds per phase (Rate x PhaseSeconds must be at least 113)
    [double]$Rate = 0,
    [int]$PhaseSeconds = 0,
    # UI checks on an Android emulator that has the app installed and logged in with the same account
    [switch]$Adb,
    # Never ask: the password comes from $env:CATCH_TEST_PASSWORD (this session only), the reset code is skipped
    [switch]$NoPrompt,
    # Only the API and realtime checks, no bracelet simulation
    [switch]$SkipSimulation,
    # Also print request and response bodies, STOMP frames and SQL (secrets masked)
    [switch]$DebugLog,
    # Empty = the default next to this script: client/.env, server/.env, ai/data/raw/hifd_filtered.csv
    [string]$EnvFile = "",
    [string]$ServerEnvFile = "",
    [string]$DatasetFile = "",
    [string]$ScreenshotDir = ""
)

# $PSScriptRoot can be empty inside param() defaults in Windows PowerShell 5.1, so the paths are set here
$ScriptDir = $PSScriptRoot
if (-not $ScriptDir) { $ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Definition }
if (-not $EnvFile) { $EnvFile = Join-Path $ScriptDir "..\.env" }
if (-not $ServerEnvFile) { $ServerEnvFile = Join-Path $ScriptDir "..\..\server\.env" }
if (-not $DatasetFile) { $DatasetFile = Join-Path $ScriptDir "..\..\ai\data\raw\hifd_filtered.csv" }
if (-not $ScreenshotDir) { $ScreenshotDir = Join-Path $env:TEMP "catch-test-screens" }

$ErrorActionPreference = "Continue"
$Inv = [System.Globalization.CultureInfo]::InvariantCulture
Add-Type -AssemblyName System.Net.Http
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

# ---------------------------------------------------------------------------
# Constants from the server code and configuration (server/src/main/resources/application.properties)
# ---------------------------------------------------------------------------
$AppPackage = "com.catchapp.app"
$Activities = @("still", "walking", "stairs", "sit_stand_transition", "lie_getup_transition", "tying_shoe", "sensor_hit", "fall")
# client/src/utils/postureFromAnalysis.js + PostureFigure POSTURE_LABELS
$PostureLabels = @{ walking = "Walking"; stairs = "Walking"; still = "Sitting"; sit_stand_transition = "Sitting"; tying_shoe = "Sitting"; lie_getup_transition = "Lying down"; fall = "Possible fall"; sensor_hit = "Sitting" }
$NotifyThreshold = 0.75       # app.notification.fall-probability-threshold
$CooldownSeconds = 60         # app.notification.cooldown-seconds
$OnlineThresholdMs = 10000    # app.device.online-threshold-seconds
$TrackerIntervalMs = 2000     # DeviceOnlineTracker.CHECK_INTERVAL_MS
$RetentionCount = 120         # app.device.measurements-retention-count
$AiWindow = 75                # app.ai.window-size
$AiMinNew = 38                # app.ai.min-new-measurements
$BucketMs = 10000             # app.device.statistics-bucket-seconds

# ---------------------------------------------------------------------------
# State
# ---------------------------------------------------------------------------
$script:Results = New-Object System.Collections.ArrayList
$script:CheckNo = 0
$script:Section = ""
$script:Secrets = New-Object System.Collections.ArrayList
$script:Cfg = @{}
$script:SettingRows = New-Object System.Collections.ArrayList
$script:ClientEnv = @{}
$script:ServerEnv = @{}
$script:DbState = @{ Ready = $false; Kind = ""; Exe = ""; Container = ""; Info = "" }
$script:State = @{
    AccessToken = ""; RefreshToken = ""; Email = ""; Password = ""; UserId = 0; Username = ""; Role = ""
    DeviceId = ""; DeviceDbId = 0; DeviceTopic = ""; UserTopic = ""
    AccountSnapshot = $null; DeviceSnapshot = $null; PushToken = ""
    AiOk = $false; MqttOk = $false; PubOk = $false; UiReady = $false
    UnreadBefore = 0; NotificationMaxBefore = 0; AcceptedRelatives = 0
    ForeignDeviceId = ""; ForeignUserId = 0; Sim = $null
}
# Second account for the relative flow
$script:Rel = @{
    Email = ""; Password = ""; AccessToken = ""; RefreshToken = ""; UserId = 0; Username = ""; RoleBefore = ""
    Snapshot = $null; Active = $false; Linked = $false; CleanedUp = $false; PendingStomp = $null; LiveStomp = $null
}
$script:Ev = @{
    Measurements = New-Object System.Collections.ArrayList
    Analyses = New-Object System.Collections.ArrayList
    Statuses = New-Object System.Collections.ArrayList
    Notifications = New-Object System.Collections.ArrayList
    Other = New-Object System.Collections.ArrayList
}
$script:OpenStomps = New-Object System.Collections.ArrayList
$script:MainStomp = $null
$script:Publisher = $null
$script:Prober = $null
$script:AiCache = @{}
$script:Screens = New-Object System.Collections.ArrayList
$script:AdbSerial = ""
$script:UiScales = $null
$script:UiScreen = $null
$script:UiLastError = ""
$script:RestoreDone = $false
$script:Interrupted = $true
$script:FailCount = 0
$script:RunWatch = [Diagnostics.Stopwatch]::StartNew()
$script:Http = New-Object System.Net.Http.HttpClient
$script:Http.Timeout = [TimeSpan]::FromMinutes(5)

# ===========================================================================
# Logging
# ===========================================================================
$ResultColors = @{ PASS = "Green"; FAIL = "Red"; SKIP = "Yellow"; INFO = "Cyan" }

function Shorten($Text, [int]$Max) {
    if ($null -eq $Text) { return "" }
    $t = ([string]$Text) -replace "\s+", " "
    if ($t.Length -le $Max) { return $t }
    return $t.Substring(0, $Max - 3) + "..."
}

function Hide-Secrets($Text) {
    if ($null -eq $Text) { return "" }
    $t = [string]$Text
    foreach ($s in $script:Secrets) {
        if ($s -and $s.Length -ge 4) { $t = $t.Replace($s, "***") }
    }
    $t = [regex]::Replace($t, '("(?:accessToken|refreshToken|password|newPassword|confirmPassword|token|claimSecret|pairingToken|code|claim_secret_hash|pairing_token_hash)"\s*:\s*")[^"]*', '$1***')
    $t = [regex]::Replace($t, 'eyJ[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]*', 'eyJ***')
    $t = [regex]::Replace($t, '(Bearer )[^\s"]+', '$1***')
    $t = [regex]::Replace($t, '(PGPASSWORD=)\S+', '$1***')
    $t = [regex]::Replace($t, '\$2[aby]\$\d\d\$[./A-Za-z0-9]{53}', '***')
    return $t
}

function Add-Secret($Value) {
    if ($Value -and ([string]$Value).Length -ge 4) { [void]$script:Secrets.Add([string]$Value) }
}

function Write-Section([string]$Title) {
    $script:Section = $Title
    Write-Host ""
    Write-Host (("==== " + $Title + " ").PadRight(110, "=")) -ForegroundColor White
}

function Write-Sub([string]$Title) {
    Write-Host ""
    Write-Host ("---- " + $Title) -ForegroundColor DarkCyan
}

function Write-Detail($Text) {
    Write-Host ("      " + (Hide-Secrets $Text)) -ForegroundColor DarkGray
}

function Write-Note($Text, [string]$Color = "Gray") {
    Write-Host ("      " + (Hide-Secrets $Text)) -ForegroundColor $Color
}

function Add-Result {
    param([string]$Result, [string]$Name, [string]$Request = "", [string]$Expected = "", [string]$Actual = "",
          [long]$Ms = -1, [string]$Detail = "", [string]$Group = "")
    if (-not $Group) { $Group = $script:Section }
    $script:CheckNo++
    $time = ""
    if ($Ms -ge 0) { $time = "$Ms ms" }
    Write-Host ("[{0:D3}] " -f $script:CheckNo) -NoNewline -ForegroundColor Gray
    Write-Host ($Result.PadRight(5)) -NoNewline -ForegroundColor $ResultColors[$Result]
    Write-Host (" " + (Shorten $Name 84).PadRight(84) + " " + $time.PadLeft(8)) -ForegroundColor Gray
    $line = Hide-Secrets $Request
    if ($Expected -or $Actual) { $line = ($line + "   expected: " + $Expected + "   got: " + $Actual).Trim() }
    if ($line) { Write-Detail $line }
    if ($Detail) { Write-Detail $Detail }
    [void]$script:Results.Add([pscustomobject]@{
        No = $script:CheckNo; Result = $Result; Name = $Name; Group = $Group
        Detail = (Hide-Secrets (($Detail + " " + $Actual).Trim()))
    })
}

function Ok([string]$Detail = "") { return @{ Pass = $true; Detail = $Detail } }
function Bad([string]$Detail) { return @{ Pass = $false; Detail = $Detail } }

function Test-Condition {
    param([string]$Name, [bool]$Condition, [string]$Request = "", [string]$Expected = "", [string]$Actual = "",
          [string]$Detail = "", [string]$Group = "", [long]$Ms = -1, [switch]$InfoOnFail)
    $result = "PASS"
    if (-not $Condition) { if ($InfoOnFail) { $result = "INFO" } else { $result = "FAIL" } }
    Add-Result $result $Name -Request $Request -Expected $Expected -Actual $Actual -Detail $Detail -Group $Group -Ms $Ms
    return $Condition
}

function Skip-Check([string]$Name, [string]$Reason, [string]$Group = "") {
    Add-Result "SKIP" $Name -Detail $Reason -Group $Group
}

function Stop-Run([string]$Reason) { throw ("STOPRUN: " + $Reason) }

# ===========================================================================
# Small helpers
# ===========================================================================
function Get-Prop($Object, [string]$Name) {
    if ($null -eq $Object) { return $null }
    if ($Object -is [hashtable]) { return $Object[$Name] }
    $p = $Object.PSObject.Properties[$Name]
    if ($p) { return $p.Value }
    return $null
}

function Has-Prop($Object, [string]$Name) {
    if ($null -eq $Object) { return $false }
    if ($Object -is [hashtable]) { return $Object.ContainsKey($Name) }
    return [bool]$Object.PSObject.Properties[$Name]
}

function Get-Items($Page) {
    $content = Get-Prop $Page "content"
    # Emits the items one by one: wrap the call in @() to get an array
    if ($null -eq $content) { return }
    foreach ($item in $content) { $item }
}

function ConvertTo-EpochMs($Value) {
    if ($null -eq $Value -or "$Value" -eq "") { return $null }
    if ($Value -is [string]) {
        $text = [regex]::Replace($Value, '(\.\d{7})\d+', '$1')
        $dto = [DateTimeOffset]::MinValue
        if ([DateTimeOffset]::TryParse($text, $Inv, [Globalization.DateTimeStyles]::AssumeUniversal, [ref]$dto)) { return $dto.ToUnixTimeMilliseconds() }
        return $null
    }
    return [long][Math]::Round([double]$Value * 1000)
}

# Absolute difference of two ISO instants in whole microseconds ($null when one is not a date)
function Get-InstantDiffMicros($A, $B) {
    $values = @()
    foreach ($v in @($A, $B)) {
        $text = [regex]::Replace([string]$v, '(\.\d{7})\d+', '$1')
        $dto = [DateTimeOffset]::MinValue
        if (-not [DateTimeOffset]::TryParse($text, $Inv, [Globalization.DateTimeStyles]::AssumeUniversal, [ref]$dto)) { return $null }
        $values += $dto.UtcTicks
    }
    return [long][Math]::Round([Math]::Abs($values[0] - $values[1]) / 10.0)
}

function Get-NowMs { return [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds() }
function Round-Js([double]$X) { return [long][Math]::Floor($X + 0.5) }
function Format-Inv([double]$X, [string]$Format) { return $X.ToString($Format, $Inv) }

function New-RandomText([int]$Length = 8) {
    $chars = "abcdefghijklmnopqrstuvwxyz0123456789"
    $sb = New-Object System.Text.StringBuilder
    for ($i = 0; $i -lt $Length; $i++) { [void]$sb.Append($chars[(Get-Random -Maximum $chars.Length)]) }
    return $sb.ToString()
}

function Sql-Text([string]$Value) { return "'" + $Value.Replace("'", "''") + "'" }

function Find-Exe([string]$Name, [string[]]$Candidates) {
    $cmd = Get-Command $Name -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($cmd) { return $cmd.Source }
    foreach ($c in $Candidates) {
        $hit = @(Get-ChildItem -Path $c -ErrorAction SilentlyContinue | Sort-Object FullName -Descending)
        if ($hit.Count) { return $hit[0].FullName }
    }
    return ""
}

# ===========================================================================
# External processes (every call has a timeout)
# ===========================================================================
function Join-Arguments([string[]]$ArgList) {
    $parts = foreach ($a in $ArgList) {
        if ($a -eq "") { '""' }
        elseif ($a -match '[\s"]') { '"' + $a.Replace('"', '\"') + '"' }
        else { $a }
    }
    return ($parts -join " ")
}

function Invoke-Native {
    param([string]$File, [string[]]$ArgList, $StdIn = $null, [int]$TimeoutMs = 15000, [hashtable]$Environment = @{})
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $File
    $psi.Arguments = Join-Arguments $ArgList
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardInput = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = [Text.Encoding]::UTF8
    $psi.StandardErrorEncoding = [Text.Encoding]::UTF8
    foreach ($k in $Environment.Keys) { $psi.EnvironmentVariables[$k] = [string]$Environment[$k] }
    $proc = New-Object System.Diagnostics.Process
    $proc.StartInfo = $psi
    try { [void]$proc.Start() } catch {
        return [pscustomobject]@{ ExitCode = -1; Out = ""; Err = $_.Exception.Message; TimedOut = $false }
    }
    $outTask = $proc.StandardOutput.ReadToEndAsync()
    $errTask = $proc.StandardError.ReadToEndAsync()
    try {
        if ($null -ne $StdIn) {
            $bytes = [Text.Encoding]::UTF8.GetBytes([string]$StdIn)
            $proc.StandardInput.BaseStream.Write($bytes, 0, $bytes.Length)
            $proc.StandardInput.BaseStream.Flush()
        }
        $proc.StandardInput.Close()
    } catch { }
    $timedOut = -not $proc.WaitForExit($TimeoutMs)
    if ($timedOut) { try { $proc.Kill() } catch { } }
    [void]$proc.WaitForExit(3000)
    $out = ""; $err = ""
    if ($outTask.Wait(2000)) { $out = $outTask.Result }
    if ($errTask.Wait(2000)) { $err = $errTask.Result }
    $code = -1
    if (-not $timedOut) { $code = $proc.ExitCode }
    $proc.Dispose()
    return [pscustomobject]@{ ExitCode = $code; Out = $out; Err = $err; TimedOut = $timedOut }
}

function Test-Tcp([string]$HostName, [int]$Port, [int]$TimeoutMs = 3000) {
    $client = New-Object System.Net.Sockets.TcpClient
    try {
        $task = $client.ConnectAsync($HostName, $Port)
        if (-not $task.Wait($TimeoutMs)) { return "timeout after $TimeoutMs ms" }
        if ($client.Connected) { return "" }
        return "not connected"
    } catch {
        $e = $_.Exception
        while ($e.InnerException) { $e = $e.InnerException }
        return $e.Message
    } finally { $client.Close() }
}

# ===========================================================================
# HTTP
# ===========================================================================
function Invoke-Http {
    param([string]$Method = "GET", [string]$Url, $Text = $null, [string]$ContentType = "application/json",
          [string]$Token = "", [int]$TimeoutMs = 15000)
    $req = New-Object System.Net.Http.HttpRequestMessage -ArgumentList (New-Object System.Net.Http.HttpMethod -ArgumentList $Method), $Url
    [void]$req.Headers.TryAddWithoutValidation("Accept", "application/json")
    if ($Token) { [void]$req.Headers.TryAddWithoutValidation("Authorization", "Bearer " + $Token) }
    if ($null -ne $Text) {
        $req.Content = New-Object System.Net.Http.StringContent -ArgumentList ([string]$Text), ([Text.Encoding]::UTF8), $ContentType
    }
    $cts = New-Object System.Threading.CancellationTokenSource -ArgumentList $TimeoutMs
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $status = 0; $body = ""; $err = ""; $location = ""
    try {
        $resp = $script:Http.SendAsync($req, $cts.Token).GetAwaiter().GetResult()
        $status = [int]$resp.StatusCode
        $body = $resp.Content.ReadAsStringAsync().GetAwaiter().GetResult()
        if ($resp.Headers.Location) { $location = $resp.Headers.Location.ToString() }
        $resp.Dispose()
    } catch {
        $e = $_.Exception
        while ($e.InnerException) { $e = $e.InnerException }
        $err = $e.Message
        if ($cts.IsCancellationRequested) { $err = "timeout after $TimeoutMs ms" }
    } finally {
        $sw.Stop()
        $req.Dispose()
        $cts.Dispose()
    }
    $data = $null
    $trimmed = ([string]$body).TrimStart()
    if ($trimmed.StartsWith("{") -or $trimmed.StartsWith("[")) {
        try { $data = ConvertFrom-Json -InputObject $body } catch { $data = $null }
    }
    $message = $null
    if ($data -and -not ($data -is [array])) { $message = Get-Prop $data "message" }
    return [pscustomobject]@{ Status = $status; Ms = $sw.ElapsedMilliseconds; Text = $body; Data = $data; Message = $message; Error = $err; Location = $location }
}

function Invoke-Api {
    param([string]$Method = "GET", [string]$Path, $Body = $null, $RawBody = $null,
          [string]$ContentType = "application/json", [string]$Token = "", [int]$TimeoutMs = 15000)
    $text = $null
    if ($null -ne $Body) { $text = ConvertTo-Json -InputObject $Body -Compress -Depth 10 }
    elseif ($null -ne $RawBody) { $text = [string]$RawBody }
    if ($DebugLog) { Write-Detail ("> " + $Method + " " + $Path + " " + (Shorten $text 400)) }
    $r = Invoke-Http -Method $Method -Url ($script:Cfg.ApiUrl + $Path) -Text $text -ContentType $ContentType -Token $Token -TimeoutMs $TimeoutMs
    if ($DebugLog) { Write-Detail ("< " + $r.Status + " " + (Shorten $r.Text 600)) }
    return $r
}

function Describe-Response($R) {
    if ($R.Status -eq 0) { return "no response (" + $R.Error + ")" }
    $d = $R.Data
    if ($d -and -not ($d -is [array])) {
        if ((Has-Prop $d "message") -and (Has-Prop $d "timestamp") -and (Has-Prop $d "path")) {
            $s = "" + $R.Status + " `"" + $d.message + "`""
            $fe = Get-Prop $d "fieldErrors"
            if ($fe) { $s += " fieldErrors: " + (($fe.PSObject.Properties | ForEach-Object { $_.Name }) -join ",") }
            return $s
        }
        if ((Has-Prop $d "content") -and (Has-Prop $d "totalElements")) {
            return "" + $R.Status + " page: " + @(Get-Items $d).Count + " item(s), " + $d.totalElements + " total"
        }
    }
    if ($R.Text) { return "" + $R.Status + " " + (Shorten (Hide-Secrets $R.Text) 90) }
    return "" + $R.Status + " (empty body)"
}

# One HTTP check: status, error message and an optional content validation.
# KnownStatus: the status the current server returns for a known bug (logged as INFO, not as PASS).
function Test-Api {
    param([string]$Name, [string]$Method = "GET", [string]$Path, $Body = $null, $RawBody = $null,
          [string]$ContentType = "application/json", [string]$Token = "(session)", [int]$Expect = 200,
          [string]$Message = "", [scriptblock]$Validate = $null, [int]$KnownStatus = 0, [string]$KnownNote = "",
          [string]$Group = "")
    if ($Token -eq "(session)") { $Token = $script:State.AccessToken }
    $r = Invoke-Api -Method $Method -Path $Path -Body $Body -RawBody $RawBody -ContentType $ContentType -Token $Token
    $expectedText = "" + $Expect
    if ($Message) { $expectedText += " `"" + $Message + "`"" }
    $actualText = Describe-Response $r
    $result = "PASS"; $detailText = ""
    if ($r.Status -eq 0) { $result = "FAIL"; $detailText = "no response: " + $r.Error }
    elseif ($KnownStatus -and $r.Status -eq $KnownStatus) { $result = "INFO"; $detailText = "known server behaviour: " + $KnownNote }
    elseif ($r.Status -ne $Expect) { $result = "FAIL" }
    elseif ($Message -and $r.Message -ne $Message) { $result = "FAIL"; $detailText = "the message differs" }
    elseif ($Validate) {
        $check = $null
        try { $check = & $Validate $r } catch { $check = Bad ("validation error: " + $_.Exception.Message) }
        if (-not $check -or -not $check.Pass) { $result = "FAIL" }
        if ($check) { $detailText = $check.Detail }
    }
    Add-Result $result $Name -Request ($Method + " " + $Path) -Expected $expectedText -Actual $actualText -Ms $r.Ms -Detail $detailText -Group $Group
    $r | Add-Member -NotePropertyName Passed -NotePropertyValue ($result -eq "PASS") -Force
    return $r
}

function Test-ErrorShape($R, [int]$Status, [string]$ErrorText, [string]$Path) {
    $d = $R.Data
    if ($null -eq $d) { return Bad "the body is not JSON" }
    $missing = @()
    foreach ($f in @("status", "error", "message", "timestamp", "path")) { if (-not (Has-Prop $d $f)) { $missing += $f } }
    if ($missing.Count) { return Bad ("missing fields: " + ($missing -join ", ")) }
    if ($d.status -ne $Status) { return Bad ("status field " + $d.status) }
    if ($ErrorText -and $d.error -ne $ErrorText) { return Bad ("error field '" + $d.error + "'") }
    if ($Path -and $d.path -ne $Path) { return Bad ("path field '" + $d.path + "'") }
    return Ok "error body has status, error, message, timestamp and path"
}

function Test-FieldErrors($R, [string[]]$Fields) {
    $fe = Get-Prop $R.Data "fieldErrors"
    if ($null -eq $fe) { return Bad "no fieldErrors" }
    $missing = @($Fields | Where-Object { -not (Has-Prop $fe $_) })
    if ($missing.Count) { return Bad ("fieldErrors misses: " + ($missing -join ", ")) }
    $pairs = @($fe.PSObject.Properties | ForEach-Object { $_.Name + "='" + $_.Value + "'" })
    return Ok ("fieldErrors: " + ($pairs -join ", "))
}

function Test-Page($R, [int]$Size) {
    $d = $R.Data
    foreach ($f in @("content", "totalElements", "totalPages", "size", "number")) {
        if (-not (Has-Prop $d $f)) { return Bad ("page field '" + $f + "' is missing") }
    }
    if ($Size -gt 0 -and $d.size -ne $Size) { return Bad ("page size " + $d.size + ", expected " + $Size) }
    if (@(Get-Items $d).Count -gt $d.size) { return Bad "more items than the page size" }
    return Ok ("" + @(Get-Items $d).Count + " item(s) of " + $d.totalElements + ", size " + $d.size + ", page " + $d.number)
}

# ===========================================================================
# Env files and settings
# ===========================================================================
function Read-EnvFile([string]$Path) {
    $map = @{}
    if (-not (Test-Path -LiteralPath $Path)) { return $map }
    foreach ($raw in [IO.File]::ReadAllLines($Path)) {
        $line = $raw.Trim()
        if (-not $line -or $line.StartsWith("#")) { continue }
        $eq = $line.IndexOf("=")
        if ($eq -lt 1) { continue }
        $key = $line.Substring(0, $eq).Trim()
        $value = $line.Substring($eq + 1).Trim()
        if (($value.StartsWith('"') -or $value.StartsWith("'")) -and $value.IndexOf($value[0], 1) -gt 0) {
            $value = $value.Substring(1, $value.IndexOf($value[0], 1) - 1)
        } else {
            $hash = $value.IndexOf(" #")
            if ($hash -ge 0) { $value = $value.Substring(0, $hash).Trim() }
            if ($value.StartsWith("#")) { $value = "" }
        }
        $map[$key] = $value
    }
    return $map
}

function Set-Setting {
    param([string]$Name, $ParamValue = $null, [string]$ClientKey = "", [string]$ServerKey = "",
          [scriptblock]$FromServer = $null, $Default = $null, [string]$DefaultSource = "default", [switch]$Secret)
    $value = $null; $source = ""
    if ($null -ne $ParamValue -and "$ParamValue" -ne "" -and "$ParamValue" -ne "0") { $value = $ParamValue; $source = "parameter" }
    elseif ($ClientKey -and $script:ClientEnv[$ClientKey]) { $value = $script:ClientEnv[$ClientKey]; $source = "client/.env " + $ClientKey }
    elseif ($ServerKey -and $script:ServerEnv[$ServerKey]) {
        $value = $script:ServerEnv[$ServerKey]
        if ($FromServer) { $value = & $FromServer $value }
        if ($null -ne $value -and "$value" -ne "") { $source = "server/.env " + $ServerKey } else { $value = $null }
    }
    if ($null -eq $value -or "$value" -eq "") {
        $value = $Default
        $source = $DefaultSource
        if ($null -eq $Default -or "$Default" -eq "") { $source = "(not set)" }
    }
    $script:Cfg[$Name] = $value
    if ($Secret) { Add-Secret $value }
    $shown = "" + $value
    if ($Secret -and $value) { $shown = "(set)" }
    [void]$script:SettingRows.Add([pscustomobject]@{ Name = $Name; Value = $shown; Source = $source })
}

function Get-DatasourcePart([string]$Url, [int]$Part) {
    $m = [regex]::Match($Url, 'jdbc:postgresql://([^:/?]+)(?::(\d+))?/([^?]+)')
    if (-not $m.Success) { return $null }
    if ($Part -eq 2 -and -not $m.Groups[2].Value) { return "5432" }
    return $m.Groups[$Part].Value
}

function Get-MqttPart([string]$Url, [int]$Part) {
    $m = [regex]::Match($Url, '^(?:tcp|mqtt)://([^:/]+)(?::(\d+))?')
    if (-not $m.Success) { return $null }
    if ($Part -eq 2 -and -not $m.Groups[2].Value) { return "1883" }
    return $m.Groups[$Part].Value
}

function Invoke-SettingsSection {
    Write-Section "Settings"
    $script:ClientEnv = Read-EnvFile $EnvFile
    $script:ServerEnv = Read-EnvFile $ServerEnvFile
    foreach ($pair in @(@("client", $EnvFile, $script:ClientEnv), @("server", $ServerEnvFile, $script:ServerEnv))) {
        $full = [IO.Path]::GetFullPath($pair[1])
        $state = "not found"
        if (Test-Path -LiteralPath $full) { $state = "" + $pair[2].Count + " key(s)" }
        Write-Note ($pair[0] + " env  " + $full + "  (" + $state + ")")
    }

    Set-Setting "ApiUrl" $ApiUrl -ClientKey "EXPO_PUBLIC_API_URL" -ServerKey "SPRING_PORT" -FromServer { param($v) "http://127.0.0.1:" + $v }
    Set-Setting "AiUrl" $AiUrl -ClientKey "CATCH_TEST_AI_URL" -ServerKey "AI_BASE_URL" -Default "http://127.0.0.1:8000" -DefaultSource "default (app.ai.base-url)"
    Set-Setting "MqttHost" $MqttHost -ClientKey "CATCH_TEST_MQTT_HOST" -ServerKey "MQTT_BROKER_URL" -FromServer { param($v) Get-MqttPart $v 1 } -Default "127.0.0.1"
    Set-Setting "MqttPort" $MqttPort -ClientKey "CATCH_TEST_MQTT_PORT" -ServerKey "MQTT_BROKER_URL" -FromServer { param($v) Get-MqttPart $v 2 } -Default "1883"
    Set-Setting "MosquittoPub" $null -ClientKey "CATCH_TEST_MOSQUITTO_PUB" -Default (Find-Exe "mosquitto_pub.exe" @("C:\Program Files\mosquitto\mosquitto_pub.exe", "C:\Program Files (x86)\mosquitto\mosquitto_pub.exe")) -DefaultSource "PATH / default folder"
    Set-Setting "DbMode" $DbMode -ClientKey "CATCH_TEST_DB_MODE" -Default "auto"
    Set-Setting "DbContainer" $DbContainer -ClientKey "CATCH_TEST_DB_CONTAINER" -Default "" -DefaultSource "auto-detect"
    Set-Setting "DbHost" $null -ClientKey "CATCH_TEST_DB_HOST" -ServerKey "SPRING_DATASOURCE_URL" -FromServer { param($v) Get-DatasourcePart $v 1 } -Default "127.0.0.1"
    Set-Setting "DbPort" $null -ClientKey "CATCH_TEST_DB_PORT" -ServerKey "SPRING_DATASOURCE_URL" -FromServer { param($v) Get-DatasourcePart $v 2 } -Default "5432"
    Set-Setting "DbName" $null -ClientKey "CATCH_TEST_DB_NAME" -ServerKey "SPRING_DATASOURCE_URL" -FromServer { param($v) Get-DatasourcePart $v 3 }
    Set-Setting "DbUser" $null -ClientKey "CATCH_TEST_DB_USER" -ServerKey "SPRING_DATASOURCE_USERNAME"
    Set-Setting "DbPassword" $null -ClientKey "CATCH_TEST_DB_PASSWORD" -ServerKey "SPRING_DATASOURCE_PASSWORD" -Secret
    Set-Setting "Psql" $null -ClientKey "CATCH_TEST_PSQL" -Default (Find-Exe "psql.exe" @("C:\Program Files\PostgreSQL\*\bin\psql.exe")) -DefaultSource "PATH / default folder"
    Set-Setting "AdbExe" $null -ClientKey "CATCH_TEST_ADB" -Default (Find-Exe "adb.exe" @((Join-Path $env:LOCALAPPDATA "Android\Sdk\platform-tools\adb.exe"))) -DefaultSource "PATH / Android SDK"
    Set-Setting "Rate" $Rate -ClientKey "CATCH_TEST_RATE" -Default 10
    Set-Setting "PhaseSeconds" $PhaseSeconds -ClientKey "CATCH_TEST_PHASE_SECONDS" -Default 15

    $script:Cfg.ApiUrl = ([string]$script:Cfg.ApiUrl).TrimEnd("/")
    $script:Cfg.AiUrl = ([string]$script:Cfg.AiUrl).TrimEnd("/")
    $script:Cfg.Rate = [double]::Parse([string]$script:Cfg.Rate, $Inv)
    $script:Cfg.PhaseSeconds = [int]$script:Cfg.PhaseSeconds
    $script:Cfg.MqttPort = [int]$script:Cfg.MqttPort
    $script:Cfg.WsUrl = ($script:Cfg.ApiUrl -replace '^http', 'ws') + "/ws"
    [void]$script:SettingRows.Add([pscustomobject]@{ Name = "WsUrl"; Value = $script:Cfg.WsUrl; Source = "from ApiUrl" })
    [void]$script:SettingRows.Add([pscustomobject]@{ Name = "Dataset"; Value = [IO.Path]::GetFullPath($DatasetFile); Source = "parameter default" })
    [void]$script:SettingRows.Add([pscustomobject]@{ Name = "Screenshots"; Value = $ScreenshotDir; Source = "parameter default" })

    Write-Host ""
    Write-Host ("      " + "Setting".PadRight(14) + " " + "Value".PadRight(62) + " Source") -ForegroundColor Gray
    foreach ($row in $script:SettingRows) {
        Write-Host ("      " + $row.Name.PadRight(14) + " " + (Shorten $row.Value 62).PadRight(62) + " " + $row.Source) -ForegroundColor DarkGray
    }
    $n = [int][Math]::Round($script:Cfg.Rate * $script:Cfg.PhaseSeconds)
    Write-Host ""
    Write-Note ("Simulation: walking, still, lying, fall, recovery, second fall; " + $n + " readings per phase at " + (Format-Inv $script:Cfg.Rate "0.##") + "/s (" + $script:Cfg.PhaseSeconds + " s)")
    Write-Note "A detected fall e-mails and pushes an alert to you and to every accepted relative." "Yellow"
    if (-not $script:Cfg.ApiUrl) { Stop-Run "No API URL: set EXPO_PUBLIC_API_URL in client/.env or SPRING_PORT in server/.env." }
}

# ===========================================================================
# Database (read-only checks; the restore is the only write)
# ===========================================================================
function Invoke-Sql {
    param([string]$Sql, [switch]$Write, [int]$TimeoutMs = 20000)
    if (-not $script:DbState.Ready) { return [pscustomobject]@{ Ok = $false; Lines = @(); Error = "database not available" } }
    $text = $Sql
    if (-not $Write) { $text = "BEGIN READ ONLY;`n" + $Sql.Trim().TrimEnd(";") + ";`nCOMMIT;`n" }
    if ($DebugLog) { Write-Detail ("sql: " + (Shorten $Sql 300)) }
    $common = @("-X", "-q", "-A", "-t", "-v", "ON_ERROR_STOP=1")
    if ($Write) { $common += "-1" }
    $envVars = @{ PGCLIENTENCODING = "UTF8" }
    if ($script:DbState.Kind -eq "docker") {
        $argList = @("exec", "-i", "-e", "PGCLIENTENCODING=UTF8")
        if ($script:Cfg.DbPassword) { $argList += @("-e", "PGPASSWORD=" + $script:Cfg.DbPassword) }
        $argList += @($script:DbState.Container, "psql") + $common + @("-U", $script:Cfg.DbUser, "-d", $script:Cfg.DbName, "-f", "-")
        $r = Invoke-Native $script:DbState.Exe $argList -StdIn $text -TimeoutMs $TimeoutMs
    } else {
        if ($script:Cfg.DbPassword) { $envVars["PGPASSWORD"] = $script:Cfg.DbPassword }
        $argList = $common + @("-h", $script:Cfg.DbHost, "-p", [string]$script:Cfg.DbPort, "-U", $script:Cfg.DbUser, "-d", $script:Cfg.DbName, "-f", "-")
        $r = Invoke-Native $script:DbState.Exe $argList -StdIn $text -TimeoutMs $TimeoutMs -Environment $envVars
    }
    $lines = @(($r.Out -split "`r?`n") | Where-Object { $_ -ne "" })
    $errText = $r.Err
    if ($r.TimedOut) { $errText = "psql timed out after $TimeoutMs ms" }
    return [pscustomobject]@{ Ok = ($r.ExitCode -eq 0); Lines = $lines; Error = (Shorten $errText 300) }
}

function Get-SqlValue([string]$Sql) {
    $r = Invoke-Sql $Sql
    if ($r.Ok -and $r.Lines.Count) { return $r.Lines[0] }
    return $null
}

function Test-DatabaseQuery {
    $r = Invoke-Sql "select current_database() || ' as ' || current_user || ', PostgreSQL ' || current_setting('server_version')"
    if (-not $r.Ok) { return ("query failed: " + $r.Error) }
    $t = Invoke-Sql "select count(*) from users"
    if (-not $t.Ok) { return ("the users table is missing: " + $t.Error) }
    $script:DbState.Info = $r.Lines[0]
    return ""
}

function Connect-DockerDatabase {
    $docker = Find-Exe "docker.exe" @()
    if (-not $docker) { return "docker CLI not found" }
    $container = $script:Cfg.DbContainer
    if (-not $container) {
        $r = Invoke-Native $docker @("ps", "--format", "{{.Names}}|{{.Image}}|{{.Ports}}") -TimeoutMs 8000
        if ($r.TimedOut) { return "docker ps timed out (is Docker Desktop running?)" }
        if ($r.ExitCode -ne 0) { return ("docker ps failed: " + (Shorten $r.Err 140)) }
        $rows = @(($r.Out -split "`r?`n") | Where-Object { $_ -match "\|" })
        $pg = @($rows | Where-Object { $_.Split("|")[1] -match "postgres|postgis" })
        if (-not $pg.Count) { return "no running PostgreSQL container" }
        $pick = @($pg | Where-Object { $_ -match (":" + $script:Cfg.DbPort + "->") }) | Select-Object -First 1
        if (-not $pick) { $pick = $pg[0] }
        $container = $pick.Split("|")[0]
    }
    $script:DbState.Kind = "docker"; $script:DbState.Exe = $docker; $script:DbState.Container = $container; $script:DbState.Ready = $true
    $e = Test-DatabaseQuery
    if ($e) { $script:DbState.Ready = $false; return ("container " + $container + ": " + $e) }
    $script:DbState.Info = "docker " + $container + ", " + $script:DbState.Info
    return ""
}

function Connect-LocalDatabase {
    if (-not $script:Cfg.Psql) { return "psql.exe not found (CATCH_TEST_PSQL)" }
    $script:DbState.Kind = "local"; $script:DbState.Exe = $script:Cfg.Psql; $script:DbState.Ready = $true
    $e = Test-DatabaseQuery
    if ($e) { $script:DbState.Ready = $false; return ($script:Cfg.DbHost + ":" + $script:Cfg.DbPort + ": " + $e) }
    $script:DbState.Info = "local " + $script:Cfg.DbHost + ":" + $script:Cfg.DbPort + ", " + $script:DbState.Info
    return ""
}

function Connect-Database {
    $mode = $script:Cfg.DbMode
    $name = "Database (read-only checks and the restore)"
    if ($mode -eq "none") { Skip-Check $name "-DbMode none: the changing steps (reset, push token, simulation) are skipped"; return }
    if (-not $script:Cfg.DbUser -or -not $script:Cfg.DbName) {
        Skip-Check $name "no database name or user: set SPRING_DATASOURCE_URL / _USERNAME in server/.env or CATCH_TEST_DB_* in client/.env"
        return
    }
    $errors = @()
    if ($mode -eq "auto" -or $mode -eq "docker") {
        $e = Connect-DockerDatabase
        if (-not $e) { Add-Result PASS $name -Request "psql (docker exec)" -Detail $script:DbState.Info; return }
        $errors += ("docker: " + $e)
    }
    if ($mode -eq "auto" -or $mode -eq "local") {
        $e = Connect-LocalDatabase
        if (-not $e) { Add-Result PASS $name -Request "psql (local)" -Detail $script:DbState.Info; return }
        $errors += ("local: " + $e)
    }
    Add-Result FAIL $name -Detail (($errors -join " | ") + ". The changing steps are skipped; check the CATCH_TEST_DB_* keys or -DbMode / -DbContainer.")
}

# ===========================================================================
# STOMP over a native WebSocket (a background reader thread timestamps every frame)
# ===========================================================================
$StompReaderScript = {
    param($Socket, $Queue, $State)
    $buffer = New-Object byte[] 65536
    $stream = New-Object System.IO.MemoryStream
    $encoding = New-Object System.Text.UTF8Encoding -ArgumentList $false
    try {
        while (-not $State.Stop -and $Socket.State -eq [System.Net.WebSockets.WebSocketState]::Open) {
            $segment = [System.ArraySegment[byte]]::new($buffer)
            $task = $Socket.ReceiveAsync($segment, [System.Threading.CancellationToken]::None)
            while (-not $task.IsCompleted -and -not $State.Stop) { [System.Threading.Thread]::Sleep(10) }
            if ($State.Stop) { break }
            if ($task.IsFaulted -or $task.IsCanceled) { $State.Error = "receive failed"; break }
            $result = $task.Result
            if ($result.MessageType -eq [System.Net.WebSockets.WebSocketMessageType]::Close) { break }
            $stream.Write($buffer, 0, $result.Count)
            if ($result.EndOfMessage) {
                $text = $encoding.GetString($stream.ToArray())
                $stream.SetLength(0)
                $at = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
                foreach ($frame in $text.Split([char]0)) {
                    if ($frame.Trim().Length -gt 0) { $Queue.Enqueue([pscustomobject]@{ At = $at; Raw = $frame }) }
                }
            }
        }
    } catch { $State.Error = $_.Exception.Message }
    $State.Closed = $true
}

function Send-StompFrame($Conn, [string]$Command, $Headers, [string]$Body = "") {
    if (-not $Conn -or -not $Conn.Socket) { return $false }
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.Append($Command).Append("`n")
    foreach ($k in $Headers.Keys) { [void]$sb.Append($k).Append(":").Append($Headers[$k]).Append("`n") }
    [void]$sb.Append("`n").Append($Body).Append([char]0)
    $bytes = [Text.Encoding]::UTF8.GetBytes($sb.ToString())
    try {
        $t = $Conn.Socket.SendAsync([System.ArraySegment[byte]]::new($bytes), [System.Net.WebSockets.WebSocketMessageType]::Text, $true, [System.Threading.CancellationToken]::None)
        return $t.Wait(5000)
    } catch { return $false }
}

function Read-StompFrame([string]$Raw) {
    $text = $Raw.TrimStart([char]13, [char]10)
    $split = $text.IndexOf("`n`n")
    $head = $text; $body = ""
    if ($split -ge 0) { $head = $text.Substring(0, $split); $body = $text.Substring($split + 2) }
    $lines = $head -split "`r?`n"
    $headers = @{}
    for ($i = 1; $i -lt $lines.Count; $i++) {
        $c = $lines[$i].IndexOf(":")
        if ($c -gt 0) {
            $k = $lines[$i].Substring(0, $c)
            if (-not $headers.ContainsKey($k)) { $headers[$k] = $lines[$i].Substring($c + 1) }
        }
    }
    return [pscustomobject]@{ Command = $lines[0].Trim(); Headers = $headers; Body = $body; At = 0 }
}

function Add-LiveEvent($Frame) {
    $dest = [string]$Frame.Headers["destination"]
    $data = $null
    try { $data = ConvertFrom-Json -InputObject $Frame.Body } catch { $data = $null }
    if ($dest -eq $script:State.DeviceTopic -and $data) {
        $kind = [string](Get-Prop $data "type")
        $ev = [pscustomobject]@{ At = $Frame.At; Kind = $kind; Data = (Get-Prop $data "data") }
        if ($kind -eq "measurement") { [void]$script:Ev.Measurements.Add($ev) }
        elseif ($kind -eq "analysis") { [void]$script:Ev.Analyses.Add($ev) }
        elseif ($kind -eq "status") { [void]$script:Ev.Statuses.Add($ev) }
        else { [void]$script:Ev.Other.Add([pscustomobject]@{ At = $Frame.At; Destination = $dest }) }
    } elseif ($dest -eq $script:State.UserTopic -and $data) {
        [void]$script:Ev.Notifications.Add([pscustomobject]@{ At = $Frame.At; Kind = "notification"; Data = $data })
    } else {
        [void]$script:Ev.Other.Add([pscustomobject]@{ At = $Frame.At; Destination = $dest })
    }
}

function Receive-StompFrames($Conn) {
    if (-not $Conn -or -not $Conn.Queue) { return }
    $item = $null
    while ($Conn.Queue.TryDequeue([ref]$item)) {
        $frame = Read-StompFrame $item.Raw
        $frame.At = $item.At
        [void]$Conn.Frames.Add($frame)
        if ($Conn.IsMain -and $frame.Command -eq "MESSAGE") { Add-LiveEvent $frame }
        if ($DebugLog -and -not ($frame.Body -match '"type":"measurement"')) {
            Write-Detail ("stomp < " + $frame.Command + " " + $frame.Headers["destination"] + " " + $frame.Headers["message"] + " " + (Shorten $frame.Body 200))
        }
    }
}

function Open-Stomp([string]$Token, [string]$Label) {
    $conn = @{ Socket = $null; Queue = $null; State = $null; PowerShell = $null; Handle = $null; Label = $Label
               Error = ""; Frames = (New-Object System.Collections.ArrayList); Seen = 0; IsMain = $false }
    try {
        $ws = New-Object System.Net.WebSockets.ClientWebSocket
        $task = $ws.ConnectAsync((New-Object System.Uri -ArgumentList $script:Cfg.WsUrl), [System.Threading.CancellationToken]::None)
        if (-not $task.Wait(5000)) { throw "WebSocket handshake timed out" }
        $conn.Socket = $ws
    } catch {
        $e = $_.Exception
        while ($e.InnerException) { $e = $e.InnerException }
        $conn.Error = $e.Message
        return $conn
    }
    $conn.Queue = New-Object 'System.Collections.Concurrent.ConcurrentQueue[object]'
    $conn.State = [hashtable]::Synchronized(@{ Stop = $false; Closed = $false; Error = "" })
    $ps = [PowerShell]::Create()
    [void]$ps.AddScript($StompReaderScript).AddArgument($conn.Socket).AddArgument($conn.Queue).AddArgument($conn.State)
    $conn.PowerShell = $ps
    $conn.Handle = $ps.BeginInvoke()
    [void]$script:OpenStomps.Add($conn)
    $uri = New-Object System.Uri -ArgumentList $script:Cfg.WsUrl
    $headers = [ordered]@{ "accept-version" = "1.2"; "host" = $uri.Host; "heart-beat" = "0,0" }
    if ($Token) { $headers["Authorization"] = "Bearer " + $Token }
    [void](Send-StompFrame $conn "CONNECT" $headers)
    return $conn
}

function Wait-StompFrame($Conn, [string[]]$Commands, [int]$TimeoutMs) {
    $sw = [Diagnostics.Stopwatch]::StartNew()
    while ($true) {
        Receive-StompFrames $Conn
        while ($Conn.Seen -lt $Conn.Frames.Count) {
            $f = $Conn.Frames[$Conn.Seen]
            $Conn.Seen++
            if ($Commands -contains $f.Command) { return $f }
        }
        if ($sw.ElapsedMilliseconds -ge $TimeoutMs -or $Conn.State.Closed) { return $null }
        Start-Sleep -Milliseconds 50
    }
}

function Close-Stomp($Conn) {
    if (-not $Conn -or -not $Conn.Socket) { return }
    try {
        if ($Conn.Socket.State -eq [System.Net.WebSockets.WebSocketState]::Open) {
            [void](Send-StompFrame $Conn "DISCONNECT" ([ordered]@{}))
            [void]$Conn.Socket.CloseOutputAsync([System.Net.WebSockets.WebSocketCloseStatus]::NormalClosure, "bye", [System.Threading.CancellationToken]::None).Wait(1500)
        }
    } catch { }
    if ($Conn.State) { $Conn.State.Stop = $true }
    if ($Conn.Handle) { [void]$Conn.Handle.AsyncWaitHandle.WaitOne(2000) }
    try { $Conn.Socket.Abort() } catch { }
    try { $Conn.Socket.Dispose() } catch { }
    try { if ($Conn.PowerShell) { $Conn.PowerShell.Dispose() } } catch { }
    $Conn.Socket = $null
}

# ===========================================================================
# MQTT publisher thread (one mosquitto_pub -l connection) and the online prober thread
# ===========================================================================
$PublisherScript = {
    param($Writer, $Items, $IntervalMs, $Sync)
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    for ($i = 0; $i -lt $Items.Count; $i++) {
        if ($Sync.Stop) { break }
        $target = [long]($i * $IntervalMs)
        while ($sw.ElapsedMilliseconds -lt $target -and -not $Sync.Stop) {
            $wait = [int]($target - $sw.ElapsedMilliseconds)
            if ($wait -gt 15) { $wait = 15 }
            if ($wait -gt 0) { [System.Threading.Thread]::Sleep($wait) }
        }
        if ($Sync.Stop) { break }
        $item = $Items[$i]
        $ts = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
        if ($ts -le $Sync.LastTs) { $ts = $Sync.LastTs + 1 }
        try {
            $Writer.WriteLine('{"ts":' + $ts + $item.Rest)
            $Writer.Flush()
        } catch {
            $Sync.Error = $_.Exception.Message
            break
        }
        $Sync.LastTs = $ts
        [void]$Sync.Sent.Add([pscustomobject]@{ Index = $i; Phase = $item.Phase; Ts = $ts })
        $Sync.SentCount = $i + 1
    }
    $Sync.Done = $true
}

$ProberScript = {
    param($Url, $Token, $State, $TimeoutMs)
    Add-Type -AssemblyName System.Net.Http
    $http = New-Object System.Net.Http.HttpClient
    $http.Timeout = [TimeSpan]::FromSeconds(5)
    [void]$http.DefaultRequestHeaders.TryAddWithoutValidation("Authorization", "Bearer " + $Token)
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    while (-not $State.Stop -and $sw.ElapsedMilliseconds -lt $TimeoutMs) {
        try {
            $text = $http.GetStringAsync($Url).GetAwaiter().GetResult()
            $at = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
            $State.Polls = $State.Polls + 1
            if ($text -match '"online"\s*:\s*false') { $State.OfflineAt = $at; $State.Text = $text; break }
            $State.LastOnlineAt = $at
        } catch { $State.Error = $_.Exception.Message }
        [System.Threading.Thread]::Sleep(200)
    }
    $http.Dispose()
    $State.Done = $true
}

function Stop-Publisher {
    $p = $script:Publisher
    if (-not $p) { return }
    $script:Publisher = $null
    if ($p.Sync) { $p.Sync.Stop = $true }
    if ($p.Handle) { [void]$p.Handle.AsyncWaitHandle.WaitOne(3000) }
    try { $p.Writer.Close() } catch { }
    try { if (-not $p.Process.WaitForExit(3000)) { $p.Process.Kill() } } catch { }
    try { if ($p.PowerShell) { $p.PowerShell.Dispose() } } catch { }
}

function Start-Prober {
    $state = [hashtable]::Synchronized(@{ Stop = $false; Done = $false; Polls = 0; OfflineAt = 0; LastOnlineAt = 0; Text = ""; Error = "" })
    $url = $script:Cfg.ApiUrl + "/api/v1/devices/" + [Uri]::EscapeDataString($script:State.DeviceId)
    $ps = [PowerShell]::Create()
    [void]$ps.AddScript($ProberScript).AddArgument($url).AddArgument($script:State.AccessToken).AddArgument($state).AddArgument(25000)
    $script:Prober = @{ State = $state; PowerShell = $ps; Handle = $ps.BeginInvoke() }
}

function Stop-Prober {
    $p = $script:Prober
    if (-not $p) { return }
    $p.State.Stop = $true
    [void]$p.Handle.AsyncWaitHandle.WaitOne(3000)
    try { $p.PowerShell.Dispose() } catch { }
}

function Send-OneMeasurement([string]$Json) {
    $topic = "devices/" + $script:State.DeviceId + "/measurements"
    $argList = @("-h", $script:Cfg.MqttHost, "-p", [string]$script:Cfg.MqttPort, "-t", $topic, "-q", "1", "-i", ("catch-test-" + (New-RandomText 6)), "-l")
    return Invoke-Native $script:Cfg.MosquittoPub $argList -StdIn ($Json + "`n") -TimeoutMs 8000
}

# ===========================================================================
# Emulator (adb + uiautomator)
# ===========================================================================
function Invoke-Adb([string[]]$ArgList, [int]$TimeoutMs = 15000) {
    $full = @()
    if ($script:AdbSerial) { $full += @("-s", $script:AdbSerial) }
    return Invoke-Native $script:Cfg.AdbExe ($full + $ArgList) -TimeoutMs $TimeoutMs
}

function Get-UiNodes {
    $d = Invoke-Adb @("shell", "uiautomator", "dump", "/sdcard/catch-ui.xml") 20000
    if ($d.Out -notmatch "dumped") { $script:UiLastError = Shorten ($d.Out + " " + $d.Err) 160; return }
    $c = Invoke-Adb @("exec-out", "cat", "/sdcard/catch-ui.xml") 10000
    $i = $c.Out.IndexOf("<?xml")
    if ($i -lt 0) { $script:UiLastError = "empty dump"; return }
    try { $xml = [xml]$c.Out.Substring($i) } catch { $script:UiLastError = "invalid dump XML"; return }
    foreach ($n in $xml.SelectNodes("//node")) { $n }
}

function Get-NodeCenter($Node) {
    $m = [regex]::Match($Node.GetAttribute("bounds"), '\[(\d+),(\d+)\]\[(\d+),(\d+)\]')
    if (-not $m.Success) { return @(0, 0) }
    return @([int](([int]$m.Groups[1].Value + [int]$m.Groups[3].Value) / 2), [int](([int]$m.Groups[2].Value + [int]$m.Groups[4].Value) / 2))
}

function Find-UiNode($Nodes, [string]$Text = "", [string]$Desc = "", [string]$DescPrefix = "", [string]$TextPrefix = "", [switch]$Lowest) {
    $found = @($Nodes | Where-Object {
        ($Text -eq "" -or $_.GetAttribute("text") -eq $Text) -and
        ($Desc -eq "" -or $_.GetAttribute("content-desc") -eq $Desc) -and
        ($DescPrefix -eq "" -or $_.GetAttribute("content-desc").StartsWith($DescPrefix)) -and
        ($TextPrefix -eq "" -or $_.GetAttribute("text").StartsWith($TextPrefix))
    })
    if (-not $found.Count) { return $null }
    if ($Lowest) { return ($found | Sort-Object { (Get-NodeCenter $_)[1] } | Select-Object -Last 1) }
    return $found[0]
}

function Get-UiScreen {
    if ($script:UiScreen) { return $script:UiScreen }
    $r = Invoke-Adb @("shell", "wm", "size") 8000
    $m = [regex]::Matches($r.Out, '(\d+)x(\d+)')
    $script:UiScreen = @(1080, 2400)
    if ($m.Count) { $last = $m[$m.Count - 1]; $script:UiScreen = @([int]$last.Groups[1].Value, [int]$last.Groups[2].Value) }
    return $script:UiScreen
}

function Invoke-UiTap($Node, [int]$WaitMs = 900) {
    $c = Get-NodeCenter $Node
    [void](Invoke-Adb @("shell", "input", "tap", [string]$c[0], [string]$c[1]) 8000)
    Start-Sleep -Milliseconds $WaitMs
}

function Invoke-UiSwipe([bool]$Down) {
    $s = Get-UiScreen
    $x = [string][int]($s[0] / 2)
    $from = [int]($s[1] * 0.70); $to = [int]($s[1] * 0.35)
    if (-not $Down) { $t = $from; $from = $to; $to = $t }
    [void](Invoke-Adb @("shell", "input", "swipe", $x, [string]$from, $x, [string]$to, "350") 8000)
    Start-Sleep -Milliseconds 700
}

# Scrolls until a node that the matcher finds is in the middle part of the screen
function Find-UiNodeScrolled([scriptblock]$Matcher, [int]$MaxSwipes = 6) {
    $s = Get-UiScreen
    for ($i = 0; $i -le $MaxSwipes; $i++) {
        $nodes = @(Get-UiNodes)
        $node = & $Matcher $nodes
        if ($node) {
            $y = (Get-NodeCenter $node)[1]
            if ($y -gt $s[1] * 0.12 -and $y -lt $s[1] * 0.85) { return @{ Nodes = $nodes; Node = $node } }
            Invoke-UiSwipe ($y -ge $s[1] * 0.85)
        } else {
            Invoke-UiSwipe $true
        }
    }
    return $null
}

function Save-Screenshot([string]$Name) {
    if (-not $script:State.UiReady) { return }
    $file = Join-Path $ScreenshotDir ("{0:D2}-{1}.png" -f ($script:Screens.Count + 1), $Name)
    [void](Invoke-Adb @("shell", "screencap", "-p", "/sdcard/catch-shot.png") 15000)
    [void](Invoke-Adb @("pull", "/sdcard/catch-shot.png", $file) 15000)
    if (Test-Path -LiteralPath $file) { [void]$script:Screens.Add($file) }
}

function Test-AppForeground {
    $r = Invoke-Adb @("shell", "dumpsys", "activity", "activities") 10000
    return [bool]([regex]::IsMatch($r.Out, '(mResumedActivity|topResumedActivity|ResumedActivity).*' + [regex]::Escape($AppPackage)))
}

function Start-App {
    [void](Invoke-Adb @("shell", "monkey", "-p", $AppPackage, "-c", "android.intent.category.LAUNCHER", "1") 15000)
    Start-Sleep -Seconds 3
}

function Get-FallPushCount {
    $r = Invoke-Adb @("shell", "dumpsys", "notification", "--noredact") 15000
    return [regex]::Matches($r.Out, 'android\.title=String \(Possible fall detected\)').Count
}

function Open-UiDevicePage {
    $nodes = @(Get-UiNodes)
    if ((Find-UiNode $nodes -Text "My bracelet") -and (Find-UiNode $nodes -Text $script:State.DeviceId)) { return $true }
    $homeNode = Find-UiNode $nodes -Desc "Home" -Lowest
    if ($homeNode) { Invoke-UiTap $homeNode 1500 }
    $id = $script:State.DeviceId
    $hit = Find-UiNodeScrolled { param($n) Find-UiNode $n -DescPrefix ($id + ", ") } 4
    if (-not $hit) { return $false }
    Invoke-UiTap $hit.Node 2000
    $nodes = @(Get-UiNodes)
    return [bool](Find-UiNode $nodes -Text "My bracelet")
}

function Initialize-Emulator {
    if (-not $script:Cfg.AdbExe) { Skip-Check "Emulator" "adb.exe not found (CATCH_TEST_ADB or Android SDK platform-tools)"; return }
    $r = Invoke-Native $script:Cfg.AdbExe @("devices") -TimeoutMs 8000
    $online = @(($r.Out -split "`r?`n") | Where-Object { $_ -match "^\S+\s+device$" })
    if (-not $online.Count) { Add-Result FAIL "Emulator connected" -Request "adb devices" -Detail "no device in 'adb devices'; start the emulator"; return }
    $script:AdbSerial = ($online[0] -split "\s+")[0]
    $pm = Invoke-Adb @("shell", "pm", "path", $AppPackage) 10000
    if ($pm.Out -notmatch "package:") { Add-Result FAIL "App installed on the emulator" -Request ("adb -s " + $script:AdbSerial + " shell pm path " + $AppPackage) -Detail "build it with npx expo run:android"; return }
    Add-Result PASS "Emulator connected, app installed" -Request "adb devices / pm path" -Detail ("device " + $script:AdbSerial)

    # Animations off, so uiautomator gets an idle screen; the app reads reduced motion when it starts
    $script:UiScales = @{}
    foreach ($k in @("window_animation_scale", "transition_animation_scale", "animator_duration_scale")) {
        $script:UiScales[$k] = (Invoke-Adb @("shell", "settings", "get", "global", $k) 8000).Out.Trim()
        [void](Invoke-Adb @("shell", "settings", "put", "global", $k, "0") 8000)
    }
    [void](Invoke-Adb @("shell", "am", "force-stop", $AppPackage) 10000)
    Start-App
    $state = ""; $sw = [Diagnostics.Stopwatch]::StartNew()
    while ($sw.ElapsedMilliseconds -lt 40000 -and -not $state) {
        $nodes = @(Get-UiNodes)
        if (Find-UiNode $nodes -Desc "Log out") { $state = "in"; break }
        if ((Find-UiNode $nodes -Text "Log in") -and (Find-UiNode $nodes -Text "Sign up")) { $state = "out"; break }
        $server = Find-UiNode $nodes -TextPrefix "http://"
        if ($server) { Invoke-UiTap $server 4000 }
        Start-Sleep -Milliseconds 1500
    }
    if ($state -ne "in") {
        $reason = "the app did not show the logged-in home screen in 40 s (is Metro running?)"
        if ($state -eq "out") { $reason = "the app is logged out: log in on the emulator with the same account and run again" }
        Add-Result FAIL "App open and logged in" -Request "monkey launch + uiautomator dump" -Detail ($reason + "; UI checks are skipped")
        return
    }
    New-Item -ItemType Directory -Force -Path $ScreenshotDir | Out-Null
    $script:State.UiReady = $true
    Add-Result PASS "App open and logged in (animations off for the run)" -Request "monkey launch + uiautomator dump" -Ms $sw.ElapsedMilliseconds
    Save-Screenshot "home"
}

function Restore-Emulator {
    if (-not $script:UiScales) { return }
    [void](Invoke-Adb @("shell", "cmd", "statusbar", "collapse") 8000)
    $shown = @()
    foreach ($k in $script:UiScales.Keys) {
        $v = $script:UiScales[$k]
        # An unset key means the Android default 1.0. Deleting the key is not enough: the system keeps the
        # last value (0) in memory until a reboot, and the app keeps "reduce motion" on.
        if (-not $v -or $v -eq "null") { $v = "1.0" }
        [void](Invoke-Adb @("shell", "settings", "put", "global", $k, $v) 8000)
        $now = (Invoke-Adb @("shell", "settings", "get", "global", $k) 8000).Out.Trim()
        $shown += ($k + "=" + $now)
    }
    $script:UiScales = $null
    # The app reads "reduce motion" only when it starts, so it is restarted with the animations back on
    [void](Invoke-Adb @("shell", "am", "force-stop", $AppPackage) 10000)
    [void](Invoke-Adb @("shell", "monkey", "-p", $AppPackage, "-c", "android.intent.category.LAUNCHER", "1") 15000)
    Write-Note ("Emulator animation settings restored (" + ($shown -join ", ") + "); the app was restarted.")
}

# One device screen: posture, vitals and online status as the app shows them
function Test-UiDeviceScreen {
    param([string]$Label, [string]$Posture, [int]$HeartRate, [double]$Spo2, [bool]$Online, [switch]$Fallen, [string]$Shot)
    $nodes = @(Get-UiNodes)
    if (-not $nodes.Count) { Add-Result FAIL ("UI " + $Label + ": screen read") -Group "UI" -Detail ("uiautomator dump failed: " + $script:UiLastError); return }
    $suffix = ""; $postureText = $Posture; $postureDesc = "Posture: " + $Posture
    if (-not $Online) { $suffix = ", last known"; $postureText = "Last known: " + $Posture; $postureDesc += ", device offline" }
    $missing = @()
    if (-not (Find-UiNode $nodes -Text $postureText)) { $missing += ("text '" + $postureText + "'") }
    if (-not (Find-UiNode $nodes -Desc $postureDesc)) { $missing += ("figure '" + $postureDesc + "'") }
    $statusDesc = "Offline"; if ($Online) { $statusDesc = "Online" }
    if (-not (Find-UiNode $nodes -Desc $statusDesc)) { $missing += ("status dot '" + $statusDesc + "'") }
    if ($Fallen -and $Online -and -not (Find-UiNode $nodes -Text "Possible fall detected. Check on them now.")) { $missing += "fall banner" }
    $shown = @($nodes | Where-Object { $_.GetAttribute("content-desc").StartsWith("Posture:") } | ForEach-Object { $_.GetAttribute("content-desc") }) -join "; "
    Add-Result $(if ($missing.Count) { "FAIL" } else { "PASS" }) ("UI " + $Label + ": posture '" + $postureText + "'") -Group "UI" -Request "uiautomator dump (device screen)" -Expected ($postureText + ", " + $statusDesc) -Actual $(if ($missing.Count) { "missing " + ($missing -join ", ") } else { "shown" }) -Detail ("screen: " + $shown)
    $hrDesc = "Heart rate: " + $HeartRate + " bpm" + $suffix
    $spDesc = "Blood oxygen: " + (Round-Js $Spo2) + " percent" + $suffix
    $vm = @()
    if (-not (Find-UiNode $nodes -Desc $hrDesc)) { $vm += $hrDesc }
    if (-not (Find-UiNode $nodes -Desc $spDesc)) { $vm += $spDesc }
    $rings = @($nodes | Where-Object { $_.GetAttribute("content-desc") -match '^(Heart rate|Blood oxygen):' } | ForEach-Object { $_.GetAttribute("content-desc") }) -join "; "
    Add-Result $(if ($vm.Count) { "FAIL" } else { "PASS" }) ("UI " + $Label + ": vitals " + $HeartRate + " bpm, " + (Round-Js $Spo2) + " %") -Group "UI" -Request "uiautomator dump (vital rings)" -Expected ($hrDesc + "; " + $spDesc) -Actual $rings
    if ($Shot) { Save-Screenshot $Shot }
}

# ===========================================================================
# Sections
# ===========================================================================
function Invoke-ServicesSection {
    Write-Section "Services"
    $r = Invoke-Api -Method GET -Path "/api/v1/auth/me"
    if ($r.Status -eq 0) {
        Add-Result FAIL "Spring Boot API answers" -Request ("GET " + $script:Cfg.ApiUrl + "/api/v1/auth/me") -Expected "401" -Actual ("no response: " + $r.Error) -Detail "start it from server/ (gradlew.bat bootRun) and check EXPO_PUBLIC_API_URL"
        Stop-Run ("Spring Boot does not answer at " + $script:Cfg.ApiUrl)
    }
    $okSpring = Test-Condition "Spring Boot API answers (401 without a token)" ($r.Status -eq 401) -Request ("GET " + $script:Cfg.ApiUrl + "/api/v1/auth/me") -Expected "401" -Actual (Describe-Response $r) -Ms $r.Ms
    if (-not $okSpring) { Stop-Run "the URL answers, but not like the CaTch API" }

    $zero = '{"ax":0.0,"ay":0.0,"az":0.0,"droll":0.0,"dpitch":0.0,"dyaw":0.0}'
    $body = '{"records":[' + ((1..$AiWindow | ForEach-Object { $zero }) -join ",") + '],"bpm":70}'
    $a = Invoke-Http -Method POST -Url ($script:Cfg.AiUrl + "/analyze") -Text $body -TimeoutMs 15000
    $aiShape = $a.Status -eq 200 -and $a.Data -and ($Activities -contains [string](Get-Prop $a.Data "activity")) -and (Has-Prop $a.Data "fall_detected") -and (Has-Prop $a.Data "fall_probability")
    $script:State.AiOk = Test-Condition "AI server answers POST /analyze (75 records)" $aiShape -Request ("POST " + $script:Cfg.AiUrl + "/analyze") -Expected "200 { activity, fall_detected, fall_probability }" -Actual (Describe-Response $a) -Ms $a.Ms -Detail $(if ($aiShape) { "" } else { "start the AI server (ai/src/ml/api/server.py) and match AI_BASE_URL; the simulation is skipped without it" })

    $e = Test-Tcp $script:Cfg.MqttHost $script:Cfg.MqttPort
    $script:State.MqttOk = Test-Condition "Mosquitto accepts TCP connections" (-not $e) -Request ("tcp " + $script:Cfg.MqttHost + ":" + $script:Cfg.MqttPort) -Expected "connected" -Actual $(if ($e) { $e } else { "connected" }) -Detail $(if ($e) { "start Mosquitto (it must be the broker of MQTT_BROKER_URL)" } else { "" })

    $pubOk = $false; $pubText = "not found"
    if ($script:Cfg.MosquittoPub -and (Test-Path -LiteralPath $script:Cfg.MosquittoPub)) {
        $h = Invoke-Native $script:Cfg.MosquittoPub @("--help") -TimeoutMs 5000
        $pubOk = ($h.Out + $h.Err) -match "mosquitto_pub"
        $pubText = Shorten (($h.Out + $h.Err) -split "`r?`n" | Select-Object -First 1) 80
    }
    $script:State.PubOk = Test-Condition "mosquitto_pub.exe works" $pubOk -Request ([string]$script:Cfg.MosquittoPub) -Expected "mosquitto_pub --help" -Actual $pubText -Detail $(if ($pubOk) { "" } else { "install Mosquitto or set CATCH_TEST_MOSQUITTO_PUB" })

    Connect-Database
    if ($Adb) { Initialize-Emulator } else { Skip-Check "Emulator" "UI checks need -Adb" }
}

function Invoke-NoAccountSection {
    Write-Section "Without an account"
    [void](Test-Api "Protected endpoint without a token" -Path "/api/v1/auth/me" -Token "" -Expect 401 -Message "Authentication required" -Validate { param($r) Test-ErrorShape $r 401 "Unauthorized" "/api/v1/auth/me" })
    [void](Test-Api "Protected endpoint with an invalid token" -Path "/api/v1/auth/me" -Token "invalid.jwt.token" -Expect 401 -Message "Authentication required")
    [void](Test-Api "Device list without a token" -Path "/api/v1/devices/my" -Token "" -Expect 401 -Message "Authentication required")
    [void](Test-Api "Login with malformed JSON" -Method POST -Path "/api/v1/auth/login" -RawBody '{"email":' -Token "" -Expect 400 -Message "Malformed JSON request body" -Validate { param($r) Test-ErrorShape $r 400 "Bad Request" "/api/v1/auth/login" })
    [void](Test-Api "Login with an empty body" -Method POST -Path "/api/v1/auth/login" -Body @{} -Token "" -Expect 400 -Message "Validation failed" -Validate { param($r) Test-FieldErrors $r @("email", "password") })
    [void](Test-Api "Login with an invalid e-mail" -Method POST -Path "/api/v1/auth/login" -Body @{ email = "not-an-email"; password = "x" } -Token "" -Expect 400 -Message "Validation failed" -Validate { param($r) Test-FieldErrors $r @("email") })
    [void](Test-Api "Register with invalid fields" -Method POST -Path "/api/v1/auth/register" -Body @{ username = "a"; email = "bad"; password = "123" } -Token "" -Expect 400 -Message "Validation failed" -Validate { param($r) Test-FieldErrors $r @("username", "email", "password") })
    [void](Test-Api "Verify e-mail with a 2-digit code" -Method POST -Path "/api/v1/auth/verify-email" -Body @{ email = "someone@example.com"; code = "12" } -Token "" -Expect 400 -Message "Validation failed" -Validate { param($r) Test-FieldErrors $r @("code") })
    [void](Test-Api "Forgot password with an invalid e-mail" -Method POST -Path "/api/v1/auth/forgot-password" -Body @{ email = "bad" } -Token "" -Expect 400 -Message "Validation failed" -Validate { param($r) Test-FieldErrors $r @("email") })
    [void](Test-Api "Refresh with an unknown token" -Method POST -Path "/api/v1/auth/refresh" -Body @{ refreshToken = [guid]::NewGuid().ToString() } -Token "" -Expect 401 -Message "Invalid refresh token")
    [void](Test-Api "Logout with an unknown token" -Method POST -Path "/api/v1/auth/logout" -Body @{ refreshToken = [guid]::NewGuid().ToString() } -Token "" -Expect 401 -KnownStatus 500 -KnownNote "RefreshTokenService.deleteToken throws RuntimeException for an unknown token, so the API answers 500")
    [void](Test-Api "Login with a text/plain body" -Method POST -Path "/api/v1/auth/login" -RawBody "{}" -ContentType "text/plain" -Token "" -Expect 415 -KnownStatus 500 -KnownNote "HttpMediaTypeNotSupportedException falls into the generic Exception handler of GlobalExceptionHandler")
}

function Read-Credentials {
    $mail = $Email
    if (-not $mail) {
        if ($NoPrompt) { Stop-Run "-NoPrompt needs -Email" }
        $mail = (Read-Host "      E-mail").Trim()
    }
    if (-not $mail) { Stop-Run "no e-mail" }
    $pw = ""
    if ($NoPrompt) {
        $pw = $env:CATCH_TEST_PASSWORD
        if (-not $pw) { Stop-Run "-NoPrompt needs the password in `$env:CATCH_TEST_PASSWORD (set it for this session only)" }
    } else {
        $secure = Read-Host "      Password (hidden)" -AsSecureString
        $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($secure)
        try { $pw = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr) } finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr) }
    }
    if (-not $pw) { Stop-Run "no password" }
    $script:State.Email = $mail
    $script:State.Password = $pw
    Add-Secret $pw
}

function Save-AccountSnapshot {
    if (-not $script:DbState.Ready) {
        Write-Note "No database: the login rotates your refresh token and it cannot be restored; the app will ask you to log in again." "Yellow"
        return
    }
    $uid = Get-SqlValue ("select id from users where email = " + (Sql-Text $script:State.Email))
    if (-not $uid) {
        Add-Result FAIL "Account found in the database" -Request "SELECT users (read-only)" -Detail "no users row for this e-mail: the database is not the one Spring uses, so nothing can be restored and the changing steps are skipped"
        $script:DbState.Ready = $false
        return
    }
    $hash = Get-SqlValue ("select password from users where id = " + $uid)
    $refresh = Get-SqlValue ("select replace(coalesce(json_agg(t), '[]'::json)::text, E'\n', ' ') from refresh_tokens t where user_id = " + $uid)
    $codes = Get-SqlValue ("select replace(coalesce(json_agg(t), '[]'::json)::text, E'\n', ' ') from verification_codes t where user_id = " + $uid)
    if ($null -eq $hash -or $null -eq $refresh -or $null -eq $codes) {
        Add-Result FAIL "Account snapshot for the restore" -Detail "a snapshot query failed; the changing steps are skipped"
        $script:DbState.Ready = $false
        return
    }
    Add-Secret $hash
    $tokens = @([regex]::Matches($refresh, '"token"\s*:\s*"([^"]+)"') | ForEach-Object { $_.Groups[1].Value })
    foreach ($t in $tokens) { Add-Secret $t }
    # Counted in SQL: Windows PowerShell 5.1 ConvertFrom-Json returns a JSON array as ONE object, so @(...).Count is always 1
    $codeCount = [int](Get-SqlValue ("select count(*) from verification_codes where user_id = " + $uid))
    $script:State.AccountSnapshot = @{ UserId = [long]$uid; PasswordHash = $hash; RefreshJson = $refresh; RefreshTokens = ($tokens -join ","); CodesJson = $codes; CodeCount = $codeCount }
    Add-Result PASS "Account snapshot for the restore" -Request "SELECT users, refresh_tokens, verification_codes (read-only)" -Detail ("user id " + $uid + ", refresh tokens: " + $tokens.Count + ", verification codes: " + $codeCount)
}

function Set-Session($Data) {
    $script:State.AccessToken = [string](Get-Prop $Data "accessToken")
    $script:State.RefreshToken = [string](Get-Prop $Data "refreshToken")
    Add-Secret $script:State.AccessToken
    Add-Secret $script:State.RefreshToken
}

function Read-JwtPayload([string]$Jwt) {
    $parts = $Jwt.Split(".")
    if ($parts.Count -lt 2) { return $null }
    $p = $parts[1].Replace("-", "+").Replace("_", "/")
    while ($p.Length % 4) { $p += "=" }
    try { return ConvertFrom-Json -InputObject ([Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($p))) } catch { return $null }
}

function Test-TokenPair($R) {
    $a = [string](Get-Prop $R.Data "accessToken"); $t = [string](Get-Prop $R.Data "refreshToken")
    if (-not $a -or -not $t) { return Bad "accessToken or refreshToken missing" }
    if ($a.Split(".").Count -ne 3) { return Bad "accessToken is not a JWT" }
    $g = [guid]::Empty
    if (-not [guid]::TryParse($t, [ref]$g)) { return Bad "refreshToken is not a UUID" }
    return Ok "accessToken (JWT) and refreshToken (UUID)"
}

function Invoke-Login([string]$Name) {
    $r = Test-Api $Name -Method POST -Path "/api/v1/auth/login" -Body @{ email = $script:State.Email; password = $script:State.Password } -Token "" -Expect 200 -Validate { param($r) Test-TokenPair $r }
    if ($r.Passed) { Set-Session $r.Data }
    return $r
}

function Invoke-AccountSection {
    Write-Section "Account"
    Read-Credentials
    Save-AccountSnapshot
    $mail = $script:State.Email; $pw = $script:State.Password
    [void](Test-Api "Login with a wrong password" -Method POST -Path "/api/v1/auth/login" -Body @{ email = $mail; password = $pw + "x" } -Token "" -Expect 401 -Message "Invalid email or password")
    [void](Test-Api "Login with an unknown e-mail" -Method POST -Path "/api/v1/auth/login" -Body @{ email = ("catch-test-" + (New-RandomText) + "@example.com"); password = $pw } -Token "" -Expect 401 -Message "Invalid email or password")
    $login = Invoke-Login "Login"
    if (-not $login.Passed) { Stop-Run "login failed; check the e-mail and the password" }

    $claims = Read-JwtPayload $script:State.AccessToken
    $sub = [long](Get-Prop $claims "sub"); $role = [string](Get-Prop $claims "role")
    $life = [long](Get-Prop $claims "exp") - [long](Get-Prop $claims "iat")
    $script:State.Role = $role
    [void](Test-Condition "Access token: user id, role and 1 h lifetime" ($sub -gt 0 -and @("USER", "ADMIN", "FACTORY", "RELATIVE") -contains $role -and $life -eq 3600) -Request "JWT payload" -Expected "sub > 0, role, exp - iat = 3600" -Actual ("sub " + $sub + ", role " + $role + ", lifetime " + $life + " s"))

    $me = Test-Api "Current user" -Path "/api/v1/auth/me" -Validate {
        param($r)
        if ([long]$r.Data.id -ne $sub) { return Bad ("id " + $r.Data.id + " differs from the token subject") }
        if ($r.Data.email -ne $mail) { return Bad "e-mail differs" }
        if ($r.Data.active -ne $true) { return Bad "account is not active" }
        return Ok ("id " + $r.Data.id + ", username " + $r.Data.username)
    }
    if (-not $me.Passed) { Stop-Run "GET /auth/me failed" }
    $script:State.UserId = [long]$me.Data.id
    $script:State.Username = [string]$me.Data.username
    $script:State.UserTopic = "/topic/users/" + $script:State.UserId + "/notifications"
    if ($script:State.AccountSnapshot -and $script:State.AccountSnapshot.UserId -ne $script:State.UserId) {
        Add-Result FAIL "Database belongs to this server" -Detail "the database user id differs from /me; nothing is restored and the changing steps are skipped"
        $script:State.AccountSnapshot = $null
        $script:DbState.Ready = $false
    }

    [void](Test-Api "Register with a taken e-mail (nothing is created)" -Method POST -Path "/api/v1/auth/register" -Body @{ username = ("catchtest" + (New-RandomText 10)); email = $mail; password = "Test12345" } -Token "" -Expect 409 -Message "Email already exists")
    [void](Test-Api "Register with a taken username (nothing is created)" -Method POST -Path "/api/v1/auth/register" -Body @{ username = $script:State.Username; email = ("catch-test-" + (New-RandomText) + "@example.com"); password = "Test12345" } -Token "" -Expect 409 -Message "Username already exists")
    [void](Test-Api "Verify an already verified e-mail" -Method POST -Path "/api/v1/auth/verify-email" -Body @{ email = $mail; code = "000000" } -Token "" -Expect 400 -Message "Email is already verified")
    [void](Test-Api "Resend the code for a verified e-mail" -Method POST -Path "/api/v1/auth/resend-code" -Body @{ email = $mail } -Token "" -Expect 400 -Message "Email is already verified")

    Write-Sub "Tokens"
    $old = $script:State.RefreshToken
    $ref = Test-Api "Refresh returns a new token pair" -Method POST -Path "/api/v1/auth/refresh" -Body @{ refreshToken = $old } -Token "" -Expect 200 -Validate {
        param($r)
        $c = Test-TokenPair $r
        if (-not $c.Pass) { return $c }
        if ($r.Data.refreshToken -eq $old) { return Bad "the refresh token did not change" }
        return Ok "new access token and a different refresh token"
    }
    if ($ref.Passed) { Set-Session $ref.Data }
    [void](Test-Api "Old refresh token is rejected after the rotation" -Method POST -Path "/api/v1/auth/refresh" -Body @{ refreshToken = $old } -Token "" -Expect 401 -Message "Invalid refresh token")
    [void](Test-Api "New access token works" -Path "/api/v1/auth/me")
    $current = $script:State.RefreshToken
    [void](Test-Api "Logout" -Method POST -Path "/api/v1/auth/logout" -Body @{ refreshToken = $current } -Token "" -Expect 204 -Validate { param($r) if ($r.Text) { Bad "body is not empty" } else { Ok "empty body" } })
    [void](Test-Api "Refresh token is rejected after the logout" -Method POST -Path "/api/v1/auth/refresh" -Body @{ refreshToken = $current } -Token "" -Expect 401 -Message "Invalid refresh token")
    $after = Invoke-Api -Path "/api/v1/auth/me" -Token $script:State.AccessToken
    Add-Result INFO "Access token after the logout" -Request "GET /api/v1/auth/me" -Expected "-" -Actual (Describe-Response $after) -Ms $after.Ms -Detail "JWTs are stateless: an access token stays valid until it expires (1 h)"
    if (-not (Invoke-Login "Login again for the rest of the run").Passed) { Stop-Run "the second login failed" }

    Write-Sub ("Roles (your role: " + $script:State.Role + ")")
    if ($script:State.Role -eq "ADMIN") {
        [void](Test-Api "ADMIN: list users (read-only)" -Path "/api/v1/auth/users?size=1" -Validate { param($r) Test-Page $r 1 })
        Skip-Check "ADMIN: deactivate a user" "destructive admin action, never run"
    } else {
        [void](Test-Api "List users needs ADMIN" -Path "/api/v1/auth/users" -Expect 403 -Message "You do not have permission to perform this action.")
        [void](Test-Api "Deactivate a user needs ADMIN" -Method PATCH -Path "/api/v1/auth/users/0/deactivate" -Expect 403 -Message "You do not have permission to perform this action.")
    }
    if ($script:State.Role -ne "FACTORY") {
        [void](Test-Api "Register a factory bracelet needs FACTORY" -Method POST -Path "/api/v1/factory/devices" -Body @{ deviceId = ("catch-test-" + (New-RandomText)); claimSecret = "catch-test-secret-0001" } -Expect 403 -Message "You do not have permission to perform this action.")
    } else {
        Skip-Check "FACTORY: register a bracelet" "would create a bracelet"
    }
    if ($script:State.Role -eq "USER") {
        [void](Test-Api "Linked users need RELATIVE" -Path "/api/v1/relatives/users" -Expect 403 -Message "You do not have permission to perform this action.")
        [void](Test-Api "Relative devices need RELATIVE" -Path "/api/v1/relatives/devices" -Expect 403 -Message "You do not have permission to perform this action.")
    }
}

function Read-ResetCode {
    if ($NoPrompt) { return "" }
    while ($true) {
        $code = (Read-Host "      Reset code from the e-mail (6 digits, Enter = skip)").Trim()
        if (-not $code -or $code -match '^\d{6}$') { return $code }
        Write-Note "The code has 6 digits." "Yellow"
    }
}

function Invoke-RecoverySection {
    Write-Section "Account recovery"
    $mail = $script:State.Email; $pw = $script:State.Password
    if ($pw.Length -lt 8 -or $pw.Length -gt 20) { Skip-Check "Account recovery" "your password is outside 8-20 characters, so it cannot be set again with reset-password"; return }
    [void](Test-Api "Reset with passwords that do not match" -Method POST -Path "/api/v1/auth/reset-password" -Body @{ email = $mail; code = "000000"; newPassword = $pw; confirmPassword = $pw + "x" } -Token "" -Expect 400 -KnownStatus 401 -KnownNote "AuthService.resetPassword throws InvalidCredentialsException (401) for a mismatch")
    [void](Test-Api "Reset with a too short password" -Method POST -Path "/api/v1/auth/reset-password" -Body @{ email = $mail; code = "000000"; newPassword = "short1"; confirmPassword = "short1" } -Token "" -Expect 400 -Message "Validation failed" -Validate { param($r) Test-FieldErrors $r @("newPassword") })
    [void](Test-Api "Forgot password for an unknown e-mail" -Method POST -Path "/api/v1/auth/forgot-password" -Body @{ email = ("catch-test-" + (New-RandomText) + "@example.com") } -Token "" -Expect 404 -Message "Invalid email")
    if (-not $script:State.AccountSnapshot) { Skip-Check "Reset with the code from the e-mail" "no database snapshot, so the new password hash could not be restored"; return }

    $r = Invoke-Api -Method POST -Path "/api/v1/auth/forgot-password" -Body @{ email = $mail }
    if ($r.Status -eq 204) { Add-Result PASS "Forgot password sends a reset code" -Request "POST /api/v1/auth/forgot-password" -Expected "204" -Actual (Describe-Response $r) -Ms $r.Ms -Detail ("check the inbox of " + $mail) }
    elseif ($r.Status -eq 429) { Add-Result INFO "Forgot password sends a reset code" -Request "POST /api/v1/auth/forgot-password" -Expected "204" -Actual (Describe-Response $r) -Ms $r.Ms -Detail "a code was requested less than 60 s ago; the code from that e-mail is still valid" }
    else { Add-Result FAIL "Forgot password sends a reset code" -Request "POST /api/v1/auth/forgot-password" -Expected "204" -Actual (Describe-Response $r) -Ms $r.Ms }
    [void](Test-Api "Second request within 60 s is refused" -Method POST -Path "/api/v1/auth/forgot-password" -Body @{ email = $mail } -Token "" -Expect 429 -Validate { param($r) if ($r.Message -match '^Please wait \d+ seconds before requesting a new code$') { Ok $r.Message } else { Bad "unexpected message" } })
    [void](Test-Api "Reset with a wrong code" -Method POST -Path "/api/v1/auth/reset-password" -Body @{ email = $mail; code = "000000"; newPassword = $pw; confirmPassword = $pw } -Token "" -Expect 400 -Message "Invalid verification code")

    $code = Read-ResetCode
    if (-not $code) { Skip-Check "Reset with the code from the e-mail" "no code entered"; return }
    $reset = Test-Api "Reset to the same password with the code" -Method POST -Path "/api/v1/auth/reset-password" -Body @{ email = $mail; code = $code; newPassword = $pw; confirmPassword = $pw } -Token "" -Expect 204
    if ($reset.Passed) {
        [void](Invoke-Login "Login with the password after the reset")
        $hash = Get-SqlValue ("select password from users where id = " + $script:State.UserId)
        Add-Result INFO "Password hash after the reset" -Request "SELECT users.password (read-only)" -Detail $(if ($hash -ne $script:State.AccountSnapshot.PasswordHash) { "new hash for the same password; the old hash is restored at the end" } else { "hash unchanged" })
        [void](Test-Api "The used code is refused the second time" -Method POST -Path "/api/v1/auth/reset-password" -Body @{ email = $mail; code = $code; newPassword = $pw; confirmPassword = $pw } -Token "" -Expect 400 -Message "Invalid verification code")
    }
}

function Select-Device($Devices) {
    if ($DeviceId) {
        $hit = @($Devices | Where-Object { $_.deviceId -eq $DeviceId })
        if (-not $hit.Count) { Stop-Run ("bracelet " + $DeviceId + " is not in GET /devices/my") }
        return $hit[0]
    }
    if (-not $Devices.Count) { Stop-Run "your account has no bracelet; pair one in the app first" }
    if ($Devices.Count -eq 1) { return $Devices[0] }
    if ($NoPrompt) { Stop-Run ("several bracelets (" + (($Devices | ForEach-Object { $_.deviceId }) -join ", ") + "): use -DeviceId") }
    Write-Note "Your bracelets:"
    for ($i = 0; $i -lt $Devices.Count; $i++) {
        $s = "offline"; if ($Devices[$i].online) { $s = "online" }
        Write-Note ("  [" + ($i + 1) + "] " + $Devices[$i].deviceId + "  (" + $s + ")")
    }
    while ($true) {
        $answer = (Read-Host ("      Choose a bracelet (1-" + $Devices.Count + ")")).Trim()
        $n = 0
        if ([int]::TryParse($answer, [ref]$n) -and $n -ge 1 -and $n -le $Devices.Count) { return $Devices[$n - 1] }
    }
}

function Test-MeasurementOrder($Items) {
    $prev = [long]::MaxValue
    foreach ($m in $Items) {
        $t = ConvertTo-EpochMs $m.measuredAt
        if ($null -eq $t -or $t -gt $prev) { return $false }
        $prev = $t
    }
    return $true
}

function Invoke-DevicesSection {
    Write-Section "Devices"
    $list = Test-Api "My bracelets" -Path "/api/v1/devices/my?size=100" -Validate {
        param($r)
        $page = Test-Page $r 100
        if (-not $page.Pass) { return $page }
        foreach ($d in (Get-Items $r.Data)) {
            foreach ($f in @("id", "deviceId", "status", "online", "lastSeen")) { if (-not (Has-Prop $d $f)) { return Bad ("field " + $f + " missing") } }
        }
        return $page
    }
    if (-not $list.Passed) { Stop-Run "GET /devices/my failed" }
    $devices = @(Get-Items $list.Data)
    $chosen = Select-Device $devices
    $script:State.DeviceId = [string]$chosen.deviceId
    $script:State.DeviceTopic = "/topic/devices/" + $script:State.DeviceId
    $enc = [Uri]::EscapeDataString($script:State.DeviceId)
    Write-Note ("Bracelet for the test: " + $script:State.DeviceId) "White"
    $total = $devices.Count

    [void](Test-Api "Page size 1" -Path "/api/v1/devices/my?size=1" -Validate { param($r) $p = Test-Page $r 1; if ($p.Pass -and $r.Data.totalElements -ne $total) { Bad ("totalElements " + $r.Data.totalElements + ", expected " + $total) } else { $p } })
    $one = Test-Api "One bracelet" -Path ("/api/v1/devices/" + $enc) -Validate {
        param($r)
        if ($r.Data.deviceId -ne $script:State.DeviceId) { return Bad "deviceId differs" }
        if ($r.Data.status -ne "ACTIVE") { return Bad ("status " + $r.Data.status) }
        if (-not ($r.Data.online -is [bool])) { return Bad "online is not a boolean" }
        return Ok ("status ACTIVE, online " + $r.Data.online + ", lastSeen " + $r.Data.lastSeen)
    }
    [void](Test-Api "Unknown bracelet" -Path ("/api/v1/devices/catch-test-unknown-" + (New-RandomText)) -Expect 404 -Message "Device not found")

    if ($script:DbState.Ready) {
        $row = Get-SqlValue ("select id || '|' || coalesce(owner_id::text, '') || '|' || status from devices where device_id = " + (Sql-Text $script:State.DeviceId))
        $parts = ([string]$row).Split("|")
        $owned = $parts.Count -ge 3 -and $parts[1] -eq [string]$script:State.UserId
        [void](Test-Condition "Bracelet row in the database belongs to you" $owned -Request "SELECT devices (read-only)" -Expected ("owner_id " + $script:State.UserId + ", ACTIVE") -Actual ("owner_id " + $parts[1] + ", " + $parts[2]))
        if ($owned) { $script:State.DeviceDbId = [long]$parts[0] } else { $script:DbState.Ready = $false; $script:State.AccountSnapshot = $null }
        $foreign = Get-SqlValue ("select device_id from devices where owner_id is distinct from " + $script:State.UserId + " order by (owner_id is null), id limit 1")
        if ($foreign) {
            $script:State.ForeignDeviceId = $foreign
            [void](Test-Api "Bracelet of another user is hidden" -Path ("/api/v1/devices/" + [Uri]::EscapeDataString($foreign)) -Expect 404 -Message "Device not found")
        } else { Skip-Check "Bracelet of another user is hidden" "no other bracelet in the database" }
        $other = Get-SqlValue ("select id from users where id <> " + $script:State.UserId + " order by id limit 1")
        if ($other) { $script:State.ForeignUserId = [long]$other }
    } else { Skip-Check "Bracelet of another user is hidden" "needs the database to find one" }

    $latest = Invoke-Api -Path ("/api/v1/devices/" + $enc + "/measurements/latest") -Token $script:State.AccessToken
    if ($latest.Status -eq 200) {
        $fields = @("measuredAt", "receivedAt", "accelX", "accelY", "accelZ", "gyroX", "gyroY", "gyroZ", "heartRate", "spo2")
        $miss = @($fields | Where-Object { -not (Has-Prop $latest.Data $_) })
        [void](Test-Condition "Latest measurement" (-not $miss.Count) -Request ("GET /api/v1/devices/" + $enc + "/measurements/latest") -Expected "200 with all fields" -Actual (Describe-Response $latest) -Ms $latest.Ms -Detail $(if ($miss.Count) { "missing " + ($miss -join ", ") } else { "" }))
    } else {
        [void](Test-Condition "Latest measurement (none yet)" ($latest.Status -eq 404 -and $latest.Message -eq "Measurement not found") -Request ("GET /api/v1/devices/" + $enc + "/measurements/latest") -Expected "200, or 404 `"Measurement not found`"" -Actual (Describe-Response $latest) -Ms $latest.Ms)
    }
    [void](Test-Api "Measurements, limit 5, newest first" -Path ("/api/v1/devices/" + $enc + "/measurements?limit=5") -Validate { param($r) $p = Test-Page $r 5; if ($p.Pass -and -not (Test-MeasurementOrder (Get-Items $r.Data))) { Bad "not ordered by measuredAt, newest first" } else { $p } })
    [void](Test-Api "Measurements, limit 0 is raised to 1" -Path ("/api/v1/devices/" + $enc + "/measurements?limit=0") -Validate { param($r) Test-Page $r 1 })
    [void](Test-Api "Measurements, limit 500 is cut to 120" -Path ("/api/v1/devices/" + $enc + "/measurements?limit=500") -Validate { param($r) Test-Page $r $RetentionCount })
    if ($one.Passed -and $one.Data.online) { Write-Note "The bracelet is online now; the simulation needs it switched off." "Yellow" }
}

function Test-StatisticsShape($D, [int]$Minutes) {
    if ($D.deviceId -ne $script:State.DeviceId) { return Bad "deviceId differs" }
    if ($D.bucketSeconds -ne 10) { return Bad ("bucketSeconds " + $D.bucketSeconds) }
    $span = (ConvertTo-EpochMs $D.to) - (ConvertTo-EpochMs $D.from)
    if ([Math]::Abs($span - $Minutes * 60000) -gt 1000) { return Bad ("window " + $span + " ms, expected " + ($Minutes * 60000)) }
    $points = @($D.points)
    $prev = 0; $hr = 0; $sp = 0
    foreach ($p in $points) {
        $s = ConvertTo-EpochMs $p.start; $e = ConvertTo-EpochMs $p.end
        if ($s -le $prev) { return Bad "points are not ordered by start" }
        if ($e - $s -ne $BucketMs) { return Bad "a bucket is not 10 s long" }
        $prev = $s; $hr += [int]$p.heartRateSamples; $sp += [int]$p.spo2Samples
    }
    if ($hr -ne [int]$D.heartRate.samples) { return Bad ("heart rate samples " + $D.heartRate.samples + ", points add up to " + $hr) }
    if ($sp -ne [int]$D.spo2.samples) { return Bad ("SpO2 samples " + $D.spo2.samples + ", points add up to " + $sp) }
    if ($hr -gt 0 -and -not ($D.heartRate.min -le $D.heartRate.average -and $D.heartRate.average -le $D.heartRate.max)) { return Bad "heart rate min/average/max out of order" }
    return Ok ("" + $points.Count + " point(s), " + $hr + " heart rate and " + $sp + " SpO2 samples")
}

function Invoke-StatisticsSection {
    Write-Section "Statistics"
    $base = "/api/v1/devices/" + [Uri]::EscapeDataString($script:State.DeviceId) + "/statistics"
    [void](Test-Api "Statistics, default window (10 min)" -Path $base -Validate { param($r) Test-StatisticsShape $r.Data 10 })
    [void](Test-Api "Statistics, 1 min" -Path ($base + "?minutes=1") -Validate { param($r) Test-StatisticsShape $r.Data 1 })
    [void](Test-Api "Statistics, 60 min" -Path ($base + "?minutes=60") -Validate { param($r) Test-StatisticsShape $r.Data 60 })
    [void](Test-Api "Statistics, 0 min is refused" -Path ($base + "?minutes=0") -Expect 400 -KnownStatus 500 -KnownNote "DeviceStatisticsService throws IllegalArgumentException, handled as RuntimeException (500)")
    [void](Test-Api "Statistics, 61 min is refused" -Path ($base + "?minutes=61") -Expect 400 -KnownStatus 500 -KnownNote "DeviceStatisticsService throws IllegalArgumentException, handled as RuntimeException (500)")
    [void](Test-Api "Statistics of an unknown bracelet" -Path ("/api/v1/devices/catch-test-unknown-" + (New-RandomText) + "/statistics") -Expect 404 -Message "Device not found")
}

function Test-AnalysisFields($A) {
    foreach ($f in @("id", "deviceId", "activity", "fallDetected", "fallProbability", "fallCause", "fallReason", "heartRate", "windowStartAt", "windowEndAt", "analyzedAt")) {
        if (-not (Has-Prop $A $f)) { return Bad ("field " + $f + " missing") }
    }
    if ($Activities -notcontains [string]$A.activity) { return Bad ("unknown activity " + $A.activity) }
    return Ok ("" + $A.activity + ", fall " + $A.fallDetected + ", p " + (Format-Inv ([double]$A.fallProbability) "0.000"))
}

function Invoke-AnalysesSection {
    Write-Section "AI analyses"
    $base = "/api/v1/devices/" + [Uri]::EscapeDataString($script:State.DeviceId) + "/analyses"
    $latest = Invoke-Api -Path ($base + "/latest") -Token $script:State.AccessToken
    if ($latest.Status -eq 200) {
        $c = Test-AnalysisFields $latest.Data
        Add-Result $(if ($c.Pass) { "PASS" } else { "FAIL" }) "Latest analysis" -Request ("GET " + $base + "/latest") -Expected "200 with all fields" -Actual (Describe-Response $latest) -Ms $latest.Ms -Detail $c.Detail
    } else {
        [void](Test-Condition "Latest analysis (none yet)" ($latest.Status -eq 404 -and $latest.Message -eq "Analysis not found") -Request ("GET " + $base + "/latest") -Expected "200, or 404 `"Analysis not found`"" -Actual (Describe-Response $latest) -Ms $latest.Ms)
    }
    [void](Test-Api "Analyses, page of 5, newest first" -Path ($base + "?size=5") -Validate {
        param($r)
        $p = Test-Page $r 5
        if (-not $p.Pass) { return $p }
        $prev = [long]::MaxValue
        foreach ($a in (Get-Items $r.Data)) {
            $c = Test-AnalysisFields $a
            if (-not $c.Pass) { return $c }
            if ([long]$a.id -ge $prev) { return Bad "ids are not descending" }
            $prev = [long]$a.id
        }
        return $p
    })
    [void](Test-Api "Analyses, falls only" -Path ($base + "?fallsOnly=true&size=20") -Validate {
        param($r)
        $bad = @((Get-Items $r.Data) | Where-Object { $_.fallDetected -ne $true })
        if ($bad.Count) { return Bad ("" + $bad.Count + " item(s) without a fall") }
        return Test-Page $r 20
    })
    [void](Test-Api "Analyses of an unknown bracelet" -Path ("/api/v1/devices/catch-test-unknown-" + (New-RandomText) + "/analyses") -Expect 404 -Message "Device not found")
}

function Invoke-PairingSection {
    Write-Section "Pairing, claim and factory"
    $mine = $script:State.DeviceId
    [void](Test-Api "Pairing with an invalid bracelet ID" -Method POST -Path "/api/v1/device-pairings" -Body @{ deviceId = "bad id!" } -Expect 400 -Message "Validation failed" -Validate { param($r) Test-FieldErrors $r @("deviceId") })
    [void](Test-Api "Pairing for an unknown bracelet" -Method POST -Path "/api/v1/device-pairings" -Body @{ deviceId = ("catch-test-" + (New-RandomText)) } -Expect 404 -Message "Device not found")
    [void](Test-Api "Pairing for your own (claimed) bracelet" -Method POST -Path "/api/v1/device-pairings" -Body @{ deviceId = $mine } -Expect 404 -Message "Device is not available for pairing")
    [void](Test-Api "Pairing without a token" -Method POST -Path "/api/v1/device-pairings" -Body @{ deviceId = $mine } -Token "" -Expect 401 -Message "Authentication required")
    [void](Test-Api "Unknown pairing" -Path ("/api/v1/device-pairings/" + [guid]::NewGuid()) -Expect 404 -Message "Pairing not found")
    [void](Test-Api "Cancel an unknown pairing" -Method DELETE -Path ("/api/v1/device-pairings/" + [guid]::NewGuid()) -Expect 404 -Message "Pairing not found")
    [void](Test-Api "Pairing ID that is not a UUID" -Path "/api/v1/device-pairings/not-a-uuid" -Expect 400 -KnownStatus 500 -KnownNote "MethodArgumentTypeMismatchException is a RuntimeException, so GlobalExceptionHandler answers 500")
    [void](Test-Api "Claim with an empty body" -Method POST -Path "/api/v1/device-claims/claim" -Body @{} -Token "" -Expect 400 -Message "Validation failed" -Validate { param($r) Test-FieldErrors $r @("deviceId", "claimSecret", "pairingToken") })
    [void](Test-Api "Claim of an unknown bracelet" -Method POST -Path "/api/v1/device-claims/claim" -Body @{ deviceId = ("catch-test-" + (New-RandomText)); claimSecret = "x"; pairingToken = "x" } -Token "" -Expect 404 -Message "Device not found")
    [void](Test-Api "Claim with an unknown pairing token" -Method POST -Path "/api/v1/device-claims/claim" -Body @{ deviceId = $mine; claimSecret = "x"; pairingToken = ("catch-test-" + (New-RandomText 32)) } -Token "" -Expect 404 -Message "Pairing not found")
    [void](Test-Api "Factory registration with an invalid body" -Method POST -Path "/api/v1/factory/devices" -Body @{ deviceId = "x"; claimSecret = "short" } -Expect 400 -Message "Validation failed" -Validate { param($r) Test-FieldErrors $r @("deviceId", "claimSecret") })
    [void](Test-Api "Factory registration without a token" -Method POST -Path "/api/v1/factory/devices" -Body @{ deviceId = ("catch-test-" + (New-RandomText)); claimSecret = "catch-test-secret-0001" } -Token "" -Expect 401 -Message "Authentication required")
}

function Invoke-RelativesSection {
    Write-Section "Relatives"
    $role = $script:State.Role
    if ($role -eq "ADMIN" -or $role -eq "FACTORY") {
        [void](Test-Api "Relatives need USER or RELATIVE" -Path "/api/v1/relatives" -Expect 403 -Message "You do not have permission to perform this action.")
        return
    }
    $list = Test-Api "My relatives and sent invitations" -Path "/api/v1/relatives?size=100" -Validate {
        param($r)
        foreach ($x in (Get-Items $r.Data)) { if (@("PENDING", "ACCEPTED") -notcontains [string]$x.status) { return Bad ("status " + $x.status) } }
        return Test-Page $r 100
    }
    $accepted = @((Get-Items $list.Data) | Where-Object { $_.status -eq "ACCEPTED" }).Count
    $script:State.AcceptedRelatives = $accepted
    if ($script:DbState.Ready) {
        $dbCount = Get-SqlValue ("select count(*) from user_relatives where user_id = " + $script:State.UserId + " and status = 'ACCEPTED'")
        [void](Test-Condition "Accepted relatives match the database" ([int]$dbCount -eq $accepted) -Request "SELECT user_relatives (read-only)" -Expected ("" + $accepted) -Actual ("" + $dbCount) -Detail "they also get the fall alert of the simulation")
    }
    [void](Test-Api "Invitations sent to me" -Path "/api/v1/relatives/invitations" -Validate { param($r) Test-Page $r 20 })
    [void](Test-Api "Invite without a username" -Method POST -Path "/api/v1/relatives/invitations" -Body @{} -Expect 400 -Message "Validation failed" -Validate { param($r) Test-FieldErrors $r @("username") })
    [void](Test-Api "Invite yourself" -Method POST -Path "/api/v1/relatives/invitations" -Body @{ username = $script:State.Username } -Expect 400 -Message "You cannot invite yourself")
    [void](Test-Api "Invite an unknown user" -Method POST -Path "/api/v1/relatives/invitations" -Body @{ username = ("catch-test-" + (New-RandomText)) } -Expect 404 -Message "User not found")
    [void](Test-Api "Remove an unknown relative" -Method DELETE -Path "/api/v1/relatives/999999999" -Expect 404 -Message "Relative not found")
    [void](Test-Api "Accept an unknown invitation" -Method POST -Path "/api/v1/relatives/invitations/999999999/accept" -Expect 404 -Message "Invitation not found")
    [void](Test-Api "Decline an unknown invitation" -Method POST -Path "/api/v1/relatives/invitations/999999999/decline" -Expect 404 -Message "Invitation not found")
    if ($role -eq "USER") {
        [void](Test-Api "Unlink a user needs RELATIVE" -Method DELETE -Path "/api/v1/relatives/users/999999999" -Expect 403 -Message "You do not have permission to perform this action.")
        [void](Test-Api "Devices of a linked user need RELATIVE" -Path "/api/v1/relatives/users/999999999/devices" -Expect 403 -Message "You do not have permission to perform this action.")
    } else {
        [void](Test-Api "RELATIVE: linked users" -Path "/api/v1/relatives/users" -Validate { param($r) Test-Page $r 20 })
        [void](Test-Api "RELATIVE: devices of linked users" -Path "/api/v1/relatives/devices" -Validate {
            param($r)
            foreach ($x in (Get-Items $r.Data)) { foreach ($f in @("ownerId", "ownerUsername", "device")) { if (-not (Has-Prop $x $f)) { return Bad ("field " + $f + " missing") } } }
            return Test-Page $r 20
        })
        [void](Test-Api "RELATIVE: devices of a user who is not linked" -Path "/api/v1/relatives/users/999999999/devices" -Expect 404 -Message "User not found")
    }
}

# ---------------------------------------------------------------------------
# Relative flow with a second account (client: hooks/useRelatives.js, app/family/*)
# ---------------------------------------------------------------------------
function Read-RelativeCredentials {
    $mail = $RelativeEmail
    if (-not $mail -and -not $NoPrompt) {
        Write-Note "The relative flow needs a second verified account: invite, cancel, decline, accept, live data, fall alert, stop watching." "White"
        $mail = (Read-Host "      Second account e-mail (Enter = skip)").Trim()
    }
    if (-not $mail) { return "no second account (-RelativeEmail)" }
    $pw = ""
    if ($NoPrompt) {
        $pw = $env:CATCH_TEST_RELATIVE_PASSWORD
    } else {
        $secure = Read-Host "      Second account password (hidden)" -AsSecureString
        $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($secure)
        try { $pw = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr) } finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr) }
    }
    if (-not $pw) { return "no password for the second account (with -NoPrompt: `$env:CATCH_TEST_RELATIVE_PASSWORD)" }
    $script:Rel.Email = $mail
    $script:Rel.Password = $pw
    Add-Secret $pw
    return ""
}

function Save-RelativeSnapshot {
    $uid = Get-SqlValue ("select id from users where email = " + (Sql-Text $script:Rel.Email))
    if (-not $uid) { Add-Result FAIL "Second account found in the database" -Request "SELECT users (read-only)" -Detail "no users row for this e-mail"; return $false }
    if ([long]$uid -eq $script:State.UserId) { Add-Result FAIL "Second account differs from yours" -Detail "use another e-mail for -RelativeEmail"; return $false }
    $role = Get-SqlValue ("select role from users where id = " + $uid)
    $refresh = Get-SqlValue ("select replace(coalesce(json_agg(t), '[]'::json)::text, E'\n', ' ') from refresh_tokens t where user_id = " + $uid)
    $link = Get-SqlValue ("select count(*) from user_relatives where user_id = " + $script:State.UserId + " and relative_id = " + $uid)
    if ($null -eq $role -or $null -eq $refresh -or $null -eq $link) { Add-Result FAIL "Second account snapshot for the restore" -Detail "a snapshot query failed"; return $false }
    if ([int]$link -gt 0) {
        Skip-Check "Relative flow" "the second account is already invited by you or watches you; remove that link first (Who can see you) so the run can create and remove its own"
        return $false
    }
    $tokens = @([regex]::Matches($refresh, '"token"\s*:\s*"([^"]+)"') | ForEach-Object { $_.Groups[1].Value })
    foreach ($t in $tokens) { Add-Secret $t }
    $script:Rel.Snapshot = @{ UserId = [long]$uid; Role = [string]$role; RefreshJson = $refresh; RefreshTokens = ($tokens -join ",") }
    Add-Result PASS "Second account snapshot for the restore" -Request "SELECT users, refresh_tokens, user_relatives (read-only)" -Detail ("user id " + $uid + ", role " + $role + ", not linked to you")
    return $true
}

function Set-RelativeSession($Data) {
    $script:Rel.AccessToken = [string](Get-Prop $Data "accessToken")
    $script:Rel.RefreshToken = [string](Get-Prop $Data "refreshToken")
    Add-Secret $script:Rel.AccessToken
    Add-Secret $script:Rel.RefreshToken
}

function Get-TokenRole([string]$Jwt) {
    $p = Read-JwtPayload $Jwt
    if ($p) { return [string](Get-Prop $p "role") }
    return ""
}

function Find-MyInvitation($Page) {
    return @((Get-Items $Page) | Where-Object { [long]$_.fromUserId -eq $script:State.UserId })
}

function Find-RelativeRow($Page) {
    return @((Get-Items $Page) | Where-Object { [long]$_.id -eq $script:Rel.UserId })
}

# The invitation the second account sees from you, or $null
function Get-RelativeInvitation([string]$Name) {
    $res = Test-Api $Name -Path "/api/v1/relatives/invitations?size=100" -Token $script:Rel.AccessToken -Validate {
        param($r)
        $x = Find-MyInvitation $r.Data
        if ($x.Count -ne 1) { return Bad ("" + $x.Count + " invitation(s) from you") }
        if ($x[0].fromUsername -ne $script:State.Username -or -not $x[0].invitedAt) { return Bad "fromUsername or invitedAt is wrong" }
        return Ok ("invitation " + $x[0].id + " from " + $x[0].fromUsername)
    }
    if (-not $res.Passed) { return $null }
    return (Find-MyInvitation $res.Data)[0]
}

function Invoke-Invite([string]$Name) {
    return Test-Api $Name -Method POST -Path "/api/v1/relatives/invitations" -Body @{ username = $script:Rel.Username } -Expect 201 -Validate {
        param($r)
        $d = $r.Data
        if ([long]$d.id -ne $script:Rel.UserId -or $d.username -ne $script:Rel.Username) { return Bad ("id " + $d.id + ", username " + $d.username) }
        if ($d.status -ne "PENDING" -or -not $d.invitedAt -or $null -ne $d.acceptedAt) { return Bad ("status " + $d.status + ", acceptedAt " + $d.acceptedAt) }
        return Ok ("PENDING; id is their user id (" + $d.id + ")")
    }
}

function Open-RelativeStomp([string]$Label) {
    $conn = Open-Stomp -Token $script:Rel.AccessToken -Label $Label
    if ($conn.Error) { Add-Result FAIL ("Second account: STOMP " + $Label) -Detail $conn.Error; return $null }
    $f = Wait-StompFrame $conn @("ERROR", "CONNECTED") 5000
    if (-not $f -or $f.Command -ne "CONNECTED") { Add-Result FAIL ("Second account: STOMP " + $Label) -Expected "CONNECTED" -Actual $(if ($f) { $f.Command } else { "no frame in 5 s" }); return $null }
    [void](Send-StompFrame $conn "SUBSCRIBE" ([ordered]@{ id = "sub-device"; destination = $script:State.DeviceTopic; ack = "auto" }))
    [void](Send-StompFrame $conn "SUBSCRIBE" ([ordered]@{ id = "sub-user"; destination = ("/topic/users/" + $script:Rel.UserId + "/notifications"); ack = "auto" }))
    return $conn
}

function Get-StompMessages($Conn, [string]$Destination, [string]$Type = "") {
    if (-not $Conn) { return @() }
    Receive-StompFrames $Conn
    return @($Conn.Frames | Where-Object {
        $_.Command -eq "MESSAGE" -and $_.Headers["destination"] -eq $Destination -and ($Type -eq "" -or $_.Body -match ('"type"\s*:\s*"' + $Type + '"'))
    })
}

function Invoke-RelativeFlowSection {
    Write-Section "Relative flow"
    $role = $script:State.Role
    if ($role -ne "USER" -and $role -ne "RELATIVE") { Skip-Check "Relative flow" ("your role is " + $role + "; only USER and RELATIVE accounts invite"); return }
    $reason = Read-RelativeCredentials
    if ($reason) { Skip-Check "Relative flow" $reason; return }
    if (-not $script:DbState.Ready -or -not $script:State.AccountSnapshot) { Skip-Check "Relative flow" "no database: the link and the second account's session could not be written back"; return }
    if (-not (Save-RelativeSnapshot)) { return }

    $login = Test-Api "Second account: log in" -Method POST -Path "/api/v1/auth/login" -Body @{ email = $script:Rel.Email; password = $script:Rel.Password } -Token "" -Validate { param($r) Test-TokenPair $r }
    if (-not $login.Passed) { return }
    Set-RelativeSession $login.Data
    $script:Rel.Active = $true
    $me = Test-Api "Second account: profile" -Path "/api/v1/auth/me" -Token $script:Rel.AccessToken -Validate {
        param($r)
        if ([long]$r.Data.id -eq $script:Rel.Snapshot.UserId) { return Ok ("" + $r.Data.username) }
        return Bad ("id " + $r.Data.id)
    }
    if (-not $me.Passed) { return }
    $script:Rel.UserId = [long]$me.Data.id
    $script:Rel.Username = [string]$me.Data.username
    $script:Rel.RoleBefore = Get-TokenRole $script:Rel.AccessToken
    Write-Note ("Second account: " + $script:Rel.Username + " (role " + $script:Rel.RoleBefore + "). It gets three invitation e-mails from this run.") "White"
    $relPath = "/api/v1/relatives/" + $script:Rel.UserId

    Write-Sub "Invite and cancel"
    if (-not (Invoke-Invite "You invite the second account").Passed) { return }
    [void](Test-Api "Inviting the same account again" -Method POST -Path "/api/v1/relatives/invitations" -Body @{ username = $script:Rel.Username } -Expect 409 -Message "This user is already invited or linked as your relative")
    [void](Test-Api "Your list shows the pending invitation" -Path "/api/v1/relatives?size=100" -Validate {
        param($r)
        $x = Find-RelativeRow $r.Data
        if ($x.Count -eq 1 -and $x[0].status -eq "PENDING") { return Ok "PENDING" }
        return Bad ("" + $x.Count + " row(s), status " + $(if ($x.Count) { $x[0].status } else { "-" }))
    })
    [void](Get-RelativeInvitation "Second account: sees your invitation")
    [void](Test-Api "You cancel the pending invitation" -Method DELETE -Path $relPath -Expect 204)
    [void](Test-Api "Second account: the cancelled invitation is gone" -Path "/api/v1/relatives/invitations?size=100" -Token $script:Rel.AccessToken -Validate {
        param($r)
        if ((Find-MyInvitation $r.Data).Count -eq 0) { return Ok "gone" }
        return Bad "still listed"
    })

    Write-Sub "Invite and decline"
    if (-not (Invoke-Invite "You invite again").Passed) { return }
    $inv = Get-RelativeInvitation "Second account: sees the new invitation"
    if ($inv) {
        $declinePath = "/api/v1/relatives/invitations/" + $inv.id + "/decline"
        [void](Test-Api "Second account: decline" -Method POST -Path $declinePath -Token $script:Rel.AccessToken -Expect 204)
        [void](Test-Api "Second account: declining again" -Method POST -Path $declinePath -Token $script:Rel.AccessToken -Expect 404 -Message "Invitation not found")
        [void](Test-Api "Your list no longer has the declined invitation" -Path "/api/v1/relatives?size=100" -Validate {
            param($r)
            if ((Find-RelativeRow $r.Data).Count -eq 0) { return Ok "gone (a declined invitation is deleted)" }
            return Bad "still listed"
        })
    }

    Write-Sub "Invite and accept"
    if (-not (Invoke-Invite "You invite a third time").Passed) { return }
    $inv = Get-RelativeInvitation "Second account: sees the third invitation"
    if (-not $inv) { return }
    if ($script:State.DeviceId) {
        $usersDevices = "/api/v1/relatives/users/" + $script:State.UserId + "/devices"
        if ($script:Rel.RoleBefore -eq "RELATIVE") {
            [void](Test-Api "Second account: your bracelets before accepting" -Path $usersDevices -Token $script:Rel.AccessToken -Expect 404 -Message "User not found")
        } else {
            [void](Test-Api "Second account: your bracelets before accepting" -Path $usersDevices -Token $script:Rel.AccessToken -Expect 403 -Message "You do not have permission to perform this action.")
        }
        $script:Rel.PendingStomp = Open-RelativeStomp "subscribed before accepting"
    }
    $oldRefresh = $script:Rel.RefreshToken
    $acceptPath = "/api/v1/relatives/invitations/" + $inv.id + "/accept"
    $acc = Test-Api "Second account: accept" -Method POST -Path $acceptPath -Token $script:Rel.AccessToken -Validate { param($r) Test-TokenPair $r }
    if (-not $acc.Passed) { return }
    Set-RelativeSession $acc.Data
    $script:Rel.Linked = $true
    $script:State.AcceptedRelatives++
    $newRole = Get-TokenRole $script:Rel.AccessToken
    [void](Test-Condition "Second account: the new access token says RELATIVE" ($newRole -eq "RELATIVE") -Request "JWT claim role" -Expected "RELATIVE" -Actual $newRole -Detail "the app saves these tokens (useAcceptInvitation -> AuthStore.login)")
    [void](Test-Api "Second account: the refresh token from before accepting stops working" -Method POST -Path "/api/v1/auth/refresh" -Body @{ refreshToken = $oldRefresh } -Token "" -Expect 401 -Validate { param($r) Ok "one refresh token per user, so the app must save the new one" })
    [void](Test-Api "Second account: accepting again" -Method POST -Path $acceptPath -Token $script:Rel.AccessToken -Expect 404 -Message "Invitation not found")
    [void](Test-Api "Your list shows the relative as ACCEPTED" -Path "/api/v1/relatives?size=100" -Validate {
        param($r)
        $x = Find-RelativeRow $r.Data
        if ($x.Count -eq 1 -and $x[0].status -eq "ACCEPTED" -and $x[0].acceptedAt) { return Ok ("ACCEPTED at " + $x[0].acceptedAt) }
        return Bad ("" + $x.Count + " row(s)")
    })
    $db = Get-SqlValue ("select (select status from user_relatives where user_id = " + $script:State.UserId + " and relative_id = " + $script:Rel.UserId + ") || '|' || (select role from users where id = " + $script:Rel.UserId + ")")
    [void](Test-Condition "Database: link ACCEPTED and role RELATIVE" ($db -eq "ACCEPTED|RELATIVE") -Request "SELECT user_relatives, users (read-only)" -Expected "ACCEPTED|RELATIVE" -Actual ("" + $db))

    Write-Sub "What the relative sees"
    [void](Test-Api "Second account: linked users include you" -Path "/api/v1/relatives/users?size=100" -Token $script:Rel.AccessToken -Validate {
        param($r)
        $x = @((Get-Items $r.Data) | Where-Object { [long]$_.id -eq $script:State.UserId })
        if ($x.Count -eq 1 -and $x[0].username -eq $script:State.Username -and $x[0].acceptedAt) { return Ok ($x[0].username + ", since " + $x[0].acceptedAt) }
        return Bad ("" + $x.Count + " match(es)")
    })
    [void](Test-Api "Second account: a user who is not linked" -Path "/api/v1/relatives/users/999999999/devices" -Token $script:Rel.AccessToken -Expect 404 -Message "User not found")
    if (-not $script:State.DeviceId) { Skip-Check "Second account: your bracelet" "you have no bracelet"; return }
    $enc = [Uri]::EscapeDataString($script:State.DeviceId)
    $base = "/api/v1/relatives/users/" + $script:State.UserId + "/devices"
    [void](Test-Api "Second account: all bracelets it can see" -Path "/api/v1/relatives/devices?size=100" -Token $script:Rel.AccessToken -Validate {
        param($r)
        $x = @((Get-Items $r.Data) | Where-Object { $_.device.deviceId -eq $script:State.DeviceId })
        if ($x.Count -eq 1 -and [long]$x[0].ownerId -eq $script:State.UserId -and $x[0].ownerUsername -eq $script:State.Username) { return Ok ("ownerId " + $x[0].ownerId + ", " + $x[0].ownerUsername) }
        return Bad ("" + $x.Count + " match(es)")
    })
    [void](Test-Api "Second account: your bracelets" -Path $base -Token $script:Rel.AccessToken -Validate {
        param($r)
        if (@((Get-Items $r.Data) | Where-Object { $_.deviceId -eq $script:State.DeviceId }).Count -eq 1) { return Ok $script:State.DeviceId }
        return Bad "your bracelet is missing"
    })
    $own = Invoke-Api -Path ("/api/v1/devices/" + $enc) -Token $script:State.AccessToken
    [void](Test-Api "Second account: your bracelet, same as you see it" -Path ($base + "/" + $enc) -Token $script:Rel.AccessToken -Validate {
        param($r)
        if ($r.Data.deviceId -eq $script:State.DeviceId -and $r.Data.online -eq $own.Data.online) { return Ok ("online " + $r.Data.online) }
        return Bad ("deviceId " + $r.Data.deviceId + ", online " + $r.Data.online + " (yours: " + $own.Data.online + ")")
    })
    $ownLatest = Invoke-Api -Path ("/api/v1/devices/" + $enc + "/measurements/latest") -Token $script:State.AccessToken
    $relLatest = Invoke-Api -Path ($base + "/" + $enc + "/measurements/latest") -Token $script:Rel.AccessToken
    $same = $relLatest.Status -eq $ownLatest.Status -and ($relLatest.Status -ne 200 -or $relLatest.Data.measuredAt -eq $ownLatest.Data.measuredAt)
    [void](Test-Condition "Second account: latest reading equals yours" $same -Request ("GET " + $base + "/" + $script:State.DeviceId + "/measurements/latest") -Expected ("" + $ownLatest.Status) -Actual (Describe-Response $relLatest) -Ms $relLatest.Ms)
    [void](Test-Api "Second account: last 5 readings" -Path ($base + "/" + $enc + "/measurements?limit=5") -Token $script:Rel.AccessToken -Validate {
        param($r)
        $n = @(Get-Items $r.Data).Count
        if ($n -le 5) { return Ok ("" + $n + " reading(s)") }
        return Bad ("" + $n + " readings")
    })
    [void](Test-Api "Second account: statistics are only for the owner" -Path ("/api/v1/devices/" + $enc + "/statistics?minutes=10") -Token $script:Rel.AccessToken -Expect 404 -Validate { param($r) Ok "the app shows only the last 2 minutes to relatives" })
    [void](Test-Api "Second account: AI analyses are only for the owner" -Path ("/api/v1/devices/" + $enc + "/analyses/latest") -Token $script:Rel.AccessToken -Expect 404 -Validate { param($r) Ok "the posture reaches relatives only over STOMP" })
    [void](Test-Api "Second account: the owner endpoint of the bracelet" -Path ("/api/v1/devices/" + $enc) -Token $script:Rel.AccessToken -Expect 404 -Validate { param($r) Ok "relatives use /api/v1/relatives/users/{id}/devices/{deviceId}" })
    $script:Rel.LiveStomp = Open-RelativeStomp "subscribed after accepting"
    [void](Test-Condition "Second account: STOMP subscriptions to your bracelet" ($null -ne $script:Rel.LiveStomp) -Request ("SUBSCRIBE " + $script:State.DeviceTopic) -Expected "connected" -Actual $(if ($script:Rel.LiveStomp) { "connected" } else { "failed" }) -Detail "checked after the simulation: events arrive only on the one made after accepting")
}

function Invoke-RelativeLiveSection {
    if (-not $script:Rel.Linked) { return }
    Write-Section "Relative flow after the run"
    if (-not $script:State.SimRan) { Skip-Check "Relative flow after the run" "the simulation did not run"; return }
    $topic = $script:State.DeviceTopic
    $measurements = @(Get-StompMessages $script:Rel.LiveStomp $topic "measurement")
    $analyses = @(Get-StompMessages $script:Rel.LiveStomp $topic "analysis")
    [void](Test-Condition "Second account: live measurements of your bracelet" ($measurements.Count -gt 0) -Request $topic -Expected "> 0" -Actual ("" + $measurements.Count + " (you got " + $script:Ev.Measurements.Count + ")"))
    [void](Test-Condition "Second account: live AI analyses (posture)" ($analyses.Count -gt 0) -Request $topic -Expected "> 0" -Actual ("" + $analyses.Count + " (you got " + $script:Ev.Analyses.Count + ")"))
    if ($script:Rel.PendingStomp) {
        $early = @(Get-StompMessages $script:Rel.PendingStomp $topic)
        [void](Test-Condition "Second account: the subscription made before accepting got nothing" ($early.Count -eq 0) -Request $topic -Expected "0 (refused at SUBSCRIBE)" -Actual ("" + $early.Count))
    }

    $dev = $script:State.DeviceSnapshot
    if (-not $dev) { Skip-Check "Second account: fall alert" "no device snapshot"; return }
    $mine = [int](Get-SqlValue ("select count(*) from notifications where device_id = " + $dev.DbId + " and id > " + $dev.NotificationMax + " and recipient_user_id = " + $script:State.UserId))
    if (-not $mine) { Skip-Check "Second account: fall alert" "no fall alert in this run"; return }
    $list = Invoke-Api -Path "/api/v1/notifications?size=20" -Token $script:Rel.AccessToken
    $new = @((Get-Items $list.Data) | Where-Object { [long]$_.id -gt $dev.NotificationMax -and $_.deviceId -eq $script:State.DeviceId })
    [void](Test-Condition "Second account: one fall alert for your bracelet" ($new.Count -eq 1) -Request "GET /api/v1/notifications (second account)" -Expected ("1 new, deviceId " + $script:State.DeviceId) -Actual ("" + $new.Count + " new") -Ms $list.Ms -Detail "the app finds the owner through /relatives/devices and opens /family/{userId}")
    $userTopic = "/topic/users/" + $script:Rel.UserId + "/notifications"
    $live = @(Get-StompMessages $script:Rel.LiveStomp $userTopic)
    [void](Test-Condition "Second account: the alert arrived live on its topic" ($live.Count -ge 1) -Request $userTopic -Expected ">= 1 message" -Actual ("" + $live.Count))
    if ($new.Count) {
        [void](Test-Api "Second account: Mark as seen" -Method PATCH -Path ("/api/v1/notifications/" + $new[0].id + "/read") -Token $script:Rel.AccessToken -Validate { param($r) if ($r.Data.readAt) { Ok ("readAt " + $r.Data.readAt) } else { Bad "readAt not set" } })
    }
}

function Test-UiRelatives {
    if (-not $script:State.UiReady -or -not $script:Rel.Linked) { return }
    Write-Sub "Who can see you"
    $nodes = @(Get-UiNodes)
    $homeNode = Find-UiNode $nodes -Desc "Home" -Lowest
    if ($homeNode) { Invoke-UiTap $homeNode 2000 }
    $hit = Find-UiNodeScrolled { param($n) Find-UiNode $n -Text "Who can see you" } 6
    [void](Test-Condition "UI home: 'Who can see you' row" ($null -ne $hit) -Group "UI" -Request "uiautomator dump (home, scrolled)" -Expected "row shown" -Actual $(if ($hit) { "shown" } else { "not found" }))
    if (-not $hit) { return }
    Invoke-UiTap $hit.Node 2000
    $nodes = @(Get-UiNodes)
    $row = Find-UiNode $nodes -Text $script:Rel.Username
    $since = Find-UiNode $nodes -TextPrefix "Since "
    [void](Test-Condition "UI who can see you: the second account, accepted" ($row -and $since) -Group "UI" -Request "uiautomator dump (Who can see you)" -Expected ($script:Rel.Username + ", Since ...") -Actual $(if ($row) { $script:Rel.Username + $(if ($since) { ", " + $since.GetAttribute("text") } else { ", no 'Since'" }) } else { "not listed" }))
    Save-Screenshot "who-can-see-you"
    $back = Find-UiNode $nodes -Desc "Go back"
    if ($back) { Invoke-UiTap $back 1200 }
}

function Invoke-RelativeCleanup {
    if (-not $script:Rel.Active -or $script:Rel.CleanedUp) { return }
    $script:Rel.CleanedUp = $true
    Write-Section "Relative cleanup"
    if (-not $script:Rel.Linked) {
        $r = Invoke-Api -Method DELETE -Path ("/api/v1/relatives/" + $script:Rel.UserId) -Token $script:State.AccessToken
        Write-Note ("No accepted link; a pending invitation, if any, was cancelled (" + $r.Status + "). The restore removes any leftover row.") "Gray"
        return
    }
    $u = Test-Api "Second account: stop watching you" -Method DELETE -Path ("/api/v1/relatives/users/" + $script:State.UserId) -Token $script:Rel.AccessToken -Expect 204
    if (-not $u.Passed) { return }
    $script:Rel.Linked = $false
    [void](Test-Api "Second account: your bracelets are no longer visible" -Path ("/api/v1/relatives/users/" + $script:State.UserId + "/devices") -Token $script:Rel.AccessToken -Expect 404 -Message "User not found" -Validate { param($r) Ok "its token still says RELATIVE until the next refresh" })
    [void](Test-Api "Your list no longer has the relative" -Path "/api/v1/relatives?size=100" -Validate {
        param($r)
        if ((Find-RelativeRow $r.Data).Count -eq 0) { return Ok "gone" }
        return Bad "still listed"
    })
    $dbRole = Get-SqlValue ("select role from users where id = " + $script:Rel.UserId)
    [void](Test-Condition ("Second account: role back to " + $script:Rel.RoleBefore) ($dbRole -eq $script:Rel.RoleBefore) -Request "SELECT users.role (read-only)" -Expected $script:Rel.RoleBefore -Actual ("" + $dbRole) -Detail "RELATIVE goes back to USER when no accepted link is left")
    [void](Test-Api "Second account: a refreshed token carries the role" -Method POST -Path "/api/v1/auth/refresh" -Body @{ refreshToken = $script:Rel.RefreshToken } -Token "" -Validate {
        param($r)
        $tr = Get-TokenRole ([string](Get-Prop $r.Data "accessToken"))
        if ($tr -eq $script:Rel.RoleBefore) { return Ok ("role " + $tr) }
        return Bad ("role " + $tr)
    })
}

function Invoke-NotificationsSection {
    Write-Section "Notifications"
    [void](Test-Api "My notifications, newest first" -Path "/api/v1/notifications?size=20" -Validate {
        param($r)
        $prev = [long]::MaxValue
        foreach ($n in (Get-Items $r.Data)) {
            if ($n.type -ne "FALL_DETECTED") { return Bad ("type " + $n.type) }
            $t = ConvertTo-EpochMs $n.createdAt
            if ($t -gt $prev) { return Bad "not ordered by createdAt, newest first" }
            $prev = $t
        }
        return Test-Page $r 20
    })
    $u = Test-Api "Unread count" -Path "/api/v1/notifications/unread-count" -Validate { param($r) if ((Has-Prop $r.Data "unreadCount") -and [long]$r.Data.unreadCount -ge 0) { Ok ("" + $r.Data.unreadCount) } else { Bad "unreadCount missing" } }
    if ($u.Passed) { $script:State.UnreadBefore = [long]$u.Data.unreadCount }
    if ($script:DbState.Ready) {
        $dbUnread = Get-SqlValue ("select count(*) from notifications where recipient_user_id = " + $script:State.UserId + " and read_at is null")
        [void](Test-Condition "Unread count matches the database" ([long]$dbUnread -eq $script:State.UnreadBefore) -Request "SELECT notifications (read-only)" -Expected ("" + $script:State.UnreadBefore) -Actual ("" + $dbUnread))
        $script:State.NotificationMaxBefore = [long](Get-SqlValue ("select coalesce(max(id), 0) from notifications where recipient_user_id = " + $script:State.UserId))
    }
    [void](Test-Api "Mark an unknown notification as read" -Method PATCH -Path "/api/v1/notifications/999999999/read" -Expect 404 -Message "Notification not found")
    [void](Test-Api "Notifications without a token" -Path "/api/v1/notifications" -Token "" -Expect 401 -Message "Authentication required")

    Write-Sub "Push token"
    [void](Test-Api "Push token without a token value" -Method POST -Path "/api/v1/notifications/push-tokens" -Body @{ token = ""; platform = "ANDROID" } -Expect 400 -Message "Validation failed" -Validate { param($r) Test-FieldErrors $r @("token") })
    [void](Test-Api "Push token with an unknown platform" -Method POST -Path "/api/v1/notifications/push-tokens" -Body @{ token = "catch-test-x"; platform = "NOKIA" } -Expect 400 -Message "Malformed JSON request body")
    if (-not $script:State.AccountSnapshot) { Skip-Check "Register and remove a test push token" "no database snapshot, so the token row could not be removed afterwards"; return }
    $token = "catch-test-" + [guid]::NewGuid().ToString("N")
    $script:State.PushToken = $token
    $add = Test-Api "Register a test push token" -Method POST -Path "/api/v1/notifications/push-tokens" -Body @{ token = $token; platform = "ANDROID"; deviceName = "test-all.ps1" } -Expect 204
    if ($add.Passed) {
        $row = Get-SqlValue ("select user_id || '|' || active::text || '|' || platform from user_push_tokens where token = " + (Sql-Text $token))
        [void](Test-Condition "Push token stored for you and active" ($row -eq ("" + $script:State.UserId + "|true|ANDROID")) -Request "SELECT user_push_tokens (read-only)" -Expected ("" + $script:State.UserId + "|true|ANDROID") -Actual ("" + $row))
    }
    [void](Test-Api "Remove the test push token" -Method DELETE -Path "/api/v1/notifications/push-tokens" -Body @{ token = $token } -Expect 204)
    $row = Get-SqlValue ("select active from user_push_tokens where token = " + (Sql-Text $token))
    [void](Test-Condition "Removed push token is inactive (row removed by the restore)" ($row -eq "f") -Request "SELECT user_push_tokens (read-only)" -Expected "f" -Actual ("" + $row))
    [void](Test-Api "Remove an unknown push token" -Method DELETE -Path "/api/v1/notifications/push-tokens" -Body @{ token = ("catch-test-" + (New-RandomText 16)) } -Expect 204)
}

function Get-DeviceOnline {
    $r = Invoke-Api -Path ("/api/v1/devices/" + [Uri]::EscapeDataString($script:State.DeviceId)) -Token $script:State.AccessToken
    if ($r.Status -ne 200) { return $null }
    return [bool]$r.Data.online
}

# Waits until the bracelet is offline; asks when it keeps sending (a real bracelet is on)
function Wait-DeviceOffline([int]$MaxSeconds) {
    $sw = [Diagnostics.Stopwatch]::StartNew()
    while ($true) {
        $online = Get-DeviceOnline
        if ($online -eq $false) { return $true }
        if ($sw.Elapsed.TotalSeconds -ge $MaxSeconds) {
            if ($NoPrompt) { return $false }
            $answer = (Read-Host "      Your bracelet is still sending data. Turn it off and press Enter, or type S to skip the simulation").Trim()
            if ($answer -match '^[sS]') { return $false }
            $sw.Restart()
        }
        Start-Sleep -Seconds 1
    }
}

function Save-DeviceSnapshot {
    $d = $script:State.DeviceDbId
    $t0 = Get-SqlValue "select (floor(extract(epoch from now()) / 10) * 10 - 10)::bigint"
    $m = Get-SqlValue ("select coalesce(max(id), 0) || '|' || count(*) from device_measurements where device_id = " + $d)
    $mj = Get-SqlValue ("select replace(coalesce(json_agg(t), '[]'::json)::text, E'\n', ' ') from device_measurements t where device_id = " + $d)
    $a = Get-SqlValue ("select coalesce(max(id), 0) || '|' || count(*) filter (where fall_detected = false) from ai_analyses where device_id = " + $d)
    $aj = Get-SqlValue ("select replace(coalesce(json_agg(t), '[]'::json)::text, E'\n', ' ') from ai_analyses t where device_id = " + $d + " and fall_detected = false")
    $n = Get-SqlValue ("select coalesce(max(id), 0) from notifications where device_id = " + $d)
    $s = $null; $sj = $null
    if ($t0) {
        $s = Get-SqlValue ("select count(*) from device_statistics where device_id = " + $d + " and bucket_start >= to_timestamp(" + $t0 + ")")
        $sj = Get-SqlValue ("select replace(coalesce(json_agg(t), '[]'::json)::text, E'\n', ' ') from device_statistics t where device_id = " + $d + " and bucket_start >= to_timestamp(" + $t0 + ")")
    }
    if ($null -in @($t0, $m, $mj, $a, $aj, $n, $s, $sj)) {
        Add-Result FAIL "Bracelet snapshot for the restore" -Detail "a snapshot query failed; the simulation is skipped"
        return $false
    }
    $mp = $m.Split("|"); $ap = $a.Split("|")
    $script:State.DeviceSnapshot = @{
        DbId = $d; T0 = [long]$t0; MeasurementMax = [long]$mp[0]; MeasurementCount = [long]$mp[1]; MeasurementJson = $mj
        AnalysisMax = [long]$ap[0]; AnalysisKeptCount = [long]$ap[1]; AnalysisJson = $aj; NotificationMax = [long]$n
        StatisticsCount = [long]$s; StatisticsJson = $sj
    }
    Add-Result PASS "Bracelet snapshot for the restore" -Request "SELECT device_measurements, ai_analyses, notifications, device_statistics (read-only)" -Detail ("" + $mp[1] + " measurement(s), " + $ap[1] + " analyses without a fall, " + $s + " statistics bucket(s) since the snapshot time")
    return $true
}

function Invoke-RealtimeSection {
    Write-Section "Realtime"
    $bad = Open-Stomp -Token "invalid.jwt.token" -Label "invalid"
    if ($bad.Error) {
        Add-Result FAIL "WebSocket handshake" -Request ("GET " + $script:Cfg.WsUrl) -Detail $bad.Error
        Skip-Check "Realtime" "no WebSocket connection; the live checks are skipped"
        return
    }
    $f = Wait-StompFrame $bad @("ERROR", "CONNECTED") 5000
    [void](Test-Condition "CONNECT with an invalid token is refused" ($f -and $f.Command -eq "ERROR" -and $f.Headers["message"] -eq "Authentication required") -Request ("STOMP CONNECT " + $script:Cfg.WsUrl) -Expected "ERROR `"Authentication required`"" -Actual $(if ($f) { $f.Command + " `"" + $f.Headers["message"] + "`"" } else { "no frame in 5 s" }))
    Close-Stomp $bad
    $none = Open-Stomp -Token "" -Label "no token"
    $f = Wait-StompFrame $none @("ERROR", "CONNECTED") 5000
    [void](Test-Condition "CONNECT without a token is refused" ($f -and $f.Command -eq "ERROR" -and $f.Headers["message"] -eq "Authentication required") -Request "STOMP CONNECT (no Authorization)" -Expected "ERROR `"Authentication required`"" -Actual $(if ($f) { $f.Command + " `"" + $f.Headers["message"] + "`"" } else { "no frame in 5 s" }))
    Close-Stomp $none

    $main = Open-Stomp -Token $script:State.AccessToken -Label "main"
    $main.IsMain = $true
    $f = Wait-StompFrame $main @("ERROR", "CONNECTED") 5000
    $connected = Test-Condition "CONNECT with your token" ($f -and $f.Command -eq "CONNECTED") -Request "STOMP CONNECT (Bearer)" -Expected "CONNECTED" -Actual $(if ($f) { $f.Command + " version " + $f.Headers["version"] } else { "no frame in 5 s" })
    if (-not $connected) { Close-Stomp $main; Skip-Check "Live events" "no STOMP connection"; return }
    $script:MainStomp = $main
    $foreignDevice = $script:State.ForeignDeviceId
    if (-not $foreignDevice) { $foreignDevice = "catch-test-" + (New-RandomText) }
    $foreignUser = $script:State.ForeignUserId
    if (-not $foreignUser) { $foreignUser = $script:State.UserId + 1000000 }
    $script:State.ForeignTopics = @(("/topic/devices/" + $foreignDevice), ("/topic/users/" + $foreignUser + "/notifications"))
    $sent = (Send-StompFrame $main "SUBSCRIBE" ([ordered]@{ id = "sub-device"; destination = $script:State.DeviceTopic; ack = "auto" })) -and
            (Send-StompFrame $main "SUBSCRIBE" ([ordered]@{ id = "sub-user"; destination = $script:State.UserTopic; ack = "auto" })) -and
            (Send-StompFrame $main "SUBSCRIBE" ([ordered]@{ id = "sub-foreign-device"; destination = $script:State.ForeignTopics[0]; ack = "auto" })) -and
            (Send-StompFrame $main "SUBSCRIBE" ([ordered]@{ id = "sub-foreign-user"; destination = $script:State.ForeignTopics[1]; ack = "auto" }))
    [void](Test-Condition "Subscribe to your bracelet, your notifications and two foreign topics" $sent -Request ("SUBSCRIBE " + $script:State.DeviceTopic + ", " + $script:State.UserTopic + ", " + ($script:State.ForeignTopics -join ", ")) -Expected "frames sent" -Actual $(if ($sent) { "sent" } else { "send failed" }) -Detail "foreign subscriptions must be dropped silently; checked at the end: no events from them")
    [void](Send-StompFrame $main "SEND" ([ordered]@{ destination = "/app/test"; "content-type" = "application/json" }) "{}")
    $err = Wait-StompFrame $main @("ERROR") 1500
    [void](Test-Condition "SEND to /app is dropped and the connection stays open" ((-not $err) -and $main.Socket.State -eq [System.Net.WebSockets.WebSocketState]::Open) -Request "STOMP SEND /app/test" -Expected "no ERROR, socket open" -Actual $(if ($err) { "ERROR " + $err.Headers["message"] } else { "socket " + $main.Socket.State }))

    Write-Sub "Event after an action"
    $reasons = @()
    if (-not $script:State.AccountSnapshot -or -not $script:State.DeviceDbId) { $reasons += "no database snapshot" }
    if (-not $script:State.MqttOk -or -not $script:State.PubOk) { $reasons += "no MQTT" }
    if ($SkipSimulation) { $reasons += "-SkipSimulation" }
    if ($reasons.Count) { Skip-Check "Live measurement after one MQTT message" ($reasons -join ", "); return }
    if (-not (Wait-DeviceOffline 12)) { Skip-Check "Live measurement after one MQTT message" "the bracelet keeps sending; turn it off for the changing checks"; $script:State.BraceletBusy = $true; return }
    if (-not (Save-DeviceSnapshot)) { return }
    $ts = Get-NowMs
    $json = '{"ts":' + $ts + ',"deviceId":"' + $script:State.DeviceId + '","accelX":0.000,"accelY":0.000,"accelZ":0.000,"gyroX":0.00,"gyroY":0.00,"gyroZ":0.00,"heartRate":77,"spo2":99.0}'
    $countBefore = $script:Ev.Measurements.Count
    $pub = Send-OneMeasurement $json
    $hit = $null; $sw = [Diagnostics.Stopwatch]::StartNew()
    while (-not $hit -and $sw.ElapsedMilliseconds -lt 6000) {
        Receive-StompFrames $main
        for ($i = $countBefore; $i -lt $script:Ev.Measurements.Count; $i++) {
            if ((ConvertTo-EpochMs $script:Ev.Measurements[$i].Data.measuredAt) -eq $ts) { $hit = $script:Ev.Measurements[$i] }
        }
        Start-Sleep -Milliseconds 100
    }
    $ok = $hit -and [int]$hit.Data.heartRate -eq 77 -and [double]$hit.Data.spo2 -eq 99
    [void](Test-Condition "One MQTT message arrives as a live measurement" $ok -Request ("mosquitto_pub devices/" + $script:State.DeviceId + "/measurements -> " + $script:State.DeviceTopic) -Expected "measurement event, ts and values as sent" -Actual $(if ($hit) { "heartRate " + $hit.Data.heartRate + ", spo2 " + $hit.Data.spo2 + ", after " + ($hit.At - $ts) + " ms" } elseif ($pub.ExitCode -ne 0) { "mosquitto_pub exit " + $pub.ExitCode + " " + (Shorten $pub.Err 100) } else { "no event in 6 s" }))
    $st = @($script:Ev.Statuses | Where-Object { $_.At -ge $ts -and $_.Data.online -eq $true })
    [void](Test-Condition "Offline bracelet sends a live status: online" ($st.Count -gt 0) -Request $script:State.DeviceTopic -Expected "status { online: true }" -Actual $(if ($st.Count) { "online, lastSeen " + $st[0].Data.lastSeen } else { "no status event" }))
}

# ---------------------------------------------------------------------------
# Recorded motion (ai/data/raw/hifd_filtered.csv) and the AI pre-check
# ---------------------------------------------------------------------------
function Read-Dataset([string]$Path) {
    $recs = New-Object System.Collections.ArrayList
    $reader = New-Object System.IO.StreamReader -ArgumentList $Path
    try {
        $header = $reader.ReadLine().Split(",")
        $ix = @{}
        for ($i = 0; $i -lt $header.Count; $i++) { $ix[$header[$i].Trim()] = $i }
        foreach ($c in @("subject", "scenario", "ax", "ay", "az", "droll", "dpitch", "dyaw")) { if (-not $ix.ContainsKey($c)) { throw ("dataset column missing: " + $c) } }
        $iS = $ix["subject"]; $iC = $ix["scenario"]; $cols = @($ix["ax"], $ix["ay"], $ix["az"], $ix["droll"], $ix["dpitch"], $ix["dyaw"])
        $counts = @{ walk = 0; bed = 0; fall = 0; other = 0 }
        $cur = $null
        while ($null -ne ($line = $reader.ReadLine())) {
            $f = $line.Split(",")
            $key = $f[$iS] + "|" + $f[$iC]
            if (-not $cur -or $cur.Key -ne $key) {
                if ($cur) {
                    [void]$recs.Add($cur)
                    $kind = "other"
                    if ($cur.Scenario -eq "walk") { $kind = "walk" } elseif ($cur.Scenario -eq "bed") { $kind = "bed" } elseif ($cur.Scenario -like "fall*") { $kind = "fall" }
                    $counts[$kind]++
                    if ($counts.walk -ge 4 -and $counts.bed -ge 4 -and $counts.fall -ge 8 -and $counts.other -ge 6) { $cur = $null; break }
                }
                $cur = @{ Key = $key; Subject = $f[$iS]; Scenario = $f[$iC]; Samples = (New-Object 'System.Collections.Generic.List[double[]]') }
            }
            $s = New-Object double[] 6
            for ($k = 0; $k -lt 6; $k++) {
                $digits = 2
                if ($k -lt 3) { $digits = 3 }
                $s[$k] = [Math]::Round([double]::Parse($f[$cols[$k]], $Inv), $digits)
            }
            $cur.Samples.Add($s)
        }
        if ($cur) { [void]$recs.Add($cur) }
    } finally { $reader.Dispose() }
    return ,$recs
}

function Get-Slice($Samples, [int]$Start, [int]$Count) {
    $arr = New-Object 'double[][]' $Count
    for ($i = 0; $i -lt $Count; $i++) { $arr[$i] = $Samples[$Start + $i] }
    return ,$arr
}

function Join-Slices($A, $B) {
    $arr = New-Object 'double[][]' ($A.Count + $B.Count)
    for ($i = 0; $i -lt $A.Count; $i++) { $arr[$i] = $A[$i] }
    for ($i = 0; $i -lt $B.Count; $i++) { $arr[$A.Count + $i] = $B[$i] }
    return ,$arr
}

function Get-AccelNorm($S) { return [Math]::Sqrt($S[0] * $S[0] + $S[1] * $S[1] + $S[2] * $S[2]) }

function Get-AiVerdict($Samples, [int]$Start, [string]$Key) {
    $cacheKey = $Key + "|" + $Start
    if ($script:AiCache.ContainsKey($cacheKey)) { return $script:AiCache[$cacheKey] }
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.Append('{"records":[')
    for ($i = 0; $i -lt $AiWindow; $i++) {
        $s = $Samples[$Start + $i]
        if ($i) { [void]$sb.Append(",") }
        [void]$sb.Append('{"ax":').Append((Format-Inv $s[0] "0.000")).Append(',"ay":').Append((Format-Inv $s[1] "0.000")).Append(',"az":').Append((Format-Inv $s[2] "0.000"))
        [void]$sb.Append(',"droll":').Append((Format-Inv $s[3] "0.00")).Append(',"dpitch":').Append((Format-Inv $s[4] "0.00")).Append(',"dyaw":').Append((Format-Inv $s[5] "0.00")).Append("}")
    }
    [void]$sb.Append('],"bpm":80}')
    $r = Invoke-Http -Method POST -Url ($script:Cfg.AiUrl + "/analyze") -Text $sb.ToString() -TimeoutMs 10000
    $v = @{ Ok = ($r.Status -eq 200 -and $null -ne $r.Data); Activity = ""; Fall = $false; P = 0.0; Error = $r.Error }
    if ($v.Ok) { $v.Activity = [string]$r.Data.activity; $v.Fall = [bool]$r.Data.fall_detected; $v.P = [double]$r.Data.fall_probability }
    $script:AiCache[$cacheKey] = $v
    return $v
}

# Every window inside the segment must be the expected activity without a fall
function Test-SteadySegment($Samples, [string]$Key, [string]$Expected) {
    $maxP = 0.0
    for ($s = 0; $s -le $Samples.Count - $AiWindow; $s++) {
        $v = Get-AiVerdict $Samples $s $Key
        if (-not $v.Ok) { return @{ Pass = $false; Detail = ("AI request failed: " + $v.Error); Fatal = $true } }
        if ($v.Fall -or $v.Activity -ne $Expected) { return @{ Pass = $false; Detail = ("window " + $s + ": " + $v.Activity + ", fall " + $v.Fall) } }
        if ($v.P -gt $maxP) { $maxP = $v.P }
    }
    return @{ Pass = $true; Detail = ("" + ($Samples.Count - $AiWindow + 1) + " windows " + $Expected + ", highest fall p " + (Format-Inv $maxP "0.000")) }
}

# Every window that can be the last one analysed (start N-112 .. N-75) holds the impact and is a fall >= 0.75
function Test-FallSegment($Samples, [string]$Key) {
    $n = $Samples.Count
    $minP = 1.0
    for ($s = $n - $AiWindow - $AiMinNew + 1; $s -le $n - $AiWindow; $s++) {
        $v = Get-AiVerdict $Samples $s $Key
        if (-not $v.Ok) { return @{ Pass = $false; Detail = ("AI request failed: " + $v.Error); Fatal = $true } }
        if (-not $v.Fall -or $v.P -lt $NotifyThreshold) { return @{ Pass = $false; Detail = ("window " + $s + ": " + $v.Activity + ", p " + (Format-Inv $v.P "0.000")) } }
        if ($v.P -lt $minP) { $minP = $v.P }
    }
    return @{ Pass = $true; Detail = ("" + $AiMinNew + " windows with the impact are falls, lowest p " + (Format-Inv $minP "0.000")) }
}

function Get-Candidates($Recs, [string]$Kind, [int]$N) {
    $list = New-Object System.Collections.ArrayList
    foreach ($rec in $Recs) {
        $len = $rec.Samples.Count
        if ($len -lt $N) { continue }
        if ($Kind -eq "walking" -and $rec.Scenario -eq "walk") {
            foreach ($f in @(0.4, 0.2, 0.6)) { $st = [int](($len - $N) * $f); [void]$list.Add(@{ Label = ("subject " + $rec.Subject + " walk @" + $st); Samples = (Get-Slice $rec.Samples $st $N) }) }
        } elseif ($Kind -eq "lying" -and $rec.Scenario -eq "bed") {
            foreach ($f in @(0.0, 0.3, 0.6)) { $st = [int](($len - $N) * $f); [void]$list.Add(@{ Label = ("subject " + $rec.Subject + " bed @" + $st); Samples = (Get-Slice $rec.Samples $st $N) }) }
        } elseif ($Kind -eq "fall" -and $rec.Scenario -like "fall*") {
            $impact = 0; $best = -1.0
            for ($i = 0; $i -lt $len; $i++) { $a = Get-AccelNorm $rec.Samples[$i]; if ($a -gt $best) { $best = $a; $impact = $i } }
            $st = $impact - ($N - 56)
            if ($st -ge 0 -and $st + $N -le $len) { [void]$list.Add(@{ Label = ("subject " + $rec.Subject + " " + $rec.Scenario + " @" + $st); Samples = (Get-Slice $rec.Samples $st $N) }) }
        } elseif ($Kind -eq "still" -and $rec.Scenario -notlike "fall*") {
            $run = 0
            for ($i = 0; $i -lt $len; $i++) {
                $s = $rec.Samples[$i]
                $quiet = (Get-AccelNorm $s) -lt 0.25 -and [Math]::Abs($s[3]) -lt 25 -and [Math]::Abs($s[4]) -lt 25 -and [Math]::Abs($s[5]) -lt 25
                if ($quiet) { $run++ } else { $run = 0 }
                if ($run -ge $N) { $st = $i - $N + 1; [void]$list.Add(@{ Label = ("subject " + $rec.Subject + " " + $rec.Scenario + " quiet @" + $st); Samples = (Get-Slice $rec.Samples $st $N) }); break }
            }
        }
    }
    return ,$list
}

function Select-Segment([string]$Kind, $Candidates, [string]$Expected) {
    foreach ($c in ($Candidates | Select-Object -First 6)) {
        if ($Kind -eq "fall") { $t = Test-FallSegment $c.Samples $c.Label } else { $t = Test-SteadySegment $c.Samples $c.Label $Expected }
        if ($t.Fatal) { return @{ Error = $t.Detail } }
        if ($t.Pass) { return @{ Samples = $c.Samples; Label = $c.Label; Expected = $Expected; Detail = $t.Detail } }
        Write-Detail ($Kind + ": " + $c.Label + " rejected (" + $t.Detail + ")")
    }
    return $null
}

# Scans whole recordings every 10 windows, finds a stretch where the model keeps the expected activity
# and then checks every window of that stretch (Test-SteadySegment). Used when the fixed candidates fail.
function Find-ScannedSegment($Recs, [string]$Kind, [string]$Expected, [int]$N) {
    $step = 10
    $needed = [int][Math]::Ceiling(($N - $AiWindow) / $step) + 1
    $tried = 0
    foreach ($rec in $Recs) {
        $match = ($Kind -eq "lying" -and $rec.Scenario -eq "bed") -or ($Kind -eq "walking" -and $rec.Scenario -eq "walk") -or ($Kind -eq "still" -and $rec.Scenario -notlike "fall*")
        $len = $rec.Samples.Count
        if (-not $match -or $len -lt $N) { continue }
        $key = "scan " + $rec.Key
        $run = 0
        for ($s = 0; $s -le $len - $AiWindow; $s += $step) {
            $v = Get-AiVerdict $rec.Samples $s $key
            if (-not $v.Ok) { return @{ Error = ("AI request failed: " + $v.Error) } }
            if ($v.Activity -eq $Expected -and -not $v.Fall) { $run++ } else { $run = 0 }
            if ($run -lt $needed) { continue }
            $start = $s - ($run - 1) * $step
            if ($start + $N -le $len -and $tried -lt 10) {
                $tried++
                $label = "subject " + $rec.Subject + " " + $rec.Scenario + " @" + $start + " (scan)"
                $seg = Get-Slice $rec.Samples $start $N
                $t = Test-SteadySegment $seg $label $Expected
                if ($t.Fatal) { return @{ Error = $t.Detail } }
                if ($t.Pass) { return @{ Samples = $seg; Label = $label; Expected = $Expected; Detail = $t.Detail } }
                Write-Detail ($Kind + ": " + $label + " rejected (" + $t.Detail + ")")
            }
            $run = $needed - 1
        }
    }
    return $null
}

function Build-Phases($Recs, [int]$N) {
    $segments = @{}
    $wanted = @(@("walking", "walking"), @("still", "still"), @("lying", "lie_getup_transition"), @("fall", "fall"))
    foreach ($w in $wanted) {
        $kind = $w[0]
        $cands = Get-Candidates $Recs $kind $N
        $pick = Select-Segment $kind $cands $w[1]
        if ($pick -and $pick.Error) { Add-Result FAIL "AI pre-check" -Detail $pick.Error; return $null }
        if (-not $pick -and $kind -ne "fall") {
            Write-Detail ($kind + ": scanning whole recordings for a stable stretch...")
            $pick = Find-ScannedSegment $Recs $kind $w[1] $N
            if ($pick -and $pick.Error) { Add-Result FAIL "AI pre-check" -Detail $pick.Error; return $null }
        }
        if (-not $pick -and $kind -eq "lying") {
            foreach ($c in ($cands | Select-Object -First 6)) {
                $v = Get-AiVerdict $c.Samples 0 $c.Label
                if ($v.Ok -and -not $v.Fall) {
                    $t = Test-SteadySegment $c.Samples $c.Label $v.Activity
                    if ($t.Pass) { $pick = @{ Samples = $c.Samples; Label = $c.Label; Expected = $v.Activity; Detail = $t.Detail }; break }
                }
            }
            if ($pick) { Add-Result INFO "AI pre-check: lying" -Detail ("no bed segment is lie_getup_transition in every window; using " + $pick.Label + " = " + $pick.Expected) }
        }
        if (-not $pick) {
            Add-Result FAIL ("AI pre-check: " + $kind) -Request ("POST " + $script:Cfg.AiUrl + "/analyze (every window)") -Detail ("none of " + $cands.Count + " recorded segments is stable for the model; the simulation is skipped")
            return $null
        }
        if ($kind -ne "lying" -or $pick.Expected -eq "lie_getup_transition") {
            Add-Result PASS ("AI pre-check: " + $kind + " = " + $pick.Expected + " in every possible window") -Request ("POST " + $script:Cfg.AiUrl + "/analyze") -Detail ($pick.Label + "; " + $pick.Detail)
        }
        $segments[$kind] = $pick
    }
    foreach ($pair in @(@("walking", "still"), @("still", "lying"))) {
        $joined = Join-Slices $segments[$pair[0]].Samples $segments[$pair[1]].Samples
        $falls = 0
        for ($s = $N - $AiWindow + 1; $s -lt $N; $s++) { $v = Get-AiVerdict $joined $s ($pair[0] + "+" + $pair[1]); if ($v.Fall) { $falls++ } }
        [void](Test-Condition ("AI pre-check: no fall across " + $pair[0] + " -> " + $pair[1]) ($falls -eq 0) -Request "mixed windows" -Expected "0 falls" -Actual ("" + $falls + " fall window(s)") -InfoOnFail -Detail $(if ($falls) { "a fall alert may come before the fall phase" } else { "" }))
    }
    $plan = @(
        @{ Name = "walking"; Seg = "walking"; Hr = 96; Spo2 = 98 },
        @{ Name = "still"; Seg = "still"; Hr = 70; Spo2 = 97 },
        @{ Name = "lying"; Seg = "lying"; Hr = 62; Spo2 = 96 },
        @{ Name = "fall"; Seg = "fall"; Hr = 110; Spo2 = 95 },
        @{ Name = "recovery"; Seg = "still"; Hr = 84; Spo2 = 96 },
        @{ Name = "second fall"; Seg = "fall"; Hr = 112; Spo2 = 94 }
    )
    $phases = New-Object System.Collections.ArrayList
    foreach ($p in $plan) {
        $seg = $segments[$p.Seg]
        [void]$phases.Add(@{ Name = $p.Name; Hr = $p.Hr; Spo2 = $p.Spo2; Samples = $seg.Samples; Expected = $seg.Expected; IsFall = ($p.Seg -eq "fall"); Posture = $PostureLabels[$seg.Expected] })
    }
    return ,$phases
}

function New-PublishItems($Phases) {
    $items = New-Object System.Collections.ArrayList
    for ($p = 0; $p -lt $Phases.Count; $p++) {
        $ph = $Phases[$p]
        foreach ($s in $ph.Samples) {
            $rest = ',"deviceId":"' + $script:State.DeviceId + '","accelX":' + (Format-Inv $s[0] "0.000") + ',"accelY":' + (Format-Inv $s[1] "0.000") + ',"accelZ":' + (Format-Inv $s[2] "0.000") +
                    ',"gyroX":' + (Format-Inv $s[3] "0.00") + ',"gyroY":' + (Format-Inv $s[4] "0.00") + ',"gyroZ":' + (Format-Inv $s[5] "0.00") +
                    ',"heartRate":' + $ph.Hr + ',"spo2":' + (Format-Inv $ph.Spo2 "0.0") + '}'
            [void]$items.Add(@{ Phase = $p; Rest = $rest })
        }
    }
    return ,$items
}

function Start-Publisher($Items) {
    $topic = "devices/" + $script:State.DeviceId + "/measurements"
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $script:Cfg.MosquittoPub
    $psi.Arguments = Join-Arguments @("-h", $script:Cfg.MqttHost, "-p", [string]$script:Cfg.MqttPort, "-t", $topic, "-q", "1", "-i", ("catch-test-" + (New-RandomText 6)), "-l")
    $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true
    $psi.RedirectStandardInput = $true; $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true
    $proc = New-Object System.Diagnostics.Process
    $proc.StartInfo = $psi
    [void]$proc.Start()
    $errTask = $proc.StandardError.ReadToEndAsync()
    [void]$proc.StandardOutput.ReadToEndAsync()
    Start-Sleep -Milliseconds 800
    if ($proc.HasExited) { return ("mosquitto_pub exited: " + (Shorten $errTask.Result 200)) }
    $writer = $proc.StandardInput
    $writer.NewLine = "`n"
    $writer.AutoFlush = $true
    $sync = [hashtable]::Synchronized(@{ Stop = $false; Done = $false; SentCount = 0; LastTs = 0; Error = $null
                                         Sent = [System.Collections.ArrayList]::Synchronized((New-Object System.Collections.ArrayList)) })
    $ps = [PowerShell]::Create()
    [void]$ps.AddScript($PublisherScript).AddArgument($writer).AddArgument($Items).AddArgument(1000.0 / $script:Cfg.Rate).AddArgument($sync)
    $script:Publisher = @{ Process = $proc; Writer = $writer; PowerShell = $ps; Handle = $ps.BeginInvoke(); Sync = $sync; ErrTask = $errTask }
    return ""
}

function Get-PhaseTs([int]$Phase, [int]$N, [switch]$Last) {
    $sent = $script:Publisher.Sync.Sent
    $i = $Phase * $N
    if ($Last) { $i = $Phase * $N + $N - 1 }
    if ($sent.Count -le $i) { return $null }
    return [long]$sent[$i].Ts
}

function Test-PhaseMidpoint($Phase, [string]$Enc) {
    $d = Invoke-Api -Path ("/api/v1/devices/" + $Enc) -Token $script:State.AccessToken
    $l = Invoke-Api -Path ("/api/v1/devices/" + $Enc + "/measurements/latest") -Token $script:State.AccessToken
    $ok = $d.Status -eq 200 -and $d.Data.online -eq $true -and $l.Status -eq 200 -and [int]$l.Data.heartRate -eq $Phase.Hr -and [double]$l.Data.spo2 -eq $Phase.Spo2
    [void](Test-Condition ($Phase.Name + ": online, latest reading is the phase's (" + $Phase.Hr + " bpm, " + $Phase.Spo2 + " %)") $ok -Request ("GET /api/v1/devices/" + $Enc + " + /measurements/latest") -Expected ("online true, " + $Phase.Hr + " bpm, " + $Phase.Spo2 + " %") -Actual ("online " + $d.Data.online + ", " + $l.Data.heartRate + " bpm, " + $l.Data.spo2 + " %") -Ms ($d.Ms + $l.Ms))
}

function Write-SimProgress($Phases, [int]$N, [long]$StartMs) {
    $count = $script:Publisher.Sync.SentCount
    if ($count -le 0) { return }
    $p = [Math]::Min([int][Math]::Floor(($count - 1) / $N), $Phases.Count - 1)
    $ph = $Phases[$p]
    $ai = "-"
    if ($script:Ev.Analyses.Count) { $last = $script:Ev.Analyses[$script:Ev.Analyses.Count - 1].Data; $ai = [string]$last.activity + " p=" + (Format-Inv ([double]$last.fallProbability) "0.00") }
    $elapsed = ((Get-NowMs) - $StartMs) / 1000.0
    $line = (Format-Inv $elapsed "0.0").PadLeft(6) + "s  " + $ph.Name.PadRight(12) + " sent " + ("" + ($count - $p * $N)).PadLeft(4) + "/" + $N +
            "  hr " + ("" + $ph.Hr).PadLeft(3) + "  spo2 " + $ph.Spo2 + "   live: " + ("" + $script:Ev.Measurements.Count).PadLeft(5) + " readings " + ("" + $script:Ev.Analyses.Count).PadLeft(3) +
            " analyses " + $script:Ev.Notifications.Count + " alerts   ai: " + $ai
    Write-Host ("      " + $line) -ForegroundColor DarkGray
}

function Test-UiBackgroundPush([int]$Baseline) {
    $sw = [Diagnostics.Stopwatch]::StartNew(); $count = $Baseline
    while ($sw.ElapsedMilliseconds -lt 15000) {
        $count = Get-FallPushCount
        if ($count -gt $Baseline) { break }
        Start-Sleep -Milliseconds 1000
    }
    if ($count -le $Baseline) {
        $status = ""
        if ($script:Ev.Notifications.Count) { $status = Get-SqlValue ("select push_status from notifications where id = " + [long]$script:Ev.Notifications[0].Data.id) }
        if ($status -eq "SENT") { Add-Result FAIL "UI fall: system notification while the app is in the background" -Group "UI" -Request "dumpsys notification" -Expected "'Possible fall detected'" -Actual "none in 15 s" -Detail "FCM accepted the push (push_status SENT), but the emulator shows no notification" }
        else { Add-Result SKIP "UI fall: system notification while the app is in the background" -Group "UI" -Detail ("no push for this emulator (push_status " + $status + "): Firebase not configured or the app has no active push token") }
        Start-App
        [void](Open-UiDevicePage)
        return
    }
    Add-Result PASS "UI fall: system notification while the app is in the background" -Group "UI" -Request "dumpsys notification" -Expected "'Possible fall detected'" -Actual "shown" -Ms $sw.ElapsedMilliseconds
    [void](Invoke-Adb @("shell", "cmd", "statusbar", "expand-notifications") 8000)
    Start-Sleep -Milliseconds 1200
    Save-Screenshot "fall-push"
    $nodes = @(Get-UiNodes)
    $n = Find-UiNode $nodes -Text "Possible fall detected"
    if ($n) { Invoke-UiTap $n 3500 }
    $nodes = @(Get-UiNodes)
    $opened = (Find-UiNode $nodes -Text "My bracelet") -and (Find-UiNode $nodes -Text $script:State.DeviceId)
    [void](Test-Condition "UI fall: tapping the push opens the bracelet screen" ([bool]$opened) -Group "UI" -Request "tap notification" -Expected ("'My bracelet' " + $script:State.DeviceId) -Actual $(if ($opened) { "opened" } else { "not opened" }))
    if (-not $opened) { [void](Invoke-Adb @("shell", "cmd", "statusbar", "collapse") 8000); Start-App; [void](Open-UiDevicePage) }
    Save-Screenshot "fall-opened"
}

function Invoke-SimulationSection {
    Write-Section "Simulation run"
    $reasons = @()
    if ($SkipSimulation) { $reasons += "-SkipSimulation" }
    if (-not $script:State.DeviceSnapshot) { $reasons += "no bracelet snapshot (database, MQTT or a quiet bracelet), so the run could not be restored" }
    if (-not $script:State.AiOk) { $reasons += "AI server not reachable" }
    if (-not $script:State.MqttOk -or -not $script:State.PubOk) { $reasons += "MQTT not available" }
    if (-not $script:MainStomp) { $reasons += "no STOMP connection" }
    $n = [int][Math]::Round($script:Cfg.Rate * $script:Cfg.PhaseSeconds)
    if ($n -lt ($AiWindow + $AiMinNew)) { $reasons += ("Rate x PhaseSeconds = " + $n + "; a clean AI window needs at least " + ($AiWindow + $AiMinNew) + " readings per phase") }
    if (-not (Test-Path -LiteralPath $DatasetFile)) { $reasons += ("dataset not found: " + $DatasetFile) }
    if ($reasons.Count) { Skip-Check "Simulation run" ($reasons -join "; "); return }

    Write-Sub "Recorded motion and AI pre-check"
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $recs = Read-Dataset $DatasetFile
    Write-Note ("" + $recs.Count + " recordings read in " + $sw.ElapsedMilliseconds + " ms; checking every window the server can analyse...")
    $phases = Build-Phases $recs $n
    if (-not $phases) { Skip-Check "Simulation run" "no stable recorded segments"; return }
    Write-Note ("AI pre-check: " + $script:AiCache.Count + " windows in " + ([int]$sw.Elapsed.TotalSeconds) + " s")

    Write-Sub "Run"
    if (-not (Wait-DeviceOffline 15)) { Skip-Check "Simulation run" "the bracelet is online; the simulated data would mix with real data"; return }
    $enc = [Uri]::EscapeDataString($script:State.DeviceId)
    if ($script:State.UiReady -and -not (Open-UiDevicePage)) { Add-Result FAIL "UI: open the bracelet screen" -Group "UI" -Detail "the bracelet is not on the home screen of the app" }
    $items = New-PublishItems $phases
    $e = Start-Publisher $items
    if ($e) { Add-Result FAIL "Start the MQTT publisher" -Detail $e; return }
    $script:State.Sim = @{ Phases = $phases; N = $n; StartMs = (Get-NowMs); AnalysesSeenAt = @{}; FirstStatusIndex = $script:Ev.Statuses.Count }
    $sim = $script:State.Sim
    $sync = $script:Publisher.Sync
    $midDone = @{}; $uiDone = @{}; $homePressed = $false; $bgDone = $false; $pushBaseline = 0
    $lastProgress = 0
    Write-Note ("" + $items.Count + " readings, " + $phases.Count + " phases, one MQTT connection")

    while (-not $sync.Done -and -not $sync.Error) {
        Receive-StompFrames $script:MainStomp
        $count = $sync.SentCount
        $p = 0
        if ($count -gt 0) { $p = [Math]::Min([int][Math]::Floor(($count - 1) / $n), $phases.Count - 1) }
        for ($q = 0; $q -le $p; $q++) {
            if (-not $midDone[$q] -and $count -ge $q * $n + [int]($n / 2)) {
                $midDone[$q] = $true
                if ($count -lt ($q + 1) * $n - 10) { Test-PhaseMidpoint $phases[$q] $enc }
                else { Skip-Check ($phases[$q].Name + ": online and latest reading") "the main thread was busy (UI) during this phase" }
            }
        }
        if ($script:State.UiReady -and $p -le 2 -and -not $uiDone[$p]) {
            $first = Get-PhaseTs $p $n
            $clean = @($script:Ev.Analyses | Where-Object { $first -and (ConvertTo-EpochMs $_.Data.windowStartAt) -ge $first })
            if ($clean.Count) {
                $uiDone[$p] = $true
                Start-Sleep -Milliseconds 800
                Test-UiDeviceScreen -Label $phases[$p].Name -Posture $phases[$p].Posture -HeartRate $phases[$p].Hr -Spo2 $phases[$p].Spo2 -Online $true -Shot ("phase-" + $phases[$p].Name)
            }
        }
        if ($script:State.UiReady -and $p -eq 3 -and -not $homePressed) {
            $homePressed = $true
            $pushBaseline = Get-FallPushCount
            [void](Invoke-Adb @("shell", "input", "keyevent", "3") 8000)
            Start-Sleep -Milliseconds 800
            [void](Test-Condition "UI fall: the app is in the background before the fall" (-not (Test-AppForeground)) -Group "UI" -Request "input keyevent HOME" -Expected "not in the foreground" -Actual "checked with dumpsys activity")
        }
        if ($homePressed -and -not $bgDone -and ($script:Ev.Notifications.Count -or $count -ge 4 * $n + [int]($n / 2))) {
            $bgDone = $true
            Test-UiBackgroundPush $pushBaseline
        }
        if ((Get-NowMs) - $lastProgress -ge 1000) { $lastProgress = Get-NowMs; Write-SimProgress $phases $n $sim.StartMs }
        Start-Sleep -Milliseconds 100
    }
    if ($sync.Error) { Add-Result FAIL "MQTT publisher" -Detail $sync.Error }
    $sim.Sent = @($sync.Sent)
    $sim.LastTs = $sync.LastTs
    $sim.StopMs = Get-NowMs
    Stop-Publisher
    Start-Prober
    $script:State.SimRan = $true

    # The last analysis comes within about a second after the last reading
    $seen = $script:Ev.Analyses.Count; $quietSince = Get-NowMs; $sw = [Diagnostics.Stopwatch]::StartNew()
    while ($sw.ElapsedMilliseconds -lt 4000) {
        Receive-StompFrames $script:MainStomp
        if ($script:Ev.Analyses.Count -ne $seen) { $seen = $script:Ev.Analyses.Count; $quietSince = Get-NowMs }
        if ((Get-NowMs) - $quietSince -ge 1500) { break }
        Start-Sleep -Milliseconds 100
    }
    if ($script:State.UiReady) {
        $left = $sim.LastTs + $OnlineThresholdMs - (Get-NowMs)
        $last = $phases[$phases.Count - 1]
        if ($left -gt 2500) { Test-UiDeviceScreen -Label "second fall (held after the last reading)" -Posture $last.Posture -HeartRate $last.Hr -Spo2 $last.Spo2 -Online $true -Fallen -Shot "phase-second-fall" }
        else { Skip-Check "UI second fall" "less than 2.5 s left before the bracelet goes offline" "UI" }
    }
    Test-SimulationResults
}

function Test-SimulationResults {
    $sim = $script:State.Sim
    $n = $sim.N; $phases = $sim.Phases
    Write-Sub "Results per phase"
    $enc = [Uri]::EscapeDataString($script:State.DeviceId)
    $all = Invoke-Api -Path ("/api/v1/devices/" + $enc + "/analyses?size=300") -Token $script:State.AccessToken
    $runAnalyses = @((Get-Items $all.Data) | Where-Object { [long]$_.id -gt $script:State.DeviceSnapshot.AnalysisMax } | Sort-Object { [long]$_.id })
    $sim.Analyses = $runAnalyses
    $liveIds = @{}
    foreach ($ev in $script:Ev.Analyses) { $liveIds[[string]$ev.Data.id] = $true }
    for ($p = 0; $p -lt $phases.Count; $p++) {
        $ph = $phases[$p]
        $sent = @($sim.Sent | Where-Object { $_.Phase -eq $p })
        [void](Test-Condition ($ph.Name + ": readings sent") ($sent.Count -eq $n) -Request "mosquitto_pub -l" -Expected ("" + $n) -Actual ("" + $sent.Count))
        if (-not $sent.Count) { continue }
        $first = [long]$sent[0].Ts; $last = [long]$sent[$sent.Count - 1].Ts
        $events = @($script:Ev.Measurements | Where-Object { $t = ConvertTo-EpochMs $_.Data.measuredAt; $t -ge $first -and $t -le $last })
        $wrong = @($events | Where-Object { [int]$_.Data.heartRate -ne $ph.Hr -or [double]$_.Data.spo2 -ne $ph.Spo2 })
        [void](Test-Condition ($ph.Name + ": every reading stored and sent live, values as sent") ($events.Count -eq $sent.Count -and $wrong.Count -eq 0) -Request $script:State.DeviceTopic -Expected ("" + $sent.Count + " measurement events, " + $ph.Hr + " bpm / " + $ph.Spo2 + " %") -Actual ("" + $events.Count + " events, " + $wrong.Count + " with other values"))
        $clean = @($runAnalyses | Where-Object { (ConvertTo-EpochMs $_.windowStartAt) -ge $first -and (ConvertTo-EpochMs $_.windowEndAt) -le $last })
        $acts = (@($clean | ForEach-Object { [string]$_.activity + "/" + (Format-Inv ([double]$_.fallProbability) "0.00") }) -join ", ")
        if ($ph.IsFall) {
            $falls = @($clean | Where-Object { $_.fallDetected -eq $true -and [double]$_.fallProbability -ge $NotifyThreshold })
            [void](Test-Condition ($ph.Name + ": AI detects the fall (p >= " + $NotifyThreshold + ")") ($falls.Count -gt 0) -Request "GET /analyses (windows inside the phase)" -Expected "at least one fall >= 0.75" -Actual $(if ($clean.Count) { $acts } else { "no clean window" }))
            $ph.FallAnalyses = $falls
        } else {
            $okA = $clean.Count -gt 0 -and @($clean | Where-Object { $_.activity -ne $ph.Expected -or $_.fallDetected -eq $true }).Count -eq 0
            [void](Test-Condition ($ph.Name + ": AI activity " + $ph.Expected + " in every clean window, no fall") $okA -Request "GET /analyses (windows inside the phase)" -Expected ($ph.Expected + ", fall false") -Actual $(if ($clean.Count) { $acts } else { "no clean window" }))
        }
        $missingLive = @($clean | Where-Object { -not $liveIds.ContainsKey([string]$_.id) })
        [void](Test-Condition ($ph.Name + ": analyses sent live") ($clean.Count -gt 0 -and $missingLive.Count -eq 0) -Request $script:State.DeviceTopic -Expected "analysis event for each" -Actual ("" + ($clean.Count - $missingLive.Count) + " of " + $clean.Count))
    }
    $startStatus = @($script:Ev.Statuses | Select-Object -Skip $sim.FirstStatusIndex | Where-Object { $_.Data.online -eq $true })
    [void](Test-Condition "Live status online when the run starts" ($startStatus.Count -gt 0) -Request $script:State.DeviceTopic -Expected "status { online: true }" -Actual $(if ($startStatus.Count) { "after " + ($startStatus[0].At - $sim.StartMs) + " ms" } else { "none" }))
}

function Invoke-BackgroundSection {
    Write-Section "Background results"
    $sim = $script:State.Sim
    if (-not $script:State.SimRan) { Skip-Check "Background results" "the simulation did not run"; return }
    Receive-StompFrames $script:MainStomp
    $fallPhase = $sim.Phases[3]; $second = $sim.Phases[5]
    $firstFall = @($sim.Analyses | Where-Object { $_.fallDetected -eq $true -and [double]$_.fallProbability -ge $NotifyThreshold } | Select-Object -First 1)
    $list = Invoke-Api -Path "/api/v1/notifications?size=20" -Token $script:State.AccessToken
    $new = @((Get-Items $list.Data) | Where-Object { [long]$_.id -gt $script:State.NotificationMaxBefore })
    if (-not $firstFall.Count) { Skip-Check "Fall notification" "the AI reported no fall >= 0.75 in this run"; return }
    $fa = $firstFall[0]
    [void](Test-Condition "Exactly one fall notification for you" ($new.Count -eq 1) -Request "GET /api/v1/notifications" -Expected "1 new (cooldown 60 s)" -Actual ("" + $new.Count + " new") -Ms $list.Ms)
    if (-not $new.Count) { return }
    $nt = $new[$new.Count - 1]
    $fieldsOk = $nt.type -eq "FALL_DETECTED" -and $nt.title -eq "Possible fall detected" -and $nt.message -eq ("Possible fall detected for " + $script:State.DeviceId) -and
                $nt.deviceId -eq $script:State.DeviceId -and [long]$nt.aiAnalysisId -eq [long]$fa.id -and [double]$nt.fallProbability -eq [double]$fa.fallProbability -and $null -eq $nt.readAt -and
                (ConvertTo-EpochMs $nt.detectedAt) -eq (ConvertTo-EpochMs $fa.analyzedAt)
    [void](Test-Condition "Notification fields match the first fall analysis" $fieldsOk -Request "notification vs analysis" -Expected ("FALL_DETECTED, analysis " + $fa.id + ", p " + $fa.fallProbability + ", unread") -Actual ("" + $nt.type + ", analysis " + $nt.aiAnalysisId + ", p " + $nt.fallProbability + ", readAt " + $nt.readAt + ", '" + $nt.message + "'"))
    $live = @($script:Ev.Notifications | Where-Object { [long]$_.Data.id -eq [long]$nt.id })
    [void](Test-Condition "Notification arrived live on your topic" ($live.Count -eq 1) -Request $script:State.UserTopic -Expected "1 message" -Actual $(if ($live.Count) { "after " + ($live[0].At - (ConvertTo-EpochMs $nt.createdAt)) + " ms" } else { "none" }))
    $u = Invoke-Api -Path "/api/v1/notifications/unread-count" -Token $script:State.AccessToken
    [void](Test-Condition "Unread count went up by one" ([long]$u.Data.unreadCount -eq $script:State.UnreadBefore + 1) -Request "GET /api/v1/notifications/unread-count" -Expected ("" + ($script:State.UnreadBefore + 1)) -Actual ("" + $u.Data.unreadCount) -Ms $u.Ms)
    $recipients = Get-SqlValue ("select count(*) from notifications where ai_analysis_id = " + [long]$fa.id)
    [void](Test-Condition "Notification for you and every accepted relative" ([int]$recipients -eq 1 + $script:State.AcceptedRelatives) -Request "SELECT notifications (read-only)" -Expected ("" + (1 + $script:State.AcceptedRelatives)) -Actual ("" + $recipients))

    $status = $null; $sw = [Diagnostics.Stopwatch]::StartNew()
    while ($sw.ElapsedMilliseconds -lt 25000) {
        $status = Get-SqlValue ("select email_status || '|' || push_status || '|' || realtime_status from notifications where id = " + [long]$nt.id)
        if ($status -and $status -notmatch "PENDING") { break }
        Start-Sleep -Seconds 1
    }
    $parts = ([string]$status).Split("|")
    if ($parts.Count -lt 3) { Add-Result FAIL "Delivery status" -Detail "no row" ; return }
    [void](Test-Condition "Delivered over WebSocket" ($parts[2] -eq "SENT") -Request "notifications.realtime_status" -Expected "SENT" -Actual $parts[2])
    [void](Test-Condition "Delivered by e-mail" ($parts[0] -eq "SENT") -Request "notifications.email_status" -Expected "SENT" -Actual $parts[0] -Ms $sw.ElapsedMilliseconds -Detail $(if ($parts[0] -eq "FAILED") { "SMTP failed (SUPPORT_EMAIL / APP_PASSWORD)" } else { "" }))
    if ($parts[1] -eq "SENT") { Add-Result PASS "Delivered by push (FCM)" -Request "notifications.push_status" -Expected "SENT" -Actual "SENT" }
    elseif ($parts[1] -eq "SKIPPED") { Add-Result SKIP "Delivered by push (FCM)" -Detail "push_status SKIPPED: FIREBASE_CREDENTIALS_PATH is not set on the server" }
    elseif ($parts[1] -eq "FAILED") { Add-Result INFO "Delivered by push (FCM)" -Request "notifications.push_status" -Expected "SENT" -Actual "FAILED" -Detail "no active push token for your account (open the app on a phone) or an FCM error in the server log" }
    else { Add-Result FAIL "Delivered by push (FCM)" -Request "notifications.push_status" -Expected "SENT" -Actual $parts[1] }

    $createdMs = ConvertTo-EpochMs $nt.createdAt
    $later = @($sim.Analyses | Where-Object { $_.fallDetected -eq $true -and [double]$_.fallProbability -ge $NotifyThreshold -and [long]$_.id -ne [long]$fa.id -and ((ConvertTo-EpochMs $_.analyzedAt) - $createdMs) -lt $CooldownSeconds * 1000 })
    if ($later.Count) { [void](Test-Condition "Cooldown: later falls within 60 s create no notification" ($new.Count -eq 1) -Request "analyses vs notifications" -Expected "1 notification" -Actual ("" + $new.Count + " notification(s), " + $later.Count + " later fall(s) within 60 s")) }
    else { Add-Result INFO "Cooldown: later falls within 60 s create no notification" -Detail "no second fall >= 0.75 within 60 s, so the cooldown was not exercised" }
    Write-Note ("Where the alert shows: Alerts screen of the app (notification " + $nt.id + "), a system push when the app is in the background, an e-mail to " + $script:State.Email + ".") "White"
    Write-Note "Only the first fall alerts: the second one is inside the 60 s cooldown. With the app open, a push only refreshes the Alerts badge (no system pop-up)." "White"
    Write-Note "The restore at the end deletes the alerts of this run, so the Alerts screen no longer lists them afterwards." "White"

    if ($script:State.UiReady) {
        $nodes = @(Get-UiNodes)
        $tab = Find-UiNode $nodes -DescPrefix "Alerts"
        $want = "Alerts"; if ([long]$u.Data.unreadCount -gt 0) { $want = "Alerts, " + $u.Data.unreadCount + " unread" }
        [void](Test-Condition "UI alerts: badge shows the unread count" ($tab -and $tab.GetAttribute("content-desc") -eq $want) -Group "UI" -Request "uiautomator dump (bottom tab)" -Expected $want -Actual $(if ($tab) { $tab.GetAttribute("content-desc") } else { "no tab" }))
        if ($tab) {
            Invoke-UiTap $tab 2000
            $nodes = @(Get-UiNodes)
            $row = Find-UiNode $nodes -DescPrefix ("Possible fall detected, " + $script:State.DeviceId + ", ")
            [void](Test-Condition "UI alerts: the new alert is on top and unread" ($row -and $row.GetAttribute("content-desc").EndsWith(", unread")) -Group "UI" -Request "uiautomator dump (Alerts screen)" -Expected ("Possible fall detected, " + $script:State.DeviceId + ", ..., unread") -Actual $(if ($row) { $row.GetAttribute("content-desc") } else { "not found" }))
            Save-Screenshot "alerts"
        }
    }

    $m = Test-Api "Mark the notification as read" -Method PATCH -Path ("/api/v1/notifications/" + $nt.id + "/read") -Validate { param($r) if ($r.Data.readAt -and [long]$r.Data.id -eq [long]$nt.id) { Ok ("readAt " + $r.Data.readAt) } else { Bad "readAt not set" } }
    if ($m.Passed) {
        $first = $m.Data.readAt
        [void](Test-Api "Marking again keeps the first readAt" -Method PATCH -Path ("/api/v1/notifications/" + $nt.id + "/read") -Validate {
            param($r)
            # The first answer carries Instant.now() (100 ns on Windows), the stored value has microseconds (PostgreSQL)
            $diff = Get-InstantDiffMicros $first $r.Data.readAt
            if ($null -eq $diff) { return Bad ("readAt '" + $r.Data.readAt + "' is not a date") }
            if ($diff -gt 1) { return Bad ("readAt changed to " + $r.Data.readAt + " (" + $diff + " us later)") }
            if ($r.Data.readAt -ne $first) { return Ok ("same instant; the first answer had more digits (" + $first + ") than the stored value (" + $r.Data.readAt + ")") }
            return Ok "unchanged"
        })
    }
    [void](Test-Api "Unread count is back" -Path "/api/v1/notifications/unread-count" -Validate { param($r) if ([long]$r.Data.unreadCount -eq $script:State.UnreadBefore) { Ok ("" + $r.Data.unreadCount) } else { Bad ("" + $r.Data.unreadCount + ", expected " + $script:State.UnreadBefore) } })
}

function Invoke-AfterRunSection {
    Write-Section "After the run"
    $sim = $script:State.Sim
    if (-not $script:State.SimRan) { Skip-Check "After the run" "the simulation did not run"; return }
    $enc = [Uri]::EscapeDataString($script:State.DeviceId)
    $phases = $sim.Phases; $last = $phases[$phases.Count - 1]
    $lastSent = $sim.Sent[$sim.Sent.Count - 1]

    $falls = Invoke-Api -Path ("/api/v1/devices/" + $enc + "/analyses?fallsOnly=true&size=100") -Token $script:State.AccessToken
    $fallIds = @{}; foreach ($a in (Get-Items $falls.Data)) { $fallIds[[string]$a.id] = $true }
    $runFalls = @($sim.Analyses | Where-Object { $_.fallDetected -eq $true })
    $missing = @($runFalls | Where-Object { -not $fallIds.ContainsKey([string]$_.id) })
    [void](Test-Condition "Falls of the run are in fallsOnly=true" ($runFalls.Count -gt 0 -and $missing.Count -eq 0) -Request ("GET /api/v1/devices/" + $enc + "/analyses?fallsOnly=true") -Expected ("" + $runFalls.Count + " fall analyses") -Actual ("" + ($runFalls.Count - $missing.Count) + " found") -Ms $falls.Ms)
    $latestA = Invoke-Api -Path ("/api/v1/devices/" + $enc + "/analyses/latest") -Token $script:State.AccessToken
    $maxId = 0; if ($sim.Analyses.Count) { $maxId = [long]$sim.Analyses[$sim.Analyses.Count - 1].id }
    [void](Test-Condition "Latest analysis is the last of the run" ([long]$latestA.Data.id -eq $maxId) -Request ("GET /api/v1/devices/" + $enc + "/analyses/latest") -Expected ("id " + $maxId) -Actual ("id " + $latestA.Data.id + ", " + $latestA.Data.activity) -Ms $latestA.Ms)
    $liveIds = @{}; foreach ($ev in $script:Ev.Analyses) { $liveIds[[string]$ev.Data.id] = $true }
    $notLive = @($sim.Analyses | Where-Object { -not $liveIds.ContainsKey([string]$_.id) })
    [void](Test-Condition "Every analysis of the run was sent live" ($notLive.Count -eq 0) -Request $script:State.DeviceTopic -Expected ("" + $sim.Analyses.Count) -Actual ("" + ($sim.Analyses.Count - $notLive.Count)))

    $ms = Invoke-Api -Path ("/api/v1/devices/" + $enc + "/measurements?limit=120") -Token $script:State.AccessToken
    $items = @(Get-Items $ms.Data)
    $newest = $null; if ($items.Count) { $newest = $items[0] }
    $okM = $items.Count -eq $RetentionCount -and (Test-MeasurementOrder $items) -and (ConvertTo-EpochMs $newest.measuredAt) -eq [long]$lastSent.Ts -and @($items | Where-Object { [int]$_.heartRate -ne $last.Hr }).Count -eq 0
    [void](Test-Condition "History: the newest 120 readings are the last phase's, newest first" $okM -Request ("GET /api/v1/devices/" + $enc + "/measurements?limit=120") -Expected ("120 items, newest ts " + $lastSent.Ts + ", all " + $last.Hr + " bpm") -Actual ("" + $items.Count + " items, newest ts " + (ConvertTo-EpochMs $newest.measuredAt)) -Ms $ms.Ms)
    $lm = Invoke-Api -Path ("/api/v1/devices/" + $enc + "/measurements/latest") -Token $script:State.AccessToken
    $sample = $last.Samples[$last.Samples.Count - 1]
    $okL = (ConvertTo-EpochMs $lm.Data.measuredAt) -eq [long]$lastSent.Ts -and [double]$lm.Data.accelX -eq $sample[0] -and [double]$lm.Data.gyroZ -eq $sample[5] -and [int]$lm.Data.heartRate -eq $last.Hr
    [void](Test-Condition "Latest measurement is the last reading sent" $okL -Request ("GET /api/v1/devices/" + $enc + "/measurements/latest") -Expected ("ts " + $lastSent.Ts + ", accelX " + $sample[0] + ", gyroZ " + $sample[5]) -Actual ("ts " + (ConvertTo-EpochMs $lm.Data.measuredAt) + ", accelX " + $lm.Data.accelX + ", gyroZ " + $lm.Data.gyroZ) -Ms $lm.Ms)

    $st = Invoke-Api -Path ("/api/v1/devices/" + $enc + "/statistics?minutes=5") -Token $script:State.AccessToken
    $runStart = [long]([Math]::Floor($sim.Sent[0].Ts / $BucketMs) * $BucketMs)
    $byBucket = @{}
    foreach ($s in $sim.Sent) {
        $b = [long]([Math]::Floor($s.Ts / $BucketMs) * $BucketMs)
        if (-not $byBucket.ContainsKey($b)) { $byBucket[$b] = @{ N = 0; Hr = 0.0; Sp = 0.0 } }
        $bucket = $byBucket[$b]
        $bucket.N = $bucket.N + 1
        $bucket.Hr = $bucket.Hr + $phases[$s.Phase].Hr
        $bucket.Sp = $bucket.Sp + $phases[$s.Phase].Spo2
    }
    $bad = 0; $checked = 0
    foreach ($p in @($st.Data.points)) {
        $b = ConvertTo-EpochMs $p.start
        if ($b -lt $runStart -or -not $byBucket.ContainsKey($b)) { continue }
        $exp = $byBucket[$b]; $checked++
        if ([int]$p.heartRateSamples -ne $exp.N -or [int]$p.spo2Samples -ne $exp.N -or [Math]::Abs([double]$p.heartRateAverage - $exp.Hr / $exp.N) -gt 1e-6 -or [Math]::Abs([double]$p.spo2Average - $exp.Sp / $exp.N) -gt 1e-6) { $bad++ }
    }
    [void](Test-Condition "Statistics: every 10 s bucket of the run matches the readings sent" ($checked -eq $byBucket.Count -and $bad -eq 0) -Request ("GET /api/v1/devices/" + $enc + "/statistics?minutes=5") -Expected ("" + $byBucket.Count + " buckets, samples and averages as sent") -Actual ("" + $checked + " buckets found, " + $bad + " different") -Ms $st.Ms)

    $second = [DateTime]::UtcNow.Second
    if ($second -lt 3) { Start-Sleep -Seconds (3 - $second) }
    $old = Get-SqlValue ("select count(*) from device_measurements where device_id = " + $script:State.DeviceDbId + " and received_at < date_trunc('minute', now())")
    if ($null -ne $old) { [void](Test-Condition "Retention: at most 120 readings older than the last cleanup (every minute)" ([int]$old -le $RetentionCount) -Request "SELECT device_measurements (read-only)" -Expected "<= 120" -Actual ("" + $old)) }

    Write-Sub "Online -> offline"
    $sw = [Diagnostics.Stopwatch]::StartNew()
    while (-not $script:Prober.State.Done -and $sw.ElapsedMilliseconds -lt 26000) { Receive-StompFrames $script:MainStomp; Start-Sleep -Milliseconds 200 }
    Receive-StompFrames $script:MainStomp
    $lastSeen = ConvertTo-EpochMs $lm.Data.receivedAt
    $ps = $script:Prober.State
    if ($ps.OfflineAt) {
        $after = $ps.OfflineAt - $lastSeen
        [void](Test-Condition "API reports offline 10 s after the last reading" ($after -ge $OnlineThresholdMs - 100 -and $after -le $OnlineThresholdMs + 1200) -Request ("GET /api/v1/devices/" + $enc + " every 200 ms") -Expected "10.0 - 11.2 s" -Actual ((Format-Inv ($after / 1000.0) "0.00") + " s (" + $ps.Polls + " polls)"))
    } else { Add-Result FAIL "API reports offline 10 s after the last reading" -Detail ("still online after 25 s " + $ps.Error) }
    # DeviceOnlineTracker checks every 2 s, so the event can come up to threshold + interval after the last reading
    $deadline = $lastSeen + $OnlineThresholdMs + $TrackerIntervalMs + 1500
    $off = @()
    while ($true) {
        Receive-StompFrames $script:MainStomp
        $off = @($script:Ev.Statuses | Where-Object { $_.Data.online -eq $false -and $_.At -ge $sim.StopMs - 1000 })
        if ($off.Count -or (Get-NowMs) -ge $deadline) { break }
        Start-Sleep -Milliseconds 200
    }
    if ($off.Count) {
        $after = $off[0].At - $lastSeen
        $sameSeen = [Math]::Abs((ConvertTo-EpochMs $off[0].Data.lastSeen) - $lastSeen) -le 1
        [void](Test-Condition "Live status offline within the tracker interval" ($after -ge $OnlineThresholdMs - 100 -and $after -le $OnlineThresholdMs + $TrackerIntervalMs + 1000 -and $sameSeen) -Request $script:State.DeviceTopic -Expected "10.0 - 13.0 s, lastSeen = last reading" -Actual ((Format-Inv ($after / 1000.0) "0.00") + " s, lastSeen " + $off[0].Data.lastSeen))
    } else { Add-Result FAIL "Live status offline within the tracker interval" -Request $script:State.DeviceTopic -Detail "no offline status event" }

    $leaks = @($script:Ev.Other | Where-Object { $script:State.ForeignTopics -contains $_.Destination })
    $foreignActive = ""
    if ($script:State.ForeignDeviceId) { $foreignActive = Get-SqlValue ("select count(*) from device_measurements m join devices d on d.id = m.device_id where d.device_id = " + (Sql-Text $script:State.ForeignDeviceId) + " and m.received_at >= to_timestamp(" + ($sim.StartMs / 1000) + ")") }
    [void](Test-Condition "No events from the foreign subscriptions" ($leaks.Count -eq 0) -Request ($script:State.ForeignTopics -join ", ") -Expected "0 events" -Actual ("" + $leaks.Count) -Detail $(if ($foreignActive) { "the foreign bracelet stored " + $foreignActive + " reading(s) meanwhile" } else { "" }))
}

function Get-StatisticsLabel($Data, [string]$Metric, [int]$Minutes) {
    $s = Get-Prop $Data $Metric
    $label = "Heart rate"; $unit = "bpm"
    if ($Metric -eq "spo2") { $label = "Blood oxygen"; $unit = "%" }
    return ($label + ", last " + $Minutes + " minutes: minimum " + (Round-Js ([double]$s.min)) + ", average " + (Round-Js ([double]$s.average)) + ", maximum " + (Round-Js ([double]$s.max)) + " " + $unit)
}

function Invoke-UiSection {
    Write-Section "UI"
    if (-not $script:State.UiReady) { Skip-Check "UI" $(if ($Adb) { "the app on the emulator is not ready (see Services)" } else { "run with -Adb" }); return }
    if (-not $script:State.SimRan) { Skip-Check "UI after the run" "the simulation did not run"; return }
    $sim = $script:State.Sim
    $last = $sim.Phases[$sim.Phases.Count - 1]
    $enc = [Uri]::EscapeDataString($script:State.DeviceId)
    $nodes = @(Get-UiNodes)
    $homeNode = Find-UiNode $nodes -Desc "Home" -Lowest
    if ($homeNode) { Invoke-UiTap $homeNode 2000 }
    $nodes = @(Get-UiNodes)
    $item = Find-UiNode $nodes -DescPrefix ($script:State.DeviceId + ", ")
    [void](Test-Condition "UI home: bracelet shown as last seen" ($item -and $item.GetAttribute("content-desc").StartsWith($script:State.DeviceId + ", Last seen")) -Request "uiautomator dump (home)" -Expected ($script:State.DeviceId + ", Last seen ...") -Actual $(if ($item) { $item.GetAttribute("content-desc") } else { "not found" }))
    Save-Screenshot "home-after"
    if (-not (Open-UiDevicePage)) { Add-Result FAIL "UI: open the bracelet screen" -Detail "not reachable from the home screen"; return }
    Test-UiDeviceScreen -Label "offline after the run" -Posture $last.Posture -HeartRate $last.Hr -Spo2 $last.Spo2 -Online $false -Shot "offline"

    Write-Sub "Trends"
    $hrLive = "Heart rate, last 120 readings: minimum " + $last.Hr + ", average " + $last.Hr + ", maximum " + $last.Hr + " bpm"
    $hit = Find-UiNodeScrolled { param($n) Find-UiNode $n -DescPrefix "Heart rate, last" }
    [void](Test-Condition "UI trend live: heart rate of the last 120 readings" ($hit -and $hit.Node.GetAttribute("content-desc") -eq $hrLive) -Request "uiautomator dump (chart)" -Expected $hrLive -Actual $(if ($hit) { $hit.Node.GetAttribute("content-desc") } else { "chart not found" }))
    Save-Screenshot "trend-live-heart"
    $sp = Round-Js $last.Spo2
    $spLive = "Blood oxygen, last 120 readings: minimum " + $sp + ", average " + $sp + ", maximum " + $sp + " %"
    $nodes = @(Get-UiNodes)
    $tab = Find-UiNode $nodes -Text "Blood oxygen" -Lowest
    if ($tab) { Invoke-UiTap $tab 1500 }
    $nodes = @(Get-UiNodes)
    $chart = Find-UiNode $nodes -DescPrefix "Blood oxygen, last"
    [void](Test-Condition "UI trend live: blood oxygen of the last 120 readings" ($chart -and $chart.GetAttribute("content-desc") -eq $spLive) -Request "tap 'Blood oxygen' + dump" -Expected $spLive -Actual $(if ($chart) { $chart.GetAttribute("content-desc") } else { "chart not found" }))
    Save-Screenshot "trend-live-oxygen"
    $tab = Find-UiNode $nodes -Text "Heart rate" -Lowest
    if ($tab) { Invoke-UiTap $tab 1200 }

    foreach ($period in @(@("10 min", 10), @("30 min", 30), @("1 h", 60))) {
        $minutes = $period[1]
        $before = Invoke-Api -Path ("/api/v1/devices/" + $enc + "/statistics?minutes=" + $minutes) -Token $script:State.AccessToken
        $nodes = @(Get-UiNodes)
        $chip = Find-UiNode $nodes -Text $period[0]
        if (-not $chip) { Add-Result FAIL ("UI trend " + $period[0] + ": statistics") -Group "UI" -Detail "period chip not found"; continue }
        Invoke-UiTap $chip 2500
        $nodes = @(Get-UiNodes)
        $afterApi = Invoke-Api -Path ("/api/v1/devices/" + $enc + "/statistics?minutes=" + $minutes) -Token $script:State.AccessToken
        $chart = Find-UiNode $nodes -DescPrefix "Heart rate, last"
        $shown = ""; if ($chart) { $shown = $chart.GetAttribute("content-desc") }
        $e1 = Get-StatisticsLabel $before.Data "heartRate" $minutes
        $e2 = Get-StatisticsLabel $afterApi.Data "heartRate" $minutes
        [void](Test-Condition ("UI trend " + $period[0] + ": heart rate summary equals the API") ($shown -eq $e1 -or $shown -eq $e2) -Group "UI" -Request ("tap '" + $period[0] + "' + dump; GET statistics?minutes=" + $minutes) -Expected $e2 -Actual $(if ($shown) { $shown } else { "chart not found" }) -Detail "compared with the API right before the tap and right after the dump")
        Save-Screenshot ("trend-" + $minutes + "min")
    }
    $nodes = @(Get-UiNodes)
    $liveChip = Find-UiNode $nodes -Text "Live"
    if ($liveChip) { Invoke-UiTap $liveChip 800 }
}

# ===========================================================================
# Restore (the only database write) and cleanup
# ===========================================================================
function Get-RestoreSql {
    $q = '$catch$'
    $lines = New-Object System.Collections.ArrayList
    $dev = $script:State.DeviceSnapshot
    if ($dev) {
        $d = $dev.DbId
        [void]$lines.Add("DELETE FROM notifications WHERE device_id = " + $d + " AND id > " + $dev.NotificationMax + ";")
        [void]$lines.Add("DELETE FROM ai_analyses WHERE device_id = " + $d + " AND id > " + $dev.AnalysisMax + ";")
        [void]$lines.Add("INSERT INTO ai_analyses SELECT * FROM json_populate_recordset(NULL::ai_analyses, " + $q + $dev.AnalysisJson + $q + ") ON CONFLICT DO NOTHING;")
        [void]$lines.Add("DELETE FROM device_measurements WHERE device_id = " + $d + " AND id > " + $dev.MeasurementMax + ";")
        [void]$lines.Add("INSERT INTO device_measurements SELECT * FROM json_populate_recordset(NULL::device_measurements, " + $q + $dev.MeasurementJson + $q + ") ON CONFLICT DO NOTHING;")
        [void]$lines.Add("DELETE FROM device_statistics WHERE device_id = " + $d + " AND bucket_start >= to_timestamp(" + $dev.T0 + ");")
        [void]$lines.Add("INSERT INTO device_statistics SELECT * FROM json_populate_recordset(NULL::device_statistics, " + $q + $dev.StatisticsJson + $q + ") ON CONFLICT DO NOTHING;")
    }
    if ($script:State.PushToken) { [void]$lines.Add("DELETE FROM user_push_tokens WHERE token = " + $q + $script:State.PushToken + $q + ";") }
    $acc = $script:State.AccountSnapshot
    if ($acc) {
        $u = $acc.UserId
        [void]$lines.Add("UPDATE users SET password = " + $q + $acc.PasswordHash + $q + " WHERE id = " + $u + ";")
        [void]$lines.Add("DELETE FROM refresh_tokens WHERE user_id = " + $u + ";")
        [void]$lines.Add("INSERT INTO refresh_tokens SELECT * FROM json_populate_recordset(NULL::refresh_tokens, " + $q + $acc.RefreshJson + $q + ");")
        [void]$lines.Add("DELETE FROM verification_codes WHERE user_id = " + $u + ";")
        [void]$lines.Add("INSERT INTO verification_codes SELECT * FROM json_populate_recordset(NULL::verification_codes, " + $q + $acc.CodesJson + $q + ");")
    }
    $rel = $script:Rel.Snapshot
    if ($rel -and $acc) {
        $ru = $rel.UserId
        [void]$lines.Add("DELETE FROM user_relatives WHERE user_id = " + $acc.UserId + " AND relative_id = " + $ru + ";")
        [void]$lines.Add("UPDATE users SET role = " + $q + $rel.Role + $q + " WHERE id = " + $ru + ";")
        [void]$lines.Add("DELETE FROM refresh_tokens WHERE user_id = " + $ru + ";")
        [void]$lines.Add("INSERT INTO refresh_tokens SELECT * FROM json_populate_recordset(NULL::refresh_tokens, " + $q + $rel.RefreshJson + $q + ");")
    }
    return ($lines -join "`n")
}

function Test-Restore {
    $q = '$catch$'
    $dev = $script:State.DeviceSnapshot; $acc = $script:State.AccountSnapshot; $late = $false
    if ($dev) {
        $d = $dev.DbId
        $v = Get-SqlValue ("select (select count(*) from device_measurements where device_id = $d and id > " + $dev.MeasurementMax + ") || '|' || (select count(*) from device_measurements where device_id = $d and id <= " + $dev.MeasurementMax + ") || '|' || (select count(*) from ai_analyses where device_id = $d and id > " + $dev.AnalysisMax + ") || '|' || (select count(*) from ai_analyses where device_id = $d and id <= " + $dev.AnalysisMax + " and fall_detected = false) || '|' || (select count(*) from notifications where device_id = $d and id > " + $dev.NotificationMax + ") || '|' || (select count(*) from device_statistics where device_id = $d and bucket_start >= to_timestamp(" + $dev.T0 + "))")
        $p = ([string]$v).Split("|")
        if ($p.Count -ge 6) {
            $late = [int]$p[0] -gt 0 -or [int]$p[2] -gt 0 -or [int]$p[4] -gt 0
            [void](Test-Condition "Measurements back as before the run" ([int]$p[0] -eq 0 -and [int]$p[1] -eq $dev.MeasurementCount) -Request "SELECT device_measurements (read-only)" -Expected ("0 new, " + $dev.MeasurementCount + " earlier") -Actual ("" + $p[0] + " new, " + $p[1] + " earlier"))
            [void](Test-Condition "AI analyses and notifications of the run removed" ([int]$p[2] -eq 0 -and [int]$p[3] -eq $dev.AnalysisKeptCount -and [int]$p[4] -eq 0) -Request "SELECT ai_analyses, notifications (read-only)" -Expected ("0 new analyses, " + $dev.AnalysisKeptCount + " earlier, 0 new notifications") -Actual ("" + $p[2] + " new analyses, " + $p[3] + " earlier, " + $p[4] + " new notifications"))
            [void](Test-Condition "Statistics buckets back as before the run" ([int]$p[5] -eq $dev.StatisticsCount) -Request "SELECT device_statistics (read-only)" -Expected ("" + $dev.StatisticsCount) -Actual ("" + $p[5]))
        } else { Add-Result FAIL "Bracelet data back as before the run" -Detail "verification query failed" }
    }
    if ($script:State.PushToken) {
        $c = Get-SqlValue ("select count(*) from user_push_tokens where token = " + (Sql-Text $script:State.PushToken))
        [void](Test-Condition "Test push token removed" ($c -eq "0") -Request "SELECT user_push_tokens (read-only)" -Expected "0" -Actual ("" + $c))
    }
    if ($acc) {
        $u = $acc.UserId
        $v = Get-SqlValue ("select ((select password from users where id = $u) = " + $q + $acc.PasswordHash + $q + ")::text || '|' || coalesce((select string_agg(token, ',' order by id) from refresh_tokens where user_id = $u), '') || '|' || (select count(*) from verification_codes where user_id = $u)")
        $p = ([string]$v).Split("|")
        if ($p.Count -ge 3) {
            $want = (@($acc.RefreshTokens.Split(",") | Where-Object { $_ }) | Sort-Object) -join ","
            $have = (@($p[1].Split(",") | Where-Object { $_ }) | Sort-Object) -join ","
            [void](Test-Condition "Password hash, refresh token and codes back as before" ($p[0] -eq "true" -and $want -eq $have -and [int]$p[2] -eq $acc.CodeCount) -Request "SELECT users, refresh_tokens, verification_codes (read-only)" -Expected ("same hash, same refresh token(s), " + $acc.CodeCount + " code(s)") -Actual ("hash " + $(if ($p[0] -eq "true") { "same" } else { "different" }) + ", refresh token " + $(if ($want -eq $have) { "same" } else { "different" }) + ", " + $p[2] + " code(s)") -Detail "the app keeps its session")
        } else { Add-Result FAIL "Account back as before" -Detail "verification query failed" }
    }
    $rel = $script:Rel.Snapshot
    if ($rel -and $acc) {
        $ru = $rel.UserId
        $v = Get-SqlValue ("select (select count(*) from user_relatives where user_id = " + $acc.UserId + " and relative_id = $ru) || '|' || (select role from users where id = $ru) || '|' || coalesce((select string_agg(token, ',' order by id) from refresh_tokens where user_id = $ru), '')")
        $p = ([string]$v).Split("|")
        if ($p.Count -ge 3) {
            $want = (@($rel.RefreshTokens.Split(",") | Where-Object { $_ }) | Sort-Object) -join ","
            $have = (@($p[2].Split(",") | Where-Object { $_ }) | Sort-Object) -join ","
            [void](Test-Condition "Second account: no link, role and refresh token as before" ($p[0] -eq "0" -and $p[1] -eq $rel.Role -and $want -eq $have) -Request "SELECT user_relatives, users, refresh_tokens (read-only)" -Expected ("0 links, role " + $rel.Role + ", same refresh token") -Actual ("" + $p[0] + " link(s), role " + $p[1] + ", refresh token " + $(if ($want -eq $have) { "same" } else { "different" })) -Detail "its app keeps its session")
        } else { Add-Result FAIL "Second account back as before" -Detail "verification query failed" }
    }
    return $late
}

function Invoke-Restore {
    if ($script:RestoreDone) { return }
    $script:RestoreDone = $true
    if (-not $script:State.AccountSnapshot -and -not $script:State.DeviceSnapshot -and -not $script:State.PushToken) { return }
    Write-Section "Restore database"
    if (-not $script:DbState.Ready) { Add-Result FAIL "Restore" -Detail "the database is not reachable any more; nothing was written back"; return }
    if ($script:State.DeviceSnapshot) { Start-Sleep -Seconds 3 }
    $sql = Get-RestoreSql
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $r = Invoke-Sql $sql -Write -TimeoutMs 60000
    [void](Test-Condition "Changes of the run written back in one transaction" $r.Ok -Request "psql -1 (BEGIN ... COMMIT)" -Expected "committed" -Actual $(if ($r.Ok) { "committed" } else { "rolled back" }) -Ms $sw.ElapsedMilliseconds -Detail $(if ($r.Ok) { "" } else { $r.Error }))
    if (-not $r.Ok) { return }
    if ($script:State.DeviceSnapshot) {
        Write-Note "The alerts (notifications) of this run were deleted with the rest of the run data, so the Alerts screen and the unread count are as before the run. Pushes and e-mails that were already sent stay on the phone and in the inbox." "White"
    }
    if (Test-Restore) {
        Write-Note "Rows written after the restore (late server jobs); restoring once more." "Yellow"
        Start-Sleep -Seconds 2
        $r = Invoke-Sql (Get-RestoreSql) -Write -TimeoutMs 60000
        if ($r.Ok) { [void](Test-Restore) }
    }
}

function Invoke-Cleanup {
    Stop-Publisher
    Stop-Prober
    foreach ($c in @($script:OpenStomps)) { Close-Stomp $c }
}

function Write-Summary {
    Write-Section "Summary"
    $order = @("Settings", "Services", "Without an account", "Account", "Account recovery", "Devices", "Statistics", "AI analyses", "Pairing, claim and factory", "Relatives", "Relative flow", "Notifications", "Realtime", "Simulation run", "Background results", "Relative flow after the run", "After the run", "UI", "Relative cleanup", "Restore database", "Run")
    $groups = @($script:Results | ForEach-Object { $_.Group } | Select-Object -Unique)
    $sorted = @($order | Where-Object { $groups -contains $_ }) + @($groups | Where-Object { $order -notcontains $_ })
    $kinds = @("PASS", "FAIL", "SKIP", "INFO")
    Write-Host ("      " + "Section".PadRight(30)) -NoNewline -ForegroundColor Gray
    foreach ($k in $kinds) { Write-Host ($k.PadLeft(6)) -NoNewline -ForegroundColor $ResultColors[$k] }
    Write-Host ""
    $totals = @{ PASS = 0; FAIL = 0; SKIP = 0; INFO = 0 }
    foreach ($g in $sorted) {
        $rows = @($script:Results | Where-Object { $_.Group -eq $g })
        $c = @{}
        foreach ($k in $kinds) { $c[$k] = @($rows | Where-Object { $_.Result -eq $k }).Count; $totals[$k] += $c[$k] }
        Write-Host ("      " + $g.PadRight(30)) -NoNewline -ForegroundColor $(if ($c.FAIL) { "Red" } elseif ($c.PASS) { "Green" } else { "Gray" })
        Write-SummaryCounts $c
    }
    Write-Host ("      " + "Total".PadRight(30)) -NoNewline -ForegroundColor White
    Write-SummaryCounts $totals
    foreach ($kind in @("FAIL", "SKIP", "INFO")) {
        $rows = @($script:Results | Where-Object { $_.Result -eq $kind })
        if (-not $rows.Count) { continue }
        Write-Host ""
        Write-Host ("      " + $kind + " (" + $rows.Count + ")") -ForegroundColor $ResultColors[$kind]
        foreach ($r in $rows) {
            Write-Host ("        [{0:D3}] " -f $r.No) -NoNewline -ForegroundColor Gray
            Write-Host $r.Name -NoNewline -ForegroundColor $ResultColors[$kind]
            Write-Host ("  " + (Shorten $r.Detail 120)) -ForegroundColor DarkGray
        }
    }
    if ($script:Screens.Count) { Write-Host ""; Write-Note ("Screenshots (" + $script:Screens.Count + "): " + $ScreenshotDir) }
    $script:FailCount = $totals.FAIL
    Write-Host ""
    Write-Note ("" + @($script:Results).Count + " checks in " + (Format-Inv $script:RunWatch.Elapsed.TotalSeconds "0") + " s, exit code " + $script:FailCount) $(if ($script:FailCount) { "Red" } else { "Green" })
}

# One row of counts: a number in the colour of its result, zero in grey
function Write-SummaryCounts($Counts) {
    foreach ($k in @("PASS", "FAIL", "SKIP", "INFO")) {
        $color = "DarkGray"
        if ($Counts[$k]) { $color = $ResultColors[$k] }
        Write-Host (("" + $Counts[$k]).PadLeft(6)) -NoNewline -ForegroundColor $color
    }
    Write-Host ""
}

# ===========================================================================
# Main
# ===========================================================================
try {
    Invoke-SettingsSection
    Invoke-ServicesSection
    Invoke-NoAccountSection
    Invoke-AccountSection
    Invoke-RecoverySection
    Invoke-DevicesSection
    Invoke-StatisticsSection
    Invoke-AnalysesSection
    Invoke-PairingSection
    Invoke-RelativesSection
    Invoke-RelativeFlowSection
    Invoke-NotificationsSection
    Invoke-RealtimeSection
    Invoke-SimulationSection
    Invoke-BackgroundSection
    Invoke-RelativeLiveSection
    Invoke-AfterRunSection
    Invoke-UiSection
    Test-UiRelatives
    $script:Interrupted = $false
} catch {
    $script:Interrupted = $false
    $msg = $_.Exception.Message
    if ($msg -like "STOPRUN:*") {
        Add-Result FAIL "Run stopped" -Group "Run" -Detail $msg.Substring(8).Trim()
    } else {
        Add-Result FAIL "Unexpected script error" -Group "Run" -Detail ($msg + " (line " + $_.InvocationInfo.ScriptLineNumber + ")")
    }
} finally {
    if ($script:Interrupted) { Write-Host ""; Write-Host "Interrupted: closing connections and restoring the database..." -ForegroundColor Yellow }
    try { Invoke-RelativeCleanup } catch { Add-Result FAIL "Relative cleanup" -Group "Relative cleanup" -Detail $_.Exception.Message }
    Invoke-Cleanup
    Invoke-Restore
    # After the restore: the app restarts and renews its session with the refresh token that is now back
    if ($script:UiScales) { Restore-Emulator }
    Write-Summary
}
exit $script:FailCount

<#
Run from the client folder:

  powershell -ExecutionPolicy Bypass -File scripts\test-all.ps1
  powershell -ExecutionPolicy Bypass -File scripts\test-all.ps1 -Email you@example.com -DeviceId catch-001
  powershell -ExecutionPolicy Bypass -File scripts\test-all.ps1 -Adb
  powershell -ExecutionPolicy Bypass -File scripts\test-all.ps1 -SkipSimulation
  powershell -ExecutionPolicy Bypass -File scripts\test-all.ps1 -DbMode docker -DbContainer my-postgres -DebugLog
  powershell -ExecutionPolicy Bypass -File scripts\test-all.ps1 -Rate 10 -PhaseSeconds 15
  powershell -ExecutionPolicy Bypass -File scripts\test-all.ps1 -RelativeEmail relative@example.com -Adb

Without questions (the password only for this PowerShell session; the reset code step is skipped):

  $env:CATCH_TEST_PASSWORD = "..."; powershell -ExecutionPolicy Bypass -File scripts\test-all.ps1 -NoPrompt -Email you@example.com -DeviceId catch-001
  With the relative flow also: $env:CATCH_TEST_RELATIVE_PASSWORD = "..." and -RelativeEmail relative@example.com
#>
