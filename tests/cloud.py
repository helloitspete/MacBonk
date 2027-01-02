"""Compile the real sync routine with a deterministic in-memory Steam transport."""
import base64, hashlib, json, pathlib, shutil, subprocess, tempfile

src = pathlib.Path('app/SteamCloud')
temp = tempfile.TemporaryDirectory()
root = pathlib.Path(temp.name)
for file in ['CloudSync.cs', 'MacbonkCloud.csproj']:
    shutil.copy(src/file, root/file)
s = (src/'Program.cs').read_text()
def between(a,b):
    return s[s.index(a):s.index(b,s.index(a))]
code = s[:s.index('if (args.Length')] + '''
var stage = "";
var mode = args[2];
var operation = args[0];
var account = JsonSerializer.Deserialize<CloudAccount>(args[3])!;
var accountId = args[4];
var cancellation = CancellationToken.None;
int reads = 0;
var disconnected = new TaskCompletionSource();
var fakeFiles = new Dictionary<string, byte[]>();
foreach(var name in saveNames)
    if(File.Exists("remote/"+name)) fakeFiles[name] = File.ReadAllBytes("remote/"+name);
try {
    if (mode.StartsWith("auth")) CheckLogOn(Enum.Parse<EResult>(mode.Substring(4)));
    if (mode == "short") await ReadBounded(new MemoryStream([1]), 2);
    if (mode == "long") await ReadBounded(new MemoryStream([1,2]), 1);
''' + between('    var directory =','        var batch =') + '''
        var batch = new { Body = new { batch_id = 1UL, app_change_number = 1UL } };
''' + between('        var completed = false;', '            var done =') + '''
            if (completed && mode == "commit") throw new CloudError("cloud:upload-failed");
''' + between('        }\n        SetStage("upload verification")','finally\n{\n    user.LogOff') + between('void SetStage','async Task<CCloud_Get') + between('static void Emit','async Task<byte[]> Download') + between('async Task<byte[]> ReadBounded','async Task Upload') + '''
Task<CCloud_GetAppFileChangelist_Response> LatestFiles()
{
    reads++;
    var list = new CCloud_GetAppFileChangelist_Response();
    if (mode.StartsWith("batch") && reads>1) list.current_change_number=1;
    if (mode=="batch-edit" && reads==2) fakeFiles["stats.json"] = [99];
    if (mode=="race" && reads>1) list.current_change_number=2;
    if (mode=="mixed" && reads>=3) fakeFiles["stats.json"] = [99];
    list.path_prefixes.Add("%WinAppDataLocalLow%Ved/Megabonk/Saves/CloudDir/"+(mode=="foreign"?"other":accountId)+"/");
    foreach (var (name,bytes) in fakeFiles)
        list.files.Add(new() { file_name=name, path_prefix_index=0, sha_file=SHA1.HashData(bytes),
          persist_state=ECloudStoragePersistState.k_ECloudStoragePersistStatePersisted });
    return Task.FromResult(list);
}
Task<byte[]> Download(string path,CCloud_AppFileInfo file)
{
    if (mode=="localrace") File.WriteAllText(Path.Combine(args[1],"0","stats.json"),"new");
    return Task.FromResult(fakeFiles[Path.GetFileName(path)]);
}
Task Upload(string path,byte[] bytes,uint platforms,ulong batchId)
{
    if(mode is "batch-edit" or "race") throw new Exception("unexpected upload");
    if(mode=="partial" && path.EndsWith("stats.json")) throw new CloudError("cloud:upload-failed");
    fakeFiles[Path.GetFileName(path)]=bytes;
    File.WriteAllBytes("remote/"+Path.GetFileName(path),bytes);
    return Task.CompletedTask;
}
''' + s[s.index('sealed record CloudAccount'):]
(root/'Program.cs').write_text(code)
subprocess.run(['dotnet','build','-p:NuGetAudit=false','--ignore-failed-sources'],cwd=root,check=True)
names=['progression.json','stats.json']
def snapshot(pair):
    return ':'.join(hashlib.sha1(x.encode()).hexdigest().upper() for x in pair) if pair else None
def run(local,remote,expected,baseline=None,mode='ok',op='sync',confirm=None,account='A'):
    folder=pathlib.Path(tempfile.mkdtemp(dir=root))
    for path,values in [('local/0',local),('remote',remote)]:
        (folder/path).mkdir(parents=True)
        for name,value in zip(names,values):
            (folder/path/name).write_text(value)
    auth=dict(Username=account,Token='fixture',Snapshot=snapshot(baseline))
    if confirm: auth.update(LocalSnapshot=snapshot(confirm[0]),RemoteSnapshot=snapshot(confirm[1]))
    r=subprocess.run([root/'bin/Debug/net10.0/MacbonkCloud',op,folder/'local',mode,json.dumps(auth),account],cwd=folder,capture_output=True,text=True)
    assert 'cloud:'+expected in r.stdout.splitlines(),(expected,r.stdout,r.stderr)
    assert r.returncode == (0 if expected in ('imported','exported','no-save','up-to-date') else 1)
    def contents(path): return [(folder/path/n).read_text() for n in names if (folder/path/n).exists()]
    if expected=='conflict':
        detail=json.loads(base64.b64decode(r.stdout.split('cloud:conflict-detail:')[1].splitlines()[0]))
        assert (detail['Remote'] is None)==(not remote)
    if expected=='imported':
        assert contents('local/0')==remote
        if local: assert contents(next(folder.glob('CloudBackup-*')))==local
    elif mode!='localrace': assert contents('local/0')==local
    else: assert contents('local/0')==[local[0],'new']
    if expected=='exported': assert contents('remote')==local
    elif mode not in ('mixed','partial','commit'): assert contents('remote')==remote
    if mode in ('partial','mixed','commit'): assert (folder/'local/.macbonk-upload-pending').exists()
    print(account,mode,op,expected)
a=['a','1']
b=['b','2']
run([],[],'no-save')
run(a,a,'up-to-date')
run(a,[],'conflict',a)
run(a,[],'conflict',account='B')
run(a,b,'conflict',account='B')
run(a,[],'exported',op='push',confirm=(a,[]),account='B')
run(a,b,'changed',op='push',confirm=(a,[]))
run([],a,'imported')
run(a,b,'imported',a)
run(b,a,'exported',a)
run(a,b,'conflict',['x','3'])
run(a[:1],b,'incomplete-local')
run(a,b[:1],'incomplete-cloud')
run(a,b,'unsupported-file',mode='foreign')
for mode in ['race','localrace']: run(a,b,'changed',a,mode)
run(b,a,'changed',a,'race')
run(b,a,'exported',mode='batch',op='push',confirm=(b,a))
run(b,[],'exported',mode='batch',op='push',confirm=(b,[]))
run(b,a,'changed',mode='batch-edit',op='push',confirm=(b,a))
run(['b','1'],a,'upload-unverified',a,'mixed')
for mode in ['partial','commit']: run(b,a,'upload-failed',a,mode)
for mode in ['short','long']: run([],[],'integrity-failed',mode=mode)
for code,result in [('OK','no-save'),('NoConnection','connection'),('ServiceUnavailable','connection'),('Timeout','timeout'),('Revoked','sign-in-required'),('Expired','sign-in-required'),('AccountLogonDenied','login-failed')]:
    run([],[],result,mode='auth'+code)
