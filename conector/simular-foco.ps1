# Cria ou remove focos de calor SIMULADOS para a demonstracao (TASK-29).
# O conector le conector/config/focos-simulados.json e publica cada foco como Alert,
# do mesmo jeito que faz com os focos reais do INPE.
#
# Exemplos (na pasta do projeto):
#   powershell -ExecutionPolicy Bypass -File .\conector\simular-foco.ps1 -Poste 004      # foco a ~80 m do poste 004
#   powershell -ExecutionPolicy Bypass -File .\conector\simular-foco.ps1 -Lat -5.8435 -Lon -35.1990
#   powershell -ExecutionPolicy Bypass -File .\conector\simular-foco.ps1 -Listar
#   powershell -ExecutionPolicy Bypass -File .\conector\simular-foco.ps1 -Limpar

param(
    [string]$Poste,
    [double]$Lat,
    [double]$Lon,
    [switch]$Limpar,
    [switch]$Listar
)

$arquivo = Join-Path $PSScriptRoot 'config\focos-simulados.json'
$focos   = [System.Collections.ArrayList]@()
$atual   = Get-Content -Path $arquivo -Raw | ConvertFrom-Json
foreach ($f in @($atual.focos)) { if ($f) { [void]$focos.Add($f) } }

if ($Limpar) {
    $focos.Clear()
    # Remove do Orion-LD os alertas de focos simulados ja publicados
    . (Join-Path $PSScriptRoot '..\seguranca\orion-auth.ps1')   # TASK-13: acesso pelo PEP Proxy com token
    $linkFile = Join-Path $env:TEMP 'link.txt'
    'Link: <http://ld-context/ngsi-context.jsonld>; rel="http://www.w3.org/ns/json-ld#context"; type="application/ld+json"' |
        Set-Content -Path $linkFile -Encoding ascii
    $q    = 'dataProvider%3D%3D%22INPE%20-%20Programa%20Queimadas%20(simulado)%22'
    $json = (curl.exe -s -H "@$AuthFile" "$OrionBase/entities?type=Alert&q=$q&attrs=dataProvider&limit=100" -H "@$linkFile" -H 'NGSILD-Tenant: openiot') -join ''
    $removidos = 0
    $alertas = $json | ConvertFrom-Json      # variavel antes do foreach: no PS 5.1 a lista chega como um item so
    # Antes de apagar, encerra o alerta (validTo = agora): o QuantumLeap grava o encerramento
    # no historico e o painel do Grafana deixa de mostra-lo como ativo.
    $agoraUtc = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
    $corpo    = Join-Path $env:TEMP 'encerrar-foco.json'
    ('{"validTo":{"type":"Property","value":{"@type":"DateTime","@value":"' + $agoraUtc + '"}}}') |
        Set-Content -Path $corpo -Encoding ascii
    foreach ($a in $alertas) {
        if ($a.id) {
            curl.exe -s -H "@$AuthFile" -o NUL -X PATCH "$OrionBase/entities/$($a.id)/attrs" -H 'Content-Type: application/json' `
                -H "@$linkFile" -H 'NGSILD-Tenant: openiot' --data-binary "@$corpo" | Out-Null
        }
    }
    if ($alertas) { Start-Sleep -Seconds 2 }   # da tempo de a notificacao chegar ao QuantumLeap
    foreach ($a in $alertas) {
        if ($a.id) {
            curl.exe -s -H "@$AuthFile" -o NUL -X DELETE "$OrionBase/entities/$($a.id)" -H 'NGSILD-Tenant: openiot' | Out-Null
            $removidos++
        }
    }
    Write-Host "Alertas de focos simulados removidos do Orion-LD: $removidos"
}

if ($Poste) {
    $Poste = $Poste.PadLeft(3, '0')
    $carga = Get-Content -Path (Join-Path $PSScriptRoot '..\carga\entidades-iniciais.json') -Raw | ConvertFrom-Json
    $sl    = $carga | Where-Object { $_.id -eq "urn:ngsi-ld:Streetlight:$Poste" }
    if (-not $sl) { Write-Host "Poste $Poste nao encontrado na carga inicial." -ForegroundColor Red; exit 1 }
    $Lon = [double]$sl.location.value.coordinates[0]
    $Lat = [double]$sl.location.value.coordinates[1] - 0.0007   # ~80 m ao sul do poste
}

if ($PSBoundParameters.ContainsKey('Lat') -or $Poste) {
    $agora = (Get-Date).ToUniversalTime().ToString('yyyy-MM-dd HH:mm:ss')
    [void]$focos.Add([pscustomobject]@{ lat = [math]::Round($Lat, 5); lon = [math]::Round($Lon, 5); data = $agora })
}

if (-not $Listar -or $Limpar -or $Poste -or $PSBoundParameters.ContainsKey('Lat')) {
    $json = ([ordered]@{ focos = @($focos) } | ConvertTo-Json -Depth 4)
    if ($focos.Count -eq 0) { $json = $json -replace '"focos":\s*(null|\{\})', '"focos": []' }
    [System.IO.File]::WriteAllText($arquivo, $json, (New-Object System.Text.UTF8Encoding $false))
}

if ($focos.Count -eq 0) {
    Write-Host 'Focos simulados: nenhum'
} else {
    Write-Host 'Focos simulados:'
    foreach ($f in $focos) { Write-Host ("  - lat {0}, lon {1} ({2} UTC)" -f $f.lat, $f.lon, $f.data) }
}
Write-Host 'O conector processa a mudanca em ate 5 s.'
