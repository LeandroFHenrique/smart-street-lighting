# TASK-31: teste do acendimento automatico dos postes perto de um foco de incendio.
# Faz tudo sozinho, com as esperas necessarias:
#   1) simula o dia (postes apagados)
#   2) foco "do INPE" perto do poste 008  -> espera os postes proximos acenderem
#   3) incendio nos sensores do poste 004 -> espera os postes proximos acenderem
#   4) encerra os dois                    -> espera os postes voltarem ao automatico (apagados)
# Com -Manter, para depois do passo 3 (para mostrar no mapa); depois rode de novo com -SoEncerrar.
#
# Uso (na pasta do projeto):
#   powershell -ExecutionPolicy Bypass -File .\iot\testar-acendimento.ps1
#   powershell -ExecutionPolicy Bypass -File .\iot\testar-acendimento.ps1 -Manter
#   powershell -ExecutionPolicy Bypass -File .\iot\testar-acendimento.ps1 -SoEncerrar

param([switch]$Manter, [switch]$SoEncerrar)

$raiz = Split-Path $PSScriptRoot -Parent
Set-Location $raiz
. (Join-Path $raiz 'seguranca\orion-auth.ps1')
$linkFile = Join-Path $env:TEMP 'link.txt'
'Link: <http://ld-context/ngsi-context.jsonld>; rel="http://www.w3.org/ns/json-ld#context"; type="application/ld+json"' |
    Set-Content -Path $linkFile -Encoding ascii

function Acesos {
    $json = (curl.exe -s -H "@$AuthFile" -H "@$linkFile" -H 'NGSILD-Tenant: openiot' `
        "$OrionBase/entities?type=Streetlight&attrs=powerState&options=keyValues&limit=20") -join ''
    $lista = $json | ConvertFrom-Json          # no PowerShell 5.1 a lista chega como um item so;
    $saida = @()                               # o foreach abaixo percorre os postes um a um
    foreach ($e in $lista) { if ($e.powerState -eq 'on') { $saida += $e.id.Split(':')[-1] } }
    return ,@($saida | Sort-Object)
}
function Esperar([string]$titulo, [scriptblock]$condicao, [int]$limite) {
    Write-Host "$titulo " -NoNewline
    $inicio = Get-Date
    while (((Get-Date) - $inicio).TotalSeconds -lt $limite) {
        $r = & $condicao
        if ($r) { Write-Host (" ok ({0:N0} s)" -f ((Get-Date) - $inicio).TotalSeconds) -ForegroundColor Green; return $true }
        Write-Host '.' -NoNewline
        Start-Sleep -Seconds 5
    }
    Write-Host " tempo esgotado ($limite s)" -ForegroundColor Red
    return $false
}
function Rodar([string]$script, [string[]]$a) { [void](& powershell -ExecutionPolicy Bypass -File $script @a) }

$falhas = 0
if (-not $SoEncerrar) {
    Write-Host '1) Simulando o dia (postes apagados)'
    Rodar '.\simulador\cenario.ps1' @('-Limpar', '-Hora', '12:00')
    Rodar '.\conector\simular-foco.ps1' @('-Limpar')
    if (-not (Esperar '   aguardando todos apagarem' { (Acesos).Count -eq 0 } 60)) { $falhas++ }

    Write-Host '2) Foco de calor "do INPE" perto do poste 008'
    Rodar '.\conector\simular-foco.ps1' @('-Poste', '008')
    if (Esperar '   aguardando o poste 008 acender' { (Acesos) -contains '008' } 60) {
        Write-Host ("   postes acesos: {0}" -f ((Acesos) -join ', ')) -ForegroundColor Green
    } else { $falhas++ }

    Write-Host '3) Incendio nos sensores do poste 004 (a rampa leva ~2 min)'
    Rodar '.\simulador\cenario.ps1' @('-Ativar', 'incendio', '-Poste', '004')
    if (Esperar '   aguardando o poste 004 acender' { (Acesos) -contains '004' } 240) {
        Write-Host ("   postes acesos: {0}" -f ((Acesos) -join ', ')) -ForegroundColor Green
    } else { $falhas++ }

    Write-Host ''
    Write-Host 'Log do GE:' -ForegroundColor Cyan
    docker compose logs ge-analise --since 10m | Select-String '\[incendio\]' | ForEach-Object { Write-Host "   $($_.Line -replace '^fiware-ge-analise\s+\|\s+', '')" }

    if ($Manter) {
        Write-Host ''
        Write-Host 'Cenario mantido: veja o mapa no Grafana. Para encerrar: .\iot\testar-acendimento.ps1 -SoEncerrar' -ForegroundColor Yellow
        exit $falhas
    }
}

Write-Host '4) Encerrando incendio e foco'
Rodar '.\simulador\cenario.ps1' @('-Limpar')
Rodar '.\conector\simular-foco.ps1' @('-Limpar')
if (Esperar '   aguardando os postes voltarem ao automatico (apagados)' { (Acesos).Count -eq 0 } 150) {
    docker compose logs ge-analise --since 5m | Select-String 'automatico' | ForEach-Object { Write-Host "   $($_.Line -replace '^fiware-ge-analise\s+\|\s+', '')" }
} else { $falhas++ }
Rodar '.\simulador\cenario.ps1' @('-Hora', 'auto')

Write-Host ''
if ($falhas -eq 0) {
    Write-Host 'Resultado: acendimento automatico funcionando (acende perto dos focos e devolve ao automatico).' -ForegroundColor Green
} else {
    Write-Host "Resultado: $falhas etapa(s) com problema." -ForegroundColor Red
    exit 1
}
