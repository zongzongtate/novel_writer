param(
    [int]$Port = 8787
)

$ErrorActionPreference = "Stop"
$RootDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$DataDir = Join-Path $RootDir "data"
$UiFile  = Join-Path $RootDir "ui\index.html"
$OutDir  = Join-Path $RootDir "outputs"

foreach ($sub in @("styles\approved", "styles\pending", "rules", "polishers", "characters", "presets")) {
    $p = Join-Path $DataDir $sub
    if (-not (Test-Path $p)) { New-Item -ItemType Directory -Path $p -Force | Out-Null }
}
if (-not (Test-Path $OutDir)) { New-Item -ItemType Directory -Path $OutDir -Force | Out-Null }

function Get-EnvMap {
    $map = @{}
    $candidates = @(
        (Join-Path (Split-Path -Parent $RootDir) ".tmp"),
        (Join-Path $RootDir ".tmp"),
        (Join-Path $RootDir ".env")
    )
    foreach ($file in $candidates) {
        if (Test-Path $file) {
            $lines = Get-Content $file -Encoding UTF8
            foreach ($line in $lines) {
                $t = $line.Trim()
                if (-not $t -or $t.StartsWith("#")) { continue }
                if ($t -match "^([A-Za-z0-9_]+)=(.+)$") {
                    $map[$Matches[1].Trim().ToUpper()] = $Matches[2].Trim().Trim('"').Trim("'")
                } elseif ($t -match "^sk-[A-Za-z0-9_-]+$" -and -not $map.ContainsKey("APIKEY")) {
                    $map["APIKEY"] = $t
                }
            }
        }
    }
    return $map
}

function Resolve-ProviderConfig {
    param([string]$Provider, [string]$CustomBase, [string]$CustomKey)
    $envMap = Get-EnvMap
    $apiBase = "https://api.deepseek.com/chat/completions"
    $apiKey = ""

    switch ($Provider) {
        "minimax" {
            $apiBase = "https://api.minimaxi.com/v1/chat/completions"
            $apiKey = if ($envMap["MINIMAX_API_KEY"]) { $envMap["MINIMAX_API_KEY"] } else { $env:MINIMAX_API_KEY }
        }
        "venice" {
            $apiBase = "https://api.venice.ai/api/v1/chat/completions"
            $apiKey = if ($envMap["VENICE_API_KEY"]) { $envMap["VENICE_API_KEY"] } else { $env:VENICE_API_KEY }
        }
        "openrouter" {
            $apiBase = "https://openrouter.ai/api/v1/chat/completions"
            $apiKey = if ($envMap["OPENROUTER_API_KEY"]) { $envMap["OPENROUTER_API_KEY"] } else { $env:OPENROUTER_API_KEY }
        }
        "qwen" {
            $apiBase = "https://dashscope.aliyuncs.com/compatible-mode/v1/chat/completions"
            $apiKey = if ($envMap["DASHSCOPE_API_KEY"]) { $envMap["DASHSCOPE_API_KEY"] } elseif ($envMap["QWEN_API_KEY"]) { $envMap["QWEN_API_KEY"] } else { $env:DASHSCOPE_API_KEY }
        }
        default {
            $apiBase = if ($envMap["API_BASE"]) { $envMap["API_BASE"] } else { "https://api.deepseek.com/chat/completions" }
            $apiKey = if ($envMap["DEEPSEEK_API_KEY"]) { $envMap["DEEPSEEK_API_KEY"] } elseif ($envMap["APIKEY"]) { $envMap["APIKEY"] } else { $env:DEEPSEEK_API_KEY }
        }
    }

    if ($CustomBase) { $apiBase = $CustomBase }
    if ($CustomKey)  { $apiKey  = $CustomKey }
    return @{ ApiKey = $apiKey; ApiBase = $apiBase }
}

function Sanitize-Id {
    param([string]$Id)
    $clean = ($Id -replace '[^a-zA-Z0-9_\-\u4e00-\u9fa5]', '_')
    if (-not $clean) { $clean = "item_" + [DateTimeOffset]::UtcNow.ToUnixTimeSeconds() }
    return $clean
}

function Read-JsonDir {
    param([string]$DirPath)
    $list = @()
    if (-not (Test-Path $DirPath)) { return $list }
    Get-ChildItem -Path $DirPath -Filter "*.json" | Sort-Object Name | ForEach-Object {
        try {
            $raw = [System.IO.File]::ReadAllText($_.FullName, [System.Text.Encoding]::UTF8)
            $list += ($raw | ConvertFrom-Json)
        } catch {
            Write-Warning "Failed to parse $($_.FullName): $_"
        }
    }
    return $list
}

function Write-JsonFile {
    param([string]$Path, $Obj)
    $json = $Obj | ConvertTo-Json -Depth 10
    [System.IO.File]::WriteAllText($Path, $json, [System.Text.UTF8Encoding]::new($false))
}

function Write-SseEvent {
    param($Stream, [string]$EventName, $DataObj)
    $json = $DataObj | ConvertTo-Json -Depth 5 -Compress
    $chunk = "event: $EventName`ndata: $json`n`n"
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($chunk)
    $Stream.Write($bytes, 0, $bytes.Length)
    $Stream.Flush()
}

function Invoke-LLMStream {
    param(
        [string]$System,
        [string]$User,
        [string]$Model,
        [double]$Temp,
        [string]$ApiBase,
        [string]$ApiKey,
        [string]$Stage,
        $OutStream
    )
    if (-not $ApiKey) { throw "未检测到当前平台的 API Key，请在 .env/.tmp 配置或在页面临时填入 Key。" }

    [System.Net.ServicePointManager]::SecurityProtocol = [System.Net.SecurityProtocolType]::Tls12
    $httpReq = [System.Net.HttpWebRequest]::Create($ApiBase)
    $httpReq.Method = "POST"
    $httpReq.ContentType = "application/json; charset=utf-8"
    $httpReq.Headers.Add("Authorization", "Bearer $ApiKey")
    $httpReq.AllowReadStreamBuffering = $false
    $httpReq.Timeout = 180000
    $httpReq.ReadWriteTimeout = 180000

    $payload = @{
        model = $Model
        temperature = $Temp
        max_tokens = 4096
        stream = $true
        messages = @(
            @{ role = "system"; content = $System },
            @{ role = "user"; content = $User }
        )
    } | ConvertTo-Json -Depth 5 -Compress

    $reqBytes = [System.Text.Encoding]::UTF8.GetBytes($payload)
    $httpReq.ContentLength = $reqBytes.Length
    $reqStream = $httpReq.GetRequestStream()
    $reqStream.Write($reqBytes, 0, $reqBytes.Length)
    $reqStream.Close()

    $sb = New-Object System.Text.StringBuilder
    $httpResp = $httpReq.GetResponse()
    try {
        $respStream = $httpResp.GetResponseStream()
        $reader = New-Object System.IO.StreamReader($respStream, [System.Text.Encoding]::UTF8)
        while (-not $reader.EndOfStream) {
            $line = $reader.ReadLine()
            if (-not $line) { continue }
            if ($line.StartsWith("data:")) {
                $dataStr = $line.Substring(5).Trim()
                if ($dataStr -eq "[DONE]") { break }
                try {
                    $chunkObj = $dataStr | ConvertFrom-Json
                    $delta = $chunkObj.choices[0].delta.content
                    if ($delta) {
                        [void]$sb.Append($delta)
                        if ($OutStream) {
                            Write-SseEvent $OutStream "delta" @{ stage = $Stage; text = $delta }
                        }
                    }
                } catch {}
            }
        }
        $reader.Close()
    } finally {
        $httpResp.Close()
    }
    return $sb.ToString()
}

function Send-Response {
    param($Response, [int]$StatusCode, [string]$ContentType, [string]$Body)
    $Response.StatusCode = $StatusCode
    $Response.ContentType = "$ContentType; charset=utf-8"
    $Response.Headers.Add("Access-Control-Allow-Origin", "*")
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($Body)
    $Response.ContentLength64 = $bytes.Length
    $Response.OutputStream.Write($bytes, 0, $bytes.Length)
    $Response.OutputStream.Close()
}

function Read-RequestJson {
    param($Request)
    $reader = New-Object System.IO.StreamReader($Request.InputStream, [System.Text.Encoding]::UTF8)
    $raw = $reader.ReadToEnd()
    $reader.Close()
    if (-not $raw) { return @{} }
    return ($raw | ConvertFrom-Json)
}

$listener = New-Object System.Net.HttpListener
$listener.Prefixes.Add("http://127.0.0.1:$Port/")
$listener.Start()
Write-Host "Novel Writer Studio (Streaming + Diff) listening on http://127.0.0.1:$Port/" -ForegroundColor Cyan

try {
    while ($listener.IsListening) {
        $ctx = $listener.GetContext()
        $req = $ctx.Request
        $res = $ctx.Response
        $path = $req.Url.AbsolutePath
        $method = $req.HttpMethod

        try {
            if ($method -eq "OPTIONS") {
                $res.Headers.Add("Access-Control-Allow-Methods", "GET,POST,OPTIONS")
                $res.Headers.Add("Access-Control-Allow-Headers", "Content-Type")
                Send-Response $res 204 "text/plain" ""
                continue
            }

            if ($method -eq "GET" -and ($path -eq "/" -or $path -eq "/index.html")) {
                $html = [System.IO.File]::ReadAllText($UiFile, [System.Text.Encoding]::UTF8)
                Send-Response $res 200 "text/html" $html
                continue
            }

            if ($method -eq "GET" -and $path -eq "/api/state") {
                $cfg = Resolve-ProviderConfig -Provider "deepseek"
                $state = @{
                    has_key    = [bool]$cfg.ApiKey
                    api_base   = $cfg.ApiBase
                    styles     = @{
                        approved = @(Read-JsonDir (Join-Path $DataDir "styles\approved"))
                        pending  = @(Read-JsonDir (Join-Path $DataDir "styles\pending"))
                    }
                    rules      = @(Read-JsonDir (Join-Path $DataDir "rules") | Sort-Object order)
                    polishers  = @(Read-JsonDir (Join-Path $DataDir "polishers"))
                    characters = @(Read-JsonDir (Join-Path $DataDir "characters"))
                    presets    = @(Read-JsonDir (Join-Path $DataDir "presets"))
                }
                Send-Response $res 200 "application/json" ($state | ConvertTo-Json -Depth 10)
                continue
            }

            if ($method -eq "POST" -and $path -eq "/api/styles/save") {
                $body = Read-RequestJson $req
                $id = Sanitize-Id $body.id
                $status = if ($body.status -eq "approved") { "approved" } else { "pending" }
                $obj = [ordered]@{
                    id            = $id
                    name          = [string]$body.name
                    status        = $status
                    tags          = @($body.tags)
                    description   = [string]$body.description
                    prompt        = [string]$body.prompt
                    sample_anchor = [string]$body.sample_anchor
                }
                Write-JsonFile (Join-Path $DataDir "styles\$status\$id.json") $obj
                Send-Response $res 200 "application/json" (@{ ok = $true; item = $obj } | ConvertTo-Json -Depth 6)
                continue
            }

            if ($method -eq "POST" -and $path -eq "/api/styles/approve") {
                $body = Read-RequestJson $req
                $id = Sanitize-Id $body.id
                $src = Join-Path $DataDir "styles\pending\$id.json"
                $dst = Join-Path $DataDir "styles\approved\$id.json"
                if (-not (Test-Path $src)) { throw "未找到待审核文风: $id" }
                $obj = ([System.IO.File]::ReadAllText($src, [System.Text.Encoding]::UTF8)) | ConvertFrom-Json
                $obj.status = "approved"
                Write-JsonFile $dst $obj
                Remove-Item $src -Force
                Send-Response $res 200 "application/json" (@{ ok = $true; id = $id } | ConvertTo-Json)
                continue
            }

            if ($method -eq "POST" -and $path -eq "/api/styles/unapprove") {
                $body = Read-RequestJson $req
                $id = Sanitize-Id $body.id
                $src = Join-Path $DataDir "styles\approved\$id.json"
                $dst = Join-Path $DataDir "styles\pending\$id.json"
                if (-not (Test-Path $src)) { throw "未找到已入档文风: $id" }
                $obj = ([System.IO.File]::ReadAllText($src, [System.Text.Encoding]::UTF8)) | ConvertFrom-Json
                $obj.status = "pending"
                Write-JsonFile $dst $obj
                Remove-Item $src -Force
                Send-Response $res 200 "application/json" (@{ ok = $true; id = $id } | ConvertTo-Json)
                continue
            }

            if ($method -eq "POST" -and $path -eq "/api/styles/delete") {
                $body = Read-RequestJson $req
                $id = Sanitize-Id $body.id
                $status = if ($body.status -eq "approved") { "approved" } else { "pending" }
                $target = Join-Path $DataDir "styles\$status\$id.json"
                if (Test-Path $target) { Remove-Item $target -Force }
                Send-Response $res 200 "application/json" (@{ ok = $true } | ConvertTo-Json)
                continue
            }

            if ($method -eq "POST" -and $path -eq "/api/rules/save") {
                $body = Read-RequestJson $req
                $id = Sanitize-Id $body.id
                $obj = [ordered]@{
                    id              = $id
                    name            = [string]$body.name
                    category        = [string]$body.category
                    order           = [int]$body.order
                    enabled_default = [bool]$body.enabled_default
                    description     = [string]$body.description
                    content         = [string]$body.content
                }
                Write-JsonFile (Join-Path $DataDir "rules\$id.json") $obj
                Send-Response $res 200 "application/json" (@{ ok = $true; item = $obj } | ConvertTo-Json -Depth 6)
                continue
            }

            if ($method -eq "POST" -and $path -eq "/api/rules/delete") {
                $body = Read-RequestJson $req
                $id = Sanitize-Id $body.id
                $target = Join-Path $DataDir "rules\$id.json"
                if (Test-Path $target) { Remove-Item $target -Force }
                Send-Response $res 200 "application/json" (@{ ok = $true } | ConvertTo-Json)
                continue
            }

            if ($method -eq "POST" -and $path -eq "/api/presets/save") {
                $body = Read-RequestJson $req
                $id = Sanitize-Id $body.id
                $obj = [ordered]@{
                    id            = $id
                    name          = [string]$body.name
                    description   = [string]$body.description
                    style_id      = [string]$body.style_id
                    rule_ids      = @($body.rule_ids)
                    character_ids = @($body.character_ids)
                    polisher_id   = [string]$body.polisher_id
                    model         = [string]$body.model
                    draft_temp    = [double]$body.draft_temp
                    polish_temp   = [double]$body.polish_temp
                }
                Write-JsonFile (Join-Path $DataDir "presets\$id.json") $obj
                Send-Response $res 200 "application/json" (@{ ok = $true; item = $obj } | ConvertTo-Json -Depth 6)
                continue
            }

            if ($method -eq "POST" -and $path -eq "/api/presets/delete") {
                $body = Read-RequestJson $req
                $id = Sanitize-Id $body.id
                $target = Join-Path $DataDir "presets\$id.json"
                if (Test-Path $target) { Remove-Item $target -Force }
                Send-Response $res 200 "application/json" (@{ ok = $true } | ConvertTo-Json)
                continue
            }

            if ($method -eq "POST" -and $path -eq "/api/characters/save") {
                $body = Read-RequestJson $req
                $id = Sanitize-Id $body.id
                $obj = [ordered]@{
                    id      = $id
                    name    = [string]$body.name
                    role    = [string]$body.role
                    content = [string]$body.content
                }
                Write-JsonFile (Join-Path $DataDir "characters\$id.json") $obj
                Send-Response $res 200 "application/json" (@{ ok = $true; item = $obj } | ConvertTo-Json -Depth 6)
                continue
            }

            # Real-time SSE Streaming Endpoint (supports Draft+Polish or Polish-Only)
            if ($method -eq "POST" -and $path -eq "/api/generate_stream") {
                $body = Read-RequestJson $req
                $provider = if ($body.provider) { [string]$body.provider } else { "deepseek" }
                $cfg = Resolve-ProviderConfig -Provider $provider -CustomBase ([string]$body.api_base) -CustomKey ([string]$body.api_key)
                $model = if ($body.model) { [string]$body.model } else { "deepseek-chat" }
                $draftTemp = if ($null -ne $body.draft_temp) { [double]$body.draft_temp } else { 0.85 }
                $polishTemp = if ($null -ne $body.polish_temp) { [double]$body.polish_temp } else { 0.65 }

                $res.StatusCode = 200
                $res.ContentType = "text/event-stream; charset=utf-8"
                $res.Headers.Add("Cache-Control", "no-cache")
                $res.Headers.Add("Access-Control-Allow-Origin", "*")
                $res.SendChunked = $true
                $outStream = $res.OutputStream

                try {
                    $draft = ""
                    if ($body.polish_only -and $body.existing_draft) {
                        $draft = [string]$body.existing_draft
                    } else {
                        Write-SseEvent $outStream "stage" @{ stage = "draft"; message = "正在流式生成初稿..." }
                        $draft = Invoke-LLMStream -System ([string]$body.system_prompt) -User ([string]$body.scene_card) -Model $model -Temp $draftTemp -ApiBase $cfg.ApiBase -ApiKey $cfg.ApiKey -Stage "draft" -OutStream $outStream
                    }

                    $final = $draft
                    if ($body.enable_polish -and $body.polisher_prompt) {
                        Write-SseEvent $outStream "stage" @{ stage = "polish"; message = "初稿完成，毒舌主编正在逐句流式润色..." }
                        $final = Invoke-LLMStream -System ([string]$body.polisher_prompt) -User ("请润色以下初稿：`n`n" + $draft) -Model $model -Temp $polishTemp -ApiBase $cfg.ApiBase -ApiKey $cfg.ApiKey -Stage "polish" -OutStream $outStream
                    }

                    $savedPath = ""
                    if ($body.save_filename) {
                        $fn = Sanitize-Id ([string]$body.save_filename)
                        $savedPath = Join-Path $OutDir "$fn.md"
                        [System.IO.File]::WriteAllText($savedPath, $final, [System.Text.UTF8Encoding]::new($false))
                    }

                    Write-SseEvent $outStream "done" @{ ok = $true; draft = $draft; final = $final; saved_path = $savedPath }
                } catch {
                    Write-SseEvent $outStream "error" @{ ok = $false; error = $_.Exception.Message }
                } finally {
                    $outStream.Close()
                }
                continue
            }

            Send-Response $res 404 "application/json" (@{ ok = $false; error = "Not Found: $path" } | ConvertTo-Json)
        } catch {
            Write-Host "[Error] $($_.Exception.Message)" -ForegroundColor Red
            try { Send-Response $res 500 "application/json" (@{ ok = $false; error = $_.Exception.Message } | ConvertTo-Json) } catch {}
        }
    }
} finally {
    $listener.Stop()
    $listener.Close()
}
