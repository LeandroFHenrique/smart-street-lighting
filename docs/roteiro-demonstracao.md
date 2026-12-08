# Roteiro da demonstracao (TASK-25)

Duracao: 12 a 15 minutos. Comandos na pasta do projeto, com `powershell -ExecutionPolicy Bypass -File` na frente.

## Antes da apresentacao (30 min antes)

1. Abrir o Docker Desktop e subir tudo: `docker compose up -d` e esperar os servicos ficarem `(healthy)` (~2 min).
2. Rodar `.\testes\teste-ponta-a-ponta.ps1` e confirmar **10 de 10**.
3. Deixar os postes acesos: `.\simulador\cenario.ps1 -Limpar -Hora 20:00` (se for de dia).
4. Abrir no navegador, em abas:
   - Grafana: dashboard "Iluminacao Publica - Campus UFRN", intervalo "Last 1 hour";
   - GE de analise: http://localhost:8080/docs;
   - Keyrock: http://localhost:3005 (logado como admin, na aplicacao "Smart Street Lighting");
   - o diagrama `docs/arquitetura.png`.
5. Deixar um PowerShell aberto na pasta do projeto, com a fonte grande.

## Roteiro

| Tempo | Etapa | O que mostrar | O que falar |
| --- | --- | --- | --- |
| 0-1 min | Problema | Mapa do Grafana com os 10 postes acesos | Iluminacao do campus: saber o estado de cada poste, detectar falhas e risco de incendio perto dos postes |
| 1-3 min | Arquitetura | `docs/arquitetura.png` | Seguir as 4 camadas: fontes -> ingestao e seguranca -> Orion-LD -> historico, analise e Grafana. Citar os 7 modelos do Smart Data Models |
| 3-5 min | Seguranca | `.\seguranca\testar-pep.ps1` e a aplicacao no Keyrock | Sem token: 401. Analista le (200) mas nao altera (401). Operador altera (204). O Orion-LD nao fica exposto: tudo passa pelo PEP Proxy |
| 5-7 min | Poste quebrado | `.\simulador\cenario.ps1 -Ativar lampada -Poste 003` e `-Ativar sobrecorrente -Poste 007` | Em ate 30 s: poste 003 laranja no mapa, alertas de lampada queimada e sobrecorrente na tabela, corrente do 007 passando da linha de 0,7 A |
| 7-10 min | Incendio | `-Ativar incendio -Poste 004` e `.\conector\simular-foco.ps1 -Poste 004` | Sensores do 004 (e vizinhos) com temperatura, CO e PM2.5 subindo; alerta passa de alto para critico; foco "do INPE" aparece como circulo vermelho ligado ao poste mais proximo. Explicar que o conector le os focos reais do INPE a cada 10 min |
| 10-12 min | LLM | `.\ge-analise\analisar.ps1 -Horas 1` e a tabela "Ultimas analises" no Grafana | O Gemini recebe estatisticas do historico e devolve resumo, anomalias e recomendacoes, priorizando o incendio. A resposta e validada antes de virar alerta; as regras garantem os alertas criticos mesmo sem a LLM |
| 12-13 min | Evidencias | Ultimo arquivo de `testes\relatorios\` | Teste ponta a ponta com 10 itens, um por camada |
| 13-15 min | Encerramento | README | Limitacoes (token do INMET, focos simulados) e proximos passos (comandos de acendimento automatico, login do Grafana pelo Keyrock) |

Ao terminar: `.\simulador\cenario.ps1 -Limpar` e `.\conector\simular-foco.ps1 -Limpar`.

## Plano B

| Problema | O que fazer |
| --- | --- |
| Sem internet | Regras, mapa e historico funcionam offline. Pular a LLM e mostrar a analise anterior na tabela do Grafana. O foco simulado continua funcionando |
| Gemini fora do ar (erro 503) | Trocar `LLM_MODEL` no `.env` por outro modelo listado por `.\ge-analise\testar-llm.ps1` e rodar `docker compose up -d ge-analise` |
| Algum servico nao sobe | `docker compose ps` para ver qual; `docker compose up -d <servico>`; se demorar, usar o video gravado |
| Tempo curto | Fazer so: mapa -> incendio -> LLM (5 min) |

Recomendado: gravar um video de 5 minutos com o roteiro acima, como reserva.

## Perguntas provaveis

- **Por que o Orion-LD nao fica exposto?** Para que todo acesso passe pelo PEP Proxy e respeite os papeis do Keyrock.
  So componentes internos (IoT Agent e QuantumLeap) falam direto com ele, pela rede do Docker.
- **E se a LLM errar?** Ela nao gera os alertas criticos (quem gera e o motor de regras). As respostas dela sao
  validadas (poste existente, tipo e severidade conhecidos) e as invalidas sao descartadas.
- **Os dados sao reais?** Postes e sensores sao simulados (permitido no trabalho), mas usam o mesmo caminho de um
  dispositivo real (MQTT -> IoT Agent). Os focos de calor do INPE e o clima sao dados abertos reais.
- **Por que 7 modelos?** Streetlight, WeatherObserved e Alert cobrem o minimo e uma fonte cada (IoT, dados abertos
  e LLM); os outros (grupo, armario, controlador e sensor ambiental) dao contexto para diagnostico e incendio.
