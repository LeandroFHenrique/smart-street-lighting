# TASK-07: envia um comando a um poste pelo IoT Agent (NGSI-LD -> MQTT /cmd -> simulador -> /cmdexe).
#
# Exemplos (na pasta do projeto):
#   powershell -ExecutionPolicy Bypass -File .\iot\comando.ps1 -Poste 003 -Comando switchOff
#   powershell -ExecutionPolicy Bypass -File .\iot\comando.ps1 -Poste 003 -Comando switchOn
#   powershell -ExecutionPolicy Bypass -File .\iot\comando.ps1 -Poste 003 -Comando setDimming -Valor 0.5
#   powershell -ExecutionPolicy Bypass -File .\iot\comando.ps1 -Poste 003 -Comando auto        # volta ao ciclo dia/noite

param(
    [Parameter(Mandatory = $true)][string]$Poste,
    [Parameter(Mandatory = $true)][ValidateSet('switchOn', 'switchOff', 'setDimming', 'auto')][string]$Comando,
    [double]$Valor = 1
)

$Poste = $Poste.PadLeft(3, '0')
$id    = "urn:ngsi-ld:Streetlight:$Poste"
$iota  = 'http://localhost:4041/ngsi-ld/v1/entities'

$linkFile = Join-Path $env:TEMP 'link.txt'
'Link: <http://ld-context/ngsi-context.jsonld>; rel="http://www.w3.org/ns/json-ld#context"; type="application/ld+json"' |
    Set-Content -Path $linkFile -Encoding ascii

$valorJson = if ($Comando -eq 'setDimming') { [string]::Format([Globalization.CultureInfo]::InvariantCulture, '{0}', $Valor) } else { '""' }
$corpo = Join-Path $env:TEMP 'comando.json'
"{`"type`":`"Property`",`"value`":$valorJson}" | Set-Content -Path $corpo -Encoding ascii

# O IoT Agent recebe o comando pela API NGSI-LD do lado "norte" (porta 4041) e publica no MQTT
$h = @('-H', 'Content-Type: application/json', '-H', "@$linkFile", '-H', 'NGSILD-Tenant: openiot',
       '-H', 'fiware-service: openiot', '-H', 'fiware-servicepath: /')
$saida  = @(curl.exe -s -w "`n%{http_code}" -X PATCH "$iota/$id/attrs/$Comando" @h --data-binary "@$corpo")
$codigo = $saida[-1]
if ($codigo -notmatch '^20') {
    Write-Host "[FALHA] IoT Agent recusou o comando: HTTP $codigo" -ForegroundColor Red
    if ($saida.Count -gt 1) { Write-Host ($saida[0..($saida.Count - 2)] -join "`n") }
    exit 1
}
Write-Host ("[OK] Comando {0}{1} enviado ao poste {2} (HTTP {3})" -f $Comando, $(if ($Comando -eq 'setDimming') { " $Valor" } else { '' }), $Poste, $codigo) -ForegroundColor Green

# Confere no Orion-LD (pelo PEP Proxy) o resultado do comando e o novo estado do poste
Start-Sleep -Seconds 3
. (Join-Path $PSScriptRoot '..\seguranca\orion-auth.ps1')
$e = ((curl.exe -s -H "@$AuthFile" -H "@$linkFile" -H 'NGSILD-Tenant: openiot' "$OrionBase/entities/${id}?options=keyValues") -join '') | ConvertFrom-Json
# Atributos criados pelo IoT Agent (fora dos Smart Data Models): o nome volta expandido, entao procura pelo final
$status = ($e.PSObject.Properties | Where-Object { $_.Name -like "*${Comando}_status" } | Select-Object -First 1).Value
$info   = ($e.PSObject.Properties | Where-Object { $_.Name -like "*${Comando}_info" } | Select-Object -First 1).Value
Write-Host ("     Resposta do poste: status={0} info={1}" -f $status, $info)
Write-Host ("     Estado atual: powerState={0}, illuminanceLevel={1}, consumo={2} W" -f $e.powerState, $e.illuminanceLevel, $e.powerConsumption)
