param(
    [int]$Port = 8787,
    [switch]$OpenBrowser
)

$ErrorActionPreference = "Stop"
$__InitialFuncNames = [System.Collections.Generic.HashSet[string]]::new([string[]](Get-ChildItem Function:\ | Select-Object -ExpandProperty Name))
try { [System.Net.ServicePointManager]::DefaultConnectionLimit = 64 } catch {}

$RootDir     = Split-Path -Parent $MyInvocation.MyCommand.Path
$DataDir     = Join-Path $RootDir "data"
$ProjectsDir = Join-Path $RootDir "projects"
$ArchiveDir  = Join-Path $ProjectsDir "_archive"
$UiFile      = Join-Path $RootDir "ui\index.html"
$OutDir      = Join-Path $RootDir "outputs"
$LogsDir     = Join-Path $RootDir "logs"
$LogFile     = Join-Path $LogsDir "server.log"
$LiveTasks   = [System.Collections.Hashtable]::Synchronized(@{})
$UsageStats  = [System.Collections.Hashtable]::Synchronized(@{
    calls             = [long]0
    prompt_tokens     = [long]0
    cached_tokens     = [long]0
    uncached_tokens   = [long]0
    completion_tokens = [long]0
    recent            = [System.Collections.ArrayList]::Synchronized((New-Object System.Collections.ArrayList))
})

$ProviderDefaultModels = @{
    openuncensored = "deepseek-v4.1-flash-1214-uncensored"
    deepseek       = "deepseek-chat"
    minimax        = "MiniMax-M2.5"
    venice         = "deepseek-v4-1-flash-1017-uncensored"
    openrouter     = "deepseek/deepseek-chat"
    qwen           = "qwen-plus"
    custom         = "llama3"
}

foreach ($p in @(
    (Join-Path $DataDir "styles\approved"),
    (Join-Path $DataDir "styles\pending"),
    (Join-Path $DataDir "rules"),
    (Join-Path $DataDir "polishers"),
    (Join-Path $DataDir "characters"),
    (Join-Path $DataDir "presets"),
    $ProjectsDir,
    $ArchiveDir,
    $OutDir,
    $LogsDir
)) {
    if (-not (Test-Path $p)) { New-Item -ItemType Directory -Path $p -Force | Out-Null }
}

function Write-ServerLog {
    param([string]$Level = "INFO", [string]$Message = "")
    $ts = (Get-Date).ToString("yyyy-MM-dd HH:mm:ss")
    $line = "[$ts][$Level] $Message"
    $mtx = $null
    $locked = $false
    try {
        $mtx = New-Object System.Threading.Mutex($false, "Local\NovelWriterLogMutex")
        $locked = $mtx.WaitOne(2000)
        if ($locked -and $LogFile) {
            if ((Test-Path $LogFile) -and ((Get-Item $LogFile).Length -gt 2097152)) {
                $oldLog = "$LogFile.old"
                if (Test-Path $oldLog) { Remove-Item $oldLog -Force -ErrorAction SilentlyContinue }
                Move-Item $LogFile $oldLog -Force -ErrorAction SilentlyContinue
            }
            [System.IO.File]::AppendAllText($LogFile, "$line`r`n", [System.Text.UTF8Encoding]::new($false))
        }
    } catch {} finally {
        if ($locked -and $mtx) { try { $mtx.ReleaseMutex() } catch {} }
        if ($mtx) { try { $mtx.Dispose() } catch {} }
    }
    try {
        $fg = switch ($Level) {
            "ERROR" { "Red" }
            "WARN"  { "Yellow" }
            default { "Gray" }
        }
        Write-Host $line -ForegroundColor $fg
    } catch {}
}

function Resolve-LLMRequest {
    param($Body)
    $provider = if ($Body -and $Body.provider) { [string]$Body.provider } else { "openuncensored" }
    $cfg = Resolve-ProviderConfig -Provider $provider -CustomBase ([string]$Body.api_base) -CustomKey ([string]$Body.api_key)
    $fallbackModel = if ($ProviderDefaultModels -and $ProviderDefaultModels.ContainsKey($provider)) {
        [string]$ProviderDefaultModels[$provider]
    } else {
        "deepseek-v4.1-flash-1214-uncensored"
    }
    $model = if ($Body -and $Body.model -and ([string]$Body.model).Trim()) {
        ([string]$Body.model).Trim()
    } else {
        $fallbackModel
    }
    $enableThinking = if ($Body -and $null -ne $Body.enable_thinking) { [bool]$Body.enable_thinking } else { $false }
    $script:CurrentReqEnableThinking = $enableThinking
    return @{
        Provider       = $provider
        Cfg            = $cfg
        Model          = $model
        EnableThinking = $enableThinking
    }
}

function Update-LiveTaskProgress {
    param(
        [string]$TaskId,
        [string]$Status = "running",
        [string]$Stage = "",
        [int]$Chars = 0,
        [int]$ThinkChars = 0,
        [string]$Preview = "",
        [int]$Attempt = 1,
        [string]$ErrorMsg = ""
    )
    if (-not $TaskId -or -not $LiveTasks) { return }
    $nowMs = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
    $existing = $LiveTasks[$TaskId]
    $startedMs = if ($existing -and $existing.started_ms) { [long]$existing.started_ms } else { $nowMs }
    $LiveTasks[$TaskId] = [ordered]@{
        task_id     = $TaskId
        status      = $Status
        stage       = $Stage
        chars       = $Chars
        think_chars = $ThinkChars
        preview     = $Preview
        attempt     = $Attempt
        error       = $ErrorMsg
        started_ms  = $startedMs
        updated_ms  = $nowMs
        elapsed_ms  = [long]($nowMs - $startedMs)
    }
    if ($LiveTasks.Count -gt 64) {
        $cutoff = $nowMs - 600000
        foreach ($k in @($LiveTasks.Keys)) {
            $item = $LiveTasks[$k]
            if ($item -and [long]$item.updated_ms -lt $cutoff) { $LiveTasks.Remove($k) }
        }
    }
}

function Record-LLMUsage {
    param(
        [string]$Stage = "once",
        [string]$Provider = "",
        [string]$Model = "",
        [long]$PromptTokens = 0,
        [long]$CachedTokens = 0,
        [long]$CompletionTokens = 0,
        [double]$ElapsedSec = 0
    )
    if (-not $UsageStats) { return $null }
    if ($PromptTokens -lt 0) { $PromptTokens = 0 }
    if ($CachedTokens -lt 0) { $CachedTokens = 0 }
    if ($CachedTokens -gt $PromptTokens -and $PromptTokens -gt 0) { $CachedTokens = $PromptTokens }
    $uncached = [Math]::Max([long]0, $PromptTokens - $CachedTokens)
    $hitPct = if ($PromptTokens -gt 0) { [Math]::Round(($CachedTokens * 100.0) / $PromptTokens, 1) } else { 0.0 }
    $entry = [ordered]@{
        ts                = (Get-Date).ToString("HH:mm:ss")
        stage             = $Stage
        provider          = $Provider
        model             = $Model
        prompt_tokens     = $PromptTokens
        cached_tokens     = $CachedTokens
        uncached_tokens   = $uncached
        completion_tokens = $CompletionTokens
        hit_rate_pct      = $hitPct
        elapsed_s         = [Math]::Round($ElapsedSec, 1)
    }
    $lockObj = $UsageStats.SyncRoot
    [System.Threading.Monitor]::Enter($lockObj)
    try {
        $UsageStats["calls"] = [long]$UsageStats["calls"] + 1
        $UsageStats["prompt_tokens"] = [long]$UsageStats["prompt_tokens"] + $PromptTokens
        $UsageStats["cached_tokens"] = [long]$UsageStats["cached_tokens"] + $CachedTokens
        $UsageStats["uncached_tokens"] = [long]$UsageStats["uncached_tokens"] + $uncached
        $UsageStats["completion_tokens"] = [long]$UsageStats["completion_tokens"] + $CompletionTokens
        $rec = $UsageStats["recent"]
        if ($null -ne $rec) {
            [void]$rec.Add($entry)
            while ($rec.Count -gt 30) { $rec.RemoveAt(0) }
        }
    } finally {
        [System.Threading.Monitor]::Exit($lockObj)
    }
    return $entry
}

function Get-UsageStatsSnapshot {
    if (-not $UsageStats) {
        return [ordered]@{ calls = 0; prompt_tokens = 0; cached_tokens = 0; uncached_tokens = 0; completion_tokens = 0; hit_rate_pct = 0; recent = @() }
    }
    $lockObj = $UsageStats.SyncRoot
    [System.Threading.Monitor]::Enter($lockObj)
    try {
        $pTok = [long]$UsageStats["prompt_tokens"]
        $cTok = [long]$UsageStats["cached_tokens"]
        $uTok = [long]$UsageStats["uncached_tokens"]
        $outTok = [long]$UsageStats["completion_tokens"]
        $hitPct = if ($pTok -gt 0) { [Math]::Round(($cTok * 100.0) / $pTok, 1) } else { 0.0 }
        $recCopy = @()
        if ($null -ne $UsageStats["recent"]) {
            foreach ($r in @($UsageStats["recent"])) { $recCopy += $r }
        }
        [array]::Reverse($recCopy)
        return [ordered]@{
            calls             = [long]$UsageStats["calls"]
            prompt_tokens     = $pTok
            cached_tokens     = $cTok
            uncached_tokens   = $uTok
            completion_tokens = $outTok
            hit_rate_pct      = $hitPct
            recent            = $recCopy
        }
    } finally {
        [System.Threading.Monitor]::Exit($lockObj)
    }
}

function Reset-UsageStats {
    if (-not $UsageStats) { return }
    $lockObj = $UsageStats.SyncRoot
    [System.Threading.Monitor]::Enter($lockObj)
    try {
        $UsageStats["calls"] = [long]0
        $UsageStats["prompt_tokens"] = [long]0
        $UsageStats["cached_tokens"] = [long]0
        $UsageStats["uncached_tokens"] = [long]0
        $UsageStats["completion_tokens"] = [long]0
        if ($null -ne $UsageStats["recent"]) { $UsageStats["recent"].Clear() }
    } finally {
        [System.Threading.Monitor]::Exit($lockObj)
    }
}

function Get-HttpErrorInfo {
    param([string]$Message)
    $msg = if ($Message) { $Message } else { "内部服务异常" }
    if ($msg -match '归档作品|归档只读|只读') {
        return @{ Status = 409; Code = "ARCHIVED_READONLY"; Message = $msg }
    }
    if ($msg -match '未找到|不存在') {
        return @{ Status = 404; Code = "NOT_FOUND"; Message = $msg }
    }
    if ($msg -match '缺少|不能为空|请先|请输入|请描述|请填写|不支持') {
        return @{ Status = 400; Code = "BAD_REQUEST"; Message = $msg }
    }
    if ($msg -match 'API Key|HTTP 401|HTTP 403') {
        return @{ Status = 401; Code = "AUTH_ERROR"; Message = $msg }
    }
    if ($msg -match 'API 请求失败|上游|超时|timed out|基础连接已关闭|未能解析|MiniMax 错误|HTTP 5\d\d|HTTP 429') {
        return @{ Status = 502; Code = "UPSTREAM_ERROR"; Message = $msg }
    }
    return @{ Status = 500; Code = "INTERNAL_ERROR"; Message = $msg }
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
        "openuncensored" {
            $apiBase = if ($envMap["OPENUNCENSORED_API_URL"]) { $envMap["OPENUNCENSORED_API_URL"] } else { "https://api.openuncensored.com/v1/chat/completions" }
            if ($apiBase -notmatch '/chat/completions/?$') { $apiBase = ($apiBase.TrimEnd('/')) + '/chat/completions' }
            $apiKey = if ($envMap["OPENUNCENSORED_API_KEY"]) { $envMap["OPENUNCENSORED_API_KEY"] } else { $env:OPENUNCENSORED_API_KEY }
        }
        "minimax" {
            $apiBase = "https://api.minimaxi.com/v1/chat/completions"
            $apiKey = if ($envMap["MINIMAX_API_KEY"]) { $envMap["MINIMAX_API_KEY"] } else { $env:MINIMAX_API_KEY }
        }
        "venice" {
            $apiBase = if ($envMap["VENICE_API_URL"]) { $envMap["VENICE_API_URL"] } else { "https://api.venice.ai/api/v1/chat/completions" }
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
    foreach ($p in @("openuncensored", "deepseek", "minimax", "venice", "openrouter", "qwen", "custom")) {
        $cfg = Resolve-ProviderConfig -Provider $p
        $status[$p] = [bool]$cfg.Ready
    }
    return $status
}

function Get-QueryMap {
    param($Request)
    $qmap = @{}
    $rawQuery = ""
    if ($Request.RawUrl) {
        $qIdx = $Request.RawUrl.IndexOf('?')
        if ($qIdx -ge 0) { $rawQuery = $Request.RawUrl.Substring($qIdx + 1) }
    } elseif ($Request.Url -and $Request.Url.Query) {
        $rawQuery = $Request.Url.Query.TrimStart('?')
    }
    if (-not $rawQuery) { return $qmap }
    foreach ($pair in ($rawQuery -split '&')) {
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

function Test-SafeLeafSegment {
    param([string]$Segment)
    if ([string]::IsNullOrWhiteSpace($Segment)) { return $false }
    if ($Segment -match '[\\/:*?"<>|]') { return $false }
    if ($Segment -eq "." -or $Segment -eq ".." -or $Segment.Contains("..")) { return $false }
    return $true
}

function Resolve-SafeChapterPath {
    param(
        [string]$BookDir,
        [string]$Volume,
        [string]$Filename
    )
    $chapRoot = Join-Path $BookDir "chapters"
    $rawVol = ([string]$Volume).Trim()
    $rawFn = ([string]$Filename).Trim()
    if (-not $rawVol -or -not $rawFn) { throw "分卷名与章节文件名不能为空" }

    $vDir = $null
    $resolvedVol = ""
    if (Test-SafeLeafSegment $rawVol) {
        $candVol = Join-Path $chapRoot $rawVol
        if (Test-Path $candVol -PathType Container) {
            $vDir = $candVol
            $resolvedVol = $rawVol
        }
    }
    if (-not $vDir) {
        $sVol = Sanitize-Id $rawVol
        $candVol2 = Join-Path $chapRoot $sVol
        if (Test-Path $candVol2 -PathType Container) {
            $vDir = $candVol2
            $resolvedVol = $sVol
        }
    }
    if (-not $vDir) { throw "未找到分卷目录: $rawVol" }

    $candidates = @()
    if (Test-SafeLeafSegment $rawFn) {
        $candidates += $rawFn
        if (-not $rawFn.EndsWith(".md")) { $candidates += "$rawFn.md" }
    }
    $sFn = (Sanitize-Id ($rawFn -replace '\.md$', '')) + ".md"
    if ($candidates -notcontains $sFn) { $candidates += $sFn }

    foreach ($cand in $candidates) {
        $full = Join-Path $vDir $cand
        if (Test-Path $full -PathType Leaf) {
            return @{ Path = $full; Volume = $resolvedVol; Filename = $cand }
        }
    }
    throw "未找到章节文件: $resolvedVol/$rawFn"
}

function Resolve-SafeVolumeDir {
    param(
        [string]$BookDir,
        [string]$Volume,
        [bool]$CreateIfMissing = $false
    )
    $chapRoot = Join-Path $BookDir "chapters"
    $rawVol = ([string]$Volume).Trim()
    if (-not $rawVol) { throw "分卷名不能为空" }
    if (Test-SafeLeafSegment $rawVol) {
        $exactDir = Join-Path $chapRoot $rawVol
        if (Test-Path $exactDir -PathType Container) {
            return @{ Dir = $exactDir; Name = $rawVol }
        }
    }
    $sVol = Sanitize-Id $rawVol
    $sanDir = Join-Path $chapRoot $sVol
    if (Test-Path $sanDir -PathType Container) {
        return @{ Dir = $sanDir; Name = $sVol }
    }
    if ($CreateIfMissing) {
        $newName = if (Test-SafeLeafSegment $rawVol) { $rawVol } else { $sVol }
        $newDir = Join-Path $chapRoot $newName
        New-Item -ItemType Directory -Path $newDir -Force | Out-Null
        return @{ Dir = $newDir; Name = $newName }
    }
    throw "未找到分卷目录: $rawVol"
}

function Sanitize-Id {
    param([string]$Id)
    $clean = ($Id -replace '[^a-zA-Z0-9_\-\u4e00-\u9fa5]', '_')
    if (-not $clean -or $clean -match '^_+$') { $clean = "item_" + [DateTimeOffset]::UtcNow.ToUnixTimeSeconds() }
    return $clean
}

function Strip-ThinkTags {
    param([string]$Text)
    if (-not $Text) { return "" }
    $cleaned = [regex]::Replace($Text, '(?is)<think>.*?</think>\s*', '')
    return $cleaned.Trim()
}

function Clean-MarkdownFence {
    param([string]$Text)
    if (-not $Text) { return "" }
    $t = Strip-ThinkTags $Text
    if ($t -match '(?s)^```(?:markdown|md|json|text)?\s*\r?\n(.*?)\r?\n```\s*$') {
        return $Matches[1].Trim()
    }
    return $t
}

function Read-TextSafe {
    param([string]$Path)
    if (-not (Test-Path $Path)) { return "" }
    for ($attempt = 0; $attempt -lt 3; $attempt++) {
        $fs = $null; $sr = $null
        try {
            $fs = New-Object System.IO.FileStream($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
            $sr = New-Object System.IO.StreamReader($fs, [System.Text.Encoding]::UTF8, $true)
            return $sr.ReadToEnd()
        } catch [System.IO.IOException] {
            if ($attempt -ge 2) { throw }
            Start-Sleep -Milliseconds 60
        } finally {
            if ($sr) { try { $sr.Close() } catch {} }
            if ($fs) { try { $fs.Close() } catch {} }
        }
    }
    return ""
}

function Write-TextSafe {
    param([string]$Path, [string]$Text)
    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    $tmpPath = "$Path.tmp.$([Guid]::NewGuid().ToString('N').Substring(0,8))"
    $mtx = $null
    $locked = $false
    try {
        [System.IO.File]::WriteAllText($tmpPath, $Text, [System.Text.UTF8Encoding]::new($false))
        $mtx = New-Object System.Threading.Mutex($false, "Local\NovelWriterFileMutex")
        $locked = $mtx.WaitOne(5000)
        [System.IO.File]::Copy($tmpPath, $Path, $true)
    } finally {
        if ($locked -and $mtx) { try { $mtx.ReleaseMutex() } catch {} }
        if ($mtx) { try { $mtx.Dispose() } catch {} }
        if (Test-Path $tmpPath) { Remove-Item $tmpPath -Force -ErrorAction SilentlyContinue }
    }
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
        $chapCount = if (Test-Path $chapDir) { @(Get-ChildItem -Path $chapDir -Recurse -Filter "*.md" | Where-Object { -not $_.Name.StartsWith("_") }).Count } else { 0 }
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
            $chapCount = if (Test-Path $chapDir) { @(Get-ChildItem -Path $chapDir -Recurse -Filter "*.md" | Where-Object { -not $_.Name.StartsWith("_") }).Count } else { 0 }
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
    $rawId = ([string]$BookId).Trim()
    $cands = @()
    if (Test-SafeLeafSegment $rawId) { $cands += $rawId }
    $sanId = Sanitize-Id $rawId
    if ($cands -notcontains $sanId) { $cands += $sanId }
    foreach ($id in $cands) {
        $actDir = Join-Path $ProjectsDir $id
        $arcDir = Join-Path $ArchiveDir $id
        if ($PreferArchived) {
            if (Test-Path $arcDir -PathType Container) { return @{ Id = $id; Dir = $arcDir; Archived = $true } }
            if (Test-Path $actDir -PathType Container) { return @{ Id = $id; Dir = $actDir; Archived = $false } }
        } else {
            if (Test-Path $actDir -PathType Container) { return @{ Id = $id; Dir = $actDir; Archived = $false } }
            if (Test-Path $arcDir -PathType Container) { return @{ Id = $id; Dir = $arcDir; Archived = $true } }
        }
    }
    throw "未找到作品目录: $rawId"
}

function Convert-ChineseNumToInt {
    param([string]$S)
    if (-not $S) { return 0 }
    $t = $S.Trim()
    if ($t -match '^\d+$') { return [int]$t }
    $map = @{ '零'=0; '〇'=0; '一'=1; '二'=2; '两'=2; '三'=3; '四'=4; '五'=5; '六'=6; '七'=7; '八'=8; '九'=9 }
    $total = 0
    $cur = 0
    foreach ($ch in $t.ToCharArray()) {
        $k = [string]$ch
        if ($map.ContainsKey($k)) {
            $cur = $map[$k]
        } elseif ($k -eq '十') {
            $total += $(if ($cur -eq 0) { 10 } else { $cur * 10 })
            $cur = 0
        } elseif ($k -eq '百') {
            $total += $(if ($cur -eq 0) { 100 } else { $cur * 100 })
            $cur = 0
        } elseif ($k -eq '千') {
            $total += $(if ($cur -eq 0) { 1000 } else { $cur * 1000 })
            $cur = 0
        }
    }
    return ($total + $cur)
}

function Get-ChapterNumberFromText {
    param([string]$Text)
    if (-not $Text) { return 0 }
    if ($Text -match '第\s*([0-9]+)\s*章') { return [int]$Matches[1] }
    if ($Text -match '第\s*([零〇一二两三四五六七八九十百千]+)\s*章') {
        return (Convert-ChineseNumToInt $Matches[1])
    }
    if ($Text -match '^\s*0*([1-9]\d{0,3})(?:[_\-\.\s]|$)') { return [int]$Matches[1] }
    return 0
}

function Clean-ChapterSubtitle {
    param([string]$RawTitle)
    if (-not $RawTitle) { return "" }
    $s = ([string]$RawTitle).Trim()
    $s = $s -replace '\.md$', ''
    $s = ($s -replace '[*`#《》【】\[\]「」『』"''（）()]', ' ').Trim()
    $s = ($s -replace '^\s*\d+[\.、\s]+', '').Trim()
    $s = ($s -replace '^\s*(?:本章标题建议|章节标题建议|本章标题|章节标题|标题建议|标题|章名|章纲)\s*[：:·\-—_\s]*', '').Trim()
    $s = ($s -replace '^\s*第\s*[0-9零〇一二两三四五六七八九十百千]+\s*章\s*[：:·\-—_\s]*', '').Trim()
    $s = ($s -replace '[\\/:*?"<>|\r\n\t]+', ' ').Trim()
    $s = ($s -replace '\s+', '_') -replace '^_+|_+$', ''
    if ($s -match '^(?:场景导演卡|本章导演卡|导演卡|章节标题建议|标题建议|本章细纲|逐章细纲|开场承接|自动续写)$') {
        return ""
    }
    if ($s.Length -gt 16) { $s = $s.Substring(0, 16).TrimEnd('_') }
    return (Sanitize-Id $s)
}

function Format-ChapterOutlineFilename {
    param([int]$ChapNum, [string]$RawTitle)
    $num = $ChapNum
    if ($num -le 0) { $num = Get-ChapterNumberFromText $RawTitle }
    $sub = Clean-ChapterSubtitle $RawTitle
    if ($num -gt 0) {
        if ($sub -and $sub -notmatch '^unnamed') {
            return ("第{0:D3}章_{1}.md" -f $num, $sub)
        }
        return ("第{0:D3}章_待定章名.md" -f $num)
    }
    if ($sub) { return "$sub.md" }
    return ("第001章_开篇破局.md")
}

function Extract-SuggestedTitleFromCard {
    param([string]$CardText, [string]$FallbackSubtitle = "")
    if ($CardText) {
        $patterns = @(
            '【本章标题】\s*[：:]\s*([^\r\n]+)',
            '(?:章节标题建议|本章标题建议|本章标题|章节标题|标题建议|章名)\s*[*`]*\s*[：:]\s*([^\r\n]+)',
            '(?m)^(?:#+\s*|\d+[\.、]\s*)\*{0,2}(?:章节标题建议|本章标题建议|本章标题|章节标题)\*{0,2}\s*[\r\n]+\s*(?:[-*•]\s*)?([^\r\n]+)',
            '(?m)^#+\s*第\s*[0-9零〇一二两三四五六七八九十百千]+\s*章\s*[：:·\-—_\s]+([^\r\n]+)'
        )
        foreach ($pat in $patterns) {
            if ($CardText -match $pat) {
                $cand = Clean-ChapterSubtitle $Matches[1]
                if ($cand -and $cand.Length -ge 2 -and $cand -notmatch '^unnamed') {
                    return $cand
                }
            }
        }
    }
    $fb = Clean-ChapterSubtitle $FallbackSubtitle
    if ($fb -and $fb -notmatch '^unnamed') { return $fb }
    return ""
}

function Split-MarkdownIntoChapterOutlines {
    param([string]$RawMd, [int]$FallbackStartNum = 1)
    $results = @()
    if ([string]::IsNullOrWhiteSpace($RawMd)) { return $results }
    $text = (Clean-MarkdownFence (Strip-ThinkTags $RawMd)) -replace "`r`n", "`n"

    # Mode 1: Explicit <<<CHAPTER>>> blocks from AI generator/importer
    if ($text -match '<<<CHAPTER>>>') {
        $blocks = $text -split '<<<CHAPTER>>>'
        $seqNum = $FallbackStartNum
        foreach ($blk in $blocks) {
            $b = $blk.Trim()
            if (-not $b) { continue }
            $fnLine = ""
            $bodyTxt = $b
            if ($b -match '(?m)^(?:FILENAME|TITLE|章节|标题)\s*[：:]\s*([^\n]+)') {
                $fnLine = $Matches[1].Trim()
                $bodyTxt = ($b -replace '(?m)^(?:FILENAME|TITLE|章节|标题)\s*[：:]\s*[^\n]+\s*', '') -replace '(?m)^CONTENT\s*[：:]\s*\n?', ''
            }
            $bodyTxt = (Clean-MarkdownFence $bodyTxt).Trim()
            if (-not $bodyTxt) { continue }
            $cNum = Get-ChapterNumberFromText $fnLine
            if ($cNum -le 0) { $cNum = Get-ChapterNumberFromText ($bodyTxt.Split("`n")[0]) }
            if ($cNum -le 0) { $cNum = $seqNum }
            $seqNum = $cNum + 1
            $titleSrc = if ($fnLine) { $fnLine } else { $bodyTxt.Split("`n")[0] }
            $finalFn = Format-ChapterOutlineFilename -ChapNum $cNum -RawTitle $titleSrc
            if ($bodyTxt -notmatch '^\s*#') {
                $dispTitle = ($finalFn -replace '\.md$', '') -replace '_', ' '
                $bodyTxt = "# $dispTitle`n`n$bodyTxt"
            }
            $results += [ordered]@{
                chapter_num = $cNum
                filename    = $finalFn
                content     = $bodyTxt.Trim() + "`n"
            }
        }
        if ($results.Count -gt 0) { return $results }
    }

    # Mode 2: Deterministic Markdown chapter headings or bullet items (e.g. legacy _volume_outline.md)
    $lines = $text -split "`n"
    $volContextLines = @()
    $curItem = $null
    $inVolHeader = $false
    foreach ($line in $lines) {
        $trimLine = $line.Trim()
        # Detect chapter start line: e.g. "* **第001章_规则盲区**：..." or "## 第001章 规则盲区" or "第1章：..."
        $isChapHeader = $false
        $matchedNum = 0
        $matchedHead = ""
        $matchedRest = ""
        if ($trimLine -match '^(?:#{1,4}\s*|(?:[-*•]|\d+[\.、])\s*)\*{0,2}(第\s*[0-9零〇一二两三四五六七八九十百千]+\s*章[^\n：:*]*)\*{0,2}\s*[：:·\-—]?\s*(.*)$') {
            $isChapHeader = $true
            $matchedHead = $Matches[1].Trim()
            $matchedRest = $Matches[2].Trim()
            $matchedNum = Get-ChapterNumberFromText $matchedHead
        } elseif ($trimLine -match '^\*{0,2}(第\s*[0-9零〇一二两三四五六七八九十百千]+\s*章[^\n：:*]{0,20})\*{0,2}\s*[：:]\s*(.+)$') {
            $isChapHeader = $true
            $matchedHead = $Matches[1].Trim()
            $matchedRest = $Matches[2].Trim()
            $matchedNum = Get-ChapterNumberFromText $matchedHead
        }

        if ($isChapHeader -and $matchedNum -gt 0) {
            if ($null -ne $curItem) { $results += $curItem }
            $fn = Format-ChapterOutlineFilename -ChapNum $matchedNum -RawTitle $(if ($matchedHead -match '章\s*[_\-\s]*(.+)$' -and $Matches[1].Trim()) { $matchedHead } else { $matchedRest })
            $disp = ($fn -replace '\.md$', '') -replace '_', ' '
            $initBody = @("# $disp")
            if ($volContextLines.Count -gt 0) {
                $initBody += "> 本卷背景锚点：" + (($volContextLines -join "；") -replace '\s+', ' ')
            }
            if ($matchedRest) {
                $initBody += ""
                $initBody += "* **本章核心剧情**：$matchedRest"
            }
            $curItem = [ordered]@{
                chapter_num = $matchedNum
                filename    = $fn
                lines       = $initBody
            }
            continue
        }

        # Stop appending to last chapter if we hit a volume-ending section like "## 卷末高潮"
        if ($null -ne $curItem -and $trimLine -match '^#{1,3}\s*(?:卷末|下卷|备注|附：|总结)') {
            $results += $curItem
            $curItem = $null
            continue
        }

        if ($null -ne $curItem) {
            $curItem.lines += $line
        } else {
            if ($trimLine -match '^#{1,3}\s*(?:本卷核心|本卷舞台|核心目标)') {
                $inVolHeader = $true
            } elseif ($trimLine -match '^#{1,3}\s*') {
                $inVolHeader = $false
            } elseif ($inVolHeader -and $trimLine) {
                $cleanCtx = ($trimLine -replace '^[-*•]\s*', '') -replace '\*\*', ''
                if ($cleanCtx -and $volContextLines.Count -lt 3) { $volContextLines += $cleanCtx }
            }
        }
    }
    if ($null -ne $curItem) { $results += $curItem }

    $finalList = @()
    foreach ($it in $results) {
        $cBody = (($it.lines -join "`n").Trim()) + "`n"
        $finalList += [ordered]@{
            chapter_num = [int]$it.chapter_num
            filename    = [string]$it.filename
            content     = $cBody
        }
    }
    return $finalList
}

function Get-DefaultChapterOutlineTemplate {
    return @"
# 第XXX章 章节标题

【承接】紧接上章定格的时间/地点/余波（标明时间跨度）。
【场景】时间、地点、核心空间环境与外部压迫。
【在场人】出场角色及当前相对位置/关系水位（用于自动挂载角色卡）。
【信息差与意图】进场前谁知道什么、谁不知道什么；各方在本章想达成什么（防上帝视角与动机断层）。
【伏笔调度】
* 回收/推进旧伏笔：点名追踪表伏笔ID及本章第几拍触发（无则写无）
* 本章新埋伏笔：具体物证/台词/异象 + 预计回收条件（无则写无）
* 暂不揭晓：本章只能给侧面线索、不可说破的底牌
【反OOC禁区】1~2条白话底线（点名角色在本章绝不能做的反应或说漏的话）。
【动作序列】
1. 节拍一（起）：开场进入与局面定调
2. 节拍二（承）：试探、博弈或冲突升级的具体动作与台词
3. 节拍三（转）：张力顶点、微动作反差或反转节点
4. 节拍四（合）：局势收束与人物退场/状态落定
【动作→心理（白话）】
* 关键动作 → 潜台词与真实心理（大白话直白点破，拒绝空泛抒情）
【关键动作链（排死）】动作1→动作2→动作3→动作4（标明不可跳过的因果递进与场景边界）。
【本章不可逆变化】写完本章后，时间/关系/信息/筹码必须落定的实质增量（防原地踏步）。
【收尾钩】本章最终定格画面与悬念钩子（在此定格，严禁抢写下一章）。
"@.Trim() + "`n"
}

function Get-BookOutlineTemplate {
    param([string]$BookDir)
    if ($BookDir) {
        $p = Join-Path $BookDir "_outline_template.md"
        if (Test-Path $p -PathType Leaf) {
            $txt = (Read-TextSafe $p).Trim()
            if ($txt) { return ($txt + "`n") }
        }
    }
    return (Get-DefaultChapterOutlineTemplate)
}

function Get-DefaultCharacterTemplate {
    return @"
【角色卡：角色名】
【恒定底座】
* 出身与身份底色：
* 外貌与声纹记忆锚点：
* 表层/深层性格反差与习惯微动作：
* 口癖与说话风格：
* 核心渴望与软肋：
* 绝对 OOC 红线：
【当前阶段状态】
* 当前身份、关系水位与核心诉求：
"@.Trim() + "`n"
}

function Get-DefaultVolumePlanTemplate {
    return @"
# 本卷卷纲（战略脉络与伏笔规划）

【本卷定位】本卷核心舞台、时间跨度与在全书中的承上启下作用。
【核心矛盾与主线目标】本卷必须解决的主冲突与外部压迫。
【发展脉络（分阶段推进，每阶段可跨多章）】
1. 阶段一（起 · 局势定调）：初始局面、试探与入局代价
2. 阶段二（承 · 冲突升级与情感推拉）：博弈加码、误解或秘密发酵、关系水位变化
3. 阶段三（转 · 危机引爆与拐点）：关键底牌揭露、情绪/关系重大跃迁、伏笔集中回收
4. 阶段四（合 · 卷末收束与新局钩子）：阶段胜负落定、不可逆后果与引向下一卷的悬念
【本卷伏笔规划池（Fxx）】
* F01：[伏笔物证/台词/异象]｜计划埋设阶段：阶段一｜计划推进/回收窗口：阶段三
【主要角色本卷情感与关系弧光】
* 角色A → 角色B：开卷水位（...）→ 中段拉扯（...）→ 卷末落点（...）
【卷末硬钩子】引向下一卷的最终定格画面或悬念。
"@.Trim() + "`n"
}

function Get-BookVolumePlanTemplate {
    param([string]$BookDir)
    if ($BookDir) {
        $p = Join-Path $BookDir "_volume_plan_template.md"
        if (Test-Path $p -PathType Leaf) {
            $txt = (Read-TextSafe $p).Trim()
            if ($txt) { return ($txt + "`n") }
        }
    }
    return (Get-DefaultVolumePlanTemplate)
}

function Get-BookCharacterTemplate {
    param([string]$BookDir)
    if ($BookDir) {
        $p = Join-Path $BookDir "_character_template.md"
        if (Test-Path $p -PathType Leaf) {
            $txt = (Read-TextSafe $p).Trim()
            if ($txt) { return ($txt + "`n") }
        }
    }
    return (Get-DefaultCharacterTemplate)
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
            $vFull = $_.FullName
            $vChaps = @()
            $writtenNums = @{}
            $writtenBases = @{}
            Get-ChildItem -Path $vFull -Filter "*.md" -File | Where-Object { -not $_.Name.StartsWith("_") } | Sort-Object Name | ForEach-Object {
                $cNum = Get-ChapterNumberFromText $_.BaseName
                if ($cNum -gt 0) { $writtenNums[$cNum] = $_.Name }
                $writtenBases[$_.BaseName] = $_.Name
                $cObj = [ordered]@{
                    volume      = $vName
                    filename    = $_.Name
                    chapter_num = $cNum
                    rel_path    = "$vName/$($_.Name)"
                    chars       = (Read-TextSafe $_.FullName).Length
                }
                $vChaps += $cObj
                $allChapters += $cObj
            }

            $coDir = Join-Path $vFull "_outlines"
            $rawChapOutlines = @()
            if (Test-Path $coDir -PathType Container) {
                Get-ChildItem -Path $coDir -Filter "*.md" -File | ForEach-Object {
                    $coTxt = Read-TextSafe $_.FullName
                    $coNum = Get-ChapterNumberFromText $_.BaseName
                    $isDone = ($coNum -gt 0 -and $writtenNums.ContainsKey($coNum)) -or $writtenBases.ContainsKey($_.BaseName)
                    $matchedChapFn = if ($coNum -gt 0 -and $writtenNums.ContainsKey($coNum)) { $writtenNums[$coNum] } elseif ($writtenBases.ContainsKey($_.BaseName)) { $writtenBases[$_.BaseName] } else { "" }
                    $rawChapOutlines += [ordered]@{
                        filename        = $_.Name
                        title           = $_.BaseName
                        chapter_num     = $coNum
                        chars           = $coTxt.Length
                        written         = [bool]$isDone
                        written_chapter = $matchedChapFn
                        content         = $coTxt
                    }
                }
            }
            $sortedChapOutlines = @($rawChapOutlines | Sort-Object @{ Expression = { if ($_.chapter_num -gt 0) { $_.chapter_num } else { 999999 } } }, filename)
            $vOutline = Read-TextSafe (Join-Path $vFull "_volume_outline.md")
            $vPlan = Read-TextSafe (Join-Path $vFull "_volume_plan.md")
            $volumes += [ordered]@{
                name               = $vName
                outline            = $vOutline
                has_legacy_outline = (-not [string]::IsNullOrWhiteSpace($vOutline))
                volume_plan        = $vPlan
                has_volume_plan    = (-not [string]::IsNullOrWhiteSpace($vPlan))
                chapter_outlines   = $sortedChapOutlines
                chapters           = $vChaps
            }
        }
    }

    $lastChapterTail = ""
    $lastChapterName = ""
    if ($allChapters.Count -gt 0) {
        $last = $allChapters[$allChapters.Count - 1]
        $lastChapterName = $last.rel_path
        $fullLast = Read-TextSafe (Join-Path $chapDir $last.rel_path)
        $lastChapterTail = if ($fullLast.Length -gt 550) { $fullLast.Substring($fullLast.Length - 550) } else { $fullLast }
    }

    $customTplPath = Join-Path $bDir "_outline_template.md"
    $hasCustomTpl = (Test-Path $customTplPath -PathType Leaf) -and (-not [string]::IsNullOrWhiteSpace((Read-TextSafe $customTplPath)))
    $customVpTplPath = Join-Path $bDir "_volume_plan_template.md"
    $hasCustomVpTpl = (Test-Path $customVpTplPath -PathType Leaf) -and (-not [string]::IsNullOrWhiteSpace((Read-TextSafe $customVpTplPath)))
    $customCharTplPath = Join-Path $bDir "_character_template.md"
    $hasCustomCharTpl = (Test-Path $customCharTplPath -PathType Leaf) -and (-not [string]::IsNullOrWhiteSpace((Read-TextSafe $customCharTplPath)))
    $trackerTxt = Read-TextSafe (Join-Path $bDir "02_记忆与状态追踪表.md")

    # Compute chapter health: detect missing chapter gaps & unsynced chapters on disk
    $chapNumsPresent = @()
    foreach ($c in $allChapters) {
        if ($c.chapter_num -gt 0) { $chapNumsPresent += [int]$c.chapter_num }
    }
    $chapNumSet = New-Object 'System.Collections.Generic.HashSet[int]'
    foreach ($cn in $chapNumsPresent) { [void]$chapNumSet.Add($cn) }
    $maxChapNum = if ($chapNumsPresent.Count -gt 0) { [int](($chapNumsPresent | Measure-Object -Maximum).Maximum) } else { 0 }
    $missingChaps = @()
    if ($maxChapNum -gt 1) {
        for ($k = 1; $k -lt $maxChapNum; $k++) {
            if (-not $chapNumSet.Contains($k)) { $missingChaps += $k }
        }
    }
    $lastSyncedChap = 0
    $hasExplicitSync = ($null -ne $meta.PSObject.Properties["last_synced_chapter"])
    if ($hasExplicitSync) {
        $lastSyncedChap = [int]$meta.last_synced_chapter
    } elseif ($maxChapNum -gt 0 -and $trackerTxt.Trim()) {
        # Legacy book without explicit meta.last_synced_chapter: treat existing disk chapters as synced until next write
        $lastSyncedChap = $maxChapNum
    }
    $unsyncedChaps = @()
    foreach ($c in $allChapters) {
        if ($c.chapter_num -gt $lastSyncedChap) {
            $unsyncedChaps += [ordered]@{
                volume      = $c.volume
                filename    = $c.filename
                chapter_num = $c.chapter_num
            }
        }
    }
    $unsyncedChaps = @($unsyncedChaps | Sort-Object chapter_num)

    return [ordered]@{
        id                          = $id
        archived                    = [bool]$loc.Archived
        meta                        = $meta
        bible                       = Read-TextSafe (Join-Path $bDir "00_设定圣经.md")
        outline                     = Read-TextSafe (Join-Path $bDir "01_全书总纲与分卷计划.md")
        tracker                     = $trackerTxt
        outline_template                = (Get-BookOutlineTemplate -BookDir $bDir)
        has_custom_outline_template     = [bool]$hasCustomTpl
        volume_plan_template            = (Get-BookVolumePlanTemplate -BookDir $bDir)
        has_custom_volume_plan_template = [bool]$hasCustomVpTpl
        character_template              = (Get-BookCharacterTemplate -BookDir $bDir)
        has_custom_character_template   = [bool]$hasCustomCharTpl
        characters                    = @(Read-JsonDir (Join-Path $bDir "characters"))
        volumes                     = $volumes
        chapter_count               = $allChapters.Count
        last_chapter_name           = $lastChapterName
        last_chapter_tail           = $lastChapterTail
        chapter_health              = [ordered]@{
            max_chapter_num     = $maxChapNum
            last_synced_chapter = $lastSyncedChap
            missing_chapters    = $missingChaps
            unsynced_chapters   = $unsyncedChaps
        }
    }
}

function Get-VolumeOutlineText {
    param($Detail, [string]$VolumeName)
    if (-not $Detail -or -not $Detail.volumes) { return @{ Name = ""; Content = ""; Volume = $null } }
    $vols = @($Detail.volumes)
    if ($vols.Count -eq 0) { return @{ Name = ""; Content = ""; Volume = $null } }
    $target = $null
    if ($VolumeName) {
        $vClean = Sanitize-Id $VolumeName
        $target = $vols | Where-Object { $_.name -eq $VolumeName -or $_.name -eq $vClean } | Select-Object -First 1
    }
    if (-not $target) { $target = $vols[$vols.Count - 1] }
    return @{ Name = [string]$target.name; Content = [string]$target.outline; Volume = $target }
}

function Get-ActiveChapterOutlineContext {
    param(
        $Detail,
        [string]$VolumeName = "",
        [string]$ChapterOutlineFilename = "",
        [string]$ChapterHint = "",
        [int]$ChapterNum = 0
    )
    $vInfo = Get-VolumeOutlineText -Detail $Detail -VolumeName $VolumeName
    $vol = $vInfo.Volume
    if (-not $vol) {
        return @{ VolumeName = ""; Current = $null; Prev = $null; Next = $null; AllOutlines = @(); LegacyVolumeOutline = "" }
    }
    $list = @($vol.chapter_outlines)
    $cur = $null
    if ($list.Count -gt 0) {
        if ($ChapterOutlineFilename) {
            $cleanFn = $ChapterOutlineFilename.Trim()
            $cur = $list | Where-Object { $_.filename -eq $cleanFn -or $_.title -eq ($cleanFn -replace '\.md$', '') } | Select-Object -First 1
        }
        $targetNum = $ChapterNum
        if ($targetNum -le 0 -and $ChapterHint) {
            $targetNum = Get-ChapterNumberFromText $ChapterHint
        }
        if (-not $cur -and $targetNum -gt 0) {
            $cur = $list | Where-Object { $_.chapter_num -eq $targetNum } | Select-Object -First 1
        }
        if (-not $cur) {
            $cur = $list | Where-Object { -not $_.written } | Select-Object -First 1
        }
        if (-not $cur) {
            $cur = $list[$list.Count - 1]
        }
    }
    $prev = $null
    $next = $null
    if ($cur -and $list.Count -gt 1) {
        $idx = -1
        for ($i = 0; $i -lt $list.Count; $i++) {
            if ($list[$i].filename -eq $cur.filename) { $idx = $i; break }
        }
        if ($idx -gt 0) { $prev = $list[$idx - 1] }
        if ($idx -ge 0 -and $idx -lt ($list.Count - 1)) { $next = $list[$idx + 1] }
    }
    return @{
        VolumeName          = [string]$vol.name
        Current             = $cur
        Prev                = $prev
        Next                = $next
        AllOutlines         = $list
        LegacyVolumeOutline = [string]$vol.outline
    }
}

function Get-VolumeChapterDirectorySummary {
    param($VolumeObj)
    if (-not $VolumeObj) { return "" }
    $list = @($VolumeObj.chapter_outlines)
    if ($list.Count -eq 0) { return [string]$VolumeObj.outline }
    $rows = @()
    foreach ($co in $list) {
        $firstLine = (($co.content -split "`r?`n" | Where-Object { $_.Trim() -and $_ -notmatch '^\s*#' } | Select-Object -First 1) -replace '\s+', ' ')
        if ($firstLine.Length -gt 90) { $firstLine = $firstLine.Substring(0, 90) + "…" }
        $st = if ($co.written) { "已写" } else { "待写" }
        $rows += "* [$st] **$($co.title)**：$firstLine"
    }
    return ($rows -join "`n")
}

function Extract-MentionedChapterNumbers {
    param([string]$Text)
    $nums = New-Object 'System.Collections.Generic.List[int]'
    $seen = New-Object 'System.Collections.Generic.HashSet[int]'
    if (-not $Text) { return @() }
    # 1. Ranges like 第1~5章 / 第001-003章 / 1到4章
    foreach ($rm in [regex]::Matches($Text, '第?\s*(\d{1,3})\s*[~～\-—至到]\s*第?\s*(\d{1,3})\s*章')) {
        $a = [int]$rm.Groups[1].Value; $b = [int]$rm.Groups[2].Value
        if ($a -gt $b) { $t = $a; $a = $b; $b = $t }
        if ($a -gt 0 -and ($b - $a) -le 12) {
            for ($k = $a; $k -le $b; $k++) {
                if ($seen.Add($k)) { [void]$nums.Add($k) }
            }
        }
    }
    # 2. Explicit 第X章 (Arabic or Chinese numerals)
    foreach ($m in [regex]::Matches($Text, '第\s*([0-9]+|[零〇一二两三四五六七八九十百]+)\s*章')) {
        $nVal = Get-ChapterNumberFromText $m.Value
        if ($nVal -gt 0 -and $seen.Add($nVal)) { [void]$nums.Add($nVal) }
    }
    # 3. Bare 3-digit zero-padded chapter codes like 001, 002, 015
    foreach ($zm in [regex]::Matches($Text, '(?<![0-9])0(\d{2})(?![0-9])')) {
        $zVal = [int]$zm.Groups[1].Value
        if ($zVal -gt 0 -and $seen.Add($zVal)) { [void]$nums.Add($zVal) }
    }
    return @($nums)
}

function Build-WorldbuildContext {
    param(
        [string]$BookId,
        [string]$VolumeName = "",
        [string]$Focus = "worldbuild",
        [string]$FocusGuide = "",
        $Messages = $null,
        $CharacterIds = $null
    )
    $staticBlocks = @()
    $dynamicBlocks = @()
    $summaryTags = @()
    if (-not $BookId) {
        return @{ StaticBlocks = $staticBlocks; DynamicBlocks = $dynamicBlocks; Summary = "" }
    }

    $loc = Resolve-BookDir -BookId $BookId -PreferArchived $false
    $bDir = $loc.Dir
    $detail = Get-ProjectDetail -BookId $BookId
    $vInfo = Get-VolumeOutlineText -Detail $detail -VolumeName $VolumeName

    $msgArr = @($Messages | Where-Object { $_ -and $_.content })
    $latestUserMsg = ""
    for ($i = $msgArr.Count - 1; $i -ge 0; $i--) {
        if ($msgArr[$i].role -eq "user") { $latestUserMsg = [string]$msgArr[$i].content; break }
    }

    # --- A. FROZEN STATIC PREFIX (never mutates mid-conversation -> 90%+ KV Prefix Cache hit!) ---
    $staticBlocks += "=== 当前绑定作品：《$($detail.meta.title)》（题材：$($detail.meta.genre)） ==="
    $docHits = @()
    if ($detail.bible -and $detail.bible.Trim()) {
        $staticBlocks += "--- 【磁盘实况】《00_设定圣经.md》 ---`n$($detail.bible.Trim())"
        $docHits += "圣经"
    }
    if ($detail.outline -and $detail.outline.Trim()) {
        $staticBlocks += "--- 【磁盘实况】《01_全书总纲与分卷计划.md》 ---`n$($detail.outline.Trim())"
        $docHits += "总纲"
    }
    if ($vInfo.Volume -and $vInfo.Volume.volume_plan -and ([string]$vInfo.Volume.volume_plan).Trim()) {
        $staticBlocks += "--- 【磁盘实况】当前卷《$($vInfo.Name)》独立卷纲（_volume_plan.md · 本卷发展脉络与伏笔规划池） ---`n$(([string]$vInfo.Volume.volume_plan).Trim())"
        $docHits += "卷纲"
    }

    # Core character cards sorted deterministically by id
    $allChars = @($detail.characters | Where-Object { $_ -and $_.id } | Sort-Object id)
    if ($allChars.Count -gt 0) {
        $coreBlocks = @()
        $minorIndex = @()
        $coreCnt = 0
        foreach ($cObj in $allChars) {
            $cid = [string]$cObj.id
            if (([string]$cObj.tier).ToLower() -ne "minor" -and $coreCnt -lt 20) {
                if ($cObj.content -and ([string]$cObj.content).Trim()) {
                    $coreBlocks += "#### 角色卡：$($cObj.name)（$($cObj.role) · core核心 · id=$cid）`n$(([string]$cObj.content).Trim())"
                    $coreCnt++
                }
            } else {
                $minorIndex += "- $($cObj.name)（$($cObj.role) · id=$cid）"
            }
        }
        if ($coreBlocks.Count -gt 0) {
            $staticBlocks += "--- 【磁盘实况】核心角色卡全文（共 $($coreBlocks.Count) 张，按 id 固定排序） ---`n" + ($coreBlocks -join "`n`n")
            $summaryTags += "核心角色 $($coreBlocks.Count) 张"
        }
        if ($minorIndex.Count -gt 0) {
            $staticBlocks += "--- 本书其余配角卡索引（共 $($minorIndex.Count) 张；提问点名即可按需展开） ---`n" + (($minorIndex | Select-Object -First 60) -join "`n")
        }
    }

    # All volumes' chapter outline directory overview
    $allVols = @($detail.volumes)
    $dirSections = @()
    if ($vInfo.Volume) {
        $curDir = Get-VolumeChapterDirectorySummary $vInfo.Volume
        if ($curDir) { $dirSections += "### 当前选中卷《$($vInfo.Name)》`n$curDir" }
    }
    foreach ($ov in $allVols) {
        if (-not $ov -or ($vInfo.Volume -and $ov.name -eq $vInfo.Name)) { continue }
        $oDir = Get-VolumeChapterDirectorySummary $ov
        if ($oDir) { $dirSections += "### 其他分卷《$($ov.name)》`n$oDir" }
    }
    if ($dirSections.Count -gt 0) {
        $staticBlocks += "--- 【磁盘实况】全书已落地章纲目录总览 ---`n" + ($dirSections -join "`n`n")
    }

    if ($detail.tracker -and $detail.tracker.Trim()) {
        $staticBlocks += "--- 【磁盘实况】《02_记忆与状态追踪表.md》 ---`n$($detail.tracker.Trim())"
        $docHits += "追踪表"
    }
    if ($docHits.Count -gt 0) { $summaryTags += ($docHits -join "+") }

    # --- B. DYNAMIC PER-TURN ADDENDUM (appended AFTER latest user message -> never invalidates system or past turns!) ---
    if ($FocusGuide -and $Focus -ne "worldbuild") {
        $dynamicBlocks += "【本轮聚焦指引】：$FocusGuide"
    }

    # On-demand templates
    if ($Focus -eq "volume_plan" -or ($latestUserMsg -match '卷纲|本卷脉络|模板')) {
        if ($detail.volume_plan_template -and $detail.volume_plan_template.Trim()) {
            $dynamicBlocks += "--- 本书【独立卷纲模板】 ---`n$($detail.volume_plan_template.Trim())"
            $summaryTags += "卷纲模板"
        }
    }
    if ($Focus -eq "vol_outline" -or ($latestUserMsg -match '细纲|章纲|模板')) {
        if ($detail.outline_template -and $detail.outline_template.Trim()) {
            $dynamicBlocks += "--- 本书【逐章细纲模板】 ---`n$($detail.outline_template.Trim())"
            $summaryTags += "章纲模板"
        }
    }
    if ($latestUserMsg -match '角色卡|人设|模板|人物') {
        if ($detail.character_template -and $detail.character_template.Trim()) {
            $dynamicBlocks += "--- 本书【角色卡模板】 ---`n$($detail.character_template.Trim())"
            $summaryTags += "角色卡模板"
        }
    }

    # On-demand landed chapter outlines (lean max 3)
    $allLandedCos = @()
    foreach ($vv in $allVols) {
        if (-not $vv) { continue }
        foreach ($co in @($vv.chapter_outlines)) {
            if ($co -and $co.content) {
                $allLandedCos += [pscustomobject]@{
                    volume      = [string]$vv.name
                    title       = [string]$co.title
                    filename    = [string]$co.filename
                    chapter_num = [int]$co.chapter_num
                    written     = [bool]$co.written
                    content     = [string]$co.content
                }
            }
        }
    }
    $mentionedNums = @(Extract-MentionedChapterNumbers $latestUserMsg)
    $selectedCos = New-Object 'System.Collections.Generic.List[object]'
    $selectedCoKeys = New-Object 'System.Collections.Generic.HashSet[string]'
    $maxFullCos = 3
    foreach ($mn in $mentionedNums) {
        if ($selectedCos.Count -ge $maxFullCos) { break }
        foreach ($h in @($allLandedCos | Where-Object { $_.chapter_num -eq $mn })) {
            if ($selectedCos.Count -ge $maxFullCos) { break }
            $k = "$($h.volume)/$($h.filename)"
            if ($selectedCoKeys.Add($k)) { [void]$selectedCos.Add($h) }
        }
    }
    if (($Focus -eq "vol_outline" -or ($latestUserMsg -match '章纲|细纲|下一章|上一章|剧情推进')) -and $selectedCos.Count -lt $maxFullCos -and $vInfo.Volume) {
        $curVolCos = @($allLandedCos | Where-Object { $_.volume -eq $vInfo.Name } | Sort-Object chapter_num, filename)
        if ($curVolCos.Count -gt 0) {
            $firstUnw = -1
            for ($ci = 0; $ci -lt $curVolCos.Count; $ci++) { if (-not $curVolCos[$ci].written) { $firstUnw = $ci; break } }
            $win = @()
            if ($firstUnw -ge 0) {
                $win = @($curVolCos[[Math]::Max(0, $firstUnw - 1)..[Math]::Min($curVolCos.Count - 1, $firstUnw + 1)])
            } else {
                $win = @($curVolCos | Select-Object -Last 2)
            }
            foreach ($h in $win) {
                if ($selectedCos.Count -ge $maxFullCos) { break }
                $k = "$($h.volume)/$($h.filename)"
                if ($selectedCoKeys.Add($k)) { [void]$selectedCos.Add($h) }
            }
        }
    }
    $mountedCoBlob = ""
    if ($selectedCos.Count -gt 0) {
        $orderedCos = @($selectedCos | Sort-Object volume, chapter_num, filename)
        $coFullParts = @()
        $coShortLabels = @()
        foreach ($sc in $orderedCos) {
            $stTag = if ($sc.written) { "已写正文" } else { "待写" }
            $coFullParts += "#### [$($sc.volume) · $stTag] $($sc.title)`n$($sc.content.Trim())"
            $coShortLabels += if ($sc.chapter_num -gt 0) { ("第{0:D3}章" -f $sc.chapter_num) } else { $sc.title }
        }
        $mountedCoBlob = $coFullParts -join "`n`n"
        $dynamicBlocks += "--- 【本轮按需展开】相关逐章细纲全文（共 $($orderedCos.Count) 章） ---`n$mountedCoBlob"
        $summaryTags += ("展开章纲(" + ($coShortLabels -join "/") + ")")
    }

    # On-demand written chapter prose
    if ($latestUserMsg -match '正文|已写|写出来的|上一章内容|原文|吃书' -and [int]$detail.chapter_count -gt 0) {
        $proseParts = @()
        $allWritten = @()
        foreach ($vv in $allVols) { foreach ($wc in @($vv.chapters)) { if ($wc -and $wc.rel_path) { $allWritten += $wc } } }
        $targetWritten = @()
        foreach ($mn in $mentionedNums) {
            $wh = $allWritten | Where-Object { $_.chapter_num -eq $mn } | Select-Object -First 1
            if ($wh) { $targetWritten += $wh }
        }
        if ($targetWritten.Count -eq 0 -and ($latestUserMsg -match '上一章|最新一章|最新章')) {
            $lastW = $allWritten | Select-Object -Last 1
            if ($lastW) { $targetWritten += $lastW }
        }
        foreach ($tw in ($targetWritten | Select-Object -First 2)) {
            $wPath = Join-Path $bDir ("chapters\" + $tw.rel_path)
            if (Test-Path $wPath -PathType Leaf) {
                $wTxt = (Read-TextSafe $wPath).Trim()
                if ($wTxt.Length -gt 6000) { $wTxt = $wTxt.Substring(0, 6000) + "`n…（正文较长已截断至前6000字）" }
                $proseParts += "#### 已写正文：$($tw.filename)`n$wTxt"
            }
        }
        if ($proseParts.Count -gt 0) {
            $dynamicBlocks += "--- 【本轮按需展开】已落盘章节正文 ---`n" + ($proseParts -join "`n`n")
            $summaryTags += "正文 $($proseParts.Count) 章"
        }
    }

    # On-demand cold archive
    if ($Focus -eq "tracker" -or ($latestUserMsg -match '归档|以前|之前|历史|已回收|旧伏笔|回顾')) {
        $coldArchPath = Join-Path $bDir "03_历程与已回收伏笔归档.md"
        if (Test-Path $coldArchPath -PathType Leaf) {
            $coldTxt = (Read-TextSafe $coldArchPath).Trim()
            if ($coldTxt -and ($coldTxt -match '(?m)^[-*]\s+' -or $coldTxt.Length -gt 80)) {
                if ($coldTxt.Length -gt 3500) { $coldTxt = "…（已截取最近归档）…`n" + $coldTxt.Substring($coldTxt.Length - 3500) }
                $dynamicBlocks += "--- 【本轮按需展开】《03_历程与已回收伏笔归档.md》 ---`n$coldTxt"
                $summaryTags += "冷归档"
            }
        }
    }

    # On-demand minor character cards
    $minorChars = @($allChars | Where-Object { ([string]$_.tier).ToLower() -eq "minor" })
    if ($minorChars.Count -gt 0) {
        $pinnedSet = New-Object 'System.Collections.Generic.HashSet[string]'
        if ($null -ne $CharacterIds) { foreach ($cid in @($CharacterIds)) { if ($cid) { [void]$pinnedSet.Add([string]$cid) } } }
        $minorMatchSrc = "$latestUserMsg`n$mountedCoBlob"
        $minorBlocks = @()
        foreach ($mc in $minorChars) {
            $mcId = [string]$mc.id
            $bName = Get-CharacterBaseName ([string]$mc.name)
            if (($pinnedSet.Contains($mcId) -or ($bName -and $bName.Length -ge 2 -and $minorMatchSrc.Contains($bName))) -and $mc.content) {
                $minorBlocks += "#### 配角卡：$($mc.name)（$($mc.role) · minor配角 · id=$mcId）`n$(([string]$mc.content).Trim())"
            }
        }
        if ($minorBlocks.Count -gt 0) {
            $dynamicBlocks += "--- 【本轮按需展开】提及配角卡（共 $($minorBlocks.Count) 张） ---`n" + ($minorBlocks -join "`n`n")
            $summaryTags += "配角 $($minorBlocks.Count) 张"
        }
    }

    return @{
        StaticBlocks  = $staticBlocks
        DynamicBlocks = $dynamicBlocks
        Summary       = ($summaryTags -join " · ")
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
    $baseMsg = if ($Exception) { [string]$Exception.Message } else { "未知网络异常" }
    $webEx = $null
    if ($Exception -is [System.Net.WebException]) { $webEx = $Exception }
    elseif ($Exception -and $Exception.InnerException -is [System.Net.WebException]) { $webEx = $Exception.InnerException }
    if ($webEx -and $webEx.Response) {
        $resp = $null
        try {
            $resp = [System.Net.HttpWebResponse]$webEx.Response
            $code = [int]$resp.StatusCode
            $errStream = $resp.GetResponseStream()
            if ($errStream) {
                $sr = New-Object System.IO.StreamReader($errStream, [System.Text.Encoding]::UTF8)
                $rawBody = $sr.ReadToEnd()
                $sr.Close()
                if ($rawBody) {
                    try {
                        $errObj = $rawBody | ConvertFrom-Json
                        if ($errObj.error -and $errObj.error.message) { return "HTTP $code - $($errObj.error.message)" }
                        if ($errObj.message) { return "HTTP $code - $($errObj.message)" }
                        if ($errObj.base_resp -and $errObj.base_resp.status_msg) { return "HTTP $code - $($errObj.base_resp.status_msg)" }
                    } catch {}
                    $snippet = if ($rawBody.Length -gt 300) { $rawBody.Substring(0, 300) + "..." } else { $rawBody }
                    return "HTTP $code - $snippet"
                }
            }
            return "HTTP $code - $($webEx.Message)"
        } catch {} finally {
            if ($resp) { try { $resp.Close() } catch {} }
        }
    }
    if ($webEx -and $webEx.Message) { return $webEx.Message }
    return $baseMsg
}

function Extract-UsageFromChunk {
    param($UsageObj)
    $res = @{ has = $false; prompt = [long]0; cached = [long]0; completion = [long]0 }
    if ($null -eq $UsageObj) { return $res }
    try {
        $tmpVal = [long]0
        if ($null -ne $UsageObj.prompt_tokens -and [long]::TryParse([string]$UsageObj.prompt_tokens, [ref]$tmpVal) -and $tmpVal -gt 0) {
            $res.prompt = $tmpVal; $res.has = $true
        }
        $tmpVal = [long]0
        if ($null -ne $UsageObj.completion_tokens -and [long]::TryParse([string]$UsageObj.completion_tokens, [ref]$tmpVal) -and $tmpVal -ge 0) {
            $res.completion = $tmpVal; $res.has = $true
        }
        $cCand = [long]0
        if ($UsageObj.prompt_tokens_details -and $null -ne $UsageObj.prompt_tokens_details.cached_tokens) {
            $tmpVal = [long]0
            if ([long]::TryParse([string]$UsageObj.prompt_tokens_details.cached_tokens, [ref]$tmpVal) -and $tmpVal -gt $cCand) { $cCand = $tmpVal }
        }
        if ($null -ne $UsageObj.prompt_cache_hit_tokens) {
            $tmpVal = [long]0
            if ([long]::TryParse([string]$UsageObj.prompt_cache_hit_tokens, [ref]$tmpVal) -and $tmpVal -gt $cCand) { $cCand = $tmpVal }
        }
        if ($null -ne $UsageObj.cache_read_input_tokens) {
            $tmpVal = [long]0
            if ([long]::TryParse([string]$UsageObj.cache_read_input_tokens, [ref]$tmpVal) -and $tmpVal -gt $cCand) { $cCand = $tmpVal }
        }
        $res.cached = $cCand
    } catch {}
    return $res
}

function Invoke-LLMChatStream {
    param(
        [array]$Messages,
        [string]$Model,
        [double]$Temp,
        [string]$ApiBase,
        [string]$ApiKey,
        [bool]$RequiresKey = $true,
        [string]$Provider = "openuncensored",
        [string]$Stage = "draft",
        $OutStream = $null,
        [int]$MaxTokens = 0,
        [string]$TaskId = "",
        [int]$Attempt = 1,
        [bool]$IncludeUsage = $true,
        [object]$EnableThinking = $null,
        [bool]$SendThinkingParams = $true
    )
    if ($RequiresKey -and -not $ApiKey) {
        throw "未检测到平台 [$Provider] 的 API Key，请在 .env/.tmp 中配置或在「高级」栏临时填入 Key。"
    }
    if (-not $ApiBase) {
        throw "API 接口地址不能为空。"
    }

    try {
        [System.Net.ServicePointManager]::DefaultConnectionLimit = 64
        [System.Net.ServicePointManager]::SecurityProtocol = [System.Net.SecurityProtocolType]::Tls12 -bor 12288
    } catch {
        [System.Net.ServicePointManager]::SecurityProtocol = [System.Net.SecurityProtocolType]::Tls12
    }

    $reqSw = [System.Diagnostics.Stopwatch]::StartNew()
    if ($TaskId) {
        Update-LiveTaskProgress -TaskId $TaskId -Status "running" -Stage "正在连接模型 [$Provider / $Model]..." -Chars 0 -ThinkChars 0 -Preview "" -Attempt $Attempt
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

    # 所有接入模型默认关闭思考模式（仅当前端模型设置手动开启 enable_thinking=true 时才启用）
    $thinkingOn = if ($null -ne $EnableThinking) { [bool]$EnableThinking } else { [bool]$script:CurrentReqEnableThinking }
    Write-ServerLog "INFO" "LLM 请求开始 [$Stage][$Provider/$Model] thinking=$(if ($thinkingOn) { 'ON' } else { 'OFF' }) attempt=$Attempt task=$TaskId"
    $baseTok = if ($MaxTokens -gt 0) { $MaxTokens } else { 4096 }
    $maxTok = if ($thinkingOn -and $baseTok -lt 8192) { 8192 } else { $baseTok }

    $cleanMsgs = @()
    foreach ($m in @($Messages)) {
        if ($m -and $m.role -and ($null -ne $m.content)) {
            $cleanMsgs += @{ role = [string]$m.role; content = [string]$m.content }
        }
    }

    $payload = @{
        model       = $Model
        temperature = $Temp
        max_tokens  = $maxTok
        stream      = $true
        messages    = $cleanMsgs
    }
    $sentIncludeUsage = $false
    if ($IncludeUsage) {
        $payload.stream_options = @{ include_usage = $true }
        $sentIncludeUsage = $true
    }
    $sentThinkingCtrl = $false
    if ($SendThinkingParams) {
        switch ($Provider) {
            "openuncensored" {
                if (-not $thinkingOn) {
                    $payload.reasoning_effort = "none"
                    $payload.chat_template_kwargs = @{ thinking = $false; enable_thinking = $false }
                    $sentThinkingCtrl = $true
                }
            }
            "venice" {
                $payload.venice_parameters = @{ enable_thinking = [bool]$thinkingOn }
                if (-not $thinkingOn) { $payload.reasoning_effort = "none" }
                $sentThinkingCtrl = $true
            }
            "qwen" {
                $payload.enable_thinking = [bool]$thinkingOn
                $sentThinkingCtrl = $true
            }
            "openrouter" {
                if (-not $thinkingOn) {
                    $payload.reasoning = @{ effort = "none"; exclude = $true }
                    $sentThinkingCtrl = $true
                }
            }
            "deepseek" {
                if ($Model -notmatch '(?i)reasoner') {
                    $payload.thinking = @{ type = $(if ($thinkingOn) { "enabled" } else { "disabled" }) }
                    $sentThinkingCtrl = $true
                }
            }
            default {
                if (-not $thinkingOn) {
                    $payload.reasoning_effort = "none"
                    $sentThinkingCtrl = $true
                }
            }
        }
    }
    $payload = $payload | ConvertTo-Json -Depth 6 -Compress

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
    $rawNonSse = New-Object System.Text.StringBuilder
    $httpResp = $null
    try {
        $httpResp = $httpReq.GetResponse()
    } catch {
        $detailErr = Format-WebExceptionDetail $_.Exception
        $isNonParamErr = ($detailErr -match '(?i)invalid.*model|model.*not found|quota|insufficient|balance|credit|context_length|maximum context|rate.?limit|api.?key|unauthorized')
        if ($sentThinkingCtrl -and ($detailErr -match 'HTTP 400|HTTP 422') -and (-not $isNonParamErr)) {
            Write-ServerLog "WARN" "上游 [$Provider/$Model] 不兼容思考开关参数，自动降级重试: $detailErr"
            return Invoke-LLMChatStream -Messages $Messages -Model $Model -Temp $Temp -ApiBase $ApiBase -ApiKey $ApiKey -RequiresKey $RequiresKey -Provider $Provider -Stage $Stage -OutStream $OutStream -MaxTokens $MaxTokens -TaskId $TaskId -Attempt $Attempt -IncludeUsage $IncludeUsage -EnableThinking $EnableThinking -SendThinkingParams $false
        }
        if ($sentIncludeUsage -and ($detailErr -match 'HTTP 400|HTTP 422') -and (-not $isNonParamErr)) {
            Write-ServerLog "WARN" "上游 [$Provider/$Model] 不兼容 stream_options.include_usage，自动降级重试: $detailErr"
            return Invoke-LLMChatStream -Messages $Messages -Model $Model -Temp $Temp -ApiBase $ApiBase -ApiKey $ApiKey -RequiresKey $RequiresKey -Provider $Provider -Stage $Stage -OutStream $OutStream -MaxTokens $MaxTokens -TaskId $TaskId -Attempt $Attempt -IncludeUsage $false -EnableThinking $EnableThinking -SendThinkingParams $SendThinkingParams
        }
        throw $detailErr
    }

    if ($TaskId) {
        Update-LiveTaskProgress -TaskId $TaskId -Status "running" -Stage "已建立连接，等待模型首字输出..." -Chars 0 -ThinkChars 0 -Preview "" -Attempt $Attempt
    }

    $clientDisconnected = $false
    $thinkChars = 0
    $thinkChunkCount = 0
    $contentChunkCount = 0
    $sawSseData = $false
    $usagePrompt = [long]0
    $usageCached = [long]0
    $usageCompletion = [long]0
    $sawUsage = $false
    try {
        $respStream = $httpResp.GetResponseStream()
        $reader = New-Object System.IO.StreamReader($respStream, [System.Text.Encoding]::UTF8)
        while (-not $reader.EndOfStream) {
            $line = $reader.ReadLine()
            if (-not $line) { continue }
            if ($line.StartsWith("data:")) {
                $sawSseData = $true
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
                if ($chunkObj.usage) {
                    $uParsed = Extract-UsageFromChunk $chunkObj.usage
                    if ($uParsed.has) {
                        if ($uParsed.prompt -gt 0) { $usagePrompt = $uParsed.prompt }
                        if ($uParsed.completion -gt 0) { $usageCompletion = $uParsed.completion }
                        if ($uParsed.cached -gt $usageCached) { $usageCached = $uParsed.cached }
                        $sawUsage = $true
                    }
                }
                if ($chunkObj.choices -and $chunkObj.choices.Count -gt 0) {
                    $deltaObj = $chunkObj.choices[0].delta
                    if (-not $deltaObj -and $chunkObj.choices[0].message) {
                        $deltaObj = $chunkObj.choices[0].message
                    }
                    if ($deltaObj) {
                        $rDelta = ""
                        if ($deltaObj.reasoning_content) { $rDelta = [string]$deltaObj.reasoning_content }
                        elseif ($deltaObj.reasoning) { $rDelta = [string]$deltaObj.reasoning }
                        elseif ($deltaObj.thinking) { $rDelta = [string]$deltaObj.thinking }
                        if ($rDelta) {
                            $thinkChars += $rDelta.Length
                            $thinkChunkCount++
                            if ($thinkChunkCount -eq 1 -or ($thinkChunkCount % 8 -eq 0)) {
                                if ($TaskId) {
                                    Update-LiveTaskProgress -TaskId $TaskId -Status "running" -Stage "🧠 模型深度思考中..." -Chars $sb.Length -ThinkChars $thinkChars -Preview "" -Attempt $Attempt
                                }
                                if ($OutStream) {
                                    try {
                                        Write-SseEvent $OutStream "thinking" @{ stage = $Stage; chars = $thinkChars }
                                    } catch {
                                        $clientDisconnected = $true
                                        $httpReq.Abort()
                                        break
                                    }
                                }
                            }
                        }
                        $delta = [string]$deltaObj.content
                        if ($delta) {
                            [void]$sb.Append($delta)
                            $contentChunkCount++
                            if ($TaskId -and ($contentChunkCount -eq 1 -or ($contentChunkCount % 6 -eq 0))) {
                                $curTxt = $sb.ToString()
                                $tail = if ($curTxt.Length -gt 120) { $curTxt.Substring($curTxt.Length - 120) } else { $curTxt }
                                $tail = ($tail -replace '[\r\n]+', ' ').Trim()
                                Update-LiveTaskProgress -TaskId $TaskId -Status "running" -Stage "✍️ 正在生成内容..." -Chars $curTxt.Length -ThinkChars $thinkChars -Preview $tail -Attempt $Attempt
                            }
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
            } elseif (-not $sawSseData -and $rawNonSse.Length -lt 2097152) {
                [void]$rawNonSse.AppendLine($line)
            }
        }
        $reader.Close()
    } finally {
        if ($httpResp) { try { $httpResp.Close() } catch {} }
    }
    if ($clientDisconnected) {
        throw "__CLIENT_ABORTED__"
    }
    # Fallback: some providers/proxies ignore stream=true and return a single JSON response
    if ($sb.Length -eq 0 -and $rawNonSse.Length -gt 0) {
        $rawStr = $rawNonSse.ToString().Trim()
        if ($rawStr.StartsWith("{")) {
            try {
                $jsonObj = $rawStr | ConvertFrom-Json
                if ($jsonObj.error -and $jsonObj.error.message) {
                    throw [string]$jsonObj.error.message
                }
                if ($jsonObj.usage) {
                    $uParsed = Extract-UsageFromChunk $jsonObj.usage
                    if ($uParsed.has) {
                        if ($uParsed.prompt -gt 0) { $usagePrompt = $uParsed.prompt }
                        if ($uParsed.completion -gt 0) { $usageCompletion = $uParsed.completion }
                        if ($uParsed.cached -gt $usageCached) { $usageCached = $uParsed.cached }
                        $sawUsage = $true
                    }
                }
                if ($jsonObj.choices -and $jsonObj.choices.Count -gt 0 -and $jsonObj.choices[0].message -and $jsonObj.choices[0].message.content) {
                    $fallbackTxt = [string]$jsonObj.choices[0].message.content
                    [void]$sb.Append($fallbackTxt)
                    if ($OutStream -and $fallbackTxt) {
                        try { Write-SseEvent $OutStream "delta" @{ stage = $Stage; text = $fallbackTxt } } catch {}
                    }
                }
            } catch {
                if ($_.Exception.Message -and $_.Exception.Message -notmatch 'ConvertFrom-Json|无效的 JSON|Invalid JSON') {
                    throw
                }
            }
        }
    }
    $finalOut = $sb.ToString()
    $reqSw.Stop()
    $usageNote = ""
    if ($sawUsage -and $usagePrompt -gt 0) {
        $recEntry = Record-LLMUsage -Stage $Stage -Provider $Provider -Model $Model -PromptTokens $usagePrompt -CachedTokens $usageCached -CompletionTokens $usageCompletion -ElapsedSec $reqSw.Elapsed.TotalSeconds
        if ($recEntry) {
            $usageNote = " | Token: 输入=$($recEntry.prompt_tokens)(缓存=$($recEntry.cached_tokens)/命中$($recEntry.hit_rate_pct)%, 直输=$($recEntry.uncached_tokens)) 输出=$($recEntry.completion_tokens)"
        }
    }
    Write-ServerLog "INFO" "LLM 请求完成 [$Stage][$Provider/$Model] 耗时=$([Math]::Round($reqSw.Elapsed.TotalSeconds,1))s 输出=$($finalOut.Length)字 思考=$($thinkChars)字$usageNote"
    return $finalOut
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
        $OutStream = $null,
        [int]$MaxTokens = 0,
        [string]$TaskId = "",
        [int]$Attempt = 1
    )
    $msgs = @(
        @{ role = "system"; content = $System },
        @{ role = "user"; content = $User }
    )
    return Invoke-LLMChatStream -Messages $msgs -Model $Model -Temp $Temp -ApiBase $ApiBase -ApiKey $ApiKey -RequiresKey $RequiresKey -Provider $Provider -Stage $Stage -OutStream $OutStream -MaxTokens $MaxTokens -TaskId $TaskId -Attempt $Attempt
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
        [string]$Provider = "deepseek",
        [int]$MaxTokens = 0,
        [int]$MaxRetries = 2,
        [string]$TaskId = "",
        [string]$Stage = "once"
    )
    $attempt = 0
    while ($true) {
        $attempt++
        try {
            $out = Invoke-LLMStream -System $System -User $User -Model $Model -Temp $Temp -ApiBase $ApiBase -ApiKey $ApiKey -RequiresKey $RequiresKey -Provider $Provider -Stage $Stage -OutStream $null -MaxTokens $MaxTokens -TaskId $TaskId -Attempt $attempt
            if (-not [string]::IsNullOrWhiteSpace($out)) {
                if ($TaskId) {
                    Update-LiveTaskProgress -TaskId $TaskId -Status "done" -Stage "✅ 生成完成" -Chars $out.Length -Preview "" -Attempt $attempt
                }
                return $out
            }
            throw "上游模型返回空内容（可能提前断连或思维链耗尽 token 预算）"
        } catch {
            $errMsg = $_.Exception.Message
            if ($errMsg -eq "__CLIENT_ABORTED__") { throw }
            $nonRetryable = ($errMsg -match 'API Key|接口地址不能为空|HTTP 400|HTTP 401|HTTP 403|HTTP 404|HTTP 422')
            if ($nonRetryable -or $attempt -gt $MaxRetries) {
                if ($TaskId) {
                    Update-LiveTaskProgress -TaskId $TaskId -Status "error" -Stage "❌ 失败" -Attempt $attempt -ErrorMsg $errMsg
                }
                throw
            }
            $delayMs = 1500 * $attempt
            if ($TaskId) {
                Update-LiveTaskProgress -TaskId $TaskId -Status "retrying" -Stage "🔁 第 $attempt 次异常，$([Math]::Round($delayMs/1000,1))s 后自动重试..." -Attempt $attempt -ErrorMsg $errMsg
            }
            Write-ServerLog "WARN" "Invoke-LLMOnce [$Provider/$Model] 第 $attempt 次失败，${delayMs}ms 后自动重试: $errMsg"
            Start-Sleep -Milliseconds $delayMs
        }
    }
}

function Extract-TagBlock {
    param([string]$Src, [string]$Tag)
    if (-not $Src) { return "" }
    $pattern = "(?s)<<<$Tag>>>\s*(.*?)(?=\s*<<<[A-Z_]+>>>|\z)"
    if ($Src -match $pattern) { return $Matches[1].Trim() }
    return ""
}

function Get-CharacterBaseName {
    param([string]$RawName)
    if (-not $RawName) { return "" }
    $n = ([string]$RawName -replace '[\(（\[【].*?[\)）\]】]', '').Trim()
    $n = ($n -split '[/／|｜、,，\s]')[0].Trim()
    return $n
}

function Get-CharactersContextText {
    param(
        $CharacterIds = $null,
        [string]$BookId = "",
        [bool]$PreferArchived = $false,
        [bool]$IncludeAllIfUnfiltered = $false,
        [string]$SceneText = ""
    )
    $allChars = @()
    if ($BookId) {
        try {
            $loc = Resolve-BookDir -BookId $BookId -PreferArchived $PreferArchived
            $allChars = @(Read-JsonDir (Join-Path $loc.Dir "characters"))
        } catch {
            $allChars = @()
        }
    }
    if ($allChars.Count -eq 0) { return "" }

    $pickedIds = New-Object 'System.Collections.Generic.List[string]'
    $seen = New-Object 'System.Collections.Generic.HashSet[string]'
    if ($null -ne $CharacterIds) {
        foreach ($cid in @($CharacterIds)) {
            $s = [string]$cid
            if ($s -and $seen.Add($s)) { [void]$pickedIds.Add($s) }
        }
    }
    # Auto-match characters mentioned in chapter outline / scene text (e.g. 【在场人】)
    if ($SceneText -and $SceneText.Trim()) {
        foreach ($cObj in $allChars) {
            if (-not $cObj -or -not $cObj.id) { continue }
            $cid = [string]$cObj.id
            if ($seen.Contains($cid)) { continue }
            $baseName = Get-CharacterBaseName ([string]$cObj.name)
            if ($baseName -and $baseName.Length -ge 2 -and $SceneText.Contains($baseName)) {
                if ($seen.Add($cid)) { [void]$pickedIds.Add($cid) }
            }
        }
    }

    $blocks = @()
    if ($pickedIds.Count -gt 0) {
        foreach ($cid in $pickedIds) {
            $cObj = $allChars | Where-Object { $_.id -eq $cid } | Select-Object -First 1
            if ($cObj -and $cObj.content) { $blocks += [string]$cObj.content }
        }
    } elseif ($IncludeAllIfUnfiltered) {
        # Fallback only includes core/non-minor characters (capped at 15) so 300+ minor NPCs never bloat prompts!
        $coreChars = @($allChars | Where-Object { $_ -and ([string]$_.tier).ToLower() -ne "minor" })
        if ($coreChars.Count -eq 0) { $coreChars = @($allChars) }
        foreach ($cObj in ($coreChars | Select-Object -First 15)) {
            if ($cObj -and $cObj.content) { $blocks += [string]$cObj.content }
        }
    }
    return ($blocks -join "`n`n")
}

function Update-BookMetaSyncedChapter {
    param([string]$BookDir, [int]$SyncedChapNum, [string]$SyncedFilename = "")
    if (-not $BookDir) { return }
    $metaPath = Join-Path $BookDir "book.json"
    if (-not (Test-Path $metaPath)) { return }
    try {
        $mObj = (Read-TextSafe $metaPath) | ConvertFrom-Json
        $mObj | Add-Member -NotePropertyName "last_synced_chapter" -NotePropertyValue ([int]$SyncedChapNum) -Force
        if ($SyncedFilename) {
            $mObj | Add-Member -NotePropertyName "last_synced_filename" -NotePropertyValue $SyncedFilename -Force
        }
        Write-JsonFile $metaPath $mObj
    } catch {}
}

function Trim-ColdArchiveFromChapter {
    param([string]$BookDir, [int]$FromChapterNum)
    if (-not $BookDir -or $FromChapterNum -le 0) { return }
    $archPath = Join-Path $BookDir "03_历程与已回收伏笔归档.md"
    if (-not (Test-Path $archPath)) { return }
    $raw = Read-TextSafe $archPath
    $kept = @()
    foreach ($line in ($raw -split "`r?`n")) {
        $trim = $line.Trim()
        if ($trim -match '^[-*]\s*第\s*0*(\d+)\s*章') {
            $lnNum = [int]$Matches[1]
            if ($lnNum -ge $FromChapterNum) { continue }
        }
        $kept += $line
    }
    $outTxt = (($kept -join "`n").TrimEnd() + "`n")
    Write-TextSafe $archPath $outTxt
}

function Find-PreChapterTrackerSnapshot {
    param([string]$BookDir, [int]$ChapterNum)
    if (-not $BookDir -or $ChapterNum -le 0) { return $null }
    $bakDir = Join-Path $BookDir "_backups"
    if (-not (Test-Path $bakDir)) { return $null }
    $p3 = ("before_第{0:D3}章" -f $ChapterNum)
    $pRaw = ("before_第{0}章" -f $ChapterNum)
    $candidates = @(Get-ChildItem -Path $bakDir -Filter "tracker_*.md" -File -ErrorAction SilentlyContinue | Sort-Object Name -Descending)
    foreach ($f in $candidates) {
        if ($f.Name -match [regex]::Escape($p3) -or $f.Name -match ([regex]::Escape($pRaw) + '($|[^0-9])')) {
            return $f
        }
    }
    return $null
}

function Parse-TrackerSyncExtras {
    param([string]$RawText)
    $clean = Clean-MarkdownFence (Strip-ThinkTags $RawText)
    $archiveLine = ""
    $charUpdates = @()

    $mainTracker = $clean
    if ($mainTracker -match '(?s)<<<ARCHIVE_LINE>>>(.*?)(?=<<<CHAR_UPDATES>>>|\z)') {
        $archiveLine = ($Matches[1] -replace '[\r\n]+', ' ').Trim()
    }
    if ($mainTracker -match '(?s)<<<CHAR_UPDATES>>>(.*?)\z') {
        $cuRaw = $Matches[1].Trim()
        if ($cuRaw -and $cuRaw -notmatch '^(无|无变化|none|\[\])$') {
            $itemMatches = [regex]::Matches($cuRaw, '(?s)<<<CHAR_ITEM>>>(.*?)<<<END_CHAR_ITEM>>>')
            foreach ($m in $itemMatches) {
                $blk = $m.Groups[1].Value
                $act = (Extract-TagBlock $blk "ACTION").ToLower()
                $cid = Sanitize-Id (Extract-TagBlock $blk "ID")
                $cname = Extract-TagBlock $blk "NAME"
                $crole = Extract-TagBlock $blk "ROLE"
                $ctier = (Extract-TagBlock $blk "TIER").ToLower()
                $cstage = Extract-TagBlock $blk "STAGE"
                $ccontent = Extract-TagBlock $blk "CONTENT"
                if (-not $cname -and -not $cid) { continue }
                if ($act -eq "create" -and $ccontent) {
                    $tierVal = if ($ctier -eq "core") { "core" } else { "minor" }
                    $charUpdates += [ordered]@{ action = "create"; id = $cid; name = $cname; role = $(if ($crole) { $crole } else { "配角" }); tier = $tierVal; content = $ccontent }
                } elseif ($act -eq "update_stage" -and $cstage) {
                    $charUpdates += [ordered]@{ action = "update_stage"; id = $cid; name = $cname; stage = $cstage }
                }
            }
        }
    }
    # Strip trailing marker sections from the clean Markdown tracker
    $mainTracker = ($mainTracker -replace '(?s)\s*<<<ARCHIVE_LINE>>>.*\z', '').Trim()
    $mainTracker = ($mainTracker -replace '(?s)\s*<<<CHAR_UPDATES>>>.*\z', '').Trim()
    return @{
        tracker      = $mainTracker
        archive_line = $archiveLine
        char_updates = $charUpdates
    }
}

function Apply-CharacterSyncUpdates {
    param(
        [string]$BookDir,
        $Updates
    )
    $applied = @()
    if (-not $BookDir -or -not $Updates) { return $applied }
    $cDir = Join-Path $BookDir "characters"
    if (-not (Test-Path $cDir)) { New-Item -ItemType Directory -Path $cDir -Force | Out-Null }
    $existing = @(Read-JsonDir $cDir)

    foreach ($u in @($Updates)) {
        if (-not $u) { continue }
        $act = ([string]$u.action).ToLower()
        $uId = if ($u.id) { Sanitize-Id ([string]$u.id) } else { "" }
        $uName = ([string]$u.name).Trim()
        $uBase = Get-CharacterBaseName $uName

        $match = $null
        if ($uId) {
            $idCand = $existing | Where-Object { $_.id -eq $uId } | Select-Object -First 1
            if ($idCand) {
                $candBase = Get-CharacterBaseName ([string]$idCand.name)
                if (-not $uBase -or -not $candBase -or $candBase -eq $uBase) {
                    $match = $idCand
                }
            }
        }
        if (-not $match -and $uBase) {
            $match = $existing | Where-Object { (Get-CharacterBaseName ([string]$_.name)) -eq $uBase } | Select-Object -First 1
        }

        if ($act -eq "create" -and -not $match) {
            $newId = if ($uId) { $uId } else { Sanitize-Id ("char_" + [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()) }
            $newContent = ([string]$u.content).Trim()
            if (-not $newContent) { continue }
            $obj = [ordered]@{
                id           = $newId
                name         = if ($uName) { $uName } else { $newId }
                role         = if ($u.role) { ([string]$u.role).Trim() } else { "配角" }
                tier         = if ($u.tier -and ([string]$u.tier).ToLower() -eq "core") { "core" } else { "minor" }
                auto_created = $true
                content      = $newContent
            }
            Write-JsonFile (Join-Path $cDir "$newId.json") $obj
            $existing += $obj
            $applied += "新建角色卡：$($obj.name)"
        } elseif ($act -eq "update_stage" -and $match) {
            $stageTxt = (([string]$u.stage).Trim() -replace '^(?:【当前阶段状态】\s*)+', '').Trim()
            if (-not $stageTxt) { continue }
            $oldContent = [string]$match.content
            $safeStage = $stageTxt -replace '\$', '$$'
            if ($oldContent -match '(?s)【当前阶段状态】.*') {
                $newContent = ($oldContent -replace '(?s)【当前阶段状态】.*', "【当前阶段状态】`n$safeStage").Trim()
            } else {
                $newContent = ($oldContent.Trim() + "`n`n【当前阶段状态】`n$stageTxt")
            }
            $obj = [ordered]@{
                id           = [string]$match.id
                name         = [string]$match.name
                role         = [string]$match.role
                tier         = if ($match.tier -and ([string]$match.tier).ToLower() -eq "minor") { "minor" } else { "core" }
                auto_created = [bool]$match.auto_created
                content      = $newContent
            }
            Write-JsonFile (Join-Path $cDir "$($match.id).json") $obj
            $applied += "更新阶段状态：$($obj.name)"
        }
    }
    return $applied
}

function Extract-CharacterStageSection {
    param([string]$Content)
    if (-not $Content) { return "" }
    if ($Content -match '(?s)【当前阶段状态】\s*(.*)') {
        return $Matches[1].Trim()
    }
    return ""
}

function Save-CharacterStageSnapshot {
    param([string]$BookDir, [string]$TagSuffix)
    if (-not $BookDir -or -not $TagSuffix) { return }
    $cDir = Join-Path $BookDir "characters"
    if (-not (Test-Path $cDir)) { return }
    $chars = @(Read-JsonDir $cDir)
    $bakDir = Join-Path $BookDir "_backups"
    if (-not (Test-Path $bakDir)) { New-Item -ItemType Directory -Path $bakDir -Force | Out-Null }
    $snapItems = @()
    foreach ($c in $chars) {
        if (-not $c -or -not $c.id) { continue }
        $snapItems += [ordered]@{
            id           = [string]$c.id
            name         = [string]$c.name
            role         = [string]$c.role
            tier         = if ($c.tier) { [string]$c.tier } else { "core" }
            auto_created = [bool]$c.auto_created
            stage_text   = (Extract-CharacterStageSection ([string]$c.content))
            content      = [string]$c.content
        }
    }
    $snapFile = Join-Path $bakDir ("chars_" + (Get-Date -Format "yyyyMMdd_HHmmss_fff") + $TagSuffix + ".json")
    Write-JsonFile $snapFile ([ordered]@{ created_at = (Get-Date).ToString("yyyy-MM-dd HH:mm:ss"); items = $snapItems })
    $allCharBaks = @(Get-ChildItem -Path $bakDir -Filter "chars_*.json" -File -ErrorAction SilentlyContinue | Sort-Object Name -Descending)
    $chapCharBaks = @($allCharBaks | Where-Object { $_.Name -match '__before_第' })
    $otherCharBaks = @($allCharBaks | Where-Object { $_.Name -notmatch '__before_第' })
    foreach ($ob in ($chapCharBaks | Select-Object -Skip 300)) { Remove-Item $ob.FullName -Force -ErrorAction SilentlyContinue }
    foreach ($ob in ($otherCharBaks | Select-Object -Skip 12)) { Remove-Item $ob.FullName -Force -ErrorAction SilentlyContinue }
}

function Find-PreChapterCharSnapshot {
    param([string]$BookDir, [int]$ChapterNum)
    if (-not $BookDir -or $ChapterNum -le 0) { return $null }
    $bakDir = Join-Path $BookDir "_backups"
    if (-not (Test-Path $bakDir)) { return $null }
    $p3 = ("before_第{0:D3}章" -f $ChapterNum)
    $pRaw = ("before_第{0}章" -f $ChapterNum)
    $candidates = @(Get-ChildItem -Path $bakDir -Filter "chars_*.json" -File -ErrorAction SilentlyContinue | Sort-Object Name -Descending)
    foreach ($f in $candidates) {
        if ($f.Name -match [regex]::Escape($p3) -or $f.Name -match ([regex]::Escape($pRaw) + '($|[^0-9])')) {
            return $f
        }
    }
    return $null
}

function Restore-CharacterStagesFromSnapshot {
    param([string]$BookDir, $SnapFile, [string]$DiscardDir)
    $restored = 0
    $archivedAuto = 0
    if (-not $BookDir -or -not $SnapFile) { return @{ restored = 0; archived_auto = 0 } }
    $cDir = Join-Path $BookDir "characters"
    if (-not (Test-Path $cDir)) { return @{ restored = 0; archived_auto = 0 } }
    $snapObj = (Read-TextSafe $SnapFile.FullName) | ConvertFrom-Json
    $snapMap = @{}
    foreach ($it in @($snapObj.items)) {
        if ($it -and $it.id) { $snapMap[[string]$it.id] = $it }
    }
    $curChars = @(Read-JsonDir $cDir)
    foreach ($cur in $curChars) {
        if (-not $cur -or -not $cur.id) { continue }
        $cid = [string]$cur.id
        $curPath = Join-Path $cDir "$cid.json"
        if ($snapMap.ContainsKey($cid)) {
            # Restore ONLY 【当前阶段状态】 from snapshot so later manual refinements to 【恒定底座】 are preserved!
            $oldStage = [string]$snapMap[$cid].stage_text
            $curContent = [string]$cur.content
            $merged = $curContent
            if ($oldStage) {
                $safeOldStage = $oldStage -replace '\$', '$$'
                if ($curContent -match '(?s)【当前阶段状态】.*') {
                    $merged = ($curContent -replace '(?s)【当前阶段状态】.*', "【当前阶段状态】`n$safeOldStage").Trim()
                } else {
                    $merged = ($curContent.Trim() + "`n`n【当前阶段状态】`n$oldStage")
                }
            } elseif ($curContent -match '(?s)\r?\n*【当前阶段状态】.*') {
                $merged = ($curContent -replace '(?s)\r?\n*【当前阶段状态】.*', '').Trim()
            }
            if ($merged -ne $curContent) {
                $obj = [ordered]@{
                    id           = $cid
                    name         = [string]$cur.name
                    role         = [string]$cur.role
                    tier         = if ($cur.tier) { [string]$cur.tier } else { "core" }
                    auto_created = [bool]$cur.auto_created
                    content      = $merged
                }
                Write-JsonFile $curPath $obj
                $restored++
            }
        } elseif ([bool]$cur.auto_created) {
            # Auto-created minor/new NPC from discarded chapters >= targetNum -> safely move to discarded/characters/
            if (Test-Path $curPath) {
                $dCharDir = Join-Path $DiscardDir "characters"
                if (-not (Test-Path $dCharDir)) { New-Item -ItemType Directory -Path $dCharDir -Force | Out-Null }
                Move-Item -Path $curPath -Destination (Join-Path $dCharDir "$cid.json") -Force
                $archivedAuto++
            }
        }
    }
    return @{ restored = $restored; archived_auto = $archivedAuto }
}

function Format-WorldbuildTranscript {
    param($Messages)
    $lines = @()
    foreach ($m in @($Messages)) {
        if (-not $m) { continue }
        $r = [string]$m.role
        $c = ([string]$m.content).Trim()
        if (-not $c) { continue }
        if ($r -eq "user") { $lines += "【作者】`n$c" }
        elseif ($r -eq "assistant") { $lines += "【世界观架构师】`n$c" }
    }
    return ($lines -join "`n`n---`n`n")
}

function Get-AutoSessionTitle {
    param($Messages, [string]$Fallback = "新对话")
    foreach ($m in @($Messages)) {
        if ($m -and $m.role -eq "user" -and $m.content) {
            $t = ([string]$m.content -replace '[\r\n\t]+', ' ').Trim()
            if ($t.Length -gt 0) {
                return $(if ($t.Length -gt 20) { $t.Substring(0, 20) + "…" } else { $t })
            }
        }
    }
    return $Fallback
}

function Normalize-ChatMessages {
    param($Messages)
    $arr = @()
    foreach ($m in @($Messages)) {
        if ($m -and ($m.role -eq "user" -or $m.role -eq "assistant") -and $m.content) {
            $arr += [ordered]@{
                role    = [string]$m.role
                content = [string]$m.content
            }
        }
    }
    return ,$arr
}

function Get-WorldbuildStore {
    param([string]$BookId, [bool]$PreferArchived = $false)
    $loc = Resolve-BookDir -BookId $BookId -PreferArchived $PreferArchived
    $hPath = Join-Path $loc.Dir "worldbuild_chat.json"
    if (-not (Test-Path $hPath)) {
        return [ordered]@{ version = 2; active_session_id = ""; sessions = @() }
    }
    try {
        $raw = Read-TextSafe $hPath
        if ([string]::IsNullOrWhiteSpace($raw)) {
            return [ordered]@{ version = 2; active_session_id = ""; sessions = @() }
        }
        $parsed = $raw | ConvertFrom-Json
        if ($null -eq $parsed) {
            return [ordered]@{ version = 2; active_session_id = ""; sessions = @() }
        }
        # V2 multi-session format
        if ($parsed -is [PSCustomObject] -and $parsed.PSObject.Properties["sessions"]) {
            $normSessions = @()
            foreach ($s in @($parsed.sessions)) {
                if (-not $s) { continue }
                $sid = if ($s.id) { [string]$s.id } else { "s_" + [Guid]::NewGuid().ToString("N").Substring(0, 8) }
                $msgs = Normalize-ChatMessages $s.messages
                $title = if ($s.title -and ([string]$s.title).Trim()) { ([string]$s.title).Trim() } else { Get-AutoSessionTitle $msgs "未命名对话" }
                $normSessions += [ordered]@{
                    id         = $sid
                    title      = $title
                    focus      = if ($s.focus) { [string]$s.focus } else { "worldbuild" }
                    updated_at = if ($s.updated_at) { [string]$s.updated_at } else { (Get-Date).ToString("yyyy-MM-dd HH:mm:ss") }
                    messages   = $msgs
                }
            }
            $actId = if ($parsed.active_session_id) { [string]$parsed.active_session_id } else { "" }
            if ($normSessions.Count -gt 0 -and -not ($normSessions | Where-Object { $_.id -eq $actId })) {
                $actId = [string]$normSessions[0].id
            }
            return [ordered]@{ version = 2; active_session_id = $actId; sessions = $normSessions }
        }
        # Legacy flat message array -> wrap seamlessly into 1 session
        $legacyMsgs = Normalize-ChatMessages $parsed
        if ($legacyMsgs.Count -eq 0) {
            return [ordered]@{ version = 2; active_session_id = ""; sessions = @() }
        }
        $legacyTs = (Get-Item $hPath).LastWriteTime.ToString("yyyy-MM-dd HH:mm:ss")
        $legacySess = [ordered]@{
            id         = "s_legacy"
            title      = Get-AutoSessionTitle $legacyMsgs "历史世界观问答"
            focus      = "worldbuild"
            updated_at = $legacyTs
            messages   = $legacyMsgs
        }
        return [ordered]@{ version = 2; active_session_id = "s_legacy"; sessions = @($legacySess) }
    } catch {
        $bak = "$hPath.corrupt.$(Get-Date -Format 'yyyyMMdd_HHmmss').bak"
        try { Copy-Item $hPath $bak -Force -ErrorAction SilentlyContinue } catch {}
        Write-ServerLog "ERROR" "worldbuild_chat.json 解析失败 ($hPath)，已备份至 $bak : $($_.Exception.Message)"
        throw "世界观对话历史文件损坏（已自动备份至 $(Split-Path -Leaf $bak)），请检查原文件后再重试。"
    }
}

function Save-WorldbuildStore {
    param([string]$BookId, $Sessions, [string]$ActiveSessionId = "")
    $loc = Resolve-BookDir -BookId $BookId -PreferArchived $false
    if ($loc.Archived) {
        throw "当前作品已归档只读，无法保存世界观对话历史: $($loc.Id)"
    }
    $normSessions = @()
    foreach ($s in @($Sessions)) {
        if (-not $s) { continue }
        $sid = if ($s.id) { [string]$s.id } else { "s_" + [Guid]::NewGuid().ToString("N").Substring(0, 8) }
        $msgs = Normalize-ChatMessages $s.messages
        $rawTitle = if ($s.title) { ([string]$s.title).Trim() } else { "" }
        $title = if ($rawTitle -and $rawTitle -ne "新对话") { $rawTitle } else { Get-AutoSessionTitle $msgs "新对话" }
        $normSessions += [ordered]@{
            id         = $sid
            title      = $title
            focus      = if ($s.focus) { [string]$s.focus } else { "worldbuild" }
            updated_at = if ($s.updated_at) { [string]$s.updated_at } else { (Get-Date).ToString("yyyy-MM-dd HH:mm:ss") }
            messages   = $msgs
        }
    }
    $actId = $ActiveSessionId
    if ($normSessions.Count -gt 0 -and -not ($normSessions | Where-Object { $_.id -eq $actId })) {
        $actId = [string]$normSessions[0].id
    }
    $store = [ordered]@{
        version           = 2
        active_session_id = $actId
        sessions          = $normSessions
    }
    $hPath = Join-Path $loc.Dir "worldbuild_chat.json"
    Write-TextSafe $hPath (ConvertTo-Json -InputObject $store -Depth 8)
    return $store
}

function Upsert-WorldbuildSession {
    param([string]$BookId, [string]$SessionId, [string]$Title, [string]$Focus, $Messages)
    $store = Get-WorldbuildStore -BookId $BookId -PreferArchived $false
    $existing = @($store.sessions)
    $sid = if ($SessionId -and $SessionId.Trim()) { $SessionId.Trim() } elseif ($store.active_session_id) { [string]$store.active_session_id } else { "s_" + [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds() }
    $msgs = Normalize-ChatMessages $Messages
    $nowStr = (Get-Date).ToString("yyyy-MM-dd HH:mm:ss")

    $oldSess = $existing | Where-Object { $_.id -eq $sid } | Select-Object -First 1
    $candTitle = if ($Title -and $Title.Trim()) { $Title.Trim() } elseif ($oldSess -and $oldSess.title) { [string]$oldSess.title } else { "" }
    $finalTitle = if ($candTitle -and $candTitle -ne "新对话") { $candTitle } else { Get-AutoSessionTitle $msgs "新对话" }
    $finalFocus = if ($Focus) { $Focus } elseif ($oldSess -and $oldSess.focus) { [string]$oldSess.focus } else { "worldbuild" }

    $updatedSess = [ordered]@{
        id         = $sid
        title      = $finalTitle
        focus      = $finalFocus
        updated_at = $nowStr
        messages   = $msgs
    }
    $others = @($existing | Where-Object { $_.id -ne $sid })
    $newList = @($updatedSess) + $others
    [void](Save-WorldbuildStore -BookId $BookId -Sessions $newList -ActiveSessionId $sid)
    return $updatedSess
}

function Add-LocalCorsHeader {
    param($Request, $Response)
    $origin = $Request.Headers["Origin"]
    if ($origin -and $origin -match '^https?://(127\.0\.0\.1|localhost|10\.\d+\.\d+\.\d+|192\.168\.\d+\.\d+|172\.(1[6-9]|2\d|3[0-1])\.\d+\.\d+)(:\d+)?$') {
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

function Test-ServerHealthProbe {
    param([int]$TargetPort, [int]$TimeoutMs = 2500)
    try {
        $probeReq = [System.Net.HttpWebRequest]::Create("http://127.0.0.1:$TargetPort/api/health")
        $probeReq.Method = "GET"
        $probeReq.Timeout = $TimeoutMs
        $probeReq.ReadWriteTimeout = $TimeoutMs
        $probeResp = $probeReq.GetResponse()
        try {
            $sr = New-Object System.IO.StreamReader($probeResp.GetResponseStream(), [System.Text.Encoding]::UTF8)
            $raw = $sr.ReadToEnd()
            $sr.Close()
            $obj = $raw | ConvertFrom-Json
            if ($obj -and $obj.ok -eq $true -and $obj.app -eq "novel_writer") {
                return @{ Alive = $true; Pid = $obj.pid }
            }
        } finally {
            $probeResp.Close()
        }
    } catch {}
    return @{ Alive = $false; Pid = $null }
}

function Invoke-HttpRequest {
    param($ctx)
    $ErrorActionPreference = "Stop"
    $req = $ctx.Request
    $res = $ctx.Response
    $path = $req.Url.AbsolutePath
    $method = $req.HttpMethod

    try {
        do {
            $script:CurrentReqEnableThinking = $false
            if ($method -eq "OPTIONS") {
                $res.Headers.Add("Access-Control-Allow-Methods", "GET,POST,OPTIONS")
                $res.Headers.Add("Access-Control-Allow-Headers", "Content-Type")
                Send-Response $req $res 204 "text/plain" ""
                continue
            }

            if ($method -eq "GET" -and $path -eq "/api/health") {
                Send-Response $req $res 200 "application/json" (@{ ok = $true; app = "novel_writer"; pid = $PID; port = $Port } | ConvertTo-Json -Compress)
                continue
            }

            if ($method -eq "GET" -and $path -eq "/api/task_progress") {
                $q = Get-QueryMap $req
                $tid = [string]$q["task_id"]
                if ($tid -and $LiveTasks -and $LiveTasks.ContainsKey($tid)) {
                    $snap = $LiveTasks[$tid]
                    $nowMs = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
                    $outObj = [ordered]@{
                        ok          = $true
                        found       = $true
                        task_id     = $tid
                        status      = $snap.status
                        stage       = $snap.stage
                        chars       = [int]$snap.chars
                        think_chars = [int]$snap.think_chars
                        preview     = [string]$snap.preview
                        attempt     = [int]$snap.attempt
                        error       = [string]$snap.error
                        elapsed_ms  = [long]($nowMs - [long]$snap.started_ms)
                    }
                    Send-Response $req $res 200 "application/json" ($outObj | ConvertTo-Json -Compress)
                } else {
                    Send-Response $req $res 200 "application/json" '{"ok":true,"found":false}'
                }
                continue
            }

            if ($method -eq "GET" -and ($path -eq "/" -or $path -eq "/index.html")) {
                $html = Read-TextSafe $UiFile
                Send-Response $req $res 200 "text/html" $html
                continue
            }

            if ($method -eq "GET" -and $path -eq "/api/state") {
                $cfg = Resolve-ProviderConfig -Provider "openuncensored"
                $pStatus = Get-ProvidersStatus
                $anyRealKey = [bool]($pStatus.openuncensored -or $pStatus.deepseek -or $pStatus.minimax -or $pStatus.venice -or $pStatus.openrouter -or $pStatus.qwen)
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
                    usage_stats     = Get-UsageStatsSnapshot
                }
                Send-Response $req $res 200 "application/json" ($state | ConvertTo-Json -Depth 10)
                continue
            }

            if ($method -eq "GET" -and $path -eq "/api/usage_stats") {
                Send-Response $req $res 200 "application/json" (@{ ok = $true; stats = Get-UsageStatsSnapshot } | ConvertTo-Json -Depth 8)
                continue
            }

            if ($method -eq "POST" -and $path -eq "/api/usage_stats/reset") {
                Reset-UsageStats
                Send-Response $req $res 200 "application/json" (@{ ok = $true; stats = Get-UsageStatsSnapshot } | ConvertTo-Json -Depth 8)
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

                $meta = [ordered]@{
                    id         = $id
                    title      = $title
                    genre      = [string]$body.genre
                    preset_id  = [string]$body.preset_id
                    created_at = (Get-Date).ToString("yyyy-MM-dd HH:mm:ss")
                }
                Write-JsonFile (Join-Path $bDir "book.json") $meta

                $defaultBible = if ($body.bible) { [string]$body.bible } else {
                    "# 00_设定圣经（$title · 静态宪法）`n`n> 仅记录全书不变的底层规律、核心人物极简索引与客观真相；**详细外貌声纹、口癖微动作、OOC红线及配角明细一律维护在独立角色卡（按出场自动挂载）**；动态剧情、当前谁知情/不知情、年龄、伤势或位置一律交由《02_记忆与状态追踪表.md》维护。`n`n## 1. 世界观底层规则与代价`n* **题材与基调**：$($body.genre)`n* **核心压迫源 / 社会或势力格局**：`n* **核心规则 / 能力边界与代价**（什么能做到、什么绝对做不到、违背有何代价）：`n`n## 2. 核心人物极简索引（仅 2~4 名核心主角，每人 1~2 行；表演细节归角色卡）`n* **主角A**：身份定位 + 核心矛盾（详细外貌/口癖/微动作/OOC红线见角色卡）`n* **主角B**：身份定位 + 核心矛盾（详细外貌/口癖/微动作/OOC红线见角色卡）`n`n## 3. 人物行为与关系触发条件（写规律，不写固定剧本）`n* **底线与松动条件**（例：甲在未确认对方无隐瞒前绝不交底；被触及某软肋时的必然应激反应）：`n* **互动化学反应与权力/情感博弈模式**：`n`n## 4. 核心悬念的客观真相（只写客观事实，不写目前谁知情/何时曝光）`n* **真相一**：`n* **真相二**：`n`n## 5. 全书基调与叙事硬禁忌`n* **氛围与审美要求**：`n* **绝不采用的廉价套路**（如不靠降智误会推剧情、反派不工具人化）：`n* **动态覆盖声明**：角色表演细节以出场角色卡为准；知情状态、关系水位、位置、年龄、伤势与持有物以《02_记忆与状态追踪表.md》最新热态为准。`n"
                }
                $defaultOutline = if ($body.outline) { [string]$body.outline } else {
                    "# 01_全书总纲与分卷计划（$title）`n`n> 每卷统一按【舞台 / 核心冲突 / 节点序列 / 伏笔埋设与回收 / 卷末钩子】推进；一个节点可由多章组成，单章细节存放在「📋 逐章细纲」。`n`n## 全书核心主线与终局`n* **主线目标**：`n* **终局收束**：`n`n## 第一卷：卷名`n`n* **舞台**：`n* **核心冲突**：`n* **节点序列**：`n  1. **节点一**：`n  2. **节点二**：`n  3. **节点三**：`n* **伏笔埋设与回收**：`n* **卷末钩子**：`n`n## 第二卷：卷名（待细化）`n`n* **舞台**：待定。`n* **核心冲突**：`n* **节点序列**：待细化。`n* **伏笔埋设与回收**：待细化。`n* **卷末钩子**：待定。`n"
                }
                $defaultTracker = if ($body.tracker) { [string]$body.tracker } else {
                    "# 02_记忆与状态追踪表（$title · 热态滚动表）`n`n## 1. 当前进度与局面`n* **当前卷 / 进度**：第一卷 · 尚未开篇（待写第001章）`n* **当前时间**：`n* **当前主矛盾**：`n`n## 2. 活跃角色当前态`n| 角色 | 当前位置/身份 | 关系水位与心态 | 持有物/伤势/隐秘 |`n| :--- | :--- | :--- | :--- |`n| **主角A** |  |  |  |`n| **主角B** |  |  |  |`n`n## 3. 活跃伏笔账本（仅保留未回收）`n| ID | 伏笔内容 | 埋设章 | 进度 | 触发/回收条件 |`n| :--- | :--- | :--- | :--- | :--- |`n| F01 | （待埋设） | - | 待推进 |  |`n`n## 4. 上章定格与下章衔接`n* **上章收尾定格**：尚未开篇`n* **下章推进焦点**：按第001章细纲展开开篇核心冲突`n"
                }

                Write-TextSafe (Join-Path $bDir "00_设定圣经.md") $defaultBible
                Write-TextSafe (Join-Path $bDir "01_全书总纲与分卷计划.md") $defaultOutline
                Write-TextSafe (Join-Path $bDir "02_记忆与状态追踪表.md") $defaultTracker

                $coDir = Join-Path $bDir "chapters\01_第一卷\_outlines"
                New-Item -ItemType Directory -Path $coDir -Force | Out-Null
                if ($body.volume_outline -and ([string]$body.volume_outline).Trim()) {
                    $splitItems = Split-MarkdownIntoChapterOutlines -RawMd ([string]$body.volume_outline) -FallbackStartNum 1
                    if ($splitItems.Count -gt 0) {
                        foreach ($it in $splitItems) {
                            Write-TextSafe (Join-Path $coDir $it.filename) $it.content
                        }
                    } else {
                        Write-TextSafe (Join-Path $coDir "第001章_开篇破局.md") ([string]$body.volume_outline)
                    }
                } else {
                    $defaultChap1 = "# 第001章 开篇破局`n`n* **承接起点与时空**：故事开篇初始场景与时间点`n* **本章核心冲突与推进事件**（2~3个递进节点）：`n  1. `n  2. `n* **人物状态变化 / 伏笔埋设**：`n* **章末定格钩子（防抢跑边界）**：`n"
                    Write-TextSafe (Join-Path $coDir "第001章_开篇破局.md") $defaultChap1
                }

                Send-Response $req $res 200 "application/json" (@{ ok = $true; project = (Get-ProjectDetail -BookId $id) } | ConvertTo-Json -Depth 10)
                continue
            }

            if ($method -eq "POST" -and $path -eq "/api/projects/update_meta") {
                $body = Read-RequestJson $req
                $loc = Resolve-BookDir -BookId ([string]$body.book_id) -PreferArchived $false
                if ($loc.Archived) { throw "当前作品已归档只读: $($loc.Id)" }
                $id = $loc.Id
                $bDir = $loc.Dir
                $metaPath = Join-Path $bDir "book.json"
                $oldMeta = if (Test-Path $metaPath) { (Read-TextSafe $metaPath) | ConvertFrom-Json } else { @{ id = $id; title = $id; genre = ""; created_at = "" } }

                $newMeta = [ordered]@{
                    id         = $id
                    title      = if ($body.title) { [string]$body.title } else { [string]$oldMeta.title }
                    genre      = if ($null -ne $body.genre) { [string]$body.genre } else { [string]$oldMeta.genre }
                    preset_id  = if ($null -ne $body.preset_id) { [string]$body.preset_id } else { [string]$oldMeta.preset_id }
                    created_at = if ($oldMeta.created_at) { [string]$oldMeta.created_at } else { (Get-Date).ToString("yyyy-MM-dd HH:mm:ss") }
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
                $loc = Resolve-BookDir -BookId ([string]$body.book_id) -PreferArchived $false
                if ($loc.Archived) { throw "当前作品已归档只读（归档作品需先恢复才能修改）: $($loc.Id)" }
                $bDir = $loc.Dir
                $docMap = @{
                    "bible"   = "00_设定圣经.md"
                    "outline" = "01_全书总纲与分卷计划.md"
                    "tracker" = "02_记忆与状态追踪表.md"
                }
                $docKey = [string]$body.doc_type
                if (-not $docMap.ContainsKey($docKey)) { throw "无效的文档类型: $docKey" }
                $docPath = Join-Path $bDir $docMap[$docKey]
                $newDocContent = [string]$body.content
                if ($docKey -eq "tracker") {
                    $rawTag = if ($body.backup_tag) { ([string]$body.backup_tag).Trim() } else { "" }
                    $tagSuffix = ""
                    if ($rawTag) {
                        $cleanTag = Sanitize-Id $rawTag
                        if ($cleanTag.Length -gt 36) { $cleanTag = $cleanTag.Substring(0, 36) }
                        if ($cleanTag) { $tagSuffix = "__" + $cleanTag }
                    }
                    # Always snapshot character stages right BEFORE applying a chapter's updates (supports lossless rewind!)
                    if ($tagSuffix -match '^__before_第') {
                        try { Save-CharacterStageSnapshot -BookDir $bDir -TagSuffix $tagSuffix } catch {}
                    }
                    if (Test-Path $docPath) {
                        $prevDoc = Read-TextSafe $docPath
                        if ($prevDoc -and $prevDoc -ne $newDocContent) {
                            try {
                                $bakDir = Join-Path $bDir "_backups"
                                if (-not (Test-Path $bakDir)) { New-Item -ItemType Directory -Path $bakDir -Force | Out-Null }
                                $bakFile = Join-Path $bakDir ("tracker_" + (Get-Date -Format "yyyyMMdd_HHmmss_fff") + $tagSuffix + ".md")
                                Write-TextSafe $bakFile $prevDoc
                                # Preserve per-chapter snapshots (__before_第...) long-term (up to 300); only prune untagged manual saves beyond 12!
                                $allBaks = @(Get-ChildItem -Path $bakDir -Filter "tracker_*.md" -File -ErrorAction SilentlyContinue | Sort-Object Name -Descending)
                                $chapBaks = @($allBaks | Where-Object { $_.Name -match '__before_第' })
                                $otherBaks = @($allBaks | Where-Object { $_.Name -notmatch '__before_第' })
                                foreach ($ob in ($chapBaks | Select-Object -Skip 300)) { Remove-Item $ob.FullName -Force -ErrorAction SilentlyContinue }
                                foreach ($ob in ($otherBaks | Select-Object -Skip 12)) { Remove-Item $ob.FullName -Force -ErrorAction SilentlyContinue }
                            } catch {}
                        }
                    }
                }
                Write-TextSafe $docPath $newDocContent
                $charApplied = @()
                if ($docKey -eq "tracker") {
                    $syncedNum = if ($body.synced_chapter_num -and [int]$body.synced_chapter_num -gt 0) { [int]$body.synced_chapter_num } else { 0 }
                    if ($syncedNum -le 0 -and $body.backup_tag) {
                        $syncedNum = Get-ChapterNumberFromText ([string]$body.backup_tag)
                    }
                    if ($syncedNum -gt 0) {
                        Update-BookMetaSyncedChapter -BookDir $bDir -SyncedChapNum $syncedNum -SyncedFilename ([string]$body.backup_tag)
                    }
                    $archLine = if ($body.archive_line) { ([string]$body.archive_line).Trim() } else { "" }
                    if ($archLine) {
                        try {
                            $archPath = Join-Path $bDir "03_历程与已回收伏笔归档.md"
                            $archOld = if (Test-Path $archPath) { Read-TextSafe $archPath } else { "# 03_历程与已回收伏笔归档（冷日志，日常写作不挂载）`n`n" }
                            if (-not $archOld.EndsWith("`n")) { $archOld += "`n" }
                            Write-TextSafe $archPath ($archOld + "- " + $archLine + "`n")
                        } catch {}
                    }
                    if ($body.char_updates) {
                        try { $charApplied = @(Apply-CharacterSyncUpdates -BookDir $bDir -Updates $body.char_updates) } catch {}
                    }
                }
                Send-Response $req $res 200 "application/json" (@{ ok = $true; char_updates_applied = $charApplied } | ConvertTo-Json -Depth 4)
                continue
            }

            # Rebuild hot memory tracker & cold archive from a specified chapter onward (handles rewritten old chapters, gap fills, or missed syncs)
            if ($method -eq "POST" -and $path -eq "/api/projects/rebuild_memory_from") {
                $body = Read-RequestJson $req
                $llm = Resolve-LLMRequest $body
                $provider = $llm.Provider; $cfg = $llm.Cfg; $model = $llm.Model
                $bookId = [string]$body.book_id
                if (-not $bookId) { throw "缺少 book_id 参数" }
                $loc = Resolve-BookDir -BookId $bookId -PreferArchived $false
                if ($loc.Archived) { throw "归档作品只读，请先恢复连载: $($loc.Id)" }
                $bDir = $loc.Dir
                $detail = Get-ProjectDetail -BookId $bookId
                $vInfo = Get-VolumeOutlineText -Detail $detail -VolumeName ([string]$body.volume)
                if (-not $vInfo.Volume) { throw "未找到有效分卷" }
                $volName = $vInfo.Name
                $fromNum = if ($body.from_chapter_num -and [int]$body.from_chapter_num -gt 0) { [int]$body.from_chapter_num } else { 1 }

                $targetChaps = @($vInfo.Volume.chapters | Where-Object { $_.chapter_num -ge $fromNum } | Sort-Object chapter_num)
                if ($targetChaps.Count -eq 0) { throw "在分卷【$volName】中未找到第 $fromNum 章及之后的已存正文。" }

                # Locate clean pre-chapter snapshot for $fromNum (if available)
                $snapFile = Find-PreChapterTrackerSnapshot -BookDir $bDir -ChapterNum $fromNum
                $runningTracker = if ($snapFile) { Read-TextSafe $snapFile.FullName } else { "" }
                $usedSnapName = if ($snapFile) { $snapFile.Name } else { "无对应快照（从设定圣经+选定章起重建）" }

                # Backup current tracker before overwriting
                $curTrackerPath = Join-Path $bDir "02_记忆与状态追踪表.md"
                if (Test-Path $curTrackerPath) {
                    $bakDir = Join-Path $bDir "_backups"
                    if (-not (Test-Path $bakDir)) { New-Item -ItemType Directory -Path $bakDir -Force | Out-Null }
                    Write-TextSafe (Join-Path $bakDir ("tracker_" + (Get-Date -Format "yyyyMMdd_HHmmss_fff") + "__before_rebuild.md")) (Read-TextSafe $curTrackerPath)
                }

                # Replay chapters in chunks of up to 6 chapters (fast & lossless on DeepSeek 1M ctx)
                $batchSize = 6
                $allArchiveLines = @()
                $allImpacts = @()
                $rebuildCharApplied = @()
                $charTplRebuild = Get-BookCharacterTemplate -BookDir $bDir
                $orderedRebuildChars = @(
                    @($detail.characters | Where-Object { $_ -and $_.id -and ([string]$_.tier).ToLower() -ne "minor" }) +
                    @($detail.characters | Where-Object { $_ -and $_.id -and ([string]$_.tier).ToLower() -eq "minor" })
                ) | Select-Object -First 40
                $rebuildCharsSummary = @()
                foreach ($rc in $orderedRebuildChars) {
                    $rTier = if (([string]$rc.tier).ToLower() -eq "minor") { "minor" } else { "core" }
                    $rStage = Extract-CharacterStageSection ([string]$rc.content)
                    if ($rStage) {
                        $indentedStage = (($rStage -split "`r?`n") | ForEach-Object { "  $_" }) -join "`n"
                        $rebuildCharsSummary += "- id=$($rc.id) | name=$($rc.name) | role=$($rc.role) | tier=$rTier`n  现有【当前阶段状态】：`n$indentedStage"
                    } else {
                        $rebuildCharsSummary += "- id=$($rc.id) | name=$($rc.name) | role=$($rc.role) | tier=$rTier`n  现有【当前阶段状态】：（暂无）"
                    }
                }
                $rebuildCharsList = $rebuildCharsSummary -join "`n"
                $totalCount = $targetChaps.Count
                for ($offset = 0; $offset -lt $totalCount; $offset += $batchSize) {
                    $endIdx = [Math]::Min($offset + $batchSize - 1, $totalCount - 1)
                    $chunk = @($targetChaps[$offset..$endIdx])
                    $isLastChunk = ($endIdx -eq ($totalCount - 1))
                    $lastInChunk = $chunk[$chunk.Count - 1]
                    $coNext = $null
                    if ($isLastChunk) {
                        $coCtx = Get-ActiveChapterOutlineContext -Detail $detail -VolumeName $volName -ChapterNum ([int]$lastInChunk.chapter_num)
                        $coNext = $coCtx.Next
                    }

                    $chapBlocks = @()
                    foreach ($ch in $chunk) {
                        $cPath = Join-Path $bDir ("chapters\" + $ch.rel_path)
                        $cTxt = Read-TextSafe $cPath
                        $chapBlocks += "=== 正文：$($ch.filename) ===`n$cTxt"
                    }

                    $charRebuildSpec = if ($isLastChunk) {
                        "`n<<<CHAR_UPDATES>>>`n（对照最新正文与下方已有角色卡的现有【当前阶段状态】，若角色发生阶段跃迁、身份/关系水位变化、外形/成长/标志饰物变化、不可逆身体状态/印记变化或核心诉求转向需要校准，或出现了有戏份的新配角，按如下格式输出；无变化写『无』。执行 update_stage 时必须严格保留原【当前阶段状态】与本书模板的全部子字段结构：只更新发生变化的字段，未变化字段如身高/三围/已有印记等必须原样继承，严禁漏删旧字段或合并成散文：）`n<<<CHAR_ITEM>>>`n<<<ACTION>>>update_stage 或 create`n<<<ID>>>已有id或新英文id`n<<<NAME>>>角色名`n<<<ROLE>>>定位(create必填)`n<<<TIER>>>core或minor`n<<<STAGE>>>更新后的完整【当前阶段状态】字段内容(update_stage必填，保留全部字段、原样继承未变项、覆盖变化项，无需重复写『【当前阶段状态】』标题)`n<<<CONTENT>>>按本书角色卡模板填写(create必填)`n<<<END_CHAR_ITEM>>>`n`n=== 本书角色卡模板 ===`n$charTplRebuild"
                    } else { "" }

                    $sys = "你是小说连载记忆重建与连续性核查管理员。作者可能刚重写了其中某章、补写了漏章或需要补同步记忆。请基于【起始干净追踪表】与下方按时间顺序排列的【最新磁盘正文】，顺序重算出一份紧凑准确的【热态记忆追踪表】（800~1800字防膨胀）。`n" +
                           "输出格式（严禁代码块或多余寒暄）：`n" +
                           "先输出完整 Markdown 四节热态追踪表：`n" +
                           "- ## 1. 当前进度与局面（≤150字，覆盖更新到本批最新章）`n" +
                           "- ## 2. 活跃角色当前态（表：角色 | 当前位置/身份 | 关系水位与心态 | 持有物/伤势/隐秘）`n" +
                           "- ## 3. 活跃伏笔账本（表：ID | 伏笔内容 | 埋设章 | 进度 | 触发/回收条件；已回收直接删除）`n" +
                           "- ## 4. 上章定格与下章衔接（上章收尾定格 / 下章推进焦点）`n" +
                           "然后在末尾附标记：`n" +
                           "<<<ARCHIVE_LINES>>>`n（每章一行冷归档摘要，格式：第XXX章《标题》：关键进展；已回收伏笔：Fxx）`n" +
                           "<<<IMPACT_REPORT>>>`n（若这批章节之间出现前后矛盾/因重写前章导致后续章节吃书，逐条简明列出；若连贯无冲突则写『无冲突』）$charRebuildSpec"

                    $usrParts = @()
                    if ($detail.bible) { $usrParts += "=== 设定圣经 ===`n$($detail.bible)" }
                    if ($isLastChunk -and $rebuildCharsList) { $usrParts += "=== 已有角色卡与现有【当前阶段状态】（增量更新基准） ===`n$rebuildCharsList" }
                    if ($runningTracker.Trim()) { $usrParts += "=== 起始干净记忆追踪表 ===`n$runningTracker" }
                    if ($coNext) { $usrParts += "=== 下一章待写细纲《$($coNext.title)》（供第4节下章衔接参考） ===`n$($coNext.content)" }
                    $usrParts += ($chapBlocks -join "`n`n")

                    $rawRebuild = Invoke-LLMOnce -System $sys -User ($usrParts -join "`n`n") -Model $model -Temp 0.2 -ApiBase $cfg.ApiBase -ApiKey $cfg.ApiKey -RequiresKey $cfg.RequiresKey -Provider $provider -MaxTokens 6144 -TaskId ([string]$body.task_id) -Stage "sync"
                    $cleanOut = Clean-MarkdownFence (Strip-ThinkTags $rawRebuild)

                    $archChunk = ""
                    $impChunk = ""
                    if ($cleanOut -match '(?s)<<<ARCHIVE_LINES>>>(.*?)(?=<<<IMPACT_REPORT>>>|<<<CHAR_UPDATES>>>|\z)') {
                        $archChunk = $Matches[1].Trim()
                    }
                    if ($cleanOut -match '(?s)<<<IMPACT_REPORT>>>(.*?)(?=<<<CHAR_UPDATES>>>|\z)') {
                        $impChunk = $Matches[1].Trim()
                    }
                    if ($isLastChunk -and $cleanOut -match '(?s)<<<CHAR_UPDATES>>>(.*?)\z') {
                        $parsedCu = Parse-TrackerSyncExtras ("placeholder`n<<<CHAR_UPDATES>>>`n" + $Matches[1])
                        if ($parsedCu.char_updates -and $parsedCu.char_updates.Count -gt 0) {
                            try { $rebuildCharApplied = @(Apply-CharacterSyncUpdates -BookDir $bDir -Updates $parsedCu.char_updates) } catch {}
                        }
                    }
                    $runningTracker = (($cleanOut -replace '(?s)\s*<<<ARCHIVE_LINES>>>.*\z', '') -replace '(?s)\s*<<<IMPACT_REPORT>>>.*\z', '' -replace '(?s)\s*<<<CHAR_UPDATES>>>.*\z', '').Trim()

                    if ($archChunk) {
                        foreach ($al in ($archChunk -split "`r?`n")) {
                            $t = ($al -replace '^[-*]\s*', '').Trim()
                            if ($t) { $allArchiveLines += $t }
                        }
                    }
                    if ($impChunk -and $impChunk -notmatch '^(无|无冲突|无问题|暂无)$') {
                        $allImpacts += $impChunk
                    }
                }

                if (-not $runningTracker -or $runningTracker.Length -lt 100) {
                    throw "重算记忆表返回内容异常过短，已保留原追踪表未覆盖。"
                }
                Write-TextSafe $curTrackerPath ($runningTracker + "`n")

                # Replace cold archive lines >= fromNum cleanly
                Trim-ColdArchiveFromChapter -BookDir $bDir -FromChapterNum $fromNum
                if ($allArchiveLines.Count -gt 0) {
                    $archPath = Join-Path $bDir "03_历程与已回收伏笔归档.md"
                    $archBase = if (Test-Path $archPath) { Read-TextSafe $archPath } else { "# 03_历程与已回收伏笔归档（冷日志，日常写作不挂载）`n`n" }
                    if (-not $archBase.EndsWith("`n")) { $archBase += "`n" }
                    $addLines = ($allArchiveLines | ForEach-Object { "- $_" }) -join "`n"
                    Write-TextSafe $archPath ($archBase + $addLines + "`n")
                }

                $finalChap = $targetChaps[$targetChaps.Count - 1]
                Update-BookMetaSyncedChapter -BookDir $bDir -SyncedChapNum ([int]$finalChap.chapter_num) -SyncedFilename $finalChap.filename

                Send-Response $req $res 200 "application/json" (@{
                    ok                   = $true
                    from_chapter         = $fromNum
                    synced_to            = [int]$finalChap.chapter_num
                    replayed_count       = $targetChaps.Count
                    used_snapshot        = $usedSnapName
                    tracker              = $runningTracker
                    impact_report        = if ($allImpacts.Count -gt 0) { ($allImpacts -join "`n`n") } else { "无冲突" }
                    char_updates_applied = $rebuildCharApplied
                } | ConvertTo-Json -Depth 5)
                continue
            }

            # Rewind timeline cleanly to BEFORE a specified chapter: archive discarded chapters safely, restore snapshot, trim cold archive
            if ($method -eq "POST" -and $path -eq "/api/projects/rewind_before_chapter") {
                $body = Read-RequestJson $req
                $bookId = [string]$body.book_id
                if (-not $bookId) { throw "缺少 book_id 参数" }
                $loc = Resolve-BookDir -BookId $bookId -PreferArchived $false
                if ($loc.Archived) { throw "归档作品只读，请先恢复连载: $($loc.Id)" }
                $bDir = $loc.Dir
                $detail = Get-ProjectDetail -BookId $bookId
                $vInfo = Get-VolumeOutlineText -Detail $detail -VolumeName ([string]$body.volume)
                if (-not $vInfo.Volume) { throw "未找到有效分卷" }
                $volName = $vInfo.Name
                $targetNum = [int]$body.chapter_num
                if ($targetNum -le 0) { throw "请提供有效的目标章号" }

                $snapFile = Find-PreChapterTrackerSnapshot -BookDir $bDir -ChapterNum $targetNum
                if (-not $snapFile -and $targetNum -gt 1) {
                    throw "未找到第 $targetNum 章落地前的记忆快照（可能是早期版本写的章节）。你可以先手动移走不需要的章节，再用「从第 1 章重算记忆」安全重建。"
                }

                $bakDir = Join-Path $bDir "_backups"
                if (-not (Test-Path $bakDir)) { New-Item -ItemType Directory -Path $bakDir -Force | Out-Null }
                $curTrackerPath = Join-Path $bDir "02_记忆与状态追踪表.md"
                if (Test-Path $curTrackerPath) {
                    Write-TextSafe (Join-Path $bakDir ("tracker_" + (Get-Date -Format "yyyyMMdd_HHmmss_fff") + "__before_rewind.md")) (Read-TextSafe $curTrackerPath)
                }

                # Move discarded chapters (>= targetNum) to _backups/discarded_<ts>/ (never permanently delete!)
                $discardDir = Join-Path $bakDir ("discarded_" + (Get-Date -Format "yyyyMMdd_HHmmss"))
                $movedFiles = @()
                foreach ($ch in @($vInfo.Volume.chapters | Where-Object { $_.chapter_num -ge $targetNum } | Sort-Object chapter_num)) {
                    $srcP = Join-Path $bDir ("chapters\" + $ch.rel_path)
                    if (Test-Path $srcP) {
                        if (-not (Test-Path $discardDir)) { New-Item -ItemType Directory -Path $discardDir -Force | Out-Null }
                        Move-Item -Path $srcP -Destination (Join-Path $discardDir $ch.filename) -Force
                        $movedFiles += $ch.filename
                    }
                }

                $restoredName = ""
                if ($snapFile) {
                    $snapTxt = Read-TextSafe $snapFile.FullName
                    Write-TextSafe $curTrackerPath $snapTxt
                    $restoredName = $snapFile.Name
                }
                # Lossless character stage rollback: backup current chars, restore only 【当前阶段状态】 (preserving manual 【恒定底座】 edits), archive auto-created post-rewind NPCs
                Save-CharacterStageSnapshot -BookDir $bDir -TagSuffix "__before_rewind"
                $charSnap = Find-PreChapterCharSnapshot -BookDir $bDir -ChapterNum $targetNum
                $charRollbackRes = @{ restored = 0; archived_auto = 0 }
                if ($charSnap) {
                    $charRollbackRes = Restore-CharacterStagesFromSnapshot -BookDir $bDir -SnapFile $charSnap -DiscardDir $discardDir
                }
                Trim-ColdArchiveFromChapter -BookDir $bDir -FromChapterNum $targetNum
                $newSynced = [Math]::Max(0, $targetNum - 1)
                Update-BookMetaSyncedChapter -BookDir $bDir -SyncedChapNum $newSynced

                Send-Response $req $res 200 "application/json" (@{
                    ok                   = $true
                    volume               = $volName
                    rewound_before       = $targetNum
                    new_synced_chapter   = $newSynced
                    moved_files          = $movedFiles
                    discard_dir          = if ($movedFiles.Count -gt 0 -or $charRollbackRes.archived_auto -gt 0) { "_backups/" + (Split-Path $discardDir -Leaf) } else { "" }
                    restored_snapshot    = $restoredName
                    chars_restored_count = [int]$charRollbackRes.restored
                    chars_archived_count = [int]$charRollbackRes.archived_auto
                } | ConvertTo-Json -Depth 5)
                continue
            }

            if ($method -eq "GET" -and $path -eq "/api/projects/tracker_backups") {
                $q = Get-QueryMap $req
                $bookId = [string]$q["book_id"]
                if (-not $bookId) { throw "缺少 book_id 参数" }
                $loc = Resolve-BookDir -BookId $bookId -PreferArchived $false
                $bakDir = Join-Path $loc.Dir "_backups"
                $items = @()
                if (Test-Path $bakDir) {
                    $files = @(Get-ChildItem -Path $bakDir -Filter "tracker_*.md" -File -ErrorAction SilentlyContinue | Sort-Object Name -Descending)
                    foreach ($f in $files) {
                        $txt = Read-TextSafe $f.FullName
                        $dispTime = $f.LastWriteTime.ToString("yyyy-MM-dd HH:mm:ss")
                        $tagLabel = ""
                        if ($f.BaseName -match '^tracker_(\d{4})(\d{2})(\d{2})_(\d{2})(\d{2})(\d{2})_\d{3}(?:__(.+))?$') {
                            $dispTime = "$($Matches[1])-$($Matches[2])-$($Matches[3]) $($Matches[4]):$($Matches[5]):$($Matches[6])"
                            if ($Matches[7]) { $tagLabel = [string]$Matches[7] }
                        }
                        $items += [ordered]@{
                            filename   = $f.Name
                            created_at = $dispTime
                            tag        = $tagLabel
                            chars      = $txt.Length
                        }
                    }
                }
                Send-Response $req $res 200 "application/json" (@{ ok = $true; backups = $items } | ConvertTo-Json -Depth 5)
                continue
            }

            if ($method -eq "POST" -and $path -eq "/api/projects/read_tracker_backup") {
                $body = Read-RequestJson $req
                $loc = Resolve-BookDir -BookId ([string]$body.book_id) -PreferArchived $false
                $fn = ([string]$body.filename).Trim()
                if (-not $fn -or -not (Test-SafeLeafSegment $fn) -or $fn -notmatch '^tracker_[A-Za-z0-9_\-\u4e00-\u9fa5]+\.md$') {
                    throw "无效的记忆备份文件名: $fn"
                }
                $bakPath = Join-Path $loc.Dir ("_backups\" + $fn)
                if (-not (Test-Path $bakPath -PathType Leaf)) { throw "未找到该记忆快照文件: $fn" }
                $bakTxt = Read-TextSafe $bakPath
                $curTxt = Read-TextSafe (Join-Path $loc.Dir "02_记忆与状态追踪表.md")
                Send-Response $req $res 200 "application/json" (@{
                    ok              = $true
                    filename        = $fn
                    backup_content  = $bakTxt
                    current_tracker = $curTxt
                } | ConvertTo-Json -Depth 4)
                continue
            }

            if ($method -eq "POST" -and $path -eq "/api/projects/migrate_legacy_characters") {
                $body = Read-RequestJson $req
                $loc = Resolve-BookDir -BookId ([string]$body.book_id) -PreferArchived $false
                if ($loc.Archived) { throw "当前作品已归档只读，请先恢复连载后再合并旧角色卡: $($loc.Id)" }
                $cDir = Join-Path $loc.Dir "characters"
                $legacyChars = @(Read-JsonDir $cDir)
                if ($legacyChars.Count -eq 0) {
                    Send-Response $req $res 200 "application/json" (@{ ok = $true; count = 0 } | ConvertTo-Json)
                    continue
                }
                $oldBible = Read-TextSafe (Join-Path $loc.Dir "00_设定圣经.md")
                $charBlocks = @()
                foreach ($c in $legacyChars) {
                    $cName = if ($c.name) { [string]$c.name } else { [string]$c.id }
                    $cRole = if ($c.role) { "（$($c.role)）" } else { "" }
                    $cBody = ([string]$c.content).Trim()
                    $charBlocks += "### $cName$cRole`n$cBody"
                }
                $mergedBible = ($oldBible.TrimEnd() + "`n`n## 附：历史角色卡归档锚点（建议剔除动态年龄/临时位置，仅保留恒定人设与声纹）`n`n" + ($charBlocks -join "`n`n")).Trim() + "`n"
                Write-TextSafe (Join-Path $loc.Dir "00_设定圣经.md") $mergedBible

                $bakCharDir = Join-Path $loc.Dir ("_backups\legacy_characters_" + (Get-Date -Format "yyyyMMdd_HHmmss"))
                New-Item -ItemType Directory -Path $bakCharDir -Force | Out-Null
                Get-ChildItem -Path $cDir -Filter "*.json" -ErrorAction SilentlyContinue | ForEach-Object {
                    Move-Item -Path $_.FullName -Destination (Join-Path $bakCharDir $_.Name) -Force
                }
                Send-Response $req $res 200 "application/json" (@{ ok = $true; count = $legacyChars.Count; bible = $mergedBible } | ConvertTo-Json -Depth 4)
                continue
            }

            if ($method -eq "POST" -and $path -eq "/api/projects/add_volume") {
                $body = Read-RequestJson $req
                $loc = Resolve-BookDir -BookId ([string]$body.book_id) -PreferArchived $false
                if ($loc.Archived) { throw "当前作品已归档只读: $($loc.Id)" }
                $detailBefore = Get-ProjectDetail -BookId $loc.Id
                $maxNum = [int]$detailBefore.chapter_count
                foreach ($v in @($detailBefore.volumes)) {
                    foreach ($c in @($v.chapters)) { if ($c.chapter_num -gt $maxNum) { $maxNum = [int]$c.chapter_num } }
                    foreach ($co in @($v.chapter_outlines)) { if ($co.chapter_num -gt $maxNum) { $maxNum = [int]$co.chapter_num } }
                }
                $nextStartNum = $maxNum + 1
                $volResolved = Resolve-SafeVolumeDir -BookDir $loc.Dir -Volume ([string]$body.volume_name) -CreateIfMissing $true
                $vName = $volResolved.Name
                $coDir = Join-Path $volResolved.Dir "_outlines"
                if (-not (Test-Path $coDir)) { New-Item -ItemType Directory -Path $coDir -Force | Out-Null }
                $existingCos = @(Get-ChildItem -Path $coDir -Filter "*.md" -File -ErrorAction SilentlyContinue)
                if ($existingCos.Count -eq 0) {
                    $firstFn = ("第{0:D3}章_本卷开篇.md" -f $nextStartNum)
                    $firstDisp = ("第{0:D3}章 本卷开篇" -f $nextStartNum)
                    $coTpl = "# $firstDisp`n`n* **承接起点与时空**：顺接上一卷结尾状态开启《$vName》新舞台`n* **本章核心冲突与推进事件**：`n  1. `n  2. `n* **人物状态变化 / 伏笔埋设**：`n* **章末定格钩子（防抢跑边界）**：`n"
                    Write-TextSafe (Join-Path $coDir $firstFn) $coTpl
                }
                Send-Response $req $res 200 "application/json" (@{ ok = $true; volume = $vName } | ConvertTo-Json)
                continue
            }

            if ($method -eq "POST" -and $path -eq "/api/projects/save_chapter_outline") {
                $body = Read-RequestJson $req
                $loc = Resolve-BookDir -BookId ([string]$body.book_id) -PreferArchived $false
                if ($loc.Archived) { throw "当前作品已归档只读: $($loc.Id)" }
                $volResolved = Resolve-SafeVolumeDir -BookDir $loc.Dir -Volume ([string]$body.volume) -CreateIfMissing $true
                $coDir = Join-Path $volResolved.Dir "_outlines"
                if (-not (Test-Path $coDir)) { New-Item -ItemType Directory -Path $coDir -Force | Out-Null }

                $rawFn = ([string]$body.filename).Trim()
                if (-not $rawFn) { throw "章纲名称不能为空" }
                $cNum = if ($body.chapter_num -and [int]$body.chapter_num -gt 0) { [int]$body.chapter_num } else { Get-ChapterNumberFromText $rawFn }
                $fnClean = ""
                if ((Test-SafeLeafSegment $rawFn) -and $rawFn.EndsWith(".md") -and (Test-Path (Join-Path $coDir $rawFn) -PathType Leaf)) {
                    $fnClean = $rawFn
                } elseif ($cNum -gt 0) {
                    $fnClean = Format-ChapterOutlineFilename -ChapNum $cNum -RawTitle $rawFn
                } else {
                    $baseClean = Sanitize-Id ($rawFn -replace '\.md$', '')
                    $fnClean = "$baseClean.md"
                }

                $targetPath = Join-Path $coDir $fnClean
                Write-TextSafe $targetPath ([string]$body.content)

                $oldFn = if ($body.old_filename) { ([string]$body.old_filename).Trim() } else { "" }
                if ($oldFn -and $oldFn -ne $fnClean -and (Test-SafeLeafSegment $oldFn)) {
                    $oldPath = Join-Path $coDir $oldFn
                    if (Test-Path $oldPath -PathType Leaf) { Remove-Item $oldPath -Force -ErrorAction SilentlyContinue }
                }

                Send-Response $req $res 200 "application/json" (@{
                    ok          = $true
                    volume      = $volResolved.Name
                    filename    = $fnClean
                    title       = ($fnClean -replace '\.md$', '')
                    chapter_num = (Get-ChapterNumberFromText $fnClean)
                } | ConvertTo-Json)
                continue
            }

            if ($method -eq "POST" -and $path -eq "/api/projects/delete_chapter_outline") {
                $body = Read-RequestJson $req
                $loc = Resolve-BookDir -BookId ([string]$body.book_id) -PreferArchived $false
                if ($loc.Archived) { throw "当前作品已归档只读: $($loc.Id)" }
                $volResolved = Resolve-SafeVolumeDir -BookDir $loc.Dir -Volume ([string]$body.volume) -CreateIfMissing $false
                $fn = ([string]$body.filename).Trim()
                if (-not $fn -or -not (Test-SafeLeafSegment $fn)) { throw "无效的章纲文件名: $fn" }
                $targetPath = Join-Path $volResolved.Dir ("_outlines\" + $fn)
                if (Test-Path $targetPath -PathType Leaf) { Remove-Item $targetPath -Force }
                Send-Response $req $res 200 "application/json" (@{ ok = $true } | ConvertTo-Json)
                continue
            }

            # Save or reset per-book custom Chapter Outline Template (_outline_template.md)
            if ($method -eq "POST" -and $path -eq "/api/projects/save_outline_template") {
                $body = Read-RequestJson $req
                $loc = Resolve-BookDir -BookId ([string]$body.book_id) -PreferArchived $false
                if ($loc.Archived) { throw "当前作品已归档只读: $($loc.Id)" }
                $tplPath = Join-Path $loc.Dir "_outline_template.md"
                $rawTpl = if ($null -ne $body.content) { ([string]$body.content).Trim() } else { "" }
                if (-not $rawTpl) {
                    if (Test-Path $tplPath -PathType Leaf) { Remove-Item $tplPath -Force -ErrorAction SilentlyContinue }
                    Send-Response $req $res 200 "application/json" (@{
                        ok               = $true
                        has_custom       = $false
                        outline_template = (Get-DefaultChapterOutlineTemplate)
                    } | ConvertTo-Json -Depth 4)
                    continue
                }
                Write-TextSafe $tplPath ($rawTpl + "`n")
                Send-Response $req $res 200 "application/json" (@{
                    ok               = $true
                    has_custom       = $true
                    outline_template = ($rawTpl + "`n")
                } | ConvertTo-Json -Depth 4)
                continue
            }

            # AI auto-extract reusable Chapter Outline Template from user-provided sample chapter outline(s)
            if ($method -eq "POST" -and $path -eq "/api/projects/extract_outline_template") {
                $body = Read-RequestJson $req
                $llm = Resolve-LLMRequest $body
                $sampleContent = if ($body.sample_content) { ([string]$body.sample_content).Trim() } else { "" }
                if (-not $sampleContent) { throw "请先粘贴或提供一段范例章纲内容，AI 才能为你自动提取章纲模板！" }

                $sys = "你是专业的小说写作工作流与提示词架构师。作者会提供一篇（或多篇）他们最满意的【章纲范例】，请你精准分析其结构骨架、栏目标签、描写颗粒度与排版习惯，反推提炼出一份【可直接复用的通用章纲模板】！`n【提取模板铁律】`n1. 100% 忠实保留原范例的全部栏目标签与顺序（例如原范例用了『【场景】』『【在场人】』『【动作序列】』『【动作→心理（白话）】』『【官能动作（排死）】』『【收尾钩】』『【伏笔】』等标签，必须原字保留这些标签，严禁擅自改名、合并或缩减成笼统的四段式！）；`n2. 完整保留原范例的排版形式与颗粒度（例如逐拍换行/编号列表、`动作 → 白话心理` 箭头映射、`动作1→动作2→...` 动作链、尺度/场景硬边界声明等）；`n3. 剥离范例中的具体人名与一次性情节，替换为清晰可执行的『[填写要求：...]』占位说明，让后续 AI 套用该模板生成任何新章细纲时都能精确复刻范例的节奏、口吻与密度；`n4. 若原范例缺少承接上章的锚点，可在最顶部轻轻补充一行可选的『【承接】...』，其余严格以范例为准；`n5. 首行统一用 `# 第XXX章 · 章节名`（或贴合范例的标题样式），只输出纯模板 Markdown 正文，严禁包裹代码块围栏或附加任何解释说明。"
                $usr = "=== 作者提供的范例章纲内容 ===`n$sampleContent"
                $rawTpl = Invoke-LLMOnce -System $sys -User $usr -Model $llm.Model -Temp 0.25 -ApiBase $llm.Cfg.ApiBase -ApiKey $llm.Cfg.ApiKey -RequiresKey $llm.Cfg.RequiresKey -Provider $llm.Provider -MaxTokens 4096 -TaskId ([string]$body.task_id)
                $cleanTpl = (Clean-MarkdownFence (Strip-ThinkTags $rawTpl)).Trim() + "`n"

                $didSave = $false
                if ([bool]$body.auto_save -and $body.book_id) {
                    $loc = Resolve-BookDir -BookId ([string]$body.book_id) -PreferArchived $false
                    if (-not $loc.Archived) {
                        Write-TextSafe (Join-Path $loc.Dir "_outline_template.md") $cleanTpl
                        $didSave = $true
                    }
                }
                Send-Response $req $res 200 "application/json" (@{
                    ok       = $true
                    template = $cleanTpl
                    saved    = $didSave
                } | ConvertTo-Json -Depth 4)
                continue
            }

            # Save or reset per-book custom Character Card Template (_character_template.md)
            if ($method -eq "POST" -and $path -eq "/api/projects/save_character_template") {
                $body = Read-RequestJson $req
                $loc = Resolve-BookDir -BookId ([string]$body.book_id) -PreferArchived $false
                if ($loc.Archived) { throw "当前作品已归档只读: $($loc.Id)" }
                $tplPath = Join-Path $loc.Dir "_character_template.md"
                $rawTpl = if ($null -ne $body.content) { ([string]$body.content).Trim() } else { "" }
                if (-not $rawTpl) {
                    if (Test-Path $tplPath -PathType Leaf) { Remove-Item $tplPath -Force -ErrorAction SilentlyContinue }
                    Send-Response $req $res 200 "application/json" (@{
                        ok                 = $true
                        has_custom         = $false
                        character_template = (Get-DefaultCharacterTemplate)
                    } | ConvertTo-Json -Depth 4)
                    continue
                }
                Write-TextSafe $tplPath ($rawTpl + "`n")
                Send-Response $req $res 200 "application/json" (@{
                    ok                 = $true
                    has_custom         = $true
                    character_template = ($rawTpl + "`n")
                } | ConvertTo-Json -Depth 4)
                continue
            }

            # AI auto-extract reusable per-book Character Card Template from an author's sample card
            if ($method -eq "POST" -and $path -eq "/api/projects/extract_character_template") {
                $body = Read-RequestJson $req
                $llm = Resolve-LLMRequest $body
                $sampleContent = if ($body.sample_content) { ([string]$body.sample_content).Trim() } else { "" }
                if (-not $sampleContent) { throw "请先粘贴一段角色卡范例，AI 才能为你自动提取角色卡模板！" }

                $sys = "你是小说设定架构师。作者会提供一张满意的【角色卡范例】，请精准分析其栏目标签、分层结构与描写颗粒度，反推提炼出一份【可直接复用的通用角色卡模板】！`n" +
                       "要求：`n" +
                       "1. 100% 保留原范例的全部栏目标签与顺序（严禁删改、合并或省略作者专门设计的特殊栏目）；`n" +
                       "2. 保留【恒定底座】与【当前阶段状态】的动静分离结构（若原范例未带【当前阶段状态】，可在末尾补一行简洁的『【当前阶段状态】』以兼容记忆同步）；`n" +
                       "3. 将范例中的具体人物信息剥离，替换为清晰的『[填写要求：...]』占位说明；`n" +
                       "4. 只输出纯模板正文，不加代码块围栏或多余解释。"
                $usr = "=== 作者提供的角色卡范例 ===`n$sampleContent"
                $rawTpl = Invoke-LLMOnce -System $sys -User $usr -Model $llm.Model -Temp 0.25 -ApiBase $llm.Cfg.ApiBase -ApiKey $llm.Cfg.ApiKey -RequiresKey $llm.Cfg.RequiresKey -Provider $llm.Provider -MaxTokens 2048 -TaskId ([string]$body.task_id)
                $cleanTpl = (Clean-MarkdownFence (Strip-ThinkTags $rawTpl)).Trim() + "`n"

                $didSave = $false
                if ($body.book_id -and [bool]$body.auto_save) {
                    $loc = Resolve-BookDir -BookId ([string]$body.book_id) -PreferArchived $false
                    if (-not $loc.Archived) {
                        Write-TextSafe (Join-Path $loc.Dir "_character_template.md") $cleanTpl
                        $didSave = $true
                    }
                }
                Send-Response $req $res 200 "application/json" (@{
                    ok                 = $true
                    character_template = $cleanTpl
                    saved              = $didSave
                } | ConvertTo-Json -Depth 4)
                continue
            }

            # Save Independent Volume Plan (chapters/<vol>/_volume_plan.md) with automatic pre-overwrite backup
            if ($method -eq "POST" -and $path -eq "/api/projects/save_volume_plan") {
                $body = Read-RequestJson $req
                $loc = Resolve-BookDir -BookId ([string]$body.book_id) -PreferArchived $false
                if ($loc.Archived) { throw "当前作品已归档只读: $($loc.Id)" }
                $volResolved = Resolve-SafeVolumeDir -BookDir $loc.Dir -Volume ([string]$body.volume) -CreateIfMissing $true
                $vpPath = Join-Path $volResolved.Dir "_volume_plan.md"
                $newVpContent = if ($null -ne $body.content) { ([string]$body.content).TrimEnd() + "`n" } else { "" }
                if (Test-Path $vpPath -PathType Leaf) {
                    $oldVp = Read-TextSafe $vpPath
                    if ($oldVp -and $oldVp -ne $newVpContent) {
                        try {
                            $bakDir = Join-Path $loc.Dir "_backups"
                            if (-not (Test-Path $bakDir)) { New-Item -ItemType Directory -Path $bakDir -Force | Out-Null }
                            $cleanVol = Sanitize-Id $volResolved.Name
                            $bakFile = Join-Path $bakDir ("volplan_" + (Get-Date -Format "yyyyMMdd_HHmmss_fff") + "__" + $cleanVol + ".md")
                            Write-TextSafe $bakFile $oldVp
                            $allVpBaks = @(Get-ChildItem -Path $bakDir -Filter "volplan_*.md" -File -ErrorAction SilentlyContinue | Sort-Object Name -Descending)
                            foreach ($ob in ($allVpBaks | Select-Object -Skip 30)) { Remove-Item $ob.FullName -Force -ErrorAction SilentlyContinue }
                        } catch {}
                    }
                }
                Write-TextSafe $vpPath $newVpContent
                Send-Response $req $res 200 "application/json" (@{
                    ok              = $true
                    volume          = $volResolved.Name
                    has_volume_plan = (-not [string]::IsNullOrWhiteSpace($newVpContent))
                    volume_plan     = $newVpContent
                } | ConvertTo-Json -Depth 4)
                continue
            }

            # Save or reset per-book custom Independent Volume Plan Template (_volume_plan_template.md)
            if ($method -eq "POST" -and $path -eq "/api/projects/save_volume_plan_template") {
                $body = Read-RequestJson $req
                $loc = Resolve-BookDir -BookId ([string]$body.book_id) -PreferArchived $false
                if ($loc.Archived) { throw "当前作品已归档只读: $($loc.Id)" }
                $tplPath = Join-Path $loc.Dir "_volume_plan_template.md"
                $rawTpl = if ($null -ne $body.content) { ([string]$body.content).Trim() } else { "" }
                if (-not $rawTpl) {
                    if (Test-Path $tplPath -PathType Leaf) { Remove-Item $tplPath -Force -ErrorAction SilentlyContinue }
                    Send-Response $req $res 200 "application/json" (@{
                        ok                   = $true
                        has_custom           = $false
                        volume_plan_template = (Get-DefaultVolumePlanTemplate)
                    } | ConvertTo-Json -Depth 4)
                    continue
                }
                Write-TextSafe $tplPath ($rawTpl + "`n")
                Send-Response $req $res 200 "application/json" (@{
                    ok                   = $true
                    has_custom           = $true
                    volume_plan_template = ($rawTpl + "`n")
                } | ConvertTo-Json -Depth 4)
                continue
            }

            # AI auto-extract reusable per-book Volume Plan Template from a sample volume plan
            if ($method -eq "POST" -and $path -eq "/api/projects/extract_volume_plan_template") {
                $body = Read-RequestJson $req
                $llm = Resolve-LLMRequest $body
                $sampleContent = if ($body.sample_content) { ([string]$body.sample_content).Trim() } else { "" }
                if (-not $sampleContent) { throw "请先粘贴一段卷纲范例，AI 才能为你自动提取卷纲模板！" }

                $sys = "你是小说设定与大纲架构师。作者会提供一份满意的【独立卷纲范例】，请精准分析其栏目标签、阶段结构、伏笔规划与情感弧光写法，反推提炼出一份【可直接复用的通用独立卷纲模板】！`n" +
                       "要求：`n" +
                       "1. 100% 保留原范例的全部栏目标签与顺序；`n" +
                       "2. 保持中观卷纲定位（聚焦阶段脉络、伏笔规划池 Fxx、角色弧光与卷末钩子，不展开逐章微动作）；`n" +
                       "3. 剥离具体剧情替换为清晰的『[填写要求：...]』占位说明；`n" +
                       "4. 只输出纯 Markdown 模板正文，不加代码块或解释。"
                $usr = "=== 作者提供的独立卷纲范例 ===`n$sampleContent"
                $rawTpl = Invoke-LLMOnce -System $sys -User $usr -Model $llm.Model -Temp 0.25 -ApiBase $llm.Cfg.ApiBase -ApiKey $llm.Cfg.ApiKey -RequiresKey $llm.Cfg.RequiresKey -Provider $llm.Provider -MaxTokens 2048 -TaskId ([string]$body.task_id)
                $cleanTpl = (Clean-MarkdownFence (Strip-ThinkTags $rawTpl)).Trim() + "`n"

                $didSave = $false
                if ($body.book_id -and [bool]$body.auto_save) {
                    $loc = Resolve-BookDir -BookId ([string]$body.book_id) -PreferArchived $false
                    if (-not $loc.Archived) {
                        Write-TextSafe (Join-Path $loc.Dir "_volume_plan_template.md") $cleanTpl
                        $didSave = $true
                    }
                }
                Send-Response $req $res 200 "application/json" (@{
                    ok                   = $true
                    volume_plan_template = $cleanTpl
                    saved                = $didSave
                } | ConvertTo-Json -Depth 4)
                continue
            }

            # List all historical volume outline sources (disk _volume_outline.md, archived backups, and worldbuild_chat.json Q&A sessions)
            if ($method -eq "GET" -and $path -eq "/api/projects/legacy_outline_sources") {
                $q = Get-QueryMap $req
                $bookId = [string]$q["book_id"]
                if (-not $bookId) { throw "缺少 book_id 参数" }
                $loc = Resolve-BookDir -BookId $bookId -PreferArchived $false
                $volName = [string]$q["volume"]
                $detail = Get-ProjectDetail -BookId $bookId
                $vInfo = Get-VolumeOutlineText -Detail $detail -VolumeName $volName

                $sources = @()
                # 1. Active or other volumes' legacy _volume_outline.md files on disk
                foreach ($v in @($detail.volumes)) {
                    if (-not [string]::IsNullOrWhiteSpace([string]$v.outline)) {
                        $isCurVol = ($v.name -eq $vInfo.Name)
                        $sources += [ordered]@{
                            id      = "disk_vol::$($v.name)"
                            kind    = "disk_legacy"
                            label   = $(if ($isCurVol) { "📄 本卷旧版整卷大细纲 ($($v.name)/_volume_outline.md)" } else { "📄 其他卷旧细纲 ($($v.name)/_volume_outline.md)" })
                            volume  = [string]$v.name
                            chars   = ([string]$v.outline).Length
                            content = [string]$v.outline
                        }
                    }
                }

                # 2. Any backed-up legacy volume outlines in _backups/
                $bakDir = Join-Path $loc.Dir "_backups"
                if (Test-Path $bakDir) {
                    Get-ChildItem -Path $bakDir -Filter "legacy_vol_outline_*.md" -File -ErrorAction SilentlyContinue | Sort-Object Name -Descending | Select-Object -First 8 | ForEach-Object {
                        $bTxt = Read-TextSafe $_.FullName
                        if (-not [string]::IsNullOrWhiteSpace($bTxt)) {
                            $sources += [ordered]@{
                                id      = "backup::$($_.Name)"
                                kind    = "backup_legacy"
                                label   = "🗂️ 历史备份旧卷纲 ($($_.Name) · $($_.LastWriteTime.ToString('MM-dd HH:mm')))"
                                volume  = $vInfo.Name
                                chars   = $bTxt.Length
                                content = $bTxt
                            }
                        }
                    }
                }

                # 3. Historical Worldbuilding Q&A sessions from worldbuild_chat.json
                try {
                    $wbStore = Get-WorldbuildStore -BookId $bookId -PreferArchived $false
                    foreach ($s in @($wbStore.sessions)) {
                        $msgs = @($s.messages)
                        if ($msgs.Count -gt 0) {
                            $trans = Format-WorldbuildTranscript $msgs
                            if (-not [string]::IsNullOrWhiteSpace($trans)) {
                                $focusTag = if ($s.focus -eq "vol_outline" -or $s.focus -eq "outline") { "★大纲相关 · " } else { "" }
                                $sources += [ordered]@{
                                    id      = "wb::$($s.id)"
                                    kind    = "wb_session"
                                    label   = "💬 历史问答记录：${focusTag}$($s.title) ($($msgs.Count)条 · $($s.updated_at))"
                                    volume  = $vInfo.Name
                                    chars   = $trans.Length
                                    content = $trans
                                }
                            }
                        }
                    }
                } catch {}

                # 4. Macro 01_全书总纲与分卷计划.md (in case user wrote old detailed outlines inside 01_全书总纲)
                if (-not [string]::IsNullOrWhiteSpace([string]$detail.outline)) {
                    $sources += [ordered]@{
                        id      = "macro_outline"
                        kind    = "macro_outline"
                        label   = "🗺️ 本书《01_全书总纲与分卷计划.md》（若曾把旧细纲写在总纲里可选此项）"
                        volume  = $vInfo.Name
                        chars   = ([string]$detail.outline).Length
                        content = [string]$detail.outline
                    }
                }

                Send-Response $req $res 200 "application/json" (@{
                    ok      = $true
                    volume  = $vInfo.Name
                    sources = $sources
                } | ConvertTo-Json -Depth 6)
                continue
            }

            # Organize & split historical legacy volume outline / Q&A history into individual per-chapter outlines (_outlines/第00X章_xxx.md)
            if ($method -eq "POST" -and $path -eq "/api/projects/import_legacy_outlines") {
                $body = Read-RequestJson $req
                $bookId = [string]$body.book_id
                if (-not $bookId) { throw "缺少作品 ID" }
                $loc = Resolve-BookDir -BookId $bookId -PreferArchived $false
                if ($loc.Archived) { throw "当前作品已归档只读: $($loc.Id)" }
                $volResolved = Resolve-SafeVolumeDir -BookDir $loc.Dir -Volume ([string]$body.volume) -CreateIfMissing $true
                $vName = $volResolved.Name
                $coDir = Join-Path $volResolved.Dir "_outlines"
                if (-not (Test-Path $coDir)) { New-Item -ItemType Directory -Path $coDir -Force | Out-Null }

                $rawSourceText = if ($body.raw_text) { ([string]$body.raw_text).Trim() } else { "" }
                if (-not $rawSourceText) {
                    $legacyPath = Join-Path $volResolved.Dir "_volume_outline.md"
                    if (Test-Path $legacyPath) { $rawSourceText = (Read-TextSafe $legacyPath).Trim() }
                }
                if (-not $rawSourceText) { throw "未读取到历史旧细卷纲内容，请选择历史来源或粘贴旧细纲文本。" }

                $startNum = if ($body.start_chapter -and [int]$body.start_chapter -gt 0) { [int]$body.start_chapter } else { 1 }
                $endNum = if ($body.end_chapter -and [int]$body.end_chapter -gt 0) { [int]$body.end_chapter } else { 0 }
                if ($endNum -gt 0 -and $endNum -lt $startNum) {
                    $tmpN = $startNum; $startNum = $endNum; $endNum = $tmpN
                }
                $hasExplicitRange = ($endNum -gt 0)
                $useAi = if ($null -ne $body.use_ai) { [bool]$body.use_ai } else { $true }
                $parsedItems = @()

                # Load existing chapter outlines inside target range (+ immediate boundary neighbors) to merge without diluting!
                $detailNow = Get-ProjectDetail -BookId $bookId
                $vInfoNow = Get-VolumeOutlineText -Detail $detailNow -VolumeName $vName
                $allCosNow = @()
                if ($vInfoNow.Volume -and $null -ne $vInfoNow.Volume.chapter_outlines) { $allCosNow = @($vInfoNow.Volume.chapter_outlines) }
                $existingInRange = @()
                $prevNeighbor = $null
                $nextNeighbor = $null
                if ($allCosNow.Count -gt 0) {
                    if ($hasExplicitRange) {
                        $existingInRange = @($allCosNow | Where-Object { $_.chapter_num -ge $startNum -and $_.chapter_num -le $endNum })
                        $prevNeighbor = $allCosNow | Where-Object { $_.chapter_num -gt 0 -and $_.chapter_num -lt $startNum } | Select-Object -Last 1
                        $nextNeighbor = $allCosNow | Where-Object { $_.chapter_num -gt $endNum } | Select-Object -First 1
                    } else {
                        $existingInRange = @($allCosNow | Where-Object { $_.chapter_num -ge $startNum })
                        $prevNeighbor = $allCosNow | Where-Object { $_.chapter_num -gt 0 -and $_.chapter_num -lt $startNum } | Select-Object -Last 1
                    }
                }

                if ($useAi) {
                    $llm = Resolve-LLMRequest $body
                    $outlineTpl = Get-BookOutlineTemplate -BookDir $loc.Dir
                    $rangeDesc = if ($hasExplicitRange) {
                        "【仅提取并更新 第$('{0:D3}' -f $startNum)章 至 第$('{0:D3}' -f $endNum)章（共 $($endNum - $startNum + 1) 章）】——范围之外的任何章节严禁输出！"
                    } else {
                        "【从 第$('{0:D3}' -f $startNum)章 起按源文本实际包含的章节逐章整理】"
                    }
                    $sys = "你是极其严谨的长篇小说章纲整理架构师。作者提供了一份【历史旧卷细纲 / 精选历史问答片段】，请严格按目标范围 $rangeDesc 将其整理或定向更新为本卷（$vName）的独立逐章细纲（章纲）。`n【范围锁定与精准更新铁律】`n1. 严格锁定目标范围：$(if ($hasExplicitRange) { "本次只允许输出 第$('{0:D3}' -f $startNum)章 到 第$('{0:D3}' -f $endNum)章 范围内的章纲，严禁从头重抽范围外的章节！" } else { "只整理源文本实际涉及的章节，切勿编造无关章节。" })`n2. 精准改写 + 零稀释保留：若下方提供了『目标范围内现有章纲』，请以其为底稿——源材料明确要求修改、替换、推翻或删减的情节必须果断按新内容彻底改写（不残留已作废旧剧情）；源材料未涉及改动的部分则完整保留原有具体动作、伏笔与细节密度，绝不把原本精细的章纲压缩稀释成空泛概括！`n3. 严格套用本书章纲模板：每章 CONTENT 必须严格按下方【本书章纲模板】的每一项栏目标签、分拍格式与颗粒度填写（严禁删减模板栏目或把分拍动作揉成一整段概括），每章拟定 4~8 字有画面感的精准章节名（严禁叫『自动续写』或『待定』）。`n4. 【严格输出分隔格式】：每一章必须严格以 <<<CHAPTER>>> 分隔（严禁包裹代码块围栏）：`n<<<CHAPTER>>>`nFILENAME: 第$('{0:D3}' -f $startNum)章_四到八字章名`nCONTENT:`n（严格套用下方【本书章纲模板】生成的完整单章细纲正文）`n`n=== 本书章纲模板（每章 CONTENT 必须严格按此骨架输出） ===`n$outlineTpl"
                    $usrParts = @()
                    if ($detailNow.bible) { $usrParts += "=== 本书《00_设定圣经》参考 ===`n$($detailNow.bible)" }
                    if ($prevNeighbor) { $usrParts += "=== 前序紧邻章纲《$($prevNeighbor.title)》（只读衔接边界，严禁重新输出！） ===`n$($prevNeighbor.content)" }
                    if ($existingInRange.Count -gt 0) {
                        $exTxt = ($existingInRange | ForEach-Object { "--- 现有精细章纲：$($_.title) ---`n$($_.content.Trim())" }) -join "`n`n"
                        $usrParts += "=== 目标范围内【现有章纲】（必须保留原有精细细节并增量融合，严禁稀释！） ===`n$exTxt"
                    }
                    if ($nextNeighbor) { $usrParts += "=== 后续紧邻章纲《$($nextNeighbor.title)》（只读防抢跑边界，严禁重新输出！） ===`n$($nextNeighbor.content)" }
                    $usrParts += "=== 待整理提取的源材料（目标分卷：$vName，目标范围：第$('{0:D3}' -f $startNum)章$(if ($hasExplicitRange) { " ~ 第$('{0:D3}' -f $endNum)章" } else { "起" })） ===`n$rawSourceText"
                    $rawAiOut = Invoke-LLMOnce -System $sys -User ($usrParts -join "`n`n") -Model $llm.Model -Temp 0.3 -ApiBase $llm.Cfg.ApiBase -ApiKey $llm.Cfg.ApiKey -RequiresKey $llm.Cfg.RequiresKey -Provider $llm.Provider -MaxTokens 8192 -TaskId ([string]$body.task_id)
                    $parsedItems = @(Split-MarkdownIntoChapterOutlines -RawMd $rawAiOut -FallbackStartNum $startNum)
                } else {
                    $parsedItems = @(Split-MarkdownIntoChapterOutlines -RawMd $rawSourceText -FallbackStartNum $startNum)
                }

                # Hard Range Guard: NEVER touch chapters outside [startNum..endNum] when an explicit range is set!
                $skippedOutOfRange = @()
                if ($hasExplicitRange) {
                    $inRange = @()
                    foreach ($it in $parsedItems) {
                        if ($it.chapter_num -ge $startNum -and $it.chapter_num -le $endNum) {
                            $inRange += $it
                        } else {
                            $skippedOutOfRange += $it.filename
                        }
                    }
                    $parsedItems = $inRange
                }

                if ($parsedItems.Count -eq 0) {
                    if ($hasExplicitRange) {
                        throw "未能从源文本提取出 第$('{0:D3}' -f $startNum)~第$('{0:D3}' -f $endNum)章 范围内的有效章纲，请检查源文本内容或目标章号范围。"
                    }
                    throw "未能从该历史文本中识别出章节结构，建议点击「🧠 用提取模型深度整理为标准逐章章纲」由 AI 自动拆解。"
                }

                $writtenFiles = @()
                $bakDir = Join-Path $loc.Dir "_backups"
                foreach ($it in $parsedItems) {
                    if ([bool]$body.overwrite_same_num -and $it.chapter_num -gt 0) {
                        $prefix = ("第{0:D3}章" -f [int]$it.chapter_num)
                        Get-ChildItem -Path $coDir -Filter "${prefix}*.md" -File -ErrorAction SilentlyContinue | Where-Object { $_.Name -ne $it.filename } | ForEach-Object {
                            Remove-Item $_.FullName -Force -ErrorAction SilentlyContinue
                        }
                    }
                    $destPath = Join-Path $coDir $it.filename
                    if (Test-Path $destPath -PathType Leaf) {
                        if (-not (Test-Path $bakDir)) { New-Item -ItemType Directory -Path $bakDir -Force | Out-Null }
                        Copy-Item $destPath (Join-Path $bakDir ("outline_bak_" + (Get-Date -Format "yyyyMMdd_HHmmss") + "__" + $it.filename)) -Force -ErrorAction SilentlyContinue
                    }
                    Write-TextSafe $destPath $it.content
                    $writtenFiles += $it.filename
                }

                # Optionally archive the old monolithic _volume_outline.md into _backups/ so the giant file doesn't linger
                $archivedLegacyAs = ""
                $legacyFile = Join-Path $volResolved.Dir "_volume_outline.md"
                if ([bool]$body.archive_legacy_file -and (Test-Path $legacyFile -PathType Leaf)) {
                    if (-not (Test-Path $bakDir)) { New-Item -ItemType Directory -Path $bakDir -Force | Out-Null }
                    $bakName = "legacy_vol_outline_" + (Get-Date -Format "yyyyMMdd_HHmmss") + "__" + (Sanitize-Id $vName) + ".md"
                    Move-Item -Path $legacyFile -Destination (Join-Path $bakDir $bakName) -Force
                    $archivedLegacyAs = $bakName
                }

                Send-Response $req $res 200 "application/json" (@{
                    ok                 = $true
                    volume             = $vName
                    count              = $writtenFiles.Count
                    files              = $writtenFiles
                    skipped_out_range  = $skippedOutOfRange
                    archived_legacy_as = $archivedLegacyAs
                } | ConvertTo-Json -Depth 5)
                continue
            }

            # AI Batch Generate N consecutive individual per-chapter outlines for current volume
            if ($method -eq "POST" -and $path -eq "/api/projects/gen_chapter_outlines_batch") {
                $body = Read-RequestJson $req
                $llm = Resolve-LLMRequest $body
                $bookId = [string]$body.book_id
                if (-not $bookId) { throw "缺少作品 ID" }
                $loc = Resolve-BookDir -BookId $bookId -PreferArchived $false
                if ($loc.Archived) { throw "当前作品已归档只读: $($loc.Id)" }
                $detail = Get-ProjectDetail -BookId $bookId
                $volResolved = Resolve-SafeVolumeDir -BookDir $loc.Dir -Volume ([string]$body.volume) -CreateIfMissing $true
                $vName = $volResolved.Name
                $coDir = Join-Path $volResolved.Dir "_outlines"
                if (-not (Test-Path $coDir)) { New-Item -ItemType Directory -Path $coDir -Force | Out-Null }

                $vInfo = Get-VolumeOutlineText -Detail $detail -VolumeName $vName
                $existingCos = @()
                if ($vInfo.Volume -and $null -ne $vInfo.Volume.chapter_outlines) { $existingCos = @($vInfo.Volume.chapter_outlines) }
                $defaultStart = 1
                if ($existingCos.Count -gt 0) {
                    $maxCoNum = ($existingCos | ForEach-Object { [int]$_.chapter_num } | Measure-Object -Maximum).Maximum
                    if ($maxCoNum -gt 0) { $defaultStart = [int]$maxCoNum + 1 }
                } elseif ($detail.chapter_count -gt 0) {
                    $defaultStart = [int]$detail.chapter_count + 1
                }
                $startChap = if ($body.start_chapter -and [int]$body.start_chapter -gt 0) { [int]$body.start_chapter } else { $defaultStart }
                $genCount = if ($body.count -and [int]$body.count -gt 0) { [Math]::Min(15, [Math]::Max(1, [int]$body.count)) } else { 6 }
                $endChap = $startChap + $genCount - 1

                # Include immediate preceding/following neighbor outlines AND any existing outlines inside [startChap..endChap] so regenerating preserves fine details!
                $prevOutlines = @($existingCos | Where-Object { $_.chapter_num -gt 0 -and $_.chapter_num -lt $startChap } | Select-Object -Last 2)
                $inRangeExisting = @($existingCos | Where-Object { $_.chapter_num -ge $startChap -and $_.chapter_num -le $endChap })
                $nextNeighborCo = $existingCos | Where-Object { $_.chapter_num -gt $endChap } | Select-Object -First 1
                $prevContext = if ($prevOutlines.Count -gt 0) {
                    ($prevOutlines | ForEach-Object { "--- $($_.title) ---`n$($_.content.Trim())" }) -join "`n`n"
                } else { "" }
                $inRangeContext = if ($inRangeExisting.Count -gt 0) {
                    ($inRangeExisting | ForEach-Object { "--- 现有精细章纲：$($_.title) ---`n$($_.content.Trim())" }) -join "`n`n"
                } else { "" }

                $outlineTpl = Get-BookOutlineTemplate -BookDir $loc.Dir
                $sys = "你是资深的长篇小说分章总策划。本系统采用【单章独立章纲 + 动态记忆追踪表】续写架构（写作台将整卷细纲替换为挂载当前单章细纲）。`n请结合《00_设定圣经》《01_全书轻总纲》《02_记忆与状态追踪表》及相邻章纲，为分卷【$vName】严格仅规划/升级 **第$('{0:D3}' -f $startChap)章 至 第$('{0:D3}' -f $endChap)章（共 $genCount 章）** 的独立逐章细纲！`n【规划与模板铁律】`n1. 严格锁定范围：仅输出 第$('{0:D3}' -f $startChap)章 至 第$('{0:D3}' -f $endChap)章，绝不重抽范围外的其他章节；`n2. 若提供了范围内现有章纲，凡新要求明确修改的部分果断改写，未改动的有效细节完整保留不稀释；`n3. 严格套用下方【本书章纲模板】的每一项栏目标签、分拍结构与高密度颗粒度（严禁删减模板栏目或把逐拍动作压缩成笼统概括）；每章拟定 4~8 字精准有画面感的标题；`n4. 【严格输出分隔格式】：必须输出恰好 $genCount 个 <<<CHAPTER>>> 块（严禁使用代码块围栏）：`n<<<CHAPTER>>>`nFILENAME: 第$('{0:D3}' -f $startChap)章_四到八字章名`nCONTENT:`n（严格套用下方【本书章纲模板】生成的完整单章细纲正文）`n`n=== 本书章纲模板（每章 CONTENT 必须严格按此骨架输出） ===`n$outlineTpl"
                $usrParts = @(
                    "=== 本书《00_设定圣经》 ===`n$($detail.bible)",
                    "=== 本书《01_全书总纲与分卷计划》（锚定本卷《$vName》走向） ===`n$($detail.outline)"
                )
                $vpInfoGen = Get-VolumeOutlineText -Detail $detail -VolumeName $vName
                if ($vpInfoGen.Volume -and $vpInfoGen.Volume.volume_plan -and ([string]$vpInfoGen.Volume.volume_plan).Trim()) {
                    $usrParts += "=== 当前卷《$vName》独立卷纲（_volume_plan.md · 必须严格对齐本卷阶段脉络与伏笔规划池） ===`n$(([string]$vpInfoGen.Volume.volume_plan).Trim())"
                }
                $usrParts += "=== 本书当前《02_记忆与状态追踪表》 ===`n$($detail.tracker)"
                if ($prevContext) { $usrParts += "=== 紧邻的前序章纲（只读顺接参考，严禁重新输出） ===`n$prevContext" }
                if ($inRangeContext) { $usrParts += "=== 目标范围内【现有章纲】（请保留原有精细细节并增量升级，切勿稀释！） ===`n$inRangeContext" }
                if ($nextNeighborCo) { $usrParts += "=== 紧邻的后续章纲《$($nextNeighborCo.title)》（只读防抢跑边界，严禁重新输出） ===`n$($nextNeighborCo.content)" }
                if ($body.idea -and ([string]$body.idea).Trim()) { $usrParts += "=== 作者对这批章节的剧情要求 ===`n$([string]$body.idea)" }

                $rawOut = Invoke-LLMOnce -System $sys -User ($usrParts -join "`n`n") -Model $llm.Model -Temp 0.45 -ApiBase $llm.Cfg.ApiBase -ApiKey $llm.Cfg.ApiKey -RequiresKey $llm.Cfg.RequiresKey -Provider $llm.Provider -MaxTokens 8192 -TaskId ([string]$body.task_id) -Stage "outline"
                $parsedItems = @(Split-MarkdownIntoChapterOutlines -RawMd $rawOut -FallbackStartNum $startChap | Where-Object { $_.chapter_num -ge $startChap -and $_.chapter_num -le $endChap })
                if ($parsedItems.Count -eq 0) { throw "模型未返回 第$('{0:D3}' -f $startChap)~第$('{0:D3}' -f $endChap)章 范围内可解析的逐章细纲块，请重试。" }

                $writtenFiles = @()
                foreach ($it in $parsedItems) {
                    $prefix = ("第{0:D3}章" -f [int]$it.chapter_num)
                    Get-ChildItem -Path $coDir -Filter "${prefix}*.md" -File -ErrorAction SilentlyContinue | Where-Object { $_.Name -ne $it.filename } | ForEach-Object {
                        Remove-Item $_.FullName -Force -ErrorAction SilentlyContinue
                    }
                    Write-TextSafe (Join-Path $coDir $it.filename) $it.content
                    $writtenFiles += $it.filename
                }

                Send-Response $req $res 200 "application/json" (@{
                    ok     = $true
                    volume = $vName
                    count  = $writtenFiles.Count
                    files  = $writtenFiles
                } | ConvertTo-Json -Depth 5)
                continue
            }

            # AI Generate or Refine ONE Single Chapter Outline (used both manually in Book Library/Studio and automatically by Auto-Loop when outlines run out)
            if ($method -eq "POST" -and $path -eq "/api/projects/gen_single_chapter_outline") {
                $body = Read-RequestJson $req
                $llm = Resolve-LLMRequest $body
                $bookId = [string]$body.book_id
                if (-not $bookId) { throw "缺少作品 ID" }
                $loc = Resolve-BookDir -BookId $bookId -PreferArchived $false
                if ($loc.Archived) { throw "当前作品已归档只读: $($loc.Id)" }
                $detail = Get-ProjectDetail -BookId $bookId
                $volResolved = Resolve-SafeVolumeDir -BookDir $loc.Dir -Volume ([string]$body.volume) -CreateIfMissing $true
                $vName = $volResolved.Name
                $coDir = Join-Path $volResolved.Dir "_outlines"
                if (-not (Test-Path $coDir)) { New-Item -ItemType Directory -Path $coDir -Force | Out-Null }

                $reqFn = if ($body.filename) { ([string]$body.filename).Trim() } else { "" }
                $chapNum = if ($body.chapter_num -and [int]$body.chapter_num -gt 0) { [int]$body.chapter_num } elseif ($reqFn) { Get-ChapterNumberFromText $reqFn } else { [int]$detail.chapter_count + 1 }
                if ($chapNum -le 0) { $chapNum = 1 }

                $ctx = Get-ActiveChapterOutlineContext -Detail $detail -VolumeName $vName -ChapterOutlineFilename $reqFn -ChapterNum $chapNum
                $oldCo = if ($ctx.Current -and ($ctx.Current.filename -eq $reqFn -or $ctx.Current.chapter_num -eq $chapNum)) { $ctx.Current } else { $null }
                $oldContent = if ($oldCo) { [string]$oldCo.content } else { "" }

                # Find immediate previous & next outlines around $chapNum
                $allCos = @($ctx.AllOutlines)
                $prevCo = $allCos | Where-Object { $_.chapter_num -gt 0 -and $_.chapter_num -lt $chapNum } | Select-Object -Last 1
                $nextCo = $allCos | Where-Object { $_.chapter_num -gt $chapNum } | Select-Object -First 1

                $chapPrefix = ("第{0:D3}章" -f $chapNum)
                $outlineTpl = Get-BookOutlineTemplate -BookDir $loc.Dir
                $sceneHintTxt = (@($oldContent, $(if ($prevCo) { $prevCo.content } else { "" }), $(if ($nextCo) { $nextCo.content } else { "" }), [string]$body.idea) -join "`n")
                $charsTxt = Get-CharactersContextText -CharacterIds $body.character_ids -BookId $bookId -SceneText $sceneHintTxt -IncludeAllIfUnfiltered $true

                $sys = "你是小说单章策划师。结合设定圣经、全书总纲、角色卡、记忆追踪表与相邻章纲，为分卷【$vName】的【$chapPrefix】撰写或精修一份高密度【单章细纲】。" + "`n" +
                       "要求：`n1. 首行输出 `# $chapPrefix · 4~8字章节标题`（勿写待定/自动续写）；`n2. 严格按下方模板填写全部栏目，重点落死【信息差与意图】【伏笔调度】【反OOC禁区】【关键动作链】【本章不可逆变化】；`n3. 顺接追踪表的上章定格，并严守与下一章的边界不抢跑；若存在旧版细纲，按作者意见修改并保留有效细节；`n4. 只输出纯 Markdown 正文，不加代码块或寒暄。`n`n=== 本书章纲模板 ===`n$outlineTpl"
                $usrParts = @(
                    "=== 设定圣经 ===`n$($detail.bible)",
                    "=== 全书总纲 ===`n$($detail.outline)"
                )
                $vpInfoSingle = Get-VolumeOutlineText -Detail $detail -VolumeName $vName
                if ($vpInfoSingle.Volume -and $vpInfoSingle.Volume.volume_plan -and ([string]$vpInfoSingle.Volume.volume_plan).Trim()) {
                    $usrParts += "=== 当前卷《$vName》独立卷纲（_volume_plan.md · 阶段脉络与伏笔规划池） ===`n$(([string]$vpInfoSingle.Volume.volume_plan).Trim())"
                }
                $usrParts += "=== 记忆与状态追踪表 ===`n$($detail.tracker)"
                if ($charsTxt) { $usrParts += "=== 相关角色卡（底座性格不可违背） ===`n$charsTxt" }
                if ($prevCo) { $usrParts += "=== 上一章细纲（$($prevCo.title)） ===`n$($prevCo.content)" }
                if ($oldContent) { $usrParts += "=== 本章现有旧版章纲 ===`n$oldContent" }
                if ($nextCo) { $usrParts += "=== 下一章细纲（$($nextCo.title)，防抢跑边界） ===`n$($nextCo.content)" }
                if ($body.idea -and ([string]$body.idea).Trim()) { $usrParts += "=== 作者要求 ===`n$([string]$body.idea)" }

                $rawOut = Invoke-LLMOnce -System $sys -User ($usrParts -join "`n`n") -Model $llm.Model -Temp 0.45 -ApiBase $llm.Cfg.ApiBase -ApiKey $llm.Cfg.ApiKey -RequiresKey $llm.Cfg.RequiresKey -Provider $llm.Provider -MaxTokens 4096 -TaskId ([string]$body.task_id) -Stage "outline"
                $proposed = (Clean-MarkdownFence (Strip-ThinkTags $rawOut)).Trim()
                $titleCand = ""
                if ($proposed -match '(?m)^(?:TITLE|FILENAME|标题|章名)\s*[：:]\s*([^\r\n]+)') {
                    $titleCand = $Matches[1].Trim()
                    $proposed = (($proposed -replace '(?m)^(?:TITLE|FILENAME|标题|章名)\s*[：:]\s*[^\r\n]+\s*', '') -replace '(?m)^CONTENT\s*[：:]\s*\r?\n?', '').Trim()
                }
                $firstHeading = ($proposed -split "`r?`n" | Where-Object { $_.Trim() } | Select-Object -First 1)
                if (-not $titleCand) { $titleCand = $firstHeading }
                $newFn = Format-ChapterOutlineFilename -ChapNum $chapNum -RawTitle $titleCand
                $proposed = $proposed + "`n"

                if ([bool]$body.auto_save) {
                    if ($oldCo -and $oldCo.filename -and $oldCo.filename -ne $newFn) {
                        $oldP = Join-Path $coDir $oldCo.filename
                        if (Test-Path $oldP -PathType Leaf) { Remove-Item $oldP -Force -ErrorAction SilentlyContinue }
                    }
                    Write-TextSafe (Join-Path $coDir $newFn) $proposed
                }

                Send-Response $req $res 200 "application/json" (@{
                    ok                 = $true
                    volume             = $vName
                    chapter_num        = $chapNum
                    old_filename       = $(if ($oldCo) { [string]$oldCo.filename } else { "" })
                    filename           = $newFn
                    suggested_filename = $newFn
                    suggested_title    = ($newFn -replace '\.md$', '')
                    old_content        = $oldContent
                    proposed_content   = $proposed
                    saved              = [bool]$body.auto_save
                } | ConvertTo-Json -Depth 5)
                continue
            }

            if ($method -eq "POST" -and $path -eq "/api/projects/save_volume_outline") {
                $body = Read-RequestJson $req
                $loc = Resolve-BookDir -BookId ([string]$body.book_id) -PreferArchived $false
                if ($loc.Archived) { throw "当前作品已归档只读（归档作品需先恢复才能修改）: $($loc.Id)" }
                $volResolved = Resolve-SafeVolumeDir -BookDir $loc.Dir -Volume ([string]$body.volume) -CreateIfMissing $true
                Write-TextSafe (Join-Path $volResolved.Dir "_volume_outline.md") ([string]$body.content)
                Send-Response $req $res 200 "application/json" (@{ ok = $true; volume = $volResolved.Name } | ConvertTo-Json)
                continue
            }

            if ($method -eq "POST" -and $path -eq "/api/projects/gen_volume_outline") {
                $body = Read-RequestJson $req
                $llm = Resolve-LLMRequest $body
                $provider = $llm.Provider; $cfg = $llm.Cfg; $model = $llm.Model
                $bookId = [string]$body.book_id
                if (-not $bookId) { throw "缺少作品 ID" }

                $detail = Get-ProjectDetail -BookId $bookId
                $vInfo = Get-VolumeOutlineText -Detail $detail -VolumeName ([string]$body.volume)
                if (-not $vInfo.Name) { throw "本书尚无分卷目录，请先新建分卷。" }
                $charsTxt = Get-CharactersContextText -CharacterIds $body.character_ids -BookId $bookId -IncludeAllIfUnfiltered $true

                $sys = "你是资深的长篇小说分卷总策划。请结合本书《00_设定圣经》《01_全书总纲与分卷计划》《02_记忆与状态追踪表》以及作者意图，为【当前分卷：《$($vInfo.Name)》】规划或升级一份精炼、高张力、可直接指导写章的独立【本卷逐章细纲】。`n【要求】`n1. 只聚焦本卷剧情（绝不越界重写其他卷细纲），严格对齐《全书总纲》中本卷的定位与卷末钩子；`n2. 必须包含：`n   - ## 本卷核心舞台、核心反派/压迫源与核心看点`n   - ## 逐章细纲（拆出 6~15 章，每章用 2~4 行点明：核心事件、情绪/关系推进、关键反转或伏笔埋设/回收，严格承接当前记忆追踪表进度）`n   - ## 卷末高潮与下卷过渡钩子`n3. 如提供了旧版《本卷细纲》，保留未被推翻的有效章节规划并与新想法融合；`n4. 篇幅紧凑精炼（控制上下文体积，适配 128k 续写），只输出完整 Markdown 正文，严禁加代码块围栏或多余寒暄。"
                $usrParts = @(
                    "=== 本书《00_设定圣经》 ===`n$($detail.bible)",
                    "=== 本书《01_全书总纲与分卷计划》（轻总纲） ===`n$($detail.outline)",
                    "=== 本书当前《02_记忆与状态追踪表》 ===`n$($detail.tracker)"
                )
                if ($charsTxt) { $usrParts += "=== 本书专属角色卡 ===`n$charsTxt" }
                if ($vInfo.Content) { $usrParts += "=== 旧版《$($vInfo.Name)》本卷细纲 ===`n$($vInfo.Content)" }
                if ($body.idea -and ([string]$body.idea).Trim()) { $usrParts += "=== 作者对本卷的重点要求 / 调整方向 ===`n$([string]$body.idea)" }
                $rawOut = Invoke-LLMOnce -System $sys -User ($usrParts -join "`n`n") -Model $model -Temp 0.45 -ApiBase $cfg.ApiBase -ApiKey $cfg.ApiKey -RequiresKey $cfg.RequiresKey -Provider $provider -MaxTokens 6144 -TaskId ([string]$body.task_id) -Stage "outline"
                $proposed = Clean-MarkdownFence $rawOut

                Send-Response $req $res 200 "application/json" (@{
                    ok               = $true
                    volume           = $vInfo.Name
                    old_content      = $vInfo.Content
                    proposed_content = $proposed
                } | ConvertTo-Json -Depth 4)
                continue
            }

            if ($method -eq "POST" -and $path -eq "/api/projects/save_chapter") {
                $body = Read-RequestJson $req
                $loc = Resolve-BookDir -BookId ([string]$body.book_id) -PreferArchived $false
                if ($loc.Archived) { throw "当前作品已归档只读（归档作品需先恢复才能修改）: $($loc.Id)" }
                $bDir = $loc.Dir
                $rawVol = ([string]$body.volume).Trim()
                $fnRaw = ([string]$body.filename).Trim()
                if (-not $rawVol -or -not $fnRaw) { throw "分卷名与章节文件名不能为空" }
                $vName = if ((Test-SafeLeafSegment $rawVol) -and (Test-Path (Join-Path $bDir "chapters\$rawVol") -PathType Container)) { $rawVol } else { Sanitize-Id $rawVol }
                $fnClean = ""
                if ((Test-SafeLeafSegment $fnRaw) -and (Test-Path (Join-Path $bDir "chapters\$vName\$fnRaw") -PathType Leaf)) {
                    $fnClean = $fnRaw
                } else {
                    if (-not $fnRaw.EndsWith(".md")) { $fnRaw += ".md" }
                    $fnClean = (Sanitize-Id ($fnRaw -replace '\.md$', '')) + ".md"
                }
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
                $loc = Resolve-BookDir -BookId ([string]$body.book_id) -PreferArchived $false
                if ($loc.Archived) { throw "当前作品已归档只读，无法删除章节: $($loc.Id)" }
                $resolved = Resolve-SafeChapterPath -BookDir $loc.Dir -Volume ([string]$body.volume) -Filename ([string]$body.filename)
                if (Test-Path $resolved.Path) { Remove-Item $resolved.Path -Force }
                Send-Response $req $res 200 "application/json" (@{ ok = $true } | ConvertTo-Json)
                continue
            }

            if (($method -eq "GET" -or $method -eq "POST") -and $path -eq "/api/projects/read_chapter") {
                if ($method -eq "POST") {
                    $body = Read-RequestJson $req
                    $bookIdQ = [string]$body.book_id
                    $volQ = [string]$body.volume
                    $fnQ = [string]$body.filename
                    $preferArch = [bool]$body.archived
                } else {
                    $q = Get-QueryMap $req
                    $bookIdQ = [string]$q["book_id"]
                    $volQ = [string]$q["volume"]
                    $fnQ = [string]$q["filename"]
                    $preferArch = ($q["archived"] -eq "1" -or $q["archived"] -eq "true")
                }
                $loc = Resolve-BookDir -BookId $bookIdQ -PreferArchived $preferArch
                $resolved = Resolve-SafeChapterPath -BookDir $loc.Dir -Volume $volQ -Filename $fnQ
                Send-Response $req $res 200 "application/json" (@{ ok = $true; content = (Read-TextSafe $resolved.Path); filename = $resolved.Filename; volume = $resolved.Volume } | ConvertTo-Json -Depth 4)
                continue
            }

            if ($method -eq "POST" -and $path -eq "/api/projects/archive") {
                $body = Read-RequestJson $req
                $loc = Resolve-BookDir -BookId ([string]$body.book_id) -PreferArchived $false
                if ($loc.Archived) { throw "该作品已处于归档状态: $($loc.Id)" }
                $id = $loc.Id
                $src = $loc.Dir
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
                $loc = Resolve-BookDir -BookId ([string]$body.book_id) -PreferArchived $true
                if (-not $loc.Archived) { throw "未找到归档作品: $([string]$body.book_id)" }
                $id = $loc.Id
                $src = $loc.Dir
                $metaPath = Join-Path $src "book.json"
                $baseId = ($id -replace '_\d{8}_\d{4,6}$', '')
                if (Test-Path $metaPath) {
                    try {
                        $m = (Read-TextSafe $metaPath) | ConvertFrom-Json
                        if ($m.original_id -and (Test-SafeLeafSegment ([string]$m.original_id))) {
                            $baseId = [string]$m.original_id
                        }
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

            # AI Assistant: Auto-generate Scene Director Card from Bible + Current Chapter Outline + Memory Tracker
            if ($method -eq "POST" -and $path -eq "/api/projects/gen_scene_card") {
                $body = Read-RequestJson $req
                $llm = Resolve-LLMRequest $body
                $provider = $llm.Provider; $cfg = $llm.Cfg; $model = $llm.Model

                $mountBible       = if ($null -ne $body.mount_bible)       { [bool]$body.mount_bible }       else { $true }
                $mountOutline     = if ($null -ne $body.mount_outline)     { [bool]$body.mount_outline }     else { $true }
                $mountChapOutline = if ($null -ne $body.mount_vol_outline) { [bool]$body.mount_vol_outline } else { $true }
                $mountTracker     = if ($null -ne $body.mount_tracker)     { [bool]$body.mount_tracker }     else { $true }
                $mountPrev        = if ($null -ne $body.mount_prev)        { [bool]$body.mount_prev }        else { $false }

                $detail = Get-ProjectDetail -BookId ([string]$body.book_id)
                $coCtx = Get-ActiveChapterOutlineContext -Detail $detail -VolumeName ([string]$body.volume) -ChapterOutlineFilename ([string]$body.chapter_outline_filename) -ChapterHint ([string]$body.chapter_hint) -ChapterNum ([int]($(if ($body.chapter_num) { $body.chapter_num } else { 0 })))
                $sceneMatchSrc = (@($(if ($coCtx.Current) { $coCtx.Current.content } else { "" }), [string]$body.idea) -join "`n")
                $charsTxt = Get-CharactersContextText -CharacterIds $body.character_ids -BookId ([string]$body.book_id) -SceneText $sceneMatchSrc -IncludeAllIfUnfiltered $true

                $sys = "你是小说分场执行导演。职责是把【本章细纲】与【记忆追踪表】消化成一份可直接喂给正文模型执行的【场景导演卡】（正文模型将以本卡为唯一行动蓝图，因此必须逻辑自洽、细节落地、不丢细纲约束）。`n" +
                       "规则：`n" +
                       "1. 首行严格输出 `【本章标题】：4~8字精炼标题`（无『第X章』前缀，不写待定/自动续写）；`n" +
                       "2. 忠于【本章细纲】的排死动作链、信息差与反OOC禁区，顺接《记忆追踪表》上章定格，严禁越界写下一章；`n" +
                       "3. 按以下紧凑结构输出（不写小说正文）：`n" +
                       "   - **【因果与伏笔自检】**（3~4行简明核对：各人进场信息差/动机是否自洽；从追踪表第3节确认本章埋/推/收哪条伏笔ID；出场角色反OOC红线）`n" +
                       "   - **【开场衔接与氛围】**（时间/地点/上章余波承接）`n" +
                       "   - **【执行分镜 4~6 拍】**（逐拍标明：具体动作与环境细节 → 潜台词/白话心理 → 情绪或局势推进，确保因果连贯、篇幅配比清晰）`n" +
                       "   - **【收尾定格与硬边界】**（精确到最后画面/台词钩子、目标字数1800~2500字，明确标注在此定格不可抢跑）。"
                $usrParts = @()
                if ($mountBible -and $detail.bible) { $usrParts += "=== 设定圣经 ===`n$($detail.bible)" }
                if ($detail.outline) { $usrParts += "=== 全书总纲（宏观参考） ===`n$($detail.outline)" }
                $vpInfoCard = Get-VolumeOutlineText -Detail $detail -VolumeName ([string]$body.volume)
                if ($vpInfoCard.Volume -and $vpInfoCard.Volume.volume_plan -and ([string]$vpInfoCard.Volume.volume_plan).Trim()) {
                    $usrParts += "=== 当前卷《$($vpInfoCard.Name)》独立卷纲（本卷脉络与伏笔池参考） ===`n$(([string]$vpInfoCard.Volume.volume_plan).Trim())"
                }
                if ($charsTxt) { $usrParts += "=== 本章出场角色卡（恒定底座不可OOC；关系水位以追踪表为准） ===`n$charsTxt" }
                if ($mountChapOutline) {
                    if ($coCtx.Current) {
                        $usrParts += "=== 本章独立细纲《$($coCtx.Current.title)》 ===`n$($coCtx.Current.content)"
                        if ($coCtx.Next) {
                            $usrParts += "=== 下一章防抢跑边界 ===`n下一章为《$($coCtx.Next.title)》，本章必须在其之前定格。"
                        }
                    } elseif ($coCtx.LegacyVolumeOutline) {
                        $usrParts += "=== 当前卷《$($coCtx.VolumeName)》旧版细纲 ===`n$($coCtx.LegacyVolumeOutline)"
                    }
                }
                if ($mountTracker -and $detail.tracker) { $usrParts += "=== 记忆与状态追踪表 ===`n$($detail.tracker)" }
                if ($detail.last_chapter_tail) { $usrParts += "=== 上一章末尾片段（承接语气与动作余波） ===`n$($detail.last_chapter_tail)" }
                if ($body.idea -and ([string]$body.idea).Trim()) { $usrParts += "=== 作者补充意图 ===`n$([string]$body.idea)" }
                $usr = $usrParts -join "`n`n"
                $rawCard = Invoke-LLMOnce -System $sys -User $usr -Model $model -Temp 0.45 -ApiBase $cfg.ApiBase -ApiKey $cfg.ApiKey -RequiresKey $cfg.RequiresKey -Provider $provider -TaskId ([string]$body.task_id) -Stage "director"
                $card = Clean-MarkdownFence (Strip-ThinkTags $rawCard)
                $coTitleFallback = if ($coCtx.Current) { [string]$coCtx.Current.title } else { "" }
                $sugTitle = Extract-SuggestedTitleFromCard -CardText $card -FallbackSubtitle $coTitleFallback
                $mountedCharNames = @()
                foreach ($ch in @($detail.characters)) {
                    if (-not $ch -or -not $ch.id) { continue }
                    $isChecked = ($null -ne $body.character_ids) -and (@($body.character_ids) -contains [string]$ch.id)
                    $bName = Get-CharacterBaseName ([string]$ch.name)
                    $isHit = ($bName -and $bName.Length -ge 2 -and $sceneMatchSrc.Contains($bName))
                    if ($isChecked -or $isHit) { $mountedCharNames += [string]$ch.name }
                }
                if ($mountedCharNames.Count -eq 0 -and @($detail.characters).Count -gt 0) {
                    $mountedCharNames = @($detail.characters | Where-Object { ([string]$_.tier).ToLower() -ne "minor" } | Select-Object -First 15 | ForEach-Object { [string]$_.name })
                }
                Send-Response $req $res 200 "application/json" (@{
                    ok                    = $true
                    scene_card            = $card
                    suggested_title       = $sugTitle
                    chapter_outline_title = $coTitleFallback
                    mounted_characters    = $mountedCharNames
                } | ConvertTo-Json -Depth 4)
                continue
            }

            # AI Assistant: Propose updated 02_记忆与状态追踪表.md after finishing a chapter (mounts ONLY current + next chapter outline!)
            if ($method -eq "POST" -and $path -eq "/api/projects/propose_tracker_sync") {
                $body = Read-RequestJson $req
                $llm = Resolve-LLMRequest $body
                $provider = $llm.Provider; $cfg = $llm.Cfg; $model = $llm.Model

                $bookId = [string]$body.book_id
                $loc = Resolve-BookDir -BookId $bookId -PreferArchived $false
                $detail = Get-ProjectDetail -BookId $bookId
                $coCtx = Get-ActiveChapterOutlineContext -Detail $detail -VolumeName ([string]$body.volume) -ChapterOutlineFilename ([string]$body.chapter_outline_filename) -ChapterHint ([string]$body.chapter_title)
                $preferPreBackup = [bool]$body.prefer_pre_chapter_backup
                $auditReport = if ($body.audit_report) { ([string]$body.audit_report).Trim() } else { "" }

                $baseTracker = [string]$detail.tracker
                $usedPreBackup = $false
                $preBackupName = ""
                if ($preferPreBackup -and $body.chapter_title) {
                    $bakDir = Join-Path $loc.Dir "_backups"
                    if (Test-Path $bakDir) {
                        $chapBase = (([string]$body.chapter_title) -replace '\.md$', '').Trim()
                        $exactTag = Sanitize-Id ("before_" + $chapBase)
                        if ($exactTag.Length -gt 36) { $exactTag = $exactTag.Substring(0, 36) }
                        $matchBak = @(Get-ChildItem -Path $bakDir -Filter ("tracker_*__" + $exactTag + ".md") -File -ErrorAction SilentlyContinue | Sort-Object Name -Descending | Select-Object -First 1)
                        if ($matchBak.Count -eq 0 -and $chapBase -match '^(第0*\d+章)') {
                            $chapNumPrefix = Sanitize-Id ("before_" + $Matches[1])
                            $matchBak = @(Get-ChildItem -Path $bakDir -Filter ("tracker_*__" + $chapNumPrefix + "*.md") -File -ErrorAction SilentlyContinue | Sort-Object Name -Descending | Select-Object -First 1)
                        }
                        if ($matchBak.Count -gt 0) {
                            $candTxt = Read-TextSafe $matchBak[0].FullName
                            if ($candTxt.Trim()) {
                                $baseTracker = $candTxt
                                $usedPreBackup = $true
                                $preBackupName = $matchBak[0].Name
                            }
                        }
                    }
                }

                $chapMatchBlob = ([string]$body.chapter_content) + "`n" + $(if ($coCtx.Current) { [string]$coCtx.Current.content } else { "" })
                $existingCharsSummary = @()
                foreach ($ch in @($detail.characters)) {
                    if (-not $ch -or -not $ch.id) { continue }
                    $isCore = ([string]$ch.tier).ToLower() -ne "minor"
                    $bName = Get-CharacterBaseName ([string]$ch.name)
                    $mentioned = ($bName -and $bName.Length -ge 2 -and $chapMatchBlob.Contains($bName))
                    if ($isCore -or $mentioned) {
                        $tTag = if ($isCore) { "core" } else { "minor" }
                        $curStageTxt = Extract-CharacterStageSection ([string]$ch.content)
                        if ($curStageTxt) {
                            $indentedCurStage = (($curStageTxt -split "`r?`n") | ForEach-Object { "  $_" }) -join "`n"
                            $existingCharsSummary += "- id=$($ch.id) | name=$($ch.name) | role=$($ch.role) | tier=$tTag`n  现有【当前阶段状态】：`n$indentedCurStage"
                        } else {
                            $existingCharsSummary += "- id=$($ch.id) | name=$($ch.name) | role=$($ch.role) | tier=$tTag`n  现有【当前阶段状态】：（暂无）"
                        }
                    }
                }
                $charsListTxt = if ($existingCharsSummary.Count -gt 0) { ($existingCharsSummary | Select-Object -First 40) -join "`n" } else { "（暂无角色卡）" }

                $charTpl = Get-BookCharacterTemplate -BookDir $loc.Dir
                $sys = "你是小说记忆状态管理员。职责是把最新章节正文发生的事实，压缩更新到固定体量的【热态记忆追踪表】（控制在 800~1800 字，即使连载上百章也不得膨胀堆积）。`n" +
                       "核心原则：`n" +
                       "1. 100%忠于正文已发生事实，不脑补未写情节；`n" +
                       "2. 严格防膨胀（覆盖而非追加）：`n" +
                       "   - ## 1. 当前进度与局面（≤150字，覆盖更新当前卷/章进度、当前时间与主矛盾，绝不记逐章流水账）`n" +
                       "   - ## 2. 活跃角色当前态（Markdown表格：角色 | 当前位置/身份 | 关系水位与心态 | 持有物/伤势/隐秘；只保留当前活跃角色，长期退场或一次性路人移除）`n" +
                       "   - ## 3. 活跃伏笔账本（Markdown表格：ID | 伏笔内容 | 埋设章 | 进度 | 触发/回收条件；仅保留未回收伏笔！本章已回收完结的伏笔直接从本表删除，绝不留存已回收行）`n" +
                       "   - ## 4. 上章定格与下章衔接（≤180字，覆盖更新为两条：* **上章收尾定格**：60~100字纯事实画面与悬念；* **下章推进焦点**：对照下章细纲写60~100字待推进增量）`n" +
                       "3. 在完整 Markdown 追踪表末尾，可附带以下两段机器解析标记（无额外解释，不加代码块）：`n" +
                       "<<<ARCHIVE_LINE>>>`n" +
                       "（单行冷归档摘要：如『第012章《标题》：关键进展简述；已回收伏笔：F02』）`n" +
                       "<<<CHAR_UPDATES>>>`n" +
                       "（仅当本章发生『角色阶段跃迁/身份曝光/关系水位质变/外形或成长变化/不可逆身体状态与印记变化/核心诉求转向』或『有姓名且有具体戏份的新角色首次登场』时才输出条目；单场临时换衣或常规微波动无需更新，一次性无名路人无需建卡，无变化写『无』！`n" +
                       "★ 执行 update_stage 时铁律：严格对照下方该角色『现有【当前阶段状态】』与【本书角色卡模板】，完整保留全部子字段行——仅修改本章实际发生变化的字段，未变化的字段（如身高/三围/已有印记/常服风格等）必须原样继承保留，严禁漏删旧字段或揉成无结构散文！新建角色卡 CONTENT 严格套用本书角色卡模板；格式：）`n" +
                       "<<<CHAR_ITEM>>>`n<<<ACTION>>>update_stage 或 create`n<<<ID>>>已有角色id或新英文下划线id`n<<<NAME>>>角色名`n<<<ROLE>>>定位（create必填）`n<<<TIER>>>core（常驻核心）或 minor（短时/阶段配角，create选填）`n<<<STAGE>>>更新后的完整【当前阶段状态】字段内容（update_stage必填，保留全部字段、原样继承未变项、仅改变化项，无需重复写『【当前阶段状态】』标题）`n<<<CONTENT>>>按本书角色卡模板填写的完整角色卡（create必填）`n<<<END_CHAR_ITEM>>>`n`n=== 本书角色卡模板（新建及字段对齐基准） ===`n$charTpl"
                if ($auditReport) {
                    $sys += "`n4. 【脏记忆清洗】：结合下方审查报告，一并清除旧表中混入的吃书错误状态，以圣经与修正后正文为准。"
                }
                $usrParts = @()
                if ($detail.bible) { $usrParts += "=== 设定圣经 ===`n$($detail.bible)" }
                $usrParts += "=== 当前已有角色卡与现有【当前阶段状态】（避免重复建卡，更新时原样继承未变化字段） ===`n$charsListTxt"
                if ($coCtx.Current) {
                    $usrParts += "=== 本章细纲《$($coCtx.Current.title)》 ===`n$($coCtx.Current.content)"
                    if ($coCtx.Next) {
                        $usrParts += "=== 下一章细纲《$($coCtx.Next.title)》 ===`n$($coCtx.Next.content)"
                    }
                } elseif ($coCtx.LegacyVolumeOutline) {
                    $usrParts += "=== 当前卷《$($coCtx.VolumeName)》细纲 ===`n$($coCtx.LegacyVolumeOutline)"
                }
                if ($auditReport) { $usrParts += "=== 本章防吃书审查报告 ===`n$auditReport" }
                $baseLabel = if ($usedPreBackup) { "=== 本章前干净追踪表快照 ===" } else { "=== 旧版追踪表 ===" }
                $usrParts += "$baseLabel`n$baseTracker"
                $usrParts += "=== 最新章节正文【$([string]$body.chapter_title)】 ===`n$([string]$body.chapter_content)"
                $rawProposed = Invoke-LLMOnce -System $sys -User ($usrParts -join "`n`n") -Model $model -Temp 0.2 -ApiBase $cfg.ApiBase -ApiKey $cfg.ApiKey -RequiresKey $cfg.RequiresKey -Provider $provider -TaskId ([string]$body.task_id) -Stage "sync"
                $parsedSync = Parse-TrackerSyncExtras $rawProposed
                Send-Response $req $res 200 "application/json" (@{
                    ok               = $true
                    old_tracker      = $detail.tracker
                    used_pre_backup  = $usedPreBackup
                    pre_backup_name  = $preBackupName
                    proposed_tracker = $parsedSync.tracker
                    archive_line     = $parsedSync.archive_line
                    char_updates     = $parsedSync.char_updates
                } | ConvertTo-Json -Depth 6)
                continue
            }

            # --- WORLDBUILDING Q&A & BIBLE CHECK ENDPOINTS ---
            if ($method -eq "GET" -and $path -eq "/api/worldbuild/history") {
                $q = Get-QueryMap $req
                $bookId = [string]$q["book_id"]
                if (-not $bookId) {
                    Send-Response $req $res 200 "application/json" '{"ok":true,"active_session_id":"","sessions":[],"messages":[]}'
                    continue
                }
                $preferArch = ($q["archived"] -eq "1" -or $q["archived"] -eq "true")
                $store = Get-WorldbuildStore -BookId $bookId -PreferArchived $preferArch
                $sessions = @($store.sessions)
                $actId = [string]$store.active_session_id
                $actSess = $sessions | Where-Object { $_.id -eq $actId } | Select-Object -First 1
                $actMsgs = @()
                if ($actSess -and $null -ne $actSess.messages) { $actMsgs = @($actSess.messages) }
                Send-Response $req $res 200 "application/json" (@{
                    ok                = $true
                    active_session_id = $actId
                    sessions          = @($sessions)
                    messages          = @($actMsgs)
                } | ConvertTo-Json -Depth 8)
                continue
            }

            if ($method -eq "POST" -and $path -eq "/api/worldbuild/save_history") {
                $body = Read-RequestJson $req
                $bookId = [string]$body.book_id
                if (-not $bookId) { throw "缺少作品 ID" }
                if ($null -ne $body.sessions) {
                    $saved = Save-WorldbuildStore -BookId $bookId -Sessions $body.sessions -ActiveSessionId ([string]$body.active_session_id)
                    Send-Response $req $res 200 "application/json" (@{ ok = $true; active_session_id = $saved.active_session_id; count = @($saved.sessions).Count } | ConvertTo-Json)
                } else {
                    $up = Upsert-WorldbuildSession -BookId $bookId -SessionId ([string]$body.session_id) -Title ([string]$body.title) -Focus ([string]$body.focus) -Messages $body.messages
                    Send-Response $req $res 200 "application/json" (@{ ok = $true; session_id = $up.id; title = $up.title } | ConvertTo-Json)
                }
                continue
            }

            if ($method -eq "POST" -and $path -eq "/api/worldbuild/chat_stream") {
                $body = Read-RequestJson $req
                $llm = Resolve-LLMRequest $body
                $provider = $llm.Provider; $cfg = $llm.Cfg; $model = $llm.Model
                $temp = if ($null -ne $body.temp) { [double]$body.temp } else { 0.75 }
                $bookId = [string]$body.book_id
                $focus = if ($body.focus) { [string]$body.focus } else { "worldbuild" }

                $focusGuide = switch ($focus) {
                    "bible"       { "当前重心：《00_设定圣经》（静态宪法）——只聊不会随剧情过期的内容：世界规则与代价、核心人物极简定位与关系触发条件（详细外貌口癖微动作与配角归独立角色卡，不重复堆进圣经）、核心悬念客观真相本身（不写死当前谁知情/何时曝光）与叙事硬禁忌。" }
                    "outline"     { "当前重心：《01_全书总纲与分卷计划》——帮作者理顺全书终局，并把每一卷统一拆成 5 个标准项：舞台、核心冲突、节点序列（按递进节点列出整卷发展进程，一个节点可由多章组成）、伏笔埋设与回收（F01~Fxx）、卷末钩子。" }
                    "volume_plan" { "当前重心：规划当前卷的独立卷纲（_volume_plan.md）——聚焦本卷发展阶段脉络（起承转合、每阶段可跨多章）、本卷伏笔规划池（F01~Fxx）、主要角色情感与关系弧光、卷末硬钩子，不展开逐章微动作。" }
                    "vol_outline" { "当前重心：打磨当前卷的逐章细纲——按作者想要的情绪张力、桥段和节奏，结合现有圣经、独立卷纲、追踪表活跃伏笔与角色卡，帮他把单章或连续几章细纲落到实处（信息差、伏笔、反OOC禁区、动作链、收尾钩）。" }
                    "tracker"     { "当前重心：《02_记忆与状态追踪表》——对齐开篇时间线、活跃角色状态与初始伏笔账本。" }
                    default       { "当前重心：自然共创小说骨架——跟着作者的灵感节奏，把想法逐步打磨成可落地的圣经、分卷路线图、独立卷纲、逐章细纲与开篇记忆表。" }
                }

                $editorRules = "你是与作者并肩打磨作品的资深小说策划编辑。像真正懂故事的同行一样自然对话，不要机械套问卷模板。`n" +
                               "协作风格：`n" +
                               "1. 紧跟作者当下想聊或想改的点：他在发散灵感就一起头脑风暴，他在扣某几章的章纲就直接帮他写出高密度、有画面感、符合他要的效果的章纲方案或改法（若本轮挂载了本书自定义章纲/角色卡模板，严格对齐该模板字段）；`n" +
                               "2. 像好编辑一样敏锐把关：发现动机硬伤、信息差穿帮、节奏拖沓、伏笔断线或人设容易 OOC 时直说并给更出彩的解法，绝不盲目顺从敷衍；`n" +
                               "3. 【事实基准与防幻觉铁律】：上方标注『【磁盘实况】』的《设定圣经》《全书总纲》《核心角色卡》《目录总览》《记忆追踪表》以及本轮按需展开的章纲/正文/配角卡是本书**最新唯一事实基准**；若旧聊天记录与磁盘实况冲突，**一律以磁盘实况为准**！未展开全文的章节严禁脑补，直接请作者点出章号即可自动读取；`n" +
                               "4. 对话自然推进：根据当前讨论深度，顺手补问 1~3 个最关键的未定节点；`n" +
                               "5. 不越俎代庖直接写整章小说正文；当某部分设定或几章细纲已经聊扎实，顺口提醒作者可直接用右侧沉淀按钮入库即可。"

                $sysParts = @($editorRules)
                $wbCtxSummary = ""
                $wbDynamicBlocks = @()
                if ($bookId) {
                    try {
                        $wbCtx = Build-WorldbuildContext -BookId $bookId -VolumeName ([string]$body.volume) -Focus $focus -FocusGuide $focusGuide -Messages $body.messages -CharacterIds $body.character_ids
                        foreach ($blk in @($wbCtx.StaticBlocks)) {
                            if ($blk) { $sysParts += $blk }
                        }
                        $wbDynamicBlocks = @($wbCtx.DynamicBlocks | Where-Object { $_ })
                        $wbCtxSummary = [string]$wbCtx.Summary
                    } catch {
                        Write-ServerLog "WARN" "Build-WorldbuildContext 失败 ($bookId): $($_.Exception.Message)"
                    }
                } else {
                    $sysParts += $focusGuide
                }

                $chatMsgs = @(@{ role = "system"; content = ($sysParts -join "`n`n") })
                $rawHist = @()
                foreach ($m in @($body.messages)) {
                    if ($m -and ($m.role -eq "user" -or $m.role -eq "assistant") -and $m.content) {
                        $item = @{ role = [string]$m.role; content = [string]$m.content }
                        $chatMsgs += @{ role = [string]$m.role; content = [string]$m.content }
                        $rawHist += $item
                    }
                }
                if ($rawHist.Count -eq 0) {
                    throw "对话消息不能为空"
                }
                if ($wbDynamicBlocks.Count -gt 0) {
                    for ($ci = $chatMsgs.Count - 1; $ci -ge 1; $ci--) {
                        if ($chatMsgs[$ci].role -eq "user") {
                            $chatMsgs[$ci] = @{
                                role    = "user"
                                content = ($chatMsgs[$ci].content + "`n`n---【系统按需附加·本轮上下文】---`n" + ($wbDynamicBlocks -join "`n`n"))
                            }
                            break
                        }
                    }
                }

                $res.StatusCode = 200
                $res.ContentType = "text/event-stream; charset=utf-8"
                $res.Headers.Add("Cache-Control", "no-cache")
                Add-LocalCorsHeader $req $res
                $res.SendChunked = $true
                $outStream = $res.OutputStream

                try {
                    $stageMsg = if ($wbCtxSummary) { "架构师思考中…（已挂载：$wbCtxSummary）" } else { "世界观架构师思考中..." }
                    Write-SseEvent $outStream "stage" @{ stage = "chat"; message = $stageMsg; context_summary = $wbCtxSummary }
                    $reply = Invoke-LLMChatStream -Messages $chatMsgs -Model $model -Temp $temp -ApiBase $cfg.ApiBase -ApiKey $cfg.ApiKey -RequiresKey $cfg.RequiresKey -Provider $provider -Stage "chat" -OutStream $outStream
                    $saveErr = ""
                    $savedSid = [string]$body.session_id
                    $savedTitle = [string]$body.session_title
                    if ($bookId -and $reply) {
                        $rawHist += @{ role = "assistant"; content = $reply }
                        try {
                            $up = Upsert-WorldbuildSession -BookId $bookId -SessionId $savedSid -Title $savedTitle -Focus $focus -Messages $rawHist
                            $savedSid = $up.id
                            $savedTitle = $up.title
                        } catch {
                            $saveErr = $_.Exception.Message
                            Write-ServerLog "WARN" "chat_stream 历史保存失败 ($bookId): $saveErr"
                        }
                    }
                    Write-SseEvent $outStream "done" @{ ok = $true; reply = $reply; session_id = $savedSid; session_title = $savedTitle; save_error = $saveErr; context_summary = $wbCtxSummary }
                } catch {
                    if ($_.Exception.Message -ne "__CLIENT_ABORTED__") {
                        try { Write-SseEvent $outStream "error" @{ ok = $false; error = $_.Exception.Message } } catch {}
                    }
                } finally {
                    try { $outStream.Close() } catch {}
                }
                continue
            }

            if ($method -eq "POST" -and $path -eq "/api/worldbuild/synthesize") {
                $body = Read-RequestJson $req
                $llm = Resolve-LLMRequest $body
                $provider = $llm.Provider; $cfg = $llm.Cfg; $model = $llm.Model
                $docType = if ($body.doc_type) { [string]$body.doc_type } else { "bible" }
                $bookId = [string]$body.book_id
                $selectedExcerpt = if ($body.selected_excerpt) { ([string]$body.selected_excerpt).Trim() } else { "" }
                $isFocusedSelection = (-not [string]::IsNullOrWhiteSpace($selectedExcerpt)) -or ([bool]$body.is_focused_selection)
                $transcript = if ($selectedExcerpt) { $selectedExcerpt } else { Format-WorldbuildTranscript $body.messages }
                if (-not $transcript) { throw "待提取的问答内容为空，请先进行问答或勾选/摘录需要提取的特定段落。" }

                $detail = $null
                if ($bookId) {
                    try { $detail = Get-ProjectDetail -BookId $bookId } catch {}
                }
                $charsTxt = Get-CharactersContextText -CharacterIds $body.character_ids -BookId $bookId -IncludeAllIfUnfiltered $true
                $titleHint = if ($detail) { [string]$detail.meta.title } elseif ($body.title) { [string]$body.title } else { "未命名新书" }
                $sourceHeading = if ($isFocusedSelection) {
                    "=== 作者精准选定的【特定对话片段/段落】（请严格只围绕以下精选段落提取增量细节，切勿发散改写未提及内容） ==="
                } else {
                    "=== 世界观问答实录 ==="
                }

                if ($docType -eq "all") {
                    $sys = "你是小说总架构师。根据【世界观问答实录】，输出标准新书建书包（严格使用以下五个标记分段，不加代码块或寒暄）：`n" +
                           "<<<TITLE>>>`n精准书名`n" +
                           "<<<GENRE>>>`n题材与核心基调`n" +
                           "<<<BIBLE>>>`n静态宪法版《00_设定圣经.md》（不写固定剧情时间表、不写死动态年龄/伤势/位置/当前谁知情，也不把大段角色外貌微动作重复堆进圣经——表演细节将自动抽入独立角色卡），包含五节：1.世界观底层规则与代价 2.核心人物极简索引（仅2~4名核心主角，每人1~2行身份定位与核心矛盾） 3.人物行为与关系触发条件（写什么条件下松动或应激，不写死固定剧本） 4.核心悬念的客观真相（只写客观事实本身，当前知情状态归追踪表） 5.全书基调与叙事硬禁忌`n" +
                           "<<<OUTLINE>>>`n结构化的《01_全书总纲与分卷计划.md》，先写『## 全书核心主线与终局』，然后**每一卷（第一卷、第二卷……直到终卷）都必须严格套用以下完全一致的 5 项模板**（尚未细化的卷名后标『（待细化）』，未定项填『待定』或『待细化』，绝不可合并成一段话）：`n## 第X卷：卷名`n* **舞台**：...`n* **核心冲突**：...`n* **节点序列**：`n  1. **节点名**：本节点推进事件与局势/关系变化（一个节点可由多章组成）`n  2. **节点名**：...`n* **伏笔埋设与回收**：...（带 F01~Fxx 编号）`n* **卷末钩子**：...`n" +
                           "<<<TRACKER>>>`n紧凑热态版《02_记忆与状态追踪表.md》，严格含四节：`n- ## 1. 当前进度与局面（当前卷/时间/开篇主矛盾）`n- ## 2. 活跃角色当前态（Markdown表格：角色 | 当前位置/身份 | 关系水位与心态 | 持有物/伤势/隐秘）`n- ## 3. 活跃伏笔账本（Markdown表格：ID | 伏笔内容 | 埋设章 | 进度 | 触发/回收条件，填入初始 F01~Fxx）`n- ## 4. 上章定格与下章衔接（上章收尾定格 / 下章推进焦点）"
                    $usr = "=== 世界观问答实录 ===`n$transcript"
                    if ($charsTxt) { $usr += "`n`n=== 参考角色卡 ===`n$charsTxt" }
                    $raw = Invoke-LLMOnce -System $sys -User $usr -Model $model -Temp 0.4 -ApiBase $cfg.ApiBase -ApiKey $cfg.ApiKey -RequiresKey $cfg.RequiresKey -Provider $provider -MaxTokens 6144 -TaskId ([string]$body.task_id)
                    $cleanRaw = Clean-MarkdownFence $raw

                    $outTitle   = Extract-TagBlock $cleanRaw "TITLE"
                    $outGenre   = Extract-TagBlock $cleanRaw "GENRE"
                    $outBible   = Clean-MarkdownFence (Extract-TagBlock $cleanRaw "BIBLE")
                    $outOutline = Clean-MarkdownFence (Extract-TagBlock $cleanRaw "OUTLINE")
                    $outTracker = Clean-MarkdownFence (Extract-TagBlock $cleanRaw "TRACKER")
                    if (-not $outBible) { $outBible = $cleanRaw }
                    if (-not $outTitle) { $outTitle = $titleHint }

                    Send-Response $req $res 200 "application/json" (@{
                        ok      = $true
                        title   = $outTitle
                        genre   = $outGenre
                        bible   = $outBible
                        outline = $outOutline
                        tracker = $outTracker
                    } | ConvertTo-Json -Depth 4)
                    continue
                }

                # When synthesizing vol_outline from Worldbuilding Q&A, perform TARGET-RANGE INCREMENTAL UPDATE of per-chapter outlines!
                # NEVER re-extract from Chapter 1 to the end — preserve all existing detailed chapter outlines outside [startChap..endChap] untouched!
                if ($docType -eq "vol_outline") {
                    if (-not $bookId) { throw "请先选择或创建一本作品再增量更新逐章细纲。" }
                    $loc = Resolve-BookDir -BookId $bookId -PreferArchived $false
                    if ($loc.Archived) { throw "当前作品已归档只读: $($loc.Id)" }
                    $volResolved = Resolve-SafeVolumeDir -BookDir $loc.Dir -Volume ([string]$body.volume) -CreateIfMissing $true
                    $targetVolName = $volResolved.Name
                    $coDir = Join-Path $volResolved.Dir "_outlines"
                    if (-not (Test-Path $coDir)) { New-Item -ItemType Directory -Path $coDir -Force | Out-Null }

                    $vInfoSyn = Get-VolumeOutlineText -Detail $detail -VolumeName $targetVolName
                    $allCosSyn = @()
                    if ($vInfoSyn.Volume -and $null -ne $vInfoSyn.Volume.chapter_outlines) { $allCosSyn = @($vInfoSyn.Volume.chapter_outlines) }

                    $startChap = if ($body.start_chapter -and [int]$body.start_chapter -gt 0) { [int]$body.start_chapter } else { 0 }
                    $endChap = if ($body.end_chapter -and [int]$body.end_chapter -gt 0) { [int]$body.end_chapter } else { 0 }
                    if ($startChap -gt 0 -and $endChap -gt 0 -and $endChap -lt $startChap) {
                        $tmpC = $startChap; $startChap = $endChap; $endChap = $tmpC
                    }
                    # If user only specified start_chapter (end blank), check if transcript mentions explicit chapter numbers; otherwise default to startChap..
                    $hasRangeCap = ($startChap -gt 0 -and $endChap -gt 0)
                    $fallbackStart = if ($startChap -gt 0) { $startChap } else {
                        $mNum = Get-ChapterNumberFromText $transcript
                        if ($mNum -gt 0) { $mNum } elseif ($allCosSyn.Count -gt 0) {
                            $mx = ($allCosSyn | ForEach-Object { [int]$_.chapter_num } | Measure-Object -Maximum).Maximum
                            if ($mx -gt 0) { [int]$mx + 1 } else { 1 }
                        } else { 1 }
                    }

                    # Load ONLY existing outlines inside the target range (+ immediate prev/next boundary chapters as read-only anchors)
                    $existingInRange = @()
                    $prevAnchor = $null
                    $nextAnchor = $null
                    if ($allCosSyn.Count -gt 0) {
                        if ($hasRangeCap) {
                            $existingInRange = @($allCosSyn | Where-Object { $_.chapter_num -ge $startChap -and $_.chapter_num -le $endChap })
                            $prevAnchor = $allCosSyn | Where-Object { $_.chapter_num -gt 0 -and $_.chapter_num -lt $startChap } | Select-Object -Last 1
                            $nextAnchor = $allCosSyn | Where-Object { $_.chapter_num -gt $endChap } | Select-Object -First 1
                        } elseif ($startChap -gt 0) {
                            $existingInRange = @($allCosSyn | Where-Object { $_.chapter_num -ge $startChap } | Select-Object -First 6)
                            $prevAnchor = $allCosSyn | Where-Object { $_.chapter_num -gt 0 -and $_.chapter_num -lt $startChap } | Select-Object -Last 1
                        } else {
                            # Auto-detect mentioned chapter numbers in transcript so we feed their existing detailed outlines for lossless merge!
                            $mentionedNums = @()
                            foreach ($m in [regex]::Matches($transcript, '第\s*([0-9]+|[零〇一二两三四五六七八九十百]+)\s*章')) {
                                $nVal = Get-ChapterNumberFromText $m.Value
                                if ($nVal -gt 0 -and $mentionedNums -notcontains $nVal) { $mentionedNums += $nVal }
                            }
                            if ($mentionedNums.Count -gt 0) {
                                $existingInRange = @($allCosSyn | Where-Object { $mentionedNums -contains $_.chapter_num })
                                $minM = ($mentionedNums | Measure-Object -Minimum).Minimum
                                $maxM = ($mentionedNums | Measure-Object -Maximum).Maximum
                                $prevAnchor = $allCosSyn | Where-Object { $_.chapter_num -gt 0 -and $_.chapter_num -lt $minM } | Select-Object -Last 1
                                $nextAnchor = $allCosSyn | Where-Object { $_.chapter_num -gt $maxM } | Select-Object -First 1
                            } else {
                                $prevAnchor = $allCosSyn | Select-Object -Last 1
                            }
                        }
                    }

                    $rangeRule = if ($hasRangeCap) {
                        "【硬性范围锁定】：本次【仅允许提取并更新 第$('{0:D3}' -f $startChap)章 至 第$('{0:D3}' -f $endChap)章】（共 $($endChap - $startChap + 1) 章）！严禁从头重抽或输出范围之外的任何章节！"
                    } elseif ($startChap -gt 0) {
                        "【起始范围锁定】：仅提取并更新从 第$('{0:D3}' -f $startChap)章 起在下方对话片段中实际讨论到的章节，严禁重抽第$('{0:D3}' -f $startChap)章之前的已有章节！"
                    } else {
                        "【精准局部增量】：只提取下方对话片段中明确讨论/修订的那几章，严禁从第001章开始把整卷全部从头重抽一遍！"
                    }

                    $outlineTpl = Get-BookOutlineTemplate -BookDir $loc.Dir
                    $sys = "你是小说逐章细纲定向更新专家。读取目标范围现有章纲 + 作者选定对话片段 + 设定/角色卡/热态追踪表，仅对目标范围章节执行精准改写或新增，绝不重抽范围外章节。`n$rangeRule`n" +
                           "原则：`n" +
                           "1. 该改彻底改，未改保密度：新对话要求修改/推翻的桥段果断重写；未要求改动且仍有效的细纲细节完整保留，不稀释；`n" +
                           "2. 前后只读衔接章仅作时间线与防抢跑参考，勿重新输出；`n" +
                           "3. 严格套用下方【本书章纲模板】全部栏目，尤其落死【信息差与意图】【伏笔调度（对接追踪表伏笔ID）】【反OOC禁区】【关键动作链】【本章不可逆变化】；标题4~8字；`n" +
                           "4. 每章以 <<<CHAPTER>>> 分隔（不加代码块）：`n<<<CHAPTER>>>`nFILENAME: 第$('{0:D3}' -f $fallbackStart)章_四到八字章名`nCONTENT:`n（完整单章细纲正文）`n`n=== 本书章纲模板 ===`n$outlineTpl"

                    $usrParts = @()
                    if ($detail -and $detail.bible) { $usrParts += "=== 设定圣经 ===`n$($detail.bible)" }
                    if ($detail -and $detail.outline) { $usrParts += "=== 全书总纲与分卷路线图 ===`n$($detail.outline)" }
                    if ($vInfoSyn.Volume -and $vInfoSyn.Volume.volume_plan -and ([string]$vInfoSyn.Volume.volume_plan).Trim()) {
                        $usrParts += "=== 当前卷《$targetVolName》独立卷纲（_volume_plan.md · 必须严格对齐本卷脉络与伏笔池） ===`n$(([string]$vInfoSyn.Volume.volume_plan).Trim())"
                    }
                    if ($detail -and $detail.tracker) { $usrParts += "=== 当前热态记忆与伏笔账本（务必对齐活跃伏笔ID与当前状态） ===`n$($detail.tracker)" }
                    if ($charsTxt) { $usrParts += "=== 本书角色卡（恒定底座与反OOC参考） ===`n$charsTxt" }
                    if ($prevAnchor) { $usrParts += "=== 前序紧邻章纲《$($prevAnchor.title)》（只读衔接锚点，勿重新输出） ===`n$($prevAnchor.content)" }
                    if ($existingInRange.Count -gt 0) {
                        $exBlocks = ($existingInRange | ForEach-Object { "--- 目标范围现有章纲：$($_.title) ---`n$($_.content.Trim())" }) -join "`n`n"
                        $usrParts += "=== 目标范围内【现有章纲】（未改动细节保留原密度，不稀释） ===`n$exBlocks"
                    }
                    if ($nextAnchor) { $usrParts += "=== 后续紧邻章纲《$($nextAnchor.title)》（只读防抢跑边界，勿重新输出） ===`n$($nextAnchor.content)" }
                    $usrParts += "$sourceHeading`n$transcript"

                    $rawOut = Invoke-LLMOnce -System $sys -User ($usrParts -join "`n`n") -Model $model -Temp 0.3 -ApiBase $cfg.ApiBase -ApiKey $cfg.ApiKey -RequiresKey $cfg.RequiresKey -Provider $provider -MaxTokens 8192 -TaskId ([string]$body.task_id)
                    $parsedItems = @(Split-MarkdownIntoChapterOutlines -RawMd $rawOut -FallbackStartNum $fallbackStart)

                    # Hard backend range guard: strictly protect all chapters outside [startChap..endChap]!
                    $skippedOutRange = @()
                    if ($hasRangeCap) {
                        $filtered = @()
                        foreach ($it in $parsedItems) {
                            if ($it.chapter_num -ge $startChap -and $it.chapter_num -le $endChap) {
                                $filtered += $it
                            } else {
                                $skippedOutRange += $it.filename
                            }
                        }
                        $parsedItems = $filtered
                    } elseif ($startChap -gt 0) {
                        $filtered = @()
                        foreach ($it in $parsedItems) {
                            if ($it.chapter_num -ge $startChap) {
                                $filtered += $it
                            } else {
                                $skippedOutRange += $it.filename
                            }
                        }
                        $parsedItems = $filtered
                    }

                    if ($parsedItems.Count -eq 0) {
                        throw "未能在目标范围内提取出可解析的逐章细纲（请确认选中的对话片段包含对应章节内容，或检查起止章号）。"
                    }

                    # If updating a single chapter and preview_single is requested (default true when 1 chapter!), return Diff preview so user verifies zero dilution before saving!
                    $previewSingle = if ($null -ne $body.preview_single) { [bool]$body.preview_single } else { $true }
                    if ($previewSingle -and $parsedItems.Count -eq 1) {
                        $only = $parsedItems[0]
                        $matchOld = $allCosSyn | Where-Object { $_.chapter_num -eq $only.chapter_num -or $_.filename -eq $only.filename } | Select-Object -First 1
                        Send-Response $req $res 200 "application/json" (@{
                            ok                = $true
                            doc_type          = "chap_outline"
                            saved_batch       = $false
                            single_diff       = $true
                            volume            = $targetVolName
                            chapter_num       = $only.chapter_num
                            filename          = $only.filename
                            old_filename      = $(if ($matchOld) { [string]$matchOld.filename } else { "" })
                            old_content       = $(if ($matchOld) { [string]$matchOld.content } else { "" })
                            proposed_content  = $only.content
                            skipped_out_range = $skippedOutRange
                        } | ConvertTo-Json -Depth 5)
                        continue
                    }

                    $writtenFiles = @()
                    $bakDir = Join-Path $loc.Dir "_backups"
                    foreach ($it in $parsedItems) {
                        $prefix = ("第{0:D3}章" -f [int]$it.chapter_num)
                        Get-ChildItem -Path $coDir -Filter "${prefix}*.md" -File -ErrorAction SilentlyContinue | ForEach-Object {
                            if (-not (Test-Path $bakDir)) { New-Item -ItemType Directory -Path $bakDir -Force | Out-Null }
                            Copy-Item $_.FullName (Join-Path $bakDir ("outline_bak_" + (Get-Date -Format "yyyyMMdd_HHmmss") + "__" + $_.Name)) -Force -ErrorAction SilentlyContinue
                            if ($_.Name -ne $it.filename) { Remove-Item $_.FullName -Force -ErrorAction SilentlyContinue }
                        }
                        Write-TextSafe (Join-Path $coDir $it.filename) $it.content
                        $writtenFiles += $it.filename
                    }
                    Send-Response $req $res 200 "application/json" (@{
                        ok                = $true
                        doc_type          = "vol_outline"
                        saved_batch       = $true
                        volume            = $targetVolName
                        count             = $writtenFiles.Count
                        files             = $writtenFiles
                        skipped_out_range = $skippedOutRange
                        focused_selection = $isFocusedSelection
                    } | ConvertTo-Json -Depth 5)
                    continue
                }

                $oldContent = ""
                $targetVolName = ""
                $vpTplSyn = ""
                if ($detail) {
                    if ($docType -eq "bible") { $oldContent = [string]$detail.bible }
                    elseif ($docType -eq "outline") { $oldContent = [string]$detail.outline }
                    elseif ($docType -eq "tracker") { $oldContent = [string]$detail.tracker }
                    elseif ($docType -eq "volume_plan") {
                        $vInfoVp = Get-VolumeOutlineText -Detail $detail -VolumeName ([string]$body.volume)
                        $targetVolName = $vInfoVp.Name
                        $oldContent = if ($vInfoVp.Volume -and $vInfoVp.Volume.volume_plan) { [string]$vInfoVp.Volume.volume_plan } else { "" }
                        $locVp = Resolve-BookDir -BookId $bookId -PreferArchived $false
                        $vpTplSyn = Get-BookVolumePlanTemplate -BookDir $locVp.Dir
                    }
                }

                $docInstruction = switch ($docType) {
                    "outline"     { "目标文档：《01_全书总纲与分卷计划.md》（《$titleHint》）。先保留/整理『## 全书核心主线与终局』，然后**每一卷（第一卷、第二卷、第三卷……所有分卷一视同仁，严禁只有第一卷分点而后续卷合并成一段话！）都必须严格按以下 5 项模板逐卷展开**：`n`n## 第X卷：卷名（尚未展开的卷标『（待细化）』）`n`n* **舞台**：本卷核心空间与环境背景（未定则写『待定。』）`n* **核心冲突**：本卷最核心的矛盾与博弈焦点`n* **节点序列**：按时间递进用编号列表（1. / 2. / 3. ...）写出整卷发展进程，每个节点概括一个阶段事件与关系/局势推进（一个节点可由多章组成，不写逐章微动作；未展开的卷写『待细化。』）`n* **伏笔埋设与回收**：列出本卷埋设、推进或回收的关键伏笔（带 F01~Fxx 编号；未定则写『待细化。』）`n* **卷末钩子**：引向下一卷的收束悬念（未定则写『待定。』）" }
                    "volume_plan" { "目标文档：当前分卷《$targetVolName》的【独立卷纲（_volume_plan.md）】（《$titleHint》）。必须严格套用下方【本书独立卷纲模板】的全部栏目标签：聚焦本卷定位、核心矛盾、分阶段发展脉络（每阶段可跨多章，不写逐章微动作）、本卷伏笔规划池（带 F01~Fxx 编号）、主要角色本卷情感/关系弧光与卷末硬钩子。`n`n=== 本书独立卷纲模板 ===`n$vpTplSyn" }
                    "vol_outline" { "目标文档：当前分卷《$targetVolName》的独立【本卷逐章细纲】（《$titleHint》）。" }
                    "tracker"     { "目标文档：《02_记忆与状态追踪表.md》（《$titleHint》热态滚动表，800~1800字防膨胀）。严格按四节输出：## 1. 当前进度与局面（≤150字） / ## 2. 活跃角色当前态（表：角色 | 当前位置/身份 | 关系水位与心态 | 持有物/伤势/隐秘） / ## 3. 活跃伏笔账本（表：ID | 伏笔内容 | 埋设章 | 进度 | 触发/回收条件，仅留未回收） / ## 4. 上章定格与下章衔接（上章收尾定格 / 下章推进焦点）。" }
                    default       { "目标文档：《00_设定圣经.md》（《$titleHint》静态宪法，绝不写死固定情节时间表或动态年龄/伤势/位置/当前谁知情；单人外貌声纹/口癖微动作/OOC红线与配角明细归独立角色卡，不重复堆进圣经）。包含五节：1.世界观底层规则与代价 2.核心人物极简索引（仅2~4名核心主角，每人1~2行定位与核心矛盾） 3.人物行为与关系触发条件（写规律不写剧本） 4.核心悬念的客观真相本身（只写客观事实） 5.全书基调与叙事硬禁忌。" }
                }

                $sys = "你是小说总策划编辑。$docInstruction`n原则：`n1. 精准增量融合：新对话明确要求修改/推翻的设定果断更新，未提及改动的旧版有效细节完整保留不稀释；`n2. 忠于作者确认的事实，不擅自编造冲突设定；`n3. 结构清晰精炼，只输出纯 Markdown 正文，不加代码块或解释。"
                $usrParts = @()
                if ($oldContent) { $usrParts += "=== 现有旧版文档（未改动细节完整保留） ===`n$oldContent" }
                if ($detail -and $docType -ne "bible" -and $detail.bible) { $usrParts += "=== 设定圣经 ===`n$($detail.bible)" }
                if ($detail -and $docType -ne "tracker" -and $detail.tracker) { $usrParts += "=== 当前热态记忆与伏笔账本 ===`n$($detail.tracker)" }
                if ($detail -and ($docType -eq "vol_outline" -or $docType -eq "volume_plan") -and $detail.outline) { $usrParts += "=== 全书总纲与分卷路线图 ===`n$($detail.outline)" }
                if ($charsTxt) { $usrParts += "=== 角色卡参考 ===`n$charsTxt" }
                $usrParts += "$sourceHeading`n$transcript"
                $rawOut = Invoke-LLMOnce -System $sys -User ($usrParts -join "`n`n") -Model $model -Temp 0.35 -ApiBase $cfg.ApiBase -ApiKey $cfg.ApiKey -RequiresKey $cfg.RequiresKey -Provider $provider -MaxTokens 6144 -TaskId ([string]$body.task_id)
                $proposed = Clean-MarkdownFence $rawOut

                Send-Response $req $res 200 "application/json" (@{
                    ok               = $true
                    doc_type         = $docType
                    volume           = $targetVolName
                    old_content      = $oldContent
                    proposed_content = $proposed
                } | ConvertTo-Json -Depth 4)
                continue
            }

            if ($method -eq "POST" -and $path -eq "/api/bible/check_stream") {
                $body = Read-RequestJson $req
                $llm = Resolve-LLMRequest $body
                $provider = $llm.Provider; $cfg = $llm.Cfg; $model = $llm.Model
                $bookId = [string]$body.book_id
                if (-not $bookId) { throw "请先选定一本作品再执行圣经检查。" }
                $checkType = if ($body.check_type) { [string]$body.check_type } else { "bible_self" }
                $preferArch = [bool]$body.archived
                $detail = Get-ProjectDetail -BookId $bookId -PreferArchived $preferArch
                $vInfo = Get-VolumeOutlineText -Detail $detail -VolumeName ([string]$body.volume)
                $charsTxt = Get-CharactersContextText -CharacterIds $body.character_ids -BookId $bookId -PreferArchived $preferArch -IncludeAllIfUnfiltered $true

                $sys = ""
                $usr = ""
                $stageMsg = ""
                if ($checkType -eq "chapter_against_bible") {
                    $chapTitle = [string]$body.chapter_title
                    $chapContent = [string]$body.chapter_content
                    if (-not $chapContent -and $body.volume -and $body.filename) {
                        $loc = Resolve-BookDir -BookId $bookId -PreferArchived $preferArch
                        $resolvedChap = Resolve-SafeChapterPath -BookDir $loc.Dir -Volume ([string]$body.volume) -Filename ([string]$body.filename)
                        $chapContent = Read-TextSafe $resolvedChap.Path
                        if (-not $chapTitle) { $chapTitle = "$($resolvedChap.Volume)/$($resolvedChap.Filename)" }
                    }
                    if (-not $chapContent.Trim()) { throw "待检章节正文为空，请先生成正文或在下方选择已存章节。" }

                    $coCtx = Get-ActiveChapterOutlineContext -Detail $detail -VolumeName ([string]$body.volume) -ChapterOutlineFilename ([string]$body.chapter_outline_filename) -ChapterHint $(if ($body.filename) { [string]$body.filename } else { $chapTitle })
                    $charsTxt = Get-CharactersContextText -CharacterIds $body.character_ids -BookId $bookId -PreferArchived $preferArch -SceneText ($(if ($coCtx.Current) { $coCtx.Current.content } else { "" }) + "`n" + $chapContent) -IncludeAllIfUnfiltered $true
                    $stageMsg = "正在对照《设定圣经》《本章细纲》、角色卡与《记忆追踪表》核查防吃书与 OOC..."
                    $sys = "你是长篇连载逻辑与一致性审查官。将【待检章节正文】对照设定圣经、角色卡、本章细纲与记忆追踪表核查，严格基于给定文本，不强行挑刺。`n" +
                           "按以下 5 节输出：`n" +
                           "## 1. 总体一致性评级（✅ 通过 / ⚠️ 存在轻微瑕疵 / ❌ 存在吃书硬伤）`n" +
                           "## 2. 🔴 严重吃书与逻辑硬伤（违背世界观/时间线/伤势/位置/物品/信息差错乱，或抢跑下一章；引用原句并指出冲突；无则写『无问题』）`n" +
                           "## 3. 🟡 人设 OOC 与细纲漏拍（角色违背恒定底座或反OOC禁区、情绪跳变断层、遗漏细纲关键动作链或应回收伏笔；无则写『无问题』）`n" +
                           "## 4. 🟢 伏笔与状态核对（本章实际回应/回收了哪条旧伏笔ID、新埋了什么）`n" +
                           "## 5. 🔧 逐段修改指令（仅当第2节或第3节有实质问题时，给出精确到原句/段落的改法，供文笔模型直接执行重写；若均无问题则写『无需修改』）"
                    $usrParts = @(
                        "=== 本书《00_设定圣经》 ===`n$($detail.bible)"
                    )
                    if ($coCtx.Current) {
                        $usrParts += "=== 本章独立细纲《$($coCtx.Current.title)》 ===`n$($coCtx.Current.content)"
                        if ($coCtx.Next) { $usrParts += "=== 下一章边界（检查是否抢跑越界）：《$($coCtx.Next.title)》 ===" }
                    } elseif ($vInfo.Content) {
                        $usrParts += "=== 当前卷《$($vInfo.Name)》旧版细纲 ===`n$($vInfo.Content)"
                    }
                    $usrParts += "=== 本书《02_记忆与状态追踪表》 ===`n$($detail.tracker)"
                    if ($charsTxt) { $usrParts += "=== 角色卡设定 ===`n$charsTxt" }
                    $usrParts += "=== 待检章节（$chapTitle） ===`n$chapContent"
                    $usr = $usrParts -join "`n`n"
                } else {
                    $volDirSummary = Get-VolumeChapterDirectorySummary $vInfo.Volume
                    $stageMsg = "正在对《设定圣经》《全书总纲》《本卷逐章章纲目录》《记忆追踪表》执行全书逻辑与一致性体检..."
                    $sys = "你是顶级的长篇小说设定架构审查官（圣经检查专家）。请对本书的《00_设定圣经》《01_全书轻总纲》《本卷逐章章纲目录》《02_记忆与状态追踪表》进行深度逻辑自检与交叉核验。`n请重点检查：`n1. 【世界观内部漏洞】：核心规则、力量/金手指与代价机制是否存在自相矛盾或可被轻易钻空子的致命漏洞；`n2. 【跨文档交叉冲突】：圣经、全书总纲、逐章章纲目录与记忆追踪表之间，是否存在人名、年龄、外貌锚点、物品归属、位置、时间线、分卷剧情或关系进度的前后打架；`n3. 【长篇续写盲区预警】：因为后续写新章将【纯靠圣经+当前单章细纲+记忆状态续写，不读取前文全文】，请特别排查圣经或追踪表中缺失哪些关键状态/锚点会导致后续写崩或吃书；`n4. 【可执行修订清单】：按『🔴 严重冲突』『🟡 逻辑隐患与设定空白』『🟢 优化与精炼建议』分类列出，每条都给出具体可落地的修改建议。"
                    $usrParts = @(
                        "=== 本书《00_设定圣经》 ===`n$($detail.bible)",
                        "=== 本书《01_全书轻总纲》 ===`n$($detail.outline)"
                    )
                    if ($vInfo.Volume -and $vInfo.Volume.volume_plan -and ([string]$vInfo.Volume.volume_plan).Trim()) {
                        $usrParts += "=== 当前卷《$($vInfo.Name)》独立卷纲（_volume_plan.md） ===`n$(([string]$vInfo.Volume.volume_plan).Trim())"
                    }
                    if ($volDirSummary) { $usrParts += "=== 当前卷《$($vInfo.Name)》逐章细纲概览 ===`n$volDirSummary" }
                    $usrParts += "=== 本书《02_记忆与状态追踪表》 ===`n$($detail.tracker)"
                    if ($charsTxt) { $usrParts += "=== 本书专属角色卡 ===`n$charsTxt" }
                    $usr = $usrParts -join "`n`n"
                }

                $res.StatusCode = 200
                $res.ContentType = "text/event-stream; charset=utf-8"
                $res.Headers.Add("Cache-Control", "no-cache")
                Add-LocalCorsHeader $req $res
                $res.SendChunked = $true
                $outStream = $res.OutputStream

                try {
                    Write-SseEvent $outStream "stage" @{ stage = "check"; message = $stageMsg }
                    $report = Invoke-LLMStream -System $sys -User $usr -Model $model -Temp 0.25 -ApiBase $cfg.ApiBase -ApiKey $cfg.ApiKey -RequiresKey $cfg.RequiresKey -Provider $provider -Stage "check" -OutStream $outStream
                    Write-SseEvent $outStream "done" @{ ok = $true; report = $report; check_type = $checkType }
                } catch {
                    if ($_.Exception.Message -ne "__CLIENT_ABORTED__") {
                        try { Write-SseEvent $outStream "error" @{ ok = $false; error = $_.Exception.Message } } catch {}
                    }
                } finally {
                    try { $outStream.Close() } catch {}
                }
                continue
            }

            if ($method -eq "POST" -and $path -eq "/api/bible/propose_fix") {
                $body = Read-RequestJson $req
                $llm = Resolve-LLMRequest $body
                $provider = $llm.Provider; $cfg = $llm.Cfg; $model = $llm.Model
                $bookId = [string]$body.book_id
                $docType = if ($body.doc_type) { [string]$body.doc_type } else { "bible" }
                $auditReport = [string]$body.audit_report
                if (-not $bookId -or -not $auditReport.Trim()) { throw "缺少作品 ID 或圣经检查报告" }

                $detail = Get-ProjectDetail -BookId $bookId
                $targetVolName = ""
                if ($docType -eq "volume_plan") {
                    $vInfo = Get-VolumeOutlineText -Detail $detail -VolumeName ([string]$body.volume)
                    $targetVolName = $vInfo.Name
                    $oldContent = if ($vInfo.Volume -and $vInfo.Volume.volume_plan) { [string]$vInfo.Volume.volume_plan } else { "" }
                    $docTitle = "当前卷《$targetVolName》独立卷纲 (_volume_plan.md)"
                } elseif ($docType -eq "vol_outline") {
                    $vInfo = Get-VolumeOutlineText -Detail $detail -VolumeName ([string]$body.volume)
                    $targetVolName = $vInfo.Name
                    $oldContent = $vInfo.Content
                    $docTitle = "当前卷《$targetVolName》细纲"
                } else {
                    $oldContent = switch ($docType) {
                        "outline" { [string]$detail.outline }
                        "tracker" { [string]$detail.tracker }
                        default   { [string]$detail.bible }
                    }
                    $docTitle = switch ($docType) {
                        "outline" { "01_全书总纲与分卷计划.md" }
                        "tracker" { "02_记忆与状态追踪表.md" }
                        default   { "00_设定圣经.md" }
                    }
                }

                $sys = "你是严谨的小说设定修订编辑。请根据【圣经检查报告】中指出的冲突与改进建议，对【旧版《$docTitle》】进行精准修订。`n要求：`n1. 严格保留原有 Markdown 结构与未被报告指出问题的有效设定，绝不随意删减原有核心设定；`n2. 精准修正报告中涉及本文件的冲突、补齐缺失的防吃书锚点；`n3. 只输出修订后的完整 Markdown 内容，不要加代码块包裹或多余解释。"
                $usr = "=== 旧版《$docTitle》 ===`n$oldContent`n`n=== 圣经检查报告 ===`n$auditReport"
                $rawFixed = Invoke-LLMOnce -System $sys -User $usr -Model $model -Temp 0.3 -ApiBase $cfg.ApiBase -ApiKey $cfg.ApiKey -RequiresKey $cfg.RequiresKey -Provider $provider -MaxTokens 6144 -TaskId ([string]$body.task_id)
                $proposed = Clean-MarkdownFence $rawFixed

                Send-Response $req $res 200 "application/json" (@{
                    ok               = $true
                    doc_type         = $docType
                    volume           = $targetVolName
                    old_content      = $oldContent
                    proposed_content = $proposed
                } | ConvertTo-Json -Depth 4)
                continue
            }

            if ($method -eq "POST" -and $path -eq "/api/chapter/propose_fix") {
                $body = Read-RequestJson $req
                $llm = Resolve-LLMRequest $body
                $provider = $llm.Provider; $cfg = $llm.Cfg; $model = $llm.Model
                $bookId = [string]$body.book_id
                $auditReport = ([string]$body.audit_report).Trim()
                if (-not $bookId -or -not $auditReport) { throw "缺少作品 ID 或防吃书抽检报告" }

                $loc = Resolve-BookDir -BookId $bookId -PreferArchived $false
                if ($loc.Archived) { throw "当前作品已归档只读，请先恢复连载后再修正章节正文: $($loc.Id)" }
                $detail = Get-ProjectDetail -BookId $bookId
                $volOut = ([string]$body.volume).Trim()
                $fnOut = ([string]$body.filename).Trim()
                $chapTitle = ([string]$body.chapter_title).Trim()
                $chapContent = [string]$body.chapter_content

                if (-not $chapContent.Trim() -and $volOut -and $fnOut) {
                    $resolvedChap = Resolve-SafeChapterPath -BookDir $loc.Dir -Volume $volOut -Filename $fnOut
                    $chapContent = Read-TextSafe $resolvedChap.Path
                    $volOut = $resolvedChap.Volume
                    $fnOut = $resolvedChap.Filename
                    if (-not $chapTitle) { $chapTitle = "$volOut/$fnOut" }
                }
                if (-not $chapContent.Trim()) { throw "待修正的章节正文为空" }
                if (-not $chapTitle) { $chapTitle = if ($fnOut) { $fnOut } else { "当前章节" } }
                $vInfo = Get-VolumeOutlineText -Detail $detail -VolumeName $volOut
                $stylePrompt = if ($body.style_prompt) { ([string]$body.style_prompt).Trim() } else { "" }

                $sys = "你是顶尖长篇小说精修主笔。下方【原章节正文】在【防吃书审查报告】中被检出与本书《00_设定圣经》或《02_记忆与状态追踪表》存在冲突、OOC 或状态穿帮。`n请严格以《00_设定圣经》与《02_记忆与状态追踪表》为准绳，对【原章节正文】进行定点精修勘误。`n【正文修正铁律】`n1. 精准改吃书、绝不毁好戏：逐条消除【防吃书审查报告】中指出的『🔴 严重吃书与硬冲突』与『🟡 人设 OOC 与细节隐患』（如修正错误规则、错误年龄/称呼、伤势位置、持有物品、时空矛盾或性格偏差）；报告未指出问题的精彩段落、对话张力与本章核心剧情推进必须最大化原样保留！`n2. 严禁缩写梗概化：修正后的章节必须保持完整的小说叙事篇幅与电影级细节质感（字数与原章相当，绝不能把正文删改成摘要）。`n3. 只输出修正后的完整小说章节正文，严禁输出代码块围栏、修改说明或任何额外寒暄。"
                if ($stylePrompt) {
                    $sys += "`n`n【本章文风保持要求】`n$stylePrompt"
                }
                $fixRound = if ($body.fix_round -and [int]$body.fix_round -gt 0) { [int]$body.fix_round } else { 0 }
                $maxFixRounds = if ($body.max_fix_rounds -and [int]$body.max_fix_rounds -gt 0) { [int]$body.max_fix_rounds } else { 0 }
                if ($fixRound -ge 2) {
                    $roundDesc = if ($maxFixRounds -gt 0) { "第 $fixRound/$maxFixRounds 轮" } else { "第 $fixRound 轮" }
                    $sys += "`n`n【多轮精修特别提醒（$roundDesc）】上一轮修改后复检仍残留下方审查报告中的问题，请务必逐条彻底改到位（特别是事实/设定/时间线/人设 OOC 硬冲突），不要敷衍微调或遗漏任何一条！"
                }

                $coCtx = Get-ActiveChapterOutlineContext -Detail $detail -VolumeName $volOut -ChapterOutlineFilename ([string]$body.chapter_outline_filename) -ChapterHint $(if ($fnOut) { $fnOut } else { $chapTitle })
                $charsTxt = Get-CharactersContextText -CharacterIds $body.character_ids -BookId $bookId -SceneText ($(if ($coCtx.Current) { $coCtx.Current.content } else { "" }) + "`n" + $chapContent) -IncludeAllIfUnfiltered $true
                $usrParts = @("=== 本书《00_设定圣经》（最高准绳，严禁违背） ===`n$($detail.bible)")
                if ($charsTxt) { $usrParts += "=== 出场角色卡（恒定底座不可OOC；关系水位以追踪表为准） ===`n$charsTxt" }
                if ($coCtx.Current) {
                    $usrParts += "=== 本章独立细纲《$($coCtx.Current.title)》 ===`n$($coCtx.Current.content)"
                } elseif ($vInfo.Content) {
                    $usrParts += "=== 当前卷《$($vInfo.Name)》细纲 ===`n$($vInfo.Content)"
                }
                if ($detail.tracker) { $usrParts += "=== 本书《02_记忆与状态追踪表》参考 ===`n$($detail.tracker)" }
                $usrParts += "=== 防吃书与 OOC 审查报告（重点严格执行第 5 节逐段修改指令） ===`n$auditReport"
                $usrParts += "=== 待修正的原章节正文【$chapTitle】 ===`n$chapContent"

                $rawFixed = Invoke-LLMOnce -System $sys -User ($usrParts -join "`n`n") -Model $model -Temp 0.5 -ApiBase $cfg.ApiBase -ApiKey $cfg.ApiKey -RequiresKey $cfg.RequiresKey -Provider $provider -MaxTokens 8192 -TaskId ([string]$body.task_id)
                $proposed = Clean-MarkdownFence (Strip-ThinkTags $rawFixed)

                Send-Response $req $res 200 "application/json" (@{
                    ok               = $true
                    volume           = $volOut
                    filename         = $fnOut
                    chapter_title    = $chapTitle
                    old_content      = $chapContent
                    proposed_content = $proposed
                } | ConvertTo-Json -Depth 4)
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

            if ($method -eq "POST" -and $path -eq "/api/styles/ai_fill") {
                $body = Read-RequestJson $req
                $idea = ([string]$body.idea).Trim()
                if (-not $idea) { throw "请输入想要的文风描述、关键词或参考片段。" }
                $llm = Resolve-LLMRequest $body
                $provider = $llm.Provider; $cfg = $llm.Cfg; $model = $llm.Model

                $sys = "你是顶级中文小说文风架构师与提示词工程师。请根据作者给出的【文风需求/参考句】，设计一套可直接喂给小说大模型、去 AI 味且质感极高的【文风模块】。`n【输出格式铁律】必须严格按以下六个标记分段输出，严禁使用 Markdown 代码块围栏，不要输出任何额外寒暄：`n<<<ID>>>`n（纯英文下划线风格的短 ID，如 neon_rain_noir 或 folk_horror_chill）`n<<<NAME>>>`n（精炼有辨识度的中文文风名称，如：港风霓虹·潮湿宿命感）`n<<<TAGS>>>`n（3~4个简短标签，用英文逗号分隔）`n<<<DESC>>>`n（1~2句简洁说明该文风的核心质感与适用题材）`n<<<PROMPT>>>`n（完整可执行的【文风定位】System Prompt，包含3~4条具体到句式长短、感官调度、节奏控制与叙事视角的可落地技法，拒绝空泛套话）`n<<<ANCHOR>>>`n（一段150~260字极具该文风代表性的原创中文高质量 Few-Shot 范文锚点，展现标点节奏、感官描写与对话质感）"
                $usr = "=== 作者的文风需求 / 参考片段 ===`n$idea"
                if ($body.existing_prompt) {
                    $usr += "`n`n=== 表单当前已有内容（可在此基础上润色/重构） ===`n$([string]$body.existing_prompt)"
                }
                $raw = Invoke-LLMOnce -System $sys -User $usr -Model $model -Temp 0.75 -ApiBase $cfg.ApiBase -ApiKey $cfg.ApiKey -RequiresKey $cfg.RequiresKey -Provider $provider -TaskId ([string]$body.task_id)
                $cleanRaw = Clean-MarkdownFence $raw

                $genId     = Sanitize-Id (Extract-TagBlock $cleanRaw "ID")
                $genName   = Extract-TagBlock $cleanRaw "NAME"
                $genTagsRaw = Extract-TagBlock $cleanRaw "TAGS"
                $genTags   = @($genTagsRaw -split '[,，、]' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
                $genDesc   = Extract-TagBlock $cleanRaw "DESC"
                $genPrompt = Clean-MarkdownFence (Extract-TagBlock $cleanRaw "PROMPT")
                $genAnchor = Clean-MarkdownFence (Extract-TagBlock $cleanRaw "ANCHOR")
                if (-not $genName) { $genName = "AI 定制文风" }
                if (-not $genPrompt) { $genPrompt = $cleanRaw }

                $item = [ordered]@{
                    id            = $genId
                    name          = $genName
                    tags          = $genTags
                    description   = $genDesc
                    prompt        = $genPrompt
                    sample_anchor = $genAnchor
                }
                Send-Response $req $res 200 "application/json" (@{ ok = $true; item = $item } | ConvertTo-Json -Depth 6)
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

            if ($method -eq "POST" -and $path -eq "/api/rules/ai_create") {
                $body = Read-RequestJson $req
                $idea = ([string]$body.idea).Trim()
                if (-not $idea) { throw "请描述想解决的写作痛点或要约束的铁律目标。" }
                $llm = Resolve-LLMRequest $body
                $provider = $llm.Provider; $cfg = $llm.Cfg; $model = $llm.Model

                $existingRules = @(Read-JsonDir (Join-Path $DataDir "rules") | Sort-Object order)
                $maxOrder = 0
                $existingSummary = @()
                foreach ($r in $existingRules) {
                    if ([int]$r.order -gt $maxOrder) { $maxOrder = [int]$r.order }
                    $existingSummary += "$($r.order). [$($r.category)] $($r.name): $($r.description)"
                }
                $nextOrder = $maxOrder + 1
                $nextPrefix = $nextOrder.ToString("00")

                $sys = "你是精通大模型中文小说调教的主编与 Prompt 约束专家。请根据作者的痛点需求，创造一块高执行力、防跑偏的【铁律积木块】`n【输出格式铁律】必须严格按以下五个标记分段输出，严禁使用 Markdown 代码块围栏，不要输出任何额外解释：`n<<<ID>>>`n（格式为 ${nextPrefix}_英文下划线短名，如 ${nextPrefix}_combat_impact）`n<<<NAME>>>`n（简短有力的中文铁律名称，12字以内）`n<<<CATEGORY>>>`n（2~4字分类标签，如：文风净化 / 镜头节奏 / 感官细节 / 对话人设 / 剧情策略 / 氛围控制）`n<<<DESC>>>`n（一句话说明这块铁律专门治什么毛病或强化什么质感）`n<<<CONTENT>>>`n（完整可直接插入 System Prompt 的铁律正文，以【铁律·xxx】开头，包含2~4条具体、可验证、带正反例对比的硬约束，避免空泛口号）"
                $usr = "=== 现有铁律库（避免重复，保持风格一致） ===`n$($existingSummary -join "`n")`n`n=== 作者想创造的新铁律需求 ===`n$idea"
                $raw = Invoke-LLMOnce -System $sys -User $usr -Model $model -Temp 0.65 -ApiBase $cfg.ApiBase -ApiKey $cfg.ApiKey -RequiresKey $cfg.RequiresKey -Provider $provider -TaskId ([string]$body.task_id)
                $cleanRaw = Clean-MarkdownFence $raw

                $genId      = Sanitize-Id (Extract-TagBlock $cleanRaw "ID")
                $genName    = Extract-TagBlock $cleanRaw "NAME"
                $genCat     = Extract-TagBlock $cleanRaw "CATEGORY"
                $genDesc    = Extract-TagBlock $cleanRaw "DESC"
                $genContent = Clean-MarkdownFence (Extract-TagBlock $cleanRaw "CONTENT")
                if (-not $genName) { $genName = "AI 定制铁律" }
                if (-not $genCat) { $genCat = "自定义" }
                if (-not $genContent) { $genContent = $cleanRaw }

                $item = [ordered]@{
                    id              = $genId
                    name            = $genName
                    category        = $genCat
                    order           = $nextOrder
                    enabled_default = $true
                    description     = $genDesc
                    content         = $genContent
                }
                Send-Response $req $res 200 "application/json" (@{ ok = $true; item = $item } | ConvertTo-Json -Depth 6)
                continue
            }

            # --- BOOK-SCOPED CHARACTERS (projects/<book_id>/characters/) ---
            if ($method -eq "POST" -and $path -eq "/api/projects/characters/save") {
                $body = Read-RequestJson $req
                $bookId = Sanitize-Id ([string]$body.book_id)
                $bDir = Join-Path $ProjectsDir $bookId
                if (-not (Test-Path $bDir)) { throw "未找到连载中作品（归档作品只读）: $bookId" }
                $cDir = Join-Path $bDir "characters"
                if (-not (Test-Path $cDir)) { New-Item -ItemType Directory -Path $cDir -Force | Out-Null }

                $id = Sanitize-Id ([string]$body.id)
                $name = ([string]$body.name).Trim()
                if (-not $name) { throw "角色名称不能为空" }
                $obj = [ordered]@{
                    id      = $id
                    name    = $name
                    role    = [string]$body.role
                    tier    = if ($body.tier -and ([string]$body.tier).ToLower() -eq "minor") { "minor" } else { "core" }
                    content = [string]$body.content
                }
                Write-JsonFile (Join-Path $cDir "$id.json") $obj
                if ($body.old_id) {
                    $oldId = Sanitize-Id ([string]$body.old_id)
                    if ($oldId -ne $id) {
                        $oldPath = Join-Path $cDir "$oldId.json"
                        if (Test-Path $oldPath) { Remove-Item $oldPath -Force }
                    }
                }
                Send-Response $req $res 200 "application/json" (@{ ok = $true; item = $obj } | ConvertTo-Json -Depth 6)
                continue
            }

            if ($method -eq "POST" -and $path -eq "/api/projects/characters/delete") {
                $body = Read-RequestJson $req
                $bookId = Sanitize-Id ([string]$body.book_id)
                $bDir = Join-Path $ProjectsDir $bookId
                if (-not (Test-Path $bDir)) { throw "未找到连载中作品: $bookId" }
                $id = Sanitize-Id ([string]$body.id)
                $target = Join-Path $bDir "characters\$id.json"
                if (Test-Path $target) { Remove-Item $target -Force }
                Send-Response $req $res 200 "application/json" (@{ ok = $true } | ConvertTo-Json)
                continue
            }

            if ($method -eq "POST" -and $path -eq "/api/projects/characters/ai_fill") {
                $body = Read-RequestJson $req
                $bookId = [string]$body.book_id
                if (-not $bookId) { throw "请先选定一本作品再为该书生成角色卡。" }
                $idea = ([string]$body.idea).Trim()
                if (-not $idea) { throw "请输入角色定位或一句话设想。" }
                $llm = Resolve-LLMRequest $body
                $provider = $llm.Provider; $cfg = $llm.Cfg; $model = $llm.Model

                $loc = Resolve-BookDir -BookId $bookId -PreferArchived $false
                $detail = Get-ProjectDetail -BookId $bookId
                $charTpl = Get-BookCharacterTemplate -BookDir $loc.Dir
                $sys = "你是小说人物策划编辑。结合设定圣经与作者设想，严格按照下方【本书角色卡模板】的全部栏目设计一张【作品专属角色卡】！`n按以下四个标记输出，不加代码块或解释：`n<<<ID>>>`n纯英文下划线短ID`n<<<NAME>>>`n角色名（简短标签）`n<<<ROLE>>>`n2~6字定位`n<<<CONTENT>>>`n（严格套用下方【本书角色卡模板】的全部栏目标签与颗粒度填写完整角色卡正文，严禁擅自删减模板栏目）`n`n=== 本书角色卡模板（必须严格遵循） ===`n$charTpl"
                $usr = "=== 本书《00_设定圣经》 ===`n$($detail.bible)`n`n=== 作者对本角色的设想 ===`n$idea"
                if ($body.existing_content) {
                    $usr += "`n`n=== 当前角色卡草稿（可在此基础上深化润色） ===`n$([string]$body.existing_content)"
                }
                $raw = Invoke-LLMOnce -System $sys -User $usr -Model $model -Temp 0.7 -ApiBase $cfg.ApiBase -ApiKey $cfg.ApiKey -RequiresKey $cfg.RequiresKey -Provider $provider -TaskId ([string]$body.task_id)
                $cleanRaw = Clean-MarkdownFence $raw

                $genId      = Sanitize-Id (Extract-TagBlock $cleanRaw "ID")
                $genName    = Extract-TagBlock $cleanRaw "NAME"
                $genRole    = Extract-TagBlock $cleanRaw "ROLE"
                $genContent = Clean-MarkdownFence (Extract-TagBlock $cleanRaw "CONTENT")
                if (-not $genName) { $genName = "AI 生成角色" }
                if (-not $genRole) { $genRole = "重要角色" }
                if (-not $genContent) { $genContent = $cleanRaw }

                $item = [ordered]@{
                    id      = $genId
                    name    = $genName
                    role    = $genRole
                    content = $genContent
                }
                Send-Response $req $res 200 "application/json" (@{ ok = $true; item = $item } | ConvertTo-Json -Depth 6)
                continue
            }

            if ($method -eq "POST" -and $path -eq "/api/projects/characters/ai_extract_from_bible") {
                $body = Read-RequestJson $req
                $bookId = Sanitize-Id ([string]$body.book_id)
                $bDir = Join-Path $ProjectsDir $bookId
                if (-not (Test-Path $bDir)) { throw "未找到连载中作品（归档作品只读）: $bookId" }
                $llm = Resolve-LLMRequest $body
                $provider = $llm.Provider; $cfg = $llm.Cfg; $model = $llm.Model

                $detail = Get-ProjectDetail -BookId $bookId
                $isFocused = [bool]$body.is_focused_selection -or (-not [string]::IsNullOrWhiteSpace([string]$body.selected_excerpt))
                $transcriptSrc = ""
                if ($body.selected_excerpt -and ([string]$body.selected_excerpt).Trim()) {
                    $transcriptSrc = ([string]$body.selected_excerpt).Trim()
                } elseif ($body.messages) {
                    $transcriptSrc = Format-WorldbuildTranscript $body.messages
                }
                if (-not $detail.bible.Trim() -and -not $transcriptSrc) {
                    throw "本书《00_设定圣经.md》与对话内容均为空，请先进行对话或完善圣经设定。"
                }

                $existingCharIds = @()
                foreach ($ec in @($detail.characters)) {
                    if (-not $ec -or -not $ec.id) { continue }
                    if ($isFocused) {
                        $bName = Get-CharacterBaseName ([string]$ec.name)
                        if ($bName -and $bName.Length -ge 1 -and $transcriptSrc.Contains($bName)) {
                            $existingCharIds += "- id=$($ec.id) | name=$($ec.name)"
                        }
                    } else {
                        $existingCharIds += "- id=$($ec.id) | name=$($ec.name)"
                    }
                }
                $existingIdsTxt = if ($existingCharIds.Count -gt 0) { $existingCharIds -join "`n" } else { "（无匹配已有角色）" }

                $charTpl = Get-BookCharacterTemplate -BookDir $bDir
                $scopeRule = if ($isFocused) {
                    "【严格范围锁定（物理隔离模式）】：作者本次仅勾选/摘录了下方的【特定对话片段】！你**只允许**抽取该片段中作为核心讨论对象、正在被作者专门设定或更新角色卡的角色（片段里只定 1 个人的角色卡就**绝对只输出这 1 张卡**！）。`n" +
                    "★ 严禁误伤关联人物：哪怕该角色卡的『关系/背景/成长线』里顺口提到了其他人物名字（如父母、兄妹、师友、反派等），只要本片段不是在专门为那些配角建卡，**绝对禁止**把顺口提及的人也拆出来建卡或顺带覆盖更新！`n" +
                    "★ 若被设定的目标角色在下方【命中的已有角色 ID】里存在，请复用其原 id 覆盖更新，避免重复建卡。"
                } else {
                    "请结合下方《设定圣经》《记忆追踪表》与对话原文，为书中讨论到的核心主角与重要配角分别抽取角色卡；若角色已在【已有角色卡 ID 清单】中存在，请沿用原 id 覆盖更新。"
                }
                $sys = "你是小说人物策划编辑。$scopeRule`n每张角色卡的 CONTENT 必须严格套用下方【本书角色卡模板】的全部栏目标签（严禁擅自删减或合并作者自定义栏目）！`n" +
                       "每位角色严格包裹在 <<<CHAR_START>>> 与 <<<CHAR_END>>> 之间，含 <<<ID>>>、<<<NAME>>>、<<<ROLE>>>、<<<TIER>>>、<<<CONTENT>>> 五个标记，不加代码块或寒暄：`n" +
                       "<<<CHAR_START>>>`n<<<ID>>>`n英文下划线ID`n<<<NAME>>>`n角色名（简短特征）`n<<<ROLE>>>`n定位（男主/女主/核心反派/配角）`n<<<TIER>>>`ncore（主角或常驻核心）或 minor（短时/阶段配角）`n<<<CONTENT>>>`n（严格按下方【本书角色卡模板】的全部栏目填写完整角色卡）`n<<<CHAR_END>>>`n`n=== 本书角色卡模板（每张角色卡必须严格套用此骨架） ===`n$charTpl"

                $usrParts = @()
                if ($isFocused) {
                    # Physical isolation: NEVER send the whole Bible or unrelated existing character IDs when user picked specific messages!
                    if ($existingCharIds.Count -gt 0) {
                        $usrParts += "=== 片段中提及到的已有角色 ID（仅对本片段专门设定/更新的主对象复用原 id；顺口提及的关联人严禁输出！） ===`n$existingIdsTxt"
                    }
                    $usrParts += "=== 【唯一抽取目标】作者勾选/摘录的特定对话片段（只输出此处正在专门立卡/更新的角色！） ===`n$transcriptSrc"
                } else {
                    $usrParts += "=== 已有角色卡 ID 清单（更新已有角色时请复用原 id） ===`n$existingIdsTxt"
                    if ($detail.bible) { $usrParts += "=== 本书《00_设定圣经》 ===`n$($detail.bible)" }
                    if ($detail.tracker) { $usrParts += "=== 本书《02_记忆与状态追踪表》 ===`n$($detail.tracker)" }
                    if ($transcriptSrc) { $usrParts += "=== 世界观构思对话原文 ===`n$transcriptSrc" }
                }
                $usr = $usrParts -join "`n`n"
                $raw = Invoke-LLMOnce -System $sys -User $usr -Model $model -Temp 0.25 -ApiBase $cfg.ApiBase -ApiKey $cfg.ApiKey -RequiresKey $cfg.RequiresKey -Provider $provider -MaxTokens 6144 -TaskId ([string]$body.task_id)
                $cleanRaw = Clean-MarkdownFence $raw

                $cDir = Join-Path $bDir "characters"
                if (-not (Test-Path $cDir)) { New-Item -ItemType Directory -Path $cDir -Force | Out-Null }

                # Build existing ID & BaseName lookup maps to prevent cross-character ID collisions or duplicate split cards
                $existingById = @{}
                $existingByBase = @{}
                foreach ($ec in @($detail.characters)) {
                    if (-not $ec -or -not $ec.id) { continue }
                    $ecId = [string]$ec.id
                    $existingById[$ecId] = $ec
                    $ecBase = Get-CharacterBaseName ([string]$ec.name)
                    if ($ecBase -and -not $existingByBase.ContainsKey($ecBase)) {
                        $existingByBase[$ecBase] = $ec
                    }
                }

                $matches = [regex]::Matches($cleanRaw, "(?s)<<<CHAR_START>>>(.*?)<<<CHAR_END>>>")
                $proposed = @()
                $skippedUnmentioned = @()
                $usedIds = @{}
                $seqIdx = 0
                foreach ($m in $matches) {
                    $seqIdx++
                    $blk = $m.Groups[1].Value
                    $rawCid = Extract-TagBlock $blk "ID"
                    $cid = Sanitize-Id $rawCid
                    $cname = (Extract-TagBlock $blk "NAME").Trim()
                    $crole = (Extract-TagBlock $blk "ROLE").Trim()
                    $ctier = (Extract-TagBlock $blk "TIER").ToLower().Trim()
                    $ccontent = Clean-MarkdownFence (Extract-TagBlock $blk "CONTENT")
                    if (-not $cname -or -not $ccontent) { continue }
                    $baseCn = Get-CharacterBaseName $cname
                    if ($isFocused) {
                        if ($baseCn -and -not $transcriptSrc.Contains($baseCn) -and -not $transcriptSrc.Contains($cname)) {
                            $skippedUnmentioned += $cname
                            continue
                        }
                    }

                    $warns = @()
                    $hasMismatchWarn = $false
                    $finalId = $cid
                    $matchedOld = $null

                    # 1. Name-first binding: if a card with the exact same character base name exists, ALWAYS bind to its true ID
                    if ($baseCn -and $existingByBase.ContainsKey($baseCn)) {
                        $matchedOld = $existingByBase[$baseCn]
                        $finalId = [string]$matchedOld.id
                        if ($cid -ne $finalId) {
                            $warns += "已自动对齐同名旧卡 ID（$cid → $finalId），防止生成重复卡"
                        }
                    } else {
                        # 2. Collision guard: NEVER let a new/different character overwrite another character's existing ID file!
                        if ($existingById.ContainsKey($finalId)) {
                            $otherName = [string]$existingById[$finalId].name
                            $safeBase = Sanitize-Id ($baseCn + "_" + ([DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds() % 100000) + "_" + $seqIdx)
                            $warns += "已拦截 ID 撞车：原 ID『$finalId』属于已有角色『$otherName』，已自动分配新 ID『$safeBase』防止覆盖串台"
                            $finalId = $safeBase
                        }
                    }
                    # 3. Within-batch duplicate ID guard
                    if ($usedIds.ContainsKey($finalId)) {
                        $finalId = Sanitize-Id ($finalId + "_" + $seqIdx)
                    }
                    $usedIds[$finalId] = $true

                    # 4. Content-ownership sanity check: warn if body doesn't even mention this character's own base name
                    if ($baseCn -and $baseCn.Length -ge 2 -and -not $ccontent.Contains($baseCn)) {
                        $otherHit = ""
                        $headSlice = if ($ccontent.Length -gt 160) { $ccontent.Substring(0, 160) } else { $ccontent }
                        foreach ($kBase in $existingByBase.Keys) {
                            if ($kBase -ne $baseCn -and $kBase.Length -ge 2 -and $headSlice.Contains($kBase)) {
                                $otherHit = $kBase
                                break
                            }
                        }
                        if ($otherHit) {
                            $warns += "⚠️ 疑似内容串台：卡名为『$cname』，但正文开头出现的是『$otherHit』且未出现『$baseCn』！已默认取消勾选，请核对"
                        } else {
                            $warns += "⚠️ 提示：角色卡正文中未出现『$baseCn』，请确认是否归属正确"
                        }
                        $hasMismatchWarn = $true
                    }

                    $proposed += [ordered]@{
                        id               = $finalId
                        name             = $cname
                        role             = if ($crole) { $crole } else { "核心角色" }
                        tier             = if ($ctier -eq "minor") { "minor" } else { "core" }
                        content          = $ccontent
                        is_update        = ($null -ne $matchedOld)
                        old_name         = if ($matchedOld) { [string]$matchedOld.name } else { "" }
                        old_role         = if ($matchedOld) { [string]$matchedOld.role } else { "" }
                        old_content      = if ($matchedOld) { [string]$matchedOld.content } else { "" }
                        warning          = ($warns -join "；")
                        default_selected = (-not $hasMismatchWarn)
                    }
                }
                if ($proposed.Count -eq 0) {
                    throw "未能从模型返回中解析出角色卡，请检查勾选片段或《00_设定圣经》是否已写明具体角色信息后重试。"
                }

                $previewOnly = [bool]$body.preview_only
                if ($previewOnly) {
                    Send-Response $req $res 200 "application/json" (@{
                        ok                  = $true
                        preview_only        = $true
                        count               = $proposed.Count
                        characters          = $proposed
                        skipped_unmentioned = $skippedUnmentioned
                    } | ConvertTo-Json -Depth 6)
                    continue
                }

                # Non-preview direct save (e.g. one-click new book): backup existing characters first!
                try { Save-CharacterStageSnapshot -BookDir $bDir -TagSuffix "__before_extract" } catch {}
                $saved = @()
                foreach ($p in $proposed) {
                    $cObj = [ordered]@{
                        id      = [string]$p.id
                        name    = [string]$p.name
                        role    = [string]$p.role
                        tier    = [string]$p.tier
                        content = [string]$p.content
                    }
                    Write-JsonFile (Join-Path $cDir "$($cObj.id).json") $cObj
                    $saved += $cObj
                }
                Send-Response $req $res 200 "application/json" (@{
                    ok                  = $true
                    preview_only        = $false
                    count               = $saved.Count
                    characters          = $saved
                    skipped_unmentioned = $skippedUnmentioned
                } | ConvertTo-Json -Depth 6)
                continue
            }

            # Apply user-confirmed character extraction batch with automatic pre-overwrite backup & ID-name collision protection
            if ($method -eq "POST" -and $path -eq "/api/projects/characters/apply_batch") {
                $body = Read-RequestJson $req
                $bookId = Sanitize-Id ([string]$body.book_id)
                $bDir = Join-Path $ProjectsDir $bookId
                if (-not (Test-Path $bDir)) { throw "未找到连载中作品（归档作品只读）: $bookId" }
                $cDir = Join-Path $bDir "characters"
                if (-not (Test-Path $cDir)) { New-Item -ItemType Directory -Path $cDir -Force | Out-Null }

                $items = @($body.characters)
                if ($items.Count -eq 0) { throw "未勾选任何要保存的角色卡。" }

                # Always snapshot existing character cards before batch write!
                try { Save-CharacterStageSnapshot -BookDir $bDir -TagSuffix "__before_extract" } catch {}

                $existingAll = @(Read-JsonDir $cDir)
                $existById = @{}
                $existByBase = @{}
                foreach ($ec in $existingAll) {
                    if (-not $ec -or -not $ec.id) { continue }
                    $existById[[string]$ec.id] = $ec
                    $eb = Get-CharacterBaseName ([string]$ec.name)
                    if ($eb -and -not $existByBase.ContainsKey($eb)) { $existByBase[$eb] = $ec }
                }

                $saved = @()
                $idx = 0
                foreach ($it in $items) {
                    $idx++
                    if (-not $it) { continue }
                    $cname = ([string]$it.name).Trim()
                    $ccontent = ([string]$it.content).Trim()
                    if (-not $cname -or -not $ccontent) { continue }
                    $cid = Sanitize-Id ([string]$it.id)
                    $baseCn = Get-CharacterBaseName $cname

                    # Final safety net: never silently overwrite a different existing character's ID
                    if ($existById.ContainsKey($cid)) {
                        $oldBase = Get-CharacterBaseName ([string]$existById[$cid].name)
                        if ($oldBase -and $baseCn -and $oldBase -ne $baseCn) {
                            if ($existByBase.ContainsKey($baseCn)) {
                                $cid = [string]$existByBase[$baseCn].id
                            } else {
                                $cid = Sanitize-Id ("char_" + $baseCn + "_" + ([DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds() % 100000) + "_" + $idx)
                            }
                        }
                    }

                    $cObj = [ordered]@{
                        id      = $cid
                        name    = $cname
                        role    = if ($it.role) { ([string]$it.role).Trim() } else { "核心角色" }
                        tier    = if ($it.tier -and ([string]$it.tier).ToLower() -eq "minor") { "minor" } else { "core" }
                        content = $ccontent
                    }
                    Write-JsonFile (Join-Path $cDir "$cid.json") $cObj
                    $existById[$cid] = $cObj
                    if ($baseCn) { $existByBase[$baseCn] = $cObj }
                    $saved += $cObj
                }
                Send-Response $req $res 200 "application/json" (@{ ok = $true; count = $saved.Count; characters = $saved } | ConvertTo-Json -Depth 6)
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
                    id                        = $id
                    name                      = [string]$body.name
                    description               = [string]$body.description
                    style_id                  = [string]$body.style_id
                    rule_ids                  = $ruleIds
                    character_ids             = $charIds
                    polisher_id               = [string]$body.polisher_id
                    provider                  = if ($body.provider) { [string]$body.provider } else { "openuncensored" }
                    model                     = [string]$body.model
                    use_separate_polish_model = [bool]$body.use_separate_polish_model
                    polish_provider           = [string]$body.polish_provider
                    polish_model              = [string]$body.polish_model
                    draft_temp                = [double]$body.draft_temp
                    polish_temp               = [double]$body.polish_temp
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

            # Fetch live available models list from any OpenAI-compatible provider (Venice / DeepSeek / OpenRouter / Qwen / MiniMax / Ollama)
            if ($method -eq "POST" -and $path -eq "/api/models") {
                $body = Read-RequestJson $req
                $provider = if ($body.provider) { [string]$body.provider } else { "openuncensored" }
                $cfg = Resolve-ProviderConfig -Provider $provider -CustomBase ([string]$body.api_base) -CustomKey ([string]$body.api_key)
                if ($cfg.RequiresKey -and -not $cfg.ApiKey) {
                    throw "未检测到平台 [$provider] 的 API Key，无法拉取在线模型列表（仍可使用内置列表或自定义输入模型名）。"
                }
                $modelsUrl = if ($cfg.ApiBase -match '/chat/completions/?$') {
                    $cfg.ApiBase -replace '/chat/completions/?$', '/models'
                } else {
                    ($cfg.ApiBase.TrimEnd('/')) + '/models'
                }

                try {
                    [System.Net.ServicePointManager]::SecurityProtocol = [System.Net.SecurityProtocolType]::Tls12 -bor 12288
                } catch {
                    [System.Net.ServicePointManager]::SecurityProtocol = [System.Net.SecurityProtocolType]::Tls12
                }
                $mReq = [System.Net.HttpWebRequest]::Create($modelsUrl)
                $mReq.Method = "GET"
                $mReq.Timeout = 15000
                $mReq.ReadWriteTimeout = 15000
                if ($cfg.ApiKey) {
                    $mReq.Headers.Add("Authorization", "Bearer $($cfg.ApiKey)")
                }

                $rawJson = ""
                try {
                    $mResp = $mReq.GetResponse()
                    $sr = New-Object System.IO.StreamReader($mResp.GetResponseStream(), [System.Text.Encoding]::UTF8)
                    $rawJson = $sr.ReadToEnd()
                    $sr.Close()
                    $mResp.Close()
                } catch {
                    throw (Format-WebExceptionDetail $_.Exception)
                }

                $parsed = $rawJson | ConvertFrom-Json
                $ids = @()
                if ($parsed.data) {
                    foreach ($item in @($parsed.data)) {
                        if (-not $item.id) { continue }
                        # Filter out non-text models (e.g. Venice image/tts/embedding models)
                        if ($item.type -and ([string]$item.type -notin @("text", "chat", "model"))) { continue }
                        $ids += [string]$item.id
                    }
                } elseif ($parsed.models) {
                    foreach ($item in @($parsed.models)) {
                        if ($item.id) { $ids += [string]$item.id }
                        elseif ($item.name) { $ids += [string]$item.name }
                    }
                }
                $ids = @($ids | Sort-Object -Unique)
                Send-Response $req $res 200 "application/json" (@{ ok = $true; provider = $provider; models = $ids } | ConvertTo-Json -Depth 4)
                continue
            }

            # Real-time SSE Streaming Endpoint (Supports separate Draft & Polish provider/model!)
            if ($method -eq "POST" -and $path -eq "/api/generate_stream") {
                $body = Read-RequestJson $req
                $llm = Resolve-LLMRequest $body
                $provider = $llm.Provider; $cfg = $llm.Cfg; $model = $llm.Model
                $draftTemp = if ($null -ne $body.draft_temp) { [double]$body.draft_temp } else { 0.85 }
                $polishTemp = if ($null -ne $body.polish_temp) { [double]$body.polish_temp } else { 0.65 }

                $polishProvider = if ($body.polish_provider) { [string]$body.polish_provider } else { $provider }
                $polishModel = if ($body.polish_model) { [string]$body.polish_model } else { $model }
                $pCustomBase = if ($body.polish_api_base) { [string]$body.polish_api_base } elseif ($polishProvider -eq $provider) { [string]$body.api_base } else { "" }
                $pCustomKey  = if ($body.polish_api_key)  { [string]$body.polish_api_key }  elseif ($polishProvider -eq $provider) { [string]$body.api_key }  else { "" }
                $polishCfg = Resolve-ProviderConfig -Provider $polishProvider -CustomBase $pCustomBase -CustomKey $pCustomKey

                $res.StatusCode = 200
                $res.ContentType = "text/event-stream; charset=utf-8"
                $res.Headers.Add("Cache-Control", "no-cache")
                Add-LocalCorsHeader $req $res
                $res.SendChunked = $true
                $outStream = $res.OutputStream

                try {
                    $draft = ""
                    if ($body.polish_only -and $body.existing_draft) {
                        $draft = Strip-ThinkTags ([string]$body.existing_draft)
                    } else {
                        Write-SseEvent $outStream "stage" @{ stage = "draft"; message = "正在使用 [$provider / $model] 流式生成初稿..." }
                        $rawDraft = Invoke-LLMStream -System ([string]$body.system_prompt) -User ([string]$body.scene_card) -Model $model -Temp $draftTemp -ApiBase $cfg.ApiBase -ApiKey $cfg.ApiKey -RequiresKey $cfg.RequiresKey -Provider $provider -Stage "draft" -OutStream $outStream
                        $draft = Strip-ThinkTags $rawDraft
                    }

                    $final = $draft
                    if ($body.enable_polish -and $body.polisher_prompt) {
                        Write-SseEvent $outStream "stage" @{ stage = "polish"; message = "初稿完成，主编正在使用 [$polishProvider / $polishModel] 逐句流式润色..." }
                        $factGuard = if ($body.fact_guard) { ([string]$body.fact_guard).Trim() } else { "" }
                        $polishUser = if ($factGuard) {
                            "=== 禁改事实与人设红线（润色时严禁篡改人名、称呼、性格底色、位置与既有事实） ===`n$factGuard`n`n=== 请润色以下初稿 ===`n$draft"
                        } else {
                            "请润色以下初稿：`n`n" + $draft
                        }
                        $rawFinal = Invoke-LLMStream -System ([string]$body.polisher_prompt) -User $polishUser -Model $polishModel -Temp $polishTemp -ApiBase $polishCfg.ApiBase -ApiKey $polishCfg.ApiKey -RequiresKey $polishCfg.RequiresKey -Provider $polishProvider -Stage "polish" -OutStream $outStream
                        $final = Strip-ThinkTags $rawFinal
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

            Send-Response $req $res 404 "application/json" (@{ ok = $false; status = 404; error_code = "NOT_FOUND"; error = "Not Found: $path" } | ConvertTo-Json)
        } while ($false)
    } catch {
        $errInfo = Get-HttpErrorInfo $_.Exception.Message
        Write-ServerLog "ERROR" "$method $path -> HTTP $($errInfo.Status) [$($errInfo.Code)] $($errInfo.Message)"
        try {
            Send-Response $req $res $errInfo.Status "application/json" (@{
                ok         = $false
                status     = $errInfo.Status
                error_code = $errInfo.Code
                error      = $errInfo.Message
            } | ConvertTo-Json)
        } catch {}
    } finally {
        try { $res.Close() } catch {}
    }
}

# --- STARTUP: HEALTH PROBE + ZOMBIE CLEANUP + CONCURRENT RUNSPACE POOL ---
$localUrl = "http://127.0.0.1:$Port/"
$lanPrefix = "http://+:$Port/"
$lanBound = $false

function Start-StudioHttpListener {
    param([int]$ListenPort)
    $l = New-Object System.Net.HttpListener
    $l.Prefixes.Add("http://+:$ListenPort/")
    try {
        $l.Start()
        return @{ Listener = $l; Lan = $true }
    } catch {
        try { $l.Close() } catch {}
        $l2 = New-Object System.Net.HttpListener
        $l2.Prefixes.Add("http://127.0.0.1:$ListenPort/")
        $l2.Start()
        return @{ Listener = $l2; Lan = $false }
    }
}

function Get-StudioLanIps {
    $ips = @()
    try {
        $addrs = [System.Net.Dns]::GetHostAddresses([System.Net.Dns]::GetHostName()) | Where-Object {
            $_.AddressFamily -eq 'InterNetwork' -and -not $_.IPAddressToString.StartsWith('127.') -and -not $_.IPAddressToString.StartsWith('169.254.')
        }
        foreach ($a in $addrs) {
            $s = $a.IPAddressToString
            if ($ips -notcontains $s) { $ips += $s }
        }
    } catch {}
    return $ips
}

$listener = $null
$started = $false
try {
    $bindRes = Start-StudioHttpListener -ListenPort $Port
    $listener = $bindRes.Listener
    $lanBound = [bool]$bindRes.Lan
    $started = $true
} catch {
    $probe = Test-ServerHealthProbe -TargetPort $Port -TimeoutMs 2500
    if ($probe.Alive) {
        Write-ServerLog "INFO" "端口 $Port 已有健康的 Novel Writer 实例运行中 (PID $($probe.Pid))。"
        if ($OpenBrowser) { Start-Process $localUrl | Out-Null }
        exit 0
    }
    Write-ServerLog "WARN" "端口 $Port 被占用且健康探活无响应，正在排查僵死旧实例..."
    $killedAny = $false
    try {
        $others = Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" -ErrorAction SilentlyContinue | Where-Object {
            $_.ProcessId -ne $PID -and $_.CommandLine -match 'server\.ps1'
        }
        foreach ($proc in @($others)) {
            $cmd = [string]$proc.CommandLine
            $samePort = if ($Port -eq 8787) {
                ($cmd -notmatch '-Port\s+\d+') -or ($cmd -match '-Port\s+8787\b')
            } else {
                $cmd -match "-Port\s+$Port\b"
            }
            if ($samePort) {
                Write-ServerLog "WARN" "终止僵死的旧 server.ps1 进程 PID=$($proc.ProcessId)"
                Stop-Process -Id $proc.ProcessId -Force -ErrorAction SilentlyContinue
                $killedAny = $true
            }
        }
    } catch {}

    if ($killedAny) {
        Start-Sleep -Milliseconds 700
        try {
            $bindRes = Start-StudioHttpListener -ListenPort $Port
            $listener = $bindRes.Listener
            $lanBound = [bool]$bindRes.Lan
            $started = $true
        } catch {}
    }

    if (-not $started) {
        Write-ServerLog "ERROR" "无法监听端口 $Port ：端口被其他无响应程序占用，请释放端口或改用 -Port 参数启动。"
        exit 1
    }
}

# Startup self-check summary
try {
    $pStatus = Get-ProvidersStatus
    $readyList = @($pStatus.Keys | Where-Object { $pStatus[$_] -and $_ -ne "custom" })
    $projSummary = Get-ProjectList
    $readyText = if ($readyList.Count -gt 0) { $readyList -join "," } else { "未检测到云端Key(可用custom或前端临时填Key)" }
    Write-ServerLog "INFO" "自检完成 | 就绪平台: $readyText | 连载作品: $(@($projSummary.active).Count) 本 | 局域网开放: $lanBound | 日志: $LogFile"
} catch {}

# Build concurrent RunspacePool (1..12 workers) with all server functions & config
$iss = [System.Management.Automation.Runspaces.InitialSessionState]::CreateDefault()
foreach ($vName in @("RootDir", "DataDir", "ProjectsDir", "ArchiveDir", "UiFile", "OutDir", "LogsDir", "LogFile", "LiveTasks", "UsageStats", "Port", "ProviderDefaultModels")) {
    $iss.Variables.Add((New-Object System.Management.Automation.Runspaces.SessionStateVariableEntry($vName, (Get-Variable -Name $vName -ValueOnly), $null)))
}
foreach ($fnItem in (Get-ChildItem Function:\)) {
    if (-not $__InitialFuncNames.Contains($fnItem.Name)) {
        $iss.Commands.Add((New-Object System.Management.Automation.Runspaces.SessionStateFunctionEntry($fnItem.Name, $fnItem.ScriptBlock.ToString())))
    }
}
$pool = [System.Management.Automation.Runspaces.RunspaceFactory]::CreateRunspacePool(1, 12, $iss, $Host)
$pool.Open()
$activeJobs = New-Object System.Collections.ArrayList

Write-Host "Novel Writer Studio V2 (Concurrent + Streaming + Mobile LAN) running:" -ForegroundColor Cyan
Write-Host "  本机: $localUrl" -ForegroundColor Green
if ($lanBound) {
    foreach ($lip in @(Get-StudioLanIps)) {
        Write-Host "  手机/局域网: http://${lip}:${Port}/" -ForegroundColor Yellow
    }
} else {
    Write-Host "  (未获通配监听权限，仅本机监听；以管理员运行即可开放局域网手机访问)" -ForegroundColor DarkYellow
}
Write-ServerLog "INFO" "服务启动成功 (PID=$PID, 并发池=1..12, LAN=$lanBound): $localUrl"
if ($OpenBrowser) {
    Start-Process $localUrl | Out-Null
}

try {
    while ($listener.IsListening) {
        $ctx = $listener.GetContext()
        for ($i = $activeJobs.Count - 1; $i -ge 0; $i--) {
            if ($activeJobs[$i].Handle.IsCompleted) {
                try { [void]$activeJobs[$i].Ps.EndInvoke($activeJobs[$i].Handle) } catch {}
                try { $activeJobs[$i].Ps.Dispose() } catch {}
                $activeJobs.RemoveAt($i)
            }
        }
        $ps = [powershell]::Create()
        $ps.RunspacePool = $pool
        [void]$ps.AddCommand("Invoke-HttpRequest").AddArgument($ctx)
        $handle = $ps.BeginInvoke()
        [void]$activeJobs.Add([pscustomobject]@{ Ps = $ps; Handle = $handle })
    }
} finally {
    foreach ($job in @($activeJobs)) {
        try { $job.Ps.Stop() } catch {}
        try { $job.Ps.Dispose() } catch {}
    }
    try { $pool.Close(); $pool.Dispose() } catch {}
    try { $listener.Stop(); $listener.Close() } catch {}
}
