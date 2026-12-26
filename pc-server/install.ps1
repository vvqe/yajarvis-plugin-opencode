#Requires -Version 5.1
# Установка сервиса jarvis-opencode-bridge на Windows:
#  - находит opencode-cli.exe;
#  - создаёт config.json со случайным токеном (если его ещё нет);
#  - добавляет ярлык в автозагрузку пользователя (скрытый запуск через launch.vbs);
#  - запускает сервис и проверяет его локально;
#  - печатает адрес и токен для настроек плагина «OpenCode» в YaJarvis.
param(
    [string]$OpencodePath = ''
)
$ErrorActionPreference = 'Stop'
$dir = Split-Path -Parent $MyInvocation.MyCommand.Path
Set-Location $dir

$node = (Get-Command node.exe -ErrorAction SilentlyContinue).Source
if (-not $node) {
    throw 'Node.js не найден. Установите Node.js LTS (18+): https://nodejs.org/'
}
if (-not (Test-Path (Join-Path $dir 'server.js'))) {
    throw 'server.js не найден рядом с install.ps1'
}

function Find-OpencodeCli {
    param([string]$Preferred = '')
    if ($Preferred) {
        if (Test-Path -LiteralPath $Preferred) { return (Resolve-Path -LiteralPath $Preferred).Path }
        $cmd = Get-Command $Preferred -ErrorAction SilentlyContinue
        if ($cmd) { return $cmd.Source }
    }
    $candidates = New-Object System.Collections.Generic.List[string]
    foreach ($name in @('opencode-cli.exe', 'opencode.exe')) {
        $cmd = Get-Command $name -ErrorAction SilentlyContinue
        if ($cmd -and $cmd.Source) { $candidates.Add($cmd.Source) }
    }
    $candidates.Add((Join-Path $env:LOCALAPPDATA 'Programs\OpenCode Rune\opencode-cli.exe'))
    $candidates.Add((Join-Path $env:LOCALAPPDATA 'Programs\ai.opencode.desktop\opencode-cli.exe'))
    $cliRoot = Join-Path $env:APPDATA 'rune-opencode\cli'
    if (Test-Path -LiteralPath $cliRoot) {
        Get-ChildItem -LiteralPath $cliRoot -Recurse -Filter 'opencode-cli.exe' -ErrorAction SilentlyContinue |
            Sort-Object LastWriteTime -Descending |
            Select-Object -First 3 |
            ForEach-Object { $candidates.Add($_.FullName) }
    }
    foreach ($c in $candidates) {
        if ($c -and (Test-Path -LiteralPath $c)) { return (Resolve-Path -LiteralPath $c).Path }
    }
    return ''
}

$detectedOpencode = Find-OpencodeCli -Preferred $OpencodePath
if ($detectedOpencode) {
    Write-Output ("OpenCode CLI: " + $detectedOpencode)
} else {
    Write-Output 'OpenCode CLI не найден автоматически. Укажите путь к opencode-cli.exe в config.json (поле opencodePath) или запустите install.ps1 с -OpencodePath "C:\путь\opencode-cli.exe".'
}

# Предпочитаем интерфейс маршрута по умолчанию.
$ip = $null
try {
    $route = Get-NetRoute -DestinationPrefix '0.0.0.0/0' -ErrorAction SilentlyContinue | Sort-Object RouteMetric | Select-Object -First 1
    if ($route) {
        $ip = (Get-NetIPAddress -InterfaceIndex $route.ifIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue |
            Where-Object { $_.IPAddress -notlike '169.254.*' } | Select-Object -First 1).IPAddress
    }
} catch { }
if (-not $ip) {
    $ip = (Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue |
        Where-Object { $_.IPAddress -notlike '127.*' -and $_.IPAddress -notlike '169.254.*' } |
        Select-Object -First 1).IPAddress
}
if ($ip) {
    $parts = $ip.Split('.')
    $cidr = "$($parts[0]).$($parts[1]).$($parts[2]).0/24"
} else {
    $cidr = '192.168.0.0/24'
}

$cfgPath = Join-Path $dir 'config.json'
if (-not (Test-Path $cfgPath)) {
    $bytes = New-Object byte[] 32
    $rng = [Security.Cryptography.RandomNumberGenerator]::Create()
    $rng.GetBytes($bytes)
    $rng.Dispose()
    $token = ($bytes | ForEach-Object { $_.ToString('x2') }) -join ''
    $cfg = [ordered]@{
        port            = 8766
        token           = $token
        allowCidr       = $cidr
        opencodePath    = $detectedOpencode
        workspace       = (Join-Path $dir 'workspace')
        model           = ''
        agent           = ''
        autoApprove     = $false
        timeoutSec      = 180
        maxAnswerChars  = 4000
        continueSession = $true
        title           = 'YaJarvis голос'
    }
    [IO.File]::WriteAllText($cfgPath, ($cfg | ConvertTo-Json), (New-Object System.Text.UTF8Encoding($false)))
    Write-Output 'Создан config.json (токен сгенерирован, opencodePath заполнен автоматически, если найден).'
} else {
    Write-Output 'config.json уже существует — оставляю как есть.'
    try {
        $existing = Get-Content $cfgPath -Raw -Encoding UTF8 | ConvertFrom-Json
        if ((-not $existing.opencodePath) -and $detectedOpencode) {
            $existing.opencodePath = $detectedOpencode
            [IO.File]::WriteAllText($cfgPath, ($existing | ConvertTo-Json -Depth 6), (New-Object System.Text.UTF8Encoding($false)))
            Write-Output 'В config.json был пустой opencodePath — заполнил найденным путём.'
        }
    } catch { }
}
$cfg = Get-Content $cfgPath -Raw -Encoding UTF8 | ConvertFrom-Json
$workspace = [string]$cfg.workspace
if (-not $workspace) { $workspace = Join-Path $dir 'workspace' }
New-Item -ItemType Directory -Force -Path $workspace | Out-Null

# Останавливаем предыдущий экземпляр, если он запущен.
$pidPath = Join-Path $dir 'server.pid'
if (Test-Path $pidPath) {
    $old = Get-Content $pidPath -ErrorAction SilentlyContinue
    if ($old) {
        Stop-Process -Id ([int]$old) -Force -ErrorAction SilentlyContinue
        Start-Sleep -Milliseconds 500
    }
}

# Ярлык в автозагрузке пользователя.
$startup = [Environment]::GetFolderPath('Startup')
$lnkPath = Join-Path $startup 'JarvisOpenCode.lnk'
$wscript = Join-Path $env:WINDIR 'System32\wscript.exe'
$ws = New-Object -ComObject WScript.Shell
$sc = $ws.CreateShortcut($lnkPath)
$sc.TargetPath = $wscript
$sc.Arguments = '"' + (Join-Path $dir 'launch.vbs') + '"'
$sc.WorkingDirectory = $dir
$sc.WindowStyle = 7
$sc.Description = 'Jarvis OpenCode Bridge'
$sc.Save()
Write-Output ("Ярлык автозагрузки: " + $lnkPath)

# Скрытый запуск.
Start-Process -FilePath $wscript -ArgumentList ('"' + (Join-Path $dir 'launch.vbs') + '"')
Start-Sleep -Seconds 2

# Локальная проверка.
try {
    $ping = Invoke-RestMethod -Uri ("http://127.0.0.1:" + $cfg.port + "/ping") -Headers @{ 'X-Token' = $cfg.token } -TimeoutSec 5
    Write-Output ("Сервис запущен: " + ($ping | ConvertTo-Json -Compress))
} catch {
    Write-Output ("Сервис не ответил на локальную проверку: " + $_.Exception.Message)
    Write-Output 'Проверьте, что порт не занят, и посмотрите logs\opencode.log.'
}

Write-Output ''
Write-Output '--- Для настроек плагина «OpenCode» в YaJarvis ---'
if ($ip) {
    Write-Output ("Адрес сервиса: http://" + $ip + ":" + $cfg.port)
} else {
    Write-Output ("Адрес сервиса: http://<IP_ПК>:" + $cfg.port)
}
Write-Output ("Токен доступа: " + $cfg.token)
if ($cfg.opencodePath) {
    Write-Output ("OpenCode CLI: " + $cfg.opencodePath)
} else {
    Write-Output 'OpenCode CLI: НЕ УКАЗАН — впишите путь к opencode-cli.exe в config.json (opencodePath) и перезапустите сервис.'
}
Write-Output ("Рабочая папка OpenCode: " + $workspace)
Write-Output ''
Write-Output 'Если Windows спросит доступ для node.exe — разрешите частные сети.'
