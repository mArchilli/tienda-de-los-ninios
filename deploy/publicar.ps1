<#
.SYNOPSIS
    Publica La Tienda de los Ninios en el hosting: verifica git, compila, sube y corre deploy-hosting.sh por SSH.

.DESCRIPTION
    Corre desde cualquier carpeta. Pasos:
      1. El arbol de git (archivos versionados) tiene que estar limpio y HEAD == origin/main (hace `git fetch` antes).
      2. `npm run build` y arma build.tar.gz con BUILD_COMMIT (el commit que se compilo). En el hosting no hay Node.
      3. Sube deploy-hosting.sh y build.tar.gz a ~/deploy-tienda y compara los sha256 local vs. remoto.
      4. Ejecuta en el servidor (ssh -t) deploy-hosting.sh, con --ensayo si se pidio.

    El servidor hace el resto: backup de archivos y base, modo mantenimiento, git reset al commit de main, migraciones,
    verificacion y vuelta atras automatica si algo falla. No maneja ningun secreto: usa el alias SSH `tienda-hosting`
    de tu ~/.ssh/config. No hace commits ni push.

.PARAMETER Ensayo
    Corre deploy-hosting.sh --ensayo: solo verificaciones, no toca nada en el sitio. Hacelo SIEMPRE antes del deploy real.

.PARAMETER SoloLocal
    Para probar: hace los pasos 1 y 2 y se detiene antes de conectarse al servidor.

.EXAMPLE
    powershell -NoProfile -ExecutionPolicy Bypass -File .\deploy\publicar.ps1 -Ensayo
    powershell -NoProfile -ExecutionPolicy Bypass -File .\deploy\publicar.ps1
#>
[CmdletBinding()]
param(
    [switch]$Ensayo,
    [switch]$SoloLocal
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2

# --- Configuracion ---------------------------------------------------------------------------------------------------------
$repo      = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
$alias     = 'tienda-hosting'
$ssh       = Join-Path $env:SystemRoot 'System32\OpenSSH\ssh.exe'
$scp       = Join-Path $env:SystemRoot 'System32\OpenSSH\scp.exe'
$tar       = Join-Path $env:SystemRoot 'System32\tar.exe'
$sshOpts   = @('-o', 'BatchMode=yes', '-o', 'IdentitiesOnly=yes', '-o', 'ConnectTimeout=15')
$rama      = 'main'
$remoteDir = 'deploy-tienda'
$stage     = Join-Path $env:TEMP 'tienda-deploy'
$shLocal   = Join-Path $repo 'deploy\deploy-hosting.sh'
$tgzLocal  = Join-Path $stage 'build.tar.gz'

function Paso([string]$t) { Write-Host ''; Write-Host "==> $t" -ForegroundColor Cyan }
function Ok([string]$t)   { Write-Host "[ok] $t" -ForegroundColor Green }
function Fallar([string]$t) { Write-Host "[error] $t" -ForegroundColor Red; exit 1 }
function Invoke-RepoGit { & git -C $repo @args; if ($LASTEXITCODE -ne 0) { Fallar "git $($args -join ' ') fallo." } }
# En PowerShell 5.1 todo lo que un programa externo escribe por stderr cuenta como error; aca solo importa el codigo de salida.
function Nativo([scriptblock]$b) { $old = $ErrorActionPreference; $ErrorActionPreference = 'Continue'; try { & $b } finally { $ErrorActionPreference = $old } }

# --- 1. Git ----------------------------------------------------------------------------------------------------------------
Paso '1. Verificando git'
foreach ($p in @($ssh, $scp, $tar)) { if (-not (Test-Path $p)) { Fallar "No encuentro $p." } }
foreach ($c in @('git', 'npm')) { if (-not (Get-Command $c -ErrorAction SilentlyContinue)) { Fallar "Falta $c en el PATH." } }

Invoke-RepoGit fetch -q origin $rama
$sucio = (& git -C $repo status --porcelain --untracked-files=no)
if ($sucio) { Fallar "Hay cambios sin commitear en archivos versionados:`n$($sucio -join "`n")" }
$head   = (& git -C $repo rev-parse HEAD).Trim()
$origin = (& git -C $repo rev-parse "origin/$rama").Trim()
if ((& git -C $repo rev-parse --abbrev-ref HEAD).Trim() -ne $rama) { Fallar "Tenes que estar en la rama $rama." }
if ($head -ne $origin) { Fallar "HEAD ($($head.Substring(0,7))) no coincide con origin/$rama ($($origin.Substring(0,7))). Hace push (o pull) primero: el servidor despliega lo que esta en GitHub." }
Ok "HEAD == origin/$rama == $($head.Substring(0,7))"

# --- 2. Build --------------------------------------------------------------------------------------------------------------
Paso '2. Compilando assets (npm run build)'
Push-Location $repo
try {
    Nativo { cmd /c "npm run build 2>&1" }
    if ($LASTEXITCODE -ne 0) { Fallar 'npm run build fallo.' }
} finally { Pop-Location }
$manifest = Join-Path $repo 'public\build\manifest.json'
if (-not (Test-Path $manifest)) { Fallar 'El build no genero public/build/manifest.json.' }

if (Test-Path $stage) { Remove-Item -Recurse -Force $stage }
$pack = Join-Path $stage 'pack'
New-Item -ItemType Directory -Force -Path $pack | Out-Null
Copy-Item -Recurse (Join-Path $repo 'public\build') (Join-Path $pack 'build')
[System.IO.File]::WriteAllText((Join-Path $pack 'BUILD_COMMIT'), $head, (New-Object System.Text.UTF8Encoding($false)))
Nativo { & $tar -czf $tgzLocal -C $pack build BUILD_COMMIT }
if ($LASTEXITCODE -ne 0) { Fallar 'No pude armar build.tar.gz.' }

# deploy-hosting.sh siempre con fin de linea LF (bash no tolera CRLF).
$shTmp = Join-Path $stage 'deploy-hosting.sh'
$contenido = [System.IO.File]::ReadAllText($shLocal) -replace "`r`n", "`n"
[System.IO.File]::WriteAllText($shTmp, $contenido, (New-Object System.Text.UTF8Encoding($false)))
Ok ("build.tar.gz listo ({0:N1} MB) para el commit {1}" -f ((Get-Item $tgzLocal).Length / 1MB), $head.Substring(0, 7))

if ($SoloLocal) { Write-Host "`n-SoloLocal: me detengo antes de conectarme al servidor." -ForegroundColor Yellow; exit 0 }

# --- 3. Subida -------------------------------------------------------------------------------------------------------------
Paso '3. Subiendo al servidor'
Nativo { & $ssh @sshOpts $alias "mkdir -p ~/$remoteDir" }
if ($LASTEXITCODE -ne 0) { Fallar "No pude conectarme a $alias (revisa ~/.ssh/config y que la clave este cargada en hPanel)." }
Nativo { & $scp @sshOpts $shTmp $tgzLocal "${alias}:~/$remoteDir/" }
if ($LASTEXITCODE -ne 0) { Fallar 'scp fallo.' }

$hashLocal = @{
    'deploy-hosting.sh' = (Get-FileHash $shTmp -Algorithm SHA256).Hash.ToLower()
    'build.tar.gz'      = (Get-FileHash $tgzLocal -Algorithm SHA256).Hash.ToLower()
}
$remoto = Nativo { & $ssh @sshOpts $alias "cd ~/$remoteDir && sha256sum deploy-hosting.sh build.tar.gz" }
if ($LASTEXITCODE -ne 0) { Fallar 'No pude verificar los hashes en el servidor.' }
foreach ($linea in $remoto) {
    $partes = ($linea -split '\s+')
    if ($hashLocal[$partes[1]] -ne $partes[0]) { Fallar "El hash de $($partes[1]) no coincide: la subida llego danada." }
}
Ok 'archivos subidos y verificados (sha256 coincide)'

# --- 4. Ejecucion en el servidor -------------------------------------------------------------------------------------------
Paso ('4. Ejecutando deploy-hosting.sh' + $(if ($Ensayo) { ' --ensayo' } else { '' }))
$cmd = "bash ~/$remoteDir/deploy-hosting.sh" + $(if ($Ensayo) { ' --ensayo' } else { '' })
Nativo { & $ssh @sshOpts -t $alias $cmd }
$rc = $LASTEXITCODE
if ($rc -ne 0) { Fallar "deploy-hosting.sh termino con codigo $rc (mira el detalle arriba)." }

Write-Host ''
if ($Ensayo) { Ok 'Ensayo OK: no se toco nada en el sitio.' } else { Ok 'Deploy terminado.' }
