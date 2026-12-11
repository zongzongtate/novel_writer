param(
    [int]$Port = 8787,
    [switch]$OpenBrowser
)

$ErrorActionPreference = "Stop"
$RootDir     = Split-Path -Parent $MyInvocation.MyCommand.Path
$DataDir     = Join-Path $RootDir "data"
$ProjectsDir = Join-Path $RootDir "projects"
$ArchiveDir  = Join-Path $ProjectsDir "_archive"
$UiFile      = Join-Path $RootDir "ui\index.html"
$OutDir      = Join-Path $RootDir "outputs"

foreach ($p in @(
    (Join-Path $DataDir "styles\approved"),
    (Join-Path $DataDir "styles\pending"),
    (Join-Path $DataDir "rules"),
    (Join-Path $DataDir "polishers"),
    (Join-Path $DataDir "characters"),
    (Join-Path $DataDir "presets"),
    $ProjectsDir,
    $ArchiveDir,
    $OutDir
)) {
    if (-not (Test-Path $p)) { New-Item -ItemType Directory -Path $p -Force | Out-Null }
}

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
                if ($t -match "^(?:export\s+)?([A-Za-z0-9_]+)\s*=\s*(.+)$") {
                    $val = $Matches[2].Trim()
                    if (($val.StartsWith('"') -and $val.EndsWith('"')) -or ($val.StartsWith("'") -and $val.EndsWith("'"))) {
                        $val = $val.Substring(1, $val.Length - 2)
                    }
                    $map[$Matches[1].Trim().ToUpper()] = $val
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
    $requiresKey = $true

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
        "custom" {
            $apiBase = if ($envMap["CUSTOM_API_BASE"]) { $envMap["CUSTOM_API_BASE"] } else { "http://127.0.0.1:11434/v1/chat/completions" }
            $apiKey = if ($envMap["CUSTOM_API_KEY"]) { $envMap["CUSTOM_API_KEY"] } else { $env:CUSTOM_API_KEY }
            $requiresKey = $false
        }
        default {
            $apiBase = if ($envMap["API_BASE"]) { $envMap["API_BASE"] } else { "https://api.deepseek.com/chat/completions" }
            $apiKey = if ($envMap["DEEPSEEK_API_KEY"]) { $envMap["DEEPSEEK_API_KEY"] } elseif ($envMap["APIKEY"]) { $envMap["APIKEY"] } else { $env:DEEPSEEK_API_KEY }
        }
    }

    if ($CustomBase) { $apiBase = $CustomBase }
    if ($CustomKey)  { $apiKey  = $CustomKey }
    return @{
        ApiKey      = [string]$apiKey
        ApiBase     = [string]$apiBase
        RequiresKey = $requiresKey
        Ready       = ([bool]$apiKey -or (-not $requiresKey))
    }
}

function Get-ProvidersStatus {
    $status = [ordered]@{}
    foreach ($p in @("deepseek", "minimax", "venice", "openrouter", "qwen", "custom")) {
        $cfg = Resolve-ProviderConfig -Provider $p
        $status[$p] = [bool]$cfg.Ready
    }
    return $status
}

function Get-QueryMap {
    param($Request)
    $qmap = @{}
    $rawQuery = $Request.Url.Query
    if (-not $rawQuery) { return $qmap }
    $trimmed = $rawQuery.TrimStart('?')
    foreach ($pair in ($trimmed -split '&')) {
        if (-not $pair) { continue }
        $idx = $pair.IndexOf('=')
        try {
            if ($idx -ge 0) {
                $k = [System.Uri]::UnescapeDataString($pair.Substring(0, $idx).Replace('+', '%20'))
                $v = [System.Uri]::UnescapeDataString($pair.Substring($idx + 1).Replace('+', '%20'))
                $qmap[$k] = $v
            } else {
                $k = [System.Uri]::UnescapeDataString($pair.Replace('+', '%20'))
                $qmap[$k] = ""
            }
        } catch {
            if ($idx -ge 0) {
                $qmap[$pair.Substring(0, $idx)] = $pair.Substring($idx + 1)
            }
        }
    }
    return $qmap
}

function Sanitize-Id {
    param([string]$Id)
    $clean = ($Id -replace '[^a-zA-Z0-9_\-\u4e00-\u9fa5]', '_')
    if (-not $clean -or $clean -match '^_+$') { $clean = "item_" + [DateTimeOffset]::UtcNow.ToUnixTimeSeconds() }
    return $clean
}

function Clean-MarkdownFence {
    param([string]$Text)
    if (-not $Text) { return "" }
    $t = $Text.Trim()
    if ($t -match '(?s)^```(?:markdown|md)?\s*\r?\n(.*?)\r?\n```\s*$') {
        return $Matches[1].Trim()
    }
    return $t
}

function Read-TextSafe {
    param([string]$Path)
    if (Test-Path $Path) { return [System.IO.File]::ReadAllText($Path, [System.Text.Encoding]::UTF8) }
    return ""
}

function Write-TextSafe {
    param([string]$Path, [string]$Text)
    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    [System.IO.File]::WriteAllText($Path, $Text, [System.Text.UTF8Encoding]::new($false))
}

function Read-JsonDir {
    param([string]$DirPath)
    $list = @()
    if (-not (Test-Path $DirPath)) { return $list }
    Get-ChildItem -Path $DirPath -Filter "*.json" | Sort-Object Name | ForEach-Object {
        try {
            $raw = Read-TextSafe $_.FullName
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
    Write-TextSafe $Path $json
}

function Get-ProjectList {
    $active = @()
    Get-ChildItem -Path $ProjectsDir -Directory | Where-Object { $_.Name -ne "_archive" } | Sort-Object Name | ForEach-Object {
        $metaPath = Join-Path $_.FullName "book.json"
        $meta = if (Test-Path $metaPath) {
            try { (Read-TextSafe $metaPath) | ConvertFrom-Json } catch { @{ id = $_.Name; title = $_.Name; genre = ""; created_at = "" } }
        } else {
            @{ id = $_.Name; title = $_.Name; genre = ""; created_at = "" }
        }
        $chapDir = Join-Path $_.FullName "chapters"
        $chapCount = if (Test-Path $chapDir) { @(Get-ChildItem -Path $chapDir -Recurse -Filter "*.md").Count } else { 0 }
        $active += [ordered]@{
            id            = $_.Name
            title         = if ($meta.title) { [string]$meta.title } else { $_.Name }
            genre         = [string]$meta.genre
            preset_id     = [string]$meta.preset_id
            chapter_count = $chapCount
            archived      = $false
        }
    }
    $archived = @()
    if (Test-Path $ArchiveDir) {
        Get-ChildItem -Path $ArchiveDir -Directory | Sort-Object Name | ForEach-Object {
            $metaPath = Join-Path $_.FullName "book.json"
            $meta = if (Test-Path $metaPath) {
                try { (Read-TextSafe $metaPath) | ConvertFrom-Json } catch { @{ id = $_.Name; title = $_.Name; genre = "" } }
            } else {
                @{ id = $_.Name; title = $_.Name; genre = "" }
            }
            $chapDir = Join-Path $_.FullName "chapters"
            $chapCount = if (Test-Path $chapDir) { @(Get-ChildItem -Path $chapDir -Recurse -Filter "*.md").Count } else { 0 }
            $archived += [ordered]@{
                id            = $_.Name
                title         = if ($meta.title) { [string]$meta.title } else { $_.Name }
                genre         = [string]$meta.genre
                chapter_count = $chapCount
                archived      = $true
            }
        }
    }
    return @{ active = $active; archived = $archived }
}

function Resolve-BookDir {
    param([string]$BookId, [bool]$PreferArchived = $false)
    $id = Sanitize-Id $BookId
    $actDir = Join-Path $ProjectsDir $id
    $arcDir = Join-Path $ArchiveDir $id
    if ($PreferArchived) {
        if (Test-Path $arcDir) { return @{ Id = $id; Dir = $arcDir; Archived = $true } }
        if (Test-Path $actDir) { return @{ Id = $id; Dir = $actDir; Archived = $false } }
    } else {
        if (Test-Path $actDir) { return @{ Id = $id; Dir = $actDir; Archived = $false } }
        if (Test-Path $arcDir) { return @{ Id = $id; Dir = $arcDir; Archived = $true } }
    }
    throw "未找到作品目录: $id"
}

function Get-ProjectDetail {
    param([string]$BookId, [bool]$PreferArchived = $false)
    $loc = Resolve-BookDir -BookId $BookId -PreferArchived $PreferArchived
    $id = $loc.Id
    $bDir = $loc.Dir
    $metaPath = Join-Path $bDir "book.json"
    $meta = if (Test-Path $metaPath) {
        try { (Read-TextSafe $metaPath) | ConvertFrom-Json } catch { @{ id = $id; title = $id; genre = ""; preset_id = "" } }
    } else {
        @{ id = $id; title = $id; genre = ""; preset_id = "" }
    }

    $chapDir = Join-Path $bDir "chapters"
    $volumes = @()
    $allChapters = @()
    if (Test-Path $chapDir) {
        Get-ChildItem -Path $chapDir -Directory | Sort-Object Name | ForEach-Object {
            $vName = $_.Name
            $vChaps = @()
            Get-ChildItem -Path $_.FullName -Filter "*.md" | Sort-Object Name | ForEach-Object {
                $cObj = [ordered]@{
                    volume   = $vName
                    filename = $_.Name
                    rel_path = "$vName/$($_.Name)"
                    chars    = (Read-TextSafe $_.FullName).Length
                }
                $vChaps += $cObj
                $allChapters += $cObj
            }
            $volumes += [ordered]@{ name = $vName; chapters = $vChaps }
        }
    }

    $lastChapterTail = ""
    $lastChapterName = ""
    if ($allChapters.Count -gt 0) {
        $last = $allChapters[$allChapters.Count - 1]
        $lastChapterName = $last.rel_path
        $fullLast = Read-TextSafe (Join-Path $chapDir $last.rel_path)
        $lastChapterTail = if ($fullLast.Length -gt 1500) { $fullLast.Substring($fullLast.Length - 1500) } else { $fullLast }
    }

    return [ordered]@{
        id                = $id
        archived          = [bool]$loc.Archived
        meta              = $meta
        bible             = Read-TextSafe (Join-Path $bDir "00_设定圣经.md")
        outline           = Read-TextSafe (Join-Path $bDir "01_全书总纲与分卷计划.md")
        tracker           = Read-TextSafe (Join-Path $bDir "02_记忆与状态追踪表.md")
        volumes           = $volumes
        chapter_count     = $allChapters.Count
        last_chapter_name = $lastChapterName
        last_chapter_tail = $lastChapterTail
    }
}

function Write-SseEvent {
    param($Stream, [string]$EventName, $DataObj)
    $json = $DataObj | ConvertTo-Json -Depth 6 -Compress
    $chunk = "event: $EventName`ndata: $json`n`n"
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($chunk)
    $Stream.Write($bytes, 0, $bytes.Length)
    $Stream.Flush()
}

function Format-WebExceptionDetail {
    param($Exception)
    $baseMsg = $Exception.Message
    if ($Exception -is [System.Net.WebException] -and $Exception.Response) {
        try {
            $resp = [System.Net.HttpWebResponse]$Exception.Response
            $code = [int]$resp.StatusCode
            $errStream = $resp.GetResponseStream()
            if ($errStream) {
                $sr = New-Object System.IO.StreamReader($errStream, [System.Text.Encoding]::UTF8)
                $rawBody = $sr.ReadToEnd()
                $sr.Close()
                if ($rawBody) {
                    try {
                        $errObj = $rawBody | ConvertFrom-Json
                        if ($errObj.error -and $errObj.error.message) {
                            return "HTTP $code - $($errObj.error.message)"
                        }
                        if ($errObj.message) {
                            return "HTTP $code - $($errObj.message)"
                        }
                        if ($errObj.base_resp -and $errObj.base_resp.status_msg) {
                            return "HTTP $code - $($errObj.base_resp.status_msg)"
                        }
                    } catch {}
                    $snippet = if ($rawBody.Length -gt 300) { $rawBody.Substring(0, 300) + "..." } else { $rawBody }
                    return "HTTP $code - $snippet"
                }
            }
            return "HTTP $code - $baseMsg"
        } catch {}
    }
    return $baseMsg
}

function Invoke-LLMStream {
    param(
        [string]$System,
        [string]$User,
        [string]$Model,
        [double]$Temp,
        [string]$ApiBase,
        [string]$ApiKey,
        [bool]$RequiresKey = $true,
        [string]$Provider = "deepseek",
        [string]$Stage = "draft",
        $OutStream = $null
    )
    if ($RequiresKey -and -not $ApiKey) {
        throw "未检测到平台 [$Provider] 的 API Key，请在 .env/.tmp 中配置或在「高级」栏临时填入 Key。"
    }
    if (-not $ApiBase) {
        throw "API 接口地址不能为空。"
    }

    try {
        [System.Net.ServicePointManager]::SecurityProtocol = [System.Net.SecurityProtocolType]::Tls12 -bor 12288
    } catch {
        [System.Net.ServicePointManager]::SecurityProtocol = [System.Net.SecurityProtocolType]::Tls12
    }

    $httpReq = [System.Net.HttpWebRequest]::Create($ApiBase)
    $httpReq.Method = "POST"
    $httpReq.ContentType = "application/json; charset=utf-8"
    if ($ApiKey) {
        $httpReq.Headers.Add("Authorization", "Bearer $ApiKey")
    }
    $httpReq.AllowReadStreamBuffering = $false
    $httpReq.Timeout = 240000
    $httpReq.ReadWriteTimeout = 240000

    $maxTok = if ($Model -match '(?i)(reasoner|r1|qwq|thinking)') { 8192 } else { 4096 }
    $payload = @{
        model       = $Model
        temperature = $Temp
        max_tokens  = $maxTok
        stream      = $true
        messages    = @(
            @{ role = "system"; content = $System },
            @{ role = "user"; content = $User }
        )
    } | ConvertTo-Json -Depth 5 -Compress

    $reqBytes = [System.Text.Encoding]::UTF8.GetBytes($payload)
    $httpReq.ContentLength = $reqBytes.Length
    try {
        $reqStream = $httpReq.GetRequestStream()
        $reqStream.Write($reqBytes, 0, $reqBytes.Length)
        $reqStream.Close()
    } catch {
        throw (Format-WebExceptionDetail $_.Exception)
    }

    $sb = New-Object System.Text.StringBuilder
    $httpResp = $null
    try {
        $httpResp = $httpReq.GetResponse()
    } catch {
        throw (Format-WebExceptionDetail $_.Exception)
    }

    $clientDisconnected = $false
    $thinkChars = 0
    $thinkChunkCount = 0
    try {
        $respStream = $httpResp.GetResponseStream()
        $reader = New-Object System.IO.StreamReader($respStream, [System.Text.Encoding]::UTF8)
        while (-not $reader.EndOfStream) {
            $line = $reader.ReadLine()
            if (-not $line) { continue }
            if ($line.StartsWith("data:")) {
                $dataStr = $line.Substring(5).Trim()
                if ($dataStr -eq "[DONE]") { break }
                $chunkObj = $null
                try { $chunkObj = $dataStr | ConvertFrom-Json } catch { continue }
                if ($chunkObj.error -and $chunkObj.error.message) {
                    throw [string]$chunkObj.error.message
                }
                if ($chunkObj.base_resp -and $chunkObj.base_resp.status_code -and [int]$chunkObj.base_resp.status_code -ne 0) {
                    throw "MiniMax 错误 ($($chunkObj.base_resp.status_code)): $($chunkObj.base_resp.status_msg)"
                }
                if ($chunkObj.choices -and $chunkObj.choices.Count -gt 0) {
                    $deltaObj = $chunkObj.choices[0].delta
                    if ($deltaObj) {
                        $rDelta = [string]$deltaObj.reasoning_content
                        if ($rDelta -and $OutStream) {
                            $thinkChars += $rDelta.Length
                            $thinkChunkCount++
                            if ($thinkChunkCount -eq 1 -or ($thinkChunkCount % 12 -eq 0)) {
                                try {
                                    Write-SseEvent $OutStream "thinking" @{ stage = $Stage; chars = $thinkChars }
                                } catch {
                                    $clientDisconnected = $true
                                    $httpReq.Abort()
                                    break
                                }
                            }
                        }
                        $delta = [string]$deltaObj.content
                        if ($delta) {
                            [void]$sb.Append($delta)
                            if ($OutStream) {
                                try {
                                    Write-SseEvent $OutStream "delta" @{ stage = $Stage; text = $delta }
                                } catch {
                                    $clientDisconnected = $true
                                    $httpReq.Abort()
                                    break
                                }
                            }
                        }
                    }
                }
            }
        }
        $reader.Close()
    } finally {
        if ($httpResp) { try { $httpResp.Close() } catch {} }
    }
    if ($clientDisconnected) {
        throw "__CLIENT_ABORTED__"
    }
    return $sb.ToString()
}

function Invoke-LLMOnce {
    param(
        [string]$System,
        [string]$User,
        [string]$Model,
        [double]$Temp,
        [string]$ApiBase,
        [string]$ApiKey,
        [bool]$RequiresKey = $true,
        [string]$Provider = "deepseek"
    )
    return Invoke-LLMStream -System $System -User $User -Model $Model -Temp $Temp -ApiBase $ApiBase -ApiKey $ApiKey -RequiresKey $RequiresKey -Provider $Provider -Stage "once" -OutStream $null
}

function Add-LocalCorsHeader {
    param($Request, $Response)
    $origin = $Request.Headers["Origin"]
    if ($origin -and $origin -match '^https?://(127\.0\.0\.1|localhost)(:\d+)?$') {
        $Response.Headers.Add("Access-Control-Allow-Origin", $origin)
    }
}

function Send-Response {
    param($Request, $Response, [int]$StatusCode, [string]$ContentType, [string]$Body)
    $Response.StatusCode = $StatusCode
    $Response.ContentType = "$ContentType; charset=utf-8"
    Add-LocalCorsHeader $Request $Response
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
$urlPrefix = "http://127.0.0.1:$Port/"
$listener.Prefixes.Add($urlPrefix)
try {
    $listener.Start()
} catch [System.Net.HttpListenerException] {
    Write-Host "检测到端口 $Port 已被占用（可能已有一个 Novel Writer Studio 正在运行）。" -ForegroundColor Yellow
    if ($OpenBrowser) {
        Start-Process $urlPrefix | Out-Null
    }
    exit 0
}

Write-Host "Novel Writer Studio V2 (Full Pipeline + Streaming + Editable Diff) running on $urlPrefix" -ForegroundColor Cyan
if ($OpenBrowser) {
    Start-Process $urlPrefix | Out-Null
}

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
                Send-Response $req $res 204 "text/plain" ""
                continue
            }

            if ($method -eq "GET" -and ($path -eq "/" -or $path -eq "/index.html")) {
                $html = Read-TextSafe $UiFile
                Send-Response $req $res 200 "text/html" $html
                continue
            }

            if ($method -eq "GET" -and $path -eq "/api/state") {
                $cfg = Resolve-ProviderConfig -Provider "deepseek"
                $pStatus = Get-ProvidersStatus
                $anyRealKey = [bool]($pStatus.deepseek -or $pStatus.minimax -or $pStatus.venice -or $pStatus.openrouter -or $pStatus.qwen)
                $state = @{
                    has_key         = $anyRealKey
                    providers_ready = $pStatus
                    api_base        = $cfg.ApiBase
                    styles          = @{
                        approved = @(Read-JsonDir (Join-Path $DataDir "styles\approved"))
                        pending  = @(Read-JsonDir (Join-Path $DataDir "styles\pending"))
                    }
                    rules           = @(Read-JsonDir (Join-Path $DataDir "rules") | Sort-Object order)
                    polishers       = @(Read-JsonDir (Join-Path $DataDir "polishers"))
                    characters      = @(Read-JsonDir (Join-Path $DataDir "characters"))
                    presets         = @(Read-JsonDir (Join-Path $DataDir "presets"))
                    projects        = Get-ProjectList
                }
                Send-Response $req $res 200 "application/json" ($state | ConvertTo-Json -Depth 10)
                continue
            }

            # --- PROJECT / BOOK WORKFLOW ENDPOINTS ---
            if ($method -eq "POST" -and $path -eq "/api/projects/create") {
                $body = Read-RequestJson $req
                $title = ([string]$body.title).Trim()
                if (-not $title) { throw "书名不能为空" }
                $rawId = if ($body.id -and ([string]$body.id).Trim()) { ([string]$body.id).Trim() } else { $title }
                $id = Sanitize-Id $rawId
                $bDir = Join-Path $ProjectsDir $id
                if (Test-Path $bDir) { throw "作品目录已存在: $id" }
                New-Item -ItemType Directory -Path (Join-Path $bDir "chapters\01_第一卷") -Force | Out-Null

                $charIds = @()
                if ($null -ne $body.character_ids) {
                    foreach ($cid in @($body.character_ids)) {
                        if ($cid) { $charIds += [string]$cid }
                    }
                }

                $meta = [ordered]@{
                    id            = $id
                    title         = $title
                    genre         = [string]$body.genre
                    preset_id     = [string]$body.preset_id
                    character_ids = $charIds
                    created_at    = (Get-Date).ToString("yyyy-MM-dd HH:mm:ss")
                }
                Write-JsonFile (Join-Path $bDir "book.json") $meta

                $allChars = @(Read-JsonDir (Join-Path $DataDir "characters"))
                $charRows = @()
                $bibleCharLines = @()
                foreach ($cid in $charIds) {
                    $cObj = $allChars | Where-Object { $_.id -eq $cid } | Select-Object -First 1
                    if ($cObj) {
                        $shortName = ([string]$cObj.name -split '[（\(]')[0].Trim()
                        if (-not $shortName) { $shortName = [string]$cObj.name }
                        $charRows += "| **$shortName** |  |  |  |"
                        $roleLabel = if ($cObj.role) { [string]$cObj.role } else { "核心角色" }
                        $bibleCharLines += "* ${roleLabel}（$shortName）："
                    }
                }
                if ($charRows.Count -eq 0) {
                    $charRows = @(
                        "| **主角A** |  |  |  |",
                        "| **主角B** |  |  |  |"
                    )
                    $bibleCharLines = @(
                        "* 主角A：",
                        "* 主角B："
                    )
                }

                $defaultBible = if ($body.bible) { [string]$body.bible } else {
                    "# 00_设定圣经（$title）`n`n## 1. 核心基调与世界观`n* 题材：$($body.genre)`n* 核心冲突：`n`n## 2. 核心角色设定`n$($bibleCharLines -join "`n")`n`n## 3. 核心红线与伏笔规则`n* `n"
                }
                $defaultOutline = if ($body.outline) { [string]$body.outline } else {
                    "# 01_全书总纲与分卷计划（$title）`n`n## 第一卷：`n* 核心看点：`n* 关键节点：`n  1. `n  2. `n`n## 第二卷：`n* 核心看点：`n"
                }
                $defaultTracker = if ($body.tracker) { [string]$body.tracker } else {
                    "# 02_记忆与状态追踪表（$title）`n`n## 1. 当前时间线与进度`n* **当前卷**：第一卷（尚未开篇）`n* **当前时间**：`n* **核心关系状态**：`n`n## 2. 角色状态追踪`n| 角色 | 当前位置/身份 | 情感与关系状态 | 关键伏笔 |`n| :--- | :--- | :--- | :--- |`n$($charRows -join "`n")`n`n## 3. 未回收伏笔与关键物品`n* `n"
                }

                Write-TextSafe (Join-Path $bDir "00_设定圣经.md") $defaultBible
                Write-TextSafe (Join-Path $bDir "01_全书总纲与分卷计划.md") $defaultOutline
                Write-TextSafe (Join-Path $bDir "02_记忆与状态追踪表.md") $defaultTracker

                Send-Response $req $res 200 "application/json" (@{ ok = $true; project = (Get-ProjectDetail -BookId $id) } | ConvertTo-Json -Depth 10)
                continue
            }

            if ($method -eq "POST" -and $path -eq "/api/projects/update_meta") {
                $body = Read-RequestJson $req
                $id = Sanitize-Id ([string]$body.book_id)
                $bDir = Join-Path $ProjectsDir $id
                if (-not (Test-Path $bDir)) { throw "未找到连载中作品（归档作品只读）: $id" }
                $metaPath = Join-Path $bDir "book.json"
                $oldMeta = if (Test-Path $metaPath) { (Read-TextSafe $metaPath) | ConvertFrom-Json } else { @{ id = $id; title = $id; genre = ""; created_at = "" } }

                $charIds = @()
                if ($null -ne $body.character_ids) {
                    foreach ($cid in @($body.character_ids)) {
                        if ($cid) { $charIds += [string]$cid }
                    }
                } elseif ($null -ne $oldMeta.character_ids) {
                    foreach ($cid in @($oldMeta.character_ids)) {
                        if ($cid) { $charIds += [string]$cid }
                    }
                }

                $newMeta = [ordered]@{
                    id            = $id
                    title         = if ($body.title) { [string]$body.title } else { [string]$oldMeta.title }
                    genre         = if ($null -ne $body.genre) { [string]$body.genre } else { [string]$oldMeta.genre }
                    preset_id     = if ($null -ne $body.preset_id) { [string]$body.preset_id } else { [string]$oldMeta.preset_id }
                    character_ids = $charIds
                    created_at    = if ($oldMeta.created_at) { [string]$oldMeta.created_at } else { (Get-Date).ToString("yyyy-MM-dd HH:mm:ss") }
                }
                Write-JsonFile $metaPath $newMeta
                Send-Response $req $res 200 "application/json" (@{ ok = $true; meta = $newMeta } | ConvertTo-Json -Depth 6)
                continue
            }

            if ($method -eq "GET" -and $path -eq "/api/projects/detail") {
                $q = Get-QueryMap $req
                $bookId = $q["id"]
                if (-not $bookId) { throw "缺少 id 参数" }
                $preferArch = ($q["archived"] -eq "1" -or $q["archived"] -eq "true")
                $detail = Get-ProjectDetail -BookId $bookId -PreferArchived $preferArch
                Send-Response $req $res 200 "application/json" (@{ ok = $true; project = $detail } | ConvertTo-Json -Depth 10)
                continue
            }

            if ($method -eq "POST" -and $path -eq "/api/projects/save_doc") {
                $body = Read-RequestJson $req
                $id = Sanitize-Id ([string]$body.book_id)
                $bDir = Join-Path $ProjectsDir $id
                if (-not (Test-Path $bDir)) { throw "未找到连载中作品（归档作品需先恢复才能修改）: $id" }
                $docMap = @{
                    "bible"   = "00_设定圣经.md"
                    "outline" = "01_全书总纲与分卷计划.md"
                    "tracker" = "02_记忆与状态追踪表.md"
                }
                $docKey = [string]$body.doc_type
                if (-not $docMap.ContainsKey($docKey)) { throw "无效的文档类型: $docKey" }
                Write-TextSafe (Join-Path $bDir $docMap[$docKey]) ([string]$body.content)
                Send-Response $req $res 200 "application/json" (@{ ok = $true } | ConvertTo-Json)
                continue
            }

            if ($method -eq "POST" -and $path -eq "/api/projects/add_volume") {
                $body = Read-RequestJson $req
                $id = Sanitize-Id ([string]$body.book_id)
                $bDir = Join-Path $ProjectsDir $id
                if (-not (Test-Path $bDir)) { throw "未找到连载中作品: $id" }
                $rawVol = ([string]$body.volume_name).Trim()
                if (-not $rawVol) { throw "分卷名不能为空" }
                $vName = Sanitize-Id $rawVol
                $vDir = Join-Path $bDir "chapters\$vName"
                New-Item -ItemType Directory -Path $vDir -Force | Out-Null
                Send-Response $req $res 200 "application/json" (@{ ok = $true; volume = $vName } | ConvertTo-Json)
                continue
            }

            if ($method -eq "POST" -and $path -eq "/api/projects/save_chapter") {
                $body = Read-RequestJson $req
                $id = Sanitize-Id ([string]$body.book_id)
                $bDir = Join-Path $ProjectsDir $id
                if (-not (Test-Path $bDir)) { throw "未找到连载中作品（归档作品需先恢复才能修改）: $id" }
                $rawVol = ([string]$body.volume).Trim()
                $fnRaw = ([string]$body.filename).Trim()
                if (-not $rawVol -or -not $fnRaw) { throw "分卷名与章节文件名不能为空" }
                $vName = Sanitize-Id $rawVol
                if (-not $fnRaw.EndsWith(".md")) { $fnRaw += ".md" }
                $fnClean = (Sanitize-Id ($fnRaw -replace '\.md$', '')) + ".md"
                $target = Join-Path $bDir "chapters\$vName\$fnClean"
                $exists = Test-Path $target
                if ($exists -and -not [bool]$body.overwrite) {
                    Send-Response $req $res 200 "application/json" (@{ ok = $true; exists = $true; saved = $false; rel_path = "$vName/$fnClean"; filename = $fnClean } | ConvertTo-Json)
                    continue
                }
                Write-TextSafe $target ([string]$body.content)
                Send-Response $req $res 200 "application/json" (@{ ok = $true; exists = $exists; saved = $true; rel_path = "$vName/$fnClean"; filename = $fnClean } | ConvertTo-Json)
                continue
            }

            if ($method -eq "POST" -and $path -eq "/api/projects/delete_chapter") {
                $body = Read-RequestJson $req
                $id = Sanitize-Id ([string]$body.book_id)
                $bDir = Join-Path $ProjectsDir $id
                if (-not (Test-Path $bDir)) { throw "未找到连载中作品: $id" }
                $vName = Sanitize-Id ([string]$body.volume)
                $fnRaw = ([string]$body.filename).Trim()
                $fnClean = (Sanitize-Id ($fnRaw -replace '\.md$', '')) + ".md"
                $target = Join-Path $bDir "chapters\$vName\$fnClean"
                if (Test-Path $target) { Remove-Item $target -Force }
                Send-Response $req $res 200 "application/json" (@{ ok = $true } | ConvertTo-Json)
                continue
            }

            if ($method -eq "GET" -and $path -eq "/api/projects/read_chapter") {
                $q = Get-QueryMap $req
                $preferArch = ($q["archived"] -eq "1" -or $q["archived"] -eq "true")
                $loc = Resolve-BookDir -BookId ([string]$q["book_id"]) -PreferArchived $preferArch
                $vName = Sanitize-Id ([string]$q["volume"])
                $fnRaw = [string]$q["filename"]
                $fnClean = (Sanitize-Id ($fnRaw -replace '\.md$', '')) + ".md"
                $target = Join-Path $loc.Dir "chapters\$vName\$fnClean"
                if (-not (Test-Path $target)) { throw "未找到章节文件: $vName/$fnClean" }
                Send-Response $req $res 200 "application/json" (@{ ok = $true; content = (Read-TextSafe $target); filename = $fnClean; volume = $vName } | ConvertTo-Json -Depth 4)
                continue
            }

            if ($method -eq "POST" -and $path -eq "/api/projects/archive") {
                $body = Read-RequestJson $req
                $id = Sanitize-Id ([string]$body.book_id)
                $src = Join-Path $ProjectsDir $id
                if (-not (Test-Path $src)) { throw "未找到作品: $id" }
                $metaPath = Join-Path $src "book.json"
                if (Test-Path $metaPath) {
                    try {
                        $m = (Read-TextSafe $metaPath) | ConvertFrom-Json
                        $m | Add-Member -NotePropertyName "original_id" -NotePropertyValue $id -Force
                        Write-JsonFile $metaPath $m
                    } catch {}
                }
                $stamp = (Get-Date).ToString("yyyyMMdd_HHmmss")
                $dst = Join-Path $ArchiveDir "${id}_${stamp}"
                Move-Item -Path $src -Destination $dst -Force
                Send-Response $req $res 200 "application/json" (@{ ok = $true; archived_as = (Split-Path -Leaf $dst) } | ConvertTo-Json)
                continue
            }

            if ($method -eq "POST" -and $path -eq "/api/projects/unarchive") {
                $body = Read-RequestJson $req
                $id = Sanitize-Id ([string]$body.book_id)
                $src = Join-Path $ArchiveDir $id
                if (-not (Test-Path $src)) { throw "未找到归档作品: $id" }
                $metaPath = Join-Path $src "book.json"
                $baseId = ($id -replace '_\d{8}_\d{4,6}$', '')
                if (Test-Path $metaPath) {
                    try {
                        $m = (Read-TextSafe $metaPath) | ConvertFrom-Json
                        if ($m.original_id) { $baseId = Sanitize-Id ([string]$m.original_id) }
                    } catch {}
                }
                if (-not $baseId) { $baseId = $id }
                $dstId = $baseId
                if (Test-Path (Join-Path $ProjectsDir $dstId)) {
                    $dstId = "${baseId}_" + (Get-Date).ToString("HHmmss")
                }
                $dst = Join-Path $ProjectsDir $dstId
                Move-Item -Path $src -Destination $dst -Force
                $newMetaPath = Join-Path $dst "book.json"
                if (Test-Path $newMetaPath) {
                    try {
                        $m2 = (Read-TextSafe $newMetaPath) | ConvertFrom-Json
                        $m2 | Add-Member -NotePropertyName "id" -NotePropertyValue $dstId -Force
                        Write-JsonFile $newMetaPath $m2
                    } catch {}
                }
                Send-Response $req $res 200 "application/json" (@{ ok = $true; restored_id = $dstId } | ConvertTo-Json)
                continue
            }

            # AI Assistant: Auto-generate Scene Director Card from Bible + Outline + Tracker + User Idea
            if ($method -eq "POST" -and $path -eq "/api/projects/gen_scene_card") {
                $body = Read-RequestJson $req
                $provider = if ($body.provider) { [string]$body.provider } else { "deepseek" }
                $cfg = Resolve-ProviderConfig -Provider $provider -CustomBase ([string]$body.api_base) -CustomKey ([string]$body.api_key)
                $model = if ($body.model) { [string]$body.model } else { "deepseek-chat" }

                $detail = Get-ProjectDetail -BookId ([string]$body.book_id)
                $sys = "你是专业的小说分章策划导演。请根据给出的《设定圣经》、《全书总纲》、《当前记忆与状态追踪表》以及作者的本章简短意图，输出一份结构极其清晰、可直接喂给写作模型的【场景导演卡】。`n必须包含：1. 章节标题建议 2. 空间与外部压迫/氛围 3. 角色当前状态与心理暗流 4. 3~4个必写的电影级微动作与潜台词钩子 5. 伏笔衔接点与目标字数（1600~2500字）。禁止直接写正文，只输出精炼的场景导演卡。"
                $usr = "=== 设定圣经 ===`n$($detail.bible)`n`n=== 全书总纲 ===`n$($detail.outline)`n`n=== 当前记忆与状态追踪表 ===`n$($detail.tracker)`n`n=== 上一章结尾参考 ===`n$($detail.last_chapter_tail)`n`n=== 作者对本章的意图 ===`n$([string]$body.idea)"
                $card = Invoke-LLMOnce -System $sys -User $usr -Model $model -Temp 0.7 -ApiBase $cfg.ApiBase -ApiKey $cfg.ApiKey -RequiresKey $cfg.RequiresKey -Provider $provider
                Send-Response $req $res 200 "application/json" (@{ ok = $true; scene_card = $card } | ConvertTo-Json -Depth 4)
                continue
            }

            # AI Assistant: Propose updated 02_记忆与状态追踪表.md after finishing a chapter
            if ($method -eq "POST" -and $path -eq "/api/projects/propose_tracker_sync") {
                $body = Read-RequestJson $req
                $provider = if ($body.provider) { [string]$body.provider } else { "deepseek" }
                $cfg = Resolve-ProviderConfig -Provider $provider -CustomBase ([string]$body.api_base) -CustomKey ([string]$body.api_key)
                $model = if ($body.model) { [string]$body.model } else { "deepseek-chat" }

                $detail = Get-ProjectDetail -BookId ([string]$body.book_id)
                $sys = "你是严谨的小说连载记忆管理员。请对比【旧版《02_记忆与状态追踪表.md》】与【刚写完的最新章节正文】，输出更新后的完整版《02_记忆与状态追踪表.md》。`n要求：`n1. 严格保留原有 Markdown 标题和表格结构；`n2. 精准更新当前卷、最新章节号、时间线、角色位置/情感变化、新埋下的伏笔或已回收的伏笔；`n3. 绝不遗漏原有尚未回收的重要伏笔；`n4. 只输出更新后的完整 Markdown 内容，不要加代码块包裹或多余解释。"
                $usr = "=== 旧版记忆与状态追踪表 ===`n$($detail.tracker)`n`n=== 最新章节标题：$([string]$body.chapter_title) ===`n$([string]$body.chapter_content)"
                $rawProposed = Invoke-LLMOnce -System $sys -User $usr -Model $model -Temp 0.3 -ApiBase $cfg.ApiBase -ApiKey $cfg.ApiKey -RequiresKey $cfg.RequiresKey -Provider $provider
                $proposed = Clean-MarkdownFence $rawProposed
                Send-Response $req $res 200 "application/json" (@{ ok = $true; old_tracker = $detail.tracker; proposed_tracker = $proposed } | ConvertTo-Json -Depth 4)
                continue
            }

            # --- STYLES / RULES / PRESETS / CHARACTERS / POLISHERS ---
            if ($method -eq "POST" -and $path -eq "/api/styles/save") {
                $body = Read-RequestJson $req
                $id = Sanitize-Id $body.id
                $status = if ($body.status -eq "approved") { "approved" } else { "pending" }
                $tags = @()
                if ($null -ne $body.tags) { foreach ($t in @($body.tags)) { if ($t) { $tags += [string]$t } } }
                $obj = [ordered]@{
                    id            = $id
                    name          = [string]$body.name
                    status        = $status
                    tags          = $tags
                    description   = [string]$body.description
                    prompt        = [string]$body.prompt
                    sample_anchor = [string]$body.sample_anchor
                }
                Write-JsonFile (Join-Path $DataDir "styles\$status\$id.json") $obj
                if ($body.old_id) {
                    $oldId = Sanitize-Id ([string]$body.old_id)
                    if ($oldId -ne $id) {
                        $oldPath = Join-Path $DataDir "styles\$status\$oldId.json"
                        if (Test-Path $oldPath) { Remove-Item $oldPath -Force }
                    }
                }
                Send-Response $req $res 200 "application/json" (@{ ok = $true; item = $obj } | ConvertTo-Json -Depth 6)
                continue
            }

            if ($method -eq "POST" -and $path -eq "/api/styles/approve") {
                $body = Read-RequestJson $req
                $id = Sanitize-Id $body.id
                $src = Join-Path $DataDir "styles\pending\$id.json"
                $dst = Join-Path $DataDir "styles\approved\$id.json"
                if (-not (Test-Path $src)) { throw "未找到待审核文风: $id" }
                $obj = (Read-TextSafe $src) | ConvertFrom-Json
                $obj.status = "approved"
                Write-JsonFile $dst $obj
                Remove-Item $src -Force
                Send-Response $req $res 200 "application/json" (@{ ok = $true; id = $id } | ConvertTo-Json)
                continue
            }

            if ($method -eq "POST" -and $path -eq "/api/styles/unapprove") {
                $body = Read-RequestJson $req
                $id = Sanitize-Id $body.id
                $src = Join-Path $DataDir "styles\approved\$id.json"
                $dst = Join-Path $DataDir "styles\pending\$id.json"
                if (-not (Test-Path $src)) { throw "未找到已入档文风: $id" }
                $obj = (Read-TextSafe $src) | ConvertFrom-Json
                $obj.status = "pending"
                Write-JsonFile $dst $obj
                Remove-Item $src -Force
                Send-Response $req $res 200 "application/json" (@{ ok = $true; id = $id } | ConvertTo-Json)
                continue
            }

            if ($method -eq "POST" -and $path -eq "/api/styles/delete") {
                $body = Read-RequestJson $req
                $id = Sanitize-Id $body.id
                $status = if ($body.status -eq "approved") { "approved" } else { "pending" }
                $target = Join-Path $DataDir "styles\$status\$id.json"
                if (Test-Path $target) { Remove-Item $target -Force }
                Send-Response $req $res 200 "application/json" (@{ ok = $true } | ConvertTo-Json)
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
                if ($body.old_id) {
                    $oldId = Sanitize-Id ([string]$body.old_id)
                    if ($oldId -ne $id) {
                        $oldPath = Join-Path $DataDir "rules\$oldId.json"
                        if (Test-Path $oldPath) { Remove-Item $oldPath -Force }
                    }
                }
                Send-Response $req $res 200 "application/json" (@{ ok = $true; item = $obj } | ConvertTo-Json -Depth 6)
                continue
            }

            if ($method -eq "POST" -and $path -eq "/api/rules/delete") {
                $body = Read-RequestJson $req
                $id = Sanitize-Id $body.id
                $target = Join-Path $DataDir "rules\$id.json"
                if (Test-Path $target) { Remove-Item $target -Force }
                Send-Response $req $res 200 "application/json" (@{ ok = $true } | ConvertTo-Json)
                continue
            }

            if ($method -eq "POST" -and $path -eq "/api/presets/save") {
                $body = Read-RequestJson $req
                $id = Sanitize-Id $body.id
                $ruleIds = @()
                if ($null -ne $body.rule_ids) { foreach ($r in @($body.rule_ids)) { if ($r) { $ruleIds += [string]$r } } }
                $charIds = @()
                if ($null -ne $body.character_ids) { foreach ($c in @($body.character_ids)) { if ($c) { $charIds += [string]$c } } }
                $obj = [ordered]@{
                    id            = $id
                    name          = [string]$body.name
                    description   = [string]$body.description
                    style_id      = [string]$body.style_id
                    rule_ids      = $ruleIds
                    character_ids = $charIds
                    polisher_id   = [string]$body.polisher_id
                    provider      = if ($body.provider) { [string]$body.provider } else { "deepseek" }
                    model         = [string]$body.model
                    draft_temp    = [double]$body.draft_temp
                    polish_temp   = [double]$body.polish_temp
                }
                Write-JsonFile (Join-Path $DataDir "presets\$id.json") $obj
                Send-Response $req $res 200 "application/json" (@{ ok = $true; item = $obj } | ConvertTo-Json -Depth 6)
                continue
            }

            if ($method -eq "POST" -and $path -eq "/api/presets/delete") {
                $body = Read-RequestJson $req
                $id = Sanitize-Id $body.id
                $target = Join-Path $DataDir "presets\$id.json"
                if (Test-Path $target) { Remove-Item $target -Force }
                Send-Response $req $res 200 "application/json" (@{ ok = $true } | ConvertTo-Json)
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
                if ($body.old_id) {
                    $oldId = Sanitize-Id ([string]$body.old_id)
                    if ($oldId -ne $id) {
                        $oldPath = Join-Path $DataDir "characters\$oldId.json"
                        if (Test-Path $oldPath) { Remove-Item $oldPath -Force }
                    }
                }
                Send-Response $req $res 200 "application/json" (@{ ok = $true; item = $obj } | ConvertTo-Json -Depth 6)
                continue
            }

            if ($method -eq "POST" -and $path -eq "/api/characters/delete") {
                $body = Read-RequestJson $req
                $id = Sanitize-Id $body.id
                $target = Join-Path $DataDir "characters\$id.json"
                if (Test-Path $target) { Remove-Item $target -Force }
                Send-Response $req $res 200 "application/json" (@{ ok = $true } | ConvertTo-Json)
                continue
            }

            if ($method -eq "POST" -and $path -eq "/api/polishers/save") {
                $body = Read-RequestJson $req
                $id = Sanitize-Id $body.id
                $obj = [ordered]@{
                    id          = $id
                    name        = [string]$body.name
                    temperature = if ($null -ne $body.temperature) { [double]$body.temperature } else { 0.65 }
                    description = [string]$body.description
                    prompt      = [string]$body.prompt
                }
                Write-JsonFile (Join-Path $DataDir "polishers\$id.json") $obj
                if ($body.old_id) {
                    $oldId = Sanitize-Id ([string]$body.old_id)
                    if ($oldId -ne $id) {
                        $oldPath = Join-Path $DataDir "polishers\$oldId.json"
                        if (Test-Path $oldPath) { Remove-Item $oldPath -Force }
                    }
                }
                Send-Response $req $res 200 "application/json" (@{ ok = $true; item = $obj } | ConvertTo-Json -Depth 6)
                continue
            }

            if ($method -eq "POST" -and $path -eq "/api/polishers/delete") {
                $body = Read-RequestJson $req
                $id = Sanitize-Id $body.id
                $target = Join-Path $DataDir "polishers\$id.json"
                if (Test-Path $target) { Remove-Item $target -Force }
                Send-Response $req $res 200 "application/json" (@{ ok = $true } | ConvertTo-Json)
                continue
            }

            # Real-time SSE Streaming Endpoint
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
                Add-LocalCorsHeader $req $res
                $res.SendChunked = $true
                $outStream = $res.OutputStream

                try {
                    $draft = ""
                    if ($body.polish_only -and $body.existing_draft) {
                        $draft = [string]$body.existing_draft
                    } else {
                        Write-SseEvent $outStream "stage" @{ stage = "draft"; message = "正在流式生成初稿..." }
                        $draft = Invoke-LLMStream -System ([string]$body.system_prompt) -User ([string]$body.scene_card) -Model $model -Temp $draftTemp -ApiBase $cfg.ApiBase -ApiKey $cfg.ApiKey -RequiresKey $cfg.RequiresKey -Provider $provider -Stage "draft" -OutStream $outStream
                    }

                    $final = $draft
                    if ($body.enable_polish -and $body.polisher_prompt) {
                        Write-SseEvent $outStream "stage" @{ stage = "polish"; message = "初稿完成，主编正在逐句流式润色..." }
                        $final = Invoke-LLMStream -System ([string]$body.polisher_prompt) -User ("请润色以下初稿：`n`n" + $draft) -Model $model -Temp $polishTemp -ApiBase $cfg.ApiBase -ApiKey $cfg.ApiKey -RequiresKey $cfg.RequiresKey -Provider $provider -Stage "polish" -OutStream $outStream
                    }

                    $savedPath = ""
                    if ($body.save_filename) {
                        $fn = Sanitize-Id ([string]$body.save_filename)
                        $savedPath = Join-Path $OutDir "$fn.md"
                        Write-TextSafe $savedPath $final
                    }

                    Write-SseEvent $outStream "done" @{ ok = $true; draft = $draft; final = $final; saved_path = $savedPath }
                } catch {
                    if ($_.Exception.Message -ne "__CLIENT_ABORTED__") {
                        try { Write-SseEvent $outStream "error" @{ ok = $false; error = $_.Exception.Message } } catch {}
                    }
                } finally {
                    try { $outStream.Close() } catch {}
                }
                continue
            }

            Send-Response $req $res 404 "application/json" (@{ ok = $false; error = "Not Found: $path" } | ConvertTo-Json)
        } catch {
            Write-Host "[Error] $($_.Exception.Message)" -ForegroundColor Red
            try { Send-Response $req $res 500 "application/json" (@{ ok = $false; error = $_.Exception.Message } | ConvertTo-Json) } catch {}
        }
    }
} finally {
    $listener.Stop()
    $listener.Close()
}
