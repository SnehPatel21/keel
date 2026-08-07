using System.Security.Cryptography;

namespace Keel.Attestation;

/// <summary>
/// Checkpoint signing with ECDSA P-256 / SHA-256.
///
/// DEVIATION FROM THE PLAN, RECORDED DELIBERATELY. The plan specified
/// Ed25519. ECDSA P-256 was chosen instead for three reasons:
///
///  1. It is native to .NET, so the on-prem and air-gapped artifacts carry no
///     cryptographic dependency. Ed25519 would require BouncyCastle (managed
///     but an extra supply-chain surface and SBOM entry) or NSec (native
///     libsodium, which complicates single-file publish across Windows Server
///     and Linux containers).
///  2. FIPS 186-4/186-5 approved with mature HSM, PKCS#11, Azure Key Vault
///     and AWS KMS support. Regulated customers' security reviews ask for
///     HSM-backed signing keys; EdDSA support in that ecosystem still lags.
///  3. Decisive: report signing is committed to PAdES B-T, which requires
///     X.509 certificates, and real-world PDF validators support RSA/ECDSA.
///     Ed25519 in PAdES is poorly supported. P-256 gives one PKI story across
///     checkpoints and signed PDFs rather than two.
///
/// The algorithm identifier is stored on every signature, so moving to
/// another algorithm later does not invalidate anything already signed.
/// </summary>
public static class SigningKey
{
    public const string Algorithm = "ECDSA-P256-SHA256";

    /// <summary>
    /// Development key generation. Production keys live in an HSM or key
    /// vault and are never exported; this exists so the pipeline can be
    /// exercised end to end without one.
    /// </summary>
    public static ECDsa Create() => ECDsa.Create(ECCurve.NamedCurves.nistP256);

    public static ECDsa ImportPrivateKeyPem(string pem)
    {
        var key = ECDsa.Create();
        key.ImportFromPem(pem);
        return key;
    }

    public static ECDsa ImportPublicKeyPem(string pem)
    {
        var key = ECDsa.Create();
        key.ImportFromPem(pem);
        return key;
    }

    /// <summary>
    /// Stable identifier for a key: SHA-256 over its SubjectPublicKeyInfo,
    /// first 16 hex characters. Derived from the public key so the same
    /// identifier can be computed by a verifier that has only the public half.
    /// </summary>
    public static string KeyId(ECDsa key)
    {
        var spki = key.ExportSubjectPublicKeyInfo();
        return Convert.ToHexString(SHA256.HashData(spki))[..16].ToLowerInvariant();
    }

    /// <summary>Signs the statement. Returns an IEEE P1363 (r||s) signature.</summary>
    public static byte[] Sign(ECDsa privateKey, CheckpointStatement statement)
        => privateKey.SignData(statement.BuildUtf8(), HashAlgorithmName.SHA256);

    public static bool Verify(ECDsa publicKey, CheckpointStatement statement, byte[] signature)
        => publicKey.VerifyData(statement.BuildUtf8(), signature, HashAlgorithmName.SHA256);

    /// <summary>
    /// Verifies against the statement string exactly as it was stored, rather
    /// than one rebuilt from the row. An offline verifier must be able to
    /// check the signature without trusting that the surrounding columns were
    /// not edited -- the agreement between the two is then a separate check.
    /// </summary>
    public static bool VerifyRawStatement(ECDsa publicKey, string statement, byte[] signature)
    {
        var bytes = new System.Text.UTF8Encoding(false, true).GetBytes(statement);
        return publicKey.VerifyData(bytes, signature, HashAlgorithmName.SHA256);
    }
}
