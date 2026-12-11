param(
    [int]$Port = 8787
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
        $meta = if (Test-Path $metaPath) { (Read-TextSafe $metaPath) | ConvertFrom-Json } else { @{ id = $_.Name; title = $_.Name; genre = ""; created_at = "" } }
        $chapDir = Join-Path $_.FullName "chapters"
        $chapCount = if (Test-Path $chapDir) { @(Get-ChildItem -Path $chapDir -Recurse -Filter "*.md").Count } else { 0 }
        $active += [ordered]@{
            id            = $_.Name
            title         = [string]$meta.title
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
            $meta = if (Test-Path $metaPath) { (Read-TextSafe $metaPath) | ConvertFrom-Json } else { @{ id = $_.Name; title = $_.Name; genre = "" } }
            $chapDir = Join-Path $_.FullName "chapters"
            $chapCount = if (Test-Path $chapDir) { @(Get-ChildItem -Path $chapDir -Recurse -Filter "*.md").Count } else { 0 }
            $archived += [ordered]@{
                id            = $_.Name
                title         = [string]$meta.title
                genre         = [string]$meta.genre
                chapter_count = $chapCount
                archived      = $true
            }
        }
    }
    return @{ active = $active; archived = $archived }
}

function Get-ProjectDetail {
    param([string]$BookId)
    $id = Sanitize-Id $BookId
    $bDir = Join-Path $ProjectsDir $id
    if (-not (Test-Path $bDir)) { throw "未找到作品目录: $id" }
    $metaPath = Join-Path $bDir "book.json"
    $meta = if (Test-Path $metaPath) { (Read-TextSafe $metaPath) | ConvertFrom-Json } else { @{ id = $id; title = $id; genre = ""; preset_id = "" } }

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

function Invoke-LLMOnce {
    param([string]$System, [string]$User, [string]$Model, [double]$Temp, [string]$ApiBase, [string]$ApiKey)
    return Invoke-LLMStream -System $System -User $User -Model $Model -Temp $Temp -ApiBase $ApiBase -ApiKey $ApiKey -Stage "once" -OutStream $null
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
Write-Host "Novel Writer Studio V2 (Full Novel Pipeline + Streaming + Diff) on http://127.0.0.1:$Port/" -ForegroundColor Cyan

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
                $html = Read-TextSafe $UiFile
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
                    projects   = Get-ProjectList
                }
                Send-Response $res 200 "application/json" ($state | ConvertTo-Json -Depth 10)
                continue
            }

            # --- PROJECT / BOOK WORKFLOW ENDPOINTS ---
            if ($method -eq "POST" -and $path -eq "/api/projects/create") {
                $body = Read-RequestJson $req
                $title = [string]$body.title
                if (-not $title) { throw "书名不能为空" }
                $id = Sanitize-Id ($(if ($body.id) { [string]$body.id } else { $title }))
                $bDir = Join-Path $ProjectsDir $id
                if (Test-Path $bDir) { throw "作品目录已存在: $id" }
                New-Item -ItemType Directory -Path (Join-Path $bDir "chapters\01_第一卷") -Force | Out-Null

                $meta = [ordered]@{
                    id         = $id
                    title      = $title
                    genre      = [string]$body.genre
                    preset_id  = [string]$body.preset_id
                    created_at = (Get-Date).ToString("yyyy-MM-dd HH:mm:ss")
                }
                Write-JsonFile (Join-Path $bDir "book.json") $meta

                $defaultBible = if ($body.bible) { [string]$body.bible } else { "# 00_设定圣经（$title）`n`n## 1. 核心基调与世界观`n* 题材：$($body.genre)`n* 核心冲突：`n`n## 2. 核心角色设定`n* 男主：`n* 女主：`n`n## 3. 核心红线与伏笔规则`n* `n" }
                $defaultOutline = if ($body.outline) { [string]$body.outline } else { "# 01_全书总纲与分卷计划（$title）`n`n## 第一卷：`n* 核心看点：`n* 关键节点：`n  1. `n  2. `n`n## 第二卷：`n* 核心看点：`n" }
                $defaultTracker = if ($body.tracker) { [string]$body.tracker } else { "# 02_记忆与状态追踪表（$title）`n`n## 1. 当前时间线与进度`n* **当前卷**：第一卷（尚未开篇）`n* **当前时间**：`n* **核心关系状态**：`n`n## 2. 角色状态追踪`n| 角色 | 当前位置/身份 | 情感与关系状态 | 关键伏笔 |`n| :--- | :--- | :--- | :--- |`n| **陈纵** |  |  |  |`n| **陈汐** |  |  |  |`n`n## 3. 未回收伏笔与关键物品`n* `n" }

                Write-TextSafe (Join-Path $bDir "00_设定圣经.md") $defaultBible
                Write-TextSafe (Join-Path $bDir "01_全书总纲与分卷计划.md") $defaultOutline
                Write-TextSafe (Join-Path $bDir "02_记忆与状态追踪表.md") $defaultTracker

                Send-Response $res 200 "application/json" (@{ ok = $true; project = (Get-ProjectDetail $id) } | ConvertTo-Json -Depth 10)
                continue
            }

            if ($method -eq "GET" -and $path -eq "/api/projects/detail") {
                $bookId = $req.QueryString["id"]
                if (-not $bookId) { throw "缺少 id 参数" }
                $detail = Get-ProjectDetail $bookId
                Send-Response $res 200 "application/json" (@{ ok = $true; project = $detail } | ConvertTo-Json -Depth 10)
                continue
            }

            if ($method -eq "POST" -and $path -eq "/api/projects/save_doc") {
                $body = Read-RequestJson $req
                $id = Sanitize-Id ([string]$body.book_id)
                $bDir = Join-Path $ProjectsDir $id
                if (-not (Test-Path $bDir)) { throw "未找到作品: $id" }
                $docMap = @{
                    "bible"   = "00_设定圣经.md"
                    "outline" = "01_全书总纲与分卷计划.md"
                    "tracker" = "02_记忆与状态追踪表.md"
                }
                $docKey = [string]$body.doc_type
                if (-not $docMap.ContainsKey($docKey)) { throw "无效的文档类型: $docKey" }
                Write-TextSafe (Join-Path $bDir $docMap[$docKey]) ([string]$body.content)
                Send-Response $res 200 "application/json" (@{ ok = $true } | ConvertTo-Json)
                continue
            }

            if ($method -eq "POST" -and $path -eq "/api/projects/add_volume") {
                $body = Read-RequestJson $req
                $id = Sanitize-Id ([string]$body.book_id)
                $vName = Sanitize-Id ([string]$body.volume_name)
                $vDir = Join-Path $ProjectsDir "$id\chapters\$vName"
                New-Item -ItemType Directory -Path $vDir -Force | Out-Null
                Send-Response $res 200 "application/json" (@{ ok = $true; volume = $vName } | ConvertTo-Json)
                continue
            }

            if ($method -eq "POST" -and $path -eq "/api/projects/save_chapter") {
                $body = Read-RequestJson $req
                $id = Sanitize-Id ([string]$body.book_id)
                $vName = Sanitize-Id ([string]$body.volume)
                $fnRaw = [string]$body.filename
                if (-not $fnRaw.EndsWith(".md")) { $fnRaw += ".md" }
                $fnClean = (Sanitize-Id ($fnRaw -replace '\.md$', '')) + ".md"
                $target = Join-Path $ProjectsDir "$id\chapters\$vName\$fnClean"
                Write-TextSafe $target ([string]$body.content)
                Send-Response $res 200 "application/json" (@{ ok = $true; rel_path = "$vName/$fnClean" } | ConvertTo-Json)
                continue
            }

            if ($method -eq "GET" -and $path -eq "/api/projects/read_chapter") {
                $id = Sanitize-Id ($req.QueryString["book_id"])
                $vName = Sanitize-Id ($req.QueryString["volume"])
                $fnRaw = $req.QueryString["filename"]
                $fnClean = (Sanitize-Id ($fnRaw -replace '\.md$', '')) + ".md"
                $target = Join-Path $ProjectsDir "$id\chapters\$vName\$fnClean"
                if (-not (Test-Path $target)) { throw "未找到章节文件" }
                Send-Response $res 200 "application/json" (@{ ok = $true; content = (Read-TextSafe $target) } | ConvertTo-Json -Depth 4)
                continue
            }

            if ($method -eq "POST" -and $path -eq "/api/projects/archive") {
                $body = Read-RequestJson $req
                $id = Sanitize-Id ([string]$body.book_id)
                $src = Join-Path $ProjectsDir $id
                if (-not (Test-Path $src)) { throw "未找到作品: $id" }
                $stamp = (Get-Date).ToString("yyyyMMdd_HHmm")
                $dst = Join-Path $ArchiveDir "${id}_${stamp}"
                Move-Item -Path $src -Destination $dst -Force
                Send-Response $res 200 "application/json" (@{ ok = $true; archived_as = (Split-Path -Leaf $dst) } | ConvertTo-Json)
                continue
            }

            # AI Assistant: Auto-generate Scene Director Card from Bible + Outline + Tracker + User Idea
            if ($method -eq "POST" -and $path -eq "/api/projects/gen_scene_card") {
                $body = Read-RequestJson $req
                $provider = if ($body.provider) { [string]$body.provider } else { "deepseek" }
                $cfg = Resolve-ProviderConfig -Provider $provider -CustomBase ([string]$body.api_base) -CustomKey ([string]$body.api_key)
                $model = if ($body.model) { [string]$body.model } else { "deepseek-chat" }

                $detail = Get-ProjectDetail ([string]$body.book_id)
                $sys = "你是专业的小说分章策划导演。请根据给出的《设定圣经》、《全书总纲》、《当前记忆与状态追踪表》以及作者的本章简短意图，输出一份结构极其清晰、可直接喂给写作模型的【场景导演卡】。\n必须包含：1. 章节标题建议 2. 空间与外部压迫/氛围 3. 角色当前状态与心理暗流 4. 3~4个必写的电影级微动作与潜台词钩子 5. 伏笔衔接点与目标字数（1600~2500字）。禁止直接写正文，只输出精炼的场景导演卡。"
                $usr = "=== 设定圣经 ===`n$($detail.bible)`n`n=== 全书总纲 ===`n$($detail.outline)`n`n=== 当前记忆与状态追踪表 ===`n$($detail.tracker)`n`n=== 上一章结尾参考 ===`n$($detail.last_chapter_tail)`n`n=== 作者对本章的意图 ===`n$([string]$body.idea)"
                $card = Invoke-LLMOnce -System $sys -User $usr -Model $model -Temp 0.7 -ApiBase $cfg.ApiBase -ApiKey $cfg.ApiKey
                Send-Response $res 200 "application/json" (@{ ok = $true; scene_card = $card } | ConvertTo-Json -Depth 4)
                continue
            }

            # AI Assistant: Propose updated 02_记忆与状态追踪表.md after finishing a chapter (returns proposed markdown for Diff review!)
            if ($method -eq "POST" -and $path -eq "/api/projects/propose_tracker_sync") {
                $body = Read-RequestJson $req
                $provider = if ($body.provider) { [string]$body.provider } else { "deepseek" }
                $cfg = Resolve-ProviderConfig -Provider $provider -CustomBase ([string]$body.api_base) -CustomKey ([string]$body.api_key)
                $model = if ($body.model) { [string]$body.model } else { "deepseek-chat" }

                $detail = Get-ProjectDetail ([string]$body.book_id)
                $sys = "你是严谨的小说连载记忆管理员。请对比【旧版《02_记忆与状态追踪表.md》】与【刚写完的最新章节正文】，输出更新后的完整版《02_记忆与状态追踪表.md》。\n要求：\n1. 严格保留原有 Markdown 标题和表格结构；\n2. 精准更新当前卷、最新章节号、时间线、角色位置/情感变化、新埋下的伏笔或已回收的伏笔；\n3. 绝不遗漏原有尚未回收的重要伏笔；\n4. 只输出更新后的完整 Markdown 内容，不要加代码块包裹或多余解释。"
                $usr = "=== 旧版记忆与状态追踪表 ===`n$($detail.tracker)`n`n=== 最新章节标题：$([string]$body.chapter_title) ===`n$([string]$body.chapter_content)"
                $proposed = Invoke-LLMOnce -System $sys -User $usr -Model $model -Temp 0.3 -ApiBase $cfg.ApiBase -ApiKey $cfg.ApiKey
                Send-Response $res 200 "application/json" (@{ ok = $true; old_tracker = $detail.tracker; proposed_tracker = $proposed } | ConvertTo-Json -Depth 4)
                continue
            }

            # --- STYLES / RULES / PRESETS / CHARACTERS ---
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
                $obj = (Read-TextSafe $src) | ConvertFrom-Json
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
                $obj = (Read-TextSafe $src) | ConvertFrom-Json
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
                        Write-TextSafe $savedPath $final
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
