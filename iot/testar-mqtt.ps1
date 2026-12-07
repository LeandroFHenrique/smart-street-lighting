# TASK-05 e TASK-27: teste ponta a ponta pelo MQTT.
# Publica uma leitura do poste e do sensor ambiental e confere se o Orion-LD foi atualizado.
#
# Uso (na pasta do projeto):
#   powershell -ExecutionPolicy Bypass -File .\iot\testar-mqtt.ps1                 # acende o poste 001
#   powershell -ExecutionPolicy Bypass -File .\iot\testar-mqtt.ps1 -Poste 003 -Desligar

param(
    [string]$Poste = '001',
    [switch]$Desligar
)

$apikey   = 'ssl2026'
. (Join-Path $PSScriptRoot '..\seguranca\orion-auth.ps1')   # TASK-13: acesso pelo PEP Proxy com token
$orion    = "$OrionBase/entities"
$linkFile = Join-Path $env:TEMP 'link.txt'
'Link: <http://ld-context/ngsi-context.jsonld>; rel="http://www.w3.org/ns/json-ld#context"; type="application/ld+json"' |
    Set-Content -Path $linkFile -Encoding ascii

# O simulador publica a cada 15 s e sobrescreveria os valores do teste: pausa durante o teste
$simuladorAtivo = (docker ps --filter "name=fiware-simulador" --format "{{.Names}}") -eq "fiware-simulador"
if ($simuladorAtivo) {
    docker stop fiware-simulador | Out-Null
    Write-Host "(simulador pausado durante o teste)"
}

function Publicar([string]$deviceId, [string]$json) {
    $topico = "/json/$apikey/$deviceId/attrs"
    # A mensagem vai pela entrada padrao (-s) para o PowerShell nao estragar as aspas do JSON
    $json | docker exec -i mosquitto mosquitto_pub -h localhost -t $topico -s
    Write-Host "MQTT $topico <- $json"
}

if ($Desligar) {
    Publicar "sl$Poste" '{"p":"off","l":0,"w":0,"c":0,"v":220,"s":"ok"}'
    $esperado = 'off'
} else {
    Publicar "sl$Poste" '{"p":"on","l":0.8,"w":48,"c":0.22,"v":220,"s":"ok"}'
    $esperado = 'on'
}
Publicar "sl$Poste-amb" '{"t":28.4,"h":0.68,"co":0.4,"pm25":14,"pm10":22,"q":"good"}'

Start-Sleep -Seconds 3

$falhas = 0
$entPoste = (curl.exe -s -H "@$AuthFile" "$orion/urn:ngsi-ld:Streetlight:$Poste" -H "@$linkFile" -H 'NGSILD-Tenant: openiot') -join '' | ConvertFrom-Json
if ($entPoste.powerState.value -eq $esperado) {
    Write-Host ("[OK] Poste {0}: powerState={1}, consumo={2} W (observedAt {3})" -f $Poste, $entPoste.powerState.value, $entPoste.powerConsumption.value, $entPoste.powerState.observedAt) -ForegroundColor Green
} else {
    $falhas++
    Write-Host ("[FALHA] Poste {0}: powerState={1} (esperado {2})" -f $Poste, $entPoste.powerState.value, $esperado) -ForegroundColor Red
}

$entAmb = (curl.exe -s -H "@$AuthFile" "$orion/urn:ngsi-ld:AirQualityObserved:SL-$Poste" -H "@$linkFile" -H 'NGSILD-Tenant: openiot') -join '' | ConvertFrom-Json
if ($entAmb.temperature.value -eq 28.4) {
    Write-Host ("[OK] Sensor ambiental {0}: temperatura={1} C, PM2.5={2}" -f $Poste, $entAmb.temperature.value, $entAmb.pm25.value) -ForegroundColor Green
} else {
    $falhas++
    Write-Host ("[FALHA] Sensor ambiental {0}: temperatura={1} (esperado 28.4)" -f $Poste, $entAmb.temperature.value) -ForegroundColor Red
}

# Atributos fora dos modelos (expandidos para o contexto padrao) indicam mapeamento errado
foreach ($id in "urn:ngsi-ld:Streetlight:$Poste", "urn:ngsi-ld:AirQualityObserved:SL-$Poste") {
    $bruto = (curl.exe -s -H "@$AuthFile" "$orion/$id" -H 'NGSILD-Tenant: openiot') -join ''
    $fora  = [regex]::Matches($bruto, 'default-context/([^"]+)') | ForEach-Object { $_.Groups[1].Value } | Sort-Object -Unique
    if ($fora) {
        Write-Host ("[ATENCAO] {0} tem atributos fora do modelo: {1}" -f $id, ($fora -join ', ')) -ForegroundColor Yellow
    }
}

if ($simuladorAtivo) {
    docker start fiware-simulador | Out-Null
    Write-Host "(simulador retomado)"
}

Write-Host ''
if ($falhas -eq 0) {
    Write-Host 'Resultado: mensagens MQTT chegaram ao Orion-LD.' -ForegroundColor Green
} else {
    Write-Host "Resultado: $falhas verificacao(oes) com problema." -ForegroundColor Red
    exit 1
}
