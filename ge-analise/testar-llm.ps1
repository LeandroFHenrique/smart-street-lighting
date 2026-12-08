# TASK-14: testa o acesso a LLM configurada no .env (padrao: Gemini, pelo endpoint compativel com OpenAI).
#  1) lista os modelos "flash" disponiveis para a sua chave
#  2) envia um pedido curto ao modelo LLM_MODEL e confere se a resposta vem em JSON
#
# Uso (na pasta do projeto):
#   powershell -ExecutionPolicy Bypass -File .\ge-analise\testar-llm.ps1

$raiz = Split-Path $PSScriptRoot -Parent
$cfg  = @{}
foreach ($l in Get-Content (Join-Path $raiz '.env')) { if ($l -match '^\s*([A-Za-z_][A-Za-z0-9_]*)=(.*)$') { $cfg[$matches[1]] = $matches[2].Trim() } }

if (-not $cfg['LLM_API_KEY']) {
    Write-Host '[FALHA] LLM_API_KEY esta vazia no .env. Crie a chave no Google AI Studio e cole no .env.' -ForegroundColor Red
    exit 1
}
$base    = $cfg['LLM_BASE_URL'].TrimEnd('/')
$headers = @{ Authorization = "Bearer $($cfg['LLM_API_KEY'])" }

# 1) Modelos disponiveis
try {
    $modelos = (Invoke-RestMethod -Uri "$base/models" -Headers $headers).data |
        ForEach-Object { $_.id -replace '^models/', '' } |
        Where-Object { $_ -match 'flash' -and $_ -notmatch 'image|tts|audio|live|embedding' } | Sort-Object
    Write-Host '[OK] Chave aceita. Modelos Flash disponiveis:' -ForegroundColor Green
    $modelos | ForEach-Object { Write-Host "     $_" }
} catch {
    Write-Host "[FALHA] A chave nao foi aceita ao listar modelos: $($_.Exception.Message)" -ForegroundColor Red
    exit 1
}

# 2) Pedido de teste: o modelo do .env e, para comparar, alguns Flash estaveis (limite de 45 s cada)
$candidatos = @($cfg['LLM_MODEL']) + @('gemini-3.5-flash', 'gemini-3.5-flash-lite', 'gemini-2.5-flash') |
    Where-Object { $modelos -contains $_ } | Select-Object -Unique
$funcionaram = @()
foreach ($m in $candidatos) {
    $corpo = @{
        model           = $m
        temperature     = 0
        response_format = @{ type = 'json_object' }
        messages        = @(
            @{ role = 'system'; content = 'Responda somente com JSON valido.' },
            @{ role = 'user'; content = 'Devolva {"ok": true, "mensagem": "<uma frase curta em portugues sobre iluminacao publica>"}' }
        )
    } | ConvertTo-Json -Depth 5
    Write-Host "Testando $m ..." -NoNewline
    $inicio = Get-Date
    try {
        $r = Invoke-RestMethod -Method POST -Uri "$base/chat/completions" -Headers $headers -TimeoutSec 45 `
            -ContentType 'application/json; charset=utf-8' -Body ([Text.Encoding]::UTF8.GetBytes($corpo))
        $seg = [math]::Round(((Get-Date) - $inicio).TotalSeconds, 1)
        $texto = $r.choices[0].message.content
        [void]($texto | ConvertFrom-Json)
        Write-Host (" [OK] {0} s, JSON valido: {1}" -f $seg, $texto.Trim()) -ForegroundColor Green
        $funcionaram += [pscustomobject]@{ modelo = $m; segundos = $seg }
    } catch {
        $seg = [math]::Round(((Get-Date) - $inicio).TotalSeconds, 1)
        $det = if ($_.ErrorDetails.Message) { $_.ErrorDetails.Message } else { $_.Exception.Message }
        Write-Host (" [FALHA] apos {0} s: {1}" -f $seg, ($det -replace '\s+', ' ').Substring(0, [math]::Min(200, ($det -replace '\s+', ' ').Length))) -ForegroundColor Red
    }
}

Write-Host ''
if ($funcionaram.Count -eq 0) {
    Write-Host 'Resultado: nenhum modelo respondeu. Confira a chave e a internet.' -ForegroundColor Red
    exit 1
}
$melhor = $funcionaram | Sort-Object segundos | Select-Object -First 1
if ($funcionaram.modelo -contains $cfg['LLM_MODEL']) {
    Write-Host ("Resultado: LLM pronta para o GE de analise ({0})." -f $cfg['LLM_MODEL']) -ForegroundColor Green
} else {
    Write-Host ("Resultado: o modelo do .env ({0}) nao respondeu. Troque LLM_MODEL no .env para {1}." -f $cfg['LLM_MODEL'], $melhor.modelo) -ForegroundColor Yellow
}
