using System.Text.Json;
using HoldToDictate.WindowsApp;

static void Check(bool condition, string description)
{
    if (!condition) throw new InvalidOperationException(description);
}

static void Reject(Action operation)
{
    try { operation(); }
    catch (FormatException) { return; }
    throw new InvalidOperationException("Invalid setting was accepted.");
}

var command = Hotkey.Parse(" ctrl + SHIFT + k ");
Check(command.Mods == 6 && command.Key == 'K', "Shortcut parsing");
Check(Hotkey.Parse("alt+f11").Key == 0x7A, "Function key parsing");
Check(Hotkey.Parse("Win+Space").Key == 0x20, "Space key parsing");
Reject(() => Hotkey.Parse("K"));
Reject(() => Hotkey.Parse("Ctrl+Ctrl+K"));
Reject(() => Hotkey.Parse("Ctrl+F12"));
Reject(() => Hotkey.Parse("Ctrl+"));
var held = new HashSet<int> { 'K', 0x10, 0x11 };
Check(command.IsHeld(held.Contains), "All bind keys held");
held.Remove(0x10);
Check(!command.IsHeld(held.Contains), "Lifting a modifier ends the hold");
held.Add(0x10);
held.Remove('K');
Check(!command.IsHeld(held.Contains), "Lifting the main key ends the hold");
new Settings().Validate();
(new Settings { Engine = "codex" }).Validate();
(new Settings { Engine = "antigravity" }).Validate();
Reject(() => (new Settings { OverlayWidth = 900 }).Validate());
Reject(() => (new Settings { Accent = "#invalid" }).Validate());
Reject(() => (new Settings { Engine = "unset" }).Validate());
Check(!new Settings().PasteAutomatically && new Settings().Engine == "onDevice", "Consent-sensitive defaults");

var transcript = new Transcript();
void Update(string id, string text, int revision, bool final = false)
{
    using var message = JsonDocument.Parse(JsonSerializer.Serialize(new { utterance_id = id, text, revision }));
    transcript.Update(message.RootElement, final);
}
Update("1", " hello ", 1);
Update("2", " world ", 1);
Update("1", "stale", 0);
Check(transcript.Text == "hello world", "Out-of-order events ignored");
Update("1", "Hello,", 1, true);
Update("1", "late", 2);
Update("2", "world!", 2, true);
Update("3", "   ", 1, true);
Check(transcript.Text == "Hello, world!", "Final segments are immutable and empty segments ignored");
Update("4", "Привет", 1, true);
Check(transcript.Text == "Hello, world! Привет", "Non-Latin text preserved");

// Antigravity account parsing (nested, flat, UTF-16LE, go-keyring-base64, expiry, quota project)
var now = DateTimeOffset.Parse("2026-12-06T10:00:00Z");
Check(AntigravityAccount.TryParseJson(
    """{"token":{"access_token":"tok-1","expiry":"2026-12-06T11:00:00Z"},"auth_method":"consumer","project_id":"ignored-for-consumer"}""",
    out var consumer) && consumer.AccessToken == "tok-1" && !consumer.IsExpired(now) && consumer.QuotaProject is null,
    "Antigravity nested consumer token parsing");
Check(AntigravityAccount.TryParseJson(
    """{"access_token":"tok-2","expiry":"2026-12-06T09:00:00Z","auth_method":"enterprise","project_id":"my-proj","region":"us-central1"}""",
    out var enterprise) && enterprise.AccessToken == "tok-2" && enterprise.IsExpired(now)
    && enterprise.QuotaProject == "my-proj" && enterprise.Region == "us-central1",
    "Antigravity flat enterprise token parsing and expiry check");
var utf16Blob = System.Text.Encoding.Unicode.GetBytes("""{"token":{"access_token":"tok-utf16"}}""");
Check(AntigravityAccount.TryParseBlob(utf16Blob, out var fromUtf16) && fromUtf16.AccessToken == "tok-utf16",
    "Antigravity UTF-16LE credential blob parsing");
var b64Blob = System.Text.Encoding.UTF8.GetBytes("go-keyring-base64:" + Convert.ToBase64String(
    System.Text.Encoding.UTF8.GetBytes("""{"token":{"access_token":"tok-b64"}}""")));
Check(AntigravityAccount.TryParseBlob(b64Blob, out var fromB64) && fromB64.AccessToken == "tok-b64",
    "Antigravity go-keyring-base64 credential parsing");
Check(!AntigravityAccount.TryParseJson("""{"token":{"access_token":""}}""", out _),
    "Empty Antigravity access token rejected");
var loaded = AntigravityAccount.LoadFrom(
    _ => System.Text.Encoding.UTF8.GetBytes("""{"token":{"access_token":"tok-fresh","expiry":"2026-12-06T11:00:00Z"}}"""),
    null, now);
Check(loaded.AccessToken == "tok-fresh", "Antigravity LoadFrom keyring");

// Antigravity wire framing and protobuf decoding
var setupFrame = AntigravityWire.EncodeSetup("models/proactive-observer-v10");
Check(setupFrame[0] == 0 && setupFrame.Length > 5, "Antigravity setup gRPC frame");
var audioFrame = AntigravityWire.EncodeAudioChunk(new byte[320]);
Check(audioFrame[0] == 0 && audioFrame.Length > 325, "Antigravity audio gRPC frame");
Check(AntigravityWire.EncodeActivityStart().Length > 5 && AntigravityWire.EncodeActivityEnd().Length > 5
    && AntigravityWire.EncodeAudioStreamEnd().Length > 5, "Antigravity control frames");
var setupCompleteEv = AntigravityWire.DecodeServerMessage([0x0A, 0x00]); // field 1 empty message
Check(setupCompleteEv.SetupComplete && setupCompleteEv.CommittedText is null, "Decode SetupComplete");
var committedBytes = System.Text.Encoding.UTF8.GetBytes("Привет, мир!");
var innerTx = new byte[2 + committedBytes.Length];
innerTx[0] = 0x0A; innerTx[1] = (byte)committedBytes.Length;
Buffer.BlockCopy(committedBytes, 0, innerTx, 2, committedBytes.Length);
var serverContent = new byte[2 + innerTx.Length + 2];
serverContent[0] = 0x32; serverContent[1] = (byte)innerTx.Length; // field 6 (input_transcription)
Buffer.BlockCopy(innerTx, 0, serverContent, 2, innerTx.Length);
serverContent[2 + innerTx.Length] = 0x18; serverContent[3 + innerTx.Length] = 0x01; // field 3 (turn_complete=true)
var serverMsg = new byte[2 + serverContent.Length];
serverMsg[0] = 0x12; serverMsg[1] = (byte)serverContent.Length; // field 2 (server_content)
Buffer.BlockCopy(serverContent, 0, serverMsg, 2, serverContent.Length);
var decoded = AntigravityWire.DecodeServerMessage(serverMsg);
Check(!decoded.SetupComplete && decoded.CommittedText == "Привет, мир!" && decoded.TurnComplete,
    "Decode ServerContent input_transcription and turn_complete");

// Antigravity transcript merging
var agTx = new AntigravityTranscript();
agTx.ApplyUndecided("Привет");
Check(agTx.Text == "Привет", "Antigravity undecided draft");
agTx.ApplyCommitted("Привет, мир.");
Check(agTx.Text == "Привет, мир.", "Antigravity committed replaces draft");
agTx.ApplyUndecided("Привет, мир. Как дела?");
Check(agTx.Text == "Привет, мир. Как дела?", "Antigravity overlapping undecided deduplicated");
agTx.ApplyCommitted("Как дела?");
Check(agTx.Text == "Привет, мир. Как дела?", "Antigravity multi-sentence commit");

Console.WriteLine("Windows smoke: settings, hotkey press/release, Codex and Antigravity checks passed.");
