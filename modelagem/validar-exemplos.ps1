# Valida os exemplos JSON-LD de modelagem/exemplos no Orion-LD.
# Para cada exemplo: apaga a entidade (se existir), cria com o @context local,
# confere o codigo HTTP e procura atributos que NAO pertencem aos Smart Data Models
# (eles aparecem expandidos para ".../default-context/<nome>" quando lidos sem contexto).
#
# Uso (na pasta do projeto):
#   powershell -ExecutionPolicy Bypass -File .\modelagem\validar-exemplos.ps1
#   powershell -ExecutionPolicy Bypass -File .\modelagem\validar-exemplos.ps1 -Limpar   # apaga as entidades no fim

param([switch]$Limpar)

. (Join-Path $PSScriptRoot '..\seguranca\orion-auth.ps1')   # TASK-13: acesso pelo PEP Proxy com token
$orion    = "$OrionBase/entities"
$linkFile = Join-Path $env:TEMP 'link.txt'
'Link: <http://ld-context/ngsi-context.jsonld>; rel="http://www.w3.org/ns/json-ld#context"; type="application/ld+json"' |
    Set-Content -Path $linkFile -Encoding ascii

$pasta    = Join-Path $PSScriptRoot 'exemplos'
$arquivos = Get-ChildItem -Path $pasta -Filter '*.json' | Sort-Object Name
$falhas   = 0
$ids      = @()

foreach ($f in $arquivos) {
    $id = (Get-Content -Path $f.FullName -Raw | ConvertFrom-Json).id
    $ids += $id

    # Remove versao anterior para o script poder ser executado varias vezes
    curl.exe -s -H "@$AuthFile" -o NUL -X DELETE "$orion/$id" | Out-Null

    $saida  = curl.exe -s -H "@$AuthFile" -w "`n%{http_code}" -X POST $orion `
                -H 'Content-Type: application/json' -H "@$linkFile" `
                --data-binary "@$($f.FullName)"
    $linhas = @($saida)
    $codigo = $linhas[-1]

    if ($codigo -ne '201') {
        $falhas++
        Write-Host ("[FALHA] {0} -> HTTP {1}" -f $f.Name, $codigo) -ForegroundColor Red
        if ($linhas.Count -gt 1) { Write-Host ($linhas[0..($linhas.Count - 2)] -join "`n") }
        continue
    }

    $semContexto = (curl.exe -s -H "@$AuthFile" "$orion/$id") -join ''
    $foraDoModelo = [regex]::Matches($semContexto, 'default-context/([^"]+)') |
                    ForEach-Object { $_.Groups[1].Value } | Sort-Object -Unique

    if ($foraDoModelo) {
        $falhas++
        Write-Host ("[ATENCAO] {0} -> 201, mas atributos fora do modelo: {1}" -f $f.Name, ($foraDoModelo -join ', ')) -ForegroundColor Yellow
    } else {
        Write-Host ("[OK] {0} -> 201, todos os atributos reconhecidos" -f $f.Name) -ForegroundColor Green
    }
}

if ($Limpar) {
    foreach ($id in $ids) { curl.exe -s -H "@$AuthFile" -o NUL -X DELETE "$orion/$id" | Out-Null }
    Write-Host 'Entidades de exemplo removidas.'
}

Write-Host ''
if ($falhas -eq 0) {
    Write-Host ("Resultado: {0} de {0} exemplos validos." -f $arquivos.Count) -ForegroundColor Green
} else {
    Write-Host ("Resultado: {0} de {1} exemplos com problema." -f $falhas, $arquivos.Count) -ForegroundColor Red
    exit 1
}
