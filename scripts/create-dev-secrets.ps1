# Creates the Kubernetes secrets of the dev environment. Secrets never go to Git: in dev
# they are created with this script, in prod External Secrets reads them from Azure Key Vault.
#
# Reads SQL_SA_PASSWORD, RABBITMQ_USER, RABBITMQ_PASSWORD and JWT_SIGNING_KEY from the .env
# of the API repository (the same one docker compose uses). The passwords of the SQL logins
# health_app and health_migrations are generated once and kept in .env.dev of this
# repository (ignored by Git). GHCR_USER and GHCR_TOKEN (read:packages) are optional: they
# are only needed while the images are private.
#
# Usage: ./scripts/create-dev-secrets.ps1 [-ApiEnvFile ..\health-authorizations-api\.env] [-Context docker-desktop]

param(
    [string]$ApiEnvFile = (Join-Path (Split-Path -Parent (Split-Path -Parent $PSScriptRoot)) 'health-authorizations-api/.env'),
    [string]$Context
)

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$localEnvFile = Join-Path $root '.env.dev'
$infraNamespace = 'health-authorizations-infra-dev'
$appNamespace = 'health-authorizations-dev'

function Read-EnvFile([string]$path) {
    $values = @{}
    if (Test-Path $path) {
        Get-Content $path | Where-Object { $_ -match '^\s*([A-Z_]+)\s*=\s*(.*)$' } | ForEach-Object {
            $values[$Matches[1]] = $Matches[2].Trim()
        }
    }
    return $values
}

# Meets the SQL Server password policy and has no characters that break a connection string.
function New-Password {
    $alphabet = 'ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz23456789'
    $bytes = New-Object byte[] 24
    [System.Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($bytes)
    $chars = $bytes | ForEach-Object { $alphabet[$_ % $alphabet.Length] }
    return (-join $chars) + '-Aa1'
}

function Invoke-Kubectl {
    $arguments = @()
    if ($Context) { $arguments += @('--context', $Context) }
    $arguments += $args
    $input | & kubectl @arguments
    if ($LASTEXITCODE -ne 0) { throw "kubectl $($args -join ' ') terminó con código $LASTEXITCODE." }
}

# kubectl create --dry-run + apply: creates the secret or updates it if it already exists.
function Set-Secret([string]$namespace, [string]$name, [hashtable]$data) {
    $literals = $data.GetEnumerator() | ForEach-Object { "--from-literal=$($_.Key)=$($_.Value)" }
    $yaml = Invoke-Kubectl create secret generic $name -n $namespace @literals --dry-run=client -o yaml
    $yaml | Invoke-Kubectl apply -f - | Out-Null
    Write-Host "Secreto $namespace/$name actualizado."
}

if (-not (Test-Path $ApiEnvFile)) {
    throw "No se encontró $ApiEnvFile. Cree el .env del repositorio de la API (copie .env.example) y vuelva a ejecutar."
}
$api = Read-EnvFile $ApiEnvFile
foreach ($required in 'SQL_SA_PASSWORD', 'RABBITMQ_PASSWORD', 'JWT_SIGNING_KEY') {
    if (-not $api[$required]) { throw "Falta $required en $ApiEnvFile (ejecute scripts/set-dev-secrets.ps1 en la API)." }
}
$rabbitUser = if ($api['RABBITMQ_USER']) { $api['RABBITMQ_USER'] } else { 'health' }

# Login passwords: generated on the first run and reused afterwards.
$local = Read-EnvFile $localEnvFile
$changed = $false
foreach ($key in 'SQL_APP_PASSWORD', 'SQL_MIGRATIONS_PASSWORD') {
    if (-not $local[$key]) { $local[$key] = New-Password; $changed = $true }
}
if ($changed) {
    $lines = $local.GetEnumerator() | Sort-Object Key | ForEach-Object { "$($_.Key)=$($_.Value)" }
    [System.IO.File]::WriteAllLines($localEnvFile, [string[]]$lines)
    Write-Host "Contraseñas de los logins SQL generadas en .env.dev (no versionado)."
}

# Namespaces are created by Argo CD too; creating them here lets the secrets exist first.
foreach ($namespace in $infraNamespace, $appNamespace) {
    Invoke-Kubectl create namespace $namespace --dry-run=client -o yaml | Invoke-Kubectl apply -f - | Out-Null
}

$sqlHost = "sqlserver.$infraNamespace.svc.cluster.local,1433"
$connection = "Server=$sqlHost;Database=HealthAuthorizations;TrustServerCertificate=True;Encrypt=True"

Set-Secret $infraNamespace 'sqlserver-secrets' @{
    'sa-password'         = $api['SQL_SA_PASSWORD']
    'app-password'        = $local['SQL_APP_PASSWORD']
    'migrations-password' = $local['SQL_MIGRATIONS_PASSWORD']
}
Set-Secret $infraNamespace 'rabbitmq-secrets' @{
    'username' = $rabbitUser
    'password' = $api['RABBITMQ_PASSWORD']
}
Set-Secret $appNamespace 'health-authorizations-api-secrets' @{
    'ConnectionStrings__Default'    = "$connection;User Id=health_app;Password=$($local['SQL_APP_PASSWORD'])"
    'Jwt__SigningKey'               = $api['JWT_SIGNING_KEY']
    'Messaging__RabbitMq__UserName' = $rabbitUser
    'Messaging__RabbitMq__Password' = $api['RABBITMQ_PASSWORD']
}
Set-Secret $appNamespace 'health-authorizations-migrations-secrets' @{
    'ConnectionStrings__Default' = "$connection;User Id=health_migrations;Password=$($local['SQL_MIGRATIONS_PASSWORD'])"
}
Set-Secret $appNamespace 'health-authorizations-consumer-secrets' @{
    'RabbitMq__UserName' = $rabbitUser
    'RabbitMq__Password' = $api['RABBITMQ_PASSWORD']
}

if ($local['GHCR_USER'] -and $local['GHCR_TOKEN']) {
    $yaml = Invoke-Kubectl create secret docker-registry ghcr-pull-secret -n $appNamespace `
        --docker-server=ghcr.io "--docker-username=$($local['GHCR_USER'])" "--docker-password=$($local['GHCR_TOKEN'])" `
        --dry-run=client -o yaml
    $yaml | Invoke-Kubectl apply -f - | Out-Null
    Write-Host "Secreto $appNamespace/ghcr-pull-secret actualizado."
}
else {
    Write-Host "Sin GHCR_USER/GHCR_TOKEN en .env.dev: se asume que las imágenes de GHCR son públicas."
}
