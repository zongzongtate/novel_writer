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
    fast_skipped      = [long]0
    recent            = [System.Collections.ArrayList]::Synchronized((New-Object System.Collections.ArrayList))
})

$ProviderDefaultModels = @{
    deepseek   = "deepseek-chat"
    minimax    = "MiniMax-M2.5"
    venice     = "venice-uncensored"
    openrouter = "deepseek/deepseek-chat-v3-0324"
    qwen       = "qwen-plus"
    custom     = "llama3"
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
    $provider = if ($Body -and $Body.provider) { [string]$Body.provider } else { "deepseek" }
    $cfg = Resolve-ProviderConfig -Provider $provider -CustomBase ([string]$Body.api_base) -CustomKey ([string]$Body.api_key)
    $fallbackModel = if ($ProviderDefaultModels -and $ProviderDefaultModels.ContainsKey($provider)) {
        [string]$ProviderDefaultModels[$provider]
    } else {
        "deepseek-chat"
    }
    $model = if ($Body -and $Body.model -and ([string]$Body.model).Trim()) {
        ([string]$Body.model).Trim()
    } else {
        $fallbackModel
    }
    return @{
        Provider = $provider
        Cfg      = $cfg
        Model    = $model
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
        if ($rec) {
            [void]$rec.Add($entry)
            while ($rec.Count -gt 30) { $rec.RemoveAt(0) }
        }
    } finally {
        [System.Threading.Monitor]::Exit($lockObj)
    }
    return $entry
}

function Increment-FastSkipUsage {
    if (-not $UsageStats) { return }
    $lockObj = $UsageStats.SyncRoot
    [System.Threading.Monitor]::Enter($lockObj)
    try {
        $UsageStats["fast_skipped"] = [long]$UsageStats["fast_skipped"] + 1
    } finally {
        [System.Threading.Monitor]::Exit($lockObj)
    }
}

function Get-UsageStatsSnapshot {
    if (-not $UsageStats) {
        return [ordered]@{ calls = 0; prompt_tokens = 0; cached_tokens = 0; uncached_tokens = 0; completion_tokens = 0; hit_rate_pct = 0; fast_skipped = 0; recent = @() }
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
        if ($UsageStats["recent"]) {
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
            fast_skipped      = [long]$UsageStats["fast_skipped"]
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
        $UsageStats["fast_skipped"] = [long]0
        if ($UsageStats["recent"]) { $UsageStats["recent"].Clear() }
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
    foreach ($p in @("deepseek", "minimax", "venice", "openrouter", "qwen", "custom")) {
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

# ==============================================================================
# V3 UNIFIED 5-TEMPLATE ENGINE (Bible / Volume Plan / Key Outline / Trans Outline / Character)
# ==============================================================================

function Get-DefaultBibleTemplate {
    return @"
# 00_设定圣经（静态宪法）

## 1. 世界观底层规则与代价
* 核心运行法则：
* 能力/资源获取的硬代价与不可突破边界：

## 2. 核心人物极简索引（详细微动作、亲密习惯与阶段状态归独立角色卡）
* **主角A**：身份定位与核心内驱矛盾（1~2行）
* **主角B**：身份定位与核心内驱矛盾（1~2行）

## 3. 人物行为与关系触发规律（写触发条件，不写死固定剧本）
* 信任/软化触发条件：
* 应激/防备/失控触发条件：

## 4. 核心悬念的客观真相（只写客观事实，当前知情度归状态账本）
* 真相主线：

## 5. 全书基调、情感张力尺度与叙事硬禁忌
* 叙事基调与感官重心：
* 绝不可踩的硬禁忌：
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

function Get-DefaultKeyOutlineTemplate {
    return @"
# 第XXX章 章节标题

【章节类型】⭐ 关键章（高约束精细模式：导演保真校准，锁死核心意图与情绪轨迹）
【承接】紧接上章定格的时间跨度、地点、物理状态与未消化余波。
【在场人】出场角色及当前相对位置（用于自动挂载角色卡）。
【穿着与仪容变动】无变动写『沿用上章账本穿着』；若换装、披衣、淋湿、凌乱或留痕，在此明确写清。
【心情承接与情绪轨迹】进场情绪余温（承接上章）→ 本章触发刺激 → 情绪拐点 → 收尾情绪落点。
【信息差与各方意图】进场前谁知情、谁不知情；各方在本章想试探/隐瞒/达成什么。
【伏笔调度】
* 回收/推进旧伏笔：点名账本伏笔ID及第几段触发（无则写无）
* 本章新埋伏笔：具体物证/台词/异象 + 预计回收条件（无则写无）
* 暂不揭晓：本章只能给侧面线索、绝对不可说破的底牌
【反OOC禁区与情感表达通道】
* 表达通道约束：点名角色情绪外显度（克制/半露/失控）及允许通道（动作/停顿/称呼/语气，禁廉价心理剖白）
* 绝对OOC红线：点名角色绝不能做的动作或说出口的话
【分段需求（3~5段，每段450~600字）】
### 【第1段｜铺垫承接｜450~550字｜比喻≤1】
* 心情承接与穿着：紧接上章余温与当前着装状态
* 核心行为链：开场具体动作与空间压迫
* 对话意图与潜台词：谁想试探或回避什么（语气底色/禁说破点，无需写死全稿台词）
* 情感表达通道：通过何种动作/停顿/细节透出情绪
* 段尾硬切停点：停在[具体台词或动作瞬间]，严禁抒情总结
### 【第2段｜试探推进｜500~600字｜比喻≤1】
* 心情变化与穿着变动：情绪被何刺激微调；衣着/距离是否有变化
* 核心行为链：核心博弈或拉扯动作推进
* 对话意图与潜台词：交锋攻防与潜台词方向
* 情感表达通道：外显度与具体感官表现要求
* 段尾硬切停点：停在[局势转向信号]
### 【第3段｜慢镜爆发｜500~600字｜比喻≤1】
* 心情拐点与穿着变动：张力顶点、肢体距离边界或衣着/体态细节
* 核心行为链：不可跳过的关键动作与伏笔触发
* 对话意图与潜台词：情绪碰撞的核心意图（如有必须一字不差的锚点原话可在此注明）
* 情感表达通道：克制下的破防或张力爆发方式
* 段尾硬切停点：停在[关键抉择或意外异动]
### 【第4段｜悬停收尾｜450~550字｜比喻≤1】
* 心情落点与余温：收尾情绪归宿（交由账本传给下一章）
* 核心行为链：局势收束与人物状态落定
* 对话意图与潜台词：收尾余韵或留白
* 段尾硬切停点：本章最终定格画面与悬念钩子（在此定格，严禁抢跑下章）
【本章不可逆变化】写完本章后，时间/穿着/关系边界/信息/筹码必须落定的实质增量。
"@.Trim() + "`n"
}

function Get-DefaultTransOutlineTemplate {
    return @"
# 第XXX章 章节标题

【章节类型】〰️ 过渡章（轻量骨架模式：守住三条底线，由导演结合卷纲与最新账本自动补全分段）
【桥接目标】本章要完成的时空转移、信息铺垫、缓冲休整或状态衔接（2~3句话）。
【在场人与穿着变动】主要在场角色；穿着无变动写『沿用上章账本穿着』，有换装/整理则简述。
【情绪水位区间】允许的情绪基调与上限（例：维持冷淡克制/轻度缓和，禁止提前爆发或大幅升温）。
【核心推进节点】1~2个轻推进动作或伏笔铺垫（对接伏笔ID，无则写无）。
【防抢跑硬边界】明确本章必须在何处停笔，严禁提前触发下一关键章的核心事件或底牌。
"@.Trim() + "`n"
}

function Get-DefaultCharacterTemplate {
    return @"
【角色卡：角色名】
【恒定底座】
* 出身与身份底色：
* 外貌、体型与声纹记忆锚点：
* 表层/深层性格反差与习惯微动作：
* 口癖、称呼习惯与说话风格：
* 亲密互动风格与敏感反应习惯（主动/克制/嘴硬/应激表现）：
* 核心渴望与软肋：
* 绝对 OOC 红线：
【当前阶段状态】（仅记长期不可逆阶段与亲密里程碑；瞬时穿着/心情余温/短期留痕由状态账本自动继承）
* 当前身份与处境阶段：
* 外形变化与永久印记：
* 对核心对象的关系大阶与已突破亲密边界（已到哪一步 / 尚未越过哪条线）：
* 公开称呼 vs 私下称呼：
* 当前心理防线水位与核心诉求：
"@.Trim() + "`n"
}

function Get-BookTemplateMeta {
    param([string]$Kind)
    switch (([string]$Kind).Trim().ToLower()) {
        "bible"         { return @{ Kind = "bible";         File = "_bible_template.md";         LegacyFile = "";                    Label = "设定圣经模板" } }
        "volume_plan"   { return @{ Kind = "volume_plan";   File = "_volume_plan_template.md";   LegacyFile = "";                    Label = "独立卷纲模板" } }
        "outline_key"   { return @{ Kind = "outline_key";   File = "_outline_key_template.md";   LegacyFile = "_outline_template.md"; Label = "⭐ 关键章纲模板" } }
        "outline_trans" { return @{ Kind = "outline_trans"; File = "_outline_trans_template.md"; LegacyFile = "";                    Label = "〰️ 过渡章纲模板" } }
        "character"     { return @{ Kind = "character";     File = "_character_template.md";     LegacyFile = "";                    Label = "角色卡模板" } }
        default         { return $null }
    }
}

function Get-DefaultBookTemplate {
    param([string]$Kind)
    switch (([string]$Kind).Trim().ToLower()) {
        "bible"         { return (Get-DefaultBibleTemplate) }
        "volume_plan"   { return (Get-DefaultVolumePlanTemplate) }
        "outline_key"   { return (Get-DefaultKeyOutlineTemplate) }
        "outline_trans" { return (Get-DefaultTransOutlineTemplate) }
        "character"     { return (Get-DefaultCharacterTemplate) }
        default         { return (Get-DefaultKeyOutlineTemplate) }
    }
}

function Get-BookTemplateInfo {
    param([string]$BookDir, [string]$Kind)
    $meta = Get-BookTemplateMeta $Kind
    if (-not $meta) { throw "不支持的模板类型: $Kind" }
    $hasCustom = $false
    $content = ""
    if ($BookDir) {
        $p = Join-Path $BookDir $meta.File
        if (Test-Path $p -PathType Leaf) {
            $t = (Read-TextSafe $p).Trim()
            if ($t) { $content = $t + "`n"; $hasCustom = $true }
        }
        if (-not $hasCustom -and $meta.LegacyFile) {
            $lp = Join-Path $BookDir $meta.LegacyFile
            if (Test-Path $lp -PathType Leaf) {
                $lt = (Read-TextSafe $lp).Trim()
                if ($lt) { $content = $lt + "`n"; $hasCustom = $true }
            }
        }
    }
    if (-not $content) { $content = Get-DefaultBookTemplate $meta.Kind }
    return [ordered]@{
        kind       = $meta.Kind
        label      = $meta.Label
        filename   = $meta.File
        has_custom = [bool]$hasCustom
        content    = $content
    }
}

function Get-AllBookTemplates {
    param([string]$BookDir)
    $all = [ordered]@{}
    foreach ($k in @("bible", "volume_plan", "outline_key", "outline_trans", "character")) {
        $all[$k] = Get-BookTemplateInfo -BookDir $BookDir -Kind $k
    }
    return $all
}

function Get-BookOutlineTemplate {
    param([string]$BookDir, [string]$Weight = "key")
    $kind = if (([string]$Weight).Trim().ToLower() -eq "trans") { "outline_trans" } else { "outline_key" }
    return (Get-BookTemplateInfo -BookDir $BookDir -Kind $kind).content
}

function Get-BookCharacterTemplate {
    param([string]$BookDir)
    return (Get-BookTemplateInfo -BookDir $BookDir -Kind "character").content
}

function Detect-ChapterOutlineWeight {
    param([string]$Content)
    if ([string]::IsNullOrWhiteSpace($Content)) { return "trans" }
    if ($Content -match '【章节类型】[^\r\n]*过渡章|〰️\s*过渡章|^\s*#\s*[^\r\n]*[\[（(]过渡章') { return "trans" }
    if ($Content -match '【章节类型】[^\r\n]*关键章|⭐\s*关键章') { return "key" }
    # Structured segmented beats (>= 2 segments) or detailed high-constraint outline => key
    $segHits = [regex]::Matches($Content, '(?m)^\s*(?:#{1,4}\s*)?(?:\*\*)?【\s*第\s*[0-9一二三四五六七八九十]+\s*段')
    if ($segHits.Count -ge 2) { return "key" }
    if ($Content.Length -ge 420 -and ($Content -match '【分段需求|【动作序列|【心情承接|【关键动作链')) { return "key" }
    return "trans"
}

function Save-BookTemplateFile {
    param([string]$BookDir, [string]$Kind, [string]$RawContent)
    $meta = Get-BookTemplateMeta $Kind
    if (-not $meta) { throw "不支持的模板类型: $Kind" }
    $p = Join-Path $BookDir $meta.File
    $clean = if ($null -ne $RawContent) { $RawContent.Trim() } else { "" }
    if (-not $clean) {
        if (Test-Path $p -PathType Leaf) { Remove-Item $p -Force -ErrorAction SilentlyContinue }
        if ($meta.LegacyFile) {
            $lp = Join-Path $BookDir $meta.LegacyFile
            if (Test-Path $lp -PathType Leaf) { Remove-Item $lp -Force -ErrorAction SilentlyContinue }
        }
        return (Get-BookTemplateInfo -BookDir $BookDir -Kind $meta.Kind)
    }
    Write-TextSafe $p ($clean + "`n")
    return (Get-BookTemplateInfo -BookDir $BookDir -Kind $meta.Kind)
}

function Invoke-ExtractBookTemplateViaLLM {
    param(
        [string]$Kind,
        [string]$SourceContent,
        [string]$SourceMode = "sample",
        [string]$CurrentTemplate = "",
        $Llm,
        [string]$TaskId = ""
    )
    $meta = Get-BookTemplateMeta $Kind
    if (-not $meta) { throw "不支持的模板类型: $Kind" }
    $defaultTpl = Get-DefaultBookTemplate $meta.Kind
    $modeNote = if ($SourceMode -eq "conversation") {
        "下方是作者与策划编辑关于【$($meta.Label)】的共创讨论记录。请把双方达成一致的所有字段、分组、顺序、亲密/情绪/穿着/行为约束颗粒度，精准整理为一份可直接复用的标准模板！"
    } else {
        "下方是作者最满意的【$($meta.Label)范例】。请 100% 保留原范例的全部栏目标签、分段符号、顺序与描写颗粒度，剥离具体人名与一次性剧情，提炼为可直接复用的通用模板！"
    }
    $extraConstraint = switch ($meta.Kind) {
        "character"     { "必须保留『【恒定底座】』与『【当前阶段状态】』两段动静分离结构，不可合并。" }
        "outline_key"   { "若含分段结构，请保留机器可解析的分段标题样式『### 【第1段｜节奏定位｜450~550字｜比喻≤1】』，以便导演与分段精写无缝衔接。" }
        "outline_trans" { "保持轻量紧凑，重点锁死桥接目标、情绪水位区间与防抢跑硬边界，不要写成冗长细纲。" }
        "volume_plan"   { "聚焦整卷发展阶段脉络、本卷伏笔规划池（Fxx）、角色情感大弧光与卷末钩子，不展开逐章微动作。" }
        default         { "聚焦静态世界规则、人物极简索引、行为触发规律、客观真相与叙事禁忌，不含动态状态。" }
    }
    $sys = "你是专业的小说创作工作流与模板架构师。$modeNote`n" +
           "【铁律】`n" +
           "1. 100% 保留作者要求或范例中的所有特殊栏目与标签，严禁私自删减、合并或偷换字段名；`n" +
           "2. $extraConstraint`n" +
           "3. 每个字段后用简洁明了的填写说明占位，确保后续 AI 严格按此模板产出时不遗漏、不跑偏；`n" +
           "4. 只输出纯模板 Markdown 正文，严禁包裹代码块围栏或附加任何解释说明。"
    $uParts = @()
    if ($CurrentTemplate -and $SourceMode -eq "conversation") {
        $uParts += "=== 本书当前旧版【$($meta.Label)】（可在此基础上增量升级） ===`n$CurrentTemplate"
    } else {
        $uParts += "=== 系统标准【$($meta.Label)】参考骨架 ===`n$defaultTpl"
    }
    $uParts += "=== 输入素材 ===`n$SourceContent"
    $raw = Invoke-LLMOnce -System $sys -User ($uParts -join "`n`n") -Model $Llm.Model -Temp 0.25 -ApiBase $Llm.Cfg.ApiBase -ApiKey $Llm.Cfg.ApiKey -RequiresKey $Llm.Cfg.RequiresKey -Provider $Llm.Provider -MaxTokens 4096 -TaskId $TaskId
    return ((Clean-MarkdownFence (Strip-ThinkTags $raw)).Trim() + "`n")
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
                        weight          = (Detect-ChapterOutlineWeight $coTxt)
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
                volume_plan        = $vPlan
                has_volume_plan    = (-not [string]::IsNullOrWhiteSpace($vPlan))
                outline            = $vOutline
                has_legacy_outline = (-not [string]::IsNullOrWhiteSpace($vOutline))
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
        $lastChapterTail = if ($fullLast.Length -gt 800) { $fullLast.Substring($fullLast.Length - 800) } else { $fullLast }
    }

    $allTemplates = Get-AllBookTemplates -BookDir $bDir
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

    $ledgerObj = $null
    $sceneFreezeText = ""
    $ledgerSummary = $null
    $cooldownSummary = $null
    try {
        if (Get-Command Read-StateLedger -ErrorAction SilentlyContinue) {
            $ledgerObj = Read-StateLedger -BookDir $bDir
            if ($ledgerObj) {
                $sceneFreezeText = Format-SceneFreezeText -Ledger $ledgerObj
                $activeCharCnt = 0
                if ($ledgerObj.characters -is [System.Collections.IDictionary]) {
                    foreach ($ck in $ledgerObj.characters.Keys) {
                        $cv = $ledgerObj.characters[$ck]
                        if ($cv -and ($null -eq $cv["active"] -or [bool]$cv["active"])) { $activeCharCnt++ }
                    }
                }
                $fsCnt = if ($ledgerObj.foreshadows) { @($ledgerObj.foreshadows).Count } else { 0 }
                $conflictArr = @()
                if ($ledgerObj.next_hook -and $null -ne $ledgerObj.next_hook["outline_conflicts"]) {
                    $conflictArr = @($ledgerObj.next_hook["outline_conflicts"])
                }
                $ledgerSummary = [ordered]@{
                    last_chapter_num   = [int]$ledgerObj.last_chapter_num
                    last_chapter_title = [string]$ledgerObj.last_chapter_title
                    active_characters  = $activeCharCnt
                    active_foreshadows = $fsCnt
                    dirty              = [bool]$ledgerObj.ledger_dirty
                    outline_conflicts  = @($conflictArr)
                }
            }
        }
        if (Get-Command Get-StyleCooldownSummary -ErrorAction SilentlyContinue) {
            $cooldownSummary = Get-StyleCooldownSummary -BookDir $bDir
        }
    } catch {}

    return [ordered]@{
        id                          = $id
        archived                    = [bool]$loc.Archived
        meta                        = $meta
        bible                       = Read-TextSafe (Join-Path $bDir "00_设定圣经.md")
        outline                     = Read-TextSafe (Join-Path $bDir "01_全书总纲与分卷计划.md")
        tracker                     = $trackerTxt
        has_ledger                    = ($null -ne $ledgerObj)
        state_ledger                  = $ledgerObj
        ledger_summary                = $ledgerSummary
        scene_freeze_text             = $sceneFreezeText
        style_cooldown_summary        = $cooldownSummary
        templates                     = $allTemplates
        outline_template              = $allTemplates["outline_key"].content
        has_custom_outline_template   = [bool]$allTemplates["outline_key"].has_custom
        character_template            = $allTemplates["character"].content
        has_custom_character_template = [bool]$allTemplates["character"].has_custom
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

function Build-SharedBookSystemPrefix {
    param(
        $Detail,
        [string]$VolumeName = "",
        [bool]$IncludeBible = $true,
        [bool]$IncludeOutline = $true,
        [bool]$IncludeVolumePlan = $true,
        [bool]$IncludeCoreChars = $true
    )
    $parts = @(
        "你是服务于同一部长篇连载作品的专属作品大脑（兼具策划编辑、分拍执行导演、逻辑一致性审查与联动校准职能）。`n" +
        "【共享静态作品底座】：下方挂载的《00_设定圣经》《01_全书总纲》《当前卷独立卷纲》与《核心角色卡》按固定顺序冻结为本作权威事实基准（优先于旧聊天记录）；具体本轮任务身份、输出格式与实时动态材料（记忆追踪表、单章细纲、待检正文等）请严格按用户消息执行。"
    )
    if (-not $Detail) { return ($parts -join "`n`n") }
    $vInfo = Get-VolumeOutlineText -Detail $Detail -VolumeName $VolumeName
    $titleStr = if ($Detail.meta -and $Detail.meta.title) { [string]$Detail.meta.title } else { "未命名作品" }
    $genreStr = if ($Detail.meta -and $Detail.meta.genre) { [string]$Detail.meta.genre } else { "未分类" }
    $parts += "=== 当前绑定作品：《$titleStr》（题材：$genreStr） ==="

    if ($IncludeBible -and $Detail.bible -and ([string]$Detail.bible).Trim()) {
        $parts += "--- 【磁盘实况】《00_设定圣经.md》 ---`n$(([string]$Detail.bible).Trim())"
    }
    if ($IncludeOutline -and $Detail.outline -and ([string]$Detail.outline).Trim()) {
        $parts += "--- 【磁盘实况】《01_全书总纲与分卷计划.md》 ---`n$(([string]$Detail.outline).Trim())"
    }
    if ($IncludeVolumePlan -and $vInfo.Volume -and $vInfo.Volume.volume_plan -and ([string]$vInfo.Volume.volume_plan).Trim()) {
        $parts += "--- 【磁盘实况】当前卷《$($vInfo.Name)》独立卷纲（_volume_plan.md · 本卷发展脉络与伏笔规划池） ---`n$(([string]$vInfo.Volume.volume_plan).Trim())"
    }
    if ($IncludeCoreChars) {
        $allChars = @($Detail.characters | Where-Object { $_ -and $_.id } | Sort-Object id)
        if ($allChars.Count -gt 0) {
            $coreBlocks = @()
            $minorIndex = @()
            $coreCount = 0
            foreach ($cObj in $allChars) {
                $cid = [string]$cObj.id
                $isMinor = (([string]$cObj.tier).ToLower() -eq "minor")
                if (-not $isMinor -and $coreCount -lt 20) {
                    if ($cObj.content -and ([string]$cObj.content).Trim()) {
                        $coreBlocks += "#### 角色卡：$($cObj.name)（$($cObj.role) · core核心 · id=$cid）`n$(([string]$cObj.content).Trim())"
                        $coreCount++
                    }
                } else {
                    $minorIndex += "- $($cObj.name)（$($cObj.role) · id=$cid）"
                }
            }
            if ($coreBlocks.Count -gt 0) {
                $parts += "--- 【磁盘实况】本作核心角色卡底座（共 $($coreBlocks.Count) 张，按 id 固定顺序冻结） ---`n" + ($coreBlocks -join "`n`n")
            }
            if ($minorIndex.Count -gt 0) {
                $parts += "--- 本作其余配角卡索引（共 $($minorIndex.Count) 张；出场或提问点名时将在用户消息中按需展开全文） ---`n" + (($minorIndex | Select-Object -First 60) -join "`n")
            }
        }
    }
    return ($parts -join "`n`n")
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
        return @{ SharedPrefix = ""; StaticBlocks = $staticBlocks; DynamicBlocks = $dynamicBlocks; Summary = "" }
    }

    $loc = Resolve-BookDir -BookId $BookId -PreferArchived $false
    $bDir = $loc.Dir
    $detail = Get-ProjectDetail -BookId $BookId
    $vInfo = Get-VolumeOutlineText -Detail $detail -VolumeName $VolumeName

    # Extract latest user message ONLY for dynamic turn addendum (NEVER mutates Message 0 static prefix!)
    $msgArr = @($Messages | Where-Object { $_ -and $_.content })
    $latestUserMsg = ""
    for ($i = $msgArr.Count - 1; $i -ge 0; $i--) {
        if ($msgArr[$i].role -eq "user") { $latestUserMsg = [string]$msgArr[$i].content; break }
    }

    # --- A. SHARED STATIC PREFIX (byte-identical with gen_scene_card / bible_check / ripple_calibrate!) ---
    $sharedPrefix = Build-SharedBookSystemPrefix -Detail $detail -VolumeName $vInfo.Name
    $docHits = @()
    if ($detail.bible -and ([string]$detail.bible).Trim()) { $docHits += "圣经" }
    if ($detail.outline -and ([string]$detail.outline).Trim()) { $docHits += "总纲" }
    if ($vInfo.Volume -and $vInfo.Volume.volume_plan -and ([string]$vInfo.Volume.volume_plan).Trim()) { $docHits += "卷纲" }

    # --- B. STATIC Q&A SESSION BLOCKS (frozen across the entire conversation until disk files change) ---
    # 1. All volumes' chapter outline directory overview (compact 1-line per chapter)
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

    # 2. Compact 5-template manifest (lightweight index in Message 0; full templates loaded on-demand in DynamicBlocks)
    $allTpls = if ($detail.templates) { $detail.templates } else { Get-AllBookTemplates -BookDir $bDir }
    $tplManifestLines = @()
    foreach ($tk in @("bible", "volume_plan", "outline_key", "outline_trans", "character")) {
        if ($allTpls.Contains($tk) -and $allTpls[$tk].content) {
            $tObj = $allTpls[$tk]
            $customTag = if ($tObj.has_custom) { "本书已定制" } else { "默认标准" }
            $heads = @(([string]$tObj.content -split "`r?`n") | Where-Object { $_ -match '^\s*(?:#{1,3}\s+|【)' } | Select-Object -First 4 | ForEach-Object { ($_.Trim() -replace '^#+\s*', '') })
            $headPreview = if ($heads.Count -gt 0) { "（栏目：" + ($heads -join " / ") + "）" } else { "" }
            $tplManifestLines += "- **$($tObj.label)** [$customTag]$headPreview"
        }
    }
    if ($tplManifestLines.Count -gt 0) {
        $staticBlocks += "--- 本书五套模板目录索引（切到对应聚焦或提及模板时自动展开完整原文） ---`n" + ($tplManifestLines -join "`n")
    }

    # 3. Current 02_记忆追踪表 (deduplicated: Section 4 already contains scene_freeze, so only fallback to scene_freeze_text if 02 is empty!)
    if ($detail.tracker -and ([string]$detail.tracker).Trim()) {
        $staticBlocks += "--- 【磁盘实况】《02_记忆与状态追踪表.md》（含最新物理定格与角色穿着/心情余温/亲密边界） ---`n$(([string]$detail.tracker).Trim())"
        $docHits += "追踪表"
    } elseif ($detail.scene_freeze_text) {
        $staticBlocks += "--- 【磁盘实况】最新章末物理定格 ---`n$($detail.scene_freeze_text)"
    }
    if ($docHits.Count -gt 0) { $summaryTags += ($docHits -join "+") }

    # --- C. DYNAMIC TURN ADDENDUM (appended AFTER latest user message so Message 0 + prior turns stay 100% KV-cached!) ---
    if ($FocusGuide -and $Focus -ne "worldbuild") {
        $dynamicBlocks += "【本轮聚焦指引】：$FocusGuide"
    }

    # 1. On-demand full templates (only mount what THIS turn needs!)
    $tplKeysNeeded = @()
    if ($Focus -eq "template" -or ($latestUserMsg -match '模板|格式|栏目|字段')) {
        $tplKeysNeeded = @("bible", "volume_plan", "outline_key", "outline_trans", "character")
    } else {
        $tplKeysNeeded = switch ($Focus) {
            "bible"       { @("bible") }
            "volume_plan" { @("volume_plan") }
            "chap_key"    { @("outline_key") }
            "chap_trans"  { @("outline_trans") }
            "vol_outline" { @("outline_key", "outline_trans") }
            default       { @() }
        }
        if ($latestUserMsg -match '角色卡|人物卡|人设卡|亲密边界' -and ($tplKeysNeeded -notcontains "character")) {
            $tplKeysNeeded += "character"
        }
    }
    $tplHits = @()
    foreach ($tk in $tplKeysNeeded) {
        if ($allTpls.Contains($tk) -and $allTpls[$tk].content) {
            $tObj = $allTpls[$tk]
            $customTag = if ($tObj.has_custom) { "本书已定制" } else { "默认标准" }
            $dynamicBlocks += "--- 本轮对齐【$($tObj.label)】（$customTag · 产出时必须严格对齐） ---`n$(([string]$tObj.content).Trim())"
            $tplHits += $tObj.label
        }
    }
    if ($tplHits.Count -gt 0) { $summaryTags += ("按需模板(" + $tplHits.Count + ")") }

    # 2. On-demand FULL-TEXT mounting of chapter outlines (lean max 3 instead of 8; only mount when mentioned or outline-focused!)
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

    # Priority A: Explicitly mentioned chapter numbers in latest user turn
    foreach ($mn in $mentionedNums) {
        if ($selectedCos.Count -ge $maxFullCos) { break }
        $hits = @($allLandedCos | Where-Object { $_.chapter_num -eq $mn })
        foreach ($h in $hits) {
            if ($selectedCos.Count -ge $maxFullCos) { break }
            $k = "$($h.volume)/$($h.filename)"
            if ($selectedCoKeys.Add($k)) { [void]$selectedCos.Add($h) }
        }
    }

    # Priority B: Nearest 2~3 working outlines ONLY when working on outlines/volume_plan or user asks about chapters
    $needNeighborOutlines = ($Focus -in @("chap_key", "chap_trans", "vol_outline", "volume_plan")) -or ($latestUserMsg -match '章纲|细纲|下一章|上一章|衔接|承接|剧情推进')
    if ($needNeighborOutlines -and $selectedCos.Count -lt $maxFullCos -and $vInfo.Volume) {
        $curVolCos = @($allLandedCos | Where-Object { $_.volume -eq $vInfo.Name } | Sort-Object chapter_num, filename)
        if ($curVolCos.Count -gt 0) {
            $firstUnwrittenIdx = -1
            for ($ci = 0; $ci -lt $curVolCos.Count; $ci++) {
                if (-not $curVolCos[$ci].written) { $firstUnwrittenIdx = $ci; break }
            }
            $windowCos = @()
            if ($firstUnwrittenIdx -ge 0) {
                $lo = [Math]::Max(0, $firstUnwrittenIdx - 1)
                $hi = [Math]::Min($curVolCos.Count - 1, $firstUnwrittenIdx + 1)
                $windowCos = @($curVolCos[$lo..$hi])
            } else {
                $windowCos = @($curVolCos | Select-Object -Last 2)
            }
            foreach ($h in $windowCos) {
                if ($selectedCos.Count -ge $maxFullCos) { break }
                $k = "$($h.volume)/$($h.filename)"
                if ($selectedCoKeys.Add($k)) { [void]$selectedCos.Add($h) }
            }
        }
    }

    $mountedCoTextBlob = ""
    if ($selectedCos.Count -gt 0) {
        $orderedCos = @($selectedCos | Sort-Object volume, chapter_num, filename)
        $coFullParts = @()
        $coShortLabels = @()
        foreach ($sc in $orderedCos) {
            $stTag = if ($sc.written) { "已写正文" } else { "待写" }
            $coFullParts += "#### [$($sc.volume) · $stTag] $($sc.title)`n$($sc.content.Trim())"
            $coShortLabels += if ($sc.chapter_num -gt 0) { ("第{0:D3}章" -f $sc.chapter_num) } else { $sc.title }
        }
        $mountedCoTextBlob = $coFullParts -join "`n`n"
        $dynamicBlocks += "--- 【本轮按需展开】相关逐章细纲全文（共 $($orderedCos.Count) 章） ---`n$mountedCoTextBlob"
        $summaryTags += ("展开章纲(" + ($coShortLabels -join "/") + ")")
    }

    # 3. On-demand written chapter prose (ONLY when explicitly asked)
    if ($latestUserMsg -match '正文|已写|写出来的|上一章内容|原文|吃书' -and [int]$detail.chapter_count -gt 0) {
        $proseParts = @()
        $allWritten = @()
        foreach ($vv in $allVols) {
            foreach ($wc in @($vv.chapters)) {
                if ($wc -and $wc.rel_path) { $allWritten += $wc }
            }
        }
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

    # 4. On-demand 03_冷归档 (ONLY when tracker-focused or user asks about past events / resolved foreshadows)
    if ($Focus -eq "tracker" -or ($latestUserMsg -match '归档|以前|之前|历史|已回收|旧伏笔|前几卷|回顾')) {
        $coldArchPath = Join-Path $bDir "03_历程与已回收伏笔归档.md"
        if (Test-Path $coldArchPath -PathType Leaf) {
            $coldTxt = (Read-TextSafe $coldArchPath).Trim()
            if ($coldTxt -and ($coldTxt -match '(?m)^[-*]\s+' -or $coldTxt.Length -gt 80)) {
                if ($coldTxt.Length -gt 3500) {
                    $coldTxt = "…（已截取最近归档）…`n" + $coldTxt.Substring($coldTxt.Length - 3500)
                }
                $dynamicBlocks += "--- 【本轮按需展开】《03_历程与已回收伏笔归档.md》 ---`n$coldTxt"
                $summaryTags += "冷归档"
            }
        }
    }

    # 5. On-demand MINOR character cards (core chars are ALREADY frozen in SharedPrefix!)
    $minorChars = @($detail.characters | Where-Object { $_ -and $_.id -and ([string]$_.tier).ToLower() -eq "minor" } | Sort-Object id)
    if ($minorChars.Count -gt 0) {
        $minorMatchSrc = "$latestUserMsg`n$mountedCoTextBlob"
        $pinnedSet = New-Object 'System.Collections.Generic.HashSet[string]'
        if ($null -ne $CharacterIds) {
            foreach ($cid in @($CharacterIds)) {
                $cs = [string]$cid
                if ($cs) { [void]$pinnedSet.Add($cs) }
            }
        }
        $minorBlocks = @()
        foreach ($mc in $minorChars) {
            $mcId = [string]$mc.id
            $bName = Get-CharacterBaseName ([string]$mc.name)
            $hit = $pinnedSet.Contains($mcId) -or ($bName -and $bName.Length -ge 2 -and $minorMatchSrc.Contains($bName))
            if ($hit -and $mc.content) {
                $minorBlocks += "#### 配角卡：$($mc.name)（$($mc.role) · minor配角 · id=$mcId）`n$(([string]$mc.content).Trim())"
            }
        }
        if ($minorBlocks.Count -gt 0) {
            $dynamicBlocks += "--- 【本轮按需展开】提及配角卡（共 $($minorBlocks.Count) 张） ---`n" + ($minorBlocks -join "`n`n")
            $summaryTags += "配角 $($minorBlocks.Count) 张"
        }
    }

    return @{
        SharedPrefix  = $sharedPrefix
        StaticBlocks  = $staticBlocks
        DynamicBlocks = $dynamicBlocks
        Summary       = ($summaryTags -join " · ")
    }
}

function Build-SegmentUserTurnContent {
    param(
        [int]$SegIdx = 1,
        [int]$TotalSegs = 4,
        [string]$ChapHeading = "",
        [string]$ChapterTracker = "",
        [string]$SceneFreeze = "",
        [string]$PrevChapTail = "",
        [string]$GlobalBrief = "",
        [string]$SegCard = "",
        [string]$NextBoundary = "",
        [int]$MetaphorBudget = 1,
        [string]$MinorCharsText = "",
        [array]$CooldownTerms = @()
    )
    $mRule = if ($MetaphorBudget -le 0) {
        "本段严禁使用明喻/暗喻（禁『像/仿佛/如同/宛如』），全程用具体动作、声音、体温、光影与台词白描推进。"
    } else {
        "本段比喻预算严格 ≤ $MetaphorBudget 个（其余全部用动作、声音、光影、触感与潜台词白描推进，杜绝堆砌修辞与高频套话）。"
    }
    $cleanCd = @($CooldownTerms | ForEach-Object { ([string]$_).Trim() } | Where-Object { $_ })
    $uParts = @()
    if ($SegIdx -eq 1) {
        if ($ChapterTracker) {
            $uParts += "=== 本章开场《02_记忆与状态追踪表》（含穿着/心情余温/亲密边界/留痕与上章物理定格） ===`n$ChapterTracker"
        } elseif ($SceneFreeze) {
            $uParts += "=== 上章末物理定格锚点（开篇必须承接） ===`n$SceneFreeze"
        }
        if ($PrevChapTail) { $uParts += "=== 上一章末尾片段（最后 800 字，无缝顺接语气与动作余波） ===`n$PrevChapTail" }
        if ($GlobalBrief) { $uParts += "=== 本章总控红线与事实校准 ===`n$GlobalBrief" }
        $titleRule = if ($ChapHeading) {
            "首行严格输出『$ChapHeading』，空一行后直接进入第 1/$TotalSegs 段正文叙事。"
        } else {
            "首行以 Markdown 一级标题『# 第XXX章 章节名』输出本章标题，空一行后直接进入第 1/$TotalSegs 段正文叙事。"
        }
        $uParts += "=== 【当前唯一执笔任务：第 1/$TotalSegs 段】 ===`n$SegCard"
        if ($MinorCharsText) { $uParts += "=== 本段额外出场配角卡（核心角色卡已在 system 中挂载） ===`n$MinorCharsText" }
        if ($NextBoundary) { $uParts += "=== 防抢跑红线（绝对不要写到这里） ===`n$NextBoundary" }
        if ($cleanCd.Count -gt 0) {
            $uParts += "【近期及前段已用喻体与高频动作（本段禁复用，请改用纯白描动作或全新五感实景）】：`n" + ($cleanCd -join "、")
        }
        $uParts += "【本段执行要求】：`n1. $titleRule`n2. $mRule`n3. 只写第 1 段（约 450~650 字），抵达段尾硬切停点干脆停笔，绝不越界写第 2 段或强行抒情总结。"
    } else {
        $uParts += "=== 【紧接上方最后一句，无缝续写第 $SegIdx/$TotalSegs 段】 ===`n$SegCard"
        if ($MinorCharsText) { $uParts += "=== 本段额外出场配角卡（核心角色卡已在 system 中挂载） ===`n$MinorCharsText" }
        if ($NextBoundary) { $uParts += "=== 防抢跑红线（绝对不要写到这里） ===`n$NextBoundary" }
        if ($cleanCd.Count -gt 0) {
            $uParts += "【前段新增禁复用喻体与高频动作（增量补充，请改用纯白描动作或全新五感实景）】：`n" + ($cleanCd -join "、")
        }
        $uParts += "【本段执行要求】：`n1. 紧接上方 assistant 最后一句无缝续写，严禁重复输出章节标题或复述前段已写动作/台词；已发生的前段穿着/位置/留痕/情绪优先级绝对高于章前追踪表；`n2. $mRule`n3. 只输出第 $SegIdx 段新增正文（约 450~650 字），抵达段尾硬切停点直接停笔。"
    }
    return ($uParts -join "`n`n")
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
    $baseMsg = if ($Exception) { $Exception.Message } else { "未知网络错误" }
    $webEx = $null
    if ($Exception -is [System.Net.WebException]) {
        $webEx = $Exception
    } elseif ($Exception -and $Exception.InnerException -is [System.Net.WebException]) {
        $webEx = $Exception.InnerException
    }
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
            return "HTTP $code - $($webEx.Message)"
        } catch {
        } finally {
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
        [string]$Provider = "deepseek",
        [string]$Stage = "draft",
        $OutStream = $null,
        [int]$MaxTokens = 0,
        [string]$TaskId = "",
        [int]$Attempt = 1,
        [double]$PresencePenalty = 0,
        [double]$FrequencyPenalty = 0,
        [bool]$IncludeUsage = $true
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
    Write-ServerLog "INFO" "LLM 请求开始 [$Stage][$Provider/$Model] attempt=$Attempt task=$TaskId"

    $httpReq = [System.Net.HttpWebRequest]::Create($ApiBase)
    $httpReq.Method = "POST"
    $httpReq.ContentType = "application/json; charset=utf-8"
    if ($ApiKey) {
        $httpReq.Headers.Add("Authorization", "Bearer $ApiKey")
    }
    $httpReq.AllowReadStreamBuffering = $false
    $httpReq.Timeout = 240000
    $httpReq.ReadWriteTimeout = 240000

    # Venice: 思考(reasoning)默认关闭；VENICE_THINKING=on 才启用（enable_thinking + 更大 token 预算）
    $isVenice = ($Provider -eq "venice")
    $thinkingOn = $false
    if ($isVenice) {
        $tRaw = [string]((Get-EnvMap)["VENICE_THINKING"])
        if (-not $tRaw) { $tRaw = [string]$env:VENICE_THINKING }
        $thinkingOn = ($tRaw -match '(?i)^(1|true|on|yes|enable|enabled)$')
    }
    $isThinkingModel = (-not $isVenice) -and ($Model -match '(?i)(reasoner|r1|qwq|think|gemma-4|o1|o3|o4|gemini-2\.5|claude-3-7|sonnet-4|opus-4)')
    $baseTok = if ($MaxTokens -gt 0) { $MaxTokens } else { 4096 }
    $maxTok = if (($thinkingOn -or $isThinkingModel) -and $baseTok -lt 8192) { 8192 } else { $baseTok }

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
    $sentPenalty = $false
    if ($PresencePenalty -gt 0 -and $PresencePenalty -le 2.0) {
        $payload.presence_penalty = [Math]::Round($PresencePenalty, 3)
        $sentPenalty = $true
    }
    if ($FrequencyPenalty -gt 0 -and $FrequencyPenalty -le 2.0) {
        $payload.frequency_penalty = [Math]::Round($FrequencyPenalty, 3)
        $sentPenalty = $true
    }
    if ($isVenice) {
        $payload.venice_parameters = @{ enable_thinking = [bool]$thinkingOn }
        if (-not $thinkingOn) { $payload.reasoning_effort = "none" }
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
        if (($sentPenalty -or $sentIncludeUsage) -and ($detailErr -match 'HTTP 400|HTTP 422') -and (-not $isNonParamErr)) {
            if ($sentIncludeUsage -and ($detailErr -match '(?i)stream_options|include_usage')) {
                Write-ServerLog "WARN" "上游 [$Provider/$Model] 不兼容 stream_options.include_usage，自动降级重试: $detailErr"
                return Invoke-LLMChatStream -Messages $Messages -Model $Model -Temp $Temp -ApiBase $ApiBase -ApiKey $ApiKey -RequiresKey $RequiresKey -Provider $Provider -Stage $Stage -OutStream $OutStream -MaxTokens $MaxTokens -TaskId $TaskId -Attempt $Attempt -PresencePenalty $PresencePenalty -FrequencyPenalty $FrequencyPenalty -IncludeUsage $false
            }
            if ($sentPenalty) {
                Write-ServerLog "WARN" "上游 [$Provider/$Model] 不兼容 penalty 参数，自动降级移除 penalty 重试一次: $detailErr"
                return Invoke-LLMChatStream -Messages $Messages -Model $Model -Temp $Temp -ApiBase $ApiBase -ApiKey $ApiKey -RequiresKey $RequiresKey -Provider $Provider -Stage $Stage -OutStream $OutStream -MaxTokens $MaxTokens -TaskId $TaskId -Attempt $Attempt -PresencePenalty 0 -FrequencyPenalty 0 -IncludeUsage $IncludeUsage
            }
            if ($sentIncludeUsage) {
                Write-ServerLog "WARN" "上游 [$Provider/$Model] 返回 400/422，自动降级移除 stream_options 重试一次: $detailErr"
                return Invoke-LLMChatStream -Messages $Messages -Model $Model -Temp $Temp -ApiBase $ApiBase -ApiKey $ApiKey -RequiresKey $RequiresKey -Provider $Provider -Stage $Stage -OutStream $OutStream -MaxTokens $MaxTokens -TaskId $TaskId -Attempt $Attempt -PresencePenalty $PresencePenalty -FrequencyPenalty $FrequencyPenalty -IncludeUsage $false
            }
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
            if ($OutStream) {
                try { Write-SseEvent $OutStream "usage" $recEntry } catch {}
            }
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
        [int]$Attempt = 1,
        [double]$PresencePenalty = 0,
        [double]$FrequencyPenalty = 0
    )
    $msgs = @(
        @{ role = "system"; content = $System },
        @{ role = "user"; content = $User }
    )
    return Invoke-LLMChatStream -Messages $msgs -Model $Model -Temp $Temp -ApiBase $ApiBase -ApiKey $ApiKey -RequiresKey $RequiresKey -Provider $Provider -Stage $Stage -OutStream $OutStream -MaxTokens $MaxTokens -TaskId $TaskId -Attempt $Attempt -PresencePenalty $PresencePenalty -FrequencyPenalty $FrequencyPenalty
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
        [string]$SceneText = "",
        [bool]$ExcludeCore = $false
    )
    $allChars = @()
    if ($BookId) {
        try {
            $loc = Resolve-BookDir -BookId $BookId -PreferArchived $PreferArchived
            $allChars = @(Read-JsonDir (Join-Path $loc.Dir "characters") | Where-Object { $_ -and $_.id } | Sort-Object id)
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
        foreach ($cObj in $allChars) {
            $cid = [string]$cObj.id
            if (-not $seen.Contains($cid)) { continue }
            if ($ExcludeCore -and (([string]$cObj.tier).ToLower() -ne "minor")) { continue }
            if ($cObj.content) { $blocks += [string]$cObj.content }
        }
    } elseif ($IncludeAllIfUnfiltered -and -not $ExcludeCore) {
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

function Merge-CharacterStageFields {
    param([string]$OldStage, [string]$NewStage)
    $oldClean = if ($OldStage) { $OldStage.Trim() } else { "" }
    $newClean = if ($NewStage) { $NewStage.Trim() } else { "" }
    if (-not $oldClean) { return $newClean }
    if (-not $newClean) { return $oldClean }

    # Parse bulleted key:value lines (* 字段名：值) so omitted custom template fields are 100% preserved!
    $parseFields = {
        param([string]$Txt)
        $ordered = [ordered]@{}
        $rawLines = @()
        foreach ($ln in ($Txt -split "`r?`n")) {
            $t = $ln.Trim()
            if (-not $t) { continue }
            if ($t -match '^[-*•]\s*(?:\*\*)?([^：:]{1,36}?)(?:\*\*)?\s*[：:]\s*(.*)$') {
                $k = $Matches[1].Trim()
                $v = $Matches[2].Trim()
                $ordered[$k] = $v
            } else {
                $rawLines += $t
            }
        }
        return @{ fields = $ordered; raw = $rawLines }
    }
    $oldP = & $parseFields $oldClean
    $newP = & $parseFields $newClean
    if ($oldP.fields.Count -eq 0 -or $newP.fields.Count -eq 0) {
        return $newClean
    }
    $merged = [ordered]@{}
    foreach ($k in $oldP.fields.Keys) { $merged[$k] = $oldP.fields[$k] }
    foreach ($nk in $newP.fields.Keys) {
        $nv = $newP.fields[$nk]
        if (-not [string]::IsNullOrWhiteSpace($nv)) {
            $merged[$nk] = $nv
        }
    }
    $outLines = @()
    foreach ($mk in $merged.Keys) {
        $outLines += "* ${mk}：$($merged[$mk])"
    }
    foreach ($rl in $newP.raw) { $outLines += $rl }
    return ($outLines -join "`n")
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
            $stageTxt = (([string]$u.stage).Trim() -replace '^(?:【当前阶段状态】[^\r\n]*\r?\n*)+', '').Trim()
            if (-not $stageTxt) { continue }
            $oldContent = [string]$match.content
            $oldStageSection = Extract-CharacterStageSection $oldContent
            $mergedStageTxt = Merge-CharacterStageFields -OldStage $oldStageSection -NewStage $stageTxt
            $safeStage = $mergedStageTxt -replace '\$', '$$'
            if ($oldContent -match '(?s)【当前阶段状态】.*') {
                $newContent = ($oldContent -replace '(?s)【当前阶段状态】.*', "【当前阶段状态】`n$safeStage").Trim()
            } else {
                $newContent = ($oldContent.Trim() + "`n`n【当前阶段状态】`n$mergedStageTxt")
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

# ==============================================================================
# PHASE 1: ATOMIC STATE LEDGER (Single Source of Truth for Dynamic Story State)
# ==============================================================================

function ConvertTo-OrderedData {
    param($Obj)
    if ($null -eq $Obj) { return $null }
    if ($Obj -is [string] -or $Obj -is [ValueType]) { return $Obj }
    if ($Obj -is [System.Collections.IDictionary]) {
        $ht = [ordered]@{}
        foreach ($k in $Obj.Keys) {
            $ht[[string]$k] = ConvertTo-OrderedData $Obj[$k]
        }
        return $ht
    }
    if ($Obj -is [System.Collections.IEnumerable]) {
        $list = New-Object System.Collections.ArrayList
        foreach ($item in $Obj) {
            [void]$list.Add((ConvertTo-OrderedData $item))
        }
        return ,([object[]]$list.ToArray())
    }
    if ($Obj -is [PSCustomObject]) {
        $ht = [ordered]@{}
        foreach ($prop in $Obj.PSObject.Properties) {
            $ht[[string]$prop.Name] = ConvertTo-OrderedData $prop.Value
        }
        return $ht
    }
    return $Obj
}

function Parse-LLMJsonSafe {
    param([string]$RawText)
    if ([string]::IsNullOrWhiteSpace($RawText)) { return $null }
    $clean = Clean-MarkdownFence (Strip-ThinkTags $RawText)
    $clean = $clean.Trim()
    # Try direct parse first
    if ($clean.StartsWith("{") -and $clean.EndsWith("}")) {
        try {
            $parsed = $clean | ConvertFrom-Json
            if ($null -ne $parsed) { return (ConvertTo-OrderedData $parsed) }
        } catch {}
    }
    # Scan for outermost balanced JSON object respecting string escapes
    $startIdx = $clean.IndexOf('{')
    if ($startIdx -lt 0) { return $null }
    $depth = 0
    $inStr = $false
    $escaped = $false
    $endIdx = -1
    for ($i = $startIdx; $i -lt $clean.Length; $i++) {
        $ch = $clean[$i]
        if ($inStr) {
            if ($escaped) {
                $escaped = $false
            } elseif ($ch -eq '\') {
                $escaped = $true
            } elseif ($ch -eq '"') {
                $inStr = $false
            }
        } else {
            if ($ch -eq '"') {
                $inStr = $true
            } elseif ($ch -eq '{') {
                $depth++
            } elseif ($ch -eq '}') {
                $depth--
                if ($depth -eq 0) {
                    $endIdx = $i
                    break
                }
            }
        }
    }
    if ($endIdx -gt $startIdx) {
        $slice = $clean.Substring($startIdx, $endIdx - $startIdx + 1)
        try {
            $parsed = $slice | ConvertFrom-Json
            if ($null -ne $parsed) { return (ConvertTo-OrderedData $parsed) }
        } catch {}
    }
    return $null
}

function New-EmptyStateLedger {
    param([string]$VolumeName = "")
    return [ordered]@{
        version            = 1
        ledger_dirty       = $false
        last_chapter_num   = 0
        last_chapter_title = ""
        progress           = [ordered]@{
            volume        = $VolumeName
            timeline      = ""
            main_conflict = ""
        }
        scene_freeze       = [ordered]@{
            exact_time         = ""
            exact_location     = ""
            present_characters = @()
            physical_state     = ""
            environment        = ""
            last_beat_hook     = ""
        }
        characters         = [ordered]@{}
        foreshadows        = @()
        next_hook          = [ordered]@{
            next_chapter_title = ""
            focus              = ""
            outline_conflicts  = @()
        }
    }
}

function Normalize-StateLedger {
    param($RawLedger, [string]$VolumeName = "")
    $base = New-EmptyStateLedger -VolumeName $VolumeName
    if ($null -eq $RawLedger) { return $base }
    $src = ConvertTo-OrderedData $RawLedger
    if (-not ($src -is [System.Collections.IDictionary])) { return $base }

    if ($src.Contains("version") -and $src["version"]) { $base["version"] = [int]$src["version"] }
    if ($src.Contains("ledger_dirty")) { $base["ledger_dirty"] = [bool]$src["ledger_dirty"] }
    if ($src.Contains("last_chapter_num") -and $null -ne $src["last_chapter_num"]) { $base["last_chapter_num"] = [int]$src["last_chapter_num"] }
    if ($src.Contains("last_chapter_title") -and $null -ne $src["last_chapter_title"]) { $base["last_chapter_title"] = [string]$src["last_chapter_title"] }

    if ($src.Contains("progress") -and ($src["progress"] -is [System.Collections.IDictionary])) {
        $p = $src["progress"]
        foreach ($k in @("volume", "timeline", "main_conflict")) {
            if ($p.Contains($k) -and $null -ne $p[$k]) { $base["progress"][$k] = ([string]$p[$k]).Trim() }
        }
    }
    if (-not $base["progress"]["volume"] -and $VolumeName) { $base["progress"]["volume"] = $VolumeName }

    if ($src.Contains("scene_freeze") -and ($src["scene_freeze"] -is [System.Collections.IDictionary])) {
        $sf = $src["scene_freeze"]
        foreach ($k in @("exact_time", "exact_location", "physical_state", "environment", "last_beat_hook")) {
            if ($sf.Contains($k) -and $null -ne $sf[$k]) { $base["scene_freeze"][$k] = ([string]$sf[$k]).Trim() }
        }
        if ($sf.Contains("present_characters") -and $null -ne $sf["present_characters"]) {
            $pc = @()
            foreach ($x in @($sf["present_characters"])) {
                $xs = ([string]$x).Trim()
                if ($xs -and ($pc -notcontains $xs)) { $pc += $xs }
            }
            $base["scene_freeze"]["present_characters"] = @($pc)
        }
    }

    if ($src.Contains("characters") -and ($src["characters"] -is [System.Collections.IDictionary])) {
        $charsOut = [ordered]@{}
        foreach ($ck in $src["characters"].Keys) {
            $cv = $src["characters"][$ck]
            if (-not ($cv -is [System.Collections.IDictionary])) { continue }
            $cid = Sanitize-Id ([string]$ck)
            if (-not $cid) { continue }
            $rels = [ordered]@{}
            if ($cv.Contains("relationships") -and ($cv["relationships"] -is [System.Collections.IDictionary])) {
                foreach ($rk in $cv["relationships"].Keys) {
                    $rv = ([string]$cv["relationships"][$rk]).Trim()
                    if ($rk -and $rv) { $rels[([string]$rk).Trim()] = $rv }
                }
            }
            $itemsArr = @()
            if ($cv.Contains("items") -and $null -ne $cv["items"]) {
                foreach ($it in @($cv["items"])) { $s = ([string]$it).Trim(); if ($s -and ($itemsArr -notcontains $s)) { $itemsArr += $s } }
            }
            $markersArr = @()
            if ($cv.Contains("physical_markers") -and $null -ne $cv["physical_markers"]) {
                foreach ($it in @($cv["physical_markers"])) { $s = ([string]$it).Trim(); if ($s -and ($markersArr -notcontains $s)) { $markersArr += $s } }
            }
            if ($cv.Contains("injuries") -and $null -ne $cv["injuries"]) {
                foreach ($it in @($cv["injuries"])) { $s = ([string]$it).Trim(); if ($s -and ($markersArr -notcontains $s)) { $markersArr += $s } }
            }
            $secArr = @()
            if ($cv.Contains("secrets_or_knowledge") -and $null -ne $cv["secrets_or_knowledge"]) {
                foreach ($it in @($cv["secrets_or_knowledge"])) { $s = ([string]$it).Trim(); if ($s -and ($secArr -notcontains $s)) { $secArr += $s } }
            }
            $charsOut[$cid] = [ordered]@{
                name                 = if ($cv.Contains("name") -and $cv["name"]) { ([string]$cv["name"]).Trim() } else { $cid }
                active               = if ($cv.Contains("active") -and $null -ne $cv["active"]) { [bool]$cv["active"] } else { $true }
                location             = if ($cv.Contains("location") -and $null -ne $cv["location"]) { ([string]$cv["location"]).Trim() } else { "" }
                attire               = if ($cv.Contains("attire") -and $null -ne $cv["attire"]) { ([string]$cv["attire"]).Trim() } else { "" }
                mood_residual        = if ($cv.Contains("mood_residual") -and $null -ne $cv["mood_residual"]) { ([string]$cv["mood_residual"]).Trim() } else { "" }
                intimacy_boundary    = if ($cv.Contains("intimacy_boundary") -and $null -ne $cv["intimacy_boundary"]) { ([string]$cv["intimacy_boundary"]).Trim() } else { "" }
                status_tag           = if ($cv.Contains("status_tag") -and $null -ne $cv["status_tag"]) { ([string]$cv["status_tag"]).Trim() } else { "" }
                relationships        = $rels
                items                = @($itemsArr)
                physical_markers     = @($markersArr)
                secrets_or_knowledge = @($secArr)
            }
        }
        $base["characters"] = $charsOut
    }

    if ($src.Contains("foreshadows") -and $null -ne $src["foreshadows"]) {
        $fsOut = @()
        foreach ($f in @($src["foreshadows"])) {
            if (-not ($f -is [System.Collections.IDictionary])) { continue }
            $fid = if ($f.Contains("id") -and $f["id"]) { ([string]$f["id"]).Trim() } else { "" }
            $fcont = if ($f.Contains("content") -and $f["content"]) { ([string]$f["content"]).Trim() } else { "" }
            if (-not $fid -and -not $fcont) { continue }
            $fsOut += [ordered]@{
                id                = $fid
                content           = $fcont
                planted_chapter   = if ($f.Contains("planted_chapter") -and $null -ne $f["planted_chapter"]) { [string]$f["planted_chapter"] } else { "-" }
                status            = if ($f.Contains("status") -and $f["status"]) { ([string]$f["status"]).Trim() } else { "待推进" }
                trigger_condition = if ($f.Contains("trigger_condition") -and $f["trigger_condition"]) { ([string]$f["trigger_condition"]).Trim() } else { "" }
            }
        }
        $base["foreshadows"] = @($fsOut)
    }

    if ($src.Contains("next_hook") -and ($src["next_hook"] -is [System.Collections.IDictionary])) {
        $nh = $src["next_hook"]
        if ($nh.Contains("next_chapter_title") -and $null -ne $nh["next_chapter_title"]) { $base["next_hook"]["next_chapter_title"] = ([string]$nh["next_chapter_title"]).Trim() }
        if ($nh.Contains("focus") -and $null -ne $nh["focus"]) { $base["next_hook"]["focus"] = ([string]$nh["focus"]).Trim() }
        if ($nh.Contains("outline_conflicts") -and $null -ne $nh["outline_conflicts"]) {
            $oc = @()
            foreach ($x in @($nh["outline_conflicts"])) { $s = ([string]$x).Trim(); if ($s) { $oc += $s } }
            $base["next_hook"]["outline_conflicts"] = @($oc)
        }
    }

    return $base
}

function Read-StateLedger {
    param([string]$BookDir)
    if (-not $BookDir) { return $null }
    $p = Join-Path $BookDir "state_ledger.json"
    if (-not (Test-Path $p -PathType Leaf)) { return $null }
    try {
        $raw = Read-TextSafe $p
        if ([string]::IsNullOrWhiteSpace($raw)) { return $null }
        $parsed = $raw | ConvertFrom-Json
        if ($null -eq $parsed) { return $null }
        return (Normalize-StateLedger -RawLedger $parsed)
    } catch {
        Write-ServerLog "WARN" "读取 state_ledger.json 失败 ($p): $($_.Exception.Message)"
        return $null
    }
}

function Write-StateLedger {
    param([string]$BookDir, $Ledger)
    if (-not $BookDir -or $null -eq $Ledger) { return }
    $norm = Normalize-StateLedger -RawLedger $Ledger
    $p = Join-Path $BookDir "state_ledger.json"
    $json = ConvertTo-Json -InputObject $norm -Depth 10
    Write-TextSafe $p $json
}

function Save-StateLedgerSnapshot {
    param([string]$BookDir, [string]$TagSuffix)
    if (-not $BookDir) { return }
    $src = Join-Path $BookDir "state_ledger.json"
    if (-not (Test-Path $src -PathType Leaf)) { return }
    $bakDir = Join-Path $BookDir "_backups"
    if (-not (Test-Path $bakDir)) { New-Item -ItemType Directory -Path $bakDir -Force | Out-Null }
    $snapFile = Join-Path $bakDir ("ledger_" + (Get-Date -Format "yyyyMMdd_HHmmss_fff") + $TagSuffix + ".json")
    Write-TextSafe $snapFile (Read-TextSafe $src)
    $allBaks = @(Get-ChildItem -Path $bakDir -Filter "ledger_*.json" -File -ErrorAction SilentlyContinue | Sort-Object Name -Descending)
    $chapBaks = @($allBaks | Where-Object { $_.Name -match '__before_第' })
    $otherBaks = @($allBaks | Where-Object { $_.Name -notmatch '__before_第' })
    foreach ($ob in ($chapBaks | Select-Object -Skip 300)) { Remove-Item $ob.FullName -Force -ErrorAction SilentlyContinue }
    foreach ($ob in ($otherBaks | Select-Object -Skip 12)) { Remove-Item $ob.FullName -Force -ErrorAction SilentlyContinue }
}

function Find-PreChapterLedgerSnapshot {
    param([string]$BookDir, [int]$ChapterNum)
    if (-not $BookDir -or $ChapterNum -le 0) { return $null }
    $bakDir = Join-Path $BookDir "_backups"
    if (-not (Test-Path $bakDir)) { return $null }
    $p3 = ("before_第{0:D3}章" -f $ChapterNum)
    $pRaw = ("before_第{0}章" -f $ChapterNum)
    $candidates = @(Get-ChildItem -Path $bakDir -Filter "ledger_*.json" -File -ErrorAction SilentlyContinue | Sort-Object Name -Descending)
    foreach ($f in $candidates) {
        if ($f.Name -match [regex]::Escape($p3) -or $f.Name -match ([regex]::Escape($pRaw) + '($|[^0-9])')) {
            return $f
        }
    }
    return $null
}

function Get-PreviousChapterTailForChapter {
    param(
        [string]$BookDir,
        $Detail,
        [int]$CurrentChapterNum = 0,
        [int]$MaxChars = 800
    )
    if (-not $BookDir -or -not $Detail) { return @{ name = ""; tail = "" } }
    $allChaps = @()
    foreach ($v in @($Detail.volumes)) {
        foreach ($c in @($v.chapters)) {
            $allChaps += $c
        }
    }
    if ($allChaps.Count -eq 0) { return @{ name = ""; tail = "" } }
    $sorted = @($allChaps | Sort-Object @{ Expression = { if ([int]$_.chapter_num -gt 0) { [int]$_.chapter_num } else { 999999 } } }, rel_path)
    $prevChap = $null
    if ($CurrentChapterNum -gt 0) {
        $prevChap = @($sorted | Where-Object { [int]$_.chapter_num -gt 0 -and [int]$_.chapter_num -lt $CurrentChapterNum } | Select-Object -Last 1)
        if ($prevChap.Count -gt 0) { $prevChap = $prevChap[0] } else { $prevChap = $null }
    } else {
        $prevChap = $sorted[$sorted.Count - 1]
    }
    if (-not $prevChap) { return @{ name = ""; tail = "" } }
    $p = Join-Path $BookDir ("chapters\" + $prevChap.rel_path)
    if (-not (Test-Path $p -PathType Leaf)) { return @{ name = ""; tail = "" } }
    $full = Read-TextSafe $p
    $tail = if ($full.Length -gt $MaxChars) { $full.Substring($full.Length - $MaxChars) } else { $full }
    return @{ name = [string]$prevChap.rel_path; tail = $tail }
}

function Format-SceneFreezeText {
    param($Ledger)
    if ($null -eq $Ledger) { return "" }
    $norm = Normalize-StateLedger -RawLedger $Ledger
    $sf = $norm["scene_freeze"]
    $parts = @()
    if ($sf["exact_time"]) { $parts += "* **定格时刻**：$($sf['exact_time'])" }
    if ($sf["exact_location"]) { $parts += "* **定格地点**：$($sf['exact_location'])" }
    if ($sf["present_characters"] -and @($sf["present_characters"]).Count -gt 0) {
        $parts += "* **在场人员**：$(@($sf['present_characters']) -join '、')"
    }
    if ($sf["physical_state"]) { $parts += "* **人物体态/持有物/伤势**：$($sf['physical_state'])" }
    if ($sf["environment"]) { $parts += "* **环境与氛围**：$($sf['environment'])" }
    if ($sf["last_beat_hook"]) { $parts += "* **上章末瞬间定格**：$($sf['last_beat_hook'])" }
    return ($parts -join "`n")
}

function Format-LedgerContinuityAnchors {
    param($Ledger)
    if ($null -eq $Ledger) { return "" }
    $L = Normalize-StateLedger -RawLedger $Ledger
    $rows = @()
    foreach ($ck in $L["characters"].Keys) {
        $c = $L["characters"][$ck]
        if (-not $c -or ($null -ne $c["active"] -and -not [bool]$c["active"])) { continue }
        $seg = @()
        if ($c["location"]) { $seg += "位置：$($c['location'])" }
        if ($c["attire"]) { $seg += "穿着：$($c['attire'])" }
        if ($c["mood_residual"]) { $seg += "心情余温：$($c['mood_residual'])" }
        if ($c["intimacy_boundary"]) { $seg += "亲密边界：$($c['intimacy_boundary'])" }
        if ($c["physical_markers"] -and @($c["physical_markers"]).Count -gt 0) { $seg += "伤势/留痕/生理态：" + (@($c["physical_markers"]) -join "、") }
        if ($seg.Count -gt 0) {
            $rows += "- **$($c['name'])**：" + ($seg -join "｜")
        }
    }
    return ($rows -join "`n")
}

function Escape-MdTableCell {
    param([string]$Text)
    if (-not $Text) { return "-" }
    $s = ($Text -replace '[\r\n]+', '；').Trim()
    $s = $s -replace '\|', '／'
    if (-not $s) { return "-" }
    return $s
}

function Render-TrackerMarkdownFromLedger {
    param($Ledger, [string]$BookTitle = "")
    $L = Normalize-StateLedger -RawLedger $Ledger
    $titlePart = if ($BookTitle) { "$BookTitle · " } else { "" }
    $lines = New-Object System.Collections.ArrayList
    [void]$lines.Add("# 02_记忆与状态追踪表（${titlePart}热态滚动表 · 账本自动渲染）")
    [void]$lines.Add("")
    [void]$lines.Add("## 1. 当前进度与局面")
    $volStr = if ($L["progress"]["volume"]) { $L["progress"]["volume"] } else { "当前卷" }
    $chapProg = if ([int]$L["last_chapter_num"] -gt 0) {
        "已落地至第$('{0:D3}' -f [int]$L['last_chapter_num'])章" + $(if ($L["last_chapter_title"]) { "（$($L['last_chapter_title'])）" } else { "" })
    } else {
        "尚未开篇"
    }
    [void]$lines.Add("* **当前卷 / 进度**：$volStr · $chapProg")
    [void]$lines.Add("* **当前时间**：$(if ($L['progress']['timeline']) { $L['progress']['timeline'] } else { '待明确' })")
    [void]$lines.Add("* **当前主矛盾**：$(if ($L['progress']['main_conflict']) { $L['progress']['main_conflict'] } else { '待推进' })")
    [void]$lines.Add("")

    [void]$lines.Add("## 2. 活跃角色当前态")
    [void]$lines.Add("| 角色 | 位置与穿着仪容 | 心情余温与亲密/关系水位 | 持有物/痕迹与生理态/隐秘 |")
    [void]$lines.Add("| :--- | :--- | :--- | :--- |")
    $charRowCount = 0
    foreach ($ck in $L["characters"].Keys) {
        $c = $L["characters"][$ck]
        if (-not $c -or ($null -ne $c["active"] -and -not [bool]$c["active"])) { continue }
        $charRowCount++
        $nameCol = "**" + (Escape-MdTableCell ([string]$c["name"])) + "**"
        $locParts = @()
        if ($c["location"]) { $locParts += "位置：" + [string]$c["location"] }
        if ($c["attire"]) { $locParts += "穿着：" + [string]$c["attire"] }
        $locCol = Escape-MdTableCell ($locParts -join "；")

        $relParts = @()
        if ($c["mood_residual"]) { $relParts += "心情余温：" + [string]$c["mood_residual"] }
        if ($c["intimacy_boundary"]) { $relParts += "亲密边界：" + [string]$c["intimacy_boundary"] }
        if ($c["status_tag"]) { $relParts += [string]$c["status_tag"] }
        if ($c["relationships"] -is [System.Collections.IDictionary]) {
            foreach ($rk in $c["relationships"].Keys) {
                $relParts += "对${rk}：$($c['relationships'][$rk])"
            }
        }
        $relCol = Escape-MdTableCell ($relParts -join "；")

        $detailParts = @()
        if ($c["items"] -and @($c["items"]).Count -gt 0) { $detailParts += "持有：" + (@($c["items"]) -join "、") }
        if ($c["physical_markers"] -and @($c["physical_markers"]).Count -gt 0) { $detailParts += "伤势/留痕：" + (@($c["physical_markers"]) -join "、") }
        if ($c["secrets_or_knowledge"] -and @($c["secrets_or_knowledge"]).Count -gt 0) { $detailParts += "认知/隐秘：" + (@($c["secrets_or_knowledge"]) -join "；") }
        $detailCol = Escape-MdTableCell ($detailParts -join "；")
        [void]$lines.Add("| $nameCol | $locCol | $relCol | $detailCol |")
    }
    if ($charRowCount -eq 0) {
        [void]$lines.Add("| （暂无活跃角色） | - | - | - |")
    }
    [void]$lines.Add("")

    [void]$lines.Add("## 3. 活跃伏笔账本（仅保留未回收）")
    [void]$lines.Add("| ID | 伏笔内容 | 埋设章 | 进度 | 触发/回收条件 |")
    [void]$lines.Add("| :--- | :--- | :--- | :--- | :--- |")
    $fsArr = @($L["foreshadows"])
    if ($fsArr.Count -gt 0) {
        foreach ($f in $fsArr) {
            $fid = Escape-MdTableCell ([string]$f["id"])
            $fc = Escape-MdTableCell ([string]$f["content"])
            $fp = Escape-MdTableCell ([string]$f["planted_chapter"])
            $fst = Escape-MdTableCell ([string]$f["status"])
            $ftr = Escape-MdTableCell ([string]$f["trigger_condition"])
            [void]$lines.Add("| $fid | $fc | $fp | $fst | $ftr |")
        }
    } else {
        [void]$lines.Add("| - | （当前无待回收伏笔） | - | - | - |")
    }
    [void]$lines.Add("")

    [void]$lines.Add("## 4. 上章定格与下章衔接")
    $sf = $L["scene_freeze"]
    $physChunks = @()
    if ($sf["exact_time"]) { $physChunks += "时间：$($sf['exact_time'])" }
    if ($sf["exact_location"]) { $physChunks += "地点：$($sf['exact_location'])" }
    if ($sf["present_characters"] -and @($sf["present_characters"]).Count -gt 0) { $physChunks += "在场：" + (@($sf["present_characters"]) -join "、") }
    if ($sf["physical_state"]) { $physChunks += "状态：$($sf['physical_state'])" }
    if ($sf["environment"]) { $physChunks += "环境：$($sf['environment'])" }
    if ($physChunks.Count -gt 0) {
        [void]$lines.Add("* **上章物理定格**：" + ($physChunks -join "｜"))
    }
    [void]$lines.Add("* **上章收尾定格**：$(if ($sf['last_beat_hook']) { $sf['last_beat_hook'] } else { '尚未开篇' })")
    $nhTitle = if ($L["next_hook"]["next_chapter_title"]) { "（《$($L['next_hook']['next_chapter_title'])》）" } else { "" }
    $nhFocus = if ($L["next_hook"]["focus"]) { $L["next_hook"]["focus"] } else { "按下一章独立细纲推进核心冲突" }
    [void]$lines.Add("* **下章推进焦点${nhTitle}**：$nhFocus")
    $conflicts = @($L["next_hook"]["outline_conflicts"])
    if ($conflicts.Count -gt 0) {
        [void]$lines.Add("* **⚠️ 下章细纲校准提醒**：" + ($conflicts -join "；"))
    }

    return (($lines -join "`n").TrimEnd() + "`n")
}

function Remove-FuzzyItemsFromList {
    param([array]$SourceList, [array]$ToRemove)
    $out = @()
    $remClean = @()
    foreach ($r in @($ToRemove)) {
        $rs = ([string]$r).Trim()
        if ($rs) { $remClean += $rs }
    }
    foreach ($it in @($SourceList)) {
        $s = ([string]$it).Trim()
        if (-not $s) { continue }
        $drop = $false
        foreach ($rc in $remClean) {
            if ($s -eq $rc -or ($rc.Length -ge 2 -and $s.Contains($rc)) -or ($s.Length -ge 2 -and $rc.Contains($s))) {
                $drop = $true
                break
            }
        }
        if (-not $drop) { $out += $s }
    }
    return ,$out
}

function Add-UniqueItemsToList {
    param([array]$SourceList, [array]$ToAdd)
    $out = @()
    foreach ($it in @($SourceList)) {
        $s = ([string]$it).Trim()
        if ($s -and ($out -notcontains $s)) { $out += $s }
    }
    foreach ($a in @($ToAdd)) {
        $as = ([string]$a).Trim()
        if (-not $as -or $as -match '^(无|无伤|无变化|none)$') { continue }
        $dup = $false
        foreach ($ex in $out) {
            if ($ex -eq $as) { $dup = $true; break }
        }
        if (-not $dup) { $out += $as }
    }
    return ,$out
}

function Merge-StateLedgerPatch {
    param(
        $BaseLedger,
        $Patch,
        [int]$ChapterNum = 0,
        [string]$ChapterTitle = "",
        [string]$VolumeName = ""
    )
    # Deep-clone base ledger cleanly
    $baseNorm = Normalize-StateLedger -RawLedger $BaseLedger -VolumeName $VolumeName
    $clonedJson = ConvertTo-Json -InputObject $baseNorm -Depth 10
    $L = Normalize-StateLedger -RawLedger ($clonedJson | ConvertFrom-Json) -VolumeName $VolumeName
    $P = ConvertTo-OrderedData $Patch

    $summary = @()
    $resolvedIds = @()
    $L["ledger_dirty"] = $false
    if ($ChapterNum -gt 0) { $L["last_chapter_num"] = $ChapterNum }
    if ($ChapterTitle) { $L["last_chapter_title"] = $ChapterTitle }
    if ($VolumeName) { $L["progress"]["volume"] = $VolumeName }

    if (-not ($P -is [System.Collections.IDictionary])) {
        return @{ ledger = $L; summary = @("无增量变更"); resolved_foreshadows = @() }
    }

    # 1. Progress
    if ($P.Contains("progress") -and ($P["progress"] -is [System.Collections.IDictionary])) {
        $pp = $P["progress"]
        if ($pp.Contains("timeline") -and ([string]$pp["timeline"]).Trim()) {
            $L["progress"]["timeline"] = ([string]$pp["timeline"]).Trim()
        }
        if ($pp.Contains("main_conflict") -and ([string]$pp["main_conflict"]).Trim()) {
            $L["progress"]["main_conflict"] = ([string]$pp["main_conflict"]).Trim()
        }
        if ($pp.Contains("volume") -and ([string]$pp["volume"]).Trim()) {
            $L["progress"]["volume"] = ([string]$pp["volume"]).Trim()
        }
    }

    # 2. Scene Freeze (physical snapshot at chapter end)
    if ($P.Contains("scene_freeze") -and ($P["scene_freeze"] -is [System.Collections.IDictionary])) {
        $psf = $P["scene_freeze"]
        foreach ($fk in @("exact_time", "exact_location", "physical_state", "environment", "last_beat_hook")) {
            if ($psf.Contains($fk) -and ([string]$psf[$fk]).Trim()) {
                $L["scene_freeze"][$fk] = ([string]$psf[$fk]).Trim()
            }
        }
        if ($psf.Contains("present_characters") -and $null -ne $psf["present_characters"]) {
            $pc = @()
            foreach ($x in @($psf["present_characters"])) {
                $xs = ([string]$x).Trim()
                if ($xs -and ($pc -notcontains $xs)) { $pc += $xs }
            }
            if ($pc.Count -gt 0) { $L["scene_freeze"]["present_characters"] = @($pc) }
        }
        $summary += "物理定格已更新"
    }

    # 3. Character Deltas (field-preserving atomic patch; untouched characters stay 100% intact)
    $charTouchCount = 0
    $itemAddLog = @()
    $injAddLog = @()
    if ($P.Contains("character_deltas") -and $null -ne $P["character_deltas"]) {
        foreach ($delta in @($P["character_deltas"])) {
            if (-not ($delta -is [System.Collections.IDictionary])) { continue }
            $dId = if ($delta.Contains("id") -and $delta["id"]) { Sanitize-Id ([string]$delta["id"]) } else { "" }
            $dName = if ($delta.Contains("name") -and $delta["name"]) { ([string]$delta["name"]).Trim() } else { "" }
            $dBase = Get-CharacterBaseName $dName
            if (-not $dId -and -not $dName) { continue }

            # Match existing character key by exact ID or base name to prevent duplicates
            $targetKey = ""
            if ($dId -and $L["characters"].Contains($dId)) {
                $targetKey = $dId
            } elseif ($dBase) {
                foreach ($ek in $L["characters"].Keys) {
                    $eBase = Get-CharacterBaseName ([string]$L["characters"][$ek]["name"])
                    if ($eBase -and $eBase -eq $dBase) { $targetKey = $ek; break }
                }
            }
            if (-not $targetKey) {
                $targetKey = if ($dId) { $dId } else { Sanitize-Id ("char_" + $dName) }
                if (-not $targetKey) { $targetKey = "char_" + [Guid]::NewGuid().ToString("N").Substring(0, 6) }
                $L["characters"][$targetKey] = [ordered]@{
                    name                 = if ($dName) { $dName } else { $targetKey }
                    active               = $true
                    location             = ""
                    attire               = ""
                    mood_residual        = ""
                    intimacy_boundary    = ""
                    status_tag           = ""
                    relationships        = [ordered]@{}
                    items                = @()
                    physical_markers     = @()
                    secrets_or_knowledge = @()
                }
            }
            $cur = $L["characters"][$targetKey]
            $charTouchCount++

            if ($dName) { $cur["name"] = $dName }
            if ($delta.Contains("active") -and $null -ne $delta["active"]) { $cur["active"] = [bool]$delta["active"] }
            if ($delta.Contains("location") -and ([string]$delta["location"]).Trim()) { $cur["location"] = ([string]$delta["location"]).Trim() }
            if ($delta.Contains("attire") -and ([string]$delta["attire"]).Trim()) { $cur["attire"] = ([string]$delta["attire"]).Trim() }
            if ($delta.Contains("mood_residual") -and ([string]$delta["mood_residual"]).Trim()) { $cur["mood_residual"] = ([string]$delta["mood_residual"]).Trim() }
            if ($delta.Contains("intimacy_boundary") -and ([string]$delta["intimacy_boundary"]).Trim()) { $cur["intimacy_boundary"] = ([string]$delta["intimacy_boundary"]).Trim() }
            if ($delta.Contains("status_tag") -and ([string]$delta["status_tag"]).Trim()) { $cur["status_tag"] = ([string]$delta["status_tag"]).Trim() }

            if ($delta.Contains("relationships_update") -and ($delta["relationships_update"] -is [System.Collections.IDictionary])) {
                foreach ($rk in $delta["relationships_update"].Keys) {
                    $rv = ([string]$delta["relationships_update"][$rk]).Trim()
                    if ($rk -and $rv) { $cur["relationships"][([string]$rk).Trim()] = $rv }
                }
            }
            if ($delta.Contains("items_remove") -and $null -ne $delta["items_remove"]) {
                $cur["items"] = Remove-FuzzyItemsFromList -SourceList @($cur["items"]) -ToRemove @($delta["items_remove"])
            }
            if ($delta.Contains("items_add") -and $null -ne $delta["items_add"]) {
                $addIt = @($delta["items_add"] | ForEach-Object { ([string]$_).Trim() } | Where-Object { $_ -and $_ -notmatch '^(无|none)$' })
                if ($addIt.Count -gt 0) { $itemAddLog += $addIt }
                $cur["items"] = Add-UniqueItemsToList -SourceList @($cur["items"]) -ToAdd $addIt
            }
            # Accept both v2 physical_markers_* and legacy injuries_* cleanly
            $remMarkers = @()
            if ($delta.Contains("physical_markers_remove") -and $null -ne $delta["physical_markers_remove"]) { $remMarkers += @($delta["physical_markers_remove"]) }
            if ($delta.Contains("injuries_remove") -and $null -ne $delta["injuries_remove"]) { $remMarkers += @($delta["injuries_remove"]) }
            if ($remMarkers.Count -gt 0) {
                $cur["physical_markers"] = Remove-FuzzyItemsFromList -SourceList @($cur["physical_markers"]) -ToRemove $remMarkers
            }
            $addMarkersRaw = @()
            if ($delta.Contains("physical_markers_add") -and $null -ne $delta["physical_markers_add"]) { $addMarkersRaw += @($delta["physical_markers_add"]) }
            if ($delta.Contains("injuries_add") -and $null -ne $delta["injuries_add"]) { $addMarkersRaw += @($delta["injuries_add"]) }
            if ($addMarkersRaw.Count -gt 0) {
                $addInj = @($addMarkersRaw | ForEach-Object { ([string]$_).Trim() } | Where-Object { $_ -and $_ -notmatch '^(无|无伤|无痕迹|none)$' })
                if ($addInj.Count -gt 0) { $injAddLog += $addInj }
                $cur["physical_markers"] = Add-UniqueItemsToList -SourceList @($cur["physical_markers"]) -ToAdd $addInj
            }
            if ($delta.Contains("secrets_remove") -and $null -ne $delta["secrets_remove"]) {
                $cur["secrets_or_knowledge"] = Remove-FuzzyItemsFromList -SourceList @($cur["secrets_or_knowledge"]) -ToRemove @($delta["secrets_remove"])
            }
            if ($delta.Contains("secrets_add") -and $null -ne $delta["secrets_add"]) {
                $cur["secrets_or_knowledge"] = Add-UniqueItemsToList -SourceList @($cur["secrets_or_knowledge"]) -ToAdd @($delta["secrets_add"])
            }
        }
    }
    if ($charTouchCount -gt 0) { $summary += "角色状态增量: ${charTouchCount}人" }
    if ($itemAddLog.Count -gt 0) { $summary += "+物品: $(($itemAddLog | Select-Object -First 3) -join '、')" }
    if ($injAddLog.Count -gt 0) { $summary += "+伤势: $(($injAddLog | Select-Object -First 3) -join '、')" }

    # 4. Foreshadow Ops (add / update / resolve; untouched foreshadows stay 100% intact)
    $fsList = New-Object System.Collections.ArrayList
    foreach ($exF in @($L["foreshadows"])) { [void]$fsList.Add($exF) }
    $fsAddCnt = 0; $fsUpdCnt = 0
    if ($P.Contains("foreshadow_ops") -and $null -ne $P["foreshadow_ops"]) {
        foreach ($opObj in @($P["foreshadow_ops"])) {
            if (-not ($opObj -is [System.Collections.IDictionary])) { continue }
            $op = if ($opObj.Contains("op")) { ([string]$opObj["op"]).Trim().ToLower() } else { "" }
            $fid = if ($opObj.Contains("id") -and $opObj["id"]) { ([string]$opObj["id"]).Trim().ToUpper() } else { "" }
            $fcont = if ($opObj.Contains("content") -and $opObj["content"]) { ([string]$opObj["content"]).Trim() } else { "" }
            $fstat = if ($opObj.Contains("status") -and $opObj["status"]) { ([string]$opObj["status"]).Trim() } else { "" }
            $ftrig = if ($opObj.Contains("trigger_condition") -and $opObj["trigger_condition"]) { ([string]$opObj["trigger_condition"]).Trim() } else { "" }

            if ($op -eq "resolve") {
                $removedIdx = -1
                for ($i = 0; $i -lt $fsList.Count; $i++) {
                    $ef = $fsList[$i]
                    $matchById = ($fid -and ([string]$ef["id"]).ToUpper() -eq $fid)
                    $matchByText = (-not $fid -and $fcont -and ([string]$ef["content"]).Contains($fcont))
                    if ($matchById -or $matchByText) { $removedIdx = $i; break }
                }
                if ($removedIdx -ge 0) {
                    $rid = [string]$fsList[$removedIdx]["id"]
                    $resolvedIds += $(if ($rid) { $rid } else { $fid })
                    $fsList.RemoveAt($removedIdx)
                }
            } elseif ($op -eq "update") {
                $foundIdx = -1
                for ($i = 0; $i -lt $fsList.Count; $i++) {
                    $ef = $fsList[$i]
                    if ($fid -and ([string]$ef["id"]).ToUpper() -eq $fid) { $foundIdx = $i; break }
                    if (-not $fid -and $fcont -and ([string]$ef["content"]).Contains($fcont)) { $foundIdx = $i; break }
                }
                if ($foundIdx -ge 0) {
                    if ($fcont) { $fsList[$foundIdx]["content"] = $fcont }
                    if ($fstat) { $fsList[$foundIdx]["status"] = $fstat }
                    if ($ftrig) { $fsList[$foundIdx]["trigger_condition"] = $ftrig }
                    $fsUpdCnt++
                }
            } elseif ($op -eq "add" -and $fcont) {
                # Deduplicate by existing ID or near-identical content
                $dupIdx = -1
                for ($i = 0; $i -lt $fsList.Count; $i++) {
                    if (($fid -and ([string]$fsList[$i]["id"]).ToUpper() -eq $fid) -or ([string]$fsList[$i]["content"]) -eq $fcont) {
                        $dupIdx = $i; break
                    }
                }
                if ($dupIdx -ge 0) {
                    if ($fstat) { $fsList[$dupIdx]["status"] = $fstat }
                    if ($ftrig) { $fsList[$dupIdx]["trigger_condition"] = $ftrig }
                    $fsUpdCnt++
                } else {
                    if (-not $fid) {
                        $maxNum = 0
                        foreach ($ef in $fsList) {
                            if (([string]$ef["id"]) -match '^F0*(\d+)$') {
                                $n = [int]$Matches[1]
                                if ($n -gt $maxNum) { $maxNum = $n }
                            }
                        }
                        $fid = ("F{0:D2}" -f ($maxNum + 1))
                    }
                    $plantedStr = if ($ChapterNum -gt 0) { "第$('{0:D3}' -f $ChapterNum)章" } else { "-" }
                    [void]$fsList.Add([ordered]@{
                        id                = $fid
                        content           = $fcont
                        planted_chapter   = $plantedStr
                        status            = if ($fstat) { $fstat } else { "新埋设" }
                        trigger_condition = $ftrig
                    })
                    $fsAddCnt++
                }
            }
        }
    }
    $L["foreshadows"] = @($fsList.ToArray())
    if ($fsAddCnt -gt 0) { $summary += "+新伏笔: ${fsAddCnt}条" }
    if ($fsUpdCnt -gt 0) { $summary += "推进伏笔: ${fsUpdCnt}条" }
    if ($resolvedIds.Count -gt 0) { $summary += "回收伏笔: $($resolvedIds -join '、')" }

    return @{
        ledger               = $L
        summary              = @($summary)
        resolved_foreshadows = @($resolvedIds)
    }
}

function Convert-TrackerMarkdownToLedgerViaLLM {
    param(
        [string]$TrackerMd,
        $Characters,
        [string]$VolumeName = "",
        [int]$LastChapNum = 0,
        [string]$LastChapTitle = "",
        $Llm,
        [string]$TaskId = ""
    )
    if ([string]::IsNullOrWhiteSpace($TrackerMd) -or $TrackerMd.Length -lt 40) {
        $empty = New-EmptyStateLedger -VolumeName $VolumeName
        $empty["last_chapter_num"] = $LastChapNum
        $empty["last_chapter_title"] = $LastChapTitle
        return $empty
    }
    $charRef = @()
    foreach ($c in @($Characters)) {
        if ($c -and $c.id) { $charRef += "- id=$($c.id) | name=$($c.name)" }
    }
    $sys = "你是小说状态数据结构化转换器。请把下方旧版 Markdown《02_记忆与状态追踪表》无损转为严格 JSON（只输出纯 JSON 对象，严禁任何解释或代码块围栏），完整保留所有角色的穿着仪容、心情余温、亲密边界、物品、伤势与留痕、位置、关系、隐秘与全部未回收伏笔！`n" +
           "目标 JSON Schema：`n" +
           '{"version":2,"last_chapter_num":0,"last_chapter_title":"","progress":{"volume":"","timeline":"","main_conflict":""},"scene_freeze":{"exact_time":"","exact_location":"","present_characters":[],"physical_state":"","environment":"","last_beat_hook":""},"characters":{"角色id":{"name":"","active":true,"location":"","attire":"","mood_residual":"","intimacy_boundary":"","status_tag":"","relationships":{"对方名":"关系描述"},"items":[],"physical_markers":[],"secrets_or_knowledge":[]}},"foreshadows":[{"id":"F01","content":"","planted_chapter":"","status":"","trigger_condition":""}],"next_hook":{"next_chapter_title":"","focus":"","outline_conflicts":[]}}'
    $usr = "=== 已有角色卡 ID 映射参考 ===`n$(if ($charRef.Count -gt 0) { $charRef -join "`n" } else { '（无）' })`n`n=== 待转换的旧版追踪表 ===`n$TrackerMd"
    $raw = Invoke-LLMOnce -System $sys -User $usr -Model $Llm.Model -Temp 0.1 -ApiBase $Llm.Cfg.ApiBase -ApiKey $Llm.Cfg.ApiKey -RequiresKey $Llm.Cfg.RequiresKey -Provider $Llm.Provider -MaxTokens 4096 -TaskId $TaskId
    $parsed = Parse-LLMJsonSafe $raw
    if ($null -eq $parsed) {
        $fallback = New-EmptyStateLedger -VolumeName $VolumeName
        $fallback["last_chapter_num"] = $LastChapNum
        $fallback["last_chapter_title"] = $LastChapTitle
        return $fallback
    }
    $norm = Normalize-StateLedger -RawLedger $parsed -VolumeName $VolumeName
    if ($LastChapNum -gt 0 -and [int]$norm["last_chapter_num"] -le 0) { $norm["last_chapter_num"] = $LastChapNum }
    if ($LastChapTitle -and -not $norm["last_chapter_title"]) { $norm["last_chapter_title"] = $LastChapTitle }
    $norm["ledger_dirty"] = $false
    return $norm
}

function Invoke-ChapterFactPatchViaLLM {
    param(
        $BaseLedger,
        [string]$ChapterTitle,
        [string]$ChapterContent,
        $Characters,
        [string]$CharTemplate,
        [string]$AuditReport = "",
        [bool]$ForRebuild = $false,
        $Llm,
        [string]$TaskId = ""
    )
    # Build compact character ID reference for matching & long-term stage transitions
    $charRefLines = @()
    foreach ($ch in @($Characters)) {
        if (-not $ch -or -not $ch.id) { continue }
        $isCore = ([string]$ch.tier).ToLower() -ne "minor"
        $bName = Get-CharacterBaseName ([string]$ch.name)
        $mentioned = ($bName -and $bName.Length -ge 2 -and $ChapterContent.Contains($bName))
        if ($isCore -or $mentioned) {
            $tTag = if ($isCore) { "core" } else { "minor" }
            $curStage = Extract-CharacterStageSection ([string]$ch.content)
            $stageShort = if ($curStage) { ($curStage -replace '[\r\n]+', ' / ').Trim() } else { "（暂无）" }
            if ($stageShort.Length -gt 240) { $stageShort = $stageShort.Substring(0, 240) + "..." }
            $charRefLines += "- id=$($ch.id) | name=$($ch.name) | role=$($ch.role) | tier=$tTag | 现有长期阶段：$stageShort"
        }
    }
    $charsRefTxt = if ($charRefLines.Count -gt 0) { ($charRefLines | Select-Object -First 40) -join "`n" } else { "（暂无角色卡）" }
    $baseLedgerJson = ConvertTo-Json -InputObject (Normalize-StateLedger -RawLedger $BaseLedger) -Depth 10

    $rebuildExtra = if ($ForRebuild) {
        "`n- 'contradictions': 若本章正文与【旧状态账本】中已有事实出现硬冲突/吃书（如已毁物品复现、伤势凭空消失、位置瞬移），逐条列出；无冲突则返回空数组 []。"
    } else { "" }

    $sys = "你是小说事实记账员（增量 JSON Patch 模式）。职责：仅依据【本章最终正文】已实际写出的事实，输出一份紧凑的增量 JSON 补丁，交由后端代码合并到 state_ledger.json 中。`n" +
           "【核心铁律】`n" +
           "1. 100% 忠于【本章最终正文】实际发生的事实，绝不脑补未写情节；未出场的角色、未变化的穿着/亲密边界/物品/伤势/伏笔，后端会自动 100% 原样保留，你在补丁里**无需重复抄写未变项**！`n" +
           "2. scene_freeze 必须精确记录本章**最后一个画面**的时间、地点、在场人、穿着体态与物品伤势、环境氛围与定格钩子（供下一章无缝衔接）；`n" +
           "3. character_deltas 仅列本章出场或状态发生真实变化的角色：`n" +
           "   - attire：仅当本章发生换装、披衣、解扣、淋湿、衣着凌乱或整理时更新（未变勿填，自动继承）；`n" +
           "   - mood_residual：记录该角色在本章结束时的真实心情余温与心理距离（供下一章开篇精准承接）；`n" +
           "   - intimacy_boundary：仅当本章在称呼、肢体边界、亲密程度或心理防线上有实质推进/变化时更新（明确写清已到哪一步与未越过底线）；`n" +
           "   - physical_markers_add / physical_markers_remove：记录新增外伤、短期留痕、疲惫/微醺/发烧等生理态，以及随时间跨度自然消退或痊愈的旧痕迹；items/secrets 同理用 *_add 与 *_remove；`n" +
           "4. foreshadow_ops 支持 add（新埋）、update（推进，须填已有 id）、resolve（本章已明确揭晓回收，须填已有 id）；未涉及的旧伏笔不要输出；`n" +
           "5. char_updates **极度克制**：仅当发生长期不可逆阶段跃迁（身份曝光、亲密关系跨大阶突破、公开/私下称呼永久改变、永久外形/印记变化）或有姓名且有实质戏份的新角色首次登场时才输出；单场穿着、瞬时情绪余温、短期留痕与小物品归账本管理，**严禁**写入 char_updates！执行 update_stage 时按『* 字段名：新值』只写变化字段或完整模板字段，后端会自动保留所有未变自定义字段。`n" +
           "6. 顺便提取 used_imagery：本章最显眼的 2~5 个比喻/意象词根（如『生锈铁器』『电流窜过』『冰水浇头』），供后续去重冷却使用。$rebuildExtra`n" +
           "7. 只输出一个严格合法的 JSON 对象（严禁代码块围栏、严禁任何额外说明文字）：`n" +
           '{"progress":{"timeline":"","main_conflict":""},"scene_freeze":{"exact_time":"","exact_location":"","present_characters":[],"physical_state":"","environment":"","last_beat_hook":""},"character_deltas":[{"id":"","name":"","active":true,"location":"","attire":"","mood_residual":"","intimacy_boundary":"","status_tag":"","relationships_update":{},"items_add":[],"items_remove":[],"physical_markers_add":[],"physical_markers_remove":[],"secrets_add":[],"secrets_remove":[]}],"foreshadow_ops":[{"op":"add|update|resolve","id":"","content":"","status":"","trigger_condition":""}],"archive_line":"第XXX章《标题》：关键进展简述；已回收伏笔：无或Fxx","used_imagery":[],"char_updates":[{"action":"update_stage|create","id":"","name":"","role":"","tier":"core|minor","stage":"","content":""}]' + $(if ($ForRebuild) { ',"contradictions":[]' } else { '' }) + '}' +
           "`n`n=== 本书角色卡模板（仅在 char_updates.action=create 时使用） ===`n$CharTemplate"
    if ($AuditReport) {
        $sys += "`n`n【脏记忆清洗】：结合下方审查报告，对旧账本里被指出属于吃书错误的状态，通过 *_remove / 覆盖字段一并纠正。"
    }

    $usrParts = @(
        "=== 已有角色卡 ID 映射与长期阶段状态 ===`n$charsRefTxt",
        "=== 本章前旧状态账本（state_ledger.json，未变化项无需重复输出） ===`n$baseLedgerJson"
    )
    if ($AuditReport) { $usrParts += "=== 本章防吃书审查报告 ===`n$AuditReport" }
    $usrParts += "=== 本章最终正文【$ChapterTitle】（唯一事实依据） ===`n$ChapterContent"
    $usr = $usrParts -join "`n`n"

    $raw = Invoke-LLMOnce -System $sys -User $usr -Model $Llm.Model -Temp 0.15 -ApiBase $Llm.Cfg.ApiBase -ApiKey $Llm.Cfg.ApiKey -RequiresKey $Llm.Cfg.RequiresKey -Provider $Llm.Provider -MaxTokens 3072 -TaskId $TaskId -Stage "sync_facts"
    $parsed = Parse-LLMJsonSafe $raw
    if ($null -eq $parsed) {
        Write-ServerLog "WARN" "Step 5a JSON 解析失败，自动执行一次严格 JSON 修复重试..."
        $retrySys = $sys + "`n`n【严格提醒】上一次输出未能通过 JSON 解析，本次必须以 { 开头、以 } 结尾，使用标准双引号，不得包含任何解释文字或尾随逗号！"
        $raw2 = Invoke-LLMOnce -System $retrySys -User $usr -Model $Llm.Model -Temp 0.1 -ApiBase $Llm.Cfg.ApiBase -ApiKey $Llm.Cfg.ApiKey -RequiresKey $Llm.Cfg.RequiresKey -Provider $Llm.Provider -MaxTokens 3072 -TaskId $TaskId -Stage "sync_facts"
        $parsed = Parse-LLMJsonSafe $raw2
    }
    if ($null -eq $parsed) {
        throw "状态记账模型返回内容无法解析为合法 JSON，请重试或手动编辑追踪表。"
    }
    return $parsed
}

function Invoke-NextHookPreviewViaLLM {
    param(
        $UpdatedLedger,
        $NextOutlineObj,
        $Llm,
        [string]$TaskId = ""
    )
    if ($null -eq $NextOutlineObj -or -not $NextOutlineObj.content) { return $null }
    $norm = Normalize-StateLedger -RawLedger $UpdatedLedger
    $compactState = [ordered]@{
        last_chapter_title = $norm["last_chapter_title"]
        progress           = $norm["progress"]
        scene_freeze       = $norm["scene_freeze"]
        active_characters  = [ordered]@{}
        foreshadows        = @($norm["foreshadows"])
    }
    foreach ($ck in $norm["characters"].Keys) {
        $cv = $norm["characters"][$ck]
        if ($cv -and ($null -eq $cv["active"] -or [bool]$cv["active"])) {
            $compactState["active_characters"][$ck] = $cv
        }
    }
    $stateJson = ConvertTo-Json -InputObject $compactState -Depth 8

    $sys = "你是长篇连载章节衔接预演员。请拿【刚更新的最新状态账本（已落盘现实）】对照【下一章待写独立细纲】，输出严格 JSON（无代码块、无解释）：`n" +
           '{"next_chapter_title":"下一章标题","focus":"60~100字下章推进焦点（承接最新物理定格并指向下一章核心推进增量）","outline_conflicts":["若下一章预设细纲与最新状态账本存在具体冲突，如位置/时间/物品/伤势/人际信息差对不上，逐条简明列出供导演卡校准；无冲突则返回空数组 []"]}'
    $usr = "=== 最新状态账本（已发生现实） ===`n$stateJson`n`n=== 下一章待写独立细纲《$($NextOutlineObj.title)》 ===`n$($NextOutlineObj.content)"
    try {
        $raw = Invoke-LLMOnce -System $sys -User $usr -Model $Llm.Model -Temp 0.2 -ApiBase $Llm.Cfg.ApiBase -ApiKey $Llm.Cfg.ApiKey -RequiresKey $Llm.Cfg.RequiresKey -Provider $Llm.Provider -MaxTokens 800 -TaskId $TaskId -Stage "sync_hook"
        $parsed = Parse-LLMJsonSafe $raw
        if ($null -ne $parsed -and ($parsed -is [System.Collections.IDictionary])) {
            return $parsed
        }
    } catch {
        Write-ServerLog "WARN" "Step 5b 下章衔接预演失败（已安全忽略）: $($_.Exception.Message)"
    }
    return $null
}

function Parse-SegmentedSceneCard {
    param([string]$CardText)
    if ([string]::IsNullOrWhiteSpace($CardText)) {
        return [ordered]@{ global_brief = ""; segments = @() }
    }
    $lines = $CardText -split "`r?`n"
    $globalLines = New-Object System.Collections.ArrayList
    $segments = New-Object System.Collections.ArrayList
    $curSeg = $null

    foreach ($ln in $lines) {
        if ($ln -match '^\s*(?:#{1,4}\s*)?(?:\*\*)?【\s*第\s*([0-9一二三四五六七八九十]+)\s*段(?:\s*[｜|：:\-]\s*([^】]+))?\s*】(?:\*\*)?\s*(.*)$') {
            if ($null -ne $curSeg) {
                $curSeg["body"] = (($curSeg["_lines"] -join "`n").Trim())
                [void]$curSeg.Remove("_lines")
                [void]$segments.Add($curSeg)
            }
            $rawIdx = $Matches[1]
            $segIdx = if ($rawIdx -match '^\d+$') { [int]$rawIdx } else { Convert-ChineseNumToInt $rawIdx }
            if ($segIdx -le 0) { $segIdx = $segments.Count + 1 }
            $metaRaw = if ($Matches[2]) { $Matches[2].Trim() } else { "" }
            $trailTxt = if ($Matches[3]) { $Matches[3].Trim() } else { "" }
            $metaParts = @($metaRaw -split '[｜|]' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
            $roleTxt = if ($metaParts.Count -ge 1) { $metaParts[0] } else { "推进段" }
            $wordRange = "450~600字"
            $mBudget = 1
            foreach ($mp in $metaParts) {
                if ($mp -match '\d+\s*[~～\-至]\s*\d+\s*字|约\s*\d+\s*字') { $wordRange = $mp }
                if ($mp -match '比喻\s*[≤<=]\s*(\d+)') { $mBudget = [int]$Matches[1] }
            }
            $headerDisp = "第${segIdx}段" + $(if ($metaRaw) { "｜$metaRaw" } else { "" })
            $segLines = New-Object System.Collections.ArrayList
            if ($trailTxt) { [void]$segLines.Add($trailTxt) }
            $curSeg = [ordered]@{
                index           = $segIdx
                header          = $headerDisp
                role            = $roleTxt
                word_range      = $wordRange
                metaphor_budget = $mBudget
                body            = ""
                _lines          = $segLines
            }
            continue
        }
        if ($null -eq $curSeg) {
            [void]$globalLines.Add($ln)
        } else {
            [void]$curSeg["_lines"].Add($ln)
        }
    }
    if ($null -ne $curSeg) {
        $curSeg["body"] = (($curSeg["_lines"] -join "`n").Trim())
        [void]$curSeg.Remove("_lines")
        [void]$segments.Add($curSeg)
    }

    return [ordered]@{
        global_brief = (($globalLines -join "`n").Trim())
        segments     = @($segments.ToArray())
    }
}

# ==============================================================================
# PHASE 3: DYNAMIC STYLE COOLDOWN LEDGER (Metaphors / Micro-Tics / Hot Phrases)
# ==============================================================================

function Read-StyleCooldown {
    param([string]$BookDir, [int]$DefaultWindow = 3)
    $empty = [ordered]@{
        version         = 1
        window_chapters = [Math]::Max(1, [Math]::Min(10, $DefaultWindow))
        records         = @()
    }
    if (-not $BookDir) { return $empty }
    $p = Join-Path $BookDir "style_cooldown.json"
    if (-not (Test-Path $p -PathType Leaf)) { return $empty }
    try {
        $raw = Read-TextSafe $p
        if ([string]::IsNullOrWhiteSpace($raw)) { return $empty }
        $parsed = ConvertTo-OrderedData ($raw | ConvertFrom-Json)
        if (-not ($parsed -is [System.Collections.IDictionary])) { return $empty }
        $win = if ($parsed.Contains("window_chapters") -and [int]$parsed["window_chapters"] -gt 0) { [int]$parsed["window_chapters"] } else { $DefaultWindow }
        $recs = @()
        if ($parsed.Contains("records") -and $null -ne $parsed["records"]) {
            foreach ($r in @($parsed["records"])) {
                if (-not ($r -is [System.Collections.IDictionary])) { continue }
                $cn = if ($r.Contains("chapter_num") -and $null -ne $r["chapter_num"]) { [int]$r["chapter_num"] } else { 0 }
                if ($cn -le 0) { continue }
                $mr = @(); if ($r.Contains("metaphor_roots") -and $null -ne $r["metaphor_roots"]) { $mr = @($r["metaphor_roots"] | ForEach-Object { ([string]$_).Trim() } | Where-Object { $_ }) }
                $mt = @(); if ($r.Contains("micro_tics") -and $null -ne $r["micro_tics"]) { $mt = @($r["micro_tics"] | ForEach-Object { ([string]$_).Trim() } | Where-Object { $_ }) }
                $hp = @(); if ($r.Contains("hot_phrases") -and $null -ne $r["hot_phrases"]) { $hp = @($r["hot_phrases"] | ForEach-Object { ([string]$_).Trim() } | Where-Object { $_ }) }
                $recs += [ordered]@{
                    chapter_num    = $cn
                    metaphor_roots = @($mr)
                    micro_tics     = @($mt)
                    hot_phrases    = @($hp)
                }
            }
        }
        return [ordered]@{
            version         = 1
            window_chapters = [Math]::Max(1, [Math]::Min(10, $win))
            records         = @($recs | Sort-Object { [int]$_["chapter_num"] })
        }
    } catch {
        Write-ServerLog "WARN" "读取 style_cooldown.json 失败 ($p): $($_.Exception.Message)"
        return $empty
    }
}

function Write-StyleCooldown {
    param([string]$BookDir, $CooldownObj)
    if (-not $BookDir -or $null -eq $CooldownObj) { return }
    $p = Join-Path $BookDir "style_cooldown.json"
    $json = ConvertTo-Json -InputObject $CooldownObj -Depth 8
    Write-TextSafe $p $json
}

function Extract-StyleCooldownItemsFromText {
    param([string]$Text)
    $metaphors = New-Object System.Collections.ArrayList
    $tics = New-Object System.Collections.ArrayList
    $hotPhrases = New-Object System.Collections.ArrayList
    if ([string]::IsNullOrWhiteSpace($Text)) {
        return [ordered]@{ metaphor_roots = @(); micro_tics = @(); hot_phrases = @() }
    }

    # Strip chapter heading line
    $body = ($Text -replace '^\s*#[^\r\n]*\r?\n*', '').Trim()

    # 1. Deterministic simile / metaphor vehicle extractor
    $stopMetaphors = @("什么", "这样", "那样", "之前", "刚才", "平时", "往常", "一样", "一般", "似的", "一个", "一种", "一片", "有人", "没人", "空气", "自己", "他们", "我们", "你们", "这个", "那个", "现在", "当初", "从前", "今天", "昨天")
    $simMatches = [regex]::Matches($body, '(?:就像|好似|仿佛|宛如|如同|犹如|像是|像)(?:一[道把根团股片颗只枚条层阵块柄口阵])?([\u4e00-\u9fa5]{2,9})(?:一样|一般|似的|般)?')
    foreach ($m in $simMatches) {
        $cand = ([string]$m.Groups[1].Value).Trim()
        # Trim common leading particles
        $cand = ($cand -replace '^(?:被|把|在|从|着|了|的|是|有|要|能|会|也|都|还|很|太)', '').Trim()
        if ($cand.Length -lt 2) { continue }
        if ($cand.Length -gt 7) { $cand = $cand.Substring(0, 7) }
        $isStop = $false
        foreach ($sw in $stopMetaphors) {
            if ($cand -eq $sw -or $cand.StartsWith($sw)) { $isStop = $true; break }
        }
        if (-not $isStop -and -not $metaphors.Contains($cand)) {
            [void]$metaphors.Add($cand)
            if ($metaphors.Count -ge 14) { break }
        }
    }

    # 2. Curated high-frequency RP/novel micro-tic & cliché scanner
    $ticPatterns = @(
        @{ tag = "喉结滚动/微动"; pat = '喉结[\u4e00-\u9fa5]{0,3}' },
        @{ tag = "指节泛白/收紧"; pat = '指节[\u4e00-\u9fa5]{0,3}' },
        @{ tag = "瞳孔骤缩/一缩"; pat = '瞳孔[\u4e00-\u9fa5]{0,3}' },
        @{ tag = "呼吸一滞"; pat = '呼吸(?:猛地|骤然|微微)?一滞' },
        @{ tag = "嘴角勾起"; pat = '嘴角(?:微微|缓缓)?勾起' },
        @{ tag = "眼底闪过"; pat = '眼底(?:骤然|微微)?闪过' },
        @{ tag = "空气凝固"; pat = '空气(?:仿佛|陡然|几乎)?凝固' },
        @{ tag = "不带一丝温度"; pat = '不带一丝温度|毫无温度' },
        @{ tag = "微微一顿"; pat = '(?:身形|脚步|动作|话音)?微微一顿' },
        @{ tag = "令人窒息"; pat = '令人窒息|让人窒息' },
        @{ tag = "电流/过电感"; pat = '电流(?:般|一样|似的)?|过电(?:般|似的)?' },
        @{ tag = "冰水/冷水浇头"; pat = '(?:冰|冷)水(?:从头)?浇' },
        @{ tag = "生锈/钝刀意象"; pat = '生锈的|钝刀|刀锋般|如刀刃' },
        @{ tag = "脊背发凉/窜凉"; pat = '脊背(?:发凉|一凉|窜|泛起)' },
        @{ tag = "青筋暴起/微跳"; pat = '青筋(?:暴起|微跳|凸起|浮现)' },
        @{ tag = "牙关紧咬"; pat = '(?:咬紧)?牙关' },
        @{ tag = "心头一紧/一沉"; pat = '心头(?:猛地|骤然)?一[紧沉颤]' },
        @{ tag = "浑身一僵"; pat = '(?:浑身|脊背|身体)一僵' },
        @{ tag = "唇角微扬"; pat = '唇角(?:微扬|轻挑|一勾)' },
        @{ tag = "目光/视线如刃"; pat = '(?:目光|视线|眼神)(?:如刃|如刀|像刀)' }
    )
    foreach ($tp in $ticPatterns) {
        $hits = [regex]::Matches($body, $tp.pat)
        if ($hits.Count -ge 1 -and -not $tics.Contains($tp.tag)) {
            [void]$tics.Add($tp.tag)
        }
    }

    # 3. Repeated 4-char narrative phrases inside non-dialogue narration (>= 2 occurrences)
    $narrationOnly = [regex]::Replace($body, '[“「][^”」]*[”」]', ' ')
    $chunks = [regex]::Split($narrationOnly, '[^\u4e00-\u9fa5]+')
    $freq = @{}
    foreach ($ck in $chunks) {
        if ($ck.Length -lt 4) { continue }
        for ($i = 0; $i -le ($ck.Length - 4); $i++) {
            $gram = $ck.Substring($i, 4)
            if ($gram -match '(?:的是|了一|一个|没有|知道|什么|自己|已经|但是|可是|因为|所以|看着|听到|说道|问道|摇了|点了|笑了|看了|声音|时候|地方|东西|表情|目光|眼神)') { continue }
            if ($freq.ContainsKey($gram)) { $freq[$gram] = $freq[$gram] + 1 } else { $freq[$gram] = 1 }
        }
    }
    $topRepeated = @($freq.GetEnumerator() | Where-Object { $_.Value -ge 2 } | Sort-Object Value -Descending | Select-Object -First 8)
    foreach ($tr in $topRepeated) {
        $g = [string]$tr.Key
        $overlap = $false
        foreach ($ex in $hotPhrases) {
            if ($ex.Contains($g) -or $g.Contains($ex)) { $overlap = $true; break }
        }
        if (-not $overlap) { [void]$hotPhrases.Add($g) }
    }

    return [ordered]@{
        metaphor_roots = @($metaphors.ToArray())
        micro_tics     = @($tics.ToArray())
        hot_phrases    = @($hotPhrases.ToArray())
    }
}

function Update-StyleCooldownForChapter {
    param(
        [string]$BookDir,
        [int]$ChapterNum,
        [string]$ChapterText = "",
        [array]$AiImagery = @(),
        [int]$WindowChapters = 3
    )
    if (-not $BookDir -or $ChapterNum -le 0) { return }
    $cd = Read-StyleCooldown -BookDir $BookDir -DefaultWindow $WindowChapters
    if ($WindowChapters -gt 0) { $cd["window_chapters"] = [Math]::Max(1, [Math]::Min(10, $WindowChapters)) }

    $extracted = if ($ChapterText) { Extract-StyleCooldownItemsFromText -Text $ChapterText } else { [ordered]@{ metaphor_roots = @(); micro_tics = @(); hot_phrases = @() } }
    $records = New-Object System.Collections.ArrayList
    $existingRec = $null
    foreach ($r in @($cd["records"])) {
        if ([int]$r["chapter_num"] -eq $ChapterNum) {
            $existingRec = $r
        } else {
            [void]$records.Add($r)
        }
    }

    $mr = @()
    $mt = @()
    $hp = @()
    if ($existingRec) {
        $mr = @($existingRec["metaphor_roots"])
        $mt = @($existingRec["micro_tics"])
        $hp = @($existingRec["hot_phrases"])
    }
    # Merge AI-extracted imagery first (highest semantic precision), then regex metaphors
    $aiClean = @($AiImagery | ForEach-Object { ([string]$_).Trim() } | Where-Object { $_ -and $_.Length -ge 2 -and $_ -notmatch '^(无|none)$' })
    $mr = Add-UniqueItemsToList -SourceList $aiClean -ToAdd $mr
    $mr = Add-UniqueItemsToList -SourceList $mr -ToAdd @($extracted["metaphor_roots"])
    $mt = Add-UniqueItemsToList -SourceList $mt -ToAdd @($extracted["micro_tics"])
    $hp = Add-UniqueItemsToList -SourceList $hp -ToAdd @($extracted["hot_phrases"])

    $newRec = [ordered]@{
        chapter_num    = $ChapterNum
        metaphor_roots = @($mr | Select-Object -First 16)
        micro_tics     = @($mt | Select-Object -First 14)
        hot_phrases    = @($hp | Select-Object -First 10)
    }
    [void]$records.Add($newRec)
    $sorted = @($records.ToArray() | Sort-Object { [int]$_["chapter_num"] })
    $keepMax = [Math]::Max(15, [int]$cd["window_chapters"] * 3)
    if ($sorted.Count -gt $keepMax) {
        $sorted = @($sorted | Select-Object -Last $keepMax)
    }
    $cd["records"] = @($sorted)
    Write-StyleCooldown -BookDir $BookDir -CooldownObj $cd
}

function Trim-StyleCooldownFromChapter {
    param([string]$BookDir, [int]$FromChapterNum)
    if (-not $BookDir -or $FromChapterNum -le 0) { return }
    $p = Join-Path $BookDir "style_cooldown.json"
    if (-not (Test-Path $p -PathType Leaf)) { return }
    $cd = Read-StyleCooldown -BookDir $BookDir
    $kept = @($cd["records"] | Where-Object { [int]$_["chapter_num"] -lt $FromChapterNum })
    $cd["records"] = @($kept)
    Write-StyleCooldown -BookDir $BookDir -CooldownObj $cd
}

function Get-ActiveCooldownTerms {
    param(
        [string]$BookDir,
        [string]$CurrentChapterSoFar = "",
        [array]$ExtraTerms = @(),
        [int]$WindowChapters = 3,
        [int]$MaxTerms = 18
    )
    $result = New-Object System.Collections.ArrayList
    $addTerm = {
        param([string]$t)
        $ts = $t.Trim()
        if ($ts -and $ts.Length -ge 2 -and -not $result.Contains($ts) -and $result.Count -lt $MaxTerms) {
            [void]$result.Add($ts)
        }
    }

    # Priority 1: Current chapter already-written segments' AI imagery & regex hits (prevents intra-chapter repeat!)
    foreach ($et in @($ExtraTerms)) {
        if ($et) { & $addTerm ([string]$et) }
    }
    if ($CurrentChapterSoFar) {
        $curEx = Extract-StyleCooldownItemsFromText -Text $CurrentChapterSoFar
        foreach ($m in @($curEx["metaphor_roots"])) { & $addTerm ([string]$m) }
        foreach ($t in @($curEx["micro_tics"])) { & $addTerm ([string]$t) }
        foreach ($h in @($curEx["hot_phrases"])) { & $addTerm ([string]$h) }
    }

    # Priority 2: Recent WindowChapters from style_cooldown.json (newest first; repeated tics prioritized)
    if ($BookDir) {
        $cd = Read-StyleCooldown -BookDir $BookDir -DefaultWindow $WindowChapters
        $effWin = if ($WindowChapters -gt 0) { $WindowChapters } else { [int]$cd["window_chapters"] }
        $recent = @($cd["records"] | Sort-Object { [int]$_["chapter_num"] } -Descending | Select-Object -First $effWin)
        $ticCounts = @{}
        foreach ($r in $recent) {
            foreach ($t in @($r["micro_tics"])) {
                $ts = ([string]$t).Trim()
                if ($ts) { $ticCounts[$ts] = if ($ticCounts.ContainsKey($ts)) { $ticCounts[$ts] + 1 } else { 1 } }
            }
        }
        foreach ($kv in ($ticCounts.GetEnumerator() | Where-Object { $_.Value -ge 2 } | Sort-Object Value -Descending)) {
            & $addTerm ([string]$kv.Key)
        }
        foreach ($r in $recent) {
            foreach ($m in @($r["metaphor_roots"])) { & $addTerm ([string]$m) }
        }
        foreach ($r in $recent) {
            foreach ($t in @($r["micro_tics"])) { & $addTerm ([string]$t) }
            foreach ($h in @($r["hot_phrases"])) { & $addTerm ([string]$h) }
        }
    }
    return @($result.ToArray())
}

function Get-StyleCooldownSummary {
    param([string]$BookDir, [int]$WindowChapters = 3)
    $cd = Read-StyleCooldown -BookDir $BookDir -DefaultWindow $WindowChapters
    $terms = @(Get-ActiveCooldownTerms -BookDir $BookDir -WindowChapters ([int]$cd["window_chapters"]) -MaxTerms 18)
    return [ordered]@{
        window_chapters    = [int]$cd["window_chapters"]
        record_count       = @($cd["records"]).Count
        active_terms_count = $terms.Count
        top_terms          = @($terms | Select-Object -First 12)
    }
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
                    # Always snapshot character stages & state_ledger right BEFORE applying a chapter's updates (supports lossless rewind!)
                    if ($tagSuffix -match '^__before_第') {
                        try { Save-CharacterStageSnapshot -BookDir $bDir -TagSuffix $tagSuffix } catch {}
                    }
                    try { Save-StateLedgerSnapshot -BookDir $bDir -TagSuffix $tagSuffix } catch {}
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
                    # Persist atomic state_ledger.json when provided; otherwise mark existing ledger dirty so manual MD edits are never overwritten
                    if ($null -ne $body.proposed_ledger) {
                        try {
                            $normLedger = Normalize-StateLedger -RawLedger $body.proposed_ledger
                            $normLedger["ledger_dirty"] = $false
                            Write-StateLedger -BookDir $bDir -Ledger $normLedger
                        } catch {
                            Write-ServerLog "WARN" "写入 state_ledger.json 失败: $($_.Exception.Message)"
                        }
                    } else {
                        try {
                            $exLedger = Read-StateLedger -BookDir $bDir
                            if ($null -ne $exLedger) {
                                $exLedger["ledger_dirty"] = $true
                                Write-StateLedger -BookDir $bDir -Ledger $exLedger
                            }
                        } catch {}
                    }
                    $syncedNum = if ($body.synced_chapter_num -and [int]$body.synced_chapter_num -gt 0) { [int]$body.synced_chapter_num } else { 0 }
                    if ($syncedNum -le 0 -and $body.backup_tag) {
                        $syncedNum = Get-ChapterNumberFromText ([string]$body.backup_tag)
                    }
                    if ($syncedNum -gt 0) {
                        Update-BookMetaSyncedChapter -BookDir $bDir -SyncedChapNum $syncedNum -SyncedFilename ([string]$body.backup_tag)
                    }
                    if ($body.used_imagery -and $syncedNum -gt 0 -and (Get-Command Update-StyleCooldownForChapter -ErrorAction SilentlyContinue)) {
                        try {
                            Update-StyleCooldownForChapter -BookDir $bDir -ChapterNum $syncedNum -ChapterText "" -AiImagery @($body.used_imagery)
                        } catch {}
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

            # Rebuild hot memory ledger, tracker, cooldown & cold archive from a specified chapter onward (lossless per-chapter JSON Patch replay!)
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
                $bookTitle = if ($detail.meta -and $detail.meta.title) { [string]$detail.meta.title } else { $bookId }

                $targetChaps = @($vInfo.Volume.chapters | Where-Object { $_.chapter_num -ge $fromNum } | Sort-Object chapter_num)
                if ($targetChaps.Count -eq 0) { throw "在分卷【$volName】中未找到第 $fromNum 章及之后的已存正文。" }

                # Locate clean pre-chapter snapshot (prefer ledger snapshot, fallback to tracker markdown snapshot)
                $ledgerSnap = Find-PreChapterLedgerSnapshot -BookDir $bDir -ChapterNum $fromNum
                $snapFile = Find-PreChapterTrackerSnapshot -BookDir $bDir -ChapterNum $fromNum
                $runningLedger = $null
                $usedSnapName = ""
                if ($ledgerSnap) {
                    try {
                        $runningLedger = Normalize-StateLedger -RawLedger ((Read-TextSafe $ledgerSnap.FullName) | ConvertFrom-Json) -VolumeName $volName
                        $usedSnapName = $ledgerSnap.Name
                    } catch {}
                }
                if ($null -eq $runningLedger) {
                    if ($snapFile) {
                        $usedSnapName = $snapFile.Name
                        $runningLedger = Convert-TrackerMarkdownToLedgerViaLLM -TrackerMd (Read-TextSafe $snapFile.FullName) -Characters $detail.characters -VolumeName $volName -LastChapNum ([Math]::Max(0, $fromNum - 1)) -Llm $llm -TaskId ([string]$body.task_id)
                    } else {
                        $usedSnapName = "无对应快照（从空白账本+选定章起原子重建）"
                        $runningLedger = New-EmptyStateLedger -VolumeName $volName
                    }
                }

                # Backup current tracker & ledger before overwriting
                $curTrackerPath = Join-Path $bDir "02_记忆与状态追踪表.md"
                if (Test-Path $curTrackerPath) {
                    $bakDir = Join-Path $bDir "_backups"
                    if (-not (Test-Path $bakDir)) { New-Item -ItemType Directory -Path $bakDir -Force | Out-Null }
                    Write-TextSafe (Join-Path $bakDir ("tracker_" + (Get-Date -Format "yyyyMMdd_HHmmss_fff") + "__before_rebuild.md")) (Read-TextSafe $curTrackerPath)
                }
                try { Save-StateLedgerSnapshot -BookDir $bDir -TagSuffix "__before_rebuild" } catch {}
                if (Get-Command Trim-StyleCooldownFromChapter -ErrorAction SilentlyContinue) {
                    try { Trim-StyleCooldownFromChapter -BookDir $bDir -FromChapterNum $fromNum } catch {}
                }

                $allArchiveLines = @()
                $allImpacts = @()
                $rebuildCharApplied = @()
                $charTplRebuild = Get-BookCharacterTemplate -BookDir $bDir
                $totalCount = $targetChaps.Count

                for ($ci = 0; $ci -lt $totalCount; $ci++) {
                    $ch = $targetChaps[$ci]
                    $cPath = Join-Path $bDir ("chapters\" + $ch.rel_path)
                    $cTxt = Read-TextSafe $cPath
                    $cTitle = ($ch.filename -replace '\.md$', '')
                    $cNum = [int]$ch.chapter_num

                    if ([string]$body.task_id) {
                        Update-LiveTaskProgress -TaskId ([string]$body.task_id) -Status "running" -Stage "🔄 原子重放第 $($ci + 1)/$totalCount 章（$cTitle）..." -Chars 0 -ThinkChars 0 -Preview "" -Attempt 1
                    }
                    $curChars = @(Read-JsonDir (Join-Path $bDir "characters"))
                    $patch = Invoke-ChapterFactPatchViaLLM -BaseLedger $runningLedger -ChapterTitle $cTitle -ChapterContent $cTxt -Characters $curChars -CharTemplate $charTplRebuild -AuditReport "" -ForRebuild $true -Llm $llm -TaskId ([string]$body.task_id)
                    $mergeRes = Merge-StateLedgerPatch -BaseLedger $runningLedger -Patch $patch -ChapterNum $cNum -ChapterTitle $cTitle -VolumeName $volName
                    $runningLedger = $mergeRes.ledger

                    if ($patch.Contains("archive_line") -and ([string]$patch["archive_line"]).Trim()) {
                        $allArchiveLines += ([string]$patch["archive_line"]).Trim()
                    }
                    if ($patch.Contains("contradictions") -and $null -ne $patch["contradictions"]) {
                        foreach ($cd in @($patch["contradictions"])) {
                            $cds = ([string]$cd).Trim()
                            if ($cds -and $cds -notmatch '^(无|无冲突|无问题|none)$') {
                                $allImpacts += "[$cTitle] $cds"
                            }
                        }
                    }
                    if ($patch.Contains("char_updates") -and $null -ne $patch["char_updates"]) {
                        $cuArr = @()
                        foreach ($cu in @($patch["char_updates"])) {
                            if (-not ($cu -is [System.Collections.IDictionary])) { continue }
                            $act = if ($cu.Contains("action")) { ([string]$cu["action"]).Trim().ToLower() } else { "" }
                            $cid = if ($cu.Contains("id") -and $cu["id"]) { Sanitize-Id ([string]$cu["id"]) } else { "" }
                            $cname = if ($cu.Contains("name") -and $cu["name"]) { ([string]$cu["name"]).Trim() } else { "" }
                            if (-not $cname -and -not $cid) { continue }
                            if ($act -eq "create" -and $cu.Contains("content") -and ([string]$cu["content"]).Trim()) {
                                $cuArr += [ordered]@{ action = "create"; id = $cid; name = $cname; role = $(if ($cu.Contains("role") -and $cu["role"]) { [string]$cu["role"] } else { "配角" }); tier = $(if ($cu.Contains("tier") -and ([string]$cu["tier"]).ToLower() -eq "core") { "core" } else { "minor" }); content = ([string]$cu["content"]).Trim() }
                            } elseif ($act -eq "update_stage" -and $cu.Contains("stage") -and ([string]$cu["stage"]).Trim()) {
                                $cuArr += [ordered]@{ action = "update_stage"; id = $cid; name = $cname; stage = ([string]$cu["stage"]).Trim() }
                            }
                        }
                        if ($cuArr.Count -gt 0) {
                            try { $rebuildCharApplied += @(Apply-CharacterSyncUpdates -BookDir $bDir -Updates $cuArr) } catch {}
                        }
                    }
                    if (Get-Command Update-StyleCooldownForChapter -ErrorAction SilentlyContinue) {
                        $aiImgs = if ($patch.Contains("used_imagery") -and $null -ne $patch["used_imagery"]) { @($patch["used_imagery"]) } else { @() }
                        try { Update-StyleCooldownForChapter -BookDir $bDir -ChapterNum $cNum -ChapterText $cTxt -AiImagery $aiImgs } catch {}
                    }
                }

                # Step 5b on final chapter for next_hook preview
                $finalChap = $targetChaps[$targetChaps.Count - 1]
                $coCtxEnd = Get-ActiveChapterOutlineContext -Detail $detail -VolumeName $volName -ChapterNum ([int]$finalChap.chapter_num)
                if ($coCtxEnd.Next) {
                    $nhEnd = Invoke-NextHookPreviewViaLLM -UpdatedLedger $runningLedger -NextOutlineObj $coCtxEnd.Next -Llm $llm -TaskId ([string]$body.task_id)
                    if ($nhEnd) {
                        $runningLedger["next_hook"]["next_chapter_title"] = if ($nhEnd.Contains("next_chapter_title") -and $nhEnd["next_chapter_title"]) { ([string]$nhEnd["next_chapter_title"]).Trim() } else { [string]$coCtxEnd.Next.title }
                        if ($nhEnd.Contains("focus") -and $nhEnd["focus"]) { $runningLedger["next_hook"]["focus"] = ([string]$nhEnd["focus"]).Trim() }
                        if ($nhEnd.Contains("outline_conflicts") -and $null -ne $nhEnd["outline_conflicts"]) {
                            $runningLedger["next_hook"]["outline_conflicts"] = @($nhEnd["outline_conflicts"] | ForEach-Object { ([string]$_).Trim() } | Where-Object { $_ -and $_ -notmatch '^(无|无冲突|none)$' })
                        }
                    }
                }

                $runningTracker = Render-TrackerMarkdownFromLedger -Ledger $runningLedger -BookTitle $bookTitle
                Write-StateLedger -BookDir $bDir -Ledger $runningLedger
                Write-TextSafe $curTrackerPath $runningTracker

                # Replace cold archive lines >= fromNum cleanly
                Trim-ColdArchiveFromChapter -BookDir $bDir -FromChapterNum $fromNum
                if ($allArchiveLines.Count -gt 0) {
                    $archPath = Join-Path $bDir "03_历程与已回收伏笔归档.md"
                    $archBase = if (Test-Path $archPath) { Read-TextSafe $archPath } else { "# 03_历程与已回收伏笔归档（冷日志，日常写作不挂载）`n`n" }
                    if (-not $archBase.EndsWith("`n")) { $archBase += "`n" }
                    $addLines = ($allArchiveLines | ForEach-Object { "- $_" }) -join "`n"
                    Write-TextSafe $archPath ($archBase + $addLines + "`n")
                }

                Update-BookMetaSyncedChapter -BookDir $bDir -SyncedChapNum ([int]$finalChap.chapter_num) -SyncedFilename $finalChap.filename

                Send-Response $req $res 200 "application/json" (@{
                    ok                   = $true
                    from_chapter         = $fromNum
                    synced_to            = [int]$finalChap.chapter_num
                    replayed_count       = $targetChaps.Count
                    used_snapshot        = $usedSnapName
                    tracker              = $runningTracker
                    ledger               = $runningLedger
                    impact_report        = if ($allImpacts.Count -gt 0) { ($allImpacts -join "`n") } else { "无冲突" }
                    char_updates_applied = $rebuildCharApplied
                } | ConvertTo-Json -Depth 10)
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
                # Synchronously snapshot & restore state_ledger.json (or mark dirty/remove if rewinding to pre-ledger era)
                try {
                    Save-StateLedgerSnapshot -BookDir $bDir -TagSuffix "__before_rewind"
                    $ledgerSnap = Find-PreChapterLedgerSnapshot -BookDir $bDir -ChapterNum $targetNum
                    $curLedgerPath = Join-Path $bDir "state_ledger.json"
                    if ($ledgerSnap) {
                        Write-TextSafe $curLedgerPath (Read-TextSafe $ledgerSnap.FullName)
                    } elseif (Test-Path $curLedgerPath -PathType Leaf) {
                        if ($targetNum -le 1) {
                            Remove-Item $curLedgerPath -Force -ErrorAction SilentlyContinue
                        } else {
                            $oldL = Read-StateLedger -BookDir $bDir
                            if ($oldL) {
                                $oldL["ledger_dirty"] = $true
                                Write-StateLedger -BookDir $bDir -Ledger $oldL
                            }
                        }
                    }
                    if (Get-Command Trim-StyleCooldownFromChapter -ErrorAction SilentlyContinue) {
                        Trim-StyleCooldownFromChapter -BookDir $bDir -FromChapterNum $targetNum
                    }
                } catch {}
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

            # V3 Unified 5-Template Save/Reset Endpoint (bible / volume_plan / outline_key / outline_trans / character)
            if ($method -eq "POST" -and $path -eq "/api/projects/templates/save") {
                $body = Read-RequestJson $req
                $loc = Resolve-BookDir -BookId ([string]$body.book_id) -PreferArchived $false
                if ($loc.Archived) { throw "当前作品已归档只读: $($loc.Id)" }
                $kind = ([string]$body.kind).Trim().ToLower()
                $rawTpl = if ($null -ne $body.content) { [string]$body.content } else { "" }
                $savedInfo = Save-BookTemplateFile -BookDir $loc.Dir -Kind $kind -RawContent $rawTpl
                Send-Response $req $res 200 "application/json" (@{
                    ok        = $true
                    template  = $savedInfo
                    templates = (Get-AllBookTemplates -BookDir $loc.Dir)
                } | ConvertTo-Json -Depth 6)
                continue
            }

            # V3 Unified 5-Template AI Extract / Design Endpoint (supports sample OR Q&A conversation!)
            if ($method -eq "POST" -and $path -eq "/api/projects/templates/ai_extract") {
                $body = Read-RequestJson $req
                $llm = Resolve-LLMRequest $body
                $kind = if ($body.kind) { ([string]$body.kind).Trim().ToLower() } else { "outline_key" }
                $sourceMode = if ($body.source_mode -eq "conversation") { "conversation" } else { "sample" }
                $sampleContent = if ($body.sample_content) { ([string]$body.sample_content).Trim() } else { "" }
                if (-not $sampleContent -and $body.messages) { $sampleContent = Format-WorldbuildTranscript $body.messages }
                if (-not $sampleContent) { throw "请提供范例内容或对话记录，AI 才能为你设计/提取模板！" }
                $curTpl = ""
                if ($body.book_id) {
                    try {
                        $locCur = Resolve-BookDir -BookId ([string]$body.book_id) -PreferArchived $false
                        $curTpl = (Get-BookTemplateInfo -BookDir $locCur.Dir -Kind $kind).content
                    } catch {}
                }
                $cleanTpl = Invoke-ExtractBookTemplateViaLLM -Kind $kind -SourceContent $sampleContent -SourceMode $sourceMode -CurrentTemplate $curTpl -Llm $llm -TaskId ([string]$body.task_id)
                $didSave = $false
                if ([bool]$body.auto_save -and $body.book_id) {
                    $locSave = Resolve-BookDir -BookId ([string]$body.book_id) -PreferArchived $false
                    if (-not $locSave.Archived) {
                        [void](Save-BookTemplateFile -BookDir $locSave.Dir -Kind $kind -RawContent $cleanTpl)
                        $didSave = $true
                    }
                }
                Send-Response $req $res 200 "application/json" (@{
                    ok           = $true
                    kind         = $kind
                    old_content  = $curTpl
                    template     = $cleanTpl
                    saved        = $didSave
                } | ConvertTo-Json -Depth 5)
                continue
            }

            # Legacy thin wrappers for backward compatibility (zero duplicated logic)
            if ($method -eq "POST" -and ($path -eq "/api/projects/save_outline_template" -or $path -eq "/api/projects/save_character_template")) {
                $body = Read-RequestJson $req
                $loc = Resolve-BookDir -BookId ([string]$body.book_id) -PreferArchived $false
                if ($loc.Archived) { throw "当前作品已归档只读: $($loc.Id)" }
                $k = if ($path -eq "/api/projects/save_character_template") { "character" } else { "outline_key" }
                $info = Save-BookTemplateFile -BookDir $loc.Dir -Kind $k -RawContent $(if ($null -ne $body.content) { [string]$body.content } else { "" })
                Send-Response $req $res 200 "application/json" (@{
                    ok                 = $true
                    has_custom         = [bool]$info.has_custom
                    outline_template   = if ($k -eq "outline_key") { $info.content } else { $null }
                    character_template = if ($k -eq "character") { $info.content } else { $null }
                } | ConvertTo-Json -Depth 4)
                continue
            }

            if ($method -eq "POST" -and ($path -eq "/api/projects/extract_outline_template" -or $path -eq "/api/projects/extract_character_template")) {
                $body = Read-RequestJson $req
                $llm = Resolve-LLMRequest $body
                $k = if ($path -eq "/api/projects/extract_character_template") { "character" } else { "outline_key" }
                $sampleContent = if ($body.sample_content) { ([string]$body.sample_content).Trim() } else { "" }
                if (-not $sampleContent) { throw "请先粘贴范例内容，AI 才能为你自动提取模板！" }
                $cleanTpl = Invoke-ExtractBookTemplateViaLLM -Kind $k -SourceContent $sampleContent -SourceMode "sample" -Llm $llm -TaskId ([string]$body.task_id)
                $didSave = $false
                if ([bool]$body.auto_save -and $body.book_id) {
                    $loc = Resolve-BookDir -BookId ([string]$body.book_id) -PreferArchived $false
                    if (-not $loc.Archived) {
                        [void](Save-BookTemplateFile -BookDir $loc.Dir -Kind $k -RawContent $cleanTpl)
                        $didSave = $true
                    }
                }
                Send-Response $req $res 200 "application/json" (@{
                    ok                 = $true
                    template           = $cleanTpl
                    character_template = $cleanTpl
                    saved              = $didSave
                } | ConvertTo-Json -Depth 4)
                continue
            }

            # V3 Independent Volume Plan Save (_volume_plan.md)
            if ($method -eq "POST" -and $path -eq "/api/projects/save_volume_plan") {
                $body = Read-RequestJson $req
                $loc = Resolve-BookDir -BookId ([string]$body.book_id) -PreferArchived $false
                if ($loc.Archived) { throw "当前作品已归档只读: $($loc.Id)" }
                $volResolved = Resolve-SafeVolumeDir -BookDir $loc.Dir -Volume ([string]$body.volume) -CreateIfMissing $true
                $vpPath = Join-Path $volResolved.Dir "_volume_plan.md"
                $newContent = if ($null -ne $body.content) { ([string]$body.content).TrimEnd() + "`n" } else { "" }
                if (Test-Path $vpPath -PathType Leaf) {
                    $prevVp = Read-TextSafe $vpPath
                    if ($prevVp -and $prevVp -ne $newContent) {
                        try {
                            $bakDir = Join-Path $loc.Dir "_backups"
                            if (-not (Test-Path $bakDir)) { New-Item -ItemType Directory -Path $bakDir -Force | Out-Null }
                            Write-TextSafe (Join-Path $bakDir ("volplan_" + (Get-Date -Format "yyyyMMdd_HHmmss") + "__" + (Sanitize-Id $volResolved.Name) + ".md")) $prevVp
                        } catch {}
                    }
                }
                Write-TextSafe $vpPath $newContent
                Send-Response $req $res 200 "application/json" (@{ ok = $true; volume = $volResolved.Name; chars = $newContent.Length } | ConvertTo-Json -Depth 4)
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
                $sys = Build-SharedBookSystemPrefix -Detail $detail -VolumeName $vName
                $taskDirective = "=== 【本轮任务：长篇小说分章总策划（批量规划逐章细纲）】 ===`n" +
                                 "本系统采用【单章独立章纲 + 动态记忆追踪表】续写架构（写作台将整卷细纲替换为挂载当前单章细纲）。`n" +
                                 "请结合 system 中已挂载的《00_设定圣经》《01_全书轻总纲》《当前卷独立卷纲》《核心角色卡》及下方《02_记忆追踪表》与相邻章纲，为分卷【$vName】严格仅规划/升级 **第$('{0:D3}' -f $startChap)章 至 第$('{0:D3}' -f $endChap)章（共 $genCount 章）** 的独立逐章细纲！`n" +
                                 "【规划与模板铁律】`n" +
                                 "1. 严格锁定范围：仅输出 第$('{0:D3}' -f $startChap)章 至 第$('{0:D3}' -f $endChap)章，绝不重抽范围外的其他章节；`n" +
                                 "2. 若提供了范围内现有章纲，凡新要求明确修改的部分果断改写，未改动的有效细节完整保留不稀释；`n" +
                                 "3. 严格套用下方【本书章纲模板】的每一项栏目标签、分拍结构与高密度颗粒度（严禁删减模板栏目或把逐拍动作压缩成笼统概括）；每章拟定 4~8 字精准有画面感的标题；`n" +
                                 "4. 【严格输出分隔格式】：必须输出恰好 $genCount 个 <<<CHAPTER>>> 块（严禁使用代码块围栏）：`n" +
                                 "<<<CHAPTER>>>`nFILENAME: 第$('{0:D3}' -f $startChap)章_四到八字章名`nCONTENT:`n（严格套用下方【本书章纲模板】生成的完整单章细纲正文）"
                $usrParts = @(
                    $taskDirective,
                    "=== 本书章纲模板（每章 CONTENT 必须严格按此骨架输出） ===`n$outlineTpl"
                )
                if ($detail.tracker -and $detail.tracker.Trim()) {
                    $usrParts += "=== 本书当前《02_记忆与状态追踪表》 ===`n$($detail.tracker.Trim())"
                }
                if ($prevContext) { $usrParts += "=== 紧邻的前序章纲（只读顺接参考，严禁重新输出） ===`n$prevContext" }
                if ($inRangeContext) { $usrParts += "=== 目标范围内【现有章纲】（请保留原有精细细节并增量升级，切勿稀释！） ===`n$inRangeContext" }
                if ($nextNeighborCo) { $usrParts += "=== 紧邻的后续章纲《$($nextNeighborCo.title)》（只读防抢跑边界，严禁重新输出） ===`n$($nextNeighborCo.content)" }
                if ($body.idea -and ([string]$body.idea).Trim()) { $usrParts += "=== 作者对这批章节的剧情要求 ===`n$([string]$body.idea)" }

                $rawOut = Invoke-LLMOnce -System $sys -User ($usrParts -join "`n`n") -Model $llm.Model -Temp 0.45 -ApiBase $llm.Cfg.ApiBase -ApiKey $llm.Cfg.ApiKey -RequiresKey $llm.Cfg.RequiresKey -Provider $llm.Provider -MaxTokens 8192 -TaskId ([string]$body.task_id) -Stage "outline_batch"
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
                $minorCharsTxt = Get-CharactersContextText -CharacterIds $body.character_ids -BookId $bookId -SceneText $sceneHintTxt -ExcludeCore $true

                $sys = Build-SharedBookSystemPrefix -Detail $detail -VolumeName $vName
                $taskDirective = "=== 【本轮任务：小说单章策划师（规划/精修单章细纲）】 ===`n" +
                                 "请结合 system 中已挂载的《00_设定圣经》《01_全书总纲》《当前卷独立卷纲》《核心角色卡》及下方记忆追踪表与相邻章纲，为分卷【$vName】的【$chapPrefix】撰写或精修一份高密度【单章细纲】。" + "`n" +
                                 "要求：`n1. 首行输出『# $chapPrefix · 4~8字章节标题』（勿写待定/自动续写）；`n2. 严格按下方模板填写全部栏目，重点落死【信息差与意图】【伏笔调度】【反OOC禁区】【关键动作链】【本章不可逆变化】；`n3. 顺接追踪表的上章定格，并严守与下一章的边界不抢跑；若存在旧版细纲，按作者意见修改并保留有效细节；`n4. 只输出纯 Markdown 正文，不加代码块或寒暄。"
                $usrParts = @(
                    $taskDirective,
                    "=== 本书章纲模板 ===`n$outlineTpl"
                )
                if ($detail.tracker -and $detail.tracker.Trim()) {
                    $usrParts += "=== 记忆与状态追踪表 ===`n$($detail.tracker.Trim())"
                }
                if ($minorCharsTxt) { $usrParts += "=== 本章额外出场配角卡（核心主角卡已在 system 中挂载） ===`n$minorCharsTxt" }
                if ($prevCo) { $usrParts += "=== 上一章细纲（$($prevCo.title)） ===`n$($prevCo.content)" }
                if ($oldContent) { $usrParts += "=== 本章现有旧版章纲 ===`n$oldContent" }
                if ($nextCo) { $usrParts += "=== 下一章细纲（$($nextCo.title)，防抢跑边界） ===`n$($nextCo.content)" }
                if ($body.idea -and ([string]$body.idea).Trim()) { $usrParts += "=== 作者要求 ===`n$([string]$body.idea)" }

                $rawOut = Invoke-LLMOnce -System $sys -User ($usrParts -join "`n`n") -Model $llm.Model -Temp 0.45 -ApiBase $llm.Cfg.ApiBase -ApiKey $llm.Cfg.ApiKey -RequiresKey $llm.Cfg.RequiresKey -Provider $llm.Provider -MaxTokens 4096 -TaskId ([string]$body.task_id) -Stage "outline_single"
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
                $rawOut = Invoke-LLMOnce -System $sys -User ($usrParts -join "`n`n") -Model $model -Temp 0.45 -ApiBase $cfg.ApiBase -ApiKey $cfg.ApiKey -RequiresKey $cfg.RequiresKey -Provider $provider -MaxTokens 6144 -TaskId ([string]$body.task_id)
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
                # Phase 3: Automatically harvest metaphors, micro-tics & repeated phrases into style_cooldown.json
                try {
                    $savedChapNum = Get-ChapterNumberFromText $fnClean
                    if ($savedChapNum -gt 0) {
                        $cdWin = if ($body.cooldown_window -and [int]$body.cooldown_window -gt 0) { [int]$body.cooldown_window } else { 3 }
                        $aiImgs = @()
                        if ($null -ne $body.ai_imagery) { $aiImgs = @($body.ai_imagery) }
                        Update-StyleCooldownForChapter -BookDir $bDir -ChapterNum $savedChapNum -ChapterText ([string]$body.content) -AiImagery $aiImgs -WindowChapters $cdWin
                    }
                } catch {}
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

            # AI Assistant: Auto-generate Scene Director Card (supports Segmented Beat Director + Pre-Chapter Fact Calibration + Whole-Chapter fallback)
            if ($method -eq "POST" -and $path -eq "/api/projects/gen_scene_card") {
                $body = Read-RequestJson $req
                $llm = Resolve-LLMRequest $body
                $provider = $llm.Provider; $cfg = $llm.Cfg; $model = $llm.Model

                $mountBible       = if ($null -ne $body.mount_bible)       { [bool]$body.mount_bible }       else { $true }
                $mountOutline     = if ($null -ne $body.mount_outline)     { [bool]$body.mount_outline }     else { $true }
                $mountChapOutline = if ($null -ne $body.mount_vol_outline) { [bool]$body.mount_vol_outline } else { $true }
                $mountTracker     = if ($null -ne $body.mount_tracker)     { [bool]$body.mount_tracker }     else { $true }
                $writingMode      = if ($body.writing_mode -and ([string]$body.writing_mode).Trim().ToLower() -eq "whole") { "whole" } else { "segmented" }
                $segCount         = if ($body.segment_count -and [int]$body.segment_count -ge 3 -and [int]$body.segment_count -le 5) { [int]$body.segment_count } else { 4 }

                $bookId = [string]$body.book_id
                $loc = Resolve-BookDir -BookId $bookId -PreferArchived $false
                $detail = Get-ProjectDetail -BookId $bookId
                $coCtx = Get-ActiveChapterOutlineContext -Detail $detail -VolumeName ([string]$body.volume) -ChapterOutlineFilename ([string]$body.chapter_outline_filename) -ChapterHint ([string]$body.chapter_hint) -ChapterNum ([int]($(if ($body.chapter_num) { $body.chapter_num } else { 0 })))
                $sceneMatchSrc = (@($(if ($coCtx.Current) { $coCtx.Current.content } else { "" }), [string]$body.idea) -join "`n")
                $minorCharsTxt = Get-CharactersContextText -CharacterIds $body.character_ids -BookId $bookId -SceneText $sceneMatchSrc -ExcludeCore $true
                $ledgerObj = Read-StateLedger -BookDir $loc.Dir
                $sceneFreezeTxt = if ($ledgerObj) { Format-SceneFreezeText -Ledger $ledgerObj } else { "" }
                $continuityAnchors = if ($ledgerObj) { Format-LedgerContinuityAnchors -Ledger $ledgerObj } else { "" }
                $vInfoCard = Get-VolumeOutlineText -Detail $detail -VolumeName ([string]$body.volume)

                # Detect chapter weight (key vs trans) & choose Fidelity Calibration vs Auto-Expand Director Mode
                $chapWeight = if ($coCtx.Current -and $coCtx.Current.weight) { [string]$coCtx.Current.weight } elseif ($coCtx.Current) { Detect-ChapterOutlineWeight ([string]$coCtx.Current.content) } else { "trans" }
                $reqDirMode = if ($body.director_mode) { ([string]$body.director_mode).Trim().ToLower() } else { "auto" }
                $coAlreadySegmented = ($null -ne $coCtx.Current) -and (@((Parse-SegmentedSceneCard -CardText ([string]$coCtx.Current.content)).segments).Count -ge 2)
                $directorMode = if ($reqDirMode -in @("fidelity", "expand")) {
                    $reqDirMode
                } elseif ($chapWeight -eq "key" -and ($coAlreadySegmented -or ($coCtx.Current -and ([string]$coCtx.Current.content).Trim().Length -ge 40))) {
                    "fidelity"
                } else {
                    "expand"
                }

                $ledgerConflicts = @()
                if ($ledgerObj -and $ledgerObj["next_hook"] -and $ledgerObj["next_hook"]["outline_conflicts"]) {
                    $ledgerConflicts = @($ledgerObj["next_hook"]["outline_conflicts"])
                }
                if ($body.outline_conflicts) {
                    foreach ($oc in @($body.outline_conflicts)) {
                        $ocs = ([string]$oc).Trim()
                        if ($ocs -and ($ledgerConflicts -notcontains $ocs)) { $ledgerConflicts += $ocs }
                    }
                }

                # Shared static book prefix in Message 0 (system) for cross-endpoint KV cache hit!
                $sys = Build-SharedBookSystemPrefix -Detail $detail -VolumeName $vInfoCard.Name -IncludeBible $mountBible -IncludeOutline $mountOutline -IncludeVolumePlan $true -IncludeCoreChars $true

                $dirTemp = 0.45
                if ($writingMode -eq "segmented") {
                    if ($directorMode -eq "fidelity") {
                        $dirTemp = 0.20
                        $taskDirective = "=== 【本轮任务：保真校准型分段执行导演（面向 ⭐ 关键章纲）】 ===`n" +
                                         "你是【保真校准型】分段执行导演（面向作者精抠的 ⭐ 关键章纲）。职责：结合 system 中已挂载的圣经、总纲、当前卷独立卷纲与核心角色卡，100% 忠实保留作者在本章细纲中锁定的心情轨迹、穿着变动、行为链、对话意图、情感表达通道与亲密边界，绝不擅自改写稀释作者原意，仅执行三项精密校准：`n" +
                                         "【核心铁律】`n" +
                                         "1. 首行严格输出：『【本章标题】：4~8字精炼标题』（无『第X章』前缀）；`n" +
                                         "2. 【章前事实校准】：比对【本章细纲】与【记忆追踪表（含角色穿着/心情余温/亲密边界/留痕与上章物理定格）+ 上章尾800字】。无冲突则原样保留细纲；若有冲突，以已落盘正文与追踪表为绝对事实在开场做最小化缝合，并在顶部明示校准项；`n" +
                                         "3. 【保真组装分拍】：若原章纲已含『### 【第k段...】』分段，严格保持原段数与全部核心约束不删减；若未带标准标题格式，按其逻辑原汁原味规整为 $segCount 个标准分拍块：`n" +
                                         "   ### 【第1段｜铺垫承接｜450~550字｜比喻≤1】`n" +
                                         "   每段清晰列出：『* 心情承接与穿着』『* 核心行为链』『* 对话意图与潜台词（只锁意图/语气/禁说破，绝不替执笔模型编满全稿台词）』『* 情感表达通道与亲密边界』『* 段尾硬切停点』；`n" +
                                         "4. 整体结构：`n" +
                                         "   【本章标题】：...`n" +
                                         "   【章前事实校准与红线】（模式：保真校准｜事实校准结论；伏笔ID调度；穿着与情绪继承基准；反OOC与亲密底线）`n" +
                                         "   然后依次输出各分拍块（严禁写正文，严禁抢跑下章）。"
                    } else {
                        $dirTemp = 0.45
                        $taskDirective = "=== 【本轮任务：自动扩拍型分段执行导演（面向 〰️ 过渡章/轻量骨架）】 ===`n" +
                                         "你是【自动扩拍型】分段执行导演（面向 〰️ 过渡章或轻量骨架细纲）。职责：严守细纲划定的三条底线（桥接目标、情绪水位区间、防抢跑硬边界），结合 system 中的【当前卷独立卷纲】与核心角色卡、以及下方【记忆追踪表（自动继承穿着、心情余温、亲密边界与留痕）】，将其扩写为恰好 $segCount 段可直接执行的【分段场景导演卡】（每段 450~600 字）。`n" +
                                         "【核心铁律】`n" +
                                         "1. 首行严格输出：『【本章标题】：4~8字精炼标题』（无『第X章』前缀）；`n" +
                                         "2. 【严守边界不抢跑】：过渡章绝不能擅自升温突破情绪水位上限、绝不能提前触发下一关键章事件或暴露底牌！穿着未声明换装则 100% 沿用上章账本穿着；`n" +
                                         "3. 严格拆分为恰好 $segCount 个执行分段，标题必须符合可机读格式：`n" +
                                         "   ### 【第1段｜铺垫承接｜450~550字｜比喻≤1】`n" +
                                         "   ### 【第2段｜推进过渡｜500~600字｜比喻≤1】`n" +
                                         "   （依此类推直至第 $segCount 段｜悬停收尾｜450~550字｜比喻≤1）`n" +
                                         "4. 每段必须写清 5 项（不写小说正文，对话只给意图/语气/潜台词，不替 Gemma 4 写死全稿台词）：`n" +
                                         "   * 心情承接与穿着：明确继承哪份情绪余温与穿着状态（零跳跃）`n" +
                                         "   * 核心行为链：本段不可跳过的具体动作与感官实景`n" +
                                         "   * 对话意图与潜台词：谁想试探/回避/达成什么及语气底色`n" +
                                         "   * 情感表达通道：情绪外显度与允许通道（禁廉价心理剖白与 OOC）`n" +
                                         "   * 段尾硬切停点：精确到停在哪个动作/台词瞬间（严禁段尾强行抒情总结）`n" +
                                         "5. 整体结构：`n" +
                                         "   【本章标题】：...`n" +
                                         "   【章前事实校准与红线】（模式：自动扩拍｜事实校准结论；伏笔ID；穿着与情绪继承基准；反OOC与防抢跑底线）`n" +
                                         "   然后依次输出第 1 段至第 $segCount 段分镜块。"
                    }
                } else {
                    $taskDirective = "=== 【本轮任务：小说分场执行导演（整章模式）】 ===`n" +
                                     "你是小说分场执行导演。职责是结合 system 中已挂载的圣经、总纲、卷纲与核心角色卡，把下方【本章细纲】与【记忆状态/穿着与情绪余温】消化成一份可直接喂给正文模型执行的【场景导演卡】。`n" +
                                     "规则：`n" +
                                     "1. 首行严格输出：『【本章标题】：4~8字精炼标题』（无『第X章』前缀）；`n" +
                                     "2. 【章前事实校准】：当【本章细纲】与《记忆追踪表》/上章末尾冲突时，100%以已落盘正文和追踪表为绝对事实自动微调开场，严禁越界写下一章；`n" +
                                     "3. 按以下紧凑结构输出（不写小说正文，对话以意图与潜台词为主）：`n" +
                                     "   - **【章前事实校准与伏笔自检】**（事实校准、穿着与情绪承接基准、伏笔ID、反OOC与亲密红线）`n" +
                                     "   - **【开场衔接与氛围】**（时间/地点/上章余波承接）`n" +
                                     "   - **【执行分镜 4~6 拍】**（每拍含心情承接、穿着变动、行为链、对话意图与表达通道）`n" +
                                     "   - **【收尾定格与硬边界】**（精确到最后画面/台词钩子、目标字数1800~2500字，明确标注在此定格不可抢跑）。"
                }

                $usrParts = @($taskDirective)
                if ($minorCharsTxt) { $usrParts += "=== 本章额外出场配角卡（核心角色卡已在 system 中挂载） ===`n$minorCharsTxt" }
                if ($mountChapOutline) {
                    if ($coCtx.Current) {
                        $wLbl = if ($chapWeight -eq "key") { "⭐ 关键章" } else { "〰️ 过渡章" }
                        $usrParts += "=== 本章独立细纲《$($coCtx.Current.title)》（$wLbl） ===`n$($coCtx.Current.content)"
                        if ($coCtx.Next) {
                            $usrParts += "=== 下一章防抢跑边界 ===`n下一章为《$($coCtx.Next.title)》，本章必须在其之前定格。"
                        }
                    } elseif ($coCtx.LegacyVolumeOutline) {
                        $usrParts += "=== 当前卷《$($coCtx.VolumeName)》旧版细纲 ===`n$($coCtx.LegacyVolumeOutline)"
                    }
                }
                # Deduplicated tracker: 02_记忆追踪表 already includes attire, mood_residual, intimacy_boundary, markers & scene_freeze!
                $hasTrackerBody = ($mountTracker -and $detail.tracker -and ([string]$detail.tracker).Trim())
                if ($hasTrackerBody) {
                    $usrParts += "=== 记忆与状态追踪表（已含角色穿着/心情余温/亲密边界/留痕与上章物理定格） ===`n$(([string]$detail.tracker).Trim())"
                } else {
                    if ($continuityAnchors) { $usrParts += "=== 账本角色连续态（穿着、心情余温、亲密边界与留痕） ===`n$continuityAnchors" }
                    if ($sceneFreezeTxt) { $usrParts += "=== 上章末物理定格锚点（绝对事实，开场必须承接） ===`n$sceneFreezeTxt" }
                }
                if ($ledgerConflicts.Count -gt 0) {
                    $usrParts += "=== ⚠️ 系统预检出的下章细纲冲突提醒（请务必在本导演卡中校准化解） ===`n- " + ($ledgerConflicts -join "`n- ")
                }
                if ($detail.last_chapter_tail) { $usrParts += "=== 上一章末尾片段（最后 800 字，承接语气、站位与动作余波） ===`n$($detail.last_chapter_tail)" }
                if ($body.idea -and ([string]$body.idea).Trim()) { $usrParts += "=== 作者补充意图 ===`n$([string]$body.idea)" }
                $usr = $usrParts -join "`n`n"
                $rawCard = Invoke-LLMOnce -System $sys -User $usr -Model $model -Temp $dirTemp -ApiBase $cfg.ApiBase -ApiKey $cfg.ApiKey -RequiresKey $cfg.RequiresKey -Provider $provider -MaxTokens 4096 -TaskId ([string]$body.task_id) -Stage "director"
                $card = Clean-MarkdownFence (Strip-ThinkTags $rawCard)
                $parsedCard = Parse-SegmentedSceneCard -CardText $card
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
                    writing_mode          = $writingMode
                    director_mode         = $directorMode
                    chapter_weight        = $chapWeight
                    scene_card            = $card
                    global_brief          = $parsedCard.global_brief
                    segments              = @($parsedCard.segments)
                    suggested_title       = $sugTitle
                    chapter_outline_title = $coTitleFallback
                    mounted_characters    = $mountedCharNames
                    outline_conflicts     = @($ledgerConflicts)
                } | ConvertTo-Json -Depth 8)
                continue
            }

            # AI Assistant: Atomic State Ledger Sync (Step 5a Pure Fact Patch -> Code Merge -> Step 5b Next Hook Preview -> Deterministic Render)
            if ($method -eq "POST" -and $path -eq "/api/projects/propose_tracker_sync") {
                $body = Read-RequestJson $req
                $llm = Resolve-LLMRequest $body
                $provider = $llm.Provider; $cfg = $llm.Cfg; $model = $llm.Model

                $bookId = [string]$body.book_id
                $loc = Resolve-BookDir -BookId $bookId -PreferArchived $false
                $bDir = $loc.Dir
                $detail = Get-ProjectDetail -BookId $bookId
                $volName = if ($body.volume) { [string]$body.volume } else { "" }
                $coCtx = Get-ActiveChapterOutlineContext -Detail $detail -VolumeName $volName -ChapterOutlineFilename ([string]$body.chapter_outline_filename) -ChapterHint ([string]$body.chapter_title)
                if (-not $volName -and $coCtx.VolumeName) { $volName = [string]$coCtx.VolumeName }
                $preferPreBackup = [bool]$body.prefer_pre_chapter_backup
                $auditReport = if ($body.audit_report) { ([string]$body.audit_report).Trim() } else { "" }
                $chapTitle = [string]$body.chapter_title
                $chapContent = [string]$body.chapter_content
                $chapNum = Get-ChapterNumberFromText $chapTitle
                if ($chapNum -le 0 -and $coCtx.Current -and [int]$coCtx.Current.chapter_num -gt 0) { $chapNum = [int]$coCtx.Current.chapter_num }
                $bookTitle = if ($detail.meta -and $detail.meta.title) { [string]$detail.meta.title } else { $bookId }

                $baseTracker = [string]$detail.tracker
                $baseLedger = $null
                $usedPreBackup = $false
                $preBackupName = ""

                if ($preferPreBackup -and $chapTitle) {
                    $bakDir = Join-Path $bDir "_backups"
                    if ($chapNum -gt 0) {
                        $lSnap = Find-PreChapterLedgerSnapshot -BookDir $bDir -ChapterNum $chapNum
                        if ($lSnap) {
                            try {
                                $baseLedger = Normalize-StateLedger -RawLedger ((Read-TextSafe $lSnap.FullName) | ConvertFrom-Json) -VolumeName $volName
                                $usedPreBackup = $true
                                $preBackupName = $lSnap.Name
                            } catch {}
                        }
                    }
                    if (Test-Path $bakDir) {
                        $chapBase = ($chapTitle -replace '\.md$', '').Trim()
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
                                if (-not $usedPreBackup) {
                                    $usedPreBackup = $true
                                    $preBackupName = $matchBak[0].Name
                                }
                            }
                        }
                    }
                } else {
                    $baseLedger = Read-StateLedger -BookDir $bDir
                }

                # Lazy-migrate legacy books OR re-align when author manually edited 02_记忆与状态追踪表.md
                if ($null -eq $baseLedger -or [bool]$baseLedger["ledger_dirty"]) {
                    $prevNum = if ($chapNum -gt 1) { $chapNum - 1 } else { 0 }
                    $baseLedger = Convert-TrackerMarkdownToLedgerViaLLM -TrackerMd $baseTracker -Characters $detail.characters -VolumeName $volName -LastChapNum $prevNum -Llm $llm -TaskId ([string]$body.task_id)
                }

                # Step 5a: Pure Fact Accounting (strictly NO chapter outline or next outline passed -> zero outline contamination!)
                $charTpl = Get-BookCharacterTemplate -BookDir $bDir
                $patch = Invoke-ChapterFactPatchViaLLM -BaseLedger $baseLedger -ChapterTitle $chapTitle -ChapterContent $chapContent -Characters $detail.characters -CharTemplate $charTpl -AuditReport $auditReport -ForRebuild $false -Llm $llm -TaskId ([string]$body.task_id)
                $mergeRes = Merge-StateLedgerPatch -BaseLedger $baseLedger -Patch $patch -ChapterNum $chapNum -ChapterTitle $chapTitle -VolumeName $volName
                $mergedLedger = $mergeRes.ledger
                $patchSummary = @($mergeRes.summary)

                # Step 5b: Next-Chapter Handoff Preview (only if next chapter outline exists)
                $outlineConflicts = @()
                if ($coCtx.Next) {
                    $nextHookRes = Invoke-NextHookPreviewViaLLM -UpdatedLedger $mergedLedger -NextOutlineObj $coCtx.Next -Llm $llm -TaskId ([string]$body.task_id)
                    if ($nextHookRes) {
                        $mergedLedger["next_hook"]["next_chapter_title"] = if ($nextHookRes.Contains("next_chapter_title") -and $nextHookRes["next_chapter_title"]) { ([string]$nextHookRes["next_chapter_title"]).Trim() } else { [string]$coCtx.Next.title }
                        if ($nextHookRes.Contains("focus") -and $nextHookRes["focus"]) {
                            $mergedLedger["next_hook"]["focus"] = ([string]$nextHookRes["focus"]).Trim()
                        }
                        if ($nextHookRes.Contains("outline_conflicts") -and $null -ne $nextHookRes["outline_conflicts"]) {
                            $ocArr = @($nextHookRes["outline_conflicts"] | ForEach-Object { ([string]$_).Trim() } | Where-Object { $_ -and $_ -notmatch '^(无|无冲突|none)$' })
                            $mergedLedger["next_hook"]["outline_conflicts"] = @($ocArr)
                            $outlineConflicts = @($ocArr)
                        } else {
                            $mergedLedger["next_hook"]["outline_conflicts"] = @()
                        }
                    } else {
                        $mergedLedger["next_hook"]["next_chapter_title"] = [string]$coCtx.Next.title
                    }
                } else {
                    $mergedLedger["next_hook"]["next_chapter_title"] = ""
                    $mergedLedger["next_hook"]["outline_conflicts"] = @()
                }

                # Render deterministic 4-section Markdown tracker from merged ledger
                $proposedTracker = Render-TrackerMarkdownFromLedger -Ledger $mergedLedger -BookTitle $bookTitle

                # Extract archive_line, used_imagery, and validated char_updates from Step 5a patch
                $archiveLine = if ($patch.Contains("archive_line") -and $patch["archive_line"]) { ([string]$patch["archive_line"]).Trim() } else { "" }
                $usedImagery = @()
                if ($patch.Contains("used_imagery") -and $null -ne $patch["used_imagery"]) {
                    foreach ($im in @($patch["used_imagery"])) {
                        $ims = ([string]$im).Trim()
                        if ($ims -and ($usedImagery -notcontains $ims)) { $usedImagery += $ims }
                    }
                }
                $charUpdates = @()
                if ($patch.Contains("char_updates") -and $null -ne $patch["char_updates"]) {
                    foreach ($cu in @($patch["char_updates"])) {
                        if (-not ($cu -is [System.Collections.IDictionary])) { continue }
                        $act = if ($cu.Contains("action")) { ([string]$cu["action"]).Trim().ToLower() } else { "" }
                        $cid = if ($cu.Contains("id") -and $cu["id"]) { Sanitize-Id ([string]$cu["id"]) } else { "" }
                        $cname = if ($cu.Contains("name") -and $cu["name"]) { ([string]$cu["name"]).Trim() } else { "" }
                        if (-not $cname -and -not $cid) { continue }
                        if ($act -eq "create" -and $cu.Contains("content") -and ([string]$cu["content"]).Trim()) {
                            $charUpdates += [ordered]@{
                                action  = "create"
                                id      = $cid
                                name    = $cname
                                role    = if ($cu.Contains("role") -and $cu["role"]) { ([string]$cu["role"]).Trim() } else { "配角" }
                                tier    = if ($cu.Contains("tier") -and ([string]$cu["tier"]).ToLower() -eq "core") { "core" } else { "minor" }
                                content = ([string]$cu["content"]).Trim()
                            }
                        } elseif ($act -eq "update_stage" -and $cu.Contains("stage") -and ([string]$cu["stage"]).Trim()) {
                            $charUpdates += [ordered]@{
                                action = "update_stage"
                                id     = $cid
                                name   = $cname
                                stage  = ([string]$cu["stage"]).Trim()
                            }
                        }
                    }
                }

                Send-Response $req $res 200 "application/json" (@{
                    ok                = $true
                    old_tracker       = $detail.tracker
                    base_ledger       = $baseLedger
                    raw_patch         = $patch
                    used_pre_backup   = $usedPreBackup
                    pre_backup_name   = $preBackupName
                    proposed_tracker  = $proposedTracker
                    proposed_ledger   = $mergedLedger
                    patch_summary     = @($patchSummary)
                    outline_conflicts = @($outlineConflicts)
                    used_imagery      = @($usedImagery)
                    archive_line      = $archiveLine
                    char_updates      = @($charUpdates)
                } | ConvertTo-Json -Depth 10)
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
                    "template"    { "当前重心：【📐 模板设计与定制】——与作者共创本书专属的五套模板（圣经模板 / 独立卷纲模板 / ⭐关键章纲模板 / 〰️过渡章纲模板 / 角色卡模板，特别关注情绪承接、穿着仪容、对话意图、情感表达通道与亲密边界字段）。请主动展示并审视下方已挂载的现有模板，按作者偏好增删字段并给出完整可直接入库的模板草案！" }
                    "bible"       { "当前重心：《00_设定圣经》（静态宪法）——只聊不会随剧情过期的内容，严格对齐下方【设定圣经模板】：世界规则与代价、核心人物极简定位、关系触发条件、核心悬念客观真相与叙事硬禁忌。" }
                    "outline"     { "当前重心：《01_全书总纲》（鸟瞰级轻总纲）——聚焦全书终局与每一卷的高层大意（每卷 150~300 字概要，不展开本卷细碎伏笔和单章细节，详细脉络留给独立卷纲）。" }
                    "volume_plan" { "当前重心：当前卷《独立卷纲》（_volume_plan.md）——严格对齐下方【独立卷纲模板】，规划本卷的阶段发展脉络、伏笔规划池（Fxx）、主要角色的情感/关系大弧光与卷末钩子，不提前写死单章穿着与微动作。" }
                    "chap_key"    { "当前重心：⭐ 精抠【关键章纲】（高约束精细模式）——严格对齐下方【⭐ 关键章纲模板】，结合当前卷纲与最新状态账本（穿着/心情余温/亲密边界），逐段打磨心情承接、穿着变动、核心行为链、对话意图与禁说破点、情感表达通道及段尾硬切停点（以意图驱动为主，不必强求写死全稿台词）。" }
                    "chap_trans"  { "当前重心：〰️ 速拟【过渡章纲】（轻量骨架模式）——严格对齐下方【〰️ 过渡章纲模板】，只锁死 3 条底线（桥接目标、情绪水位区间、防抢跑硬边界），保持极简省力，不写冗长细纲。" }
                    "vol_outline" { "当前重心：滚动规划当前卷的逐章细纲——严格区分 ⭐ 关键章（套用关键章纲模板精抠）与 〰️ 过渡章（套用过渡章纲模板守底线），对齐当前卷纲与状态账本。" }
                    "tracker"     { "当前重心：《02_记忆与状态追踪表 / state_ledger》——对齐时间线、角色穿着/心情余温/亲密边界/留痕与活跃伏笔账本。" }
                    default       { "当前重心：全流程模板化共创——跟着作者的节奏，依次通过问答构建【模板 → 圣经 → 全书轻总纲 → 当前卷纲 → 滚动章纲（关键/过渡） → 角色卡】。你具备模板读取、模板共创设计与严格按模板产出的能力！" }
                }

                $editorRules = "=== 【世界观策划与模板架构协作铁律】 ===`n" +
                               "你是与作者并肩打磨作品的资深小说策划编辑兼模板架构师。像真正懂故事的同行一样自然对话，绝不机械甩问卷。`n" +
                               "1. 【模板读取与严格对齐】：上方已列出本书生效的五套模板目录索引（本轮需要时会在用户消息尾部按需展开完整模板原文）。当作者要设计或修改模板时，直接给出完整结构化的模板草案并提醒可用右侧『📐 沉淀模板』入库；当作者要构思卷纲、章纲或角色卡时，**必须严格按对应模板的栏目顺序和颗粒度产出**，不漏项、不私改字段名；`n" +
                               "2. 【意图驱动 + 亲密与状态连贯】：打磨关键章纲时，对话以『意图 + 潜台词 + 语气底色 + 禁说破红线』为主（除非作者要求，不必写死全稿台词），重点落死心情承接轨迹、穿着仪容变动、情感表达通道与亲密边界，杜绝 OOC 或关系倒退；`n" +
                               "3. 【事实基准与防幻觉铁律】：上方标注『【磁盘实况】』的圣经、总纲、独立卷纲、核心角色卡、章纲目录总览与记忆追踪表，以及本轮用户消息尾部按需展开的章纲/正文/配角卡，是本书**最新唯一事实基准**；若旧聊天记录与磁盘实况冲突，**一律以磁盘实况为准**！未展开全文的章节严禁脑补，直接请作者点出章号即可自动读取；`n" +
                               "4. 像敏锐的编辑一样主动指出动机硬伤、情绪跳变、穿着/留痕穿帮、伏笔断线或节奏问题并给解法；只在关键分叉点补问 1~3 个拍板问题；`n" +
                               "5. 不越俎代庖直接写整章小说正文；当某层内容聊扎实后，提示作者用右侧阶梯沉淀按钮一键入库。"

                $wbCtxSummary = ""
                $wbDynamicBlocks = @()
                $sysParts = @()
                if ($bookId) {
                    try {
                        $wbCtx = Build-WorldbuildContext -BookId $bookId -VolumeName ([string]$body.volume) -Focus $focus -FocusGuide $focusGuide -Messages $body.messages -CharacterIds $body.character_ids
                        if ($wbCtx.SharedPrefix) { $sysParts += [string]$wbCtx.SharedPrefix }
                        $sysParts += $editorRules
                        foreach ($blk in @($wbCtx.StaticBlocks)) {
                            if ($blk) { $sysParts += $blk }
                        }
                        $wbDynamicBlocks = @($wbCtx.DynamicBlocks | Where-Object { $_ })
                        $wbCtxSummary = [string]$wbCtx.Summary
                    } catch {
                        Write-ServerLog "WARN" "Build-WorldbuildContext 失败 ($bookId): $($_.Exception.Message)"
                        $sysParts = @($editorRules)
                    }
                } else {
                    $sysParts = @($editorRules, $focusGuide)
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
                # Append dynamic per-turn context AFTER the latest user message text so Message 0 + prior turns stay 100% KV-cached!
                if ($wbDynamicBlocks.Count -gt 0) {
                    for ($ci = $chatMsgs.Count - 1; $ci -ge 1; $ci--) {
                        if ($chatMsgs[$ci].role -eq "user") {
                            $chatMsgs[$ci] = @{
                                role    = "user"
                                content = ($chatMsgs[$ci].content + "`n`n---【系统自动附加·本轮动态上下文（仅本轮有效）】---`n" + ($wbDynamicBlocks -join "`n`n"))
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

                # V3: Synthesize / Update a Per-Book Template directly from Q&A conversation!
                if ($docType -eq "template") {
                    if (-not $bookId) { throw "请先选择或创建一本作品再沉淀模板。" }
                    $loc = Resolve-BookDir -BookId $bookId -PreferArchived $false
                    if ($loc.Archived) { throw "当前作品已归档只读: $($loc.Id)" }
                    $tplKind = if ($body.template_kind) { ([string]$body.template_kind).Trim().ToLower() } else { "outline_key" }
                    $curInfo = Get-BookTemplateInfo -BookDir $loc.Dir -Kind $tplKind
                    $proposedTpl = Invoke-ExtractBookTemplateViaLLM -Kind $tplKind -SourceContent $transcript -SourceMode "conversation" -CurrentTemplate $curInfo.content -Llm $llm -TaskId ([string]$body.task_id)
                    Send-Response $req $res 200 "application/json" (@{
                        ok               = $true
                        doc_type         = "template"
                        template_kind    = $tplKind
                        template_label   = $curInfo.label
                        old_content      = $curInfo.content
                        proposed_content = $proposedTpl
                    } | ConvertTo-Json -Depth 5)
                    continue
                }

                # V3: Synthesize / Update Independent Volume Plan (_volume_plan.md) strictly following _volume_plan_template.md!
                if ($docType -eq "volume_plan") {
                    if (-not $bookId) { throw "请先选择或创建一本作品再沉淀当前卷《卷纲》。" }
                    $loc = Resolve-BookDir -BookId $bookId -PreferArchived $false
                    if ($loc.Archived) { throw "当前作品已归档只读: $($loc.Id)" }
                    $volResolved = Resolve-SafeVolumeDir -BookDir $loc.Dir -Volume ([string]$body.volume) -CreateIfMissing $true
                    $targetVolName = $volResolved.Name
                    $vpPath = Join-Path $volResolved.Dir "_volume_plan.md"
                    $oldVp = if (Test-Path $vpPath -PathType Leaf) { Read-TextSafe $vpPath } else { "" }
                    $vpTpl = (Get-BookTemplateInfo -BookDir $loc.Dir -Kind "volume_plan").content

                    $sys = "你是小说分卷战略总策划。请根据下方问答记录与全书设定，为分卷【$targetVolName】撰写或增量更新一份独立的《卷纲》（_volume_plan.md）。`n" +
                           "【铁律】`n" +
                           "1. 严格套用下方【独立卷纲模板】的每一项栏目，聚焦本卷发展脉络（分阶段弧光）、伏笔规划池（带 Fxx 编号）、主要角色情感与关系弧光、卷末硬钩子；`n" +
                           "2. 严禁把逐章的琐碎微动作、单章穿着或全稿台词塞进卷纲；`n" +
                           "3. 若已有旧版卷纲，对新讨论明确修改的节点果断调整，未改动的有效脉络与伏笔 100% 保留不稀释；`n" +
                           "4. 只输出纯 Markdown 卷纲正文，不加代码块或额外解释。`n`n=== 本书【独立卷纲模板】 ===`n$vpTpl"
                    $uParts = @()
                    if ($detail -and $detail.bible) { $uParts += "=== 设定圣经 ===`n$($detail.bible)" }
                    if ($detail -and $detail.outline) { $uParts += "=== 全书轻总纲 ===`n$($detail.outline)" }
                    if ($detail -and $detail.tracker) { $uParts += "=== 当前状态追踪表 ===`n$($detail.tracker)" }
                    if ($charsTxt) { $uParts += "=== 本书角色卡 ===`n$charsTxt" }
                    if ($oldVp.Trim()) { $uParts += "=== 当前卷【现有旧版卷纲】（未改动部分须保留） ===`n$oldVp" }
                    $uParts += "$sourceHeading`n$transcript"
                    $rawVp = Invoke-LLMOnce -System $sys -User ($uParts -join "`n`n") -Model $model -Temp 0.35 -ApiBase $cfg.ApiBase -ApiKey $cfg.ApiKey -RequiresKey $cfg.RequiresKey -Provider $provider -MaxTokens 4096 -TaskId ([string]$body.task_id)
                    $proposedVp = (Clean-MarkdownFence (Strip-ThinkTags $rawVp)).Trim() + "`n"
                    Send-Response $req $res 200 "application/json" (@{
                        ok               = $true
                        doc_type         = "volume_plan"
                        volume           = $targetVolName
                        old_content      = $oldVp
                        proposed_content = $proposedVp
                    } | ConvertTo-Json -Depth 5)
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

                    $chapWeight = if ($body.chapter_weight) { ([string]$body.chapter_weight).Trim().ToLower() } else { "auto" }
                    $keyTpl = Get-BookOutlineTemplate -BookDir $loc.Dir -Weight "key"
                    $transTpl = Get-BookOutlineTemplate -BookDir $loc.Dir -Weight "trans"
                    $volPlanTxt = if ($vInfoSyn.Volume -and $vInfoSyn.Volume.volume_plan) { ([string]$vInfoSyn.Volume.volume_plan).Trim() } else { "" }

                    $weightRule = switch ($chapWeight) {
                        "key"   { "【章节权重锁定：⭐ 关键章】：目标范围内的章节全部严格套用下方【⭐ 关键章纲模板】（高约束分段：心情承接、穿着变动、核心行为链、对话意图与禁说破点、情感表达通道、段尾切停点；对话以意图为主不必写死全稿台词）。" }
                        "trans" { "【章节权重锁定：〰️ 过渡章】：目标范围内的章节全部严格套用下方【〰️ 过渡章纲模板】（保持极简轻量，仅锁死桥接目标、情绪水位区间与防抢跑硬边界）。" }
                        default { "【章节权重智能区分】：凡属情绪拐点、核心博弈、亲密推进或伏笔爆点的章节，标记并严格套用【⭐ 关键章纲模板】；凡属转场休整或简单铺垫的章节，标记并套用【〰️ 过渡章纲模板】。" }
                    }
                    $tplBlock = switch ($chapWeight) {
                        "key"   { "=== 本书【⭐ 关键章纲模板】 ===`n$keyTpl" }
                        "trans" { "=== 本书【〰️ 过渡章纲模板】 ===`n$transTpl" }
                        default { "=== 本书【⭐ 关键章纲模板】 ===`n$keyTpl`n`n=== 本书【〰️ 过渡章纲模板】 ===`n$transTpl" }
                    }
                    $sys = "你是小说逐章细纲定向更新专家。读取目标范围现有章纲 + 作者选定对话片段 + 圣经/独立卷纲/角色卡/最新状态账本，仅对目标范围章节执行精准改写或新增，绝不重抽范围外章节。`n$rangeRule`n$weightRule`n" +
                           "原则：`n" +
                           "1. 该改彻底改，未改保密度：新对话要求修改/推翻的桥段果断重写；未要求改动且仍有效的细纲细节完整保留，不稀释；`n" +
                           "2. 前后只读衔接章仅作时间线、穿着、心情余温与防抢跑参考，勿重新输出；`n" +
                           "3. 严格套用对应模板全部栏目标签与顺序，不可私删栏目；标题4~8字；`n" +
                           "4. 每章以 <<<CHAPTER>>> 分隔（不加代码块）：`n<<<CHAPTER>>>`nFILENAME: 第$('{0:D3}' -f $fallbackStart)章_四到八字章名`nCONTENT:`n（完整单章细纲正文）`n`n$tplBlock"

                    $usrParts = @()
                    if ($detail -and $detail.bible) { $usrParts += "=== 设定圣经 ===`n$($detail.bible)" }
                    if ($detail -and $detail.outline) { $usrParts += "=== 全书轻总纲 ===`n$($detail.outline)" }
                    if ($volPlanTxt) { $usrParts += "=== 当前卷《$targetVolName》独立卷纲（本卷脉络与伏笔规划池） ===`n$volPlanTxt" }
                    if ($detail -and $detail.tracker) { $usrParts += "=== 当前热态记忆与伏笔账本（含穿着、心情余温、亲密边界与活跃伏笔ID） ===`n$($detail.tracker)" }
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
                if ($detail) {
                    if ($docType -eq "bible") { $oldContent = [string]$detail.bible }
                    elseif ($docType -eq "outline") { $oldContent = [string]$detail.outline }
                    elseif ($docType -eq "tracker") { $oldContent = [string]$detail.tracker }
                }

                $bibleTplSyn = if ($bookId) {
                    try { (Get-BookTemplateInfo -BookDir (Resolve-BookDir -BookId $bookId -PreferArchived $false).Dir -Kind "bible").content } catch { Get-DefaultBibleTemplate }
                } else { Get-DefaultBibleTemplate }
                $docInstruction = switch ($docType) {
                    "outline"     { "目标文档：《01_全书轻总纲.md》（《$titleHint》鸟瞰总纲）。只写两块：① 『## 全书核心主线与终局』；② 按卷列出每一卷的轻量概览（每卷控制在 120~250 字：本卷核心舞台、核心大冲突、核心结果与如何过渡到下一卷；本卷详细阶段脉络与伏笔池将归入独立的『卷纲 _volume_plan.md』，无需塞进全书总纲）。" }
                    "tracker"     { "目标文档：《02_记忆与状态追踪表.md》（《$titleHint》热态滚动表，800~1800字防膨胀）。严格按四节输出：## 1. 当前进度与局面 / ## 2. 活跃角色当前态（表：角色 | 位置与穿着仪容 | 心情余温与亲密/关系水位 | 持有物/痕迹与生理态/隐秘） / ## 3. 活跃伏笔账本（表：ID | 伏笔内容 | 埋设章 | 进度 | 触发/回收条件，仅留未回收） / ## 4. 上章定格与下章衔接。" }
                    default       { "目标文档：《00_设定圣经.md》（《$titleHint》静态宪法，严禁写入动态状态或单章情节）。严格套用下方【设定圣经模板】全部栏目：`n`n=== 本书【设定圣经模板】 ===`n$bibleTplSyn" }
                }

                $sys = "你是小说总策划编辑。$docInstruction`n原则：`n1. 精准增量融合：新对话明确要求修改/推翻的设定果断更新，未提及改动的旧版有效细节完整保留不稀释；`n2. 忠于作者确认的事实，不擅自编造冲突设定；`n3. 结构清晰精炼，只输出纯 Markdown 正文，不加代码块或解释。"
                $usrParts = @()
                if ($oldContent) { $usrParts += "=== 现有旧版文档（未改动细节完整保留） ===`n$oldContent" }
                if ($detail -and $docType -ne "bible" -and $detail.bible) { $usrParts += "=== 设定圣经 ===`n$($detail.bible)" }
                if ($detail -and $docType -ne "tracker" -and $detail.tracker) { $usrParts += "=== 当前热态记忆与伏笔账本 ===`n$($detail.tracker)" }
                if ($detail -and $docType -eq "vol_outline" -and $detail.outline) { $usrParts += "=== 全书总纲与分卷路线图 ===`n$($detail.outline)" }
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
                    $minorCharsTxt = Get-CharactersContextText -CharacterIds $body.character_ids -BookId $bookId -PreferArchived $preferArch -SceneText ($(if ($coCtx.Current) { $coCtx.Current.content } else { "" }) + "`n" + $chapContent) -ExcludeCore $true
                    $auditLoc = Resolve-BookDir -BookId $bookId -PreferArchived $preferArch
                    $auditChapNum = Get-ChapterNumberFromText $(if ($body.filename) { [string]$body.filename } else { $chapTitle })
                    if ($auditChapNum -le 0 -and $coCtx.Current) { $auditChapNum = [int]$coCtx.Current.chapter_num }
                    $prevTailInfo = Get-PreviousChapterTailForChapter -BookDir $auditLoc.Dir -Detail $detail -CurrentChapterNum $auditChapNum -MaxChars 800
                    $auditSceneFreeze = ""
                    $usedHistSnap = $false
                    try {
                        $auditLedger = $null
                        if ($body.filename -and $auditChapNum -gt 0) {
                            $preLSnap = Find-PreChapterLedgerSnapshot -BookDir $auditLoc.Dir -ChapterNum $auditChapNum
                            if ($preLSnap) {
                                $auditLedger = Normalize-StateLedger -RawLedger ((Read-TextSafe $preLSnap.FullName) | ConvertFrom-Json)
                                $usedHistSnap = $true
                            }
                        }
                        if (-not $auditLedger) { $auditLedger = Read-StateLedger -BookDir $auditLoc.Dir }
                        if ($auditLedger) { $auditSceneFreeze = Format-SceneFreezeText -Ledger $auditLedger }
                    } catch {}

                    $stageMsg = "正在对照《设定圣经》《本章细纲》、角色卡、《记忆追踪表》与上章尾 800 字核查防吃书、跨章衔接与 OOC..."
                    $sys = Build-SharedBookSystemPrefix -Detail $detail -VolumeName $vInfo.Name
                    $taskDirective = "=== 【本轮任务：长篇连载逻辑与一致性审查官（单章防吃书审查）】 ===`n" +
                                     "你是长篇连载逻辑与一致性审查官。将下方【待检章节正文】对照 system 中已挂载的《00_设定圣经》《01_全书总纲》《当前卷独立卷纲》《核心角色卡》以及下方本章细纲、记忆追踪表与【上一章末尾片段】核查，严格基于给定文本，不强行挑刺。`n" +
                                     "按以下 5 节输出：`n" +
                                     "## 1. 总体一致性评级（✅ 通过 / ⚠️ 存在轻微瑕疵 / ❌ 存在吃书硬伤）`n" +
                                     "## 2. 🔴 严重吃书与跨章衔接硬伤（违背世界观/时间线/伤势/位置/物品/信息差错乱、与上一章末尾片段/上章物理定格在时间跨度/站位姿态/手持道具/动作余波上明显脱节，或抢跑下一章；引用原句并指出冲突；无则写『无问题』）`n" +
                                     "## 3. 🟡 人设 OOC 与细纲漏拍（角色违背恒定底座或反OOC禁区、情绪跳变断层、遗漏细纲关键动作链或应回收伏笔；无则写『无问题』）`n" +
                                     "## 4. 🟢 伏笔与状态核对（本章实际回应/回收了哪条旧伏笔ID、新埋了什么）`n" +
                                     "## 5. 🔧 逐段修改指令（仅当第2节或第3节有实质问题时，给出精确到原句/段落的改法，供文笔模型直接执行重写；若均无问题则写『无需修改』）"
                    $usrParts = @($taskDirective)
                    if ($minorCharsTxt) { $usrParts += "=== 本章额外出场配角卡（核心角色卡已在 system 中挂载） ===`n$minorCharsTxt" }
                    if ($coCtx.Current) {
                        $usrParts += "=== 本章独立细纲《$($coCtx.Current.title)》 ===`n$($coCtx.Current.content)"
                        if ($coCtx.Next) { $usrParts += "=== 下一章边界（检查是否抢跑越界）：《$($coCtx.Next.title)》 ===" }
                    } elseif ($vInfo.Content) {
                        $usrParts += "=== 当前卷《$($vInfo.Name)》旧版细纲 ===`n$($vInfo.Content)"
                    }
                    $hasTrk = ($detail.tracker -and ([string]$detail.tracker).Trim())
                    if ($hasTrk) {
                        $usrParts += "=== 本书《02_记忆与状态追踪表》（含角色穿着/心情余温/亲密边界/留痕与物理定格） ===`n$(([string]$detail.tracker).Trim())"
                    }
                    # Deduplicate: only attach separate scene freeze when inspecting a historical pre-chapter snapshot or when tracker is blank
                    if ($auditSceneFreeze -and ($usedHistSnap -or -not $hasTrk)) {
                        $usrParts += "=== 本章开篇前物理定格锚点（核查时空、在场人、手头物品与伤势是否穿帮） ===`n$auditSceneFreeze"
                    }
                    if ($prevTailInfo.tail) { $usrParts += "=== 上一章末尾片段【$($prevTailInfo.name)】（最后 800 字，重点核查本章开篇衔接） ===`n$($prevTailInfo.tail)" }
                    $usrParts += "=== 待检章节（$chapTitle） ===`n$chapContent"
                    $usr = $usrParts -join "`n`n"
                } else {
                    $volDirSummary = Get-VolumeChapterDirectorySummary $vInfo.Volume
                    $stageMsg = "正在对《设定圣经》《全书总纲》《本卷逐章章纲目录》《记忆追踪表》执行全书逻辑与一致性体检..."
                    $sys = Build-SharedBookSystemPrefix -Detail $detail -VolumeName $vInfo.Name
                    $taskDirective = "=== 【本轮任务：长篇小说设定架构审查官（全书圣经自检）】 ===`n" +
                                     "你是顶级的长篇小说设定架构审查官（圣经检查专家）。请对 system 中已挂载的《00_设定圣经》《01_全书轻总纲》《当前卷独立卷纲》《核心角色卡》以及下方《本卷逐章章纲目录》《02_记忆与状态追踪表》进行深度逻辑自检与交叉核验。`n" +
                                     "请重点检查：`n1. 【世界观内部漏洞】：核心规则、力量/金手指与代价机制是否存在自相矛盾或可被轻易钻空子的致命漏洞；`n2. 【跨文档交叉冲突】：圣经、全书总纲、独立卷纲、逐章章纲目录与记忆追踪表之间，是否存在人名、年龄、外貌锚点、物品归属、位置、时间线、分卷剧情或关系进度的前后打架；`n3. 【长篇续写盲区预警】：因为后续写新章将【纯靠圣经+当前单章细纲+记忆状态续写，不读取前文全文】，请特别排查圣经或追踪表中缺失哪些关键状态/锚点会导致后续写崩或吃书；`n4. 【可执行修订清单】：按『🔴 严重冲突』『🟡 逻辑隐患与设定空白』『🟢 优化与精炼建议』分类列出，每条都给出具体可落地的修改建议。"
                    $usrParts = @($taskDirective)
                    if ($volDirSummary) { $usrParts += "=== 当前卷《$($vInfo.Name)》逐章细纲概览 ===`n$volDirSummary" }
                    if ($detail.tracker -and ([string]$detail.tracker).Trim()) {
                        $usrParts += "=== 本书《02_记忆与状态追踪表》 ===`n$(([string]$detail.tracker).Trim())"
                    }
                    $minorOnlyTxt = Get-CharactersContextText -CharacterIds $body.character_ids -BookId $bookId -PreferArchived $preferArch -ExcludeCore $true
                    if ($minorOnlyTxt) { $usrParts += "=== 手选额外配角卡 ===`n$minorOnlyTxt" }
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
                if ($docType -eq "vol_outline") {
                    $vInfo = Get-VolumeOutlineText -Detail $detail -VolumeName ([string]$body.volume)
                    $targetVolName = $vInfo.Name
                    $oldContent = $vInfo.Content
                    $docTitle = "当前卷《$targetVolName》细纲"
                } elseif ($docType -eq "volume_plan") {
                    $vInfo = Get-VolumeOutlineText -Detail $detail -VolumeName ([string]$body.volume)
                    $targetVolName = $vInfo.Name
                    $oldContent = if ($vInfo.Volume -and $vInfo.Volume.volume_plan) { [string]$vInfo.Volume.volume_plan } else { "" }
                    $docTitle = "当前卷《$targetVolName》独立卷纲"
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
                    provider                  = if ($body.provider) { [string]$body.provider } else { "deepseek" }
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
                $provider = if ($body.provider) { [string]$body.provider } else { "deepseek" }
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
                $presPen = if ($null -ne $body.presence_penalty) { [double]$body.presence_penalty } else { 0 }
                $freqPen = if ($null -ne $body.frequency_penalty) { [double]$body.frequency_penalty } else { 0 }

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
                        $rawDraft = Invoke-LLMStream -System ([string]$body.system_prompt) -User ([string]$body.scene_card) -Model $model -Temp $draftTemp -ApiBase $cfg.ApiBase -ApiKey $cfg.ApiKey -RequiresKey $cfg.RequiresKey -Provider $provider -Stage "draft" -OutStream $outStream -PresencePenalty $presPen -FrequencyPenalty $freqPen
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

            # Phase 2: Append-Only Multi-Turn Rolling Context Segment-by-Segment SSE Streaming Writer (KV-Cache Optimal)
            if ($method -eq "POST" -and $path -eq "/api/generate_segment_stream") {
                $body = Read-RequestJson $req
                $llm = Resolve-LLMRequest $body
                $provider = $llm.Provider; $cfg = $llm.Cfg; $model = $llm.Model
                $draftTemp = if ($null -ne $body.draft_temp) { [double]$body.draft_temp } else { 0.75 }
                $presPen = if ($null -ne $body.presence_penalty) { [double]$body.presence_penalty } else { 0.25 }
                $freqPen = if ($null -ne $body.frequency_penalty) { [double]$body.frequency_penalty } else { 0.20 }

                $segIdx = if ($body.segment_index -and [int]$body.segment_index -gt 0) { [int]$body.segment_index } else { 1 }
                $totalSegs = if ($body.total_segments -and [int]$body.total_segments -ge $segIdx) { [int]$body.total_segments } else { $segIdx }
                $metaphorBudget = if ($null -ne $body.metaphor_budget) { [Math]::Max(0, [Math]::Min(3, [int]$body.metaphor_budget)) } else { 1 }
                $chapHeading = if ($body.chapter_heading) { ([string]$body.chapter_heading).Trim() } else { "" }
                $globalBrief = if ($body.global_brief) { ([string]$body.global_brief).Trim() } else { "" }
                $segCard = if ($body.current_segment_card) { ([string]$body.current_segment_card).Trim() } else { "" }
                $nextBoundary = if ($body.next_segment_boundary) { ([string]$body.next_segment_boundary).Trim() } else { "" }
                $writtenPrev = if ($body.written_segments_text) { ([string]$body.written_segments_text).Trim() } else { "" }
                $prevChapTail = if ($body.last_chapter_tail) { ([string]$body.last_chapter_tail).Trim() } else { "" }
                $sceneFreeze = if ($body.scene_freeze_text) { ([string]$body.scene_freeze_text).Trim() } else { "" }
                $chapterTracker = if ($body.chapter_tracker) { ([string]$body.chapter_tracker).Trim() } else { "" }
                $minorCharsText = if ($body.minor_chars_text) { ([string]$body.minor_chars_text).Trim() } else { "" }
                $segHistory = @()
                if ($null -ne $body.segments_history) { $segHistory = @($body.segments_history) }

                # Collect dynamic cooldown terms: merge caller-passed current-chapter imagery WITH recent chapters' style_cooldown.json
                $extraCdTerms = @()
                if ($body.cooldown_terms) {
                    foreach ($ct in @($body.cooldown_terms)) {
                        $cts = ([string]$ct).Trim()
                        if ($cts -and ($extraCdTerms -notcontains $cts)) { $extraCdTerms += $cts }
                    }
                }
                $cdWin = if ($body.cooldown_window -and [int]$body.cooldown_window -gt 0) { [int]$body.cooldown_window } else { 3 }
                $cooldownTerms = @()
                try {
                    $cdBookDir = ""
                    if ($body.book_id) {
                        $locTmp = Resolve-BookDir -BookId ([string]$body.book_id) -PreferArchived $false
                        $cdBookDir = $locTmp.Dir
                    }
                    $cooldownTerms = @(Get-ActiveCooldownTerms -BookDir $cdBookDir -CurrentChapterSoFar $writtenPrev -ExtraTerms $extraCdTerms -WindowChapters $cdWin -MaxTerms 18)
                } catch {
                    $cooldownTerms = @($extraCdTerms)
                }

                # Message 0 (system) is kept 100% BYTE-FROZEN across ALL segments AND chapters (ZERO per-segment mutation!)
                $baseSys = ([string]$body.system_prompt).Trim()
                if (-not $baseSys) {
                    $baseSys = "你是一位擅长高张力情感描写与电影级叙事的顶尖中文小说作家。请严格遵循逐段连载指令，只输出小说正文，绝不重复前文或越界写下一段。"
                }

                $msgs = @(@{ role = "system"; content = $baseSys })
                $sentCooldownThisTurn = @()

                if ($segIdx -eq 1) {
                    $sentCooldownThisTurn = @($cooldownTerms)
                    $u1 = Build-SegmentUserTurnContent -SegIdx 1 -TotalSegs $totalSegs -ChapHeading $chapHeading -ChapterTracker $chapterTracker -SceneFreeze $sceneFreeze -PrevChapTail $prevChapTail -GlobalBrief $globalBrief -SegCard $segCard -NextBoundary $nextBoundary -MetaphorBudget $metaphorBudget -MinorCharsText $minorCharsText -CooldownTerms $sentCooldownThisTurn
                    $msgs += @{ role = "user"; content = $u1 }
                } elseif ($segHistory.Count -gt 0) {
                    # Strict Append-Only Multi-Turn replay: every prior user/assistant turn is byte-identical to previous segment calls!
                    $alreadySentCd = New-Object 'System.Collections.Generic.HashSet[string]'
                    foreach ($hSeg in $segHistory) {
                        if (-not $hSeg) { continue }
                        $hIdx = if ($hSeg.index -and [int]$hSeg.index -gt 0) { [int]$hSeg.index } else { 1 }
                        $hCard = if ($hSeg.card) { ([string]$hSeg.card).Trim() } else { "" }
                        $hBound = if ($hSeg.next_boundary) { ([string]$hSeg.next_boundary).Trim() } else { "" }
                        $hMb = if ($null -ne $hSeg.metaphor_budget) { [Math]::Max(0, [Math]::Min(3, [int]$hSeg.metaphor_budget)) } else { 1 }
                        $hMinor = if ($hSeg.minor_chars) { ([string]$hSeg.minor_chars).Trim() } else { "" }
                        $hCd = @()
                        if ($hSeg.cooldown_sent) {
                            foreach ($hc in @($hSeg.cooldown_sent)) {
                                $hcs = ([string]$hc).Trim()
                                if ($hcs) { $hCd += $hcs; [void]$alreadySentCd.Add($hcs) }
                            }
                        }
                        $hTxt = if ($hSeg.text) { ([string]$hSeg.text).Trim() } else { "" }
                        $hUserMsg = Build-SegmentUserTurnContent -SegIdx $hIdx -TotalSegs $totalSegs -ChapHeading $chapHeading -ChapterTracker $chapterTracker -SceneFreeze $sceneFreeze -PrevChapTail $prevChapTail -GlobalBrief $globalBrief -SegCard $hCard -NextBoundary $hBound -MetaphorBudget $hMb -MinorCharsText $hMinor -CooldownTerms $hCd
                        $msgs += @{ role = "user"; content = $hUserMsg }
                        if ($hTxt) {
                            $msgs += @{ role = "assistant"; content = $hTxt }
                        }
                    }
                    # Only send incremental NEW cooldown delta on turn k >= 2
                    foreach ($ct in @($cooldownTerms)) {
                        $cts = ([string]$ct).Trim()
                        if ($cts -and -not $alreadySentCd.Contains($cts)) { $sentCooldownThisTurn += $cts }
                    }
                    $uCur = Build-SegmentUserTurnContent -SegIdx $segIdx -TotalSegs $totalSegs -SegCard $segCard -NextBoundary $nextBoundary -MetaphorBudget $metaphorBudget -MinorCharsText $minorCharsText -CooldownTerms $sentCooldownThisTurn
                    $msgs += @{ role = "user"; content = $uCur }
                } else {
                    # Legacy caller fallback (no segments_history passed): still keeps Message 0 & Message 1 free of dynamic segment numbers!
                    $introParts = @()
                    if ($chapterTracker) {
                        $introParts += "=== 本章开场《02_记忆与状态追踪表》（含穿着/心情余温/亲密边界/留痕与上章物理定格） ===`n$chapterTracker"
                    } elseif ($sceneFreeze) {
                        $introParts += "=== 上章末物理定格锚点 ===`n$sceneFreeze"
                    }
                    if ($prevChapTail) { $introParts += "=== 上一章末尾片段（最后 800 字） ===`n$prevChapTail" }
                    if ($globalBrief) { $introParts += "=== 本章总控红线与事实校准 ===`n$globalBrief" }
                    $introParts += "下方助手消息是本章已定稿的前文段落。请完整消化前文动作、对话、站位与节奏，准备按后续指令无缝续写。"
                    $sentCooldownThisTurn = @($cooldownTerms)
                    $uCur = Build-SegmentUserTurnContent -SegIdx $segIdx -TotalSegs $totalSegs -SegCard $segCard -NextBoundary $nextBoundary -MetaphorBudget $metaphorBudget -MinorCharsText $minorCharsText -CooldownTerms $sentCooldownThisTurn
                    $msgs += @{ role = "user"; content = ($introParts -join "`n`n") }
                    $msgs += @{ role = "assistant"; content = $writtenPrev }
                    $msgs += @{ role = "user"; content = $uCur }
                }

                $res.StatusCode = 200
                $res.ContentType = "text/event-stream; charset=utf-8"
                $res.Headers.Add("Cache-Control", "no-cache")
                Add-LocalCorsHeader $req $res
                $res.SendChunked = $true
                $outStream = $res.OutputStream

                try {
                    Write-SseEvent $outStream "stage" @{ stage = "segment"; segment_index = $segIdx; total_segments = $totalSegs; message = "正在流式执笔第 $segIdx/$totalSegs 段 [$provider / $model]..." }
                    $rawSeg = Invoke-LLMChatStream -Messages $msgs -Model $model -Temp $draftTemp -ApiBase $cfg.ApiBase -ApiKey $cfg.ApiKey -RequiresKey $cfg.RequiresKey -Provider $provider -Stage "segment" -OutStream $outStream -MaxTokens 1800 -PresencePenalty $presPen -FrequencyPenalty $freqPen
                    $segText = (Strip-ThinkTags $rawSeg).Trim()
                    # Safety strip: if k >= 2 accidentally echoed a markdown chapter heading at line 1, strip it cleanly
                    if ($segIdx -gt 1 -and $segText -match '^\s*#\s*第\s*[0-9一二三四五六七八九十百千]+\s*章[^\r\n]*\r?\n+') {
                        $segText = ($segText -replace '^\s*#\s*第\s*[0-9一二三四五六七八九十百千]+\s*章[^\r\n]*\r?\n+', '').Trim()
                    }
                    # Truncation / short-output detection flag for frontend safety guard
                    $endsClean = ($segText -match '[。！？…」”》\)\!\?\.…~—]\s*$')
                    $maybeTruncated = ($segText.Length -lt 120) -or (-not $endsClean)
                    Write-SseEvent $outStream "done" ([ordered]@{
                        ok              = $true
                        segment_index   = $segIdx
                        total_segments  = $totalSegs
                        text            = $segText
                        maybe_truncated = [bool]$maybeTruncated
                        cooldown_used   = @($cooldownTerms)
                        cooldown_sent   = @($sentCooldownThisTurn)
                    })
                } catch {
                    if ($_.Exception.Message -ne "__CLIENT_ABORTED__") {
                        try { Write-SseEvent $outStream "error" @{ ok = $false; error = $_.Exception.Message } } catch {}
                    }
                } finally {
                    try { $outStream.Close() } catch {}
                }
                continue
            }

            # Phase 3: Read dynamic style cooldown ledger for a book
            if ($method -eq "GET" -and $path -eq "/api/projects/style_cooldown") {
                $q = Get-QueryMap $req
                $bookId = [string]$q["book_id"]
                if (-not $bookId) { throw "缺少 book_id 参数" }
                $preferArch = ($q["archived"] -eq "1" -or $q["archived"] -eq "true")
                $loc = Resolve-BookDir -BookId $bookId -PreferArchived $preferArch
                $winQ = if ($q["window"] -and [int]$q["window"] -gt 0) { [int]$q["window"] } else { 3 }
                $cd = Read-StyleCooldown -BookDir $loc.Dir -DefaultWindow $winQ
                $activeTerms = @(Get-ActiveCooldownTerms -BookDir $loc.Dir -WindowChapters $winQ -MaxTerms 20)
                Send-Response $req $res 200 "application/json" (@{
                    ok           = $true
                    cooldown     = $cd
                    active_terms = $activeTerms
                } | ConvertTo-Json -Depth 8)
                continue
            }

            # Phase 3a: Fast Segment Diagnosis (Brain Model DeepSeek scans ~500-char segment against cooldown ledger & beat card -> PASS or 1~3 surgical edit instructions)
            if ($method -eq "POST" -and $path -eq "/api/segment/diagnose") {
                $body = Read-RequestJson $req
                $llm = Resolve-LLMRequest $body
                $segIdx = if ($body.segment_index -and [int]$body.segment_index -gt 0) { [int]$body.segment_index } else { 1 }
                $totalSegs = if ($body.total_segments -and [int]$body.total_segments -ge $segIdx) { [int]$body.total_segments } else { $segIdx }
                $segText = ([string]$body.segment_text).Trim()
                if (-not $segText) { throw "待体检的段落正文为空" }
                $segCard = ([string]$body.current_segment_card).Trim()
                $prevTail = ([string]$body.prev_tail).Trim()
                $writtenPrev = ([string]$body.written_segments_text).Trim()
                $metaphorBudget = if ($null -ne $body.metaphor_budget) { [int]$body.metaphor_budget } else { 1 }
                $cdWin = if ($body.cooldown_window -and [int]$body.cooldown_window -gt 0) { [int]$body.cooldown_window } else { 3 }

                $extraCd = @()
                if ($body.extra_cooldown_terms) {
                    foreach ($x in @($body.extra_cooldown_terms)) { $xs = ([string]$x).Trim(); if ($xs) { $extraCd += $xs } }
                }
                $cdBookDir = ""
                $diagContinuity = ""
                if ($body.book_id) {
                    try {
                        $cdBookDir = (Resolve-BookDir -BookId ([string]$body.book_id) -PreferArchived $false).Dir
                        $diagLedger = Read-StateLedger -BookDir $cdBookDir
                        if ($diagLedger) { $diagContinuity = Format-LedgerContinuityAnchors -Ledger $diagLedger }
                    } catch {}
                }
                $cooldownTerms = @(Get-ActiveCooldownTerms -BookDir $cdBookDir -CurrentChapterSoFar $writtenPrev -ExtraTerms $extraCd -WindowChapters $cdWin -MaxTerms 20)
                # Deterministic pre-check: check exact hits in current segment against cooldownTerms & AI slop to aid Brain model / enable fast-skip on transition chapters
                $segExtracted = Extract-StyleCooldownItemsFromText -Text $segText
                $directHits = @()
                foreach ($ct in @($cooldownTerms)) {
                    $ctStr = ([string]$ct).Trim()
                    if (-not $ctStr) { continue }
                    $parts = @($ctStr -split '/')
                    $core = if ($parts.Count -gt 0 -and $parts[0]) { ([string]$parts[0]).Trim() } else { "" }
                    if ($core.Length -ge 2 -and $segText.Contains($core)) { $directHits += $ctStr }
                }

                # Optional Transition Fast-Skip: skip Brain LLM call on 〰️ transition chapters when ALL local deterministic checks pass cleanly!
                $fastSkipTrans = [bool]$body.fast_skip_transition
                $chapWeightDiag = if ($body.chapter_weight) { ([string]$body.chapter_weight).Trim().ToLower() } else { "key" }
                if ($fastSkipTrans -and $chapWeightDiag -eq "trans") {
                    $slopHit = ($segText -match '空气仿佛凝固|嘴角勾起一抹|眼底闪过一丝|不带一丝温度|令人窒息|命运的齿轮|宛如电流|犹如雷击|仿佛置身于|心头一震|眸光一闪')
                    $endsCleanDiag = ($segText -match '[。！？…」”》\)\!\?\.…~—]\s*$')
                    $metaphorHitsCnt = ([regex]::Matches($segText, '像|仿佛|如同|宛如|犹如')).Count
                    $lenHealthy = ($segText.Length -ge 220 -and $segText.Length -le 950)
                    if ($directHits.Count -eq 0 -and (-not $slopHit) -and $endsCleanDiag -and $lenHealthy -and $metaphorHitsCnt -le ($metaphorBudget + 1)) {
                        Increment-FastSkipUsage
                        Write-ServerLog "INFO" "段级快检省流跳过 [segment $segIdx/$totalSegs][过渡章] 预扫0命中($($segText.Length)字, 比喻词=$metaphorHitsCnt)"
                        Send-Response $req $res 200 "application/json" (@{
                            ok             = $true
                            verdict        = "PASS"
                            fast_skipped   = $true
                            issues         = @()
                            used_imagery   = @($segExtracted["metaphor_roots"] | Select-Object -First 4)
                            cooldown_terms = @($cooldownTerms)
                            direct_hits    = @()
                        } | ConvertTo-Json -Depth 8)
                        continue
                    }
                }

                # Static System Prompt (ZERO dynamic $metaphorBudget inside system so all segments share KV cache!)
                $sys = "你是冷酷精准的小说段级质检官（只诊断、不改写）。你要检查执笔模型刚写出的这约 500 字单段正文是否存在实质硬伤，输出严格 JSON。`n" +
                       "【核心原则：宁可 PASS 放行保留原生文气，绝不为找茬而挑刺！】`n" +
                       "仅在命中以下 6 类明确问题时判 FIX（最多列 3 条最严重问题，精确引用原句 8~35 字）：`n" +
                       "1. duplicate_metaphor：复用了【动态冷却表】里的比喻/意象/高频微动作，或本段内比喻超过【本段比喻预算】且同类意象重复；`n" +
                       "2. ai_slop：出现明显 AI 套话（空气仿佛凝固/嘴角勾起一抹/眼底闪过一丝/不带一丝温度/令人窒息）、翻译腔或生硬解剖词；`n" +
                       "3. trailing_summary：段尾强行抒情升华、空泛总结人生/命运，破坏干脆的切停点；`n" +
                       "4. continuity_gap：段首与【上段末尾】在站位、动作、时间、称呼或情绪上明显脱节，或重复抄写了上段已经发生的动作；`n" +
                       "5. state_or_emotion_drift：穿着仪容/伤势留痕与账本或前段明显穿帮、情绪跳变断层、违背【情感表达通道/亲密边界】导致 OOC 或关系倒退/越级；`n" +
                       "6. missing_beat / boundary_overflow：遗漏【本段导演要求】的核心关键动作/意图，或越界抢写了下一段内容。`n" +
                       "若本段流畅自然、无上述实质硬伤，必须返回 verdict='PASS' 且 issues=[]！`n" +
                       "同时顺带提取本段新出现的 1~3 个显著比喻/意象词根填入 used_imagery（无则 []）。`n" +
                       "严格输出纯 JSON（无代码块、无多余解释）：`n" +
                       '{"verdict":"PASS 或 FIX","used_imagery":[],"issues":[{"type":"duplicate_metaphor|ai_slop|trailing_summary|continuity_gap|state_or_emotion_drift|missing_beat|boundary_overflow","quote":"精确摘录本段原句片段","reason":"简明命中原因","instruction":"一句话精准改法"}]}'

                # Prefix-optimal user order: chapter-constant continuity anchors FIRST, then per-segment card & text!
                $uParts = @()
                if ($diagContinuity) { $uParts += "=== 角色连续状态基准（穿着/心情余温/亲密边界/留痕） ===`n$diagContinuity" }
                if ($cooldownTerms.Count -gt 0) { $uParts += "=== 动态冷却表（近${cdWin}章+前段已用喻体与高频动作） ===`n" + ($cooldownTerms -join "、") }
                $uParts += "=== 本段比喻预算 ===`n严格 ≤ $metaphorBudget 个"
                if ($segCard) { $uParts += "=== 本段导演要求（第 $segIdx/$totalSegs 段） ===`n$segCard" }
                if ($prevTail) { $uParts += "=== 上一段末尾片段（核查段首衔接） ===`n$prevTail" }
                if ($directHits.Count -gt 0) { $uParts += "=== 程序预扫命中的冷却词提示 ===`n" + ($directHits -join "、") }
                $uParts += "=== 待检本段正文（第 $segIdx/$totalSegs 段，$($segText.Length) 字） ===`n$segText"

                $rawDiag = Invoke-LLMOnce -System $sys -User ($uParts -join "`n`n") -Model $llm.Model -Temp 0.15 -ApiBase $llm.Cfg.ApiBase -ApiKey $llm.Cfg.ApiKey -RequiresKey $llm.Cfg.RequiresKey -Provider $llm.Provider -MaxTokens 700 -TaskId ([string]$body.task_id) -Stage "diagnose"
                $parsedDiag = Parse-LLMJsonSafe $rawDiag

                $verdict = "PASS"
                $issuesOut = @()
                $usedImgOut = @($segExtracted["metaphor_roots"] | Select-Object -First 4)
                if ($null -ne $parsedDiag -and ($parsedDiag -is [System.Collections.IDictionary])) {
                    $vRaw = if ($parsedDiag.Contains("verdict")) { ([string]$parsedDiag["verdict"]).Trim().ToUpper() } else { "PASS" }
                    if ($parsedDiag.Contains("used_imagery") -and $null -ne $parsedDiag["used_imagery"]) {
                        $aiIm = @($parsedDiag["used_imagery"] | ForEach-Object { ([string]$_).Trim() } | Where-Object { $_ -and $_.Length -ge 2 -and $_ -notmatch '^(无|none)$' })
                        $usedImgOut = Add-UniqueItemsToList -SourceList $aiIm -ToAdd $usedImgOut
                    }
                    if ($vRaw -eq "FIX" -and $parsedDiag.Contains("issues") -and $null -ne $parsedDiag["issues"]) {
                        foreach ($it in @($parsedDiag["issues"] | Select-Object -First 3)) {
                            if (-not ($it -is [System.Collections.IDictionary])) { continue }
                            $qTxt = if ($it.Contains("quote") -and $it["quote"]) { ([string]$it["quote"]).Trim() } else { "" }
                            $insTxt = if ($it.Contains("instruction") -and $it["instruction"]) { ([string]$it["instruction"]).Trim() } else { "" }
                            if (-not $insTxt -and -not $qTxt) { continue }
                            $issuesOut += [ordered]@{
                                type        = if ($it.Contains("type") -and $it["type"]) { ([string]$it["type"]).Trim() } else { "duplicate_metaphor" }
                                quote       = $qTxt
                                reason      = if ($it.Contains("reason") -and $it["reason"]) { ([string]$it["reason"]).Trim() } else { "" }
                                instruction = $insTxt
                            }
                        }
                        if ($issuesOut.Count -gt 0) { $verdict = "FIX" }
                    }
                }

                Send-Response $req $res 200 "application/json" (@{
                    ok             = $true
                    verdict        = $verdict
                    issues         = @($issuesOut)
                    used_imagery   = @($usedImgOut | Select-Object -First 6)
                    cooldown_terms = @($cooldownTerms)
                    direct_hits    = @($directHits)
                } | ConvertTo-Json -Depth 8)
                continue
            }

            # Phase 3b: Conditional Surgical Micro-Polish (Writing Model Gemma 4 replaces ONLY the 1~3 diagnosed sentences, with hard length guardrail)
            if ($method -eq "POST" -and $path -eq "/api/segment/surgical_edit") {
                $body = Read-RequestJson $req
                $llm = Resolve-LLMRequest $body
                $segIdx = if ($body.segment_index -and [int]$body.segment_index -gt 0) { [int]$body.segment_index } else { 1 }
                $segText = ([string]$body.segment_text).Trim()
                if (-not $segText) { throw "待微修的段落正文为空" }
                $issues = @()
                if ($null -ne $body.issues) { $issues = @($body.issues) }
                if ($issues.Count -eq 0) {
                    Send-Response $req $res 200 "application/json" (@{ ok = $true; accepted = $false; edited_text = $segText; reject_reason = "无修改项" } | ConvertTo-Json -Depth 4)
                    continue
                }
                $polishTemp = if ($null -ne $body.polish_temp) { [double]$body.polish_temp } else { 0.55 }
                $presPen = if ($null -ne $body.presence_penalty) { [double]$body.presence_penalty } else { 0.25 }
                $freqPen = if ($null -ne $body.frequency_penalty) { [double]$body.frequency_penalty } else { 0.20 }
                $stylePrompt = if ($body.style_prompt) { ([string]$body.style_prompt).Trim() } else { "" }
                $cdTerms = @()
                if ($null -ne $body.cooldown_terms) {
                    $cdTerms = @($body.cooldown_terms | ForEach-Object { ([string]$_).Trim() } | Where-Object { $_ })
                }

                $issueLines = @()
                $iNum = 0
                foreach ($iss in ($issues | Select-Object -First 3)) {
                    $iNum++
                    $q = if ($iss.quote) { "原句『$($iss.quote)』" } else { "指定位置" }
                    $r = if ($iss.reason) { "（问题：$($iss.reason)）" } else { "" }
                    $ins = if ($iss.instruction) { [string]$iss.instruction } else { "替换为纯动作/五感白描" }
                    $issueLines += "$iNum. $q$r → 改法：$ins"
                }

                $sys = "你是极其克制的小说外科精修主笔。你只对下方【原段落正文】执行局部精准手术，严禁毁掉原有文气！`n" +
                       "【外科替换绝对铁律】`n" +
                       "1. **只修改【修改单】明确点名的句子或片段**；`n" +
                       "2. **未被修改单点名的所有句子，必须逐字原样保留**，绝不顺手改写好句子，绝不缩写或扩写无关内容；`n" +
                       "3. 替换比喻时，严禁换成冷却表里的其他禁用词，优先改用纯白描动作、声音、触感、光影或台词潜台词；`n" +
                       "4. 若本段为第 1 段且首行含『# 第XXX章 标题』，必须原样保留首行标题；`n" +
                       "5. 只输出修正后的本段完整正文，严禁输出代码块、修改说明或任何额外文字。"
                if ($stylePrompt) { $sys += "`n`n【保持原文风基调】`n$stylePrompt" }

                $uParts = @(
                    "=== 外科修改单（仅改以下 $iNum 处，其余句子逐字不动） ===`n" + ($issueLines -join "`n")
                )
                if ($cdTerms.Count -gt 0) {
                    $uParts += "=== 禁用冷却词（替换时不得落入以下意象） ===`n" + ($cdTerms -join "、")
                }
                $uParts += "=== 原段落正文（$($segText.Length) 字） ===`n$segText"

                $rawEdit = Invoke-LLMStream -System $sys -User ($uParts -join "`n`n") -Model $llm.Model -Temp $polishTemp -ApiBase $llm.Cfg.ApiBase -ApiKey $llm.Cfg.ApiKey -RequiresKey $llm.Cfg.RequiresKey -Provider $llm.Provider -Stage "surgical_edit" -OutStream $null -MaxTokens 1600 -PresencePenalty $presPen -FrequencyPenalty $freqPen
                $edited = (Clean-MarkdownFence (Strip-ThinkTags $rawEdit)).Trim()
                if ($segIdx -gt 1 -and $edited -match '^\s*#\s*第\s*[0-9一二三四五六七八九十百千]+\s*章[^\r\n]*\r?\n+') {
                    $edited = ($edited -replace '^\s*#\s*第\s*[0-9一二三四五六七八九十百千]+\s*章[^\r\n]*\r?\n+', '').Trim()
                }

                # Code-level length safety guardrail (prevent accidental summarization or runaway rewrite)
                $origLen = $segText.Length
                $editLen = $edited.Length
                $minRatio = if ($origLen -lt 250) { 0.68 } else { 0.78 }
                $minAllowed = [Math]::Max(50, [int][Math]::Floor($origLen * $minRatio))
                $maxAllowed = [int][Math]::Ceiling($origLen * 1.32) + 40
                $accepted = ($editLen -ge $minAllowed -and $editLen -le $maxAllowed)
                $rejectReason = if (-not $accepted) { "字数变化越界(${origLen}→${editLen}字)" } else { "" }

                Send-Response $req $res 200 "application/json" (@{
                    ok            = $true
                    accepted      = [bool]$accepted
                    edited_text   = if ($accepted) { $edited } else { $segText }
                    orig_chars    = $origLen
                    edited_chars  = $editLen
                    reject_reason = $rejectReason
                } | ConvertTo-Json -Depth 6)
                continue
            }

            # V3 Bidirectional Feedback: Ripple-Calibrate Volume Plan & Upcoming Unwritten Chapter Outline from Landed Prose / Latest Ledger
            if ($method -eq "POST" -and $path -eq "/api/projects/ripple_calibrate") {
                $body = Read-RequestJson $req
                $llm = Resolve-LLMRequest $body
                $bookId = [string]$body.book_id
                if (-not $bookId) { throw "缺少 book_id 参数" }
                $loc = Resolve-BookDir -BookId $bookId -PreferArchived $false
                if ($loc.Archived) { throw "归档作品只读: $($loc.Id)" }
                $detail = Get-ProjectDetail -BookId $bookId
                $vInfo = Get-VolumeOutlineText -Detail $detail -VolumeName ([string]$body.volume)
                if (-not $vInfo.Volume) { throw "未找到有效分卷" }
                $volName = $vInfo.Name
                $volPlanOld = if ($vInfo.Volume.volume_plan) { ([string]$vInfo.Volume.volume_plan).Trim() } else { "" }
                $chapTitle = ([string]$body.chapter_title).Trim()
                $chapContent = ([string]$body.chapter_content).Trim()
                $chapNum = Get-ChapterNumberFromText $chapTitle
                if ($chapNum -le 0 -and $detail.chapter_health) { $chapNum = [int]$detail.chapter_health.max_chapter_num }

                $upcomingCos = @($vInfo.Volume.chapter_outlines | Where-Object { (-not $_.written) -and ($chapNum -le 0 -or $_.chapter_num -gt $chapNum) } | Sort-Object chapter_num | Select-Object -First 3)
                $nextCo = if ($upcomingCos.Count -gt 0) { $upcomingCos[0] } else { $null }
                if (-not $volPlanOld -and -not $nextCo) {
                    Send-Response $req $res 200 "application/json" (@{
                        ok                  = $true
                        has_changes         = $false
                        summary             = "当前卷尚未建立独立卷纲且暂无后续未写章纲，无需反向校准。"
                        volume_plan_changes = @()
                        next_outline_changes = @()
                    } | ConvertTo-Json -Depth 5)
                    continue
                }

                $ledgerObj = Read-StateLedger -BookDir $loc.Dir
                $ledgerTxt = if ($ledgerObj) { ConvertTo-Json -InputObject $ledgerObj -Depth 8 } else { [string]$detail.tracker }

                $sys = Build-SharedBookSystemPrefix -Detail $detail -VolumeName $volName
                $taskDirective = "=== 【本轮任务：长篇连载反向联动校准架构师】 ===`n" +
                                 "你是长篇连载反向联动校准架构师。作者刚完成并认可了最新一章正文（正文中可能产生了良性涌现的新细节：如提前透出某条线索、穿着或留痕变化、亲密边界推进或伏笔变动）。`n" +
                                 "职责：拿下方【最新状态账本与刚落盘正文（绝对现实）】对照 system 中已挂载的【当前卷《$volName》独立卷纲】与下方【下一章待写细纲】，判断是否有实质偏差需要**反向向上同步更新**。`n" +
                                 "【铁律】`n" +
                                 "1. 无实质影响绝不瞎改！仅当已写事实与后续卷纲/下章细纲存在明确冲突（如伏笔已提前触发、穿着/伤势/心情/关系前提对不上）时才标记 has_changes=true；`n" +
                                 "2. 若需修改卷纲或下一章细纲，必须保留原模板全部栏目与未受影响细节，只微调受影响的节点或开场承接；`n" +
                                 "3. 严格输出纯 JSON 对象（无代码块、无多余解释）：`n" +
                                 '{"has_changes":true,"summary":"1~2句总结正文涌现了哪些需同步的现实变化","volume_plan_changes":["需要同步修改卷纲的具体条目（无则[]）"],"proposed_volume_plan":"若volume_plan_changes非空则输出修订后的完整卷纲Markdown，否则空字符串","next_outline_changes":["需要校准下一章细纲的具体条目（无则[]）"],"proposed_next_outline":"若next_outline_changes非空则输出修订后的完整下一章细纲Markdown，否则空字符串"}'

                $uParts = @(
                    $taskDirective,
                    "=== 最新状态账本（已发生现实） ===`n$ledgerTxt"
                )
                if ($chapContent) {
                    $excerpt = if ($chapContent.Length -gt 3200) { $chapContent.Substring(0, 3200) } else { $chapContent }
                    $uParts += "=== 刚认可落盘的章节正文【$chapTitle】 ===`n$excerpt"
                }
                if ($nextCo) { $uParts += "=== 下一章待写细纲《$($nextCo.title)》（文件名：$($nextCo.filename)，待核查） ===`n$($nextCo.content)" }
                if ($upcomingCos.Count -gt 1) {
                    $more = ($upcomingCos | Select-Object -Skip 1 | ForEach-Object { "- $($_.title)" }) -join "`n"
                    $uParts += "=== 后续待写章目参考 ===`n$more"
                }

                $rawCal = Invoke-LLMOnce -System $sys -User ($uParts -join "`n`n") -Model $llm.Model -Temp 0.2 -ApiBase $llm.Cfg.ApiBase -ApiKey $llm.Cfg.ApiKey -RequiresKey $llm.Cfg.RequiresKey -Provider $llm.Provider -MaxTokens 4096 -TaskId ([string]$body.task_id) -Stage "ripple"
                $parsedCal = Parse-LLMJsonSafe $rawCal
                if ($null -eq $parsedCal) { throw "反向联动校准返回格式无法解析，请重试。" }

                $vpChanges = if ($parsedCal.Contains("volume_plan_changes") -and $null -ne $parsedCal["volume_plan_changes"]) { @($parsedCal["volume_plan_changes"] | ForEach-Object { ([string]$_).Trim() } | Where-Object { $_ }) } else { @() }
                $noChanges = if ($parsedCal.Contains("next_outline_changes") -and $null -ne $parsedCal["next_outline_changes"]) { @($parsedCal["next_outline_changes"] | ForEach-Object { ([string]$_).Trim() } | Where-Object { $_ }) } else { @() }
                $propVp = if ($parsedCal.Contains("proposed_volume_plan") -and $parsedCal["proposed_volume_plan"]) { (Clean-MarkdownFence ([string]$parsedCal["proposed_volume_plan"])).Trim() + "`n" } else { "" }
                $propNo = if ($parsedCal.Contains("proposed_next_outline") -and $parsedCal["proposed_next_outline"]) { (Clean-MarkdownFence ([string]$parsedCal["proposed_next_outline"])).Trim() + "`n" } else { "" }
                $hasChg = ([bool]$parsedCal["has_changes"]) -or ($vpChanges.Count -gt 0) -or ($noChanges.Count -gt 0)

                Send-Response $req $res 200 "application/json" (@{
                    ok                    = $true
                    volume                = $volName
                    has_changes           = [bool]$hasChg
                    summary               = if ($parsedCal.Contains("summary") -and $parsedCal["summary"]) { ([string]$parsedCal["summary"]).Trim() } else { "已完成核查" }
                    volume_plan_changes   = @($vpChanges)
                    old_volume_plan       = $volPlanOld
                    proposed_volume_plan  = $propVp
                    next_outline_filename = if ($nextCo) { [string]$nextCo.filename } else { "" }
                    next_outline_title    = if ($nextCo) { [string]$nextCo.title } else { "" }
                    next_outline_changes  = @($noChanges)
                    old_next_outline      = if ($nextCo) { [string]$nextCo.content } else { "" }
                    proposed_next_outline = $propNo
                } | ConvertTo-Json -Depth 6)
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
