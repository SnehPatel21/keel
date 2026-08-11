using System.Security.Cryptography;
using System.Text;

namespace Keel.Api.Console;

/// <summary>
/// PBKDF2-SHA256 password hashing.
///
/// The stored form records the algorithm, the iteration count and the salt
/// alongside the hash, so the cost can be raised later without invalidating
/// every existing password — an old hash still verifies under the iteration
/// count it was made with, and is rewritten at the next successful sign-in.
/// A scheme that cannot be upgraded is one that stays at 2011's cost forever.
///
///   pbkdf2-sha256$&lt;iterations&gt;$&lt;salt-b64&gt;$&lt;hash-b64&gt;
///
/// Verification is constant-time. A comparison that returns early on the
/// first differing byte leaks how much of a guess was right, which over
/// enough attempts is the whole hash.
/// </summary>
public static class Passwords
{
    /// <summary>
    /// OWASP's 2023 floor for PBKDF2-SHA256 is 600,000. This sits at that
    /// figure rather than below it; the cost is paid once per sign-in, and a
    /// plant has tens of sign-ins a day, not thousands a second.
    /// </summary>
    public const int DefaultIterations = 600_000;

    private const int SaltBytes = 16;
    private const int HashBytes = 32;

    public static string Hash(string password, int iterations = DefaultIterations)
    {
        if (string.IsNullOrEmpty(password))
            throw new ArgumentException("A password cannot be empty.", nameof(password));

        var salt = RandomNumberGenerator.GetBytes(SaltBytes);
        var hash = Rfc2898DeriveBytes.Pbkdf2(
            Encoding.UTF8.GetBytes(password), salt, iterations,
            HashAlgorithmName.SHA256, HashBytes);

        return $"pbkdf2-sha256${iterations}${Convert.ToBase64String(salt)}$" +
               Convert.ToBase64String(hash);
    }

    /// <summary>
    /// Verifies a password. Returns whether it matched, and whether the
    /// stored hash was made with fewer iterations than we now require — the
    /// caller rehashes on a successful sign-in when so.
    /// </summary>
    public static (bool Ok, bool NeedsRehash) Verify(string password, string? stored)
    {
        if (string.IsNullOrWhiteSpace(stored)) return (false, false);

        var parts = stored.Split('$');
        if (parts.Length != 4 || parts[0] != "pbkdf2-sha256") return (false, false);
        if (!int.TryParse(parts[1], out var iterations) || iterations < 1)
            return (false, false);

        byte[] salt, expected;
        try
        {
            salt = Convert.FromBase64String(parts[2]);
            expected = Convert.FromBase64String(parts[3]);
        }
        catch (FormatException)
        {
            return (false, false);
        }

        var actual = Rfc2898DeriveBytes.Pbkdf2(
            Encoding.UTF8.GetBytes(password), salt, iterations,
            HashAlgorithmName.SHA256, expected.Length);

        var ok = CryptographicOperations.FixedTimeEquals(actual, expected);
        return (ok, ok && iterations < DefaultIterations);
    }

    /// <summary>A session cookie value, and the hash that is stored for it.</summary>
    public static (string Token, byte[] Hash) NewSessionToken()
    {
        var token = Convert.ToBase64String(RandomNumberGenerator.GetBytes(32))
            .Replace('+', '-').Replace('/', '_').TrimEnd('=');
        return (token, SHA256.HashData(Encoding.UTF8.GetBytes(token)));
    }

    public static byte[] HashToken(string token) =>
        SHA256.HashData(Encoding.UTF8.GetBytes(token));

    /// <summary>
    /// A device token, and the hash that is stored for it.
    ///
    /// Same construction as a session token and deliberately a separate method,
    /// because the two have different lifetimes and different consequences: a
    /// session token expires in hours and a device token lives on a tablet in a
    /// control room for months. Sharing one function would make a change to one
    /// silently a change to the other.
    ///
    /// The plaintext is returned once and never stored. There is no way to look
    /// one up afterwards, which is the point — a token an administrator can
    /// retrieve is a token an administrator can be phished for.
    /// </summary>
    public static (string Token, byte[] Hash) NewDeviceToken() => NewSessionToken();
}
