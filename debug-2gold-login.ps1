param(
    [string]$BaseUrl = "https://2gold.biz/manage-expense",
    [string]$Username = $env:TWO_GOLD_USERNAME,
    [string]$Password = $env:TWO_GOLD_PASSWORD,
    [int]$Port = 9223,
    [string]$OutputDir = ".\debug-login"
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
    param([System.Net.WebSockets.ClientWebSocket]$Socket, [int]$Id, [string]$Expression, [bool]$ByValue = $true)
    return Invoke-Cdp -Socket $Socket -Message @{
        id = $Id
        method = "Runtime.evaluate"
        params = @{
            expression = $Expression
            returnByValue = $ByValue
            awaitPromise = $true
        }
    }
}

function Save-Png {
    param([System.Net.WebSockets.ClientWebSocket]$Socket, [int]$Id, [string]$Path)
    $resp = Invoke-Cdp -Socket $Socket -Message @{
        id = $Id
        method = "Page.captureScreenshot"
        params = @{
            format = "png"
            fromSurface = $true
            captureBeyondViewport = $true
        }
    }
    [IO.File]::WriteAllBytes($Path, [Convert]::FromBase64String($resp.result.data))
}

$chromePath = "C:\Program Files\Google\Chrome\Application\chrome.exe"
$resolvedOutput = Join-Path (Get-Location) $OutputDir
New-Item -ItemType Directory -Path $resolvedOutput -Force | Out-Null
$profileDir = Join-Path $resolvedOutput "profile"
New-Item -ItemType Directory -Path $profileDir -Force | Out-Null

$chrome = Start-Process -FilePath $chromePath -ArgumentList @(
    "--headless=new",
    "--disable-gpu",
    "--hide-scrollbars",
    "--window-size=1440,2200",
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

        Save-Png -Socket $socket -Id $id -Path (Join-Path $resolvedOutput "before-login.png"); $id++

        $hook = @'
(() => {
  window.__requests = [];
  window.__storage = [];
  const push = (x) => {
    try { window.__requests.push(JSON.parse(JSON.stringify(x))); }
    catch (e) { window.__requests.push({ error: String(e), raw: String(x && x.url || "") }); }
  };

  const originalFetch = window.fetch ? window.fetch.bind(window) : null;
  if (originalFetch) {
    window.fetch = (...args) => {
      push({ type: "fetch", url: String(args[0]), options: args[1] || null });
      return originalFetch(...args);
    };
  }

  const xhrOpen = XMLHttpRequest.prototype.open;
  const xhrSend = XMLHttpRequest.prototype.send;
  XMLHttpRequest.prototype.open = function(method, url) {
    this.__m = method;
    this.__u = url;
    return xhrOpen.apply(this, arguments);
  };
  XMLHttpRequest.prototype.send = function(body) {
    push({ type: "xhr", method: this.__m, url: this.__u, body: body || null });
    return xhrSend.apply(this, arguments);
  };

  const rawSetItem = Storage.prototype.setItem;
  Storage.prototype.setItem = function(key, value) {
    window.__storage.push({ key, value });
    return rawSetItem.apply(this, arguments);
  };

  return true;
})()
'@
        Eval -Socket $socket -Id $id -Expression $hook | Out-Null; $id++

        $fillAndSubmit = @'
(() => {
  const inputs = [...document.querySelectorAll("input")];
  const buttons = [...document.querySelectorAll("button")].map(b => (b.innerText || "").trim());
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
  const btn = document.querySelector("button[type=submit]") || document.querySelector("button");
  if (btn) btn.click();
  return {
    inputs: inputs.map(i => ({ type: i.type, placeholder: i.placeholder, value: i.value })),
    buttons,
    clicked: !!btn,
    href: location.href
  };
})()
'@
        $fillAndSubmit = $fillAndSubmit.Replace("__USER__", $Username).Replace("__PASS__", $Password)
        $submitResult = Eval -Socket $socket -Id $id -Expression $fillAndSubmit; $id++
        $submitResult.result.result.value | ConvertTo-Json -Depth 10 | Set-Content -Path (Join-Path $resolvedOutput "submit-result.json") -Encoding UTF8

        Start-Sleep -Seconds 8
        Save-Png -Socket $socket -Id $id -Path (Join-Path $resolvedOutput "after-login-attempt.png"); $id++

        $debugData = Eval -Socket $socket -Id $id -Expression @'
(() => ({
  href: location.href,
  title: document.title,
  bodyText: document.body.innerText.slice(0, 4000),
  requests: window.__requests || [],
  storage: window.__storage || [],
  localStorage: Object.keys(localStorage).reduce((acc, key) => { acc[key] = localStorage.getItem(key); return acc; }, {}),
  sessionStorage: Object.keys(sessionStorage).reduce((acc, key) => { acc[key] = sessionStorage.getItem(key); return acc; }, {})
}))()
'@; $id++
        $debugData.result.result.value | ConvertTo-Json -Depth 20 | Set-Content -Path (Join-Path $resolvedOutput "debug-data.json") -Encoding UTF8

        Write-Output ("Wrote debug output to {0}" -f $resolvedOutput)
    }
    finally {
        if ($socket) { $socket.Dispose() }
    }
}
finally {
    if ($chrome -and -not $chrome.HasExited) { Stop-Process -Id $chrome.Id -Force }
}
