param($Settings)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$archive = Join-Path $HOME $Settings.archiveName
if ($Settings.action -eq 'cleanup') {
    if (Test-Path -LiteralPath $archive) { Remove-Item -LiteralPath $archive }
    return
}

# Windows PowerShell 5.1 不会把原生命令的非零退出码当成异常。
function Invoke-Docker {
    & docker.exe @args
    if ($LASTEXITCODE -ne 0) { throw "docker $($args[0]) 执行失败，退出码 $LASTEXITCODE" }
}

$engine = Invoke-Docker info --format '{{.OSType}}/{{.Architecture}}'
$platform = $engine -replace '/x86_64$', '/amd64' -replace '/aarch64$', '/arm64'
if ($platform -ne $Settings.platform) {
    throw "Docker 引擎为 $engine，请检查 Linux 容器模式和 DEPLOY_PLATFORM ($($Settings.platform))。"
}
Invoke-Docker compose version
$dir = $Settings.remoteDir
if ($dir.StartsWith('~/')) { $dir = Join-Path $HOME $dir.Substring(2) }
$service = $Settings.service
$image = $Settings.image
$files = 'compose.yaml', 'compose.yml', 'docker-compose.yaml', 'docker-compose.yml'
$composeFile = $files | ForEach-Object { Join-Path $dir $_ } |
    Where-Object { Test-Path -LiteralPath $_ -PathType Leaf } | Select-Object -First 1
if (!$composeFile) {
    if ($Settings.action -eq 'check') {
        Write-Output "首次部署将在 $dir 创建 docker-compose.yaml，端口 1905。"
        return
    }
    [IO.Directory]::CreateDirectory($dir) | Out-Null
    [IO.Directory]::CreateDirectory((Join-Path $dir 'data')) | Out-Null
    $composeFile = Join-Path $dir 'docker-compose.yaml'
    $yaml = @"
services:
  '${service}':
    image: '$image'
    init: true
    restart: unless-stopped
    ports:
      - "1905:1905"
    environment:
      mdataDir: /iptv/data
      mport: "1905"
    volumes:
      - ./data:/iptv/data
      - ysp-profile:/iptv/data/yangshipin/chrome-profile

volumes:
  ysp-profile:
"@
    New-Item -Path $composeFile -ItemType File -Value $yaml | Out-Null
}
Set-Location -LiteralPath $dir
$config = (Invoke-Docker compose config --format json | Out-String) | ConvertFrom-Json
if ($config.services.$service.image -cne $image) {
    throw "请检查 $composeFile 中 services.$service.image，应为 $image。"
}
if ($Settings.action -eq 'check') { return }

# 同一部署目录的加载和重建串行执行，避免并发覆盖同名镜像。
$lock = [IO.File]::Open((Join-Path $dir '.deploy.lock'), 'OpenOrCreate', 'Write', 'None')
try {
    Invoke-Docker load -i $archive
    Invoke-Docker compose up -d --no-deps --no-build --pull never --force-recreate $service
    Write-Output '[6/6] 检查容器状态…'
    $container = Invoke-Docker compose ps -a -q $service
    if (!$container) { throw '没有找到部署后的容器。' }
    for ($attempt = 1; $attempt -le 30; $attempt++) {
        $state = Invoke-Docker inspect --format '{{json .State}}' $container | ConvertFrom-Json
        if ($state.Status -eq 'running' -and ($state.Health.Status -eq 'healthy' -or (!$state.Health -and $attempt -ge 3))) {
            Invoke-Docker compose ps $service
            return
        }
        if ($state.Status -in 'exited', 'dead', 'restarting' -or $state.Health.Status -eq 'unhealthy') { break }
        Start-Sleep -Seconds 2
    }
    Invoke-Docker compose logs --tail=80 $service
    throw '容器启动或健康检查失败。'
} finally {
    $lock.Dispose()
}
