"""
Conector de dados abertos (TASK-08 e TASK-29).

1) Clima (TASK-08) - a cada INTERVALO_CLIMA segundos:
   busca a ultima observacao da estacao automatica do INMET em Natal (A304) e atualiza a
   entidade urn:ngsi-ld:WeatherObserved:Natal no Orion-LD. Se a API do INMET nao responder,
   usa o Open-Meteo como reserva; o atributo dataProvider registra a fonte usada.

2) Focos de calor (TASK-29) - a cada INTERVALO_FOCOS segundos:
   le o arquivo mais recente de focos do Programa Queimadas do INPE (CSV de 10 minutos),
   filtra os focos a ate RAIO_KM do campus e publica cada um como entidade Alert
   (category naturalDisaster, subCategory forestFire), ligada ao poste mais proximo.
   Focos do arquivo config/focos-simulados.json entram do mesmo jeito (modo simulado).

Todas as escritas usam upsert, entao rodar de novo nao duplica entidades.

Seguranca (TASK-13): o conector fala com o Orion-LD pelo PEP Proxy, com um token OAuth2
do Keyrock (usuario com papel Operador). O token e renovado quando expira.
"""

import base64
import csv
import io
import json
import math
import os
import time
import urllib.error
import urllib.parse
import urllib.request
from datetime import datetime, timedelta, timezone

ORION = os.getenv("ORION_URL", "http://pep-proxy:1027")
KEYROCK = os.getenv("KEYROCK_URL", "http://keyrock:3005")
APP_ID = os.getenv("KEYROCK_APP_ID", "")
APP_SECRET = os.getenv("KEYROCK_CLIENT_SECRET", "")
ORION_USUARIO = os.getenv("ORION_USUARIO", "")
ORION_SENHA = os.getenv("ORION_SENHA", "")
TENANT = os.getenv("TENANT", "openiot")
CONTEXTO = os.getenv("CONTEXTO", "http://ld-context/ngsi-context.jsonld")
LAT = float(os.getenv("LAT_CAMPUS", "-5.8428"))
LON = float(os.getenv("LON_CAMPUS", "-35.1987"))
RAIO_KM = float(os.getenv("RAIO_KM", "10"))
INTERVALO_CLIMA = int(os.getenv("INTERVALO_CLIMA", "3600"))
INTERVALO_FOCOS = int(os.getenv("INTERVALO_FOCOS", "600"))
INMET_ESTACAO = os.getenv("INMET_ESTACAO", "A304")
INMET_TOKEN = os.getenv("INMET_TOKEN", "").strip()
INPE_URL = os.getenv("INPE_URL", "https://dataserver-coids.inpe.br/queimadas/queimadas/focos/csv/10min")
ARQ_SIMULADOS = os.getenv("ARQ_SIMULADOS", "/app/config/focos-simulados.json")

LINK = f'<{CONTEXTO}>; rel="http://www.w3.org/ns/json-ld#context"; type="application/ld+json"'


def log(msg):
    print(f"{datetime.now().strftime('%H:%M:%S')} {msg}", flush=True)


def http_get(url, timeout=20):
    req = urllib.request.Request(url, headers={"User-Agent": "smart-street-lighting/1.0"})
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        return resp.read()


_token = {"valor": None}


def obter_token():
    """Token OAuth2 (grant password) do Keyrock para o usuario do conector."""
    if not (APP_ID and ORION_USUARIO):
        return None
    basic = base64.b64encode(f"{APP_ID}:{APP_SECRET}".encode()).decode()
    corpo = urllib.parse.urlencode({"grant_type": "password", "username": ORION_USUARIO,
                                    "password": ORION_SENHA}).encode()
    req = urllib.request.Request(f"{KEYROCK}/oauth2/token", data=corpo, method="POST", headers={
        "Authorization": f"Basic {basic}", "Content-Type": "application/x-www-form-urlencoded"})
    try:
        with urllib.request.urlopen(req, timeout=20) as resp:
            token = json.loads(resp.read())["access_token"]
            log(f"[seguranca] token obtido no Keyrock para {ORION_USUARIO}")
            return token
    except Exception as erro:  # noqa: BLE001
        log(f"[seguranca] falha ao obter token no Keyrock: {erro}")
        return None


def orion(metodo, caminho, corpo=None, nova_tentativa=True):
    if _token["valor"] is None:
        _token["valor"] = obter_token()
    dados = json.dumps(corpo).encode() if corpo is not None else None
    cabecalhos = {"Content-Type": "application/json", "Link": LINK, "NGSILD-Tenant": TENANT}
    if _token["valor"]:
        cabecalhos["X-Auth-Token"] = _token["valor"]
    req = urllib.request.Request(f"{ORION}{caminho}", data=dados, method=metodo, headers=cabecalhos)
    try:
        with urllib.request.urlopen(req, timeout=20) as resp:
            texto = resp.read().decode() or "{}"
            return resp.status, json.loads(texto) if texto.strip().startswith(("{", "[")) else {}
    except urllib.error.HTTPError as erro:
        if erro.code == 401 and nova_tentativa:  # token expirado: renova e tenta de novo
            _token["valor"] = obter_token()
            return orion(metodo, caminho, corpo, nova_tentativa=False)
        return erro.code, erro.read().decode()


def upsert(entidades):
    status, corpo = orion("POST", "/ngsi-ld/v1/entityOperations/upsert", entidades)
    if status not in (201, 204, 207) or (status == 207 and corpo.get("errors")):
        log(f"[orion] upsert falhou: HTTP {status} {corpo}")
        return False
    return True


def prop(valor, unidade=None, quando=None):
    p = {"type": "Property", "value": valor}
    if unidade:
        p["unitCode"] = unidade
    if quando:
        p["observedAt"] = quando
    return p


def data_hora(iso):
    return {"type": "Property", "value": {"@type": "DateTime", "@value": iso}}


# ---------------------------------------------------------------- clima (TASK-08)

def numero(v):
    try:
        return None if v in (None, "") else float(v)
    except (TypeError, ValueError):
        return None


def clima_inmet():
    hoje = datetime.now(timezone.utc).date()
    ontem = hoje - timedelta(days=1)
    if INMET_TOKEN:
        url = f"https://apitempo.inmet.gov.br/token/estacao/{ontem}/{hoje}/{INMET_ESTACAO}/{INMET_TOKEN}"
    else:
        url = f"https://apitempo.inmet.gov.br/estacao/{ontem}/{hoje}/{INMET_ESTACAO}"
    registros = json.loads(http_get(url))
    validos = [r for r in registros if numero(r.get("TEM_INS")) is not None]
    if not validos:
        raise ValueError("INMET sem observacoes validas")
    r = validos[-1]
    hora = str(r.get("HR_MEDICAO", "0000")).zfill(4)
    quando = f"{r['DT_MEDICAO']}T{hora[:2]}:{hora[2:]}:00Z"
    rad = numero(r.get("RAD_GLO"))
    return {
        "fonte": f"INMET (estacao {INMET_ESTACAO})",
        "quando": quando,
        "temperature": numero(r.get("TEM_INS")),
        "relativeHumidity": None if numero(r.get("UMD_INS")) is None else numero(r.get("UMD_INS")) / 100,
        "precipitation": numero(r.get("CHUVA")),
        "solarRadiation": None if rad is None else max(0.0, rad / 3.6),  # kJ/m2 na hora -> W/m2 medio
        "windSpeed": numero(r.get("VEN_VEL")),
        "atmosphericPressure": numero(r.get("PRE_INS")),
        "lat": numero(r.get("VL_LATITUDE")) or LAT,
        "lon": numero(r.get("VL_LONGITUDE")) or LON,
    }


def clima_open_meteo():
    url = ("https://api.open-meteo.com/v1/forecast?latitude={:.4f}&longitude={:.4f}"
           "&current=temperature_2m,relative_humidity_2m,precipitation,shortwave_radiation,"
           "wind_speed_10m,surface_pressure&wind_speed_unit=ms&timezone=UTC").format(LAT, LON)
    c = json.loads(http_get(url))["current"]
    return {
        "fonte": "Open-Meteo (reserva)",
        "quando": c["time"] + ":00Z",
        "temperature": c.get("temperature_2m"),
        "relativeHumidity": None if c.get("relative_humidity_2m") is None else c["relative_humidity_2m"] / 100,
        "precipitation": c.get("precipitation"),
        "solarRadiation": c.get("shortwave_radiation"),
        "windSpeed": c.get("wind_speed_10m"),
        "atmosphericPressure": c.get("surface_pressure"),
        "lat": LAT, "lon": LON,
    }


def atualizar_clima():
    try:
        obs = clima_inmet()
    except Exception as erro:  # noqa: BLE001 - qualquer falha do INMET aciona a reserva
        log(f"[clima] INMET indisponivel ({erro}); usando Open-Meteo")
        try:
            obs = clima_open_meteo()
        except Exception as erro2:  # noqa: BLE001
            log(f"[clima] Open-Meteo tambem falhou: {erro2}")
            return
    q = obs["quando"]
    entidade = {
        "id": "urn:ngsi-ld:WeatherObserved:Natal",
        "type": "WeatherObserved",
        "name": prop("Condicoes meteorologicas - Natal/RN"),
        "dataProvider": prop(obs["fonte"]),
        "dateObserved": data_hora(q),
        "location": {"type": "GeoProperty", "value": {"type": "Point", "coordinates": [obs["lon"], obs["lat"]]}},
    }
    unidades = {"temperature": "CEL", "precipitation": "MMT", "solarRadiation": "D54",
                "windSpeed": "MTS", "atmosphericPressure": "A97", "relativeHumidity": None}
    for nome, unidade in unidades.items():
        if obs.get(nome) is not None:
            entidade[nome] = prop(round(obs[nome], 2), unidade, q)
    if upsert([entidade]):
        log(f"[clima] {obs['fonte']} {q}: {obs.get('temperature')} C, umidade {obs.get('relativeHumidity')}, "
            f"chuva {obs.get('precipitation')} mm, radiacao {obs.get('solarRadiation')}")


# ---------------------------------------------------------------- focos de calor (TASK-29)

def distancia_km(lat1, lon1, lat2, lon2):
    r = 6371.0
    p1, p2 = math.radians(lat1), math.radians(lat2)
    dp, dl = p2 - p1, math.radians(lon2 - lon1)
    a = math.sin(dp / 2) ** 2 + math.cos(p1) * math.cos(p2) * math.sin(dl / 2) ** 2
    return 2 * r * math.asin(math.sqrt(a))


def focos_inpe():
    """Le o arquivo de 10 minutos mais recente disponivel (tenta ate 1 hora para tras)."""
    agora = datetime.now(timezone.utc)
    base = agora.replace(minute=agora.minute - agora.minute % 10, second=0, microsecond=0)
    for passo in range(0, 7):
        t = base - timedelta(minutes=10 * passo)
        nome = f"focos_10min_{t:%Y%m%d_%H%M}.csv"
        try:
            texto = http_get(f"{INPE_URL}/{nome}").decode("utf-8", "replace")
        except urllib.error.HTTPError as erro:
            if erro.code == 404:
                continue
            raise
        focos = []
        for linha in csv.DictReader(io.StringIO(texto)):
            try:
                focos.append({"lat": float(linha["lat"]), "lon": float(linha["lon"]),
                              "satelite": linha.get("satelite", "").strip(),
                              "data": linha.get("data", "").strip()})
            except (KeyError, ValueError):
                continue
        return nome, focos
    return None, []


def focos_simulados():
    try:
        with open(ARQ_SIMULADOS, encoding="utf-8-sig") as f:
            lista = json.load(f).get("focos", [])
    except (OSError, ValueError):
        return []
    agora = datetime.now(timezone.utc).strftime("%Y-%m-%d %H:%M:%S")
    return [{"lat": float(x["lat"]), "lon": float(x["lon"]), "satelite": "SIMULADO",
             "data": x.get("data") or agora} for x in lista if "lat" in x and "lon" in x]


def postes():
    status, lista = orion("GET", "/ngsi-ld/v1/entities?type=Streetlight&attrs=location&options=keyValues&limit=100")
    if status != 200 or not isinstance(lista, list):
        return []
    saida = []
    for e in lista:
        try:
            lon, lat = e["location"]["coordinates"]
            saida.append((e["id"], lat, lon))
        except (KeyError, TypeError, ValueError):
            continue
    return saida


def atualizar_focos():
    try:
        arquivo, reais = focos_inpe()
        if arquivo:
            log(f"[focos] INPE {arquivo}: {len(reais)} foco(s) no Brasil")
        else:
            log("[focos] INPE: nenhum arquivo da ultima hora encontrado")
    except Exception as erro:  # noqa: BLE001
        log(f"[focos] INPE indisponivel: {erro}")
        reais = []
    simulados = focos_simulados()
    lista_postes = postes()
    alertas = []
    for foco in reais + simulados:
        dist = distancia_km(LAT, LON, foco["lat"], foco["lon"])
        if dist > RAIO_KM:
            continue
        perto = min(lista_postes, key=lambda p: distancia_km(foco["lat"], foco["lon"], p[1], p[2]), default=None)
        dist_poste = distancia_km(foco["lat"], foco["lon"], perto[1], perto[2]) if perto else None
        try:
            quando = datetime.strptime(foco["data"], "%Y-%m-%d %H:%M:%S").replace(tzinfo=timezone.utc)
        except ValueError:
            quando = datetime.now(timezone.utc)
        chave = f"{foco['lat']:.4f}_{foco['lon']:.4f}_{quando:%Y%m%dT%H%M}".replace("-", "m").replace(".", "p")
        severidade = "high" if (dist_poste is not None and dist_poste <= 0.5) else "medium"
        simulado = foco["satelite"] == "SIMULADO"
        alerta = {
            "id": f"urn:ngsi-ld:Alert:INPE-{chave}",
            "type": "Alert",
            "category": prop("naturalDisaster"),
            "subCategory": prop("forestFire"),
            "severity": prop(severidade),
            "description": prop(
                f"Foco de calor {'SIMULADO ' if simulado else ''}detectado pelo satelite {foco['satelite']} "
                f"a {dist:.1f} km do campus"
                + (f" e a {dist_poste * 1000:.0f} m do poste {perto[0].split(':')[-1]}." if perto else ".")),
            "dataProvider": prop("INPE - Programa Queimadas" + (" (simulado)" if simulado else "")),
            "dateIssued": data_hora(quando.strftime("%Y-%m-%dT%H:%M:%SZ")),
            "validFrom": data_hora(quando.strftime("%Y-%m-%dT%H:%M:%SZ")),
            "validTo": data_hora((quando + timedelta(hours=24)).strftime("%Y-%m-%dT%H:%M:%SZ")),
            "location": {"type": "GeoProperty", "value": {"type": "Point", "coordinates": [foco["lon"], foco["lat"]]}},
            "data": prop({k: v for k, v in {
                "origem": "inpe-simulado" if simulado else "inpe", "satelite": foco["satelite"],
                "distanciaCampusKm": round(dist, 2),
                "distanciaPosteM": None if dist_poste is None else round(dist_poste * 1000)}.items()
                if v is not None}),
        }
        if perto:
            alerta["alertSource"] = {"type": "Relationship", "object": perto[0]}
        alertas.append(alerta)
    if alertas and upsert(alertas):
        for a in alertas:
            log(f"[focos] alerta {a['id']} ({a['severity']['value']}): {a['description']['value']}")
    elif not alertas:
        log(f"[focos] nenhum foco a ate {RAIO_KM:.0f} km do campus")


def main():
    log(f"[inicio] Orion {ORION} tenant {TENANT}; clima a cada {INTERVALO_CLIMA}s, focos a cada {INTERVALO_FOCOS}s, "
        f"raio {RAIO_KM} km")
    proximo_clima = proximo_focos = 0.0
    mtime_sim = None
    while True:
        agora = time.time()
        try:
            mtime = os.path.getmtime(ARQ_SIMULADOS)
        except OSError:
            mtime = None
        if mtime != mtime_sim:  # foco simulado novo: processa na hora
            mtime_sim = mtime
            proximo_focos = 0.0
        if agora >= proximo_clima:
            atualizar_clima()
            proximo_clima = agora + INTERVALO_CLIMA
        if agora >= proximo_focos:
            atualizar_focos()
            proximo_focos = agora + INTERVALO_FOCOS
        time.sleep(5)


if __name__ == "__main__":
    main()
