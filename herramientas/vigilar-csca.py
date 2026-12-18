#!/usr/bin/env python3
"""Vigila el anfitrión del CSCA de la nueva cédula (ca.jce.gob.do).

Comprueba tres cosas y guarda huella del resultado para detectar cambios:

  1. Si el nombre resuelve en DNS público (1.1.1.1 y 8.8.8.8).
  2. Si resuelve en el DNS de la JCE (los servidores autoritativos salen de dig NS).
  3. Qué devuelve HTTP/HTTPS en /csca y /crl_csca en cada IP, con el nombre correcto
     en la cabecera SNI/Host (sin esto el borde de Oracle Cloud no sabe qué origen
     servir). Si alguna ruta deja de dar 503 y devuelve un certificado PEM/DER, se
     guarda como `csca-candidato.bin` junto a este script.

Uso:
    python3 herramientas/vigilar-csca.py            # consulta y compara con el estado guardado
    python3 herramientas/vigilar-csca.py --verbose

Código de salida: 0 sin cambios, 2 si cambió algo (útil para un vigilante periódico).
"""
import argparse
import hashlib
import http.client
import json
import os
import socket
import ssl
import subprocess
import sys

HOST = "ca.jce.gob.do"
RUTAS = ["/csca", "/crl_csca", "/"]
# IPs del borde de Oracle Cloud que respondieron por este nombre antes de que el
# registro DNS desapareciera (diciembre de 2026). Se siguen tanteando por si el
# nombre vuelve o el borde queda configurado a medias.
IPS_CONOCIDAS = ["192.29.141.69", "192.29.139.253", "192.29.143.64"]
RESOLVEDORES_PUBLICOS = ["1.1.1.1", "8.8.8.8"]
AQUI = os.path.dirname(os.path.abspath(__file__))
ESTADO = os.path.join(AQUI, "estado-csca.json")
CANDIDATO = os.path.join(AQUI, "csca-candidato.bin")


def dig(servidor, nombre, tipo="A"):
    try:
        orden = ["dig", "+short", "+time=4", "+tries=1"]
        if servidor:
            orden.append("@" + servidor)
        orden += [nombre, tipo]
        salida = subprocess.run(
            orden,
            capture_output=True, text=True, timeout=10,
        ).stdout.strip().splitlines()
        return sorted(x.strip() for x in salida if x.strip())
    except (OSError, subprocess.TimeoutExpired):
        return []


def dns_del_emisor():
    """Servidores autoritativos de jce.gob.do, para preguntarles por ca.jce.gob.do."""
    try:
        salida = subprocess.run(
            ["dig", "+short", "NS", "jce.gob.do"], capture_output=True, text=True, timeout=10
        ).stdout.split()
        return sorted(x for x in salida if x.endswith("."))
    except (OSError, subprocess.TimeoutExpired):
        return []


def pedir(ip, ruta, esquema="https"):
    """Pide `ruta` al borde por IP, con SNI y Host correctos. Devuelve (estado, tipo, cuerpo)."""
    try:
        if esquema == "https":
            ctx = ssl.create_default_context()
            ctx.check_hostname = True
            ctx.verify_mode = ssl.CERT_NONE  # el borde puede presentar certificado propio
            crudo = socket.create_connection((ip, 443), timeout=8)
            con = ctx.wrap_socket(crudo, server_hostname=HOST)
        else:
            con = socket.create_connection((ip, 80), timeout=8)
        peticion = (f"GET {ruta} HTTP/1.1\r\nHost: {HOST}\r\n"
                    f"User-Agent: vigilar-csca/1\r\nConnection: close\r\n\r\n")
        con.sendall(peticion.encode())
        datos = b""
        while len(datos) < 8192:
            trozo = con.recv(4096)
            if not trozo:
                break
            datos += trozo
        con.close()
        cabecera, _, cuerpo = datos.partition(b"\r\n\r\n")
        primera = cabecera.split(b"\r\n", 1)[0].decode("latin-1", "replace").split()
        estado = primera[1] if len(primera) >= 2 else "000"
        tipo = ""
        for linea in cabecera.split(b"\r\n")[1:]:
            if linea.lower().startswith(b"content-type:"):
                tipo = linea.split(b":", 1)[1].decode("latin-1", "replace").strip()
        return estado, tipo, cuerpo[:4096]
    except Exception as e:  # noqa: BLE001 - queremos el motivo en el informe
        return "000", "", str(e).encode()


def medir(verbose=False):
    info = {"host": HOST, "dns_publico": {}, "ns_emisor": [], "dns_emisor": {},
            "ips": {}, "http": {}, "candidato_sha256": None}
    for r in RESOLVEDORES_PUBLICOS:
        info["dns_publico"][r] = dig(r, HOST)
    info["ns_emisor"] = dns_del_emisor()
    ips = set()
    for ns in info["ns_emisor"]:
        res = dig(ns.rstrip("."), HOST)
        info["dns_emisor"][ns] = res
        ips.update(res)
    if not ips:
        ips.update(IPS_CONOCIDAS)
    for ip in sorted(ips):
        fila = {}
        for esquema in ("https", "http"):
            for ruta in RUTAS:
                estado, tipo, cuerpo = pedir(ip, ruta, esquema)
                fila[f"{esquema}{ruta}"] = {"estado": estado, "tipo": tipo,
                                             "bytes": len(cuerpo),
                                             "sha256": hashlib.sha256(cuerpo).hexdigest()[:16]}
                # Un PEM o DER de verdad: no es la página HTML de error.
                if estado == "200" and ("pem" in tipo.lower() or "pkix" in tipo.lower()
                                        or "octet" in tipo.lower()
                                        or cuerpo.startswith(b"-----BEGIN ")
                                        or (cuerpo[:1] == b"\x30" and b"html" not in cuerpo[:64].lower())):
                    open(CANDIDATO, "wb").write(cuerpo)
                    info["candidato_sha256"] = hashlib.sha256(cuerpo).hexdigest()
                    if verbose:
                        print(f"  → candidato guardado en {CANDIDATO} ({len(cuerpo)} bytes)")
        info["ips"][ip] = fila
    return info


def huella(info):
    """Lo que importa para '¿cambió?': que responda distinto de 503."""
    resumen = {"dns_publico": any(info["dns_publico"].values()),
               "dns_emisor": {k: bool(v) for k, v in info["dns_emisor"].items()},
               "estados": {ip: sorted({v["estado"] for v in fila.values()}) for ip, fila in info["ips"].items()},
               "candidato": info["candidato_sha256"]}
    return hashlib.sha256(json.dumps(resumen, sort_keys=True).encode()).hexdigest()[:16], resumen


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--verbose", action="store_true")
    args = ap.parse_args()

    info = medir(args.verbose)
    h, resumen = huella(info)

    previo = None
    if os.path.exists(ESTADO):
        try:
            previo = json.load(open(ESTADO))
        except Exception:  # noqa: BLE001
            previo = None

    cambio = previo is None or previo.get("huella") != h
    json.dump({"huella": h, "resumen": resumen, "detalle": info}, open(ESTADO, "w"),
              indent=2, sort_keys=True)

    print(f"{HOST}: DNS público {'SÍ' if resumen['dns_publico'] else 'no'} · "
          f"DNS de la JCE {len([v for v in resumen['dns_emisor'].values() if v])} servidor(es) · "
          f"IPs {list(info['ips'].keys())}")
    for ip, fila in info["ips"].items():
        estados = sorted({v["estado"] for v in fila.values()})
        print(f"  {ip}: HTTP {'/'.join(estados)} en todas las rutas")
    if info["candidato_sha256"]:
        print(f"  ⚠️ Hay contenido que no es la página de error: {CANDIDATO}")
    if cambio:
        print("  CAMBIO respecto a la última consulta.")
        sys.exit(2)
    print("  sin cambios.")


if __name__ == "__main__":
    main()
