# TASK-09: cria no Orion-LD as subscricoes que enviam o historico para o QuantumLeap.
# Cada arquivo ql-*.json desta pasta e uma subscricao (Streetlight, WeatherObserved e Alert).
# O script apaga a subscricao com o mesmo id (se existir) e cria de novo, entao pode ser
# executado varias vezes.
#
# As subscricoes ficam no tenant "openiot" (o mesmo da carga inicial e do IoT Agent).
# O QuantumLeap recebe "fiware-service: openiot" e grava no schema "mtopeniot" do CrateDB.
#
# Uso (na pasta do projeto):
#   powershell -ExecutionPolicy Bypass -File .\subscricoes\criar-subscricoes.ps1

. (Join-Path $PSScriptRoot '..\seguranca\orion-auth.ps1')   # TASK-13: acesso pelo PEP Proxy com token
$orion    = "$OrionBase"
$tenant   = 'openiot'
$linkFile = Join-Path $env:TEMP 'link.txt'
'Link: <http://ld-context/ngsi-context.jsonld>; rel="http://www.w3.org/ns/json-ld#context"; type="application/ld+json"' |
    Set-Content -Path $linkFile -Encoding ascii

$falhas = 0
foreach ($f in (Get-ChildItem -Path $PSScriptRoot -Filter 'ql-*.json' | Sort-Object Name)) {
    $id = (Get-Content -Path $f.FullName -Raw | ConvertFrom-Json).id

    curl.exe -s -H "@$AuthFile" -o NUL -X DELETE "$orion/subscriptions/$id" -H "NGSILD-Tenant: $tenant" | Out-Null

    $saida  = @(curl.exe -s -H "@$AuthFile" -w "`n%{http_code}" -X POST "$orion/subscriptions" `
                -H 'Content-Type: application/json' -H "@$linkFile" -H "NGSILD-Tenant: $tenant" `
                --data-binary "@$($f.FullName)")
    $codigo = $saida[-1]

    if ($codigo -eq '201') {
        Write-Host ("[OK] {0} criada" -f $id) -ForegroundColor Green
    } else {
        $falhas++
        Write-Host ("[FALHA] {0} -> HTTP {1}" -f $id, $codigo) -ForegroundColor Red
        if ($saida.Count -gt 1) { Write-Host ($saida[0..($saida.Count - 2)] -join "`n") }
    }
}

# Lista as subscricoes existentes no tenant
$json  = (curl.exe -s -H "@$AuthFile" "$orion/subscriptions" -H "@$linkFile" -H "NGSILD-Tenant: $tenant") -join ''
$lista = $json | ConvertFrom-Json
$lista = @($lista)
Write-Host ''
Write-Host ("Subscricoes no tenant {0}: {1}" -f $tenant, $lista.Count)
foreach ($s in $lista) { Write-Host ("  - {0}" -f $s.id) }

Write-Host ''
if ($falhas -eq 0) {
    Write-Host 'Resultado: subscricoes criadas.' -ForegroundColor Green
} else {
    Write-Host "Resultado: $falhas subscricao(oes) com problema." -ForegroundColor Red
    exit 1
}
