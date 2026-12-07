# Liga e desliga cenarios do simulador sem reiniciar o contêiner (TASK-06 e TASK-28).
# O simulador rele simulador/config/cenarios.json a cada ciclo (15 s).
#
# Exemplos (na pasta do projeto):
#   powershell -ExecutionPolicy Bypass -File .\simulador\cenario.ps1 -Listar
#   powershell -ExecutionPolicy Bypass -File .\simulador\cenario.ps1 -Hora 20:00          # simula noite
#   powershell -ExecutionPolicy Bypass -File .\simulador\cenario.ps1 -Hora auto           # volta a hora real
#   powershell -ExecutionPolicy Bypass -File .\simulador\cenario.ps1 -Ativar lampada -Poste 003
#   powershell -ExecutionPolicy Bypass -File .\simulador\cenario.ps1 -Ativar incendio -Poste 004
#   powershell -ExecutionPolicy Bypass -File .\simulador\cenario.ps1 -Desativar incendio -Poste 004
#   powershell -ExecutionPolicy Bypass -File .\simulador\cenario.ps1 -Limpar             # remove todos os cenarios
#
# Tipos: lampada, sobrecorrente, diurno, consumo, offline, incendio

param(
    [ValidateSet('lampada', 'sobrecorrente', 'diurno', 'consumo', 'offline', 'incendio')]
    [string]$Ativar,
    [ValidateSet('lampada', 'sobrecorrente', 'diurno', 'consumo', 'offline', 'incendio')]
    [string]$Desativar,
    [string]$Poste,
    [string]$Hora,
    [switch]$Limpar,
    [switch]$Listar
)

$arquivo = Join-Path $PSScriptRoot 'config\cenarios.json'
$cfg     = Get-Content -Path $arquivo -Raw | ConvertFrom-Json
$lista   = [System.Collections.ArrayList]@()
foreach ($c in @($cfg.cenarios)) { if ($c) { [void]$lista.Add([pscustomobject]@{ tipo = $c.tipo; poste = $c.poste }) } }
$horaCfg = $cfg.hora

if (($Ativar -or $Desativar) -and -not $Poste) {
    Write-Host 'Informe o poste com -Poste (ex.: -Poste 003).' -ForegroundColor Red
    exit 1
}
if ($Poste) { $Poste = $Poste.PadLeft(3, '0') }

if ($Limpar) { $lista.Clear() }
if ($Desativar) {
    $remover = @($lista | Where-Object { $_.tipo -eq $Desativar -and $_.poste -eq $Poste })
    foreach ($r in $remover) { $lista.Remove($r) }
}
if ($Ativar) {
    $existe = @($lista | Where-Object { $_.tipo -eq $Ativar -and $_.poste -eq $Poste })
    if (-not $existe) { [void]$lista.Add([pscustomobject]@{ tipo = $Ativar; poste = $Poste }) }
}
if ($Hora) {
    if ($Hora -eq 'auto') { $horaCfg = $null }
    elseif ($Hora -match '^\d{1,2}:\d{2}$') { $horaCfg = $Hora }
    else { Write-Host 'Use -Hora HH:MM (ex.: 20:00) ou -Hora auto.' -ForegroundColor Red; exit 1 }
}

if (-not $Listar -or $Ativar -or $Desativar -or $Limpar -or $Hora) {
    $novo  = [ordered]@{ hora = $horaCfg; cenarios = @($lista) }
    $json  = $novo | ConvertTo-Json -Depth 4
    if ($lista.Count -eq 0) { $json = $json -replace '"cenarios":\s*(null|\{\})', '"cenarios": []' }
    [System.IO.File]::WriteAllText($arquivo, $json, (New-Object System.Text.UTF8Encoding $false))
}

Write-Host ("Hora simulada: {0}" -f $(if ($horaCfg) { $horaCfg } else { 'real (Natal)' }))
if ($lista.Count -eq 0) {
    Write-Host 'Cenarios ativos: nenhum'
} else {
    Write-Host 'Cenarios ativos:'
    foreach ($c in $lista) { Write-Host ("  - {0} no poste {1}" -f $c.tipo, $c.poste) }
}
Write-Host 'O simulador aplica a mudanca no proximo ciclo (ate 15 s).'
