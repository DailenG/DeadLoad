# ENG-01 (decision 5): the engine runs as SYSTEM but acts inside folders a standard user owns.
# Checking a path and then acting on the same path again lets that user swap a folder for a
# junction in between and point SYSTEM somewhere else. Every write and delete in a group
# therefore goes through SafeTree: it opens each folder from the anchor (the profile folder or
# volume root the group was resolved from) down to the target, one name at a time relative to
# the folder above it, never following a reparse point, and holds those handles without
# FILE_SHARE_DELETE so no folder in the chain can be renamed, deleted or replaced until the act
# is done. The target itself is opened relative to its held folder, checked by handle, and
# deleted, written or renamed through that handle. C# 5 only: Windows PowerShell 5.1 compiles
# this with the .NET Framework compiler.

if (-not ('DeadLoad.Native.SafeTree' -as [type]))
{
    Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.IO;
using System.Runtime.InteropServices;
using Microsoft.Win32.SafeHandles;

namespace DeadLoad.Native
{
    // A refused act. Reason is the skip reason the run reports (Reparse, Changed, Missing,
    // Locked, OutsideAnchor); any other failure is a plain IOException.
    public class SafeTreeException : IOException
    {
        private readonly string reason;
        private readonly string path;

        public SafeTreeException(string reason, string path, string message) : base(message)
        {
            this.reason = reason;
            this.path = path;
        }

        public string Reason { get { return reason; } }
        public string Path { get { return path; } }
    }

    public sealed class FileFacts
    {
        public int Attributes { get; internal set; }
        public bool ReparsePoint { get; internal set; }
        public bool Directory { get; internal set; }
        public long Length { get; internal set; }
        public long Links { get; internal set; }
        public DateTime CreationTimeUtc { get; internal set; }
        public DateTime LastWriteTimeUtc { get; internal set; }
    }

    public sealed class SafeTree : IDisposable
    {
        public const uint AccessRead = 0x00100081;        // SYNCHRONIZE | FILE_READ_ATTRIBUTES | FILE_READ_DATA
        public const uint AccessDelete = 0x00110180;      // SYNCHRONIZE | DELETE | FILE_READ/WRITE_ATTRIBUTES
        public const uint AccessReadDelete = 0x00110181;  // both of the above
        public const uint ShareNone = 0;
        public const uint ShareRead = 1;

        private const uint AccessWrite = 0x00110187;      // SYNCHRONIZE | DELETE | read, write, append data and attributes
        private const uint AccessFolder = 0x001000A0;     // SYNCHRONIZE | FILE_READ_ATTRIBUTES | FILE_TRAVERSE
        private const uint AccessRemove = 0x00110081;     // SYNCHRONIZE | DELETE | FILE_READ_ATTRIBUTES | FILE_LIST_DIRECTORY
        // Read and write sharing only: without FILE_SHARE_DELETE nobody can rename or delete a
        // held folder, which is what keeps the chain in place.
        private const uint ShareFolder = 3;
        private const uint ShareFolderRemove = 1;

        private const uint FileOpen = 1;
        private const uint FileCreate = 2;
        private const uint FileOpenIf = 3;
        private const uint OptionsFolder = 0x00204021;    // DIRECTORY_FILE | SYNCHRONOUS_IO_NONALERT | OPEN_FOR_BACKUP_INTENT | OPEN_REPARSE_POINT
        private const uint OptionsFile = 0x00200060;      // NON_DIRECTORY_FILE | SYNCHRONOUS_IO_NONALERT | OPEN_REPARSE_POINT
        private const uint AttributeReparse = 0x400;
        private const uint AttributeDirectory = 0x10;

        private readonly string anchor;
        private readonly string root;
        private readonly Dictionary<string, SafeFileHandle> held = new Dictionary<string, SafeFileHandle>(StringComparer.OrdinalIgnoreCase);
        private readonly Dictionary<string, string> finals = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);

        public SafeTree(string anchor, string root)
        {
            this.anchor = Normalize(anchor);
            this.root = Normalize(root);
            if (!IsUnder(this.root, this.anchor)) { throw new SafeTreeException("OutsideAnchor", root, "The group root is not under its anchor."); }
        }

        public string Anchor { get { return anchor; } }
        public string Root { get { return root; } }

        // Opens (or, with create, makes) every folder from the anchor down to path and keeps
        // them held. Folders are only ever created inside the group root.
        public void HoldDirectory(string path, bool create)
        {
            Folder(Normalize(path), create);
        }

        // An existing file inside the group root, opened relative to its held folder. The
        // caller owns the handle.
        public SafeFileHandle OpenFile(string path, uint access, uint share)
        {
            string full = RequireInsideRoot(path);
            SafeFileHandle parent = Folder(Parent(full), false);
            SafeFileHandle handle;
            int status = NtOpen(parent, Leaf(full), access, share, FileOpen, OptionsFile, out handle);
            return Accept(status, handle, full, false);
        }

        // A new file inside the group root. Never opens an existing name, so nothing planted
        // under that name (a link, a hard link) is ever written through.
        public SafeFileHandle CreateFile(string path)
        {
            string full = RequireInsideRoot(path);
            SafeFileHandle parent = Folder(Parent(full), false);
            SafeFileHandle handle;
            int status = NtOpen(parent, Leaf(full), AccessWrite, ShareNone, FileCreate, OptionsFile, out handle);
            return Accept(status, handle, full, false);
        }

        // Removes one empty folder inside (or equal to) the group root. False when it is not
        // empty; the file system decides that atomically at delete time.
        public bool RemoveDirectory(string path)
        {
            string full = Normalize(path);
            if (!IsUnder(full, root) || string.Equals(full, anchor, StringComparison.OrdinalIgnoreCase))
            {
                throw new SafeTreeException("OutsideAnchor", full, "The folder is not inside the group root.");
            }
            // Our own held handle denies delete sharing; let go of it first.
            Release(full);
            SafeFileHandle parent = Folder(Parent(full), false);
            SafeFileHandle handle;
            int status = NtOpen(parent, Leaf(full), AccessRemove, ShareFolderRemove, FileOpen, OptionsFolder, out handle);
            try
            {
                using (SafeFileHandle folder = Accept(status, handle, full, true))
                {
                    return TryDelete(folder);
                }
            }
            finally
            {
                finals.Remove(full);
            }
        }

        // Renames an open file to a name in a held folder of the group root; replace makes it an
        // atomic replace of whatever has that name (the name, never what a link points to).
        public void Rename(SafeFileHandle handle, string path, bool replace)
        {
            string full = RequireInsideRoot(path);
            SafeFileHandle parent = Folder(Parent(full), false);
            string leaf = Leaf(full);
            int offsetRoot = IntPtr.Size;
            int offsetLength = IntPtr.Size * 2;
            int offsetName = offsetLength + 4;
            int size = offsetName + leaf.Length * 2 + 2;
            IntPtr buffer = Marshal.AllocHGlobal(size);
            bool added = false;
            try
            {
                for (int i = 0; i < size; i++) { Marshal.WriteByte(buffer, i, 0); }
                Marshal.WriteByte(buffer, 0, (byte)(replace ? 1 : 0));
                parent.DangerousAddRef(ref added);
                Marshal.WriteIntPtr(buffer, offsetRoot, parent.DangerousGetHandle());
                Marshal.WriteInt32(buffer, offsetLength, leaf.Length * 2);
                Marshal.Copy(leaf.ToCharArray(), 0, IntPtr.Add(buffer, offsetName), leaf.Length);
                IO_STATUS_BLOCK io;
                int status = NtSetInformationFile(handle, out io, buffer, size, 10);
                if (status < 0)
                {
                    // The target is open elsewhere (Revit, a zip viewer) or is a folder.
                    if ((uint)status == 0xC0000022) { throw new SafeTreeException("Locked", full, "The target is in use."); }
                    throw Fail(status, full);
                }
            }
            finally
            {
                if (added) { parent.DangerousRelease(); }
                Marshal.FreeHGlobal(buffer);
            }
        }

        public static FileFacts Query(SafeFileHandle handle)
        {
            FILE_ATTRIBUTE_TAG_INFO tag;
            if (!GetFileInformationByHandleEx(handle, 9, out tag, Marshal.SizeOf(typeof(FILE_ATTRIBUTE_TAG_INFO)))) { throw LastError("query"); }
            FILE_BASIC_INFO basic = Basic(handle);
            FILE_STANDARD_INFO standard;
            if (!GetFileInformationByHandleEx(handle, 1, out standard, Marshal.SizeOf(typeof(FILE_STANDARD_INFO)))) { throw LastError("query"); }
            FileFacts facts = new FileFacts();
            facts.Attributes = (int)basic.FileAttributes;
            facts.ReparsePoint = (tag.FileAttributes & AttributeReparse) != 0;
            facts.Directory = standard.Directory != 0;
            facts.Length = standard.EndOfFile;
            facts.Links = standard.NumberOfLinks;
            facts.CreationTimeUtc = DateTime.FromFileTimeUtc(basic.CreationTime);
            facts.LastWriteTimeUtc = DateTime.FromFileTimeUtc(basic.LastWriteTime);
            return facts;
        }

        // Deletes the file the handle refers to, wherever its name now is: no path is resolved.
        public static void Delete(SafeFileHandle handle)
        {
            if (!TryDelete(handle)) { throw new IOException("The folder is not empty."); }
        }

        // A synchronous stream over a handle; disposing the stream closes the handle.
        public static FileStream Stream(SafeFileHandle handle, bool writable)
        {
            return new FileStream(handle, writable ? FileAccess.ReadWrite : FileAccess.Read, 65536, false);
        }

        // What File.Replace kept when Revit.ini was replaced: creation time and the plain
        // attributes (hidden, system, archive, not indexed).
        public static void CopyMetadata(SafeFileHandle source, SafeFileHandle target)
        {
            FILE_BASIC_INFO from = Basic(source);
            FILE_BASIC_INFO change = new FILE_BASIC_INFO();
            change.CreationTime = from.CreationTime;
            change.FileAttributes = from.FileAttributes & 0x2026;
            if (change.FileAttributes == 0) { change.FileAttributes = 0x80; }
            if (!SetFileInformationByHandle(target, 0, ref change, Marshal.SizeOf(typeof(FILE_BASIC_INFO)))) { throw LastError("set attributes"); }
        }

        public void Dispose()
        {
            foreach (SafeFileHandle handle in held.Values) { handle.Dispose(); }
            held.Clear();
            finals.Clear();
        }

        private SafeFileHandle Folder(string path, bool create)
        {
            SafeFileHandle handle;
            if (held.TryGetValue(path, out handle)) { return handle; }
            if (!IsUnder(path, anchor)) { throw new SafeTreeException("OutsideAnchor", path, "The folder is not under the anchor."); }

            int status;
            bool isAnchor = string.Equals(path, anchor, StringComparison.OrdinalIgnoreCase);
            if (isAnchor)
            {
                // The anchor is opened by name: its parent (C:\Users, or nothing for a volume
                // root) is not writable by the user, so its name cannot be swapped.
                status = NtOpen(null, @"\??\" + path, AccessFolder, ShareFolder, FileOpen, OptionsFolder, out handle);
            }
            else
            {
                SafeFileHandle parent = Folder(Parent(path), create);
                bool mayCreate = create && IsUnder(path, root) && !string.Equals(path, root, StringComparison.OrdinalIgnoreCase);
                status = NtOpen(parent, Leaf(path), AccessFolder, ShareFolder, mayCreate ? FileOpenIf : FileOpen, OptionsFolder, out handle);
            }
            handle = Accept(status, handle, path, true, isAnchor);
            held[path] = handle;
            return handle;
        }

        private SafeFileHandle Accept(int status, SafeFileHandle handle, string path, bool folder)
        {
            return Accept(status, handle, path, folder, false);
        }

        // Checks a freshly opened handle: not a reparse point, the expected kind, and (below
        // the anchor) its final path is a direct child of its held parent's final path, so it
        // is the object the name resolved to under the chain we hold, nothing else.
        private SafeFileHandle Accept(int status, SafeFileHandle handle, string path, bool folder, bool isAnchor)
        {
            if (status < 0)
            {
                handle.Dispose();
                throw Fail(status, path);
            }
            try
            {
                FILE_ATTRIBUTE_TAG_INFO tag;
                if (!GetFileInformationByHandleEx(handle, 9, out tag, Marshal.SizeOf(typeof(FILE_ATTRIBUTE_TAG_INFO)))) { throw LastError("query " + path); }
                if ((tag.FileAttributes & AttributeReparse) != 0) { throw new SafeTreeException("Reparse", path, "A reparse point is not followed or acted on."); }
                if (((tag.FileAttributes & AttributeDirectory) != 0) != folder) { throw new SafeTreeException("Changed", path, "The entry is not of the expected kind."); }
                string final = FinalPath(handle);
                if (!isAnchor)
                {
                    string parentFinal;
                    if (!finals.TryGetValue(Parent(path), out parentFinal)) { throw new SafeTreeException("Changed", path, "The parent folder is not held."); }
                    if (!IsDirectChild(final, parentFinal)) { throw new SafeTreeException("Changed", path, "The entry resolved outside its held folder."); }
                    string rootFinal;
                    if (IsUnder(path, root) && finals.TryGetValue(root, out rootFinal) && !IsUnder(final, rootFinal)) { throw new SafeTreeException("Changed", path, "The entry resolved outside the group root."); }
                }
                if (folder) { finals[path] = final; }
                return handle;
            }
            catch
            {
                handle.Dispose();
                throw;
            }
        }

        private void Release(string path)
        {
            SafeFileHandle handle;
            if (held.TryGetValue(path, out handle))
            {
                handle.Dispose();
                held.Remove(path);
                finals.Remove(path);
            }
        }

        private string RequireInsideRoot(string path)
        {
            string full = Normalize(path);
            if (!IsUnder(full, root) || string.Equals(full, root, StringComparison.OrdinalIgnoreCase))
            {
                throw new SafeTreeException("OutsideAnchor", full, "The file is not inside the group root.");
            }
            return full;
        }

        private static bool TryDelete(SafeFileHandle handle)
        {
            // POSIX semantics remove the name at once and ignore the read-only attribute
            // (Windows 10 1709 and later, NTFS).
            uint flags = 0x13;
            if (SetFileInformationByHandle(handle, 21, ref flags, 4)) { return true; }
            int error = Marshal.GetLastWin32Error();
            if (error == 145) { return false; }
            if (error != 1 && error != 50 && error != 87 && error != 124) { throw new IOException(new Win32Exception(error).Message); }

            // Older systems and other file systems: the classic disposition, which refuses a
            // read-only file, so that attribute is cleared through the same handle first.
            FILE_BASIC_INFO basic = Basic(handle);
            if ((basic.FileAttributes & 1) != 0)
            {
                FILE_BASIC_INFO change = new FILE_BASIC_INFO();
                change.FileAttributes = basic.FileAttributes & ~1u;
                if (change.FileAttributes == 0) { change.FileAttributes = 0x80; }
                if (!SetFileInformationByHandle(handle, 0, ref change, Marshal.SizeOf(typeof(FILE_BASIC_INFO)))) { throw LastError("clear read-only"); }
            }
            byte delete = 1;
            if (SetFileInformationByHandle(handle, 4, ref delete, 1)) { return true; }
            error = Marshal.GetLastWin32Error();
            if (error == 145) { return false; }
            throw new IOException(new Win32Exception(error).Message);
        }

        private static FILE_BASIC_INFO Basic(SafeFileHandle handle)
        {
            FILE_BASIC_INFO basic;
            if (!GetFileInformationByHandleEx(handle, 0, out basic, Marshal.SizeOf(typeof(FILE_BASIC_INFO)))) { throw LastError("query"); }
            return basic;
        }

        private static string FinalPath(SafeFileHandle handle)
        {
            // Normalized NT path (\Device\HarddiskVolumeN\...): independent of drive letters.
            System.Text.StringBuilder buffer = new System.Text.StringBuilder(512);
            uint length = GetFinalPathNameByHandleW(handle, buffer, (uint)buffer.Capacity, 2);
            if (length >= buffer.Capacity)
            {
                buffer = new System.Text.StringBuilder((int)length + 1);
                length = GetFinalPathNameByHandleW(handle, buffer, (uint)buffer.Capacity, 2);
            }
            if (length == 0) { throw LastError("final path"); }
            return buffer.ToString().TrimEnd('\\');
        }

        private static bool IsDirectChild(string child, string parent)
        {
            string prefix = parent + "\\";
            return child.StartsWith(prefix, StringComparison.OrdinalIgnoreCase) && child.IndexOf('\\', prefix.Length) < 0 && child.Length > prefix.Length;
        }

        private static string Normalize(string path)
        {
            if (path == null || path.Length < 3 || !char.IsLetter(path[0]) || path[1] != ':' || path[2] != '\\')
            {
                throw new ArgumentException("A full local path is required: " + path);
            }
            string trimmed = path.TrimEnd('\\');
            if (trimmed.Length == 2) { return trimmed + "\\"; }
            foreach (string segment in trimmed.Substring(3).Split('\\'))
            {
                if (segment.Length == 0 || segment == "." || segment == ".." || segment.IndexOfAny(Invalid) >= 0)
                {
                    throw new ArgumentException("Unsupported path: " + path);
                }
            }
            return trimmed;
        }

        private static readonly char[] Invalid = new char[] { ':', '/', '*', '?', '"', '<', '>', '|' };

        private static bool IsUnder(string path, string parent)
        {
            if (string.Equals(path, parent, StringComparison.OrdinalIgnoreCase)) { return true; }
            string prefix = parent.EndsWith("\\") ? parent : parent + "\\";
            return path.StartsWith(prefix, StringComparison.OrdinalIgnoreCase);
        }

        private static string Parent(string path)
        {
            int index = path.LastIndexOf('\\');
            if (index <= 2) { return path.Substring(0, 3); }
            return path.Substring(0, index);
        }

        private static string Leaf(string path)
        {
            return path.Substring(path.LastIndexOf('\\') + 1);
        }

        private static int NtOpen(SafeFileHandle parent, string name, uint access, uint share, uint disposition, uint options, out SafeFileHandle handle)
        {
            IntPtr text = Marshal.StringToHGlobalUni(name);
            IntPtr unicode = Marshal.AllocHGlobal(Marshal.SizeOf(typeof(UNICODE_STRING)));
            bool added = false;
            try
            {
                UNICODE_STRING value = new UNICODE_STRING();
                value.Length = (ushort)(name.Length * 2);
                value.MaximumLength = (ushort)(name.Length * 2 + 2);
                value.Buffer = text;
                Marshal.StructureToPtr(value, unicode, false);
                OBJECT_ATTRIBUTES attributes = new OBJECT_ATTRIBUTES();
                attributes.Length = Marshal.SizeOf(typeof(OBJECT_ATTRIBUTES));
                if (parent != null)
                {
                    parent.DangerousAddRef(ref added);
                    attributes.RootDirectory = parent.DangerousGetHandle();
                }
                attributes.ObjectName = unicode;
                attributes.Attributes = 0x40; // OBJ_CASE_INSENSITIVE, as Win32 names behave
                IO_STATUS_BLOCK io;
                return NtCreateFile(out handle, access, ref attributes, out io, IntPtr.Zero, 0x80, share, disposition, options, IntPtr.Zero, 0);
            }
            finally
            {
                if (added) { parent.DangerousRelease(); }
                Marshal.FreeHGlobal(unicode);
                Marshal.FreeHGlobal(text);
            }
        }

        private static Exception Fail(int status, string path)
        {
            string message = new Win32Exception(RtlNtStatusToDosError(status)).Message + " " + path;
            switch ((uint)status)
            {
                case 0xC000000F:
                case 0xC0000034:
                case 0xC000003A:
                case 0xC0000056:
                    return new SafeTreeException("Missing", path, message);
                case 0xC0000043:
                    return new SafeTreeException("Locked", path, message);
                case 0xC0000035:
                case 0xC0000103:
                case 0xC00000BA:
                    return new SafeTreeException("Changed", path, message);
                default:
                    return new IOException(message);
            }
        }

        private static IOException LastError(string what)
        {
            return new IOException(what + ": " + new Win32Exception(Marshal.GetLastWin32Error()).Message);
        }

        [StructLayout(LayoutKind.Sequential)]
        private struct UNICODE_STRING
        {
            public ushort Length;
            public ushort MaximumLength;
            public IntPtr Buffer;
        }

        [StructLayout(LayoutKind.Sequential)]
        private struct OBJECT_ATTRIBUTES
        {
            public int Length;
            public IntPtr RootDirectory;
            public IntPtr ObjectName;
            public uint Attributes;
            public IntPtr SecurityDescriptor;
            public IntPtr SecurityQualityOfService;
        }

        [StructLayout(LayoutKind.Sequential)]
        private struct IO_STATUS_BLOCK
        {
            public IntPtr Status;
            public IntPtr Information;
        }

        [StructLayout(LayoutKind.Sequential)]
        private struct FILE_ATTRIBUTE_TAG_INFO
        {
            public uint FileAttributes;
            public uint ReparseTag;
        }

        [StructLayout(LayoutKind.Sequential)]
        private struct FILE_BASIC_INFO
        {
            public long CreationTime;
            public long LastAccessTime;
            public long LastWriteTime;
            public long ChangeTime;
            public uint FileAttributes;
        }

        [StructLayout(LayoutKind.Sequential)]
        private struct FILE_STANDARD_INFO
        {
            public long AllocationSize;
            public long EndOfFile;
            public uint NumberOfLinks;
            public byte DeletePending;
            public byte Directory;
        }

        [DllImport("ntdll.dll")]
        private static extern int NtCreateFile(out SafeFileHandle handle, uint access, ref OBJECT_ATTRIBUTES attributes, out IO_STATUS_BLOCK io, IntPtr allocationSize, uint fileAttributes, uint share, uint disposition, uint options, IntPtr eaBuffer, uint eaLength);

        [DllImport("ntdll.dll")]
        private static extern int NtSetInformationFile(SafeFileHandle handle, out IO_STATUS_BLOCK io, IntPtr information, int length, int informationClass);

        [DllImport("ntdll.dll")]
        private static extern int RtlNtStatusToDosError(int status);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool GetFileInformationByHandleEx(SafeFileHandle handle, int informationClass, out FILE_ATTRIBUTE_TAG_INFO information, int size);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool GetFileInformationByHandleEx(SafeFileHandle handle, int informationClass, out FILE_BASIC_INFO information, int size);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool GetFileInformationByHandleEx(SafeFileHandle handle, int informationClass, out FILE_STANDARD_INFO information, int size);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool SetFileInformationByHandle(SafeFileHandle handle, int informationClass, ref uint information, int size);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool SetFileInformationByHandle(SafeFileHandle handle, int informationClass, ref byte information, int size);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool SetFileInformationByHandle(SafeFileHandle handle, int informationClass, ref FILE_BASIC_INFO information, int size);

        [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
        private static extern uint GetFinalPathNameByHandleW(SafeFileHandle handle, System.Text.StringBuilder path, uint length, uint flags);
    }
}
'@
}

$script:DLGroupAnchor = @{}

function New-DLSafeTree
{
    <#
        .SYNOPSIS
            Held folder handles for acts on one group (ENG-01); dispose when the act is done.

        .DESCRIPTION
            The anchor is the profile folder or volume root the group was resolved from. A
            caller that knows only the group root (the empty-folder sweep at the end of a run)
            gets the anchor recorded when the group was acted on, else the group root itself.
    #>
    param
    (
        [Parameter(Mandatory)] [string]$Root,
        [string]$Anchor
    )

    $key = ConvertTo-DLFullPath -Path $Root
    if ($Anchor) { $script:DLGroupAnchor[$key] = ConvertTo-DLFullPath -Path $Anchor }
    elseif ($script:DLGroupAnchor.ContainsKey($key)) { $Anchor = $script:DLGroupAnchor[$key] }
    else { $Anchor = $key }
    return (New-Object DeadLoad.Native.SafeTree -ArgumentList $Anchor, $key)
}

function Get-DLSafeReason
{
    # The skip reason a refused handle operation carries, or $null for an ordinary failure.
    param ([Parameter(Mandatory)] [System.Management.Automation.ErrorRecord]$ErrorRecord)

    $exception = $ErrorRecord.Exception
    while ($exception)
    {
        if ($exception -is [DeadLoad.Native.SafeTreeException]) { return $exception.Reason }
        $exception = $exception.InnerException
    }
    return $null
}

function Test-DLHandleSnapshot
{
    <#
        .SYNOPSIS
            SR-3 by handle: the open file must still be the one scanned (size, times,
            attributes). The path checks before it are a filter; this is the check the act
            relies on. Returns $null or 'Changed'.
    #>
    param
    (
        [Parameter(Mandatory)] [Microsoft.Win32.SafeHandles.SafeFileHandle]$Handle,
        [Parameter(Mandatory)] [pscustomobject]$Snapshot,
        # For content SYSTEM reads and stores elsewhere: a second name could be a hard link to
        # a file the user may not read.
        [switch]$SingleLink
    )

    $facts = [DeadLoad.Native.SafeTree]::Query($Handle)
    if ($facts.Length -ne $Snapshot.Length) { return 'Changed' }
    if ($facts.LastWriteTimeUtc -ne $Snapshot.LastWriteTimeUtc -or $facts.CreationTimeUtc -ne $Snapshot.CreationTimeUtc) { return 'Changed' }
    # FILE_ATTRIBUTE_NORMAL only means "no other attribute"; enumeration and handle queries
    # may disagree on reporting it.
    if (($facts.Attributes -band -bnot 0x80) -ne ([int]$Snapshot.Attributes -band -bnot 0x80)) { return 'Changed' }
    if ($SingleLink -and $facts.Links -ne 1) { return 'Changed' }
    return $null
}

function Remove-DLStaleTemporary
{
    # A run stopped between writing its temp file and the replace leaves that file behind; the
    # file it was to replace was never touched. Removed by handle; a reparse point there, or a
    # temp file another run still holds open, refuses the act.
    param ([Parameter(Mandatory)] [object]$Tree, [Parameter(Mandatory)] [string]$Path)

    $handle = $null
    try { $handle = $Tree.OpenFile($Path, [DeadLoad.Native.SafeTree]::AccessDelete, [DeadLoad.Native.SafeTree]::ShareNone) }
    catch
    {
        if ((Get-DLSafeReason -ErrorRecord $_) -eq 'Missing') { return }
        throw
    }
    try { [DeadLoad.Native.SafeTree]::Delete($handle) }
    finally { $handle.Dispose() }
}
