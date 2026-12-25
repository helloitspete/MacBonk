static class CloudSync
{
    public static string Choose(string? local, string? remote, string? lastSynced)
    {
        if (local == null) return remote == null ? "none" : "pull";
        if (remote == null) return lastSynced == null ? "push" : "conflict";
        if (local == remote) return "none";
        if (remote == lastSynced) return "push";
        if (local == lastSynced) return "pull";
        return "conflict";
    }
}
