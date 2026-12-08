"""
Simulador dos postes e sensores ambientais (TASK-06 e TASK-28).

Publica, a cada INTERVALO segundos, uma leitura de cada poste (slNNN) e de cada sensor
ambiental (slNNN-amb) no Mosquitto, no formato que o IoT Agent JSON espera:

    /json/<APIKEY>/slNNN/attrs      {"p":"on","l":1.0,"w":80.2,"c":0.36,"v":220.4,"s":"ok"}
    /json/<APIKEY>/slNNN-amb/attrs  {"t":27.1,"h":0.74,"co":0.3,"pm25":9,"pm10":17,"q":"good"}

Ciclo dia/noite: os postes acendem ao anoitecer (17:40) e apagam ao amanhecer (05:20),
com dimerizacao a 60% entre 23:00 e 05:20.

Cenarios (arquivo config/cenarios.json, relido a cada ciclo, sem reiniciar o contêiner):
    lampada        lampada queimada: ligado, mas consumo e corrente perto de zero
    sobrecorrente  corrente cerca de 3x a nominal
    diurno         poste continua aceso durante o dia
    consumo        consumo cresce aos poucos (desgaste / falha no driver)
    offline        o controlador para de enviar dados
    incendio       temperatura, CO e PM2.5 sobem no poste e, com metade da intensidade, nos vizinhos

O campo "hora" do arquivo (ex.: "20:00") fixa o relogio simulado, util para demonstrar a noite
durante o dia. Com "hora": null, vale a hora real de Natal.

Comandos (TASK-07): o simulador assina /<APIKEY>/slNNN/cmd (topico onde o IoT Agent publica) e
obedece a switchOn, switchOff, setDimming (0 a 1) e auto (volta ao ciclo dia/noite). A resposta vai
para /<APIKEY>/slNNN/cmdexe e a nova leitura e publicada na hora.
"""

import json
import math
import os
import random
import time
from datetime import datetime
from zoneinfo import ZoneInfo

import paho.mqtt.client as mqtt

MQTT_HOST = os.getenv("MQTT_HOST", "mosquitto")
MQTT_PORT = int(os.getenv("MQTT_PORT", "1883"))
APIKEY = os.getenv("APIKEY", "ssl2026")
INTERVALO = float(os.getenv("INTERVALO", "15"))
NUM_POSTES = int(os.getenv("NUM_POSTES", "10"))
POSTES_POR_GRUPO = int(os.getenv("POSTES_POR_GRUPO", "5"))
ARQ_CENARIOS = os.getenv("ARQ_CENARIOS", "/app/config/cenarios.json")
FUSO = ZoneInfo(os.getenv("FUSO", "America/Sao_Paulo"))

POTENCIA_NOMINAL = 80.0  # W (luminaria LED)
TENSAO = 220.0           # V
ANOITECER = 17 + 40 / 60
AMANHECER = 5 + 20 / 60
INICIO_ECONOMIA = 23.0   # dimerizacao a 60%

comandos_ativos = {}      # poste -> {"estado": "on"/"off", "nivel": 0..1} enquanto houver comando manual

TIPOS = {"lampada", "sobrecorrente", "diurno", "consumo", "offline", "incendio"}

postes = [f"{n:03d}" for n in range(1, NUM_POSTES + 1)]
inicio_cenario = {}       # (tipo, poste) -> instante em que o cenario foi visto pela primeira vez
mtime_cenarios = None
config = {"hora": None, "cenarios": []}


def carregar_cenarios():
    """Rele o arquivo de cenarios se ele mudou. Erros de leitura mantem a configuracao anterior."""
    global mtime_cenarios, config
    try:
        mtime = os.path.getmtime(ARQ_CENARIOS)
    except OSError:
        return
    if mtime == mtime_cenarios:
        return
    try:
        with open(ARQ_CENARIOS, encoding="utf-8-sig") as f:
            novo = json.load(f)
    except (OSError, ValueError) as erro:
        print(f"[aviso] nao foi possivel ler {ARQ_CENARIOS}: {erro}", flush=True)
        return
    mtime_cenarios = mtime
    validos = []
    for c in novo.get("cenarios", []):
        tipo, poste = c.get("tipo"), str(c.get("poste", "")).zfill(3)
        if tipo in TIPOS and poste in postes:
            validos.append((tipo, poste))
        else:
            print(f"[aviso] cenario ignorado: {c}", flush=True)
    agora = time.time()
    for chave in validos:
        inicio_cenario.setdefault(chave, agora)
    for chave in list(inicio_cenario):
        if chave not in validos:
            del inicio_cenario[chave]
    config = {"hora": novo.get("hora"), "cenarios": validos}
    print(f"[cenarios] hora={config['hora'] or 'real'} ativos={validos or 'nenhum'}", flush=True)


def hora_simulada():
    """Hora do dia (0-24, fracionaria) usada no ciclo dia/noite."""
    fixa = config.get("hora")
    if fixa:
        try:
            h, m = fixa.split(":")
            return int(h) + int(m) / 60
        except ValueError:
            pass
    agora = datetime.now(FUSO)
    return agora.hour + agora.minute / 60 + agora.second / 3600


def ativo(tipo, poste):
    return (tipo, poste) in inicio_cenario


def minutos_ativo(tipo, poste):
    return (time.time() - inicio_cenario[(tipo, poste)]) / 60


def vizinhos(poste):
    """Postes adjacentes no mesmo grupo (001-005 no G01, 006-010 no G02)."""
    n = int(poste)
    grupo = (n - 1) // POSTES_POR_GRUPO
    return [f"{v:03d}" for v in (n - 1, n + 1)
            if 1 <= v <= NUM_POSTES and (v - 1) // POSTES_POR_GRUPO == grupo]


def intensidade_incendio(poste):
    """0 a 1: quanto o incendio afeta o sensor deste poste (sobe em ~3 min)."""
    nivel = 0.0
    for (tipo, p), _ in inicio_cenario.items():
        if tipo != "incendio":
            continue
        rampa = min(1.0, minutos_ativo("incendio", p) / 3)
        if p == poste:
            nivel = max(nivel, rampa)
        elif poste in vizinhos(p):
            nivel = max(nivel, 0.5 * rampa)
    return nivel


def leitura_poste(poste, hora):
    noite = hora >= ANOITECER or hora < AMANHECER
    ligado = noite or ativo("diurno", poste)
    manual = comandos_ativos.get(poste)
    if manual:
        ligado = manual["estado"] == "on"
    if not ligado:
        return {"p": "off", "l": 0, "w": 0, "c": 0, "v": round(TENSAO + random.uniform(-3, 3), 1), "s": "ok"}

    nivel = 0.6 if (noite and (hora >= INICIO_ECONOMIA or hora < AMANHECER)) else 1.0
    if manual and manual.get("nivel") is not None:
        nivel = manual["nivel"]
    potencia = POTENCIA_NOMINAL * nivel * random.uniform(0.97, 1.03)
    if ativo("consumo", poste):
        potencia *= 1 + min(0.8, 0.02 * minutos_ativo("consumo", poste) * 4)  # +8%/min, ate +80%
    tensao = TENSAO + random.uniform(-3, 3)
    corrente = potencia / tensao
    if ativo("sobrecorrente", poste):
        corrente *= random.uniform(2.8, 3.2)
        potencia = corrente * tensao * 0.9
    if ativo("lampada", poste):
        potencia = random.uniform(0.1, 0.6)
        corrente = potencia / tensao
    return {"p": "on", "l": nivel, "w": round(potencia, 1), "c": round(corrente, 3),
            "v": round(tensao, 1), "s": "ok"}


def nivel_qualidade(pm25):
    for limite, nome in ((12, "good"), (35, "moderate"), (55, "unhealthyForSensitiveGroups"),
                         (150, "unhealthy"), (250, "veryUnhealthy")):
        if pm25 <= limite:
            return nome
    return "hazardous"


def leitura_ambiente(poste, hora):
    # Temperatura: minimo ~24 C as 5h, maximo ~31 C as 14h
    temp = 27.5 + 3.5 * math.sin((hora - 8) / 24 * 2 * math.pi) + random.uniform(-0.4, 0.4)
    umid = 0.72 - 0.10 * math.sin((hora - 8) / 24 * 2 * math.pi) + random.uniform(-0.02, 0.02)
    co = random.uniform(0.2, 0.5)
    pm25 = random.uniform(5, 11)  # abaixo de 12 = qualidade "good"
    pm10 = pm25 + random.uniform(6, 10)

    fogo = intensidade_incendio(poste)
    if fogo > 0:
        temp += 28 * fogo
        umid -= 0.40 * fogo
        co += 18 * fogo
        pm25 += 240 * fogo
        pm10 += 300 * fogo

    umid = max(0.1, min(0.99, umid))
    return {"t": round(temp, 1), "h": round(umid, 2), "co": round(co, 2),
            "pm25": round(pm25), "pm10": round(pm10), "q": nivel_qualidade(pm25)}


def publicar_poste(cliente, poste):
    lp = leitura_poste(poste, hora_simulada())
    cliente.publish(f"/json/{APIKEY}/sl{poste}/attrs", json.dumps(lp), qos=1)
    return lp


def ao_receber(cliente, _userdata, msg):
    """Comando do IoT Agent: {"switchOn": ...}, {"switchOff": ...}, {"setDimming": 0.5} ou {"auto": ...}."""
    partes = msg.topic.strip("/").split("/")
    dispositivo = partes[-2]
    if not dispositivo.startswith("sl") or not dispositivo[2:].isdigit():
        return
    poste = dispositivo[2:]
    try:
        cmd = json.loads(msg.payload or b"{}")
    except ValueError:
        print(f"[cmd] mensagem invalida em {msg.topic}: {msg.payload!r}", flush=True)
        return
    respostas = {}
    for nome, valor in cmd.items():
        if nome == "switchOn":
            comandos_ativos[poste] = {"estado": "on", "nivel": comandos_ativos.get(poste, {}).get("nivel")}
            respostas[nome] = "poste ligado"
        elif nome == "switchOff":
            comandos_ativos[poste] = {"estado": "off", "nivel": None}
            respostas[nome] = "poste desligado"
        elif nome == "setDimming":
            try:
                nivel = max(0.0, min(1.0, float(valor)))
            except (TypeError, ValueError):
                respostas[nome] = f"erro: nivel invalido {valor!r}"
                continue
            comandos_ativos[poste] = {"estado": "on" if nivel > 0 else "off", "nivel": nivel}
            respostas[nome] = f"nivel {nivel:.0%}"
        elif nome == "auto":
            comandos_ativos.pop(poste, None)
            respostas[nome] = "ciclo dia/noite automatico"
        else:
            respostas[nome] = "erro: comando desconhecido"
    cliente.publish(f"/{APIKEY}/{dispositivo}/cmdexe", json.dumps(respostas), qos=1)
    lp = publicar_poste(cliente, poste)
    print(f"[cmd] poste {poste}: {cmd} -> {respostas} | agora {lp['p']} nivel {lp['l']}", flush=True)


def main():
    cliente = mqtt.Client(mqtt.CallbackAPIVersion.VERSION2, client_id="simulador-postes")
    cliente.on_connect = lambda c, u, f, rc, p: print(f"[mqtt] conectado a {MQTT_HOST}:{MQTT_PORT} (rc={rc})", flush=True)
    cliente.on_disconnect = lambda c, u, f, rc, p: print(f"[mqtt] desconectado (rc={rc})", flush=True)
    cliente.on_message = ao_receber
    while True:
        try:
            cliente.connect(MQTT_HOST, MQTT_PORT, keepalive=60)
            break
        except OSError as erro:
            print(f"[mqtt] aguardando broker: {erro}", flush=True)
            time.sleep(5)
    cliente.loop_start()
    # Topicos de comando (o IoT Agent JSON publica em /<apikey>/<device>/cmd)
    cliente.subscribe([(f"/{APIKEY}/+/cmd", 1), (f"/json/{APIKEY}/+/cmd", 1)])

    while True:
        carregar_cenarios()
        hora = hora_simulada()
        ligados = 0
        for poste in postes:
            if ativo("offline", poste):
                continue
            lp = leitura_poste(poste, hora)
            la = leitura_ambiente(poste, hora)
            ligados += lp["p"] == "on"
            cliente.publish(f"/json/{APIKEY}/sl{poste}/attrs", json.dumps(lp), qos=1)
            cliente.publish(f"/json/{APIKEY}/sl{poste}-amb/attrs", json.dumps(la), qos=1)
        hh, mm = int(hora), int((hora % 1) * 60)
        print(f"[ciclo] hora simulada {hh:02d}:{mm:02d} | postes ligados {ligados}/{len(postes)} | "
              f"cenarios {sorted(inicio_cenario) or 'nenhum'} | comandos {comandos_ativos or 'nenhum'}", flush=True)
        time.sleep(INTERVALO)


if __name__ == "__main__":
    main()
