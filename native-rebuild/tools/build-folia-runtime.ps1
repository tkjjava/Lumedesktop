param(
    [Parameter(Mandatory = $true)][string]$Destination,
    [string]$NodePath = 'C:\Program Files\nodejs\node.exe',
    [string]$LogDirectory = '',
    [switch]$DependenciesOnly
)
$ErrorActionPreference = 'Stop'
# 老猫美化版：打包步跑在 Windows PowerShell 5.1 里（workflow 调的是 powershell.exe，
# 外层 pwsh 7 只是启动器），5.1 没有 $PSNativeCommandErrorActionPreference；
# 下面那行只在有人用 pwsh 7 跑时才起作用。真正的防线是 Invoke-Native（见下方）：
# 原生命令调用一律走它，stderr 不再是终止错误，失败由 $LASTEXITCODE 判断。
if ($PSVersionTable.PSVersion.Major -ge 7) { $PSNativeCommandErrorActionPreference = $false }
# 老猫美化版：5.1 下 $ErrorActionPreference='Stop' 会把原生命令写 stderr 的行为
# 当成终止错误（NativeCommandError），在 $LASTEXITCODE 检查前把脚本杀掉——
# 第八轮就是这么死的：stage 脚本的真实报错被 NativeCommandError 盖掉了，
# 日志里只剩一个空洞的错误 ID。Invoke-Native 把偏好临时降到 Continue 再调，
# 真正的失败仍由调用方的 $LASTEXITCODE 检查判断。
function Invoke-Native {
    param([scriptblock]$Command)
    $previousPreference = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try { & $Command } finally { $ErrorActionPreference = $previousPreference }
}
$sourceRoot = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..'))
$repositoryRoot = Split-Path -Parent $sourceRoot
$runtimeRoot = Join-Path $sourceRoot 'music-runtime'
$stage = [IO.Path]::GetFullPath($Destination)
if (-not $LogDirectory) { $LogDirectory = Join-Path $repositoryRoot 'build-artifacts\music-folia-six' }
$evidenceRoot = [IO.Path]::GetFullPath($LogDirectory)
New-Item -ItemType Directory -Force -Path $evidenceRoot | Out-Null
if ((Test-Path -LiteralPath $stage) -and @(Get-ChildItem -LiteralPath $stage -Force).Count -gt 0) {
    throw 'Destination is not empty. Choose a new stage directory; no files were removed.'
}
if (-not (Test-Path -LiteralPath $NodePath -PathType Leaf)) { throw 'Node.js 24.x is required.' }
$nodeVersion = (& $NodePath --version).Trim()
# 老猫美化版：只要求主版本是 24。原版写死 v24.15.0，runner 上的 Node 24.x
# 一打补丁就漂移（实测 24.22.3），每次都炸；校验用的 SHASUMS 与 LICENSE
# 也跟着实测版本取，仍按官方发布校验安装的 node.exe，不降低校验强度。
if ($nodeVersion -notmatch '^v24\.') { throw "Expected Node v24.x, found $nodeVersion" }
$nodeChecksums = Join-Path $evidenceRoot "node-$nodeVersion-SHASUMS256.txt"
Invoke-WebRequest -Uri "https://nodejs.org/dist/$nodeVersion/SHASUMS256.txt" -OutFile $nodeChecksums
$nodeLine = Get-Content -LiteralPath $nodeChecksums | Where-Object { $_ -match '  win-x64/node.exe$' }
if (@($nodeLine).Count -ne 1) { throw 'Official Node checksum is missing or ambiguous.' }
$nodeHash = (Get-FileHash -LiteralPath $NodePath -Algorithm SHA256).Hash
if ($nodeLine.Substring(0, 64) -ine $nodeHash) { throw 'Installed Node differs from the official Windows x64 binary.' }
$nodeLicense = Join-Path $evidenceRoot "NODE-$nodeVersion-LICENSE.txt"
Invoke-WebRequest -Uri "https://raw.githubusercontent.com/nodejs/node/$nodeVersion/LICENSE" -OutFile $nodeLicense

$npmCli = Join-Path (Split-Path -Parent $NodePath) 'node_modules\npm\bin\npm-cli.js'
if (-not (Test-Path -LiteralPath $npmCli)) { throw 'Node npm CLI is required for locked production dependency staging.' }
$dependencyRoot = Join-Path $evidenceRoot 'production-dependencies'
New-Item -ItemType Directory -Force -Path $dependencyRoot | Out-Null
Copy-Item -LiteralPath (Join-Path $runtimeRoot 'package.json'),(Join-Path $runtimeRoot 'package-lock.json') -Destination $dependencyRoot -Force
$lockHash = (Get-FileHash -LiteralPath (Join-Path $runtimeRoot 'package-lock.json')).Hash
$receipt = Join-Path $dependencyRoot 'dependency-receipt.json'
$reuse = $false
if (Test-Path -LiteralPath $receipt) {
    $previous = Get-Content -LiteralPath $receipt -Raw | ConvertFrom-Json
    $reuse = $previous.lockHash -eq $lockHash -and (Test-Path -LiteralPath (Join-Path $dependencyRoot 'node_modules\@koromix\koffi-win32-x64\package.json'))
}
if (-not $reuse) {
    Invoke-Native { & $NodePath $npmCli ci --prefix $dependencyRoot --omit=dev --ignore-scripts --no-audit --no-fund --loglevel=error *> (Join-Path $evidenceRoot 'npm-production-stage.log') }
    if ($LASTEXITCODE -ne 0) { Get-Content -LiteralPath (Join-Path $evidenceRoot 'npm-production-stage.log') -Tail 35; throw 'Locked production dependency install failed.' }
    @{ lockHash = $lockHash; nodeVersion = $nodeVersion } | ConvertTo-Json | Set-Content -LiteralPath $receipt -Encoding utf8
}

if ($DependenciesOnly) { Write-Output 'FOLIA_RUNTIME_DEPENDENCIES_READY'; exit 0 }
# 老猫美化版：provider 打包要用到 esbuild，但它只在 devDependencies 里；
# 生产依赖安装用了 --omit=dev，music-runtime 自己的 node_modules 从没装过，
# build.mjs 按 Node 解析规则找不到 esbuild。ESM 不认 NODE_PATH，只能把
# esbuild 装进 $runtimeRoot\node_modules。只装这一个包，版本与
# package.json 的 devDependencies 一致（0.25.12）；--no-save 不动
# package.json 与 lockfile，也不进生产 staging。
Invoke-Native { & $NodePath $npmCli install --prefix $runtimeRoot --no-save esbuild@0.25.12 --no-audit --no-fund --loglevel=error *> (Join-Path $evidenceRoot 'esbuild-install.log') }
if ($LASTEXITCODE -ne 0) { Get-Content -LiteralPath (Join-Path $evidenceRoot 'esbuild-install.log') -Tail 35; throw 'esbuild install for provider build failed.' }
Invoke-Native { & $NodePath (Join-Path $runtimeRoot 'provider\build.cjs') *> (Join-Path $evidenceRoot 'provider-build.log') }
if ($LASTEXITCODE -ne 0) { throw 'Provider bundle build failed.' }
Invoke-Native { & $NodePath (Join-Path $PSScriptRoot 'stage-folia-runtime.cjs') $runtimeRoot $stage $dependencyRoot $NodePath $nodeLicense *> (Join-Path $evidenceRoot 'runtime-stage.log') }
if ($LASTEXITCODE -ne 0) { Get-Content -LiteralPath (Join-Path $evidenceRoot 'runtime-stage.log') -Tail 35; throw 'Runtime assembly failed.' }
Invoke-Native { & $NodePath (Join-Path $PSScriptRoot 'verify-folia-runtime.cjs') $runtimeRoot $stage *> (Join-Path $evidenceRoot 'runtime-verification.json') }
if ($LASTEXITCODE -ne 0) { Get-Content -LiteralPath (Join-Path $evidenceRoot 'runtime-verification.json') -Tail 25; throw 'Runtime payload or source verification failed.' }
$inventory = Get-Content -LiteralPath (Join-Path $stage 'runtime-inventory.json') -Raw | ConvertFrom-Json
Write-Output ("FOLIA_RUNTIME_STAGE_OK files={0} packages={1} nodeSha256={2}" -f $inventory.files.Count,$inventory.packages.Count,$nodeHash)
