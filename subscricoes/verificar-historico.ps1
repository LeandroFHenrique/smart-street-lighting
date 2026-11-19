# TASK-09: confere se o historico dos postes chegou ao CrateDB (via QuantumLeap).
#
# Uso (na pasta do projeto):
#   powershell -ExecutionPolicy Bypass -File .\subscricoes\verificar-historico.ps1

$crate  = 'http://localhost:4200/_sql'
$falhas = 0

function Sql([string]$stmt) {
    $arq = Join-Path $env:TEMP 'crate-sql.json'
    $corpo = @{ stmt = $stmt } | ConvertTo-Json -Compress
    [System.IO.File]::WriteAllText($arq, $corpo, (New-Object System.Text.UTF8Encoding $false))
    $json = (curl.exe -s -X POST $crate -H 'Content-Type: application/json' --data-binary "@$arq") -join ''
    return ($json | ConvertFrom-Json)
}

# 1) Os 10 postes tem historico?
$r = Sql 'SELECT count(DISTINCT entity_id), count(*) FROM mtopeniot.etstreetlight'
if ($r.rows) {
    $postes = $r.rows[0][0]
    $total  = $r.rows[0][1]
    if ($postes -eq 10) {
        Write-Host "[OK] CrateDB: 10 postes com historico ($total registros em mtopeniot.etstreetlight)" -ForegroundColor Green
    } else {
        $falhas++
        Write-Host "[FALHA] CrateDB: $postes postes com historico (esperado 10)" -ForegroundColor Red
    }
} else {
    $falhas++
    Write-Host "[FALHA] CrateDB: tabela mtopeniot.etstreetlight nao encontrada" -ForegroundColor Red
    Write-Host ($r | ConvertTo-Json -Depth 5)
}

# 2) A posicao de cada poste pode ser lida? (e o que o mapa do Grafana vai usar)
$r = Sql 'SELECT count(*) FROM mtopeniot.etstreetlight WHERE location_centroid IS NOT NULL'
if ($r.rows -and $r.rows[0][0] -gt 0) {
    Write-Host ("[OK] Posicao disponivel em location_centroid ({0} registros)" -f $r.rows[0][0]) -ForegroundColor Green
} else {
    $falhas++
    Write-Host '[FALHA] Posicao dos postes (location_centroid) nao encontrada' -ForegroundColor Red
    Write-Host ($r | ConvertTo-Json -Depth 5)
}

# 3) Amostra dos ultimos registros
$r = Sql 'SELECT entity_id, latitude(location_centroid), longitude(location_centroid), powerstate, time_index FROM mtopeniot.etstreetlight ORDER BY time_index DESC LIMIT 3'
if ($r.rows) {
    Write-Host ''
    Write-Host 'Amostra (poste | lat | lon | powerState | time_index):'
    foreach ($linha in $r.rows) { Write-Host ('  ' + ($linha -join ' | ')) }
}

Write-Host ''
if ($falhas -eq 0) {
    Write-Host 'Resultado: historico chegando ao CrateDB.' -ForegroundColor Green
} else {
    Write-Host "Resultado: $falhas verificacao(oes) com problema." -ForegroundColor Red
    exit 1
}