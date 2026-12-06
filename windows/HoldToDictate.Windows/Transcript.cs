using System.Globalization;
using System.Text;
using System.Text.Json;

namespace HoldToDictate.WindowsApp;

internal sealed class Transcript
{
    private record Segment(int Revision, string Text, bool Final);
    private readonly List<string> order = [];
    private readonly Dictionary<string, Segment> segments = [];
    public string Text => string.Join(" ", order.Select(id => segments[id].Text.Trim()).Where(t => t.Length > 0));

    public void Update(JsonElement message, bool final)
    {
        string id = message.GetProperty("utterance_id").GetString()
            ?? throw new InvalidDataException("Missing transcript segment ID.");
        string text = message.GetProperty("text").GetString() ?? "";
        int revision = message.GetProperty("revision").GetInt32();
        if (segments.TryGetValue(id, out var old))
        {
            if (old.Final || revision < old.Revision || (revision == old.Revision && !final)) return;
        }
        else order.Add(id);
        segments[id] = new(revision, text, final);
    }
}

internal sealed class AntigravityTranscript
{
    private string committed = "";
    private string undecided = "";

    public bool HasCommitted => committed.Length > 0;

    public string Text
    {
        get
        {
            var residual = UndecidedResidual(committed, undecided);
            if (committed.Length == 0) return residual;
            if (residual.Length == 0) return committed;
            return JoinParts(committed, residual);
        }
    }

    public void ApplyCommitted(string text)
    {
        var trimmed = text.Trim();
        if (trimmed.Length == 0) return;
        committed = committed.Length == 0 ? trimmed : JoinParts(committed, trimmed);
        undecided = "";
    }

    public void ApplyUndecided(string text) => undecided = text.Trim();

    private static string UndecidedResidual(string prefix, string draft)
    {
        if (prefix.Length == 0 || draft.Length == 0) return draft;
        if (draft.StartsWith(prefix, StringComparison.OrdinalIgnoreCase))
            return draft[prefix.Length..].TrimStart();
        return draft;
    }

    private static string JoinParts(string left, string right)
    {
        if (left.Length == 0) return right;
        if (right.Length == 0) return left;
        if (char.IsWhiteSpace(left[^1]) || char.IsWhiteSpace(right[0])
            || right[0] is '.' or ',' or '!' or '?' or ':' or ';' or ')' or ']' or '»' or '”'
            || (IsSpacelessCjk(left[^1]) && IsSpacelessCjk(right[0])))
            return left + right;
        return left + " " + right;
    }

    private static bool IsSpacelessCjk(char c) =>
        c is (>= '\u3040' and <= '\u30FF') or (>= '\u3400' and <= '\u9FFF') or (>= '\uF900' and <= '\uFAFF');
}

internal sealed record AntigravityAccount(
    string AccessToken,
    string? ProjectId,
    string? Region,
    string? AuthMethod,
    DateTimeOffset? Expiry)
{
    public bool IsExpired(DateTimeOffset now) => Expiry is DateTimeOffset exp && exp <= now.AddSeconds(5);

    public string? QuotaProject =>
        !string.IsNullOrWhiteSpace(ProjectId)
        && !string.Equals(AuthMethod, "consumer", StringComparison.OrdinalIgnoreCase)
            ? ProjectId
            : null;

    public static AntigravityAccount LoadFrom(Func<string, byte[]?> readCredential, string? homeDirectory, DateTimeOffset now)
    {
        AntigravityAccount? expired = null;

        if (readCredential("gemini:antigravity") is byte[] credBytes)
        {
            if (TryParseBlob(credBytes, out var account))
            {
                if (!account.IsExpired(now)) return account;
                expired = account;
            }
        }

        if (!string.IsNullOrWhiteSpace(homeDirectory))
        {
            var file = Path.Combine(homeDirectory, ".gemini", "jetski-standalone-oauth-token");
            if (File.Exists(file))
            {
                try
                {
                    if (TryParseBlob(File.ReadAllBytes(file), out var account))
                    {
                        if (!account.IsExpired(now)) return account;
                        expired ??= account;
                    }
                }
                catch { /* fall through */ }
            }
        }

        if (expired is not null)
            throw new InvalidOperationException("Antigravity session expired. Open Antigravity to refresh your sign-in.");
        throw new InvalidOperationException("Sign in to Antigravity first, or choose another recognition engine in Settings.");
    }

    internal static bool TryParseBlob(byte[] bytes, out AntigravityAccount account)
    {
        account = null!;
        if (bytes.Length == 0) return false;
        if (TryParseText(Encoding.UTF8.GetString(bytes), out account)) return true;
        if (bytes.Length % 2 == 0 && TryParseText(Encoding.Unicode.GetString(bytes), out account)) return true;
        return false;
    }

    private static bool TryParseText(string text, out AntigravityAccount account)
    {
        account = null!;
        string json = text.Trim('\uFEFF', '\0', ' ', '\t', '\r', '\n');
        if (json.StartsWith("go-keyring-base64:", StringComparison.Ordinal))
        {
            try { json = Encoding.UTF8.GetString(Convert.FromBase64String(json["go-keyring-base64:".Length..])); }
            catch { return false; }
        }
        return TryParseJson(json, out account);
    }

    internal static bool TryParseJson(string json, out AntigravityAccount account)
    {
        account = null!;
        try
        {
            using var doc = JsonDocument.Parse(json);
            var root = doc.RootElement;
            if (root.ValueKind != JsonValueKind.Object) return false;

            var tokenObj = root.TryGetProperty("token", out var nested) && nested.ValueKind == JsonValueKind.Object
                ? nested
                : root;
            if (!tokenObj.TryGetProperty("access_token", out var accessProp) || accessProp.ValueKind != JsonValueKind.String)
                return false;
            var accessToken = accessProp.GetString();
            if (string.IsNullOrWhiteSpace(accessToken)) return false;

            DateTimeOffset? expiry = null;
            if (tokenObj.TryGetProperty("expiry", out var expProp) && expProp.ValueKind == JsonValueKind.String
                && DateTimeOffset.TryParse(expProp.GetString(), CultureInfo.InvariantCulture,
                    DateTimeStyles.RoundtripKind, out var parsedExpiry))
            {
                expiry = parsedExpiry;
            }

            string? projectId = GetString(root, "project_id");
            string? region = GetString(root, "region");
            string? authMethod = GetString(root, "auth_method");

            account = new(accessToken, projectId, region, authMethod, expiry);
            return true;
        }
        catch
        {
            return false;
        }
    }

    private static string? GetString(JsonElement element, string name) =>
        element.TryGetProperty(name, out var prop) && prop.ValueKind == JsonValueKind.String
            ? prop.GetString()
            : null;
}

internal static class AntigravityWire
{
    public readonly record struct ServerEvent(
        bool SetupComplete,
        string? CommittedText,
        string? UndecidedText,
        bool TurnComplete);

    public static byte[] Frame(ReadOnlySpan<byte> payload)
    {
        var framed = new byte[5 + payload.Length];
        framed[0] = 0;
        framed[1] = (byte)(payload.Length >> 24);
        framed[2] = (byte)(payload.Length >> 16);
        framed[3] = (byte)(payload.Length >> 8);
        framed[4] = (byte)payload.Length;
        payload.CopyTo(framed.AsSpan(5));
        return framed;
    }

    public static byte[] EncodeSetup(string model)
    {
        // BidiGenerateContentClientMessage.setup (1) -> BidiGenerateContentSetup:
        //   model (1)
        //   realtime_input_config (5) -> automatic_activity_detection (6) -> disabled (1) = true
        //   input_audio_transcription (8) -> language_auto (2) = {}
        var aad = FieldVarint(1, 1);
        var realtimeConfig = FieldBytes(6, aad);
        var audioTranscription = FieldBytes(2, []);
        var setup = Concat(
            FieldString(1, model),
            FieldBytes(5, realtimeConfig),
            FieldBytes(8, audioTranscription));
        return Frame(FieldBytes(1, setup));
    }

    public static byte[] EncodeActivityStart() =>
        Frame(FieldBytes(3, FieldBytes(5, [])));

    public static byte[] EncodeAudioChunk(ReadOnlySpan<byte> pcm16k)
    {
        var blob = Concat(
            FieldString(1, "audio/pcm;rate=16000"),
            FieldBytes(2, pcm16k));
        return Frame(FieldBytes(3, FieldBytes(1, blob)));
    }

    public static byte[] EncodeActivityEnd() =>
        Frame(FieldBytes(3, FieldBytes(6, [])));

    public static byte[] EncodeAudioStreamEnd() =>
        Frame(FieldBytes(3, FieldVarint(2, 1)));

    public static ServerEvent DecodeServerMessage(ReadOnlySpan<byte> message)
    {
        bool setupComplete = false;
        string? committed = null;
        string? undecided = null;
        bool turnComplete = false;

        int pos = 0;
        while (pos < message.Length)
        {
            ulong tag = ReadVarint(message, ref pos);
            int field = (int)(tag >> 3);
            int wire = (int)(tag & 7);
            if (wire == 2)
            {
                var slice = ReadLengthDelimited(message, ref pos);
                if (field == 1)
                {
                    setupComplete = true;
                }
                else if (field == 2)
                {
                    DecodeServerContent(slice, ref committed, ref undecided, ref turnComplete);
                }
            }
            else
            {
                SkipField(message, wire, ref pos);
            }
        }
        return new(setupComplete, committed, undecided, turnComplete);
    }

    private static void DecodeServerContent(ReadOnlySpan<byte> content, ref string? committed, ref string? undecided, ref bool turnComplete)
    {
        int pos = 0;
        while (pos < content.Length)
        {
            ulong tag = ReadVarint(content, ref pos);
            int field = (int)(tag >> 3);
            int wire = (int)(tag & 7);
            if (wire == 0)
            {
                ulong val = ReadVarint(content, ref pos);
                if (field == 3 && val != 0) turnComplete = true;
            }
            else if (wire == 2)
            {
                var slice = ReadLengthDelimited(content, ref pos);
                if (field == 6) committed = DecodeTranscriptionText(slice);
                else if (field == 11) undecided = DecodeTranscriptionText(slice);
            }
            else
            {
                SkipField(content, wire, ref pos);
            }
        }
    }

    private static string? DecodeTranscriptionText(ReadOnlySpan<byte> transcription)
    {
        int pos = 0;
        string? text = null;
        while (pos < transcription.Length)
        {
            ulong tag = ReadVarint(transcription, ref pos);
            int field = (int)(tag >> 3);
            int wire = (int)(tag & 7);
            if (wire == 2)
            {
                var slice = ReadLengthDelimited(transcription, ref pos);
                if (field == 1) text = Encoding.UTF8.GetString(slice);
            }
            else
            {
                SkipField(transcription, wire, ref pos);
            }
        }
        return text;
    }

    private static byte[] FieldVarint(int fieldNumber, ulong value)
    {
        using var ms = new MemoryStream(16);
        WriteVarint(ms, (ulong)(fieldNumber << 3));
        WriteVarint(ms, value);
        return ms.ToArray();
    }

    private static byte[] FieldString(int fieldNumber, string value) =>
        FieldBytes(fieldNumber, Encoding.UTF8.GetBytes(value));

    private static byte[] FieldBytes(int fieldNumber, ReadOnlySpan<byte> value)
    {
        using var ms = new MemoryStream(16 + value.Length);
        WriteVarint(ms, (ulong)((fieldNumber << 3) | 2));
        WriteVarint(ms, (ulong)value.Length);
        ms.Write(value);
        return ms.ToArray();
    }

    private static void WriteVarint(Stream stream, ulong value)
    {
        while (value >= 0x80)
        {
            stream.WriteByte((byte)((value & 0x7F) | 0x80));
            value >>= 7;
        }
        stream.WriteByte((byte)value);
    }

    private static byte[] Concat(params byte[][] parts)
    {
        int total = 0;
        foreach (var p in parts) total += p.Length;
        var result = new byte[total];
        int offset = 0;
        foreach (var p in parts)
        {
            Buffer.BlockCopy(p, 0, result, offset, p.Length);
            offset += p.Length;
        }
        return result;
    }

    private static ulong ReadVarint(ReadOnlySpan<byte> data, ref int pos)
    {
        ulong result = 0;
        int shift = 0;
        while (pos < data.Length && shift < 64)
        {
            byte b = data[pos++];
            result |= (ulong)(b & 0x7F) << shift;
            if ((b & 0x80) == 0) return result;
            shift += 7;
        }
        throw new InvalidDataException("Invalid protobuf varint.");
    }

    private static ReadOnlySpan<byte> ReadLengthDelimited(ReadOnlySpan<byte> data, ref int pos)
    {
        ulong len = ReadVarint(data, ref pos);
        if (len > (ulong)(data.Length - pos)) throw new InvalidDataException("Protobuf length out of bounds.");
        var slice = data.Slice(pos, (int)len);
        pos += (int)len;
        return slice;
    }

    private static void SkipField(ReadOnlySpan<byte> data, int wire, ref int pos)
    {
        switch (wire)
        {
            case 0: _ = ReadVarint(data, ref pos); break;
            case 1: pos += 8; break;
            case 2: _ = ReadLengthDelimited(data, ref pos); break;
            case 5: pos += 4; break;
            default: throw new InvalidDataException("Unsupported protobuf wire type.");
        }
        if (pos > data.Length) throw new InvalidDataException("Protobuf field truncated.");
    }
}
