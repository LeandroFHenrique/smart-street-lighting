# Carga inicial (TASK-04 e TASK-27): 10 Streetlight, 10 Device, 10 AirQualityObserved,
# 2 StreetlightGroup e 2 StreetlightControlCabinet.
# Usa "upsert" em lote: se a entidade nao existe, cria; se existe, atualiza.
# Por isso o script pode ser executado varias vezes sem duplicar dados.
#
# Tenant: as entidades ficam no tenant "openiot", o mesmo que o IoT Agent usa
# (IOTA_FALLBACK_TENANT=openiot). Assim, o simulador atualiza estas mesmas entidades.
#
# Uso (na pasta do projeto):
#   powershell -ExecutionPolicy Bypass -File .\carga\carga-inicial.ps1

. (Join-Path $PSScriptRoot '..\seguranca\orion-auth.ps1')   # TASK-13: acesso pelo PEP Proxy com token
$orion    = "$OrionBase"
$tenant   = 'openiot'
$linkFile = Join-Path $env:TEMP 'link.txt'
'Link: <http://ld-context/ngsi-context.jsonld>; rel="http://www.w3.org/ns/json-ld#context"; type="application/ld+json"' |
    Set-Content -Path $linkFile -Encoding ascii

$dados = Join-Path $PSScriptRoot 'entidades-iniciais.json'

# 1) Upsert em lote
$saida  = @(curl.exe -s -H "@$AuthFile" -w "`n%{http_code}" -X POST "$orion/entityOperations/upsert" `
            -H 'Content-Type: application/json' -H "@$linkFile" -H "NGSILD-Tenant: $tenant" `
            --data-binary "@$dados")
$codigo = $saida[-1]

switch ($codigo) {
    '201'   { Write-Host '[OK] Upsert: entidades criadas (HTTP 201)' -ForegroundColor Green }
    '204'   { Write-Host '[OK] Upsert: entidades ja existiam e foram atualizadas (HTTP 204)' -ForegroundColor Green }
    '207'   {
        # Lote misto (algumas criadas, outras atualizadas): so e falha se houver erros
        $resp = ($saida[0..($saida.Count - 2)] -join '') | ConvertFrom-Json
        if (@($resp.errors).Count -eq 0) {
            Write-Host ("[OK] Upsert: {0} entidades criadas ou atualizadas (HTTP 207, sem erros)" -f @($resp.success).Count) -ForegroundColor Green
        } else {
            Write-Host '[FALHA] Upsert com erros (HTTP 207):' -ForegroundColor Red
            Write-Host ($resp.errors | ConvertTo-Json -Depth 5)
            exit 1
        }
    }
    default {
        Write-Host "[FALHA] Upsert -> HTTP $codigo" -ForegroundColor Red
        if ($saida.Count -gt 1) { Write-Host ($saida[0..($saida.Count - 2)] -join "`n") }
        exit 1
    }
}

# 2) Conferencia por tipo
function Contar([string]$consulta) {
    $json = (curl.exe -s -H "@$AuthFile" "$orion/entities?$consulta&limit=100" -H "@$linkFile" -H "NGSILD-Tenant: $tenant") -join ''
    $lista = $json | ConvertFrom-Json
    return @($lista).Count
}

$esperado = [ordered]@{
    'Streetlight'               = 10
    'Device'                    = 10
    'StreetlightGroup'          = 2
    'StreetlightControlCabinet' = 2
    'AirQualityObserved'        = 10
}
$falhas = 0
foreach ($tipo in $esperado.Keys) {
    $n = Contar "type=$tipo"
    if ($n -eq $esperado[$tipo]) {
        Write-Host ("[OK] {0}: {1}" -f $tipo, $n) -ForegroundColor Green
    } else {
        $falhas++
        Write-Host ("[FALHA] {0}: {1} (esperado {2})" -f $tipo, $n, $esperado[$tipo]) -ForegroundColor Red
    }
}

# 3) Conferencia dos relacionamentos (5 postes por grupo)
foreach ($g in 'G01', 'G02') {
    $q = 'refStreetlightGroup%3D%3D%22urn:ngsi-ld:StreetlightGroup:' + $g + '%22'
    $n = Contar "type=Streetlight&q=$q"
    if ($n -eq 5) {
        Write-Host ("[OK] Postes no grupo {0}: {1}" -f $g, $n) -ForegroundColor Green
    } else {
        $falhas++
        Write-Host ("[FALHA] Postes no grupo {0}: {1} (esperado 5)" -f $g, $n) -ForegroundColor Red
    }
}

Write-Host ''
if ($falhas -eq 0) {
    Write-Host 'Resultado: carga inicial completa e relacionamentos conferidos.' -ForegroundColor Green
} else {
    Write-Host "Resultado: $falhas verificacao(oes) com problema." -ForegroundColor Red
    exit 1
}
