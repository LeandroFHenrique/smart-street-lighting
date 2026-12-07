# TASK-05 e TASK-27: cadastra no IoT Agent JSON o grupo de servico e os 20 dispositivos
# (10 controladores de poste "slNNN" e 10 sensores ambientais "slNNN-amb").
# Pode ser executado varias vezes: recria o grupo e os dispositivos do zero.
#
# O grupo e criado com autoprovision=false (o IoT Agent nao cria dispositivos sozinhos
# quando chega uma mensagem de um id desconhecido) e explicitAttrs=true (so os atributos
# declarados em devices.json sao enviados ao Orion-LD).
#
# Tambem remove entidades "fantasma" criadas por autoprovisionamento (ids terminados em :slNNN)
# no Orion-LD e no CrateDB.
#
# Uso (na pasta do projeto):
#   powershell -ExecutionPolicy Bypass -File .\iot\provisionar-iot-agent.ps1

$iota   = 'http://localhost:4041/iot'
. (Join-Path $PSScriptRoot '..\seguranca\orion-auth.ps1')   # TASK-13: acesso pelo PEP Proxy com token
$orion  = "$OrionBase/entities"
$crate  = 'http://localhost:4200/_sql'
$hdrS   = 'fiware-service: openiot'
$hdrP   = 'fiware-servicepath: /'
$falhas = 0

$arquivo = Join-Path $PSScriptRoot 'devices.json'
$lista   = (Get-Content -Path $arquivo -Raw | ConvertFrom-Json).devices

# 1) Remove dispositivos antigos (repete, caso exista mais de um com o mesmo id)
foreach ($d in $lista) {
    for ($k = 0; $k -lt 3; $k++) {
        $c = curl.exe -s -o NUL -w '%{http_code}' -X DELETE "$iota/devices/$($d.device_id)" -H $hdrS -H $hdrP
        if ($c -ne '204') { break }
    }
}

# 2) Recria o grupo de servico
curl.exe -s -o NUL -X DELETE "$iota/services/?resource=/iot/json&apikey=ssl2026" -H $hdrS -H $hdrP | Out-Null
$saida  = @(curl.exe -s -w "`n%{http_code}" -X POST "$iota/services" `
            -H 'Content-Type: application/json' -H $hdrS -H $hdrP `
            --data-binary "@$PSScriptRoot\service-group.json")
$codigo = $saida[-1]
if ($codigo -eq '201') {
    Write-Host '[OK] Grupo de servico criado (apikey ssl2026, sem autoprovisionamento)' -ForegroundColor Green
} else {
    $falhas++
    Write-Host "[FALHA] Grupo de servico -> HTTP $codigo" -ForegroundColor Red
    if ($saida.Count -gt 1) { Write-Host ($saida[0..($saida.Count - 2)] -join "`n") }
}

# 3) Cadastra os 20 dispositivos
$saida  = @(curl.exe -s -w "`n%{http_code}" -X POST "$iota/devices" `
            -H 'Content-Type: application/json' -H $hdrS -H $hdrP `
            --data-binary "@$arquivo")
$codigo = $saida[-1]
if ($codigo -eq '201') {
    Write-Host "[OK] $($lista.Count) dispositivos cadastrados" -ForegroundColor Green
} else {
    $falhas++
    Write-Host "[FALHA] Cadastro de dispositivos -> HTTP $codigo" -ForegroundColor Red
    if ($saida.Count -gt 1) { Write-Host ($saida[0..($saida.Count - 2)] -join "`n") }
}

# 4) Remove entidades "fantasma" de autoprovisionamento (Orion-LD e CrateDB)
$fantasmas = 0
foreach ($tipo in 'Streetlight', 'AirQualityObserved') {
    foreach ($d in $lista) {
        $id = "urn:ngsi-ld:${tipo}:$($d.device_id)"
        $c = curl.exe -s -H "@$AuthFile" -o NUL -w '%{http_code}' -X DELETE "$orion/$id" -H 'NGSILD-Tenant: openiot'
        if ($c -eq '204') { $fantasmas++ }
    }
}
$arqSql = Join-Path $env:TEMP 'crate-sql.json'
foreach ($tabela in 'etstreetlight', 'etairqualityobserved') {
    $corpo = @{ stmt = "DELETE FROM mtopeniot.$tabela WHERE entity_id LIKE 'urn:ngsi-ld:%:sl%'" } | ConvertTo-Json -Compress
    [System.IO.File]::WriteAllText($arqSql, $corpo, (New-Object System.Text.UTF8Encoding $false))
    curl.exe -s -o NUL -X POST $crate -H 'Content-Type: application/json' --data-binary "@$arqSql" | Out-Null
}
Write-Host "[OK] Limpeza: $fantasmas entidade(s) de autoprovisionamento removida(s)" -ForegroundColor Green

# 5) Conferencia
$json  = (curl.exe -s "$iota/devices?limit=100" -H $hdrS -H $hdrP) -join ''
$resp  = $json | ConvertFrom-Json
$devs  = @($resp.devices)
$postes   = @($devs | Where-Object { $_.entity_type -eq 'Streetlight' }).Count
$sensores = @($devs | Where-Object { $_.entity_type -eq 'AirQualityObserved' }).Count
$semChave = @($devs | Where-Object { $_.apikey -and $_.apikey -ne 'ssl2026' }).Count
if ($devs.Count -eq 20 -and $semChave -eq 0) {
    Write-Host "[OK] IoT Agent: 20 dispositivos ($postes postes, $sensores sensores ambientais), todos com apikey" -ForegroundColor Green
} else {
    $falhas++
    Write-Host "[FALHA] IoT Agent: $($devs.Count) dispositivos (esperado 20), $semChave sem apikey" -ForegroundColor Red
}

Write-Host ''
if ($falhas -eq 0) {
    Write-Host 'Resultado: IoT Agent provisionado.' -ForegroundColor Green
} else {
    Write-Host "Resultado: $falhas verificacao(oes) com problema." -ForegroundColor Red
    exit 1
}
