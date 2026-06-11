param(
    [string]$BaseUrl = "https://2gold.biz/manage-expense",
    [string]$Username = $env:TWO_GOLD_USERNAME,
    [string]$Password = $env:TWO_GOLD_PASSWORD,
    [string]$OutputDir = ".\screenshots",
    [int]$Port = 9222
)

$ErrorActionPreference = "Stop"

if (-not $Username -or -not $Password) {
    throw "Set TWO_GOLD_USERNAME and TWO_GOLD_PASSWORD before running this script."
}

function Wait-ForPort {
    param(
        [string]$HostName,
        [int]$PortNumber,
        [int]$TimeoutMs = 15000
    )

    $deadline = [DateTime]::UtcNow.AddMilliseconds($TimeoutMs)
    while ([DateTime]::UtcNow -lt $deadline) {
        try {
            $client = New-Object System.Net.Sockets.TcpClient
            $async = $client.BeginConnect($HostName, $PortNumber, $null, $null)
            if ($async.AsyncWaitHandle.WaitOne(250) -and $client.Connected) {
                $client.EndConnect($async)
                $client.Close()
                return
            }
            $client.Close()
        } catch {
        }
        Start-Sleep -Milliseconds 250
    }

    throw "Timed out waiting for Chrome remote debugging on ${HostName}:$PortNumber"
}

function Invoke-Cdp {
    param(
        [System.Net.WebSockets.ClientWebSocket]$Socket,
        [hashtable]$Message
    )

    $json = ($Message | ConvertTo-Json -Compress -Depth 100)
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($json)
    $segment = [System.ArraySegment[byte]]::new($bytes)
    $Socket.SendAsync($segment, [System.Net.WebSockets.WebSocketMessageType]::Text, $true, [Threading.CancellationToken]::None).GetAwaiter().GetResult() | Out-Null

    while ($true) {
        $buffer = New-Object byte[] 1048576
        $stream = New-Object System.IO.MemoryStream

        do {
            $readSegment = [System.ArraySegment[byte]]::new($buffer)
            $result = $Socket.ReceiveAsync($readSegment, [Threading.CancellationToken]::None).GetAwaiter().GetResult()
            if ($result.Count -gt 0) {
                $stream.Write($buffer, 0, $result.Count)
            }
        } while (-not $result.EndOfMessage)

        $payload = [System.Text.Encoding]::UTF8.GetString($stream.ToArray())
        if ([string]::IsNullOrWhiteSpace($payload)) {
            continue
        }

        $parsed = $payload | ConvertFrom-Json
        if ($parsed.PSObject.Properties.Name -contains "id" -and $parsed.id -eq $Message.id) {
            if ($parsed.PSObject.Properties.Name -contains "error") {
                throw "CDP error: $($parsed.error | ConvertTo-Json -Compress -Depth 20)"
            }
            return $parsed
        }
    }
}

function Wait-ForCondition {
    param(
        [System.Net.WebSockets.ClientWebSocket]$Socket,
        [int]$CommandId,
        [string]$Expression,
        [int]$TimeoutSeconds = 20
    )

    $deadline = [DateTime]::UtcNow.AddSeconds($TimeoutSeconds)
    while ([DateTime]::UtcNow -lt $deadline) {
        $response = Invoke-Cdp -Socket $Socket -Message @{
            id = $CommandId
            method = "Runtime.evaluate"
            params = @{
                expression = $Expression
                returnByValue = $true
            }
        }
        $CommandId++

        if ($response.result.result.value) {
            return $CommandId
        }

        Start-Sleep -Milliseconds 500
    }

    throw "Timed out waiting for condition: $Expression"
}

function Save-Screenshot {
    param(
        [System.Net.WebSockets.ClientWebSocket]$Socket,
        [int]$CommandId,
        [string]$Path
    )

    $response = Invoke-Cdp -Socket $Socket -Message @{
        id = $CommandId
        method = "Page.captureScreenshot"
        params = @{
            format = "png"
            fromSurface = $true
            captureBeyondViewport = $true
        }
    }
    $CommandId++

    [System.IO.File]::WriteAllBytes($Path, [Convert]::FromBase64String($response.result.data))
    return $CommandId
}

function Navigate-And-Wait {
    param(
        [System.Net.WebSockets.ClientWebSocket]$Socket,
        [int]$CommandId,
        [string]$Url
    )

    Invoke-Cdp -Socket $Socket -Message @{
        id = $CommandId
        method = "Page.navigate"
        params = @{ url = $Url }
    } | Out-Null
    $CommandId++

    Start-Sleep -Seconds 3
    $CommandId = Wait-ForCondition -Socket $Socket -CommandId $CommandId -Expression 'document.readyState === "complete"' -TimeoutSeconds 20
    Start-Sleep -Milliseconds 1000
    return $CommandId
}

function Sanitize-Name {
    param([string]$Value)

    $clean = $Value -replace '^https?://', ''
    $clean = $clean -replace '[^A-Za-z0-9._-]+', '_'
    $clean = $clean.Trim('_')
    if ([string]::IsNullOrWhiteSpace($clean)) {
        return "screen"
    }
    return $clean
}

function Get-VisibleLinks {
    param(
        [System.Net.WebSockets.ClientWebSocket]$Socket,
        [int]$CommandId,
        [string]$AppOrigin
    )

    $expression = @"
(() => {
  const origin = "$AppOrigin";
  const skip = [/logout/i, /signout/i, /login/i, /register/i];
  const links = [...document.querySelectorAll("a[href]")]
    .map(a => a.href)
    .filter(Boolean)
    .filter(href => href.startsWith(origin))
    .filter(href => !skip.some(re => re.test(href)));
  return [...new Set(links)];
})()
"@

    $response = Invoke-Cdp -Socket $Socket -Message @{
        id = $CommandId
        method = "Runtime.evaluate"
        params = @{
            expression = $expression
            returnByValue = $true
        }
    }
    $CommandId++

    return @{
        CommandId = $CommandId
        Links = @($response.result.result.value)
    }
}

$chromePath = "C:\Program Files\Google\Chrome\Application\chrome.exe"
if (-not (Test-Path $chromePath)) {
    throw "Chrome was not found at $chromePath"
}

$resolvedOutput = Join-Path (Get-Location) $OutputDir
New-Item -ItemType Directory -Path $resolvedOutput -Force | Out-Null

$profileDir = Join-Path $resolvedOutput "chrome-profile"
New-Item -ItemType Directory -Path $profileDir -Force | Out-Null

$chromeArgs = @(
    "--headless=new",
    "--disable-gpu",
    "--hide-scrollbars",
    "--window-size=1440,2400",
    "--remote-debugging-port=$Port",
    "--user-data-dir=$profileDir",
    "--no-first-run",
    "--no-default-browser-check",
    "about:blank"
)

$chrome = Start-Process -FilePath $chromePath -ArgumentList $chromeArgs -PassThru -WindowStyle Hidden

try {
    Wait-ForPort -HostName "127.0.0.1" -PortNumber $Port -TimeoutMs 15000

    $appOrigin = ([Uri]$BaseUrl).GetLeftPart([System.UriPartial]::Authority)
    $tab = Invoke-RestMethod -UseBasicParsing -Method Put -Uri "http://127.0.0.1:$Port/json/new?$([uri]::EscapeDataString($BaseUrl))"

    $socket = New-Object System.Net.WebSockets.ClientWebSocket
    $socket.ConnectAsync([Uri]$tab.webSocketDebuggerUrl, [Threading.CancellationToken]::None).GetAwaiter().GetResult()

    try {
        $id = 1
        Invoke-Cdp -Socket $socket -Message @{ id = $id; method = "Page.enable"; params = @{} } | Out-Null
        $id++
        Invoke-Cdp -Socket $socket -Message @{ id = $id; method = "Runtime.enable"; params = @{} } | Out-Null
        $id++

        $id = Wait-ForCondition -Socket $socket -CommandId $id -Expression 'document.querySelectorAll("input").length >= 2' -TimeoutSeconds 20

        $loginScript = @'
(() => {
  const inputs = [...document.querySelectorAll("input")];
  if (inputs.length < 2) return "missing-inputs";

  const setValue = (el, value) => {
    const descriptor = Object.getOwnPropertyDescriptor(window.HTMLInputElement.prototype, "value");
    descriptor.set.call(el, value);
    el.dispatchEvent(new Event("input", { bubbles: true }));
    el.dispatchEvent(new Event("change", { bubbles: true }));
  };

  setValue(inputs[0], "__USER__");
  setValue(inputs[1], "__PASS__");

  const button = [...document.querySelectorAll("button")].find(btn => {
    const text = (btn.innerText || "").trim().toLowerCase();
    return text.includes("login") || text.includes("dang nhap");
  }) || document.querySelector("button[type=submit]") || document.querySelector("button");

  if (!button) return "missing-button";
  button.click();
  return "submitted";
})()
'@
        $loginScript = $loginScript.Replace("__USER__", $Username).Replace("__PASS__", $Password)

        $loginResponse = Invoke-Cdp -Socket $socket -Message @{
            id = $id
            method = "Runtime.evaluate"
            params = @{
                expression = $loginScript
                returnByValue = $true
            }
        }
        $id++

        if ($loginResponse.result.result.value -ne "submitted") {
            throw "Could not submit login form: $($loginResponse.result.result.value)"
        }

        Start-Sleep -Seconds 6
        $id = Wait-ForCondition -Socket $socket -CommandId $id -Expression 'window.location.href.indexOf("/login") === -1 || document.querySelectorAll("input").length < 2' -TimeoutSeconds 25

        $manifest = New-Object System.Collections.Generic.List[object]
        $id = Save-Screenshot -Socket $socket -CommandId $id -Path (Join-Path $resolvedOutput "00-home.png")
        $manifest.Add([pscustomobject]@{ file = "00-home.png"; url = $BaseUrl })

        $linkData = Get-VisibleLinks -Socket $socket -CommandId $id -AppOrigin $appOrigin
        $id = $linkData.CommandId
        $links = $linkData.Links | Sort-Object -Unique

        $index = 1
        foreach ($link in $links) {
            $id = Navigate-And-Wait -Socket $socket -CommandId $id -Url $link
            $fileName = "{0:D2}-{1}.png" -f $index, (Sanitize-Name -Value $link)
            $path = Join-Path $resolvedOutput $fileName
            $id = Save-Screenshot -Socket $socket -CommandId $id -Path $path
            $manifest.Add([pscustomobject]@{ file = $fileName; url = $link })
            $index++
        }

        $manifest | ConvertTo-Json -Depth 5 | Set-Content -Path (Join-Path $resolvedOutput "manifest.json") -Encoding UTF8
        Write-Output ("Saved {0} screenshots to {1}" -f $manifest.Count, $resolvedOutput)
    }
    finally {
        if ($socket) {
            $socket.Dispose()
        }
    }
}
finally {
    if ($chrome -and -not $chrome.HasExited) {
        Stop-Process -Id $chrome.Id -Force
    }
}
