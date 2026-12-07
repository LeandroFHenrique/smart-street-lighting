# TASK-11: configura o Keyrock pela API (pode ser executado varias vezes).
#  - aplicacao "Smart Street Lighting" (cliente OAuth2)
#  - papeis: Administrador, Operador e Analista
#  - permissoes por verbo HTTP sobre a API NGSI-LD (/ngsi-ld/...)
#        Administrador: GET, POST, PATCH, PUT, DELETE
#        Operador:      GET, POST, PATCH
#        Analista:      GET
#  - usuarios de teste: administrador@ssl.local, operador@ssl.local, analista@ssl.local
#  - credenciais do PEP Proxy (Wilma)
# Grava no .env: KEYROCK_APP_ID, KEYROCK_CLIENT_SECRET, PEP_PROXY_USERNAME e PEP_PROXY_PASSWORD.
#
# Uso (na pasta do projeto):
#   powershell -ExecutionPolicy Bypass -File .\seguranca\configurar-keyrock.ps1

$ErrorActionPreference = 'Stop'
$raiz    = Split-Path $PSScriptRoot -Parent
$arqEnv  = Join-Path $raiz '.env'
$keyrock = 'http://localhost:3005'

# ---------------------------------------------------------------- .env
function Ler-Env {
    $h = @{}
    foreach ($l in Get-Content $arqEnv) {
        if ($l -match '^\s*([A-Za-z_][A-Za-z0-9_]*)=(.*)$') { $h[$matches[1]] = $matches[2] }
    }
    return $h
}
function Gravar-Env([hashtable]$valores) {
    $linhas = [System.Collections.Generic.List[string]](Get-Content $arqEnv)
    foreach ($k in $valores.Keys) {
        $i = $linhas.FindIndex({ param($l) $l -match "^$k=" })
        if ($i -ge 0) { $linhas[$i] = "$k=$($valores[$k])" } else { $linhas.Add("$k=$($valores[$k])") }
    }
    [System.IO.File]::WriteAllLines($arqEnv, $linhas, (New-Object System.Text.UTF8Encoding $false))
}

$env_ = Ler-Env
$senhaUsuarios = $env_['KEYROCK_USERS_PASS']

# ---------------------------------------------------------------- API
function Api([string]$metodo, [string]$caminho, $corpo = $null) {
    $p = @{ Method = $metodo; Uri = "$keyrock$caminho"; Headers = @{ 'X-Auth-token' = $script:token }; UseBasicParsing = $true }
    if ($corpo -ne $null) { $p.Body = ($corpo | ConvertTo-Json -Depth 6 -Compress); $p.ContentType = 'application/json' }
    elseif ($metodo -ne 'GET') { $p.Body = '{}'; $p.ContentType = 'application/json' }  # o Keyrock exige Content-Type mesmo sem corpo
    $r = Invoke-WebRequest @p
    if ($r.Content) { return ($r.Content | ConvertFrom-Json) }
}
function Api-Tolerante([string]$metodo, [string]$caminho, $corpo = $null) {
    try { return Api $metodo $caminho $corpo } catch { return $null }
}

# 1) Login do admin
$login = Invoke-WebRequest -Method POST -Uri "$keyrock/v1/auth/tokens" -UseBasicParsing -ContentType 'application/json' `
    -Body (@{ name = $env_['KEYROCK_ADMIN_EMAIL']; password = $env_['KEYROCK_ADMIN_PASS'] } | ConvertTo-Json)
$script:token = $login.Headers['X-Subject-Token']
Write-Host '[OK] Login do admin no Keyrock' -ForegroundColor Green

# 2) Aplicacao
$nomeApp = 'Smart Street Lighting'
$app = @((Api GET '/v1/applications').applications) | Where-Object { $_.name -eq $nomeApp } | Select-Object -First 1
if (-not $app) {
    $app = (Api POST '/v1/applications' @{ application = @{
        name         = $nomeApp
        description  = 'Iluminacao publica inteligente - campus UFRN (FIWARE)'
        url          = 'http://localhost:3000'
        redirect_uri = 'http://localhost:3000/login/generic_oauth'
        grant_type   = @('authorization_code', 'password', 'refresh_token', 'client_credentials')
    } }).application
    Write-Host "[OK] Aplicacao criada: $($app.id)" -ForegroundColor Green
} else {
    Write-Host "[OK] Aplicacao ja existia: $($app.id)" -ForegroundColor Green
}
$appId  = $app.id
$secret = (Api GET "/v1/applications/$appId").application.secret

# 3) Permissoes (uma por verbo HTTP, sobre /ngsi-ld/...)
$verbos = 'GET', 'POST', 'PATCH', 'PUT', 'DELETE'
$perms  = @{}
$existentes = @((Api GET "/v1/applications/$appId/permissions").permissions)
foreach ($v in $verbos) {
    $nome = "NGSI-LD $v"
    $p = $existentes | Where-Object { $_.name -eq $nome } | Select-Object -First 1
    if (-not $p) {
        $p = (Api POST "/v1/applications/$appId/permissions" @{ permission = @{
            name = $nome; action = $v; resource = '^/ngsi-ld/'; is_regex = $true } }).permission
    }
    $perms[$v] = $p.id
}
Write-Host "[OK] Permissoes: $($verbos -join ', ') sobre /ngsi-ld/" -ForegroundColor Green

# 4) Papeis e suas permissoes
$papeis = [ordered]@{
    'Administrador' = @('GET', 'POST', 'PATCH', 'PUT', 'DELETE')
    'Operador'      = @('GET', 'POST', 'PATCH')
    'Analista'      = @('GET')
}
$idsPapeis = @{}
$rolesExist = @((Api GET "/v1/applications/$appId/roles").roles)
foreach ($nome in $papeis.Keys) {
    $r = $rolesExist | Where-Object { $_.name -eq $nome } | Select-Object -First 1
    if (-not $r) { $r = (Api POST "/v1/applications/$appId/roles" @{ role = @{ name = $nome } }).role }
    $idsPapeis[$nome] = $r.id
    foreach ($v in $papeis[$nome]) {
        [void](Api-Tolerante PUT "/v1/applications/$appId/roles/$($r.id)/permissions/$($perms[$v])")
    }
    Write-Host ("[OK] Papel {0}: {1}" -f $nome, ($papeis[$nome] -join ', ')) -ForegroundColor Green
}

# 5) Usuarios de teste e atribuicao de papeis
$usuarios = [ordered]@{
    'administrador' = 'Administrador'
    'operador'      = 'Operador'
    'analista'      = 'Analista'
}
$todos = @((Api GET '/v1/users').users)
foreach ($u in $usuarios.Keys) {
    $email = "$u@ssl.local"
    $user = $todos | Where-Object { $_.email -eq $email } | Select-Object -First 1
    if (-not $user) {
        $user = (Api POST '/v1/users' @{ user = @{ username = $u; email = $email; password = $senhaUsuarios } }).user
    }
    [void](Api-Tolerante PUT "/v1/applications/$appId/users/$($user.id)/roles/$($idsPapeis[$usuarios[$u]])")
    Write-Host ("[OK] Usuario {0} com papel {1}" -f $email, $usuarios[$u]) -ForegroundColor Green
}

# 6) Credenciais do PEP Proxy (cria ou gera nova senha)
$pep = Api-Tolerante GET "/v1/applications/$appId/pep_proxies"
if ($pep -and $pep.pep_proxy -and $pep.pep_proxy.id) {
    $nova = Api PATCH "/v1/applications/$appId/pep_proxies"
    $pepId = $pep.pep_proxy.id
    $pepSenha = $nova.new_password
} else {
    $novo = (Api POST "/v1/applications/$appId/pep_proxies").pep_proxy
    $pepId = $novo.id
    $pepSenha = $novo.password
}
Write-Host "[OK] Credenciais do PEP Proxy: $pepId" -ForegroundColor Green

Gravar-Env @{
    KEYROCK_APP_ID        = $appId
    KEYROCK_CLIENT_SECRET = $secret
    PEP_PROXY_USERNAME    = $pepId
    PEP_PROXY_PASSWORD    = $pepSenha
}
Write-Host '[OK] .env atualizado (KEYROCK_APP_ID, KEYROCK_CLIENT_SECRET, PEP_PROXY_USERNAME, PEP_PROXY_PASSWORD)' -ForegroundColor Green

# 7) Teste: cada usuario obtem um token OAuth2
$basic = [Convert]::ToBase64String([Text.Encoding]::ASCII.GetBytes("${appId}:$secret"))
$falhas = 0
foreach ($u in $usuarios.Keys) {
    try {
        $t = Invoke-RestMethod -Method POST -Uri "$keyrock/oauth2/token" -Headers @{ Authorization = "Basic $basic" } `
            -ContentType 'application/x-www-form-urlencoded' `
            -Body "grant_type=password&username=$u@ssl.local&password=$([uri]::EscapeDataString($senhaUsuarios))"
        Write-Host ("[OK] Token OAuth2 de {0}@ssl.local: {1}..." -f $u, $t.access_token.Substring(0, 8)) -ForegroundColor Green
    } catch {
        $falhas++
        Write-Host ("[FALHA] Token de {0}@ssl.local: {1}" -f $u, $_.Exception.Message) -ForegroundColor Red
    }
}

Write-Host ''
if ($falhas -eq 0) {
    Write-Host 'Resultado: Keyrock configurado e os 3 usuarios obtem token.' -ForegroundColor Green
} else {
    Write-Host "Resultado: $falhas usuario(s) sem token." -ForegroundColor Red
    exit 1
}
