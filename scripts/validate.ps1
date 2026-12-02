# Validates the repository without a cluster:
#   1. kubectl kustomize renders every overlay (syntax, patches, generators).
#   2. kubeconform checks the result against the Kubernetes schemas and the CRDs
#      (Argo CD, External Secrets) from the datree catalog.
#   3. Trivy looks for insecure configuration (root, capabilities, missing limits...).
# kubeconform and Trivy run in Docker, so only kubectl and Docker are needed.
#
# Usage: ./scripts/validate.ps1 [-KubernetesVersion 1.33.0]

param(
    [string]$KubernetesVersion = '1.33.0'
)

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$output = Join-Path $root 'rendered'
$targets = [ordered]@{
    'dev'       = 'apps/health-authorizations/overlays/dev'
    'prod'      = 'apps/health-authorizations/overlays/prod'
    'infra-dev' = 'infrastructure/dev'
}

if (Test-Path $output) { Remove-Item -Recurse -Force $output }
New-Item -ItemType Directory $output | Out-Null

foreach ($target in $targets.GetEnumerator()) {
    $file = Join-Path $output "$($target.Key).yaml"
    $yaml = & kubectl kustomize (Join-Path $root $target.Value)
    if ($LASTEXITCODE -ne 0) { throw "kubectl kustomize falló en $($target.Value)." }
    [System.IO.File]::WriteAllLines($file, [string[]]$yaml)
    Write-Host "Renderizado $($target.Value) -> rendered/$($target.Key).yaml"
}
Copy-Item -Recurse (Join-Path $root 'argocd') (Join-Path $output 'argocd')

# Docker writes progress to stderr; Windows PowerShell would treat it as an error.
$ErrorActionPreference = 'Continue'

Write-Host "`nkubeconform (Kubernetes $KubernetesVersion):"
docker run --rm -v "${output}:/manifests:ro" ghcr.io/yannh/kubeconform:v0.7.0 `
    -strict -summary -kubernetes-version $KubernetesVersion `
    -schema-location default `
    -schema-location 'https://raw.githubusercontent.com/datreeio/CRDs-catalog/main/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json' `
    /manifests
if ($LASTEXITCODE -ne 0) { throw 'kubeconform encontró manifiestos inválidos.' }

Write-Host "`nTrivy (configuración insegura, severidad HIGH y CRITICAL):"
docker run --rm -v "${output}:/manifests:ro" -v "${root}/.trivyignore.yaml:/.trivyignore.yaml:ro" aquasec/trivy:0.76.2 `
    config --exit-code 1 --severity HIGH,CRITICAL --ignorefile /.trivyignore.yaml /manifests
if ($LASTEXITCODE -ne 0) { throw 'Trivy encontró problemas de configuración.' }

Write-Host "`nValidación completa."
