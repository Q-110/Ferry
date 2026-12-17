using System.Security.Cryptography;

namespace Ferry.Core.Security;

/**
 * 配对令牌生成与摘要
 */
public static class TokenTools
{
    public static string CreateToken()
    {
        return Base64UrlEncode(
            RandomNumberGenerator.GetBytes(32));
    }

    public static string CreatePairingCode()
    {
        const string alphabet = "ABCDEFGHJKLMNPQRSTUVWXYZ23456789";
        var characters = new char[8];
        for (var index = 0; index < characters.Length; index++)
        {
            characters[index] = alphabet[
                RandomNumberGenerator.GetInt32(alphabet.Length)];
        }

        return new string(characters);
    }

    public static string Hash(string token)
    {
        return Convert.ToHexString(
            SHA256.HashData(
                System.Text.Encoding.UTF8.GetBytes(token)))
            .ToLowerInvariant();
    }

    public static bool FixedTimeEquals(string left, string right)
    {
        var leftBytes = System.Text.Encoding.UTF8.GetBytes(left);
        var rightBytes = System.Text.Encoding.UTF8.GetBytes(right);
        return CryptographicOperations.FixedTimeEquals(
            leftBytes,
            rightBytes);
    }

    private static string Base64UrlEncode(byte[] value)
    {
        return Convert.ToBase64String(value)
            .TrimEnd('=')
            .Replace('+', '-')
            .Replace('/', '_');
    }
}
