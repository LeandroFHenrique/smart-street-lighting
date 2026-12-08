# Smart Street Lighting - Iluminacao publica inteligente no campus da UFRN

Projeto da disciplina **Topicos Especiais em Internet das Coisas** (BTI - IMD/UFRN), 3a unidade.
Dupla: Leandro Ferreira Henrique e Luana Karoline de Sousa Oliveira.

A solucao monitora 10 postes de iluminacao publica posicionados em ruas reais do campus da UFRN,
usando componentes do **FIWARE** e o modelo de dados **NGSI-LD** (Smart Data Models). Alem do
controle da iluminacao, ela:

- avisa quando um poste quebra (lampada queimada, sobrecorrente, poste aceso de dia, controlador offline);
- identifica possiveis **focos de incendio** perto dos postes, combinando sensores ambientais nos postes
  com os **focos de calor do INPE** (dados abertos governamentais);
- analisa o historico com uma **LLM (Gemini)**, que resume a situacao e recomenda acoes.

![Arquitetura](docs/arquitetura.png)

Detalhes de cada componente e fluxo: [docs/arquitetura.md](docs/arquitetura.md).

---

## Requisitos da 3a unidade

| Requisito | Como foi atendido |
| --- | --- |
| Problema de Cidades Inteligentes | Iluminacao publica do campus: estado dos postes, falhas e risco de incendio |
| Dados mockados no modelo NGSI-LD | Simulador MQTT de 10 postes e 10 sensores; todas as entidades seguem os Smart Data Models |
| 1. Core Context Management | **Orion-LD** + MongoDB, com o `@context` servido localmente (nginx) |
| 2. Persistencia de eventos | **QuantumLeap** + **CrateDB**, alimentados por subscricoes do Orion-LD |
| 3. Seguranca | **Keyrock** (usuarios, papeis, OAuth2) + **Wilma PEP Proxy**; o Orion-LD so e acessivel pelo PEP |
| 4. Visualizacao | **Grafana**: mapa por situacao, alertas ativos, series temporais e resumos da LLM |
| 5. GE com LLM | **GE de analise** (FastAPI): motor de regras em tempo real + analise do historico com Gemini |
| 6. Pelo menos 3 modelos de dados | **7 modelos**: Streetlight, StreetlightGroup, StreetlightControlCabinet, Device, AirQualityObserved, WeatherObserved, Alert |
| Atuacao nos dispositivos | Comandos `switchOn`, `switchOff`, `setDimming` e `auto` pelo IoT Agent; o GE acende os postes a ate 300 m de um foco de incendio |
| Ingestao de dados dinamicos | Dispositivos IoT (MQTT), INPE (focos de calor) e clima (INMET, com Open-Meteo como reserva) |

---

## Como executar

### Pre-requisitos
- Docker Desktop (com Docker Compose v2) e cerca de 6 GB de memoria livre.
- Git e PowerShell (os scripts de apoio sao `.ps1`).
- Uma chave gratuita da **Gemini API** (Google AI Studio -> Get API key).

### 1. Clonar e configurar
```powershell
git clone https://github.com/LeandroFHenrique/smart-street-lighting.git
cd smart-street-lighting
Copy-Item .env.example .env
notepad .env
```
No `.env`, troque todas as senhas `troque-esta-senha` e preencha `LLM_API_KEY` com a chave do Gemini.
Os campos `KEYROCK_APP_ID`, `KEYROCK_CLIENT_SECRET`, `PEP_PROXY_USERNAME` e `PEP_PROXY_PASSWORD`
ficam vazios: o passo 3 preenche.

### 2. Subir o Keyrock
```powershell
docker compose up -d mysql-db keyrock
docker compose ps mysql-db keyrock      # aguarde os dois ficarem (healthy)
```

### 3. Configurar a seguranca (uma vez)
```powershell
powershell -ExecutionPolicy Bypass -File .\seguranca\configurar-keyrock.ps1
```
Cria a aplicacao OAuth2, os papeis, as permissoes, os usuarios de teste e as credenciais do PEP Proxy,
e grava esses valores no `.env`.

### 4. Subir o restante e carregar os dados
```powershell
docker compose up -d --build
docker compose ps                        # aguarde os servicos ficarem (healthy), ~2 min
powershell -ExecutionPolicy Bypass -File .\carga\carga-inicial.ps1
powershell -ExecutionPolicy Bypass -File .\subscricoes\criar-subscricoes.ps1
powershell -ExecutionPolicy Bypass -File .\iot\provisionar-iot-agent.ps1
```

### 5. Verificar tudo
```powershell
powershell -ExecutionPolicy Bypass -File .\testes\teste-ponta-a-ponta.ps1
```
Esperado: `Resultado: 10 de 10 itens aprovados.` O relatorio fica em `testes/relatorios/`.

### Parar e retomar
```powershell
docker compose stop      # para tudo sem apagar dados
docker compose up -d     # retoma
```
Evite `docker compose down -v`: o `-v` apaga os volumes (entidades, historico e usuarios do Keyrock).

---

## Enderecos

| Servico | Endereco | Acesso |
| --- | --- | --- |
| Grafana (dashboard) | http://localhost:3000 | botao **Sign in with Keyrock (FIWARE)**; reserva: `GRAFANA_ADMIN_USER` / `GRAFANA_ADMIN_PASSWORD` |
| PEP Proxy (API NGSI-LD) | http://localhost:1027/ngsi-ld/v1 | token OAuth2 do Keyrock |
| Keyrock | http://localhost:3005 | `KEYROCK_ADMIN_EMAIL` / `KEYROCK_ADMIN_PASS` |
| GE de analise (Swagger) | http://localhost:8080/docs | - |
| CrateDB (console) | http://localhost:4200 | - |
| @context NGSI-LD | http://localhost:3004/ngsi-context.jsonld | - |

O Orion-LD (porta 1026) **nao e exposto**: clientes so chegam a ele pelo PEP Proxy.

### Usuarios e papeis (Keyrock)

| Usuario | Papel | Pode na API NGSI-LD | Papel no Grafana |
| --- | --- | --- | --- |
| administrador@ssl.local | Administrador | GET, POST, PATCH, PUT, DELETE | Admin |
| operador@ssl.local | Operador | GET, POST, PATCH | Editor |
| analista@ssl.local | Analista | GET | Viewer |

Senha dos tres: `KEYROCK_USERS_PASS` do `.env`.

---

## Demonstracao

| Acao | Comando |
| --- | --- |
| Simular noite (postes acesos) | `.\simulador\cenario.ps1 -Hora 20:00` |
| Voltar a hora real | `.\simulador\cenario.ps1 -Hora auto` |
| Lampada queimada no poste 003 | `.\simulador\cenario.ps1 -Ativar lampada -Poste 003` |
| Sobrecorrente no poste 007 | `.\simulador\cenario.ps1 -Ativar sobrecorrente -Poste 007` |
| Incendio perto do poste 004 | `.\simulador\cenario.ps1 -Ativar incendio -Poste 004` |
| Controlador do poste 009 offline | `.\simulador\cenario.ps1 -Ativar offline -Poste 009` |
| Foco de calor do INPE (simulado) | `.\conector\simular-foco.ps1 -Poste 004` |
| Comando para um poste | `.\iot\comando.ps1 -Poste 003 -Comando setDimming -Valor 0.3` (depois `-Comando auto`) |
| Teste do acendimento perto de focos | `.\iot\testar-acendimento.ps1` (com `-Manter` para mostrar no mapa; encerrar com `-SoEncerrar`) |
| Analise do historico com a LLM | `.\ge-analise\analisar.ps1 -Horas 1` |
| Limpar cenarios e focos | `.\simulador\cenario.ps1 -Limpar` e `.\conector\simular-foco.ps1 -Limpar` |

(Cada comando com `powershell -ExecutionPolicy Bypass -File` na frente.)
Consultas prontas (token, historico, estado atual e GE): importe `postman/smart-street-lighting.postman_collection.json`
no Postman e preencha o *Current value* de `client_id`, `client_secret` e `senha` (valores do `.env`).

O roteiro completo da apresentacao esta em [docs/roteiro-demonstracao.md](docs/roteiro-demonstracao.md).

---

## Estrutura do repositorio

| Pasta | Conteudo |
| --- | --- |
| `docker-compose.yaml`, `.env.example` | Os 14 servicos e suas configuracoes |
| `context/`, `nginx/` | `@context` NGSI-LD (Smart Data Models) servido localmente |
| `modelagem/` | Documento de modelagem, exemplo JSON-LD de cada modelo e validador |
| `carga/` | Carga inicial: 10 postes, 10 controladores, 10 sensores, 2 grupos, 2 armarios |
| `subscricoes/` | Subscricoes do QuantumLeap (`ql-*`), do motor de regras (`ge-regras`) e dos focos (`ge-incendio`) |
| `iot/` | Provisionamento do IoT Agent (20 dispositivos MQTT), comandos e testes |
| `simulador/` | Simulador MQTT com ciclo dia/noite e cenarios de falha e incendio |
| `conector/` | Conector de dados abertos: clima (INMET/Open-Meteo) e focos de calor (INPE) |
| `seguranca/` | Configuracao do Keyrock, teste do PEP Proxy e acesso autenticado dos scripts |
| `ge-analise/` | GE de analise: motor de regras + LLM |
| `grafana/` | Datasource e dashboard provisionados automaticamente |
| `postman/` | Colecao Postman (historico no QuantumLeap/CrateDB, Orion-LD pelo PEP, GE) |
| `testes/` | Teste ponta a ponta e relatorios |
| `docs/` | Arquitetura e roteiro da demonstracao |

---

## Decisoes e limitacoes conhecidas

- **Clima:** a API do INMET passou a exigir token; enquanto ele nao e liberado, o conector usa o
  Open-Meteo como reserva e registra a fonte em `dataProvider`. Com o token, basta preencher `INMET_TOKEN`.
- **Focos do INPE:** focos reais dentro do campus sao raros e o satelite tem precisao de centenas de
  metros; por isso o conector tem um modo simulado, no mesmo formato dos dados reais.
- **LLM:** a LLM so analisa e explica; os alertas criticos vem do motor de regras, que funciona mesmo
  sem a LLM. As respostas sao validadas antes de virar alertas. O GE usa a API compativel com OpenAI,
  entao trocar de Gemini para Groq ou Ollama e so configuracao (`LLM_BASE_URL`, `LLM_MODEL`, `LLM_API_KEY`).
- **Alertas de poste quebrado:** a lista oficial de subcategorias do modelo Alert nao cobre falhas de
  iluminacao; usamos valores proprios (`lampFailure`, `overcurrent`, ...). Os alertas de incendio usam
  valores oficiais (`fireRisk`, `forestFire`).
- **Dispositivos simulados:** nao ha hardware real; o simulador publica pelo mesmo caminho (MQTT -> IoT Agent)
  que um controlador real usaria.
- **Acendimento perto de focos:** o GE manda `setDimming 1.0` aos postes a ate `GE_RAIO_ACENDIMENTO_M` (300 m)
  e `auto` quando o alerta termina; se um poste atende a dois focos, so volta ao automatico quando os dois acabam.
