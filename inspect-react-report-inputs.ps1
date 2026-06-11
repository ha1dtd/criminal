param(
    [string]$Username = $env:TWO_GOLD_USERNAME,
    [string]$Password = $env:TWO_GOLD_PASSWORD,
    [string]$BaseUrl = "https://2gold.biz/manage-expense",
    [string]$TargetUrl = "https://2gold.biz/report-interest-detail",
    [int]$Port = 9227,
    [string]$OutputFile = ".\report-react-inputs.json"
)

$ErrorActionPreference = "Stop"

if (-not $Username -or -not $Password) {
    throw "Set TWO_GOLD_USERNAME and TWO_GOLD_PASSWORD before running this script."
}

function Wait-ForPort {
    param([string]$HostName, [int]$PortNumber, [int]$TimeoutMs = 15000)
    $deadline = [DateTime]::UtcNow.AddMilliseconds($TimeoutMs)
    while ([DateTime]::UtcNow -lt $deadline) {
        try {
            $c = New-Object System.Net.Sockets.TcpClient
            $a = $c.BeginConnect($HostName, $PortNumber, $null, $null)
            if ($a.AsyncWaitHandle.WaitOne(250) -and $c.Connected) {
                $c.EndConnect($a)
                $c.Close()
                return
            }
            $c.Close()
        } catch {}
        Start-Sleep -Milliseconds 250
    }
    throw "Port not ready"
}

function Invoke-Cdp {
    param([System.Net.WebSockets.ClientWebSocket]$Socket, [hashtable]$Message)
    $json = ($Message | ConvertTo-Json -Compress -Depth 100)
    $bytes = [Text.Encoding]::UTF8.GetBytes($json)
    $seg = [ArraySegment[byte]]::new($bytes)
    $Socket.SendAsync($seg, [System.Net.WebSockets.WebSocketMessageType]::Text, $true, [Threading.CancellationToken]::None).GetAwaiter().GetResult() | Out-Null
    while ($true) {
        $buffer = New-Object byte[] 1048576
        $stream = New-Object IO.MemoryStream
        do {
            $rseg = [ArraySegment[byte]]::new($buffer)
            $result = $Socket.ReceiveAsync($rseg, [Threading.CancellationToken]::None).GetAwaiter().GetResult()
            if ($result.Count -gt 0) { $stream.Write($buffer, 0, $result.Count) }
        } while (-not $result.EndOfMessage)
        $payload = [Text.Encoding]::UTF8.GetString($stream.ToArray())
        if ([string]::IsNullOrWhiteSpace($payload)) { continue }
        $obj = $payload | ConvertFrom-Json
        if ($obj.PSObject.Properties.Name -contains "id" -and $obj.id -eq $Message.id) { return $obj }
    }
}

function Eval {
    param([System.Net.WebSockets.ClientWebSocket]$Socket, [int]$Id, [string]$Expression)
    return Invoke-Cdp -Socket $Socket -Message @{
        id = $Id
        method = "Runtime.evaluate"
        params = @{
            expression = $Expression
            returnByValue = $true
            awaitPromise = $true
        }
    }
}

$chromePath = "C:\Program Files\Google\Chrome\Application\chrome.exe"
$profileDir = Join-Path (Get-Location) "report-react-profile"
New-Item -ItemType Directory -Path $profileDir -Force | Out-Null

$chrome = Start-Process -FilePath $chromePath -ArgumentList @(
    "--headless=new",
    "--disable-gpu",
    "--remote-debugging-port=$Port",
    "--user-data-dir=$profileDir",
    "--no-first-run",
    "--no-default-browser-check",
    "about:blank"
) -PassThru -WindowStyle Hidden

try {
    Wait-ForPort -HostName "127.0.0.1" -PortNumber $Port
    $tab = Invoke-RestMethod -Method Put -Uri "http://127.0.0.1:$Port/json/new?$([uri]::EscapeDataString($BaseUrl))"
    $socket = New-Object System.Net.WebSockets.ClientWebSocket
    $socket.ConnectAsync([Uri]$tab.webSocketDebuggerUrl, [Threading.CancellationToken]::None).GetAwaiter().GetResult()
    try {
        $id = 1
        Invoke-Cdp $socket @{ id = $id; method = "Page.enable"; params = @{} } | Out-Null; $id++
        Invoke-Cdp $socket @{ id = $id; method = "Runtime.enable"; params = @{} } | Out-Null; $id++
        Start-Sleep -Seconds 3

        $loginScript = @'
(() => {
  const inputs = [...document.querySelectorAll("input")];
  const setValue = (el, value) => {
    const descriptor = Object.getOwnPropertyDescriptor(window.HTMLInputElement.prototype, "value");
    descriptor.set.call(el, value);
    el.dispatchEvent(new Event("input", { bubbles: true }));
    el.dispatchEvent(new Event("change", { bubbles: true }));
    el.dispatchEvent(new Event("blur", { bubbles: true }));
  };
  if (inputs.length >= 2) {
    setValue(inputs[0], "__USER__");
    setValue(inputs[1], "__PASS__");
  }
  const btn = document.querySelector("button[type=submit]") || [...document.querySelectorAll("button")].find(b => (b.innerText || "").includes("Đăng nhập")) || document.querySelector("button");
  if (btn) btn.click();
  return true;
})()
'@
        $loginScript = $loginScript.Replace("__USER__", $Username).Replace("__PASS__", $Password)
        Eval -Socket $socket -Id $id -Expression $loginScript | Out-Null; $id++
        Start-Sleep -Seconds 8

        Invoke-Cdp -Socket $socket -Message @{ id = $id; method = "Page.navigate"; params = @{ url = $TargetUrl } } | Out-Null
        $id++
        Start-Sleep -Seconds 8

        $result = Eval -Socket $socket -Id $id -Expression @'
(() => {
  const el = document.querySelectorAll("input.flatpickr-input")[0];
  if (!el) return null;
  const keys = Object.keys(el).filter(k => k.startsWith("__react"));
  const data = { value: el.value, keys, props: {}, parentKeys: [], parentProps: {} };
  for (const key of keys) {
    const value = el[key];
    if (key.startsWith("__reactProps")) {
      data.props[key] = Object.keys(value).reduce((acc, prop) => {
        acc[prop] = typeof value[prop];
        return acc;
      }, {});
    }
  }
  const parent = el.parentElement;
  if (parent) {
    data.parentKeys = Object.keys(parent).filter(k => k.startsWith("__react"));
    for (const key of data.parentKeys) {
      const value = parent[key];
      if (key.startsWith("__reactProps")) {
        data.parentProps[key] = Object.keys(value).reduce((acc, prop) => {
          acc[prop] = typeof value[prop];
          return acc;
        }, {});
      }
    }
  }
  return data;
})()
'@; $id++

        $result.result.result.value | ConvertTo-Json -Depth 20 | Set-Content -Path $OutputFile -Encoding UTF8
        Write-Output ("Wrote {0}" -f $OutputFile)
    }
    finally {
        if ($socket) { $socket.Dispose() }
    }
}
finally {
    if ($chrome -and -not $chrome.HasExited) { Stop-Process -Id $chrome.Id -Force }
}
