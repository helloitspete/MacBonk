using System.Runtime.InteropServices;

static class CloudSync
{
    public static string Choose(string? local, string? remote, string? lastSynced)
    {
        if (local == null) return remote == null ? "none" : "pull";
        // An offline slot can belong to a previous Steam account.
        if (remote == null) return "conflict";
        if (local == remote) return "none";
        if (remote == lastSynced) return "push";
        if (local == lastSynced) return "pull";
        return "conflict";
    }

    public static void CheckSnapshot(string? expected, string? actual)
    {
        if (expected != actual) throw new CloudError("cloud:changed");
    }

    public static string Snapshot(IEnumerable<byte[]> hashes) => string.Join(":", hashes.Select(Convert.ToHexString));

    public static Dictionary<string, byte[]> ReadLocal(string directory, string[] names, int limit)
    {
        if (new DirectoryInfo(directory).LinkTarget != null) throw new CloudError("cloud:incomplete-local");
        var result = new Dictionary<string, byte[]>();
        foreach (var name in names)
        {
            var info = new FileInfo(Path.Combine(directory, name));
            if (info.LinkTarget != null) throw new CloudError("cloud:incomplete-local");
            if (!info.Exists) continue;
            if (info.Length is <= 0 || info.Length > limit) throw new CloudError("cloud:incomplete-local");
            result.Add(name, File.ReadAllBytes(info.FullName));
        }
        if (result.Count != 0 && result.Count != names.Length) throw new CloudError("cloud:incomplete-local");
        return result;
    }

    [DllImport("libSystem.B.dylib", SetLastError = true)]
    static extern int renamex_np(string from, string to, uint flags);

    public static void Import(string directory, string backup, Dictionary<string, byte[]> files, Action recheck)
    {
        // Before the swap this is a staging directory. After it, this is the backup.
        Directory.CreateDirectory(Path.GetDirectoryName(directory)!);
        Directory.CreateDirectory(backup);
        foreach (var (name, data) in files) File.WriteAllBytes(Path.Combine(backup, name), data);
        recheck();
        if (!Directory.Exists(directory)) Directory.Move(backup, directory);
        else if (renamex_np(backup, directory, 2 /* RENAME_SWAP */) != 0)
            throw new CloudError("cloud:incomplete-local");
    }
}

sealed class CloudError(string code) : Exception(code);
