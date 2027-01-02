using System.Globalization;
using System.IO.Compression;
using System.Security.Cryptography;
using System.Text.Json;
using QRCoder;
using SteamKit2;
using SteamKit2.Authentication;
using SteamKit2.Internal;

const uint appId = 3405340;
const int sizeLimit = 10_000_000;
const string legacyOfflineSlot = "76561197960287930";
string[] saveNames = ["progression.json", "stats.json"];
if (args.Length != 2 || args[0] is not ("login" or "sync" or "pull" or "push" or "game-version") || !Path.IsPathFullyQualified(args[1]))
    return 2;
if (args[0] == "login" && !Console.IsOutputRedirected)
    return 2;

using var timeout = new CancellationTokenSource(args[0] == "game-version" ? TimeSpan.FromSeconds(20) : TimeSpan.FromMinutes(7));
var cancellation = timeout.Token;
var client = new SteamClient();
var user = client.GetHandler<SteamUser>()!;
var cloud = client.GetHandler<SteamUnifiedMessages>()!.CreateService<Cloud>();
var manager = new CallbackManager(client);
var connected = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
var loggedOn = new TaskCompletionSource<SteamUser.LoggedOnCallback>(TaskCreationOptions.RunContinuationsAsynchronously);
var disconnected = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
using var onConnect = manager.Subscribe<SteamClient.ConnectedCallback>(_ => connected.TrySetResult());
using var onLogin = manager.Subscribe<SteamUser.LoggedOnCallback>(message => loggedOn.TrySetResult(message));
using var onDisconnect = manager.Subscribe<SteamClient.DisconnectedCallback>(_ =>
{
    disconnected.TrySetResult();
    timeout.Cancel();
});
using var http = new HttpClient(new HttpClientHandler { AllowAutoRedirect = false })
{
    Timeout = TimeSpan.FromSeconds(45)
};
var callbackLoop = Task.Run(async () =>
{
    while (!cancellation.IsCancellationRequested)
        await manager.RunWaitCallbackAsync(cancellation);
});

var stage = "connecting";
try
{
    client.Connect();
    await connected.Task.WaitAsync(cancellation);
    var operation = args[0];
    if (operation == "game-version")
    {
        user.LogOnAnonymous();
        CheckLogOn((await loggedOn.Task.WaitAsync(cancellation)).Result);
        var apps = client.GetHandler<SteamApps>()!;
        var info = await apps.PICSGetProductInfo(new SteamApps.PICSRequest(appId), null).ToTask().WaitAsync(cancellation);
        if (info.Results == null) return 1;
        foreach (var result in info.Results)
        {
            if (result.Apps.TryGetValue(appId, out var app) &&
                ulong.TryParse(app.KeyValues["depots"]["3405342"]["manifests"]["public"]["gid"].Value, out var manifest) &&
                manifest > 0)
            {
                Console.WriteLine($"game:manifest:{manifest}");
                return 0;
            }
        }
        return 1;
    }
    CloudAccount account;
    if (operation == "login")
    {
        SetStage("qr");
        var signIn = await client.Authentication.BeginAuthSessionViaQRAsync(new AuthSessionDetails
        {
            DeviceFriendlyName = "Macbonk Steam Cloud",
            IsPersistentSession = true,
        }).WaitAsync(cancellation);
        var qrLock = new object();
        var awaitingQR = true;
        void DisplayQR()
        {
            lock (qrLock)
            {
                if (!awaitingQR) return;
                using var generator = new QRCodeGenerator();
                using var data = generator.CreateQrCode(signIn.ChallengeURL, QRCodeGenerator.ECCLevel.L);
                using var qr = new AsciiQRCode(data);
                Console.WriteLine("Use the Steam Mobile App to sign in with this QR code:");
                foreach (var row in qr.GetLineByLineGraphic(1, drawQuietZones: true)) Console.WriteLine(row);
            }
        }
        signIn.ChallengeURLChanged = DisplayQR;
        DisplayQR();
        var approval = await signIn.PollingWaitForResultAsync(cancellation);
        lock (qrLock) awaitingQR = false;
        account = new CloudAccount(approval.AccountName, approval.RefreshToken);
    }
    else
    {
        SetStage("reading session");
        var input = await Console.In.ReadLineAsync(cancellation);
        account = input == null ? throw new CloudError("cloud:sign-in-required")
            : JsonSerializer.Deserialize<CloudAccount>(input) ?? throw new CloudError("cloud:sign-in-required");
    }
    Console.WriteLine("cloud:authorized");
    SetStage("login");
    user.LogOn(new SteamUser.LogOnDetails
    {
        Username = account.Username,
        AccessToken = account.Token,
        ShouldRememberPassword = true,
    });
    var login = await loggedOn.Task.WaitAsync(cancellation);
    CheckLogOn(login.Result);
    if (client.SteamID == null) throw new CloudError("cloud:login-failed");
    if (operation == "login")
    {
        Emit("account", account);
        Console.WriteLine("cloud:signed-in");
        return 0;
    }
    var accountId = client.SteamID.ConvertToUInt64().ToString(CultureInfo.InvariantCulture);
    var directory = Path.Combine(args[1], "0");
    var legacyDirectory = Path.Combine(args[1], legacyOfflineSlot);
    if (!Directory.Exists(directory) && Directory.Exists(legacyDirectory)) directory = legacyDirectory;

    SetStage("file list");
    var list = await LatestFiles();
    const string cloudRoot = "%WinAppDataLocalLow%Ved/Megabonk/Saves/CloudDir/";
    var expectedPaths = saveNames.ToDictionary(name => cloudRoot + accountId + "/" + name, name => name);
    Dictionary<string, (CCloud_AppFileInfo File, string RemoteName)> ReadSaves(CCloud_GetAppFileChangelist_Response list)
    {
        var saves = new Dictionary<string, (CCloud_AppFileInfo File, string RemoteName)>();
        foreach (var file in list.files)
        {
            if (file.persist_state != ECloudStoragePersistState.k_ECloudStoragePersistStatePersisted) continue;
            var fullPath = RemotePath(list, file);
            if (fullPath != null && expectedPaths.TryGetValue(fullPath, out var shortName))
                if (file.sha_file.Length != 20 || !saves.TryAdd(shortName, (file, fullPath)))
                    throw new CloudError("cloud:unsupported-file");
        }
        if (saves.Count != 0 && saves.Count != saveNames.Length) throw new CloudError("cloud:incomplete-cloud");
        if (saves.Count == 0 && list.files.Any(file =>
            file.persist_state == ECloudStoragePersistState.k_ECloudStoragePersistStatePersisted
            && saveNames.Contains(file.file_name.Replace('\\', '/').Split('/').Last())))
            throw new CloudError("cloud:unsupported-file");
        return saves;
    }
    var saves = ReadSaves(list);

    var local = CloudSync.ReadLocal(directory, saveNames, sizeLimit);
    string? Fingerprint(Dictionary<string, byte[]> data) => data.Count == 0 ? null :
        CloudSync.Snapshot(saveNames.Select(name => SHA1.HashData(data[name])));
    var localSnapshot = Fingerprint(local);
    void CheckLocal() => CloudSync.CheckSnapshot(localSnapshot, Fingerprint(CloudSync.ReadLocal(directory, saveNames, sizeLimit)));
    var pending = Path.Combine(args[1], ".macbonk-upload-pending");
    var cloudSnapshot = saves.Count == saveNames.Length ? CloudSync.Snapshot(saveNames.Select(name => saves[name].File.sha_file)) : null;
    if (localSnapshot == null && cloudSnapshot == null)
    {
        Console.WriteLine("cloud:no-save");
        return 0;
    }
    if (localSnapshot == cloudSnapshot)
    {
        File.Delete(pending);
        Synced("up-to-date", localSnapshot!);
        return 0;
    }
    if (operation == "sync")
    {
        operation = File.Exists(pending) && localSnapshot != null ? "conflict" : CloudSync.Choose(localSnapshot, cloudSnapshot, account.Snapshot);
        if (operation == "conflict")
        {
            Emit("conflict-detail", new
            {
                Local = saveNames.Max(name => new DateTimeOffset(File.GetLastWriteTimeUtc(Path.Combine(directory, name))).ToUnixTimeSeconds()),
                Remote = saves.Values.Select(entry => (ulong?)entry.File.time_stamp).Max(),
                LocalSnapshot = localSnapshot,
                RemoteSnapshot = cloudSnapshot,
            });
            throw new CloudError("cloud:conflict");
        }
    }
    else if (account.LocalSnapshot != localSnapshot || account.RemoteSnapshot != cloudSnapshot)
    {
        throw new CloudError("cloud:changed");
    }

    if (operation == "pull")
    {
        if (cloudSnapshot == null) throw new CloudError("cloud:incomplete-cloud");
        SetStage("download");
        var snapshot = new Dictionary<string, byte[]>();
        foreach (var (name, remote) in saves)
            snapshot.Add(name, await Download(remote.RemoteName, remote.File));
        if ((await LatestFiles()).current_change_number != list.current_change_number)
            throw new CloudError("cloud:changed");

        SetStage("local import");
        CloudSync.Import(directory, Path.Combine(Path.GetDirectoryName(args[1])!, $"CloudBackup-{Guid.NewGuid():N}"), snapshot, CheckLocal);
        File.Delete(pending);
        Synced("imported", cloudSnapshot);
    }
    else
    {
        if (localSnapshot == null) throw new CloudError("cloud:incomplete-local");
        var changes = new Dictionary<string, (byte[] Data, uint Platforms)>();
        foreach (var name in saveNames)
        {
            var data = local[name];
            if (saves.TryGetValue(name, out var remote))
            {
                if (!SHA1.HashData(data).AsSpan().SequenceEqual(remote.File.sha_file))
                    changes.Add(remote.RemoteName, (data, remote.File.platforms_to_sync));
            }
            else changes.Add(cloudRoot + accountId + "/" + name, (data, uint.MaxValue));
        }
        if (saves.Count != 0)
        {
            SetStage("cloud backup");
            var remoteSnapshot = new Dictionary<string, byte[]>();
            foreach (var (name, remote) in saves)
                remoteSnapshot.Add(name, await Download(remote.RemoteName, remote.File));
            var backup = Directory.CreateDirectory(
                Path.Combine(Path.GetDirectoryName(args[1])!, $"CloudBackup-{Guid.NewGuid():N}"));
            foreach (var (name, data) in remoteSnapshot)
                File.WriteAllBytes(Path.Combine(backup.FullName, name), data);
        }

        SetStage("upload");
        CheckLocal();
        File.WriteAllText(pending, "unverified");
        var begin = new CCloud_BeginAppUploadBatch_Request { appid = appId, machine_name = "Macbonk" };
        begin.files_to_upload.AddRange(changes.Keys);
        var batch = await cloud.BeginAppUploadBatch(begin).ToTask().WaitAsync(cancellation);
        if (batch.Result != EResult.OK) throw new CloudError("cloud:upload-failed");
        var completed = false;
        try
        {
            // Starting our own batch can reserve a new app revision before any file is sent.
            var beforeUpload = await LatestFiles();
            var revision = beforeUpload.current_change_number;
            if (revision != list.current_change_number &&
                (batch.Body.app_change_number == 0 || revision != batch.Body.app_change_number))
                throw new CloudError("cloud:changed");

            // A matching batch revision alone cannot rule out a concurrent save.
            var current = ReadSaves(beforeUpload);
            if (current.Count != saves.Count || saves.Any(entry =>
                !current.TryGetValue(entry.Key, out var file) ||
                !file.File.sha_file.AsSpan().SequenceEqual(entry.Value.File.sha_file)))
                throw new CloudError("cloud:changed");
            foreach (var (name, change) in changes)
            {
                CheckLocal();
                await Upload(name, change.Data, change.Platforms, batch.Body.batch_id);
            }
            CheckLocal();
            completed = true;
        }
        finally
        {
            var done = await cloud.CompleteAppUploadBatchBlocking(new CCloud_CompleteAppUploadBatch_Request
            {
                appid = appId, batch_id = batch.Body.batch_id,
                batch_eresult = (uint)(completed ? EResult.OK : EResult.Fail)
            }).ToTask().WaitAsync(TimeSpan.FromSeconds(12));
            if (completed && done.Result != EResult.OK) throw new CloudError("cloud:upload-failed");
        }
        SetStage("upload verification");
        for (var attempt = 0; attempt < 3; attempt++)
        {
            var refreshed = await LatestFiles();
            var confirmed = saveNames.All(name => refreshed.files.Count(file =>
                file.persist_state == ECloudStoragePersistState.k_ECloudStoragePersistStatePersisted
                && RemotePath(refreshed, file) == cloudRoot + accountId + "/" + name
                && SHA1.HashData(local[name]).AsSpan().SequenceEqual(file.sha_file)) == 1);
            if (confirmed)
            {
                CheckLocal();
                File.Delete(pending);
                Synced("exported", localSnapshot);
                return 0;
            }
            await Task.Delay(TimeSpan.FromSeconds(2), cancellation);
        }
        throw new CloudError("cloud:upload-unverified");
    }
    return 0;
}
catch (CloudError error) { Console.WriteLine(error.Message); return 1; }
catch (OperationCanceledException) when (disconnected.Task.IsCompleted) { Console.WriteLine("cloud:connection"); return 1; }
catch (OperationCanceledException) { Console.WriteLine("cloud:timeout"); return 1; }
catch (EndOfStreamException) { Console.WriteLine("cloud:integrity-failed"); return 1; }
catch (InvalidDataException) { Console.WriteLine("cloud:integrity-failed"); return 1; }
catch (AuthenticationException) { Console.WriteLine("cloud:login-failed"); return 1; }
catch (HttpRequestException) { Console.WriteLine("cloud:connection"); return 1; }
catch (Exception error) { Console.WriteLine($"cloud:failed ({stage}, {error.GetType().Name})"); return 1; }
finally
{
    user.LogOff();
    client.Disconnect();
    await timeout.CancelAsync();
    try { await callbackLoop; }
    catch (OperationCanceledException) { }
}

void SetStage(string next)
{
    stage = next;
    Console.WriteLine("session-stage:" + next);
}

static void CheckLogOn(EResult result)
{
    switch (result)
    {
        case EResult.OK: return;
        case EResult.Expired or EResult.Revoked or EResult.InvalidPassword or EResult.AccessDenied:
            throw new CloudError("cloud:sign-in-required");
        case EResult.NoConnection or EResult.ConnectFailed or EResult.RemoteDisconnect
            or EResult.ServiceUnavailable or EResult.TryAnotherCM:
            throw new CloudError("cloud:connection");
        case EResult.Timeout:
            throw new CloudError("cloud:timeout");
        default:
            throw new CloudError("cloud:login-failed");
    }
}

async Task<CCloud_GetAppFileChangelist_Response> LatestFiles()
{
    var response = await cloud.GetAppFileChangelist(new() { appid = appId }).ToTask().WaitAsync(cancellation);
    if (response.Result != EResult.OK) throw new CloudError($"cloud:unavailable ({response.Result})");
    return response.Body;
}

static void Emit<T>(string type, T value)
{
    Console.WriteLine($"cloud:{type}:{Convert.ToBase64String(JsonSerializer.SerializeToUtf8Bytes(value))}");
}



static void Synced(string result, string snapshot)
{
    Emit("snapshot", snapshot);
    Console.WriteLine("cloud:" + result);
}

static string? RemotePath(CCloud_GetAppFileChangelist_Response list, CCloud_AppFileInfo file)
{
    if (file.path_prefix_index >= list.path_prefixes.Count) return null;
    var prefix = list.path_prefixes[(int)file.path_prefix_index];
    if (prefix.Length != 0 && !prefix.EndsWith('/') && !prefix.EndsWith('%')) prefix += "/";
    return (prefix + file.file_name).Replace('\\', '/');
}

async Task<byte[]> Download(string name, CCloud_AppFileInfo file)
{
    var details = await cloud.ClientFileDownload(new() { appid = appId, filename = name })
        .ToTask().WaitAsync(cancellation);
    if (details.Result != EResult.OK || details.Body.encrypted || !details.Body.use_https ||
        file.raw_file_size is 0 or > sizeLimit || details.Body.file_size is 0 or > sizeLimit)
        throw new CloudError("cloud:unsupported-file");
    using var request = new HttpRequestMessage(HttpMethod.Get, SignedUrl(details.Body.url_host, details.Body.url_path));
    foreach (var header in details.Body.request_headers) request.Headers.TryAddWithoutValidation(header.name, header.value);
    using var reply = await http.SendAsync(request, HttpCompletionOption.ResponseHeadersRead, cancellation);
    reply.EnsureSuccessStatusCode();
    using var input = await reply.Content.ReadAsStreamAsync(cancellation);
    var data = await ReadBounded(input, (int)details.Body.file_size);
    if (data.Length != file.raw_file_size)
    {
        using var zip = new ZipArchive(new MemoryStream(data));
        using var entry = zip.Entries.Single().Open();
        data = await ReadBounded(entry, (int)file.raw_file_size);
    }
    if (data.Length != file.raw_file_size || !SHA1.HashData(data).AsSpan().SequenceEqual(file.sha_file))
        throw new CloudError("cloud:integrity-failed");
    return data;
}

async Task<byte[]> ReadBounded(Stream stream, int count)
{
    var data = new byte[count];
    await stream.ReadExactlyAsync(data, cancellation);
    if (await stream.ReadAsync(new byte[1], cancellation) != 0) throw new CloudError("cloud:integrity-failed");
    return data;
}

async Task Upload(string name, byte[] data, uint platforms, ulong batchId)
{
    var hash = SHA1.HashData(data);
    var upload = await cloud.ClientBeginFileUpload(new()
    {
        appid = appId, filename = name, file_size = (uint)data.Length, raw_file_size = (uint)data.Length,
        file_sha = hash, time_stamp = (ulong)DateTimeOffset.UtcNow.ToUnixTimeSeconds(),
        upload_batch_id = batchId, platforms_to_sync = platforms,
    }).ToTask().WaitAsync(cancellation);
    if (upload.Result != EResult.OK) throw new CloudError("cloud:upload-failed");
    var transferred = false;
    try
    {
        if (upload.Body.encrypt_file || upload.Body.block_requests.Count == 0)
            throw new CloudError("cloud:unsupported-file");
        foreach (var block in upload.Body.block_requests)
        {
            if (!block.use_https || block.http_method != 4 ||
                block.block_offset > (ulong)data.Length || block.block_length > (ulong)data.Length - block.block_offset)
                throw new CloudError("cloud:unsupported-file");
            using var request = new HttpRequestMessage(HttpMethod.Put, SignedUrl(block.url_host, block.url_path))
            {
                Content = block.explicit_body_data is { Length: > 0 }
                    ? new ByteArrayContent(block.explicit_body_data)
                    : new ByteArrayContent(data, (int)block.block_offset, (int)block.block_length),
            };
            foreach (var header in block.request_headers)
                if (!request.Headers.TryAddWithoutValidation(header.name, header.value))
                    request.Content.Headers.TryAddWithoutValidation(header.name, header.value);
            using var reply = await http.SendAsync(request, HttpCompletionOption.ResponseHeadersRead, cancellation);
            reply.EnsureSuccessStatusCode();
        }
        transferred = true;
    }
    finally
    {
        var commit = await cloud.ClientCommitFileUpload(new()
        {
            appid = appId, filename = name, file_sha = hash, transfer_succeeded = transferred
        }).ToTask().WaitAsync(TimeSpan.FromSeconds(12));
        if (transferred && (commit.Result != EResult.OK || !commit.Body.file_committed))
            throw new CloudError("cloud:upload-failed");
    }
}

static Uri SignedUrl(string host, string path)
{
    if (Uri.CheckHostName(host) != UriHostNameType.Dns || !path.StartsWith('/') || path.StartsWith("//"))
        throw new CloudError("cloud:unsupported-file");
    return new Uri("https://" + host + path);
}



sealed record CloudAccount(string Username, string Token, string? Snapshot = null,
    string? LocalSnapshot = null, string? RemoteSnapshot = null);
