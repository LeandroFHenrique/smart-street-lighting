# TASK-12: testa o controle de acesso do PEP Proxy (Wilma) na frente do Orion-LD.
# Casos:
#   1) GET sem token                -> negado (401)
#   2) GET com token do Analista    -> permitido (200)
#   3) PATCH com token do Analista  -> negado (401/403: o papel Analista so tem GET)
#   4) PATCH com token do Operador  -> permitido (204)
#
# Uso (na pasta do projeto):
#   powershell -ExecutionPolicy Bypass -File .\seguranca\testar-pep.ps1

$raiz    = Split-Path $PSScriptRoot -Parent
$env_    = @{}
foreach ($l in Get-Content (Join-Path $raiz '.env')) { if ($l -match '^\s*([A-Za-z_][A-Za-z0-9_]*)=(.*)$') { $env_[$matches[1]] = $matches[2] } }

$keyrock = 'http://localhost:3005'
$pep     = "http://localhost:$($env_['PEP_HOST_PORT'])/ngsi-ld/v1/entities"
$basic   = [Convert]::ToBase64String([Text.Encoding]::ASCII.GetBytes("$($env_['KEYROCK_APP_ID']):$($env_['KEYROCK_CLIENT_SECRET'])"))

function Token([string]$usuario) {
    $r = Invoke-RestMethod -Method POST -Uri "$keyrock/oauth2/token" -Headers @{ Authorization = "Basic $basic" } `
        -ContentType 'application/x-www-form-urlencoded' `
        -Body "grant_type=password&username=$usuario@ssl.local&password=$([uri]::EscapeDataString($env_['KEYROCK_USERS_PASS']))"
    return $r.access_token
}

$linkFile = Join-Path $env:TEMP 'link.txt'
'Link: <http://ld-context/ngsi-context.jsonld>; rel="http://www.w3.org/ns/json-ld#context"; type="application/ld+json"' |
    Set-Content -Path $linkFile -Encoding ascii
$corpo = Join-Path $env:TEMP 'pep-patch.json'
'{"name":{"type":"Property","value":"Poste 010 - Setor B"}}' | Set-Content -Path $corpo -Encoding ascii

$tAnalista = Token 'analista'
$tOperador = Token 'operador'

function Caso([string]$titulo, [string[]]$args_, [string[]]$esperados) {
    $codigo = curl.exe -s -o NUL -w '%{http_code}' @args_
    if ($esperados -contains $codigo) {
        Write-Host ("[OK] {0} -> HTTP {1}" -f $titulo, $codigo) -ForegroundColor Green
        return 0
    }
    Write-Host ("[FALHA] {0} -> HTTP {1} (esperado {2})" -f $titulo, $codigo, ($esperados -join ' ou ')) -ForegroundColor Red
    return 1
}

$comum = @('-H', "@$linkFile", '-H', 'NGSILD-Tenant: openiot')
$url   = "$pep/urn:ngsi-ld:Streetlight:010"
$patch = @('-X', 'PATCH', "$url/attrs", '-H', 'Content-Type: application/json', '--data-binary', "@$corpo") + $comum

$falhas  = 0
$falhas += Caso '1) GET sem token'               (@($url) + $comum) @('401')
$falhas += Caso '2) GET com token do Analista'   (@($url, '-H', "X-Auth-Token: $tAnalista") + $comum) @('200')
$falhas += Caso '3) PATCH com token do Analista' ($patch + @('-H', "X-Auth-Token: $tAnalista")) @('401', '403')
$falhas += Caso '4) PATCH com token do Operador' ($patch + @('-H', "X-Auth-Token: $tOperador")) @('204')

Write-Host ''
if ($falhas -eq 0) {
    Write-Host 'Resultado: PEP Proxy aplica as permissoes de cada papel.' -ForegroundColor Green
} else {
    Write-Host "Resultado: $falhas caso(s) com resultado inesperado." -ForegroundColor Red
    exit 1
}
