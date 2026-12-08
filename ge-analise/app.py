"""
GE de analise (TASK-14, 15, 16, 17 e 30) - Smart Street Lighting.

Dois mecanismos no mesmo servico:

1) Motor de regras (TASK-30), em tempo real
   POST /notify recebe as notificacoes do Orion-LD (subscricao ge-regras) para Streetlight e
   AirQualityObserved e aplica regras deterministicas. Cada regra disparada vira uma entidade
   Alert (uma por poste e tipo; reaberta enquanto a condicao continuar). Quando a condicao some,
   o alerta e encerrado (validTo = agora). Uma verificacao periodica detecta postes offline.

2) Analise com LLM (TASK-15 e 16), sob demanda ou periodica
   POST /analyze le o historico no CrateDB, calcula estatisticas por poste e sensor, junta o
   clima e os alertas recentes, pede a LLM um resumo com anomalias e recomendacoes (JSON
   validado) e publica cada anomalia como Alert. O resumo fica na tabela doc.analise_llm do
   CrateDB, para o Grafana.

3) Acendimento automatico perto de focos de incendio (TASK-31)
   Quando abre um alerta de incendio (regra fireRisk ou foco do INPE), o GE consulta no Orion-LD os
   postes num raio de RAIO_ACENDIMENTO_M (consulta geografica) e manda o comando setDimming 1.0 pelo
   IoT Agent, para iluminar a area e ajudar as equipes. Quando o alerta acaba, manda "auto".

O acesso ao Orion-LD e feito pelo PEP Proxy, com token do Keyrock (TASK-13).
A LLM e acessada pela API compativel com OpenAI (Gemini, Groq ou Ollama, por configuracao).
"""

import asyncio
import base64
import json
import os
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
from datetime import datetime, timedelta, timezone

from fastapi import FastAPI, HTTPException, Request
from pydantic import BaseModel, Field

# ------------------------------------------------------------------ configuracao
ORION = os.getenv("ORION_URL", "http://pep-proxy:1027")
TENANT = os.getenv("TENANT", "openiot")
CONTEXTO = os.getenv("CONTEXTO", "http://ld-context/ngsi-context.jsonld")
KEYROCK = os.getenv("KEYROCK_URL", "http://keyrock:3005")
APP_ID = os.getenv("KEYROCK_APP_ID", "")
APP_SECRET = os.getenv("KEYROCK_CLIENT_SECRET", "")
ORION_USUARIO = os.getenv("ORION_USUARIO", "")
ORION_SENHA = os.getenv("ORION_SENHA", "")
CRATE = os.getenv("CRATE_URL", "http://cratedb:4200")
IOTA = os.getenv("IOTA_URL", "http://iot-agent:4041")
RAIO_ACENDIMENTO_M = int(os.getenv("GE_RAIO_ACENDIMENTO_M", "300"))

LLM_BASE_URL = os.getenv("LLM_BASE_URL", "https://generativelanguage.googleapis.com/v1beta/openai").rstrip("/")
LLM_MODEL = os.getenv("LLM_MODEL", "gemini-flash-latest")
LLM_API_KEY = os.getenv("LLM_API_KEY", "")

INTERVALO_ANALISE = int(os.getenv("GE_INTERVALO_ANALISE", "21600") or 0)   # 0 = so sob demanda
INTERVALO_OFFLINE = int(os.getenv("GE_INTERVALO_OFFLINE", "60"))
LIMITE_OFFLINE_S = int(os.getenv("GE_LIMITE_OFFLINE_S", "120"))
REGRA_DIURNO = os.getenv("GE_REGRA_DIURNO", "true").lower() == "true"

# Limites das regras
CONSUMO_MIN_W = 5.0        # ligado com menos que isso = lampada queimada
CORRENTE_MAX_A = 0.7       # nominal ~0,36 A
TEMP_INCENDIO_C = 45.0
CO_INCENDIO = 9.0          # mg/m3
PM25_INCENDIO = 150.0      # ug/m3
RADIACAO_DIA = 150.0       # W/m2 (WeatherObserved) acima disso = dia claro

LINK = f'<{CONTEXTO}>; rel="http://www.w3.org/ns/json-ld#context"; type="application/ld+json"'
TIPOS_ANOMALIA = {"lampFailure", "overcurrent", "consumptionDrift", "dayBurning", "deviceOffline",
                  "fireRisk", "other"}
SEVERIDADES = {"informational", "low", "medium", "high", "critical"}

app = FastAPI(title="GE de analise - Smart Street Lighting",
              description="Motor de regras e analise do historico com LLM (FIWARE / NGSI-LD)",
              version="1.0")


def agora_iso():
    return datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def log(msg):
    print(f"{datetime.now().strftime('%H:%M:%S')} {msg}", flush=True)


# ------------------------------------------------------------------ Orion-LD (via PEP Proxy)
_token = {"valor": None}
_lock_token = threading.Lock()


def obter_token():
    if not (APP_ID and ORION_USUARIO):
        return None
    basic = base64.b64encode(f"{APP_ID}:{APP_SECRET}".encode()).decode()
    corpo = urllib.parse.urlencode({"grant_type": "password", "username": ORION_USUARIO,
                                    "password": ORION_SENHA}).encode()
    req = urllib.request.Request(f"{KEYROCK}/oauth2/token", data=corpo, method="POST", headers={
        "Authorization": f"Basic {basic}", "Content-Type": "application/x-www-form-urlencoded"})
    try:
        with urllib.request.urlopen(req, timeout=20) as resp:
            log(f"[seguranca] token obtido no Keyrock para {ORION_USUARIO}")
            return json.loads(resp.read())["access_token"]
    except Exception as erro:  # noqa: BLE001
        log(f"[seguranca] falha ao obter token: {erro}")
        return None


def orion(metodo, caminho, corpo=None, nova_tentativa=True):
    with _lock_token:
        if _token["valor"] is None:
            _token["valor"] = obter_token()
        token = _token["valor"]
    cab = {"Content-Type": "application/json", "Link": LINK, "NGSILD-Tenant": TENANT}
    if token:
        cab["X-Auth-Token"] = token
    dados = json.dumps(corpo).encode() if corpo is not None else None
    req = urllib.request.Request(f"{ORION}{caminho}", data=dados, method=metodo, headers=cab)
    try:
        with urllib.request.urlopen(req, timeout=20) as resp:
            texto = resp.read().decode()
            return resp.status, (json.loads(texto) if texto.strip()[:1] in ("{", "[") else {})
    except urllib.error.HTTPError as erro:
        if erro.code == 401 and nova_tentativa:
            with _lock_token:
                _token["valor"] = obter_token()
            return orion(metodo, caminho, corpo, nova_tentativa=False)
        return erro.code, erro.read().decode()
    except Exception as erro:  # noqa: BLE001
        return 0, str(erro)


def upsert(entidades):
    if not entidades:
        return True
    # options=update: mantem os atributos que nao vieram (ex.: encerrar um alerta so muda validTo)
    status, corpo = orion("POST", "/ngsi-ld/v1/entityOperations/upsert?options=update", entidades)
    ok = status in (201, 204) or (status == 207 and not corpo.get("errors"))
    if not ok:
        log(f"[orion] upsert falhou: HTTP {status} {str(corpo)[:300]}")
    return ok


def prop(valor, **extra):
    return {"type": "Property", "value": valor, **extra}


def data_hora(iso):
    return prop({"@type": "DateTime", "@value": iso})


def valor(entidade, nome):
    a = entidade.get(nome)
    if isinstance(a, dict):
        if "value" in a:
            return a["value"]
        if "object" in a:
            return a["object"]
    return a


# ------------------------------------------------------------------ comandos pelo IoT Agent (TASK-07 e 31)
acionamentos = {}       # id do alerta de incendio -> lista de postes acesos por ele
_lock_acion = threading.Lock()


def comando(poste_id, nome, valor=""):
    """Envia um comando NGSI-LD ao IoT Agent, que publica no MQTT /cmd do poste."""
    corpo = json.dumps({"type": "Property", "value": valor}).encode()
    req = urllib.request.Request(f"{IOTA}/ngsi-ld/v1/entities/{poste_id}/attrs/{nome}", data=corpo, method="PATCH",
                                 headers={"Content-Type": "application/json", "Link": LINK, "NGSILD-Tenant": TENANT,
                                          "fiware-service": TENANT, "fiware-servicepath": "/"})
    try:
        with urllib.request.urlopen(req, timeout=10) as resp:
            return 200 <= resp.status < 300
    except Exception as erro:  # noqa: BLE001
        log(f"[comando] {nome} para {poste_id} falhou: {erro}")
        return False


def postes_proximos(lon, lat):
    geo = urllib.parse.quote(f"near;maxDistance=={RAIO_ACENDIMENTO_M}")
    coords = urllib.parse.quote(json.dumps([lon, lat], separators=(",", ":")))
    status, lista = orion("GET", f"/ngsi-ld/v1/entities?type=Streetlight&georel={geo}&geometry=Point"
                                 f"&coordinates={coords}&attrs=location&options=keyValues&limit=100")
    if status != 200 or not isinstance(lista, list):
        log(f"[incendio] consulta geografica falhou: HTTP {status} {str(lista)[:200]}")
        return []
    return [e["id"] for e in lista]


def coordenadas(loc):
    try:
        lon, lat = loc["value"]["coordinates"][:2]
        return float(lon), float(lat)
    except (KeyError, TypeError, ValueError):
        return None


def acender_area(id_alerta, loc):
    """Acende em 100% os postes perto do foco. Devolve a lista de postes acionados."""
    with _lock_acion:
        if id_alerta in acionamentos:
            return acionamentos[id_alerta]
        acionamentos[id_alerta] = []
    c = coordenadas(loc) if loc else None
    if not c:
        return []
    postes = postes_proximos(*c)
    acesos = [p for p in postes if comando(p, "setDimming", 1.0)]
    with _lock_acion:
        acionamentos[id_alerta] = acesos
    if acesos:
        log(f"[incendio] {id_alerta}: postes acesos em 100% num raio de {RAIO_ACENDIMENTO_M} m: "
            + ", ".join(numero_poste(p) for p in acesos))
    return acesos


def apagar_area(id_alerta):
    """Devolve ao automatico os postes acesos por um alerta que acabou (se outro foco nao os usa)."""
    with _lock_acion:
        postes = acionamentos.pop(id_alerta, [])
        ainda = {p for lista in acionamentos.values() for p in lista}
    liberados = [p for p in postes if p not in ainda and comando(p, "auto")]
    if liberados:
        log(f"[incendio] {id_alerta} encerrado: postes de volta ao automatico: "
            + ", ".join(numero_poste(p) for p in liberados))


def tratar_alerta_externo(e):
    """Alertas de foco de calor (conector do INPE): acende a area ao abrir."""
    sub = valor(e, "subCategory")
    if sub not in ("forestFire", "buildingFire") or e["id"] in acionamentos:
        return
    acesos = acender_area(e["id"], localizacao(e))
    if acesos:
        dados = valor(e, "data") if isinstance(valor(e, "data"), dict) else {}
        upsert([{"id": e["id"], "type": "Alert",
                 "data": prop({**dados, "postesAcionados": [numero_poste(p) for p in acesos]})}])


def verificar_acionamentos():
    """Apaga a area de focos do INPE que deixaram de existir ou expiraram."""
    agora = agora_iso()
    for id_alerta in list(acionamentos):
        if ":SL" in id_alerta:       # alertas das regras sao encerrados pelas proprias regras
            continue
        status, a = orion("GET", f"/ngsi-ld/v1/entities/{id_alerta}?attrs=validTo&options=keyValues")
        fim = a.get("validTo") if status == 200 and isinstance(a, dict) else None
        fim = fim.get("@value") if isinstance(fim, dict) else fim
        if status == 404 or (fim and str(fim) < agora):
            apagar_area(id_alerta)


# ------------------------------------------------------------------ CrateDB
def sql(stmt, args=None):
    corpo = json.dumps({"stmt": stmt, "args": args or []}).encode()
    req = urllib.request.Request(f"{CRATE}/_sql", data=corpo, method="POST",
                                 headers={"Content-Type": "application/json"})
    try:
        with urllib.request.urlopen(req, timeout=30) as resp:
            r = json.loads(resp.read())
            return [dict(zip(r["cols"], linha)) for linha in r.get("rows", [])]
    except urllib.error.HTTPError as erro:
        msg = erro.read().decode()
        if "UnknownRelation" in msg or "RelationUnknown" in msg or "doesn't exist" in msg:
            return []
        raise RuntimeError(f"CrateDB: {msg[:300]}") from erro


def preparar_tabela_resumos():
    try:
        sql("""CREATE TABLE IF NOT EXISTS doc.analise_llm (
                 ts TIMESTAMP WITH TIME ZONE, periodo_horas INTEGER, modelo TEXT,
                 resumo TEXT, qtd_anomalias INTEGER, anomalias TEXT, recomendacoes TEXT)""")
    except Exception as erro:  # noqa: BLE001
        log(f"[crate] nao foi possivel criar doc.analise_llm: {erro}")


# ------------------------------------------------------------------ motor de regras (TASK-30)
alertas_abertos = {}        # id -> instante (iso) em que foi aberto
severidade_aberta = {}      # id -> severidade publicada (so republica se piorar)
radiacao_atual = {"w_m2": None, "quando": 0.0}
_lock_regras = threading.Lock()


def numero_poste(entity_id):
    return entity_id.split(":")[-1].replace("SL-", "")


def localizacao(entidade):
    loc = entidade.get("location")
    if isinstance(loc, dict) and loc.get("type") == "GeoProperty":
        return loc
    return None


def montar_alerta(id_alerta, sub, severidade, descricao, fonte, loc, dados, categoria="security"):
    with _lock_regras:
        aberto_em = alertas_abertos.setdefault(id_alerta, agora_iso())
    alerta = {
        "id": id_alerta, "type": "Alert",
        "category": prop(categoria), "subCategory": prop(sub), "severity": prop(severidade),
        "description": prop(descricao),
        "alertSource": {"type": "Relationship", "object": fonte},
        "dataProvider": prop("GE de analise - motor de regras"),
        "dateIssued": data_hora(aberto_em), "validFrom": data_hora(aberto_em),
        "validTo": data_hora((datetime.now(timezone.utc) + timedelta(days=365)).strftime("%Y-%m-%dT%H:%M:%SZ")),
        "data": prop({"origem": "ge-regras", **dados}),
    }
    if loc:
        alerta["location"] = loc
    return alerta


def encerrar_alerta(id_alerta):
    with _lock_regras:
        if id_alerta not in alertas_abertos:
            return None
        del alertas_abertos[id_alerta]
        severidade_aberta.pop(id_alerta, None)
    return {"id": id_alerta, "type": "Alert", "validTo": data_hora(agora_iso())}


def carregar_alertas_abertos():
    """Na partida, recupera os alertas das regras que continuam abertos (validTo no futuro)."""
    q = urllib.parse.quote('dataProvider=="GE de analise - motor de regras"')
    status, lista = orion("GET", f"/ngsi-ld/v1/entities?type=Alert&q={q}&attrs=validTo,dateIssued&options=keyValues&limit=1000")
    if status != 200 or not isinstance(lista, list):
        return
    limite = (datetime.now(timezone.utc) + timedelta(days=1)).strftime("%Y-%m-%dT%H:%M:%SZ")
    for a in lista:
        fim = a.get("validTo")
        fim = fim.get("@value") if isinstance(fim, dict) else fim
        ini = a.get("dateIssued")
        ini = ini.get("@value") if isinstance(ini, dict) else ini
        if fim and str(fim) > limite:
            alertas_abertos[a["id"]] = ini or agora_iso()
    log(f"[regras] {len(alertas_abertos)} alerta(s) das regras ainda abertos")


def atualizar_radiacao():
    """Radiacao solar atual (WeatherObserved), usada na regra 'aceso de dia'. Cache de 10 min."""
    if time.time() - radiacao_atual["quando"] < 600:
        return radiacao_atual["w_m2"]
    status, e = orion("GET", "/ngsi-ld/v1/entities/urn:ngsi-ld:WeatherObserved:Natal?attrs=solarRadiation&options=keyValues")
    radiacao_atual["quando"] = time.time()
    radiacao_atual["w_m2"] = e.get("solarRadiation") if status == 200 and isinstance(e, dict) else None
    return radiacao_atual["w_m2"]


def regras_poste(e):
    pid = e["id"]
    num = numero_poste(pid)
    estado = valor(e, "powerState")
    consumo = valor(e, "powerConsumption")
    corrente = valor(e, "current")
    loc = localizacao(e)
    saida = []

    def avaliar(sub, condicao, severidade, descricao, dados):
        id_alerta = f"urn:ngsi-ld:Alert:SL{num}-{sub}"
        if condicao:
            if id_alerta in alertas_abertos:   # ja aberto: nao republica a cada leitura
                return
            saida.append(montar_alerta(id_alerta, sub, severidade, descricao, pid, loc, dados))
        else:
            fim = encerrar_alerta(id_alerta)
            if fim:
                saida.append(fim)

    ligado = estado == "on"
    avaliar("lampFailure", ligado and consumo is not None and consumo < CONSUMO_MIN_W, "medium",
            f"Poste {num} ligado com consumo de {consumo} W: provavel lampada queimada.",
            {"powerConsumption": consumo, "limiteW": CONSUMO_MIN_W})
    avaliar("overcurrent", corrente is not None and corrente > CORRENTE_MAX_A, "high",
            f"Poste {num} com corrente de {corrente} A, acima do limite de {CORRENTE_MAX_A} A: risco no circuito.",
            {"current": corrente, "limiteA": CORRENTE_MAX_A})
    if REGRA_DIURNO:
        rad = atualizar_radiacao()
        avaliar("dayBurning", ligado and rad is not None and rad > RADIACAO_DIA, "low",
                f"Poste {num} aceso com radiacao solar de {rad} W/m2 (dia claro): desperdicio de energia.",
                {"solarRadiation": rad, "limiteWm2": RADIACAO_DIA})
    # Comunicacao voltou: encerra alerta de offline, se houver
    fim = encerrar_alerta(f"urn:ngsi-ld:Alert:SL{num}-deviceOffline")
    if fim:
        saida.append(fim)
    return saida


def regras_ambiente(e):
    sid = e["id"]
    num = numero_poste(sid)
    temp, co, pm25 = valor(e, "temperature"), valor(e, "co"), valor(e, "pm25")
    gatilhos = []
    if temp is not None and temp > TEMP_INCENDIO_C:
        gatilhos.append(f"temperatura {temp} C")
    if co is not None and co > CO_INCENDIO:
        gatilhos.append(f"CO {co} mg/m3")
    if pm25 is not None and pm25 > PM25_INCENDIO:
        gatilhos.append(f"PM2.5 {pm25} ug/m3")
    id_alerta = f"urn:ngsi-ld:Alert:SL{num}-fireRisk"
    if len(gatilhos) >= 2:   # dois indicadores juntos reduzem falso alarme
        severidade = "critical" if len(gatilhos) == 3 else "high"
        if id_alerta in alertas_abertos and (severidade == severidade_aberta.get(id_alerta) or severidade == "high"):
            return []   # ja aberto com esta severidade (ou mais grave)
        severidade_aberta[id_alerta] = severidade
        acesos = acender_area(id_alerta, localizacao(e))
        return [montar_alerta(
            id_alerta, "fireRisk", severidade,
            f"Possivel foco de incendio perto do poste {num}: " + ", ".join(gatilhos) + "."
            + (f" Postes acesos em 100%: {', '.join(numero_poste(p) for p in acesos)}." if acesos else ""),
            sid, localizacao(e), {"temperature": temp, "co": co, "pm25": pm25,
                                  "postesAcionados": [numero_poste(p) for p in acesos]},
            categoria="naturalDisaster")]
    fim = encerrar_alerta(id_alerta)
    if fim:
        apagar_area(id_alerta)
    return [fim] if fim else []


def processar_notificacao(entidades):
    alertas = []
    for e in entidades:
        tipo = e.get("type", "")
        if tipo.endswith("Streetlight"):
            alertas += regras_poste(e)
        elif tipo.endswith("AirQualityObserved"):
            alertas += regras_ambiente(e)
        elif tipo.endswith("Alert"):
            tratar_alerta_externo(e)
    if alertas and upsert(alertas):
        for a in alertas:
            if "description" in a:
                log(f"[regras] {a['id']} ({a['severity']['value']}): {a['description']['value']}")
            else:
                log(f"[regras] {a['id']} encerrado")


def verificar_offline():
    """Postes sem atualizacao ha mais de LIMITE_OFFLINE_S segundos viram alerta deviceOffline."""
    status, lista = orion("GET", "/ngsi-ld/v1/entities?type=Streetlight&attrs=powerState,location&limit=100")
    if status != 200 or not isinstance(lista, list):
        return
    limite = datetime.now(timezone.utc) - timedelta(seconds=LIMITE_OFFLINE_S)
    alertas = []
    for e in lista:
        obs = (e.get("powerState") or {}).get("observedAt")
        if not obs:
            continue
        quando = datetime.strptime(obs[:19], "%Y-%m-%dT%H:%M:%S").replace(tzinfo=timezone.utc)
        if quando < limite:
            num = numero_poste(e["id"])
            id_alerta = f"urn:ngsi-ld:Alert:SL{num}-deviceOffline"
            if id_alerta in alertas_abertos:
                continue
            minutos = int((datetime.now(timezone.utc) - quando).total_seconds() // 60)
            alertas.append(montar_alerta(
                id_alerta, "deviceOffline", "medium",
                f"Controlador do poste {num} sem enviar dados ha {minutos} min (ultima leitura {obs}).",
                e["id"], localizacao(e), {"ultimaLeitura": obs, "limiteSegundos": LIMITE_OFFLINE_S}))
    if alertas and upsert(alertas):
        for a in alertas:
            log(f"[regras] {a['id']}: {a['description']['value']}")


# ------------------------------------------------------------------ analise com LLM (TASK-15 e 16)
class PedidoAnalise(BaseModel):
    periodo_horas: int = Field(6, ge=1, le=168, description="Janela do historico analisado, em horas")
    poste: str | None = Field(None, description="Opcional: analisar so um poste (ex.: 003)")
    publicar_alertas: bool = Field(True, description="Publicar as anomalias como entidades Alert")


def estatisticas(periodo_horas, poste=None):
    desde = int((datetime.now(timezone.utc) - timedelta(hours=periodo_horas)).timestamp() * 1000)
    meio = int((datetime.now(timezone.utc) - timedelta(hours=periodo_horas / 2)).timestamp() * 1000)
    filtro, args = "time_index >= ?", [desde]
    if poste:
        filtro += " AND entity_id = ?"
        args.append(f"urn:ngsi-ld:Streetlight:{poste.zfill(3)}")
    postes = sql(f"""
        SELECT entity_id AS poste, count(*) AS leituras,
               avg(CASE WHEN powerstate = 'on' THEN 1.0 ELSE 0.0 END) * 100 AS pct_ligado,
               avg(CASE WHEN powerstate = 'on' THEN powerconsumption END) AS consumo_medio_ligado_w,
               max(powerconsumption) AS consumo_max_w,
               max("current") AS corrente_max_a,
               sum(CASE WHEN powerstate = 'on' AND powerconsumption < {CONSUMO_MIN_W} THEN 1 ELSE 0 END) AS leituras_ligado_sem_consumo,
               avg(CASE WHEN powerstate = 'on' AND time_index < ? THEN powerconsumption END) AS consumo_ligado_1a_metade_w,
               avg(CASE WHEN powerstate = 'on' AND time_index >= ? THEN powerconsumption END) AS consumo_ligado_2a_metade_w,
               max(time_index) AS ultima_leitura_ms
        FROM mtopeniot.etstreetlight WHERE {filtro}
        GROUP BY entity_id ORDER BY entity_id""", [meio, meio] + args)
    filtro_a, args_a = "time_index >= ?", [desde]
    if poste:
        filtro_a += " AND entity_id = ?"
        args_a.append(f"urn:ngsi-ld:AirQualityObserved:SL-{poste.zfill(3)}")
    ambiente = sql(f"""
        SELECT entity_id AS sensor, count(*) AS leituras,
               avg(temperature) AS temp_media_c, max(temperature) AS temp_max_c,
               max(co) AS co_max_mg_m3, max(pm25) AS pm25_max_ug_m3,
               min(relativehumidity) AS umidade_min
        FROM mtopeniot.etairqualityobserved WHERE {filtro_a}
        GROUP BY entity_id ORDER BY entity_id""", args_a)
    clima = sql("""SELECT temperature, relativehumidity, precipitation, solarradiation, windspeed, time_index
                   FROM mtopeniot.etweatherobserved ORDER BY time_index DESC LIMIT 1""")
    alertas = sql("""SELECT entity_id, max(severity) AS severidade, max(subcategory) AS tipo,
                            max(description) AS descricao, max(time_index) AS ultima_ms
                     FROM mtopeniot.etalert WHERE time_index >= ?
                     GROUP BY entity_id ORDER BY ultima_ms DESC LIMIT 30""", [desde])
    for linha in postes + ambiente + clima:   # arredonda em Python (o round do CrateDB 4.5 nao aceita casas)
        for k, v in list(linha.items()):
            if isinstance(v, float):
                linha[k] = round(v, 2)
    for p in postes:
        p["ultima_leitura"] = datetime.fromtimestamp(p.pop("ultima_leitura_ms") / 1000, timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    if clima:
        clima[0]["observado_em"] = datetime.fromtimestamp(clima[0].pop("time_index") / 1000, timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    for a in alertas:
        a["ultima"] = datetime.fromtimestamp(a.pop("ultima_ms") / 1000, timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    return {"periodo_horas": periodo_horas, "gerado_em": agora_iso(), "postes": postes,
            "sensores_ambientais": ambiente, "clima_atual": clima[0] if clima else None,
            "alertas_recentes": alertas}


PROMPT_SISTEMA = f"""Voce e o analista de operacao da iluminacao publica inteligente do campus da UFRN (Natal/RN).
Recebe estatisticas do historico de 10 postes (Streetlight), dos sensores ambientais de cada poste
(AirQualityObserved), do clima atual e dos alertas recentes ja gerados pelo motor de regras.

Referencias de operacao normal:
- Luminaria LED de ~80 W com luz em 100% (~48 W em 60%); corrente nominal ~0,36 A em 220 V.
- Postes acendem das 17:40 as 05:20 (horario de Natal); de dia devem ficar desligados.
- Ar limpo: PM2.5 abaixo de 12 ug/m3, CO abaixo de 1 mg/m3; temperatura entre 24 e 31 C.

Tarefa: identifique anomalias, explique a causa provavel em linguagem simples e recomende uma acao
para a equipe de manutencao. Considere tendencias (ex.: consumo da 2a metade do periodo bem maior que
o da 1a = degradacao), combinacoes (fumaca + calor + umidade baixa = risco de incendio) e o clima.
Nao invente dados que nao estejam nas estatisticas. Se nao houver anomalias, diga isso no resumo.

Responda SOMENTE com um objeto JSON neste formato:
{{
  "resumo": "2 a 4 frases sobre a situacao geral do periodo",
  "anomalias": [
    {{"poste": "003", "tipo": um de {sorted(TIPOS_ANOMALIA)},
      "severidade": um de {sorted(SEVERIDADES)},
      "descricao": "o que foi observado, com os numeros",
      "recomendacao": "acao recomendada"}}
  ],
  "recomendacoes_gerais": ["..."]
}}"""


def chamar_llm(dados):
    if not LLM_API_KEY:
        raise HTTPException(503, "LLM_API_KEY nao configurada no .env")
    corpo = {
        "model": LLM_MODEL, "temperature": 0.2,
        "response_format": {"type": "json_object"},
        "messages": [{"role": "system", "content": PROMPT_SISTEMA},
                     {"role": "user", "content": "Estatisticas do periodo:\n" + json.dumps(dados, ensure_ascii=False, default=str)}],
    }
    req = urllib.request.Request(f"{LLM_BASE_URL}/chat/completions", data=json.dumps(corpo).encode(), method="POST",
                                 headers={"Content-Type": "application/json", "Authorization": f"Bearer {LLM_API_KEY}"})
    try:
        with urllib.request.urlopen(req, timeout=120) as resp:
            r = json.loads(resp.read())
    except urllib.error.HTTPError as erro:
        raise HTTPException(502, f"LLM respondeu HTTP {erro.code}: {erro.read().decode()[:300]}") from erro
    texto = r["choices"][0]["message"]["content"].strip()
    if texto.startswith("```"):
        texto = texto.strip("`").removeprefix("json").strip()
    return json.loads(texto)


def validar_resposta(bruta):
    """Garante o formato esperado; descarta anomalias invalidas em vez de confiar cegamente na LLM."""
    resumo = str(bruta.get("resumo", "")).strip() or "(a LLM nao devolveu resumo)"
    anomalias, descartadas = [], 0
    for a in bruta.get("anomalias", []) or []:
        try:
            poste = str(a["poste"]).replace("SL-", "").split(":")[-1].zfill(3)
            tipo = a["tipo"] if a.get("tipo") in TIPOS_ANOMALIA else "other"
            sev = a["severidade"] if a.get("severidade") in SEVERIDADES else "medium"
            if not (poste.isdigit() and 1 <= int(poste) <= 99):
                raise ValueError(poste)
            anomalias.append({"poste": poste, "tipo": tipo, "severidade": sev,
                              "descricao": str(a.get("descricao", "")).strip(),
                              "recomendacao": str(a.get("recomendacao", "")).strip()})
        except (KeyError, TypeError, ValueError):
            descartadas += 1
    gerais = [str(x) for x in (bruta.get("recomendacoes_gerais") or [])][:5]
    return resumo, anomalias, gerais, descartadas


def executar_analise(pedido: PedidoAnalise):
    inicio = time.time()
    dados = estatisticas(pedido.periodo_horas, pedido.poste)
    if not dados["postes"]:
        raise HTTPException(404, "Sem historico de postes no periodo pedido")
    resumo, anomalias, gerais, descartadas = validar_resposta(chamar_llm(dados))
    agora = agora_iso()
    alertas = []
    if pedido.publicar_alertas:
        for a in anomalias:
            alertas.append({
                "id": f"urn:ngsi-ld:Alert:LLM-SL{a['poste']}-{a['tipo']}", "type": "Alert",
                "category": prop("naturalDisaster" if a["tipo"] == "fireRisk" else "security"),
                "subCategory": prop(a["tipo"]), "severity": prop(a["severidade"]),
                "description": prop(f"{a['descricao']} Recomendacao: {a['recomendacao']}"),
                "alertSource": {"type": "Relationship", "object": f"urn:ngsi-ld:Streetlight:{a['poste']}"},
                "dataProvider": prop(f"GE de analise - LLM ({LLM_MODEL})"),
                "dateIssued": data_hora(agora), "validFrom": data_hora(agora),
                "validTo": data_hora((datetime.now(timezone.utc) + timedelta(hours=pedido.periodo_horas)).strftime("%Y-%m-%dT%H:%M:%SZ")),
                "data": prop({"origem": "ge-llm", "periodoHoras": pedido.periodo_horas,
                              "recomendacao": a["recomendacao"]}),
            })
        upsert(alertas)
    try:
        sql("""INSERT INTO doc.analise_llm (ts, periodo_horas, modelo, resumo, qtd_anomalias, anomalias, recomendacoes)
               VALUES (?, ?, ?, ?, ?, ?, ?)""",
            [agora, pedido.periodo_horas, LLM_MODEL, resumo, len(anomalias),
             json.dumps(anomalias, ensure_ascii=False), json.dumps(gerais, ensure_ascii=False)])
    except Exception as erro:  # noqa: BLE001
        log(f"[crate] falha ao gravar resumo: {erro}")
    segundos = round(time.time() - inicio, 1)
    log(f"[llm] analise de {pedido.periodo_horas} h em {segundos} s: {len(anomalias)} anomalia(s), "
        f"{len(alertas)} alerta(s) publicados, {descartadas} descartada(s)")
    return {"modelo": LLM_MODEL, "periodo_horas": pedido.periodo_horas, "segundos": segundos,
            "resumo": resumo, "anomalias": anomalias, "recomendacoes_gerais": gerais,
            "alertas_publicados": [a["id"] for a in alertas], "anomalias_descartadas": descartadas}


# ------------------------------------------------------------------ rotas
@app.get("/health")
def health():
    return {"status": "ok", "modelo": LLM_MODEL, "llm_configurada": bool(LLM_API_KEY),
            "alertas_abertos_pelas_regras": len(alertas_abertos)}


@app.post("/notify", summary="Recebe notificacoes do Orion-LD e aplica o motor de regras")
async def notify(request: Request):
    corpo = await request.json()
    entidades = corpo.get("data", []) if isinstance(corpo, dict) else []
    await asyncio.to_thread(processar_notificacao, entidades)
    return {"recebidas": len(entidades)}


@app.post("/analyze", summary="Analisa o historico com a LLM e publica as anomalias como Alert")
async def analyze(pedido: PedidoAnalise | None = None):
    return await asyncio.to_thread(executar_analise, pedido or PedidoAnalise())


@app.get("/estatisticas", summary="Mostra os dados que seriam enviados a LLM (sem chamar a LLM)")
async def ver_estatisticas(periodo_horas: int = 6, poste: str | None = None):
    return await asyncio.to_thread(estatisticas, periodo_horas, poste)


# ------------------------------------------------------------------ tarefas periodicas
async def laco_offline():
    while True:
        await asyncio.sleep(INTERVALO_OFFLINE)
        try:
            await asyncio.to_thread(verificar_offline)
            await asyncio.to_thread(verificar_acionamentos)
        except Exception as erro:  # noqa: BLE001
            log(f"[regras] falha na verificacao de offline: {erro}")


async def laco_analise():
    while INTERVALO_ANALISE > 0:
        await asyncio.sleep(INTERVALO_ANALISE)
        try:
            await asyncio.to_thread(executar_analise, PedidoAnalise())
        except Exception as erro:  # noqa: BLE001
            log(f"[llm] analise periodica falhou: {erro}")


@app.on_event("startup")
async def iniciar():
    await asyncio.to_thread(preparar_tabela_resumos)
    await asyncio.to_thread(carregar_alertas_abertos)
    asyncio.create_task(laco_offline())
    asyncio.create_task(laco_analise())
    log(f"[inicio] LLM {LLM_MODEL} ({'configurada' if LLM_API_KEY else 'SEM CHAVE'}); analise periodica "
        f"{'a cada ' + str(INTERVALO_ANALISE) + ' s' if INTERVALO_ANALISE else 'desligada'}; "
        f"regra 'aceso de dia' {'ligada' if REGRA_DIURNO else 'desligada'}")
