# TASK-13: prepara o acesso ao Orion-LD pelo PEP Proxy, com token do Keyrock.
# Os scripts do projeto carregam este arquivo com:
#     . (Join-Path $PSScriptRoot '..\seguranca\orion-auth.ps1')
# e depois usam:
#     $OrionBase  -> http://localhost:<PEP_HOST_PORT>/ngsi-ld/v1 (o Orion-LD so e acessivel pelo PEP Proxy)
#     $AuthFile   -> arquivo com o cabecalho "X-Auth-Token: <token>", para usar como  curl.exe -H "@$AuthFile"
# Por padrao o token e do usuario administrador; para outro papel:  $OrionUsuario = 'analista'  antes de carregar.

$raizAuth = Split-Path $PSScriptRoot -Parent
$envAuth  = @{}
foreach ($l in Get-Content (Join-Path $raizAuth '.env')) {
    if ($l -match '^\s*([A-Za-z_][A-Za-z0-9_]*)=(.*)$') { $envAuth[$matches[1]] = $matches[2] }
}
if (-not $OrionUsuario) { $OrionUsuario = 'administrador' }

$OrionBase = "http://localhost:$($envAuth['PEP_HOST_PORT'])/ngsi-ld/v1"
$basicAuth = [Convert]::ToBase64String([Text.Encoding]::ASCII.GetBytes("$($envAuth['KEYROCK_APP_ID']):$($envAuth['KEYROCK_CLIENT_SECRET'])"))
try {
    $respToken = Invoke-RestMethod -Method POST -Uri 'http://localhost:3005/oauth2/token' `
        -Headers @{ Authorization = "Basic $basicAuth" } -ContentType 'application/x-www-form-urlencoded' `
        -Body "grant_type=password&username=$OrionUsuario@ssl.local&password=$([uri]::EscapeDataString($envAuth['KEYROCK_USERS_PASS']))"
} catch {
    Write-Host "[FALHA] Nao foi possivel obter token do Keyrock para $OrionUsuario@ssl.local: $($_.Exception.Message)" -ForegroundColor Red
    Write-Host '        Confira se o Keyrock esta no ar e se seguranca\configurar-keyrock.ps1 ja foi executado.'
    exit 1
}
$AuthFile = Join-Path $env:TEMP 'auth-orion.txt'
"X-Auth-Token: $($respToken.access_token)" | Set-Content -Path $AuthFile -Encoding ascii
