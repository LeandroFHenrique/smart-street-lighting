# TASK-15 e 16: pede ao GE uma analise do historico com a LLM e mostra o resultado.
#
# Uso (na pasta do projeto):
#   powershell -ExecutionPolicy Bypass -File .\ge-analise\analisar.ps1                  # ultimas 6 horas
#   powershell -ExecutionPolicy Bypass -File .\ge-analise\analisar.ps1 -Horas 1
#   powershell -ExecutionPolicy Bypass -File .\ge-analise\analisar.ps1 -Poste 007 -SemAlertas

param([int]$Horas = 6, [string]$Poste, [switch]$SemAlertas)

[Console]::OutputEncoding = [Text.Encoding]::UTF8

$raiz = Split-Path $PSScriptRoot -Parent
$porta = '8080'
foreach ($l in Get-Content (Join-Path $raiz '.env')) { if ($l -match '^GE_HOST_PORT=(.+)$') { $porta = $matches[1].Trim() } }

$pedido = @{ periodo_horas = $Horas; publicar_alertas = (-not $SemAlertas) }
if ($Poste) { $pedido.poste = $Poste.PadLeft(3, '0') }

Write-Host "Analisando as ultimas $Horas h com a LLM (pode levar alguns segundos)..."
try {
    $resp = Invoke-WebRequest -Method POST -Uri "http://localhost:$porta/analyze" -ContentType 'application/json' `
        -Body ($pedido | ConvertTo-Json) -TimeoutSec 180 -UseBasicParsing
    # Decodifica como UTF-8 (o PowerShell 5.1 usaria ISO-8859-1 e estragaria os acentos)
    $r = [Text.Encoding]::UTF8.GetString($resp.RawContentStream.ToArray()) | ConvertFrom-Json
} catch {
    Write-Host "[FALHA] $($_.Exception.Message)" -ForegroundColor Red
    if ($_.ErrorDetails.Message) { Write-Host $_.ErrorDetails.Message }
    exit 1
}

Write-Host ''
Write-Host ("Modelo {0} | periodo {1} h | {2} s" -f $r.modelo, $r.periodo_horas, $r.segundos) -ForegroundColor Cyan
Write-Host ''
Write-Host 'RESUMO' -ForegroundColor Cyan
Write-Host $r.resumo
Write-Host ''
Write-Host ("ANOMALIAS ({0})" -f @($r.anomalias).Count) -ForegroundColor Cyan
foreach ($a in $r.anomalias) {
    Write-Host ("- Poste {0} | {1} | {2}" -f $a.poste, $a.tipo, $a.severidade) -ForegroundColor Yellow
    Write-Host "  $($a.descricao)"
    Write-Host "  Recomendacao: $($a.recomendacao)"
}
if (@($r.recomendacoes_gerais).Count) {
    Write-Host ''
    Write-Host 'RECOMENDACOES GERAIS' -ForegroundColor Cyan
    $r.recomendacoes_gerais | ForEach-Object { Write-Host "- $_" }
}
Write-Host ''
Write-Host ("Alertas publicados no Orion-LD: {0}" -f @($r.alertas_publicados).Count)
if ($r.anomalias_descartadas) { Write-Host "Anomalias descartadas na validacao: $($r.anomalias_descartadas)" }
