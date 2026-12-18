import Foundation

/// Clave raíz de la JCE (CSCA) **recuperada por ingeniería inversa**, no publicada.
///
/// No es un certificado emitido por la JCE: el nombre del emisor se copió del DSC, la
/// clave pública es la que se recuperó de la firma ECDSA del DSC (P-384) y su
/// autocontrafirma es de relleno. El SKI (`E8:09:0E:B7:…`) coincide con el AKI que
/// declaran los DSC `JCE DS 02`. Se usa como ancla cuando el usuario no ha importado
/// el CSCA oficial; el día que la JCE lo publique, se importa y prevalece.
///
/// Generado con `herramientas/recuperar-raiz-ecdsa.py --ancla`.
enum AnclaRecuperada {
    static let fechaRecuperacion = "2026-12-18"
    static let skiHex = "e8090eb7d5c71ffe568f0654a4675af5ea264bb8"
    static let huellaClaveSHA256 = "3fd06229dbe8570a9f128694d36fc3cbad9a2062a34d0653d333979c2088c929"

    static let pem = """
-----BEGIN CERTIFICATE-----
MIIBqDCCAY2gAwIBAgIISkNFQ1NUQTEwCgYIKoZIzj0EAwMwSDELMAkGA1UEBhMC
RE8xJjAkBgNVBAoTHUp1bnRhIENlbnRyYWwgRWxlY3RvcmFsIC0gSkNFMREwDwYD
VQQDEwhKQ0UgQ1NDQTAgFw0yNTEyMTcwMDAwMDBaGA8yMDQ1MTIxNzAwMDAwMFow
SDELMAkGA1UEBhMCRE8xJjAkBgNVBAoTHUp1bnRhIENlbnRyYWwgRWxlY3RvcmFs
IC0gSkNFMREwDwYDVQQDEwhKQ0UgQ1NDQTB2MBAGByqGSM49AgEGBSuBBAAiA2IA
BKDxTkIa4kamAA9Gve41IYyEfObqiAZ44nDXEJvAC4QV07ZS6CEMD9SNQ7msKU++
XN9L94xh3w5uPZloZg1Dw012vYPRtxQHobj3Voj1D9/yVaw3SXQUYL7Y8y9cD+Mm
OaNCMEAwDwYDVR0TAQH/BAUwAwEB/zAOBgNVHQ8BAf8EBAMCAQYwHQYDVR0OBBYE
FOgJDrfVxx/+Vo8GVKRnWvXqJku4MAoGCCqGSM49BAMDAwkAMAYCAQECAQE=
-----END CERTIFICATE-----
"""
}
