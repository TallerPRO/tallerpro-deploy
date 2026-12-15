"""Carga datos de ejemplo en TallerPro a traves de la API publica (gateway -> BFF -> servicios).

    python infra/seed-datos.py

Usa la API real (no SQL directo) para que se generen los eventos de Kafka y los comandos de
RabbitMQ que alimentan report, audit y notify, igual que en uso normal.

Token: abre el navegador para iniciar sesion con la App 1 (Portal) (PKCE, igual que el front);
necesitas rol Admin o JefeTaller en la App Registration. El puerto 4321 debe estar libre.

Idempotente: lo que ya existe (servicio por nombre, bahia/repuesto por codigo, mecanico por
RUT, orden por patente) se reutiliza en vez de duplicarse.
"""
import json
import os
import sys
import urllib.error
import urllib.request
import uuid

TENANT = "b65e7112-37c4-4af1-b8d3-fa26b7548826"
SCOPE = "api://11da345b-f73c-4ac6-8102-bab455d52322/TallerPro.Access"


def leer_estado():
    ruta = os.path.join(os.path.dirname(os.path.abspath(__file__)), ".local", "estado.env")
    datos = {}
    with open(ruta, encoding="utf-8") as f:
        for linea in f:
            if "=" in linea:
                k, v = linea.strip().split("=", 1)
                datos[k] = v.strip("'\"")
    return datos


API = os.environ.get("API_URL") or leer_estado()["API_URL"]


CLIENT_ID = "3b120135-1566-46f2-ad6e-27e8236ff15a"   # App 1 · Portal (SPA)
REDIRECT = "http://localhost:4321/auth/callback"   # URI SPA ya registrada (la de desarrollo)


def obtener_token():
    """Login interactivo igual al del front: authorization code + PKCE con la App 1 (Portal).

    No usa Azure CLI (las politicas de Duoc la bloquean, error 530035). Abre el navegador,
    recibe el codigo en localhost:4321 y lo canjea enviando Origin, como hace una SPA.
    El token solo vive en memoria mientras corre el script.
    """
    import base64, hashlib, http.server, secrets, urllib.parse, webbrowser
    verifier = secrets.token_urlsafe(64)
    challenge = base64.urlsafe_b64encode(hashlib.sha256(verifier.encode()).digest()).rstrip(b"=").decode()
    state = secrets.token_urlsafe(16)
    url = f"https://login.microsoftonline.com/{TENANT}/oauth2/v2.0/authorize?" + urllib.parse.urlencode({
        "client_id": CLIENT_ID, "response_type": "code", "redirect_uri": REDIRECT, "response_mode": "query",
        "scope": f"{SCOPE} openid", "code_challenge": challenge, "code_challenge_method": "S256",
        "state": state, "prompt": "select_account"})
    resultado = {}

    class Callback(http.server.BaseHTTPRequestHandler):
        def do_GET(self):
            q = urllib.parse.parse_qs(urllib.parse.urlparse(self.path).query)
            if not self.path.startswith("/auth/callback"):
                self.send_response(404); self.end_headers(); return
            resultado.update({k: v[0] for k, v in q.items()})
            self.send_response(200)
            self.send_header("Content-Type", "text/html; charset=utf-8")
            self.end_headers()
            self.wfile.write("<h2>TallerPro: login recibido. Puedes cerrar esta pesta&ntilde;a.</h2>".encode())

        def log_message(self, *a):
            pass

    try:
        srv = http.server.HTTPServer(("localhost", 4321), Callback)
    except OSError:
        sys.exit("El puerto 4321 esta ocupado (¿esta corriendo el front con npm run dev?). Detenlo y reintenta.")
    print("Abriendo el navegador para iniciar sesion (cuenta con rol Admin o JefeTaller)...")
    print(f"Si no se abre, entra a:\n{url}\n")
    webbrowser.open(url)
    import time
    limite = time.time() + 300
    srv.timeout = 5
    while "code" not in resultado and "error" not in resultado:
        if time.time() > limite:
            sys.exit("Tiempo agotado (5 min) esperando el login.")
        srv.handle_request()   # otras peticiones (favicon, etc.) no cortan la espera
    srv.server_close()
    if "error" in resultado:
        sys.exit(f"Login rechazado: {resultado.get('error')}: {resultado.get('error_description', '')[:300]}")
    if resultado.get("state") != state:
        sys.exit("Respuesta de login invalida (state no coincide).")

    datos = urllib.parse.urlencode({
        "client_id": CLIENT_ID, "grant_type": "authorization_code", "code": resultado["code"],
        "redirect_uri": REDIRECT, "code_verifier": verifier, "scope": f"{SCOPE} openid"}).encode()
    req = urllib.request.Request(f"https://login.microsoftonline.com/{TENANT}/oauth2/v2.0/token", data=datos,
                                 headers={"Origin": "http://localhost:4321",
                                          "Content-Type": "application/x-www-form-urlencoded"})
    try:
        with urllib.request.urlopen(req, timeout=30) as r:
            return json.load(r)["access_token"]
    except urllib.error.HTTPError as e:
        sys.exit(f"No se pudo canjear el codigo: {e.read().decode()[:400]}")


TOKEN = obtener_token()


def api(metodo, ruta, cuerpo=None):
    datos = json.dumps(cuerpo).encode() if cuerpo is not None else None
    req = urllib.request.Request(API + ruta, data=datos, method=metodo, headers={
        "Authorization": f"Bearer {TOKEN}", "Content-Type": "application/json", "Accept": "application/json"})
    try:
        with urllib.request.urlopen(req, timeout=60) as r:
            txt = r.read().decode()
            return json.loads(txt) if txt else None
    except urllib.error.HTTPError as e:
        sys.exit(f"{metodo} {ruta} -> {e.code}: {e.read().decode()[:500]}")


def lista(r):
    """Los listados de servicios y repuestos son paginados (Page): devuelve solo los elementos."""
    if isinstance(r, dict):
        return r.get("content", [])
    return r or []


# ----------------------------------------------------------------------------- datos
TALLERES = {
    "11111111-1111-1111-1111-111111111111": "Taller Central",
    "22222222-2222-2222-2222-222222222222": "Taller Norte",
}

SERVICIOS = [
    ("Cambio de aceite y filtro", "MANTENCION", 35000, 45, "Aceite sintetico 5W-30 y filtro nuevo"),
    ("Mantencion 10.000 km", "MANTENCION", 89000, 120, "Pauta de fabricante: filtros, niveles y revision general"),
    ("Cambio de pastillas de freno", "FRENOS", 45000, 60, "Pastillas delanteras, incluye revision de discos"),
    ("Rectificado de discos", "FRENOS", 38000, 90, "Rectificado de ambos discos delanteros"),
    ("Cambio de amortiguadores", "SUSPENSION", 120000, 150, "Par delantero o trasero"),
    ("Alineacion y balanceo", "SUSPENSION", 25000, 40, "Alineacion computarizada y balanceo de 4 ruedas"),
    ("Cambio de correa de distribucion", "MOTOR", 180000, 240, "Incluye tensor y bomba de agua"),
    ("Afinamiento de motor", "MOTOR", 75000, 120, "Bujias, filtros de aire y combustible"),
    ("Revision sistema electrico", "ELECTRICO", 30000, 60, "Bateria, alternador y motor de partida"),
    ("Cambio de bateria", "ELECTRICO", 15000, 20, "Mano de obra; la bateria se cobra como repuesto"),
    ("Desabolladura y pintura (pieza)", "CARROCERIA", 95000, 300, "Por pieza: puerta, tapabarro o capot"),
    ("Escaneo computarizado", "DIAGNOSTICO", 20000, 30, "Lectura de codigos de falla OBD-II"),
]

BAHIAS = [("B-01", "Mecanica general"), ("B-02", "Mecanica general"), ("B-03", "Frenos y suspension"),
          ("B-04", "Frenos y suspension"), ("B-05", "Electricidad"), ("B-06", "Carroceria")]

MECANICOS = {
    "11111111-1111-1111-1111-111111111111": [
        ("12345678-5", "Juan Perez Soto", "juan.perez@tallerpro.cl", "+56911111111"),
        ("13456789-9", "Pedro Gonzalez Rojas", "pedro.gonzalez@tallerpro.cl", "+56922222222"),
        ("14567890-0", "Camila Muñoz Diaz", "camila.munoz@tallerpro.cl", "+56933333333"),
    ],
    "22222222-2222-2222-2222-222222222222": [
        ("15678901-1", "Diego Fuentes Lagos", "diego.fuentes@tallerpro.cl", "+56944444444"),
        ("16789012-1", "Valentina Rios Paz", "valentina.rios@tallerpro.cl", "+56955555555"),
        ("17890123-0", "Andres Castro Vera", "andres.castro@tallerpro.cl", "+56966666666"),
    ],
}

REPUESTOS = [
    ("ACE-5W30-4L", "Aceite sintetico 5W-30 4L", "Mobil", 32000, 30, 8),
    ("FIL-ACE-01", "Filtro de aceite", "Mann", 6500, 40, 10),
    ("FIL-AIR-01", "Filtro de aire", "Bosch", 9800, 25, 6),
    ("PAS-FRE-DEL", "Pastillas de freno delanteras", "Brembo", 28000, 20, 5),
    ("DIS-FRE-DEL", "Disco de freno delantero", "Brembo", 42000, 10, 4),
    ("AMO-DEL-01", "Amortiguador delantero", "Monroe", 55000, 8, 4),
    ("BUJ-IRI-01", "Bujia de iridio", "NGK", 9500, 48, 12),
    ("BAT-12V-60", "Bateria 12V 60Ah", "Bosch", 85000, 3, 4),   # bajo stock a proposito
    ("COR-DIS-01", "Kit correa de distribucion", "Gates", 120000, 5, 2),
]

# (patente, marca, modelo, anio, cliente, correo, estado final, bahia, servicios, repuestos)
ORDENES = {
    "11111111-1111-1111-1111-111111111111": [
        ("KHTR21", "Toyota", "Yaris", 2019, "Maria Lopez", "maria.lopez@example.com", "RECEPCIONADA", "B-01", [], []),
        ("JJWP45", "Chevrolet", "Sail", 2020, "Carlos Vidal", "carlos.vidal@example.com", "DIAGNOSTICADA", "B-03",
         ["Cambio de pastillas de freno"], [("PAS-FRE-DEL", 1)]),
        ("LSKD88", "Hyundai", "Accent", 2018, "Fernanda Soto", "fernanda.soto@example.com", "EN_REPARACION", "B-02",
         ["Mantencion 10.000 km"], [("ACE-5W30-4L", 1), ("FIL-ACE-01", 1), ("FIL-AIR-01", 1)]),
        ("PRTZ12", "Kia", "Rio", 2021, "Jorge Araya", "jorge.araya@example.com", "LISTA_PARA_RETIRO", "B-04",
         ["Alineacion y balanceo"], []),
        ("HFGT73", "Nissan", "Versa", 2017, "Paula Reyes", "paula.reyes@example.com", "ENTREGADA", "B-05",
         ["Cambio de bateria"], [("BAT-12V-60", 1)]),
        ("GBCX09", "Suzuki", "Swift", 2016, "Rodrigo Silva", "rodrigo.silva@example.com", "ANULADA", "B-06", [], []),
    ],
    "22222222-2222-2222-2222-222222222222": [
        ("RTYU34", "Mazda", "3", 2020, "Daniela Torres", "daniela.torres@example.com", "RECEPCIONADA", "B-01", [], []),
        ("WQER56", "Ford", "Ranger", 2019, "Ignacio Morales", "ignacio.morales@example.com", "DIAGNOSTICADA", "B-02",
         ["Cambio de correa de distribucion"], [("COR-DIS-01", 1)]),
        ("ZXCV78", "Peugeot", "208", 2022, "Catalina Herrera", "catalina.herrera@example.com", "EN_REPARACION", "B-03",
         ["Cambio de amortiguadores"], [("AMO-DEL-01", 2)]),
        ("MNBV90", "Volkswagen", "Gol", 2015, "Sebastian Pino", "sebastian.pino@example.com", "ENTREGADA", "B-04",
         ["Afinamiento de motor"], [("BUJ-IRI-01", 4), ("FIL-AIR-01", 1)]),
        ("ASDF11", "Subaru", "XV", 2021, "Antonia Vega", "antonia.vega@example.com", "LISTA_PARA_RETIRO", "B-05",
         ["Escaneo computarizado"], []),
    ],
}

ORDEN_ESTADOS = ["RECEPCIONADA", "DIAGNOSTICADA", "EN_REPARACION", "LISTA_PARA_RETIRO", "ENTREGADA"]


def main():
    print(f"API: {API}")

    print("== Servicios")
    existentes = {s["nombre"]: s for s in lista(api("GET", "/api/v1/servicios?size=500"))}
    servicios = {}
    for nombre, cat, precio, mins, desc in SERVICIOS:
        s = existentes.get(nombre) or api("POST", "/api/v1/servicios", {
            "nombre": nombre, "descripcion": desc, "categoria": cat, "precio": precio,
            "duracionMinutos": mins, "activo": True})
        servicios[nombre] = s["id"]
    print(f"   {len(servicios)} servicios")

    for taller, nombre_taller in TALLERES.items():
        print(f"== {nombre_taller}")
        base = f"/api/v1/talleres/{taller}"

        ex = {b["codigo"]: b for b in lista(api("GET", f"{base}/bahias"))}
        bahias = {c: (ex.get(c) or api("POST", f"{base}/bahias", {"codigo": c, "sector": s, "activa": True}))["id"]
                  for c, s in BAHIAS}
        print(f"   {len(bahias)} bahias")

        ex = {m["rut"]: m for m in lista(api("GET", f"{base}/mecanicos"))}
        mecanicos = [ex.get(r) or api("POST", f"{base}/mecanicos", {
            "rut": r, "nombre": n, "correo": c, "telefono": t, "activo": True}) for r, n, c, t in MECANICOS[taller]]
        print(f"   {len(mecanicos)} mecanicos")

        ex = {r["codigo"]: r for r in lista(api("GET", f"{base}/repuestos?size=500"))}
        repuestos = {}
        for cod, nom, marca, precio, stock, minimo in REPUESTOS:
            r = ex.get(cod) or api("POST", f"{base}/repuestos", {
                "codigo": cod, "nombre": nom, "marca": marca, "precioUnitario": precio,
                "stock": stock, "stockMinimo": minimo, "activo": True})
            repuestos[cod] = (r["id"], nom)
        print(f"   {len(repuestos)} repuestos")

        ya = {o.get("vehiculoPatente") for o in lista(api("GET", f"/api/v1/ordenes?tallerId={taller}"))}
        for i, (pat, marca, modelo, anio, cliente, correo, estado, bahia, servs, reps) in enumerate(ORDENES[taller]):
            if pat in ya:
                print(f"   orden {pat}: ya existe")
                continue
            mec = mecanicos[i % len(mecanicos)]
            o = api("POST", "/api/v1/ordenes", {
                "tallerId": taller, "clienteId": str(uuid.uuid5(uuid.NAMESPACE_URL, correo)),
                "clienteNombre": cliente, "clienteContacto": correo, "clienteTelefono": "+56900000000",
                "vehiculoPatente": pat, "vehiculoMarca": marca, "vehiculoModelo": modelo, "vehiculoAnio": anio,
                "bahiaId": bahias[bahia], "mecanicoId": mec["id"], "mecanicoNombre": mec["nombre"],
                "mecanicoContacto": mec["correo"]})
            oid = o["id"]
            if estado == "ANULADA":
                api("POST", f"/api/v1/ordenes/{oid}/anulacion", {"motivo": "Cliente desiste del servicio"})
            else:
                objetivo = ORDEN_ESTADOS.index(estado)
                if objetivo >= 1:
                    api("POST", f"/api/v1/ordenes/{oid}/diagnostico", {
                        "diagnostico": f"Revision de {marca} {modelo}: se requiere {', '.join(servs) or 'evaluacion'}.",
                        "repuestos": [{"repuestoId": repuestos[c][0], "nombre": repuestos[c][1], "cantidad": n}
                                      for c, n in reps],
                        "servicios": [{"servicioId": servicios[s], "cantidad": 1} for s in servs]})
                if objetivo >= 2:
                    api("POST", f"/api/v1/ordenes/{oid}/reparacion",
                        {"observaciones": "Cliente autoriza el presupuesto.", "repuestosAdicionales": []})
                if objetivo >= 3:
                    api("POST", f"/api/v1/ordenes/{oid}/lista-retiro")
                if objetivo >= 4:
                    api("POST", f"/api/v1/ordenes/{oid}/entrega")
            print(f"   orden {pat} ({marca} {modelo}) -> {estado}")

    print("Listo.")


if __name__ == "__main__":
    main()
