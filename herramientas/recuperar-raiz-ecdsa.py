#!/usr/bin/env python3
"""Recupera la clave pública de la raíz CSCA de la JCE sin esperar a que la publique.

Cómo funciona: el certificado firmante del SOD (`JCE DS 0x`) está firmado por la raíz
`CN=JCE CSCA` con ECDSA sobre P-384. Una firma ECDSA permite **recuperar** las claves
públicas candidatas que pudieron producirla (para cada curva hay dos o cuatro). De los
candidatos, la raíz verdadera es el que cumple:

    SHA-1( punto EC sin comprimir ) == Authority Key Identifier del DSC

porque el SKI de un certificado X.509 es precisamente ese SHA-1 (RFC 5280, método 1).
Con la clave recuperada se verifica la firma del DSC y se puede comprobar que dos
certificados firmantes distintos (de dos cédulas distintas) encadenan a la misma raíz.

Lo que sí y lo que no prueba:
  - Prueba: que ambos DSC fueron firmados por la misma clave privada P-384, cuya clave
    pública es esta, y que su SKI coincide con el AKI que declaran.
  - No prueba: el nombre, la vigencia ni la revocación del certificado de la raíz (esos
    campos no están en la firma). Para eso sigue haciendo falta que la JCE publíquela.
  - Es un anclaje por primera observación (TOFU): sirve desde ya para fijar una raíz
    y detectar firmantes nuevos; cuando la JCE publique su CSCA, se compara byte a byte.

Uso:
    pip install ecdsa
    python3 herramientas/recuperar-raiz-ecdsa.py Pruebas/vectores/dsc-*.der
    python3 herramientas/recuperar-raiz-ecdsa.py --autoprueba
"""
import argparse
import hashlib
import sys

try:
    from ecdsa import VerifyingKey, NIST384p, BadSignatureError
    from ecdsa.util import sigdecode_der
except ImportError:
    raise SystemExit("Falta la dependencia: pip install ecdsa")

# OID 2.5.29.35 = authorityKeyIdentifier
OID_AKI = bytes.fromhex("0603551d23")


def hijos(b):
    """Hijos TLV de un DER construido: lista de (etiqueta, contenido, TLV completo)."""
    out, i = [], 0
    while i < len(b):
        ini = i
        etiqueta = b[i]; i += 1
        l = b[i]; i += 1
        if l & 0x80:
            n = l & 0x7F
            l = int.from_bytes(b[i:i + n], "big")
            i += n
        out.append((etiqueta, b[i:i + l], b[ini:i + l]))
        i += l
    return out


def aki_del_certificado(der):
    """Extrae el keyIdentifier de la extensión authorityKeyIdentifier."""
    cert = hijos(der)[0][1]
    tbs = hijos(cert)[0][1]
    # Buscamos la extensión por su OID codificado y leemos su OCTET STRING.
    pos = tbs.find(OID_AKI)
    while pos != -1:
        resto = tbs[pos + len(OID_AKI):]
        # extension ::= SEQUENCE { extnID, critical BOOLEAN OPTIONAL, extnValue OCTET STRING }
        try:
            # Tras el OID vienen los campos de la extensión: [critical BOOLEAN,] extnValue.
            campos = hijos(resto)
            if campos[0][0] == 0x01:            # critical presente
                campos = campos[1:]
            octet = campos[0][1]                 # OCTET STRING extnValue
            interna = hijos(octet)[0][1]         # SEQUENCE AuthorityKeyIdentifier
            keyid = hijos(interna)[0][1]         # [0] IMPLICIT keyIdentifier
            return keyid.hex()
        except (IndexError, ValueError):
            pass
        pos = tbs.find(OID_AKI, pos + 1)
    return None


def recuperar(der):
    """Devuelve (clave_candidata, aki) donde SHA-1(punto) == AKI, o (None, aki)."""
    try:
        cert = hijos(der)[0][1]
        c = hijos(cert)
        tbs_tlv, firma_der = c[0][2], c[2][1][1:]  # BIT STRING sin el byte de bits no usados
    except (IndexError, ValueError):
        return None, None
    aki = aki_del_certificado(der)
    if not aki:
        return None, None
    digest = hashlib.sha384(tbs_tlv).digest()   # el DSC va firmado con ECDSA-SHA384
    for k in VerifyingKey.from_public_key_recovery_with_digest(
            firma_der, digest, NIST384p, sigdecode=sigdecode_der):
        punto = k.to_string("uncompressed")
        if hashlib.sha1(punto).hexdigest() == aki:
            try:
                k.verify(firma_der, tbs_tlv, hashfunc=hashlib.sha384, sigdecode=sigdecode_der)
            except BadSignatureError:
                return None, aki
            return k, aki
    return None, aki


# --- Certificado de anclaje sintético -------------------------------------------------

def _tlv(etiqueta, valor):
    if len(valor) < 0x80:
        lb = bytes([len(valor)])
    else:
        n = (len(valor).bit_length() + 7) // 8
        lb = bytes([0x80 | n]) + len(valor).to_bytes(n, "big")
    return bytes([etiqueta]) + lb + valor


def _oid(texto):
    p = [int(x) for x in texto.split(".")]
    cuerpo = bytes([p[0] * 40 + p[1]])
    for n in p[2:]:
        if n == 0:
            cuerpo += b"\x00"
            continue
        ch = []
        while n:
            ch.insert(0, n & 0x7F)
            n >>= 7
        cuerpo += bytes([b | 0x80 for b in ch[:-1]] + [ch[-1]])
    return _tlv(0x06, cuerpo)


def _entero(n):
    b = n.to_bytes(max(1, (n.bit_length() + 7) // 8), "big")
    if b[0] & 0x80:
        b = b"\x00" + b
    return _tlv(0x02, b)


def _utc(anio, mes, dia):
    return _tlv(0x17, f"{anio % 100:02d}{mes:02d}{dia:02d}000000Z".encode())


def _gen(anio, mes, dia):
    return _tlv(0x18, f"{anio:04d}{mes:02d}{dia:02d}000000Z".encode())


def construir_certificado_ancla(der_dsc, punto):
    """Devuelve un PEM de certificado con la clave recuperada como 'JCE CSCA'.

    No está emitido por la JCE: el DN del emisor se copia del DSC, la clave es la
    recuperada y la autocontrafirma es un relleno (el certificado de una raíz no se
    verifica a sí mismo por defecto en OpenSSL). Sirve para fijar el ancla en el
    validador y demostrar la cadena; el día que la JCE publique su certificado, se
    compara con este.
    """
    cert = hijos(der_dsc)[0][1]
    tbs = hijos(cert)[0][1]
    campos = hijos(tbs)
    i = 1 if campos[0][0] == 0xA0 else 0
    emisor_tlv = campos[i + 2][2]   # salta serial (i) y signature (i+1)
    # SPKI con el punto recuperado.
    spki = _tlv(0x30, _tlv(0x30, _oid("1.2.840.10045.2.1") + _oid("1.3.132.0.34"))
                + _tlv(0x03, b"\x00" + punto))
    # Extensiones: basicConstraints CA crítico, keyUsage critical y SKI.
    ski = hashlib.sha1(punto).digest()
    ext_bc = _tlv(0x30, _oid("2.5.29.19") + _tlv(0x01, b"\xff") + _tlv(0x04, _tlv(0x30, _tlv(0x01, b"\xff"))))
    ext_ku = _tlv(0x30, _oid("2.5.29.15") + _tlv(0x01, b"\xff")
                  + _tlv(0x04, _tlv(0x03, b"\x01\x06")))  # keyCertSign + cRLSign
    ext_ski = _tlv(0x30, _oid("2.5.29.14") + _tlv(0x04, _tlv(0x04, ski)))
    extensiones = _tlv(0xA3, _tlv(0x30, ext_bc + ext_ku + ext_ski))
    # Autocontrafirma de relleno: ECDSA-Sig-Value {r=1, s=1}. No se verifica como ancla.
    firma_relleno = _tlv(0x30, _entero(1) + _entero(1))
    tbs_cuerpo = (_tlv(0xA0, _entero(2)) + _entero(0x4A43454353544131)
                  + _tlv(0x30, _oid("1.2.840.10045.4.3.3"))
                  + emisor_tlv
                  + _tlv(0x30, _utc(2025, 12, 17) + _gen(2045, 12, 17))
                  + emisor_tlv + spki + extensiones)
    certificado = _tlv(0x30, _tlv(0x30, tbs_cuerpo)
                       + _tlv(0x30, _oid("1.2.840.10045.4.3.3"))
                       + _tlv(0x03, b"\x00" + firma_relleno))
    import base64
    b64 = base64.encodebytes(certificado).decode().replace("\n", "")
    lineas = "\n".join(b64[i:i + 64] for i in range(0, len(b64), 64))
    return "-----BEGIN CERTIFICATE-----\n" + lineas + "\n-----END CERTIFICATE-----\n"


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("dsc", nargs="*", help="certificados firmantes (DER) del SOS/EF.SOD")
    ap.add_argument("--autoprueba", action="store_true", help="usa los vectores de Pruebas/vectores")
    ap.add_argument("--ancla", metavar="SALIDA.pem", help="escribe un certificado de anclaje sintético con la clave recuperada")
    args = ap.parse_args()

    rutas = args.dsc
    if args.autoprueba:
        import glob, os
        base = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "Pruebas", "vectores")
        rutas = sorted(glob.glob(os.path.join(base, "dsc-*.der")))
    if not rutas:
        ap.error("indica al menos un certificado DSC (o usa --autoprueba)")

    claves = []
    for ruta in rutas:
        with open(ruta, "rb") as f:
            der = f.read()
        clave, aki = recuperar(der)
        if clave is None:
            print(f"{ruta}: sin coincidencia SKI con AKI ({aki})")
            continue
        punto = clave.to_string("uncompressed")
        claves.append(punto)
        print(f"{ruta}: clave raíz recuperada · SKI = AKI = {aki}")
        print(f"   sha256(punto) = {hashlib.sha256(punto).hexdigest()}")
        print(f"   X = {punto[1:49].hex()}")
        print(f"   Y = {punto[49:].hex()}")

    if len(claves) >= 2:
        iguales = all(c == claves[0] for c in claves)
        print("¿todas las firmas encadenan a la misma raíz?", "sí" if iguales else "NO")
        if not iguales:
            sys.exit(2)
    if claves:
        print("\nClave pública recuperada (PEM):")
        print(VerifyingKey.from_string(claves[0], curve=NIST384p).to_pem().decode())
        if args.ancla:
            with open(args.ancla, "w") as f:
                f.write(construir_certificado_ancla(der, claves[0]))
            print("Certificado de anclaje sintético escrito en", args.ancla)


if __name__ == "__main__":
    main()
