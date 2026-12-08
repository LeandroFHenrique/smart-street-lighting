# TASK-23: teste ponta a ponta do Smart Street Lighting.
# Verifica, em sequencia, cada camada da arquitetura e grava um relatorio em testes\relatorios\.
#
#   1. Infraestrutura     14 conteineres no ar (e saudaveis, quando tem verificacao de saude)
#   2. Seguranca          porta 1026 fechada; PEP Proxy aplica os papeis (4 casos)
#   3. Modelos            7 modelos do Smart Data Models aceitos pelo Orion-LD
#   4. Entidades          carga inicial completa (34 entidades e relacionamentos)
#   5. Telemetria         mensagem MQTT -> IoT Agent -> Orion-LD
#   6. Historico          postes e sensores chegando ao CrateDB nos ultimos minutos
#   7. Motor de regras    lampada queimada simulada gera Alert em ate 90 s
#   8. Dados abertos      foco de calor simulado (INPE) gera Alert em ate 30 s
#   9. GE com LLM         analise do historico devolve resumo valido
#  10. Visualizacao       Grafana no ar, com o datasource e o dashboard provisionados
#
# Uso (na pasta do projeto):
#   powershell -ExecutionPolicy Bypass -File .\testes\teste-ponta-a-ponta.ps1
#   powershell -ExecutionPolicy Bypass -File .\testes\teste-ponta-a-ponta.ps1 -SemLLM   # pula o item 9

param([switch]$SemLLM)

$raiz = Split-Path $PSScriptRoot -Parent
Set-Location $raiz
. (Join-Path $raiz 'seguranca\orion-auth.ps1')
$cfg = $envAuth
$linkFile = Join-Path $env:TEMP 'link.txt'
'Link: <http://ld-context/ngsi-context.jsonld>; rel="http://www.w3.org/ns/json-ld#context"; type="application/ld+json"' |
    Set-Content -Path $linkFile -Encoding ascii
$hOrion = @('-H', "@$AuthFile", '-H', "@$linkFile", '-H', 'NGSILD-Tenant: openiot')

$resultados = [System.Collections.ArrayList]@()
function Registrar([string]$item, [bool]$ok, [string]$detalhe, [datetime]$inicio) {
    $seg = [math]::Round(((Get-Date) - $inicio).TotalSeconds, 1)
    [void]$resultados.Add([pscustomobject]@{ Item = $item; Resultado = $(if ($ok) { 'APROVADO' } else { 'REPROVADO' }); Segundos = $seg; Detalhe = $detalhe })
    $cor = if ($ok) { 'Green' } else { 'Red' }
    Write-Host ("[{0}] {1} ({2} s) - {3}" -f $(if ($ok) { 'OK' } else { 'FALHA' }), $item, $seg, $detalhe) -ForegroundColor $cor
}
function Script-Ok([string]$caminho, [string[]]$argumentos = @()) {
    $saida = & powershell -ExecutionPolicy Bypass -File $caminho @argumentos 2>&1
    return @{ ok = ($LASTEXITCODE -eq 0); ultima = (($saida | Where-Object { $_ -match 'Resultado' }) | Select-Object -Last 1) }
}
function Sql([string]$stmt) {
    $arq = Join-Path $env:TEMP 'crate-sql.json'
    [System.IO.File]::WriteAllText($arq, (@{ stmt = $stmt } | ConvertTo-Json -Compress), (New-Object System.Text.UTF8Encoding $false))
    return ((curl.exe -s -X POST http://localhost:4200/_sql -H 'Content-Type: application/json' --data-binary "@$arq") -join '') | ConvertFrom-Json
}
function Orion-Get([string]$caminho) {
    return ((curl.exe -s @hOrion "$OrionBase$caminho") -join '') | ConvertFrom-Json
}

Write-Host '=== Teste ponta a ponta - Smart Street Lighting ===' -ForegroundColor Cyan
Write-Host ''

# 1. Infraestrutura -----------------------------------------------------------------
$t = Get-Date
$esperados = 'db-mongo', 'fiware-orion-ld', 'fiware-ld-context', 'mosquitto', 'fiware-iot-agent', 'db-crate',
             'fiware-quantumleap', 'fiware-grafana', 'fiware-simulador', 'fiware-conector', 'db-mysql',
             'fiware-keyrock', 'fiware-pep-proxy', 'fiware-ge-analise'
$status = @{}
foreach ($l in (docker ps --format '{{.Names}}|{{.Status}}')) { $p = $l -split '\|', 2; $status[$p[0]] = $p[1] }
$problemas = @($esperados | Where-Object { -not $status[$_] -or $status[$_] -match 'unhealthy|starting' })
Registrar '1. Infraestrutura' ($problemas.Count -eq 0) $(if ($problemas) { "fora do ar ou nao saudaveis: $($problemas -join ', ')" } else { "$($esperados.Count) conteineres no ar" }) $t

# 2. Seguranca ----------------------------------------------------------------------
$t = Get-Date
$porta1026 = Test-NetConnection localhost -Port 1026 -InformationLevel Quiet -WarningAction SilentlyContinue
$pep = Script-Ok '.\seguranca\testar-pep.ps1'
Registrar '2. Seguranca' ((-not $porta1026) -and $pep.ok) ("porta 1026 {0}; PEP: {1}" -f $(if ($porta1026) { 'ABERTA' } else { 'fechada' }), $pep.ultima) $t

# 3. Modelos ------------------------------------------------------------------------
$t = Get-Date
$mod = Script-Ok '.\modelagem\validar-exemplos.ps1' @('-Limpar')
Registrar '3. Modelos de dados' $mod.ok "$($mod.ultima)" $t

# 4. Entidades ----------------------------------------------------------------------
$t = Get-Date
$carga = Script-Ok '.\carga\carga-inicial.ps1'
Registrar '4. Entidades' $carga.ok "$($carga.ultima)" $t

# 5. Telemetria ---------------------------------------------------------------------
$t = Get-Date
$mqtt = Script-Ok '.\iot\testar-mqtt.ps1' @('-Poste', '010')
Registrar '5. Telemetria MQTT' $mqtt.ok "$($mqtt.ultima)" $t

# 6. Historico ----------------------------------------------------------------------
$t = Get-Date
Start-Sleep -Seconds 20   # o simulador volta a publicar depois do item 5
$h1 = Sql 'SELECT count(*) FROM mtopeniot.etstreetlight WHERE time_index > CAST(CURRENT_TIMESTAMP AS BIGINT) - 300000'
$h2 = Sql 'SELECT count(*) FROM mtopeniot.etairqualityobserved WHERE time_index > CAST(CURRENT_TIMESTAMP AS BIGINT) - 300000'
$n1 = if ($h1.rows) { $h1.rows[0][0] } else { 0 }
$n2 = if ($h2.rows) { $h2.rows[0][0] } else { 0 }
Registrar '6. Historico (CrateDB)' (($n1 -gt 0) -and ($n2 -gt 0)) "ultimos 5 min: $n1 leituras de postes, $n2 de sensores" $t

# 7. Motor de regras ----------------------------------------------------------------
$t = Get-Date
$arqCen = '.\simulador\config\cenarios.json'
$cenOriginal = Get-Content $arqCen -Raw
[void](& powershell -ExecutionPolicy Bypass -File .\simulador\cenario.ps1 -Hora 20:00 -Ativar lampada -Poste 005)
$alerta = $null
for ($i = 0; $i -lt 18 -and -not $alerta; $i++) {
    Start-Sleep -Seconds 5
    $a = Orion-Get '/entities/urn:ngsi-ld:Alert:SL005-lampFailure?options=keyValues'
    if ($a.id) {
        $fim = if ($a.validTo.'@value') { $a.validTo.'@value' } else { "$($a.validTo)" }
        if ([datetime]$fim -gt (Get-Date).ToUniversalTime()) { $alerta = $a }
    }
}
[System.IO.File]::WriteAllText((Resolve-Path $arqCen), $cenOriginal, (New-Object System.Text.UTF8Encoding $false))
Registrar '7. Motor de regras' ($null -ne $alerta) $(if ($alerta) { "Alert SL005-lampFailure aberto: $($alerta.description)" } else { 'alerta de lampada queimada nao apareceu em 90 s' }) $t

# 8. Dados abertos (INPE simulado) --------------------------------------------------
$t = Get-Date
[void](& powershell -ExecutionPolicy Bypass -File .\conector\simular-foco.ps1 -Poste 002)
$q = [uri]::EscapeDataString('dataProvider=="INPE - Programa Queimadas (simulado)"')
$foco = $null
for ($i = 0; $i -lt 10 -and -not $foco; $i++) {
    Start-Sleep -Seconds 3
    $lista = @(Orion-Get "/entities?type=Alert&q=$q&options=keyValues&limit=10")
    $foco = $lista | Where-Object { $_.alertSource -eq 'urn:ngsi-ld:Streetlight:002' } | Select-Object -First 1
}
[void](& powershell -ExecutionPolicy Bypass -File .\conector\simular-foco.ps1 -Limpar)
Registrar '8. Dados abertos (INPE)' ($null -ne $foco) $(if ($foco) { "Alert do foco ligado ao poste 002 ($($foco.severity))" } else { 'alerta do foco simulado nao apareceu em 30 s' }) $t

# 9. GE com LLM ---------------------------------------------------------------------
$t = Get-Date
if ($SemLLM) {
    Registrar '9. GE com LLM' $true 'pulado (-SemLLM)' $t
} else {
    try {
        $resp = Invoke-WebRequest -Method POST -Uri "http://localhost:$($cfg['GE_HOST_PORT'])/analyze" -UseBasicParsing -TimeoutSec 180 `
            -ContentType 'application/json' -Body '{"periodo_horas": 1, "publicar_alertas": false}'
        $r = [Text.Encoding]::UTF8.GetString($resp.RawContentStream.ToArray()) | ConvertFrom-Json
        Registrar '9. GE com LLM' ([bool]$r.resumo) ("{0} respondeu em {1} s com {2} anomalia(s)" -f $r.modelo, $r.segundos, @($r.anomalias).Count) $t
    } catch {
        Registrar '9. GE com LLM' $false "erro: $($_.Exception.Message)" $t
    }
}

# 10. Visualizacao ------------------------------------------------------------------
$t = Get-Date
$par = "$($cfg['GRAFANA_ADMIN_USER']):$($cfg['GRAFANA_ADMIN_PASSWORD'])"
$b64 = [Convert]::ToBase64String([Text.Encoding]::ASCII.GetBytes($par))
try {
    $dsOk = (Invoke-RestMethod -Uri 'http://localhost:3000/api/datasources/uid/cratedb/health' -Headers @{ Authorization = "Basic $b64" }).status -eq 'OK'
} catch { $dsOk = $false }
try {
    $dash = Invoke-RestMethod -Uri 'http://localhost:3000/api/dashboards/uid/iluminacao-ufrn' -Headers @{ Authorization = "Basic $b64" }
    $paineis = @($dash.dashboard.panels).Count
} catch { $paineis = 0 }
Registrar '10. Visualizacao (Grafana)' ($dsOk -and $paineis -gt 0) ("datasource CrateDB {0}; dashboard com {1} paineis" -f $(if ($dsOk) { 'OK' } else { 'com falha' }), $paineis) $t

# Relatorio -------------------------------------------------------------------------
$aprovados = @($resultados | Where-Object { $_.Resultado -eq 'APROVADO' }).Count
Write-Host ''
Write-Host ("Resultado: {0} de {1} itens aprovados." -f $aprovados, $resultados.Count) -ForegroundColor $(if ($aprovados -eq $resultados.Count) { 'Green' } else { 'Red' })

$pasta = Join-Path $PSScriptRoot 'relatorios'
New-Item -ItemType Directory -Force -Path $pasta | Out-Null
$arq = Join-Path $pasta ("teste-ponta-a-ponta-{0}.txt" -f (Get-Date -Format 'yyyyMMdd-HHmm'))
$texto = @("Teste ponta a ponta - Smart Street Lighting", "Executado em $(Get-Date -Format 'dd/MM/yyyy HH:mm:ss')", "")
$texto += ($resultados | Format-Table -AutoSize -Wrap | Out-String -Width 220)
$texto += "Resultado: $aprovados de $($resultados.Count) itens aprovados."
[System.IO.File]::WriteAllLines($arq, $texto, (New-Object System.Text.UTF8Encoding $false))
Write-Host "Relatorio salvo em $arq"
if ($aprovados -ne $resultados.Count) { exit 1 }
