import Foundation
import CryptoKit
import Security

/// Análisis de `EF.CardSecurity` (FID 011D).
///
/// Es el segundo dominio de confianza del chip, distinto del `EF.SOD`:
///
///   PACE (EF.CardAccess) ──firma CMS──▶ DS de CardSecurity ──firma──▶ CSCA del emisor
///   datos (EF.SOD)       ──firma CMS──▶ DS de la JCE        ──firma──▶ CSCA de la JCE
///
/// Este verificador comprueba la firma CMS del objeto con el certificado que viaja
/// dentro, mide el firmante (algoritmo, bits, vigencia, si es de desarrollo) y si el
/// contenido firmado coincide con `EF.CardAccess`. **No** inventa una cadena que no
/// exista: si el emisor no encadena con un ancla publicada, el veredicto lo dice.
///
/// Todo es lógica pura salvo la verificación RSA/ECDSA, que usa `SecKeyVerifySignature`.
struct ResultadoCardSecurity: Equatable {
    /// Firmante embebido, tal cual: «CN=DS, OU=development, O=cryptovision, C=DE».
    var firmante: String?
    var emisor: String?
    /// «RSA-1024», «EC P-384»…
    var algoritmoClave: String?
    var bits: Int?
    var validoDesde: String?
    var validoHasta: String?
    /// Firma CMS válida y `messageDigest` equivalente al contenido.
    var firmaValida: Bool
    /// OID del tipo de contenido firmado.
    var tipoContenido: String?
    /// Descripción legible del contenido (parámetros PACE).
    var descripcionContenido: String?
    /// El contenido firmado es byte a byte igual al `EF.CardAccess` leído.
    var coincideCardAccess: Bool?
    /// El firmante se identifica como de desarrollo (OU=development, etc.).
    var esDesarrollo: Bool
    /// Algoritmo de firma CMS (p. ej. sha256WithRSAEncryption).
    var algoritmoFirma: String?
    var advertencias: [String]
    /// Fecha de firma declarada en `signingTime`, si la hay.
    var firmadoEn: String?
}

enum AnalizadorCardSecurity {

    // OIDs que nos importan.
    private static let oidSignedData = "1.2.840.113549.1.7.2"
    private static let oidMessageDigest = "1.2.840.113549.1.9.4"
    private static let oidSigningTime = "1.2.840.113549.1.9.5"
    private static let oidRSA = "1.2.840.113549.1.1.1"
    private static let oidEC = "1.2.840.10045.2.1"

    private static let nombresPACE: [String: String] = [
        "0.4.0.127.0.7.2.2.4.1.2": "PACE-DH-GM-3DES-CBC-CBC",
        "0.4.0.127.0.7.2.2.4.1.4": "PACE-DH-GM-AES-CBC-CMAC-128",
        "0.4.0.127.0.7.2.2.4.1.6": "PACE-DH-GM-AES-CBC-CMAC-256",
        "0.4.0.127.0.7.2.2.4.2.2": "PACE-ECDH-GM-AES-CBC-CMAC-128",
        "0.4.0.127.0.7.2.2.4.2.4": "PACE-ECDH-GM-AES-CBC-CMAC-256",
        "0.4.0.127.0.7.2.2.4.3.2": "PACE-ECDH-IM-AES-CBC-CMAC-128",
        "0.4.0.127.0.7.2.2.4.3.4": "PACE-ECDH-IM-AES-CBC-CMAC-256",
        "0.4.0.127.0.7.3.2.1":     "id-SecurityObject",
    ]

    static let nombresAlgoritmoFirma: [String: (String, SecKeyAlgorithm?)] = [
        "1.2.840.113549.1.1.5":  ("sha1WithRSAEncryption",   .rsaSignatureMessagePKCS1v15SHA1),
        "1.2.840.113549.1.1.11": ("sha256WithRSAEncryption", .rsaSignatureMessagePKCS1v15SHA256),
        "1.2.840.113549.1.1.12": ("sha384WithRSAEncryption", .rsaSignatureMessagePKCS1v15SHA384),
        "1.2.840.113549.1.1.13": ("sha512WithRSAEncryption", .rsaSignatureMessagePKCS1v15SHA512),
        "1.2.840.10045.4.3.2":   ("ecdsa-with-SHA256",       .ecdsaSignatureMessageX962SHA256),
        "1.2.840.10045.4.3.3":   ("ecdsa-with-SHA384",       .ecdsaSignatureMessageX962SHA384),
        "1.2.840.10045.4.3.4":   ("ecdsa-with-SHA512",       .ecdsaSignatureMessageX962SHA512),
    ]

    private static let curvas: [String: String] = [
        "1.2.840.10045.3.1.7": "P-256",
        "1.3.132.0.34":        "P-384",
        "1.3.132.0.35":        "P-521",
    ]

    /// Analiza el CMS de `EF.CardSecurity`. Devuelve `nil` si los bytes no son un
    /// SignedData reconocible (no es un veredicto de seguridad, es un fallo de forma).
    static func analizar(_ bytes: [UInt8], cardAccess: [UInt8]? = nil) -> ResultadoCardSecurity? {
        guard let raiz = try? DER.nodo(bytes), raiz.etiqueta == 0x30,
              let partes = try? DER.hijos(raiz), partes.count >= 2,
              DER.oid(partes[0]) == oidSignedData,
              partes[1].etiqueta == 0xA0,
              let interior = try? DER.hijos(partes[1]), let signedData = interior.first,
              let sd = try? DER.hijos(signedData), sd.count >= 4
        else { return nil }

        // encapContentInfo: SEQ { OID tipo, [0] { OCTET STRING contenido } }
        guard let eci = try? DER.hijos(sd[2]), eci.count >= 1 else { return nil }
        let tipoContenido = DER.oid(eci[0])
        var contenido: [UInt8]?
        if eci.count >= 2, eci[1].etiqueta == 0xA0,
           let dentro = try? DER.hijos(eci[1]), let octetos = dentro.first,
           octetos.etiqueta == 0x04 {
            contenido = octetos.valor
        }

        // Certificados: [0] IMPLICIT SET OF Certificate. Es el [0] cuyos hijos son
        // todos SEQUENCE (el [1] es el de CRLs y no existe aquí).
        var certificados: [NodoDER] = []
        for nodo in sd where nodo.etiqueta == 0xA0 {
            if let lista = try? DER.hijos(nodo), !lista.isEmpty, lista.allSatisfy({ $0.etiqueta == 0x30 }) {
                certificados = lista
            }
        }

        // signerInfos: último SET (0x31)
        guard let signerInfos = sd.last(where: { $0.etiqueta == 0x31 }),
              let firmantes = try? DER.hijos(signerInfos), let si = firmantes.first,
              let campos = try? DER.hijos(si), campos.count >= 5 else { return nil }

        // SignerInfo: version, sid, digestAlgorithm, [0] signedAttrs?, signatureAlgorithm, signature
        var indice = 1
        let sid = campos[indice]; indice += 1
        var hashOID: String?
        if indice < campos.count, campos[indice].etiqueta == 0x30,
           let alg = try? DER.hijos(campos[indice]), let primero = alg.first {
            hashOID = DER.oid(primero)
        }
        indice += 1
        if indice >= campos.count { return nil }

        var signedAttrs: NodoDER?
        if campos[indice].etiqueta == 0xA0 {
            signedAttrs = campos[indice]
            indice += 1
        }
        guard indice + 1 < campos.count else { return nil }
        var algFirmaOID: String?
        if let alg = try? DER.hijos(campos[indice]), let primero = alg.first {
            algFirmaOID = DER.oid(primero)
        }
        // En CMS, `signatureAlgorithm` suele ser solo rsaEncryption (o ecPublicKey) y el
        // hash va aparte en `digestAlgorithm`: se combinan para elegir el algoritmo real.
        let (nombreFirma, algoritmoSec) = resolverFirma(algFirmaOID: algFirmaOID, hashOID: hashOID)
        let firma: [UInt8] = campos[indice + 1].valor

        // Certificado del firmante: por issuer+serial (sid tipo 0x30) o, si no, el único.
        var certFirmante: CertificadoX509?
        if sid.etiqueta == 0x30, let iss = try? DER.hijos(sid), iss.count == 2 {
            let emisorBuscado = iss[0].completo
            let serieBuscada = iss[1].valor
            for c in certificados {
                if let cert = CertificadoX509(c), cert.emisorDER == emisorBuscado, cert.serie == serieBuscada {
                    certFirmante = cert
                    break
                }
            }
        }
        if certFirmante == nil, certificados.count == 1 {
            certFirmante = CertificadoX509(certificados[0])
        }
        guard let cert = certFirmante else { return nil }

        // messageDigest y signingTime de los atributos firmados.
        var messageDigest: [UInt8]?
        var firmadoEn: String?
        var attrsDER: [UInt8]?
        if let attrs = signedAttrs {
            var copia = attrs.completo
            copia[0] = 0x31 // para verificar se firma como SET OF, no como [0]
            attrsDER = copia
            if let atributos = try? DER.hijos(attrs) {
                for a in atributos {
                    guard let partesAttr = try? DER.hijos(a), partesAttr.count == 2,
                          let oid = DER.oid(partesAttr[0]),
                          let vals = try? DER.hijos(partesAttr[1]), let v = vals.first
                    else { continue }
                    if oid == oidMessageDigest { messageDigest = v.valor }
                    if oid == oidSigningTime { firmadoEn = DER.fecha(v.valor) }
                }
            }
        }

        // 1) Firma CMS sobre los atributos firmados (o sobre el contenido si no hay).
        var firmaValida = false
        if let algoritmoSec, let aVerificar = attrsDER ?? contenido, let clave = cert.clavePublica {
            firmaValida = SecKeyVerifySignature(clave, algoritmoSec,
                                                Data(aVerificar) as CFData, Data(firma) as CFData, nil)
        }

        // 2) El messageDigest declarado debe cuadrar con el contenido.
        var digestCuadra = true
        if let md = messageDigest, let contenido {
            digestCuadra = (DER.hash(contenido, oid: hashOID ?? "") == md)
        }
        let firmaYDigest = firmaValida && digestCuadra

        // 3) Contenido: ¿es idéntico a EF.CardAccess? ¿Qué protocolo declara?
        var coincideCardAccess: Bool?
        if let contenido {
            if let cardAccess { coincideCardAccess = (contenido == cardAccess) }
        }
        var descripcionContenido: String?
        if let contenido, var nodo = try? DER.nodo(contenido) {
            // En la cédula real el contenido es un SET con un único PACEInfo dentro
            // (idéntico a EF.CardAccess); aceptamos también el PACEInfo suelto.
            if nodo.etiqueta == 0x31, let dentro = try? DER.hijos(nodo), let primero = dentro.first {
                nodo = primero
            }
            let hijos = (try? DER.hijos(nodo)) ?? []
            if let oid = hijos.first.flatMap({ DER.oid($0) }) {
                let nombre = nombresPACE[oid] ?? oid
                var extra: [String] = []
                if hijos.count >= 2, hijos[1].etiqueta == 0x02 { extra.append("versión \(DER.entero(hijos[1].valor))") }
                if hijos.count >= 3, hijos[2].etiqueta == 0x02 { extra.append("parámetro \(DER.entero(hijos[2].valor))") }
                descripcionContenido = ([nombre] + extra).joined(separator: " · ")
            }
        }
        if descripcionContenido == nil, let contenido {
            descripcionContenido = "\(contenido.count) bytes (formato no reconocido)"
        }

        let sujeto = cert.sujeto
        let emisor = cert.emisor
        let textoDesarrollo = ((sujeto ?? "") + " " + (emisor ?? "")).lowercased()
        let esDesarrollo = textoDesarrollo.contains("development") || textoDesarrollo.contains("desarrollo")

        var avisos: [String] = []
        if let bits = cert.bits, (cert.esRSA && bits <= 1024) {
            avisos.append("Clave RSA-\(bits): tamaño obsoleto para firmar un documento de identidad.")
        }
        if esDesarrollo {
            avisos.append("El firmante se identifica como de desarrollo, no como una clave de producción de la JCE.")
        }
        if cert.clavePublica == nil {
            avisos.append("No se pudo cargar la clave pública del firmante.")
        }
        if !firmaYDigest {
            avisos.append("La firma CMS no verifica con el certificado embebido.")
        }
        if coincideCardAccess == false {
            avisos.append("El contenido firmado NO coincide con EF.CardAccess.")
        }
        avisos.append("La cadena del firmante no está anclada: no hay CSCA de este dominio publicado.")

        return ResultadoCardSecurity(
            firmante: sujeto,
            emisor: emisor,
            algoritmoClave: cert.descripcionClave,
            bits: cert.bits,
            validoDesde: cert.validoDesde,
            validoHasta: cert.validoHasta,
            firmaValida: firmaYDigest,
            tipoContenido: tipoContenido,
            descripcionContenido: descripcionContenido,
            coincideCardAccess: coincideCardAccess,
            esDesarrollo: esDesarrollo,
            algoritmoFirma: nombreFirma,
            advertencias: avisos,
            firmadoEn: firmadoEn
        )
    }
}

private func resolverFirma(algFirmaOID: String?, hashOID: String?) -> (String, SecKeyAlgorithm?) {
    if let algFirmaOID, let directo = AnalizadorCardSecurity_algoritmoDirecto(algFirmaOID) {
        return directo
    }
    let sufijo: String
    let esSHA256: Bool
    switch hashOID ?? "" {
    case "1.2.840.10045.4.3.2", "2.16.840.1.101.3.4.2.1": sufijo = "SHA256"; esSHA256 = true
    case "1.2.840.10045.4.3.3", "2.16.840.1.101.3.4.2.2": sufijo = "SHA384"; esSHA256 = false
    case "1.2.840.10045.4.3.4", "2.16.840.1.101.3.4.2.3": sufijo = "SHA512"; esSHA256 = false
    case "1.3.14.3.2.26": sufijo = "SHA1"; esSHA256 = false
    default: sufijo = "SHA256"; esSHA256 = true
    }
    switch algFirmaOID ?? "" {
    case "1.2.840.113549.1.1.1": // rsaEncryption
        let alg: SecKeyAlgorithm = sufijo == "SHA256" ? .rsaSignatureMessagePKCS1v15SHA256
            : sufijo == "SHA384" ? .rsaSignatureMessagePKCS1v15SHA384
            : sufijo == "SHA512" ? .rsaSignatureMessagePKCS1v15SHA512
            : .rsaSignatureMessagePKCS1v15SHA1
        return ("\(sufijo.lowercased())WithRSAEncryption", alg)
    case "1.2.840.10045.2.1": // ecPublicKey
        let alg: SecKeyAlgorithm = sufijo == "SHA256" ? .ecdsaSignatureMessageX962SHA256
            : sufijo == "SHA384" ? .ecdsaSignatureMessageX962SHA384
            : .ecdsaSignatureMessageX962SHA512
        _ = esSHA256
        return ("ecdsa-with-\(sufijo)", alg)
    default:
        return ("desconocido", nil)
    }
}

// MARK: - Certificado X.509 mínimo

struct CertificadoX509 {
    let sujeto: String?
    let emisor: String?
    let emisorDER: [UInt8]
    let serie: [UInt8]
    let validoDesde: String?
    let validoHasta: String?
    let bits: Int?
    let esRSA: Bool
    let descripcionClave: String?
    /// Clave pública en PKCS#1 (RSA) o SPKI (EC), lista para `SecKeyCreateWithData`.
    let clavePublica: SecKey?

    init?(_ nodo: NodoDER) {
        guard nodo.etiqueta == 0x30,
              let cert = try? DER.hijos(nodo), cert.count >= 1,
              let tbs = try? DER.hijos(cert[0]) else { return nil }
        let campos = tbs
        guard campos.count >= 6 else { return nil }

        var i = 0
        if campos[0].etiqueta == 0xA0 { i = 1 } // [0] version
        guard campos.count > i + 5 else { return nil }
        let serieNodo = campos[i]; i += 1
        let firmaNodo = campos[i]; i += 1 // signature (ignorada aquí)
        _ = firmaNodo
        let emisorNodo = campos[i]; i += 1
        let validezNodo = campos[i]; i += 1
        let sujetoNodo = campos[i]; i += 1
        let spkiNodo = campos[i]

        self.serie = serieNodo.valor
        self.emisorDER = emisorNodo.completo
        self.emisor = DER.nombre(emisorNodo)
        self.sujeto = DER.nombre(sujetoNodo)

        var desde: String?
        var hasta: String?
        if let v = try? DER.hijos(validezNodo), v.count == 2 {
            desde = DER.fecha(v[0].valor)
            hasta = DER.fecha(v[1].valor)
        }
        self.validoDesde = desde
        self.validoHasta = hasta

        // SPKI: SEQ { SEQ { OID, params? }, BIT STRING }
        var descripcion: String?
        var bits: Int?
        var esRSA = false
        var clave: SecKey?
        if let spki = try? DER.hijos(spkiNodo), spki.count == 2,
           let alg = try? DER.hijos(spki[0]), let algOID = alg.first.flatMap({ DER.oid($0) }),
           spki[1].etiqueta == 0x03, spki[1].valor.count > 1 {
            let cuerpo = Array(spki[1].valor.dropFirst()) // quitar byte de bits no usados
            if algOID == "1.2.840.113549.1.1.1" {
                esRSA = true
                if let rsa = try? DER.nodo(cuerpo), let rsaCampos = try? DER.hijos(rsa),
                   let modulo = rsaCampos.first?.valor {
                    let limpio = modulo.drop(while: { $0 == 0 })
                    if let primero = limpio.first {
                        bits = (limpio.count - 1) * 8 + (8 - primero.leadingZeroBitCount)
                    }
                }
                descripcion = bits.map { "RSA-\($0)" } ?? "RSA"
                let llave = SecKeyCreateWithData(Data(cuerpo) as CFData,
                                                  [kSecAttrKeyType: kSecAttrKeyTypeRSA,
                                                   kSecAttrKeyClass: kSecAttrKeyClassPublic] as CFDictionary,
                                                  nil)
                clave = llave
            } else if algOID == "1.2.840.10045.2.1" {
                var curva = "EC"
                if alg.count >= 2, let c = DER.oid(alg[1]) {
                    curva = "EC " + (AnalizadorCardSecurity_curva(c) ?? c)
                }
                descripcion = curva
                let llave = SecKeyCreateWithData(Data(spkiNodo.valor) as CFData,
                                                  [kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom,
                                                   kSecAttrKeyClass: kSecAttrKeyClassPublic] as CFDictionary,
                                                  nil)
                clave = llave
            } else {
                descripcion = algOID
            }
        }
        self.bits = bits
        self.esRSA = esRSA
        self.descripcionClave = descripcion
        self.clavePublica = clave
    }
}

fileprivate func AnalizadorCardSecurity_algoritmoDirecto(_ oid: String) -> (String, SecKeyAlgorithm?)? {
    switch oid {
    case "1.2.840.113549.1.1.5":  return ("sha1WithRSAEncryption", .rsaSignatureMessagePKCS1v15SHA1)
    case "1.2.840.113549.1.1.11": return ("sha256WithRSAEncryption", .rsaSignatureMessagePKCS1v15SHA256)
    case "1.2.840.113549.1.1.12": return ("sha384WithRSAEncryption", .rsaSignatureMessagePKCS1v15SHA384)
    case "1.2.840.113549.1.1.13": return ("sha512WithRSAEncryption", .rsaSignatureMessagePKCS1v15SHA512)
    case "1.2.840.10045.4.3.2":   return ("ecdsa-with-SHA256", .ecdsaSignatureMessageX962SHA256)
    case "1.2.840.10045.4.3.3":   return ("ecdsa-with-SHA384", .ecdsaSignatureMessageX962SHA384)
    case "1.2.840.10045.4.3.4":   return ("ecdsa-with-SHA512", .ecdsaSignatureMessageX962SHA512)
    default: return nil
    }
}

fileprivate func AnalizadorCardSecurity_curva(_ oid: String) -> String? {
    switch oid {
    case "1.2.840.10045.3.1.7": return "P-256"
    case "1.3.132.0.34":        return "P-384"
    case "1.3.132.0.35":        return "P-521"
    default:                    return nil
    }
}

// MARK: - Lector DER mínimo

struct NodoDER {
    let etiqueta: UInt8
    /// Bytes del contenido (sin etiqueta ni longitud).
    let valor: [UInt8]
    /// TLV completo.
    let completo: [UInt8]
}

enum DER {
    static func nodo(_ bytes: [UInt8]) throws -> NodoDER {
        let lista = try nodos(bytes)
        guard let primero = lista.first else { throw ErrorDER.vacio }
        return primero
    }

    /// Devuelve los TLV consecutivos de un bloque.
    static func nodos(_ bytes: [UInt8]) throws -> [NodoDER] {
        var resultado: [NodoDER] = []
        var i = 0
        while i < bytes.count {
            let inicio = i
            let etiqueta = bytes[i]; i += 1
            guard i < bytes.count else { throw ErrorDER.truncado }
            var longitud = 0
            let primero = bytes[i]; i += 1
            if primero & 0x80 == 0 {
                longitud = Int(primero)
            } else {
                let n = Int(primero & 0x7F)
                guard n > 0, n <= 4, i + n <= bytes.count else { throw ErrorDER.truncado }
                for _ in 0..<n { longitud = (longitud << 8) | Int(bytes[i]); i += 1 }
            }
            guard i + longitud <= bytes.count else { throw ErrorDER.truncado }
            let valor = Array(bytes[i ..< i + longitud])
            i += longitud
            resultado.append(NodoDER(etiqueta: etiqueta, valor: valor, completo: Array(bytes[inicio ..< i])))
        }
        return resultado
    }

    /// Hijos de un nodo construido (SEQUENCE, SET, [n] construido).
    static func hijos(_ nodo: NodoDER) throws -> [NodoDER] {
        try nodos(nodo.valor)
    }

    static func oid(_ nodo: NodoDER) -> String? {
        guard nodo.etiqueta == 0x06, let primero = nodo.valor.first else { return nil }
        var partes: [UInt64] = [UInt64(primero / 40), UInt64(primero % 40)]
        var valor: UInt64 = 0
        for b in nodo.valor.dropFirst() {
            valor = (valor << 7) | UInt64(b & 0x7F)
            if b & 0x80 == 0 { partes.append(valor); valor = 0 }
        }
        return partes.map(String.init).joined(separator: ".")
    }

    static func entero(_ valor: [UInt8]) -> Int {
        var n = 0
        for b in valor { n = (n << 8) | Int(b) }
        return n
    }

    /// Fecha UTCTime (0x17) o GeneralizedTime (0x18) → «AAAA-MM-DD».
    static func fecha(_ valor: [UInt8]) -> String? {
        guard let texto = String(bytes: valor, encoding: .ascii) else { return nil }
        let digitos = texto.prefix(while: { $0.isNumber })
        if digitos.count >= 12 && texto.hasSuffix("Z") {
            if digitos.count == 12 { // UTCTime: YYMMDD…
                let yy = String(digitos.prefix(2))
                let anio = (Int(yy) ?? 0) < 50 ? "20\(yy)" : "19\(yy)"
                let mm = digitos.dropFirst(2).prefix(2)
                let dd = digitos.dropFirst(4).prefix(2)
                return "\(anio)-\(mm)-\(dd)"
            }
            let anio = digitos.prefix(4)
            let mm = digitos.dropFirst(4).prefix(2)
            let dd = digitos.dropFirst(6).prefix(2)
            return "\(anio)-\(mm)-\(dd)"
        }
        return nil
    }

    /// Nombre X.509 en el orden en que aparece: «C=DE, O=cryptovision, OU=…, CN=DS».
    static func nombre(_ nodo: NodoDER) -> String? {
        guard let rdn = try? hijos(nodo) else { return nil }
        var partes: [String] = []
        for conjunto in rdn {
            guard let pares = try? hijos(conjunto) else { continue }
            for par in pares {
                guard let campos = try? hijos(par), campos.count == 2,
                      let oid = oid(campos[0]) else { continue }
                let valor = String(bytes: campos[1].valor, encoding: .utf8) ?? ""
                let clave: String
                switch oid {
                case "2.5.4.6":  clave = "C"
                case "2.5.4.10": clave = "O"
                case "2.5.4.11": clave = "OU"
                case "2.5.4.3":  clave = "CN"
                case "2.5.4.5":  clave = "SERIALNUMBER"
                default:         clave = oid
                }
                partes.append("\(clave)=\(valor)")
            }
        }
        return partes.isEmpty ? nil : partes.joined(separator: ", ")
    }

    static func hash(_ bytes: [UInt8], oid: String) -> [UInt8]? {
        switch oid {
        case "2.16.840.1.101.3.4.2.1": return Array(SHA256.hash(data: Data(bytes)))
        case "2.16.840.1.101.3.4.2.2": return Array(SHA384.hash(data: Data(bytes)))
        case "2.16.840.1.101.3.4.2.3": return Array(SHA512.hash(data: Data(bytes)))
        case "1.3.14.3.2.26":          return Array(Insecure.SHA1.hash(data: Data(bytes)))
        default: return nil
        }
    }

    enum ErrorDER: Error { case vacio, truncado }
}
