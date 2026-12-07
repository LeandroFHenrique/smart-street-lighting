# Modelagem de dados — Smart Street Lighting

Documento da TASK-03, com o complemento da TASK-26 (AirQualityObserved). Define os modelos de dados, os atributos usados, o padrão de IDs, os relacionamentos entre entidades e o `@context` NGSI-LD da solução. Os exemplos JSON-LD de cada modelo estão em `modelagem/exemplos/` e são validados no Orion-LD pelo script `modelagem/validar-exemplos.ps1`.

Todos os modelos vêm do projeto **Smart Data Models** (schemas oficiais consultados em 19/11/2026).

| Modelo | Repositório | Papel no projeto | Fonte dos dados |
| --- | --- | --- | --- |
| Streetlight | dataModel.Streetlighting | Cada poste de iluminação | Simulador MQTT → IoT Agent JSON |
| StreetlightGroup | dataModel.Streetlighting | Conjunto de postes de um setor do campus | Carga inicial (script) |
| StreetlightControlCabinet | dataModel.Streetlighting | Armário de comando que alimenta um grupo | Carga inicial + simulador |
| Device | dataModel.Device | Controlador físico instalado no poste | Carga inicial / IoT Agent |
| WeatherObserved | dataModel.Weather | Clima em Natal, para explicar variações de luminosidade e consumo | API de dados abertos (INMET) |
| Alert | dataModel.Alert | Anomalias, falhas de postes e focos de incêndio (regras, LLM e INPE) | GE de análise e conector do INPE |
| AirQualityObserved | dataModel.Environment | Sensor ambiental de cada poste (temperatura, umidade, CO, PM2.5), para detectar fumaça e calor | Simulador MQTT → IoT Agent JSON |

---

## 1. @context

O contexto do projeto é servido pelo contêiner `ld-context` (nginx) na rede `fiware`:

- URL interna (usada pelo Orion-LD, IoT Agent e scripts): `http://ld-context/ngsi-context.jsonld`
- URL no host (para conferência no navegador): `http://localhost:3004/ngsi-context.jsonld`

O arquivo `context/ngsi-context.jsonld` combina os contextos oficiais, baixados para a pasta `context/`, nesta ordem:

1. `device.jsonld`
2. `environment.jsonld`
3. `weather.jsonld`
4. `streetlighting.jsonld`
5. `alert.jsonld`

Quando o mesmo termo aparece em mais de um contexto, **o último vence**. A ordem foi escolhida (TASK-26) para que os termos específicos de cada modelo usado no projeto fiquem com a definição do próprio modelo:

| Termo repetido | Definição usada | Motivo |
| --- | --- | --- |
| `category`, `severity` | dataModel.Alert | Alert vem por último; antes, `category` ficava com a definição do Streetlighting |
| `powerState`, `refDevice` e demais termos do poste | dataModel.Streetlighting | Streetlighting vem depois de Device, Environment e Weather |
| `temperature`, `relativeHumidity` | dataModel.Weather | Termos genéricos, com o mesmo significado no WeatherObserved e no AirQualityObserved |
| `status`, `location` | Contexto básico NGSI-LD | O contexto básico (core) sempre tem prioridade sobre os demais |

Os conflitos restantes são de termos genéricos (temperatura, umidade, referência a dispositivo), com o mesmo significado nos dois modelos. Na prática, isso não muda nada no uso: todos os componentes usam o mesmo contexto, então os nomes curtos sempre se traduzem do mesmo jeito. A troca de ordem não altera nenhum termo das entidades já cadastradas na carga inicial.

Como enviar o contexto nas requisições (cabeçalho HTTP, com corpo `application/json`):

```
Link: <http://ld-context/ngsi-context.jsonld>; rel="http://www.w3.org/ns/json-ld#context"; type="application/ld+json"
```

---

## 2. Padrão de IDs

Formato: `urn:ngsi-ld:<Tipo>:<identificador>`

| Entidade | Padrão | Exemplos |
| --- | --- | --- |
| Streetlight | 3 dígitos sequenciais | `urn:ngsi-ld:Streetlight:001` … `:010` |
| StreetlightGroup | `G` + 2 dígitos | `urn:ngsi-ld:StreetlightGroup:G01`, `:G02` |
| StreetlightControlCabinet | `CC` + 2 dígitos | `urn:ngsi-ld:StreetlightControlCabinet:CC01`, `:CC02` |
| Device | `SL-` + número do poste | `urn:ngsi-ld:Device:SL-001` (controlador do poste 001) |
| WeatherObserved | Nome da cidade | `urn:ngsi-ld:WeatherObserved:Natal` (uma entidade, atualizada a cada hora) |
| Alert | `SL<poste>-<data/hora UTC>` (ou `INPE-<id do foco>`) | `urn:ngsi-ld:Alert:SL001-20261119T213000Z` (uma entidade por ocorrência) |
| AirQualityObserved | `SL-` + número do poste | `urn:ngsi-ld:AirQualityObserved:SL-001` (sensor ambiental do poste 001) |

---

## 3. Relacionamentos

```
StreetlightControlCabinet (CC01) ──refStreetlightGroup──▶ StreetlightGroup (G01)
StreetlightGroup (G01)            ──refStreetlightControlCabinet──▶ StreetlightControlCabinet (CC01)

Streetlight (001) ──refStreetlightGroup──────────▶ StreetlightGroup (G01)
Streetlight (001) ──refStreetlightControlCabinet─▶ StreetlightControlCabinet (CC01)
Streetlight (001) ──refDevice────────────────────▶ Device (SL-001)

AirQualityObserved (SL-001) ──refDevice──────────▶ Device (SL-001)

Alert (SL001-…)   ──alertSource──────────────────▶ Streetlight (001) ou AirQualityObserved (SL-001)
```

Distribuição prevista na carga inicial (TASK-04): 10 postes, 5 por grupo; cada grupo é alimentado por um armário.

| Grupo | Armário | Postes |
| --- | --- | --- |
| G01 — Setor A | CC01 | 001 a 005 |
| G02 — Setor B | CC02 | 006 a 010 |

Para listar os postes de um grupo, consulta-se pelo relacionamento:
`GET /ngsi-ld/v1/entities?type=Streetlight&q=refStreetlightGroup=="urn:ngsi-ld:StreetlightGroup:G01"`

---

## 4. Atributos por modelo

Legenda: **E** = estático (definido na carga inicial) · **D** = dinâmico (atualizado com o tempo, com `observedAt`).

### 4.1 Streetlight

| Atributo | Tipo NGSI-LD | E/D | Valores / unidade | Uso no projeto |
| --- | --- | --- | --- | --- |
| `location` | GeoProperty | E | Point (lon, lat) | Posição do poste no mapa |
| `name` | Property | E | Texto | Identificação legível |
| `locationCategory` | Property | E | `road`, `pedestrianPath`, `parking`… | Tipo de via |
| `lanternHeight` | Property | E | metros (`MTR`) | Característica física |
| `controllingMethod` | Property | E | `group`, `individual` | Como o poste é comandado |
| `dateServiceStarted` | Property | E | DateTime | Início de operação |
| `refStreetlightGroup` | Relationship | E | ID do grupo | Agrupamento por setor |
| `refStreetlightControlCabinet` | Relationship | E | ID do armário | Alimentação elétrica |
| `refDevice` | Relationship | E | ID do Device | Controlador instalado |
| `status` | Property | D | `ok`, `brokenLantern`, `columnIssue`, `defectiveLamp` | Estado geral / falhas |
| `powerState` | Property | D | `on`, `off`, `low`, `bootingUp` | Lâmpada ligada ou desligada |
| `illuminanceLevel` | Property | D | 0 a 1 | Nível de dimerização |
| `powerConsumption` | Property | D | watts (`WTT`) | Consumo da lâmpada |
| `current` | Property | D | ampères (`AMP`) | Detecção de sobrecorrente |
| `voltage` | Property | D | volts (`VLT`) | Qualidade da alimentação |

Obrigatórios no schema: `id`, `type`, `location`, `status`.

### 4.2 StreetlightGroup

| Atributo | Tipo NGSI-LD | E/D | Valores / unidade | Uso no projeto |
| --- | --- | --- | --- | --- |
| `location` | GeoProperty | E | Point (centro do setor) | Posição do grupo |
| `name` | Property | E | Texto | Nome do setor |
| `refStreetlightControlCabinet` | Relationship | E | ID do armário | Armário que alimenta o grupo |
| `switchingMode` | Property | E | `night-ON`, `night-LOW`… | Programação de acendimento |
| `powerState` | Property | D | `on`, `off`, `low`, `bootingUp` | Estado do grupo |
| `illuminanceLevel` | Property | D | 0 a 1 | Dimerização do grupo |

Obrigatórios no schema: `id`, `type`, `location`.

### 4.3 StreetlightControlCabinet

| Atributo | Tipo NGSI-LD | E/D | Valores / unidade | Uso no projeto |
| --- | --- | --- | --- | --- |
| `location` | GeoProperty | E | Point | Posição do armário |
| `name` | Property | E | Texto | Identificação |
| `refStreetlightGroup` | Relationship | E | ID do grupo | Grupo controlado |
| `workingMode` | Property | E | `automatic`, `manual`, `semiautomatic` | Modo de operação |
| `features` | Property | E | `astronomicalClock`, `individualControl` | Recursos do armário |
| `cupboardMadeOf` | Property | E | `metal`, `concrete`, `plastic`, `other` | Material |
| `maximumPowerAvailable` | Property | E | kW (`KWT`) | Potência contratada |
| `totalActivePower` | Property | D | kW (`KWT`) | Consumo instantâneo do grupo |
| `energyConsumed` | Property | D | kWh (`KWH`) | Consumo acumulado |
| `intensityR` | Property | D | ampères (`AMP`) | Corrente da fase R |
| `voltageR` | Property | D | volts (`VLT`) | Tensão da fase R |

Obrigatórios no schema: `id`, `type`, `location`, `refStreetlightGroup`, `workingMode`.

### 4.4 Device

| Atributo | Tipo NGSI-LD | E/D | Valores / unidade | Uso no projeto |
| --- | --- | --- | --- | --- |
| `location` | GeoProperty | E | Point | Mesmo ponto do poste |
| `name` | Property | E | Texto | Identificação |
| `deviceCategory` | Property | E | `sensor`, `actuator` | O controlador mede e atua |
| `controlledProperty` | Property | E | `light`, `power`, `electricityConsumption` | O que o dispositivo mede/controla |
| `supportedProtocol` | Property | E | `mqtt` | Protocolo de comunicação |
| `controlledAsset` | Property | E | Lista de IDs | Poste controlado |
| `serialNumber` | Property | E | Texto | Identificação física |
| `firmwareVersion` | Property | E | Texto | Versão do firmware |
| `deviceState` | Property | D | Texto (ex.: `ok`) | Estado operacional do controlador |
| `rssi` | Property | D | dBm (`DBM`) | Qualidade do sinal |
| `dateLastValueReported` | Property | D | DateTime | Última comunicação (detecção de equipamento offline) |

Obrigatórios no schema: `id`, `type`, `controlledProperty`.

### 4.5 WeatherObserved

| Atributo | Tipo NGSI-LD | E/D | Valores / unidade | Uso no projeto |
| --- | --- | --- | --- | --- |
| `location` | GeoProperty | E | Point (estação de Natal, aproximado) | Origem da observação |
| `name` | Property | E | Texto | Identificação |
| `dataProvider` | Property | E | `INMET` | Fonte dos dados abertos |
| `dateObserved` | Property | D | DateTime | Hora da observação |
| `temperature` | Property | D | °C (`CEL`) | Contexto para a análise |
| `relativeHumidity` | Property | D | 0 a 1 | Contexto para a análise |
| `precipitation` | Property | D | mm (`MMT`) | Chuva × falhas e consumo |
| `solarRadiation` | Property | D | W/m² (`D54`) | Dia/noite × poste aceso de dia |
| `windSpeed` | Property | D | m/s (`MTS`) | Contexto para a análise |
| `atmosphericPressure` | Property | D | hPa (`A97`) | Contexto para a análise |
| `weatherType` | Property | D | Texto | Resumo do tempo |

Obrigatórios no schema: `id`, `type`, `dateObserved`, `location`.

### 4.6 Alert

| Atributo | Tipo NGSI-LD | Valores | Uso no projeto |
| --- | --- | --- | --- |
| `category` | Property | `security` (ver decisões) | Categoria do alerta |
| `subCategory` | Property | `lampFailure`, `overcurrent`, `dayBurning`, `consumptionDrift`, `deviceOffline` | Tipo de anomalia |
| `severity` | Property | `informational`, `low`, `medium`, `high`, `critical` | Prioridade de atendimento |
| `description` | Property | Texto | Explicação gerada pela LLM |
| `alertSource` | Relationship | ID do poste | Equipamento afetado |
| `dateIssued` | Property | DateTime | Momento da emissão |
| `validFrom` | Property | DateTime | Início da validade |
| `data` | Property | Objeto JSON | Evidências, período analisado e recomendação |
| `location` | GeoProperty | Point | Posição do poste afetado |

Obrigatórios no schema: `id`, `type`, `alertSource`, `category`, `dateIssued`.

Alertas de incêndio (TASK-29 e TASK-30) usam valores oficiais: `category` = `naturalDisaster` e `subCategory` = `forestFire`, `fireRisk`, `buildingFire` ou `highTemperature`. Um foco do INPE é registrado com `dataProvider` = `INPE - Programa Queimadas` (ou `... (simulado)` no modo de demonstração), `location` no ponto do foco e `alertSource` apontando para o poste mais próximo; a distância fica em `data`. Um alerta dos sensores aponta para o AirQualityObserved do poste.

### 4.7 AirQualityObserved

Um sensor ambiental por poste, mesmo ponto do poste. Fumaça eleva CO e material particulado; fogo próximo eleva a temperatura e reduz a umidade.

| Atributo | Tipo NGSI-LD | E/D | Valores / unidade | Uso no projeto |
| --- | --- | --- | --- | --- |
| `location` | GeoProperty | E | Point (mesmo do poste) | Posição do sensor |
| `name` | Property | E | Texto | Identificação |
| `typeofLocation` | Property | E | `outdoor` | Sensor ao ar livre |
| `refDevice` | Relationship | E | ID do Device | Controlador do poste onde o sensor está |
| `dateObserved` | Property | D | DateTime | Hora da medição |
| `temperature` | Property | D | °C (`CEL`) | Calor anormal perto do poste |
| `relativeHumidity` | Property | D | 0 a 1 | Ar seco aumenta o risco de fogo |
| `co` | Property | D | mg/m³ (`GP`) | Indicador de fumaça |
| `pm25` | Property | D | µg/m³ (`GQ`) | Indicador de fumaça |
| `pm10` | Property | D | µg/m³ (`GQ`) | Indicador de fumaça e poeira |
| `airQualityLevel` | Property | D | `good`, `moderate`, `unhealthy`… | Resumo da qualidade do ar |

Obrigatórios no schema: `id`, `type`, `dateObserved`, `location`.

---

## 5. Decisões e desvios em relação aos schemas oficiais

1. **`illuminance` → `illuminanceLevel`.** O Hello World usava `illuminance` (lux), que não existe no modelo Streetlight. Passa a ser usado `illuminanceLevel` (0 a 1), que representa a dimerização. A luminosidade ambiente em lux, se necessária, vem do atributo `illuminance` do WeatherObserved.
2. **`observationDateTime` → `observedAt`.** O schema do Streetlight tem o atributo `observationDateTime`. No NGSI-LD, o mesmo papel é cumprido pelo `observedAt` de cada atributo dinâmico, que o IoT Agent preenche automaticamente (`IOTA_TIMESTAMP=true`) e que o QuantumLeap usa como índice de tempo.
3. **`refDevice` com um único objeto.** No schema, `refDevice` é uma lista. Como cada poste tem um único controlador, é usado um Relationship simples.
4. **`refStreetlight` não é usado no StreetlightGroup.** A lista de postes do grupo seria redundante com o `refStreetlightGroup` de cada poste, e teria de ser mantida em dois lugares. Os postes de um grupo são obtidos por consulta (seção 3).
5. **`category` do Alert.** A lista oficial (`traffic`, `naturalDisaster`, `weather`, `environment`, `health`, `security`, `agriculture`) não tem uma categoria de infraestrutura. Foi escolhida `security`, porque a falha de iluminação afeta a segurança da via. Os valores de `subCategory` (`lampFailure`, `overcurrent` etc.) são **próprios do projeto**, já que a lista oficial não cobre falhas de iluminação. *Ponto a confirmar com os professores.*
6. **Unidades.** Valores numéricos com unidade usam `unitCode` no padrão UN/CEFACT (`WTT`, `AMP`, `VLT`, `KWT`, `KWH`, `CEL`, `MMT`, `D54`, `MTS`, `A97`, `MTR`, `DBM`, `GP`, `GQ`).
7. **Detecção de incêndio em duas fontes.** Os sensores dos postes detectam fumaça e calor localmente; os focos de calor do INPE (satélite) confirmam ou antecipam a ocorrência. Como focos reais dentro do campus são raros e o satélite tem precisão de centenas de metros, o conector do INPE tem um modo simulado para a demonstração.
8. **Coordenadas.** As coordenadas dos exemplos são aproximadas, na região do campus da UFRN, e servem só para demonstração.

---

## 6. Validação

Com a stack no ar, na pasta do projeto:

```powershell
powershell -ExecutionPolicy Bypass -File .\modelagem\validar-exemplos.ps1
```

Para cada exemplo, o script:

1. remove a entidade, se ela já existir;
2. cria a entidade no Orion-LD com o `@context` local e confere se a resposta é `201 Created`;
3. lê a entidade sem contexto e procura atributos expandidos para `.../default-context/...`, o que indicaria um nome que não existe nos Smart Data Models.

Critério de aceite: `Resultado: 7 de 7 exemplos válidos.`

Para remover as entidades de exemplo depois do teste, acrescente `-Limpar` ao comando.
