# Moves files to the Recycle Bin. Reads one line of JSON for each from standard
# input, { number, path, size }, and answers with another, until there are no more.
# Loaded by windows.rb.
#
# Windows deletes a file for good when it cannot recycle it, and says nothing.
# So the shell is made to report the file before it acts (PreDeleteItem). It says
# then whether the file is going to the Recycle Bin, and is stopped if not.
#
# It does not say so if the file is merely too big, or if there is no room for it
# any more; then it deletes others that have been there for longer. So a file only
# goes if it is known to fit, and only one at a time: see standby.rb.
#
# All of this has to happen in this very process, not in another one started from
# here, and be over before it answers: then the file's second name is dropped.

$ErrorActionPreference = 'Stop'

function Answer($values) {
    $json = [Text.Encoding]::UTF8.GetBytes((ConvertTo-Json $values -Compress) + "`n")
    $output = [Console]::OpenStandardOutput()
    $output.Write($json, 0, $json.Length)
    $output.Flush()
}

$source = @'
using System;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;

namespace FileOrganizer
{
    [ComImport, Guid("43826d1e-e718-42ee-bc55-a1e261c37bfe"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    public interface IShellItem
    {
        void BindToHandler(IntPtr context, ref Guid handler, ref Guid id, out IntPtr result);
        void GetParent(out IShellItem parent);
        void GetDisplayName(uint form, [MarshalAs(UnmanagedType.LPWStr)] out string name);
        void GetAttributes(uint mask, out uint attributes);
        void Compare(IShellItem other, uint hint, out int order);
    }

    [ComImport, Guid("04b0f1a7-9490-44bc-96e1-4296a31252e2"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    public interface IFileOperationProgressSink
    {
        [PreserveSig] int StartOperations();
        [PreserveSig] int FinishOperations(int result);
        [PreserveSig] int PreRenameItem(uint flags, IShellItem item, [MarshalAs(UnmanagedType.LPWStr)] string name);
        [PreserveSig] int PostRenameItem(uint flags, IShellItem item, [MarshalAs(UnmanagedType.LPWStr)] string name, int result, IShellItem created);
        [PreserveSig] int PreMoveItem(uint flags, IShellItem item, IShellItem folder, [MarshalAs(UnmanagedType.LPWStr)] string name);
        [PreserveSig] int PostMoveItem(uint flags, IShellItem item, IShellItem folder, [MarshalAs(UnmanagedType.LPWStr)] string name, int result, IShellItem created);
        [PreserveSig] int PreCopyItem(uint flags, IShellItem item, IShellItem folder, [MarshalAs(UnmanagedType.LPWStr)] string name);
        [PreserveSig] int PostCopyItem(uint flags, IShellItem item, IShellItem folder, [MarshalAs(UnmanagedType.LPWStr)] string name, int result, IShellItem created);
        [PreserveSig] int PreDeleteItem(uint flags, IShellItem item);
        [PreserveSig] int PostDeleteItem(uint flags, IShellItem item, int result, IShellItem created);
        [PreserveSig] int PreNewItem(uint flags, IShellItem folder, [MarshalAs(UnmanagedType.LPWStr)] string name);
        [PreserveSig] int PostNewItem(uint flags, IShellItem folder, [MarshalAs(UnmanagedType.LPWStr)] string name, [MarshalAs(UnmanagedType.LPWStr)] string template, uint attributes, int result, IShellItem created);
        [PreserveSig] int UpdateProgress(uint total, uint done);
        [PreserveSig] int ResetTimer();
        [PreserveSig] int PauseTimer();
        [PreserveSig] int ResumeTimer();
    }

    [ComImport, Guid("947aab5f-0a5c-4c13-b4d6-4bf7836fc9f8"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    public interface IFileOperation
    {
        uint Advise(IFileOperationProgressSink sink);
        void Unadvise(uint cookie);
        void SetOperationFlags(uint flags);
        void SetProgressMessage([MarshalAs(UnmanagedType.LPWStr)] string message);
        void SetProgressDialog(IntPtr dialog);
        void SetProperties(IntPtr properties);
        void SetOwnerWindow(IntPtr window);
        void ApplyPropertiesToItem(IShellItem item);
        void ApplyPropertiesToItems(IntPtr items);
        void RenameItem(IShellItem item, [MarshalAs(UnmanagedType.LPWStr)] string name, IFileOperationProgressSink sink);
        void RenameItems(IntPtr items, [MarshalAs(UnmanagedType.LPWStr)] string name);
        void MoveItem(IShellItem item, IShellItem folder, [MarshalAs(UnmanagedType.LPWStr)] string name, IFileOperationProgressSink sink);
        void MoveItems(IntPtr items, IShellItem folder);
        void CopyItem(IShellItem item, IShellItem folder, [MarshalAs(UnmanagedType.LPWStr)] string name, IFileOperationProgressSink sink);
        void CopyItems(IntPtr items, IShellItem folder);
        void DeleteItem(IShellItem item, IFileOperationProgressSink sink);
        void DeleteItems(IntPtr items);
        void NewItem(IShellItem folder, uint attributes, [MarshalAs(UnmanagedType.LPWStr)] string name, [MarshalAs(UnmanagedType.LPWStr)] string template, IFileOperationProgressSink sink);
        [PreserveSig] int PerformOperations();
        [return: MarshalAs(UnmanagedType.Bool)] bool GetAnyOperationsAborted();
    }

    [ComImport, Guid("3ad05575-8857-4850-9277-11b85bdb8e09")]
    public class FileOperation { }

    public class Sink : IFileOperationProgressSink
    {
        const int Ok = 0;
        const int Abort = unchecked((int)0x80004004);
        const uint RecycleIfPossible = 0x80; // TSF_DELETE_RECYCLE_IF_POSSIBLE

        public bool Refused;
        public bool Deleted;
        public string Location;

        public int PreDeleteItem(uint flags, IShellItem item)
        {
            if ((flags & RecycleIfPossible) != 0) return Ok;
            Refused = true;
            return Abort;
        }

        public int PostDeleteItem(uint flags, IShellItem item, int result, IShellItem created)
        {
            if (result < 0) return Ok;
            Deleted = true;
            if (created != null) created.GetDisplayName(0x80058000, out Location); // SIGDN_FILESYSPATH
            return Ok;
        }

        public int StartOperations() { return Ok; }
        public int FinishOperations(int result) { return Ok; }
        public int PreRenameItem(uint flags, IShellItem item, string name) { return Abort; }
        public int PostRenameItem(uint flags, IShellItem item, string name, int result, IShellItem created) { return Ok; }
        public int PreMoveItem(uint flags, IShellItem item, IShellItem folder, string name) { return Abort; }
        public int PostMoveItem(uint flags, IShellItem item, IShellItem folder, string name, int result, IShellItem created) { return Ok; }
        public int PreCopyItem(uint flags, IShellItem item, IShellItem folder, string name) { return Abort; }
        public int PostCopyItem(uint flags, IShellItem item, IShellItem folder, string name, int result, IShellItem created) { return Ok; }
        public int PreNewItem(uint flags, IShellItem folder, string name) { return Abort; }
        public int PostNewItem(uint flags, IShellItem folder, string name, string template, uint attributes, int result, IShellItem created) { return Ok; }
        public int UpdateProgress(uint total, uint done) { return Ok; }
        public int ResetTimer() { return Ok; }
        public int PauseTimer() { return Ok; }
        public int ResumeTimer() { return Ok; }
    }

    public static class Input
    {
        [DllImport("kernel32.dll")]
        static extern IntPtr GetStdHandle(int which);

        [DllImport("kernel32.dll")]
        static extern bool PeekNamedPipe(IntPtr pipe, IntPtr buffer, int size, IntPtr read, out uint available, IntPtr left);

        // Waits until there is something to read, and returns false if there never will be. Just
        // reading does not do: on the kind of pipe that Ruby makes, a read that has to wait never
        // returns, not even when the other end is closed.
        public static bool Arrives()
        {
            uint available;
            while (PeekNamedPipe(GetStdHandle(-10), IntPtr.Zero, 0, IntPtr.Zero, out available, IntPtr.Zero))
            {
                if (available > 0) return true;
                Thread.Sleep(10);
            }
            return false;
        }
    }

    public static class RecycleBin
    {
        // FOF_SILENT, FOF_NOCONFIRMATION, FOF_ALLOWUNDO, FOF_NOCONFIRMMKDIR and FOF_NOERRORUI, then
        // FOFX_RECYCLEONDELETE, FOFX_EARLYFAILURE and FOFX_ADDUNDORECORD
        const uint Flags = 0x4 | 0x10 | 0x40 | 0x200 | 0x400 | 0x00080000 | 0x00100000 | 0x20000000;

        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        static extern bool GetVolumePathNameW(string path, StringBuilder root, int length);

        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        static extern bool GetVolumeNameForVolumeMountPointW(string root, StringBuilder name, int length);

        public static string Root(string path)
        {
            var root = new StringBuilder(1024);
            return GetVolumePathNameW(path, root, root.Capacity) ? root.ToString() : null;
        }

        // The {...} under which the Recycle Bin of the disk has its settings.
        public static string Volume(string root)
        {
            var name = new StringBuilder(64);
            if (!GetVolumeNameForVolumeMountPointW(root, name, name.Capacity)) return null;
            return Regex.Match(name.ToString(), @"\{[^}]+\}").Value;
        }

        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        static extern bool GetDiskFreeSpaceExW(string root, IntPtr free, out long total, IntPtr allFree);

        // How many bytes the disk has for this user, or -1 if Windows does not say.
        public static long Size(string root)
        {
            long total;
            return GetDiskFreeSpaceExW(root, IntPtr.Zero, out total, IntPtr.Zero) ? total : -1;
        }

        [DllImport("shell32.dll", CharSet = CharSet.Unicode)]
        static extern int SHQueryRecycleBinW(string root, [In, Out] byte[] info);

        // How many bytes are in the Recycle Bin of the disk, or -1 if Windows does not say.
        public static long Holds(string root)
        {
            // SHQUERYRBINFO: its own size, the bytes and the items, without a gap only on 32 bits
            var size = IntPtr.Size == 8 ? 24 : 20;
            var info = new byte[size];
            BitConverter.GetBytes(size).CopyTo(info, 0);
            return SHQueryRecycleBinW(root, info) < 0 ? -1 : BitConverter.ToInt64(info, size - 16);
        }

        [DllImport("shell32.dll", CharSet = CharSet.Unicode, PreserveSig = false)]
        static extern void SHCreateItemFromParsingName(string path, IntPtr context, ref Guid id, out IShellItem item);

        public static Sink Put(string path, out int result, out bool aborted)
        {
            Guid id = typeof(IShellItem).GUID;
            IShellItem item;
            SHCreateItemFromParsingName(path, IntPtr.Zero, ref id, out item);
            var sink = new Sink();
            var operation = (IFileOperation)new FileOperation();
            try
            {
                operation.SetOperationFlags(Flags);
                operation.DeleteItem(item, sink);
                result = operation.PerformOperations();
                aborted = operation.GetAnyOperationsAborted();
                return sink;
            }
            finally
            {
                // Or else they might hold on to the folder or its disk while this waits for more.
                Marshal.FinalReleaseComObject(operation);
                Marshal.FinalReleaseComObject(item);
            }
        }
    }
}
'@

$windows = 'Software\Microsoft\Windows\CurrentVersion'
$settings = "HKCU:\$windows\Explorer\BitBucket"
$policies = "HKCU:\$windows\Policies\Explorer", "HKLM:\$windows\Policies\Explorer"

# All that is set for the Recycle Bins, to see whether it changes.
function Settings {
    $keys = Get-ItemProperty (@("$settings\Volume\*", "$settings\KnownFolder\*") + $policies) -ErrorAction SilentlyContinue
    return ($keys | ForEach-Object {
        "$($_.PSPath) $($_.MaxCapacity) $($_.NukeOnDelete) $($_.RecycleBinSize) $($_.NoRecycleFiles)"
    }) -join ' '
}

# How many bytes may be in the Recycle Bin of a disk. That is set in MB, or laid down
# by an administrator as a share of the disk, in percent. As long as neither is, it is
# the smallest share that Windows takes by itself.
function Room($volume, $root) {
    $set = (Get-ItemProperty "$settings\Volume\$volume" -ErrorAction SilentlyContinue).MaxCapacity
    $shares = @($policies | ForEach-Object { (Get-ItemProperty $_ -ErrorAction SilentlyContinue).RecycleBinSize } |
        Where-Object { $_ -ne $null })
    if ($set -eq $null -and $shares.Count -eq 0) { $shares = @(5) }

    $limits = @($shares | ForEach-Object { [FileOrganizer.RecycleBin]::Size($root) * $_ / 100 })
    if ($set -ne $null) { $limits += [long]$set * 1MB }
    return ($limits | Measure-Object -Minimum).Minimum
}

# What the Recycle Bins of the disks held when last asked, along with what has
# gone there from here since. Asking takes longer the more there is.
$bins = @{}

function Look($volume, $root) {
    $bins[$volume] = @{ bytes = [FileOrganizer.RecycleBin]::Holds($root); since = [Diagnostics.Stopwatch]::StartNew() }
    return $bins[$volume]
}

# Why the file does not fit, if so.
function Obstacle($question) {
    $root = [FileOrganizer.RecycleBin]::Root($question.path)
    $volume = if ($root) { [FileOrganizer.RecycleBin]::Volume($root) }
    $unknown = 'its folder has none, or Windows does not say how much fits into it'
    if (-not $volume) { return $unknown }

    # In this order: Windows sets a size when it is first asked, if there is none.
    $bin = if ($bins[$volume]) { $bins[$volume] } else { Look $volume $root }
    $room = Room $volume $root
    if ($room -lt 0) { return $unknown }
    if ($question.size -ge $room) { return 'it is too big for the Recycle Bin' }

    $tight = 2 * ($bin.bytes + $question.size) -ge $room
    if ($tight -or $bin.since.Elapsed.TotalSeconds -gt 5) { $bin = Look $volume $root }
    if ($bin.bytes -lt 0) { return $unknown }
    if ($bin.bytes + $question.size -ge $room) { return 'it is full, and Windows would delete older files in it to make room' }
    $bin.bytes += $question.size
}

$InUse = 0x80270027 # COPYENGINE_E_SHARING_VIOLATION_SRC

function Recycle($question) {
    $obstacle = Obstacle $question
    if ($obstacle) { return @{ unavailable = $obstacle } }

    $result = 0
    $aborted = $false
    $sink = [FileOrganizer.RecycleBin]::Put($question.path, [ref]$result, [ref]$aborted)

    if ($sink.Refused) { return @{ unavailable = 'Windows would delete it for good instead' } }
    if ($sink.Location) { return @{ location = $sink.Location } }
    if ($sink.Deleted) { return @{ deleted = $true } }
    if ($result -eq $InUse) { return @{ message = 'another program is using it' } }
    if ($result -ne 0) { return @{ message = [Runtime.InteropServices.Marshal]::GetExceptionForHR($result).Message } }
    return @{ message = 'Windows stopped without giving a reason' }
}

try { Add-Type -TypeDefinition $source }
catch { Answer @{ unavailable = 'this computer does not let PowerShell reach it' }; return }

$reader = New-Object IO.StreamReader([Console]::OpenStandardInput(), (New-Object Text.UTF8Encoding($false)))
$known = Settings
while ([FileOrganizer.Input]::Arrives()) {
    # The shell read them once and would go on by those.
    if ((Settings) -ne $known) { Answer @{ outdated = $true }; return }

    $question = $null
    try {
        $question = $reader.ReadLine() | ConvertFrom-Json
        $answer = Recycle $question
    }
    catch { $answer = @{ message = $_.Exception.GetBaseException().Message } }
    $answer.number = $question.number
    $answer.more = $true
    Answer $answer
}
