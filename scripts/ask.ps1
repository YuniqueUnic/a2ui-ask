<#
.SYNOPSIS
  Ask structured questions in a schemaui web form and echo the submitted answer.
  On exit 130, ask in chat whether to continue and wait for a reply. On exit 6,
  fix the input and rerun. For any other non-zero exit, fall back to plain text.
.DESCRIPTION
  -Schema and -Config take engine input specs. Repeat -Output to combine a
  record:<topic>, record:<workspace>/<topic>, file, or stdout (-). The default
  records a topic derived from the title or schema filename, or "question".
  SCHEMAUI_URL and, for a wildcard host, SCHEMAUI_LAN_URL identify the form.
  SCHEMAUI_ANSWER and SCHEMAUI_RESULT identify the record or first output file.
  Exit codes: 0 success, 2 usage, 3 missing or old engine, 4 timeout,
  5 session failed, 6 invalid input, 130 cancelled ("Exit without saving" with no prior save,
  or Ctrl+C in the terminal).
.EXAMPLE
  Get-Content schema.json -Raw | pwsh ask.ps1 -Schema - -Output record:deploy -Output out.json
#>
[CmdletBinding(PositionalBinding=$false)]
param(
  [Parameter(Mandatory=$true)] [string]$Schema,
  [string]$Config,
  [string]$Title,
  [string]$Description,
  [string]$Theme,
  [Alias("Host")] [string]$BindHost = "0.0.0.0",
  [int]$Port = 8787,
  [int]$Timeout = 300,
  [Alias("no-open")] [switch]$NoOpen,
  [switch]$Open,
  [switch]$Force,
  # PowerShell rejects repeated named parameters before a script can run.
  [Parameter(ValueFromRemainingArguments=$true)] [string[]]$Remaining
)
$ErrorActionPreference = "Stop"
$PSNativeCommandUseErrorActionPreference = $false
$grace = 30

function Get-LanUrl([string]$Url) {
  if ($Url -notmatch "://(0\.0\.0\.0|\[::\])") { return $null }
  $udp = [Net.Sockets.UdpClient]::new()
  try {
    $udp.Connect("192.0.2.1", 80)
    $ip = $udp.Client.LocalEndPoint.Address.ToString()
    return $Url.Replace("://0.0.0.0", "://$ip").Replace("://[::]", "://$ip")
  } catch { return $null } finally { $udp.Dispose() }
}

function Open-Browser([string]$Url) {
  if ($NoOpen) { return }
  try {
    if ($IsWindows) { Start-Process $Url }
    elseif ($IsMacOS) { Start-Process open -ArgumentList $Url }
    else { Start-Process xdg-open -ArgumentList $Url }
  } catch { [Console]::Error.WriteLine("could not auto-open a browser: $_") }
}

function Get-WaitMilliseconds($Clock, [long]$Budget) {
  # Short waits let PowerShell stop the pipeline on Ctrl+C while the child is idle.
  if ($Budget -eq 0) { return 200 }
  return [int][Math]::Min(200L, [Math]::Max(0L, $Budget - $Clock.ElapsedMilliseconds))
}

function Copy-InputStream([IO.Stream]$Source, [IO.Stream]$Destination) {
  $copy = $Source.CopyToAsync($Destination)
  # A pipe can block at either end. Yield so Ctrl+C can interrupt the transfer.
  while (-not ([IAsyncResult]$copy).AsyncWaitHandle.WaitOne(200)) { }
  $null = $copy.GetAwaiter().GetResult()
}

function Invoke-SchemauiSession([int]$BindPort) {
  $info = [Diagnostics.ProcessStartInfo]::new($binary)
  $info.UseShellExecute = $false
  $info.WorkingDirectory = (Get-Location).ProviderPath
  $info.RedirectStandardError = $true
  $info.StandardErrorEncoding = [Text.Encoding]::UTF8
  $info.RedirectStandardInput = $null -ne $replay
  $argv = @("web", "--host", $BindHost, "--port", "$BindPort", "--schema", $Schema)
  if ($Config) { $argv += @("--config", $Config) }
  if ($Title) { $argv += @("--title", $Title) }
  if ($Description) { $argv += @("--description", $Description) }
  if ($Timeout -gt 0) { $argv += @("--timeout", "$Timeout") }
  if ($Force) { $argv += "--force" }
  if ($Theme) { $argv += @("--web-theme", $Theme) }
  foreach ($arg in ($argv + $outputArgs)) { $info.ArgumentList.Add($arg) }

  $proc = [Diagnostics.Process]::Start($info)
  try {
    if ($null -ne $replay) {
      $replay.Position = 0
      try { Copy-InputStream $replay $proc.StandardInput.BaseStream }
      catch [IO.IOException] { }  # The child's diagnostics report an input rejection.
      $proc.StandardInput.Close()
    }
    $clock = [Diagnostics.Stopwatch]::StartNew()
    $budgetMs = if ($Timeout -gt 0) { ($Timeout + $grace) * 1000L } else { 0L }
    $url = $null
    $recordAnswer = $null
    $answer = $firstFile
    $bindFailed = $false
    :diagnostics while ($true) {
      $lineTask = $proc.StandardError.ReadLineAsync()
      while (-not $lineTask.IsCompleted) {
        $remaining = Get-WaitMilliseconds $clock $budgetMs
        if ($remaining -eq 0) { break diagnostics }
        $null = $lineTask.Wait($remaining)
      }
      $line = $lineTask.GetAwaiter().GetResult()
      if ($null -eq $line) { break }
      [Console]::Error.WriteLine($line)
      if ($url) { continue }
      if ($line.StartsWith("schemaui: record answer ", [StringComparison]::Ordinal)) {
        if ($null -eq $recordAnswer) { $recordAnswer = $line.Substring("schemaui: record answer ".Length) }
      } elseif ($line -match 'schemaui (?:web )?UI available at (https?://\S+)') {
        $url = $Matches[1]
        $localUrl = $url.Replace("://0.0.0.0", "://127.0.0.1").Replace("://[::]", "://127.0.0.1")
        [Console]::WriteLine("SCHEMAUI_URL=$localUrl")
        $lanUrl = Get-LanUrl $url
        if ($lanUrl) { [Console]::WriteLine("SCHEMAUI_LAN_URL=$lanUrl") }
        if ($null -ne $recordAnswer) { $answer = $recordAnswer }
        if ($null -ne $answer) { [Console]::WriteLine("SCHEMAUI_ANSWER=$answer") }
        Open-Browser $localUrl
        [Console]::WriteLine("Form ready at $localUrl")
      } elseif ($line -match 'failed to bind|address (already )?in use') { $bindFailed = $true }
    }

    while (-not $proc.HasExited) {
      $remaining = Get-WaitMilliseconds $clock $budgetMs
      if ($remaining -eq 0) {
        $proc.Kill()
        $proc.WaitForExit()
        [Console]::Error.WriteLine("schemaui exceeded its ${Timeout}s deadline and ${grace}s grace period. Session killed.")
        return 4
      }
      $null = $proc.WaitForExit($remaining)
    }
    $proc.WaitForExit()
    if ($proc.ExitCode -eq 130) { return 130 }
    if (-not $url) {
      if ($bindFailed) { return 7 }
      [Console]::Error.WriteLine("schemaui rejected the schema or --config (see the error above). Fix it and ask again.")
      return 6
    }
    if ($proc.ExitCode -eq 4) {
      [Console]::Error.WriteLine("Timed out after ${Timeout}s waiting for the user; no answer was committed.")
      return 4
    }
    if ($proc.ExitCode -ne 0) {
      [Console]::Error.WriteLine("schemaui exited with code $($proc.ExitCode); no answer was committed.")
      return 5
    }
    if ($null -ne $answer) {
      if (-not (Test-Path -LiteralPath $answer -PathType Leaf)) { [Console]::Error.WriteLine("answer file missing: $answer"); return 5 }
      [Console]::WriteLine("SCHEMAUI_RESULT=$answer")
    }
    return 0
  } finally {
    if (-not $proc.HasExited) {
      $proc.Kill()
      $proc.WaitForExit()
    }
    $proc.Dispose()
  }
}

function Invoke-Ask {
  $destinations = @()
  for ($i = 0; $i -lt $Remaining.Count; $i += 2) {
    if ($Remaining[$i] -notmatch '^--?output$' -or $i + 1 -ge $Remaining.Count) {
      [Console]::Error.WriteLine("expected -Output DEST, got $($Remaining[$i])")
      return 2
    }
    $destinations += $Remaining[$i + 1]
  }

  $name = if ($env:SCHEMAUI_BIN) { $env:SCHEMAUI_BIN } else { "schemaui" }
  $command = Get-Command -Name $name -CommandType Application -ErrorAction SilentlyContinue
  if (-not $command) {
    [Console]::Error.WriteLine("schemaui binary not found (set SCHEMAUI_BIN or install schemaui-cli).")
    return 3
  }
  $binary = $command.Source
  & $binary record-dir --help *> $null
  if ($LASTEXITCODE -ne 0) {
    [Console]::Error.WriteLine("Upgrade to schemaui-cli 0.10.0 or later using pwsh scripts/install.ps1.")
    return 3
  }

  if (-not $destinations.Count) {
    $topic = $Title
    if (-not $topic -and (Test-Path -LiteralPath $Schema -PathType Leaf -ErrorAction SilentlyContinue)) {
      $topic = [IO.Path]::GetFileNameWithoutExtension($Schema)
    }
    $slug = ("$topic".ToLowerInvariant() -creplace '[^a-z0-9]+', '-').Trim('-')
    if (-not $slug) { $slug = "question" }
    $destinations = @("record:$slug")
  }
  $outputArgs = @()
  $firstFile = $null
  $hasStdout = $false
  foreach ($dest in $destinations) {
    if ($dest -eq "-") {
      if ($hasStdout) { continue }
      $hasStdout = $true
    } elseif (-not $dest.StartsWith("record:", [StringComparison]::Ordinal)) {
      if ($null -eq $firstFile) { $firstFile = $dest }
      $parent = Split-Path -LiteralPath $dest
      if ($parent) { [void][IO.Directory]::CreateDirectory($ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($parent)) }
    }
    $outputArgs += @("-o", $dest)
  }
  if (-not $hasStdout) { $outputArgs += @("-o", "-") }

  # Keep piped input replayable if the preferred port is busy. Port 0 needs no copy.
  $replay = $null
  if ($Port -ne 0 -and ($Schema -eq "-" -or $Config -eq "-")) {
    $replay = [IO.MemoryStream]::new()
    Copy-InputStream ([Console]::OpenStandardInput()) $replay
  }

  $code = Invoke-SchemauiSession $Port
  if ($code -eq 7 -and $Port -ne 0) {
    [Console]::Error.WriteLine("Port $Port unavailable; retrying with a random free port.")
    $code = Invoke-SchemauiSession 0
  }
  if ($code -eq 7) { $code = 5 }
  return $code
}

# PowerShell can stop a pipeline without running a catch block. The finally
# block still runs, including when Ctrl+C interrupts a managed child wait.
$status = 130
try {
  $status = Invoke-Ask
} catch {
  $status = 1
  throw
} finally {
  if ($status -eq 130) {
    [Console]::Error.WriteLine("The user closed the form without submitting. Nothing was saved. Do not assume the recommended answers. Ask in chat whether to continue.")
    $global:LASTEXITCODE = 130
    # An interrupted pwsh -File otherwise exits 0. Nested callers own their host.
    if ($Host.Name -eq "ConsoleHost" -and -not $MyInvocation.Line -and
        [Environment]::GetCommandLineArgs() -notcontains "-NoExit") {
      $Host.SetShouldExit(130)
    }
  }
}
exit $status
