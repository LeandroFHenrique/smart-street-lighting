# Arquitetura - Smart Street Lighting (TASK-02)

![Arquitetura](arquitetura.png)

Fonte do diagrama: [`arquitetura.mmd`](arquitetura.mmd) (Mermaid). Para gerar a imagem de novo:
`npx -p @mermaid-js/mermaid-cli mmdc -i docs/arquitetura.mmd -o docs/arquitetura.png -b white -w 1800`

## Componentes

| Camada | Componente | Papel |
| --- | --- | --- |
| Fontes | Simulador MQTT | 10 postes e 10 sensores ambientais; ciclo dia/noite e cenarios de falha e incendio |
| Fontes | INPE Queimadas, INMET / Open-Meteo | Dados abertos: focos de calor (CSV a cada 10 min) e clima de Natal |
| Ingestao | Mosquitto + IoT Agent JSON | Recebem o MQTT e traduzem para NGSI-LD (codigos curtos -> atributos dos Smart Data Models) |
| Ingestao | Conector de dados abertos | Publica WeatherObserved e Alert (focos a ate 10 km do campus, ligados ao poste mais proximo) |
| Seguranca | Keyrock + MySQL | Usuarios, papeis (Administrador, Operador, Analista), permissoes e tokens OAuth2 |
| Seguranca | Wilma PEP Proxy | Unica porta de entrada do Orion-LD para clientes (1027); valida token e permissao a cada pedido |
| Core | Orion-LD + MongoDB | Estado atual de todas as entidades (7 modelos do Smart Data Models) |
| Core | ld-context (nginx) | Serve o @context localmente, sem depender da internet |
| Historico | QuantumLeap + CrateDB | Historico de cada mudanca, recebido por subscricoes do Orion-LD |
| Analise | GE de analise | Motor de regras (alertas em tempo real) e analise do historico com LLM (Gemini) |
| Visualizacao | Grafana | Mapa por situacao, alertas ativos, series temporais e resumos da LLM |

## Fluxos principais

1. **Telemetria:** simulador -> MQTT -> IoT Agent -> Orion-LD (rede interna do Docker).
2. **Historico:** Orion-LD -> subscricoes `ql-*` -> QuantumLeap -> CrateDB -> Grafana.
3. **Alertas em tempo real:** Orion-LD -> subscricao `ge-regras` -> GE (regras) -> Alert via PEP Proxy.
4. **Analise com LLM:** GE le estatisticas no CrateDB -> Gemini -> anomalias validadas viram Alert; resumo vai para `doc.analise_llm`.
5. **Dados abertos:** INPE e clima -> conector -> PEP Proxy -> Orion-LD.
6. **Acesso seguro:** cliente pede token ao Keyrock -> chama o PEP Proxy com `X-Auth-Token` -> PEP consulta o Keyrock -> pedido autorizado chega ao Orion-LD. A porta 1026 do Orion-LD nao e exposta.
