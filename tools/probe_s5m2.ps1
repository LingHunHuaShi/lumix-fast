param(
    [string]$CameraIP = "192.168.54.1"
)

$ErrorActionPreference = "Continue"
$logLines = New-Object System.Collections.Generic.List[string]

function Log($msg) {
    $line = "[$(Get-Date -Format 'HH:mm:ss')] $msg"
    Write-Host $line
    $logLines.Add($line)
}

function Save-Log {
    $outPath = Join-Path $PSScriptRoot "probe_result.txt"
    [System.IO.File]::WriteAllLines($outPath, $logLines, [System.Text.Encoding]::UTF8)
    Write-Host ""
    Write-Host "Saved full probe output to: $outPath" -ForegroundColor Green
}

$localWlanIP = (Get-NetIPAddress -AddressFamily IPv4 | Where-Object {
    $_.IPAddress -like "192.168.54.*" -and $_.AddressState -ne "Invalid"
} | Select-Object -First 1).IPAddress

Log "=== Panasonic Lumix S5M2 Wi-Fi Protocol Probe v3 (curl WLAN-bound) ==="
Log "Local WLAN IP: $localWlanIP | Camera IP: $CameraIP"

function Curl-Get($url, $headers = @{}, [int]$timeoutSec = 8) {
    $argsList = @("--interface", $localWlanIP, "--noproxy", "*", "-sS", "--max-time", "$timeoutSec", "-A", "LUMIX Sync")
    foreach ($k in $headers.Keys) {
        $argsList += @("-H", "${k}: $($headers[$k])")
    }
    $argsList += $url
    $out = & curl.exe @argsList 2>&1
    $code = $LASTEXITCODE
    $text = ($out | Out-String).Trim()
    return @{ Ok = ($code -eq 0); Code = $code; Body = $text }
}

function Curl-PostSoap($url, $soapAction, $soapBody, [int]$timeoutSec = 10) {
    $tmpFile = [System.IO.Path]::GetTempFileName()
    [System.IO.File]::WriteAllText($tmpFile, $soapBody, (New-Object System.Text.UTF8Encoding($false)))
    try {
        $argsList = @(
            "--interface", $localWlanIP,
            "--noproxy", "*",
            "-sS",
            "--max-time", "$timeoutSec",
            "-X", "POST",
            "-A", "Panasonic MIL DLNA CP UPnP/1.0",
            "-H", 'Content-Type: text/xml; charset="utf-8"',
            "-H", "SOAPACTION: `"$soapAction`"",
            "--data-binary", "@$tmpFile",
            $url
        )
        $out = & curl.exe @argsList 2>&1
        $code = $LASTEXITCODE
        $text = ($out | Out-String).Trim()
        return @{ Ok = ($code -eq 0); Code = $code; Body = $text }
    } finally {
        Remove-Item $tmpFile -Force -ErrorAction SilentlyContinue
    }
}

function Encode-LumixXor([string]$text, [uint32]$nonce) {
    if ($nonce -eq 0) { $nonce = [uint32]0x9032279C }
    $raw = [System.Text.Encoding]::ASCII.GetBytes($text)
    $padLen = (4 - ($raw.Length % 4)) % 4
    $buf = New-Object byte[] ($raw.Length + $padLen)
    [Array]::Copy($raw, $buf, $raw.Length)
    for ($i = $raw.Length; $i -lt $buf.Length; $i++) { $buf[$i] = 0xFF }
    $sb = New-Object System.Text.StringBuilder
    for ($i = 0; $i -lt $buf.Length; $i += 4) {
        [uint32]$be = ([uint32]$buf[$i] -shl 24) -bor ([uint32]$buf[$i+1] -shl 16) -bor ([uint32]$buf[$i+2] -shl 8) -bor ([uint32]$buf[$i+3])
        [uint32]$x = $be -bxor $nonce
        [uint32]$swapped = (($x -band 0x000000FF) -shl 24) -bor (($x -band 0x0000FF00) -shl 8) -bor (($x -band 0x00FF0000) -shr 8) -bor (($x -band 0xFF000000) -shr 24)
        [void]$sb.AppendFormat("{0:x8}", $swapped)
    }
    return $sb.ToString()
}

# 1. DDD
$dddUrl = "http://${CameraIP}:60606/Lumix/Server0/ddd"
$cdsControlUrl = "http://${CameraIP}:60606/Server0/CDS_control"
Log "--- Step 1: DDD ---"
$ddd = Curl-Get $dddUrl
if ($ddd.Ok) {
    [xml]$dddXml = $ddd.Body
    $dev = $dddXml.root.device
    Log "Model: $($dev.modelNumber) | Friendly: $($dev.friendlyName)"
    foreach ($node in $dev.ChildNodes) {
        if ($node.LocalName -like "X_*") { Log "  $($node.LocalName) = $($node.InnerText)" }
    }
} else {
    Log "DDD failed: $($ddd.Body)"
}

# 2. Encrypted Handshake
Log "--- Step 2: Encrypted Handshake (req_acc_g -> req_acc_e) ---"
$clientUuid = "4D454930-0100-1000-8001-A1B2C3D4E5F6"
$clientName = "LumixFast"
$sessionHeaders = @{}

$g = Curl-Get "http://${CameraIP}/cam.cgi?mode=accctrl&type=req_acc_g"
Log "req_acc_g: $($g.Body)"

if ($g.Ok -and $g.Body -match "^ok,([0-9a-fA-F]{8})") {
    $nonceHex = $Matches[1]
    [uint32]$nonce = [Convert]::ToUInt32($nonceHex, 16)
    $enc1 = Encode-LumixXor $clientUuid $nonce
    $enc2 = Encode-LumixXor $clientName $nonce
    $eUrl = "http://${CameraIP}/cam.cgi?mode=accctrl&type=req_acc_e&value=${enc1}&value2=${enc2}"
    Log "req_acc_e URL: $eUrl"
    for ($i = 1; $i -le 15; $i++) {
        $e = Curl-Get $eUrl
        Log "req_acc_e #$i : $($e.Body)"
        if ($e.Body -match "^ok,") {
            $parts = $e.Body.Split(",")
            if ($parts.Length -ge 5 -and $parts[4]) {
                $sessionHeaders["X-SESSION_ID"] = $parts[4].Trim()
                Log "SESSION_ID = $($sessionHeaders['X-SESSION_ID'])"
            }
            break
        } elseif ($e.Body -match "^ok_under_research") {
            Start-Sleep -Seconds 1
        } else {
            break
        }
    }
}

# 3. Post-handshake
Log "--- Step 3: Post-Handshake & PlayMode ---"
Log "device_name: $((Curl-Get "http://${CameraIP}/cam.cgi?mode=setsetting&type=device_name&value=${clientName}" $sessionHeaders).Body)"
Log "raw_img_send=enable: $((Curl-Get "http://${CameraIP}/cam.cgi?mode=setsetting&type=raw_img_send&value=enable" $sessionHeaders).Body)"
Log "getstate: $((Curl-Get "http://${CameraIP}/cam.cgi?mode=getstate" $sessionHeaders).Body)"
Log "playmode: $((Curl-Get "http://${CameraIP}/cam.cgi?mode=camcmd&value=playmode" $sessionHeaders).Body)"
Start-Sleep -Seconds 1
Log "get_content_info: $((Curl-Get "http://${CameraIP}/cam.cgi?mode=get_content_info" $sessionHeaders).Body)"

# 4. ContentDirectory Browse
Log "--- Step 4: ContentDirectory Browse ---"
$soapAction = "urn:schemas-upnp-org:service:ContentDirectory:1#Browse"
$soapBody = @"
<?xml version="1.0" encoding="utf-8"?>
<s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" s:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/">
  <s:Body>
    <u:Browse xmlns:u="urn:schemas-upnp-org:service:ContentDirectory:1" xmlns:pana="urn:schemas-panasonic-com:pana">
      <ObjectID>0</ObjectID>
      <BrowseFlag>BrowseDirectChildren</BrowseFlag>
      <Filter>*</Filter>
      <StartingIndex>0</StartingIndex>
      <RequestedCount>5</RequestedCount>
      <SortCriteria></SortCriteria>
      <pana:X_FromCP>LumixLink2.0</pana:X_FromCP>
    </u:Browse>
  </s:Body>
</s:Envelope>
"@

$br = Curl-PostSoap $cdsControlUrl $soapAction $soapBody
$speedUrl = ""
$speedLabel = ""

if ($br.Ok) {
    try {
        [xml]$soapXml = $br.Body
        $nsm = New-Object System.Xml.XmlNamespaceManager($soapXml.NameTable)
        $nsm.AddNamespace("s", "http://schemas.xmlsoap.org/soap/envelope/")
        $nsm.AddNamespace("u", "urn:schemas-upnp-org:service:ContentDirectory:1")
        $bn = $soapXml.SelectSingleNode("//u:BrowseResponse", $nsm)
        Log "NumberReturned=$($bn.NumberReturned) TotalMatches=$($bn.TotalMatches)"
        $didlText = $bn.Result
        [xml]$didlXml = $didlText
        $dnsm = New-Object System.Xml.XmlNamespaceManager($didlXml.NameTable)
        $dnsm.AddNamespace("d", "urn:schemas-upnp-org:metadata-1-0/DIDL-Lite/")
        $dnsm.AddNamespace("dc", "http://purl.org/dc/elements/1.1/")

        $containers = $didlXml.SelectNodes("//d:container", $dnsm)
        if ($containers.Count -gt 0) {
            Log "Found $($containers.Count) containers:"
            foreach ($c in $containers) {
                Log "  Container id=$($c.id) childCount=$($c.childCount) title=$($c.SelectSingleNode('dc:title',$dnsm).InnerText)"
            }
        }

        $items = $didlXml.SelectNodes("//d:item", $dnsm)
        Log "Found $($items.Count) items:"
        foreach ($item in $items) {
            $t = $item.SelectSingleNode("dc:title", $dnsm).InnerText
            $dt = $item.SelectSingleNode("dc:date", $dnsm).InnerText
            Log "  Item id=$($item.id) title=$t date=$dt"
            foreach ($res in $item.SelectNodes("d:res", $dnsm)) {
                $pi = $res.GetAttribute("protocolInfo")
                $sz = $res.GetAttribute("size")
                $u = $res.InnerText
                Log "    res size=$sz protocolInfo=$pi url=$u"
                if (-not $speedUrl -and $u -match "/DO.*\.(JPG|RW2)$") {
                    $speedUrl = $u
                    $speedLabel = "$t ($u)"
                }
            }
        }
    } catch {
        Log "Parse error: $($_.Exception.Message)"
        Log $br.Body.Substring(0, [Math]::Min(2500, $br.Body.Length))
    }
} else {
    Log "Browse failed: $($br.Body)"
}

# 5. Speed Test via curl
if ($speedUrl) {
    Log "--- Step 5: Real 5GHz Download Speed Test ($speedLabel) ---"
    $stats = & curl.exe --interface $localWlanIP --noproxy "*" -sS -A "LUMIX Sync" -o NUL -w "HTTP=%{http_code} Bytes=%{size_download} Time=%{time_total}s Speed=%{speed_download} B/s" $speedUrl 2>&1
    Log "Result: $stats"
    if ($stats -match "Bytes=(\d+)\s+Time=([\d\.]+)s\s+Speed=([\d\.]+)") {
        $mb = [Math]::Round([double]$Matches[1] / 1MB, 2)
        $mbs = [Math]::Round([double]$Matches[3] / 1MB, 2)
        Log "Summary: $mb MB downloaded in $($Matches[2])s => $mbs MB/s"
    }
}

Save-Log
