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

function Get-ApiConfig {
    $apiKey = ""
    $apiBase = "https://api.deepseek.com/chat/completions"

    $candidates = @(
        (Join-Path $RootDir ".env"),
        (Join-Path $RootDir ".tmp"),
        (Join-Path (Split-Path -Parent $RootDir) ".tmp")
    )
    foreach ($file in $candidates) {
        if (Test-Path $file) {
            $lines = Get-Content $file -Encoding UTF8
            foreach ($line in $lines) {
                $t = $line.Trim()
                if (-not $t -or $t.StartsWith("#")) { continue }
                if ($t -match "^(?:APIKEY|DEEPSEEK_API_KEY|OPENAI_API_KEY)=(.+)$") {
                    if (-not $apiKey) { $apiKey = $Matches[1].Trim().Trim('"').Trim("'") }
                } elseif ($t -match "^API_BASE=(.+)$") {
                    $apiBase = $Matches[1].Trim().Trim('"').Trim("'")
                } elseif ($t -match "^sk-[A-Za-z0-9_-]+$" -and -not $apiKey) {
                    $apiKey = $t
                }
            }
        }
        if ($apiKey) { break }
    }
    if (-not $apiKey -and $env:DEEPSEEK_API_KEY) { $apiKey = $env:DEEPSEEK_API_KEY }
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
            $obj = $raw | ConvertFrom-Json
            $list += $obj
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

function Invoke-LLM {
    param([string]$System, [string]$User, [string]$Model, [double]$Temp)
    $cfg = Get-ApiConfig
    if (-not $cfg.ApiKey) { throw "未检测到 API Key，请在 .env 或 .tmp 中配置 APIKEY=sk-..." }

    $wc = New-Object System.Net.WebClient
    $wc.Encoding = [System.Text.Encoding]::UTF8
    $wc.Headers.Add("Authorization", "Bearer $($cfg.ApiKey)")
    $wc.Headers.Add("Content-Type", "application/json; charset=utf-8")

    $payload = @{
        model = $Model
        temperature = $Temp
        max_tokens = 4096
        messages = @(
            @{ role = "system"; content = $System },
            @{ role = "user"; content = $User }
        )
    } | ConvertTo-Json -Depth 5 -Compress

    $respJson = $wc.UploadString($cfg.ApiBase, "POST", $payload)
    $resp = $respJson | ConvertFrom-Json
    return $resp.choices[0].message.content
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
Write-Host "Novel Writer Studio listening on http://127.0.0.1:$Port/" -ForegroundColor Cyan
Write-Host "Press Ctrl+C to stop."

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
                $cfg = Get-ApiConfig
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
                $target = Join-Path $DataDir "styles\$status\$id.json"
                Write-JsonFile $target $obj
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

            if ($method -eq "POST" -and $path -eq "/api/generate") {
                $body = Read-RequestJson $req
                $model = if ($body.model) { [string]$body.model } else { "deepseek-chat" }
                $draftTemp = if ($null -ne $body.draft_temp) { [double]$body.draft_temp } else { 0.85 }
                $polishTemp = if ($null -ne $body.polish_temp) { [double]$body.polish_temp } else { 0.65 }

                Write-Host "[Generate] Draft ($model, temp=$draftTemp)..." -ForegroundColor Yellow
                $draft = Invoke-LLM -System ([string]$body.system_prompt) -User ([string]$body.scene_card) -Model $model -Temp $draftTemp
                $final = $draft

                if ($body.enable_polish -and $body.polisher_prompt) {
                    Write-Host "[Generate] Polishing (temp=$polishTemp)..." -ForegroundColor Green
                    $final = Invoke-LLM -System ([string]$body.polisher_prompt) -User ("请润色以下初稿：`n`n" + $draft) -Model $model -Temp $polishTemp
                }

                $savedPath = ""
                if ($body.save_filename) {
                    $fn = Sanitize-Id ([string]$body.save_filename)
                    $savedPath = Join-Path $OutDir "$fn.md"
                    [System.IO.File]::WriteAllText($savedPath, $final, [System.Text.UTF8Encoding]::new($false))
                }

                Send-Response $res 200 "application/json" (@{
                    ok         = $true
                    draft      = $draft
                    final      = $final
                    saved_path = $savedPath
                } | ConvertTo-Json -Depth 5)
                continue
            }

            Send-Response $res 404 "application/json" (@{ ok = $false; error = "Not Found: $path" } | ConvertTo-Json)
        } catch {
            Write-Host "[Error] $($_.Exception.Message)" -ForegroundColor Red
            Send-Response $res 500 "application/json" (@{ ok = $false; error = $_.Exception.Message } | ConvertTo-Json)
        }
    }
} finally {
    $listener.Stop()
    $listener.Close()
}
