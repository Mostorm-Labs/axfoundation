function Initialize-DevWindowsApi {
    if ('AxFoundation.WindowsDev.Native' -as [type]) { return }
    Add-Type -TypeDefinition @'
using System;
using System.Collections;
using System.Collections.Generic;
using System.ComponentModel;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Text;
using Microsoft.Win32.SafeHandles;

namespace AxFoundation.WindowsDev
{
    public static class Native
    {
        public sealed class Session
        {
            public int Id { get; set; }
            public string Station { get; set; }
            public string State { get; set; }
            public bool Console { get; set; }
        }

        private enum ConnectionState { Active, Connected, ConnectQuery, Shadow, Disconnected, Idle, Listen, Reset, Down, Init }

        [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
        private struct SessionInfo
        {
            public int Id;
            [MarshalAs(UnmanagedType.LPWStr)] public string Station;
            public ConnectionState State;
        }

        [DllImport("wtsapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern bool WTSEnumerateSessions(IntPtr server, int reserved, int version, out IntPtr rows, out int count);
        [DllImport("wtsapi32.dll")] private static extern void WTSFreeMemory(IntPtr data);
        [DllImport("kernel32.dll")] private static extern uint WTSGetActiveConsoleSessionId();

        public static List<Session> Sessions()
        {
            IntPtr rows;
            int count;
            var sessions = new List<Session>();
            if (!WTSEnumerateSessions(IntPtr.Zero, 0, 1, out rows, out count))
                throw new Win32Exception(Marshal.GetLastWin32Error());
            try
            {
                uint console = WTSGetActiveConsoleSessionId();
                int size = Marshal.SizeOf(typeof(SessionInfo));
                for (int index = 0; index < count; index++)
                {
                    var row = (SessionInfo)Marshal.PtrToStructure(IntPtr.Add(rows, size * index), typeof(SessionInfo));
                    sessions.Add(new Session { Id = row.Id, Station = row.Station, State = row.State.ToString(), Console = (uint)row.Id == console });
                }
                return sessions;
            }
            finally { WTSFreeMemory(rows); }
        }

        [StructLayout(LayoutKind.Sequential)]
        private struct StartupInfo
        {
            public int Size;
            public IntPtr Reserved, Desktop, Title;
            public int X, Y, Width, Height, XChars, YChars, Fill, Flags;
            public short ShowWindow, ReservedSize;
            public IntPtr ReservedBytes, StdInput, StdOutput, StdError;
        }

        [StructLayout(LayoutKind.Sequential)]
        private struct ProcessInfo
        {
            public IntPtr Process, Thread;
            public int ProcessId, ThreadId;
        }

        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern bool CreateProcess(string application, StringBuilder commandLine,
            IntPtr processSecurity, IntPtr threadSecurity, bool inheritHandles, uint flags,
            IntPtr environment, string directory, ref StartupInfo startup, out ProcessInfo process);
        [DllImport("kernel32.dll")] private static extern bool CloseHandle(IntPtr handle);

        public static Process StartApplication(ProcessStartInfo options)
        {
            var startup = new StartupInfo { Size = Marshal.SizeOf(typeof(StartupInfo)) };
            var command = new StringBuilder("\"" + options.FileName + "\" " + options.Arguments);
            var variables = new List<string>();
            foreach (DictionaryEntry entry in options.EnvironmentVariables)
                variables.Add(entry.Key + "=" + entry.Value);
            variables.Sort(StringComparer.OrdinalIgnoreCase);
            IntPtr environment = Marshal.StringToHGlobalUni(string.Join("\0", variables) + "\0\0");
            const uint UnicodeEnvironment = 0x400, NoWindow = 0x08000000;
            uint flags = UnicodeEnvironment | (options.CreateNoWindow ? NoWindow : 0);
            try
            {
                ProcessInfo info;
                if (!CreateProcess(options.FileName, command, IntPtr.Zero, IntPtr.Zero, false,
                    flags, environment, options.WorkingDirectory, ref startup, out info))
                    throw new Win32Exception(Marshal.GetLastWin32Error());
                try { return Process.GetProcessById(info.ProcessId); }
                finally { CloseHandle(info.Thread); CloseHandle(info.Process); }
            }
            finally { Marshal.FreeHGlobal(environment); }
        }

        [StructLayout(LayoutKind.Sequential)]
        private struct FileInformation
        {
            public uint Attributes;
            public System.Runtime.InteropServices.ComTypes.FILETIME Creation, Access, Write;
            public uint Volume, SizeHigh, SizeLow, Links, IndexHigh, IndexLow;
        }

        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern SafeFileHandle CreateFile(string path, uint access, uint share, IntPtr security,
            uint disposition, uint flags, IntPtr template);
        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool GetFileInformationByHandle(SafeFileHandle handle, out FileInformation information);
        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool SetFileInformationByHandle(SafeFileHandle handle, int infoClass, ref byte disposition, uint size);

        private const uint ReadAttributes = 0x80, Delete = 0x10000, ShareReadWrite = 3, OpenExisting = 3;
        private const uint OpenReparsePoint = 0x200000, BackupSemantics = 0x2000000;
        private const uint Directory = 0x10, ReparsePoint = 0x400;

        private static SafeFileHandle OpenPhysical(string path, bool directory, uint access, uint share)
        {
            var handle = CreateFile(path, access, share, IntPtr.Zero, OpenExisting,
                OpenReparsePoint | BackupSemantics, IntPtr.Zero);
            try
            {
                if (handle.IsInvalid) throw new Win32Exception(Marshal.GetLastWin32Error());
                FileInformation info;
                if (!GetFileInformationByHandle(handle, out info)) throw new Win32Exception(Marshal.GetLastWin32Error());
                if ((info.Attributes & ReparsePoint) != 0 || ((info.Attributes & Directory) != 0) != directory)
                    throw new Win32Exception(4390, "Reparse point or unexpected path type");
                return handle;
            }
            catch { handle.Dispose(); throw; }
        }

        // Keep an ancestor in place while evaluating or deleting its children.
        public static SafeFileHandle PinDirectory(string path)
        {
            return OpenPhysical(path, true, ReadAttributes, ShareReadWrite);
        }

        public static int TestOrDelete(string path, bool directory, bool delete)
        {
            try
            {
                using (var handle = OpenPhysical(path, directory, ReadAttributes | Delete, 0))
                {
                    if (!delete) return 0;
                    byte disposition = 1;
                    // FileDispositionInfo. This fails if a directory is nonempty.
                    return SetFileInformationByHandle(handle, 4, ref disposition, 1) ? 0 : Marshal.GetLastWin32Error();
                }
            }
            catch (Win32Exception error) { return error.NativeErrorCode; }
        }
    }
}
'@
}

function Get-DevSessions {
    Initialize-DevWindowsApi
    return [AxFoundation.WindowsDev.Native]::Sessions()
}

function Assert-DevInteractiveSession([int]$SessionId) {
    $current = [Diagnostics.Process]::GetCurrentProcess().SessionId
    if ($SessionId -le 0 -or $SessionId -ne $current -or ![Environment]::UserInteractive -or
        !(@(Get-DevSessions) | Where-Object { $_.Id -eq $SessionId -and $_.State -eq 'Active' })) {
        Stop-Dev 3 'Run the authorized switch inside the specified active Windows desktop session. Use SSH for staging and inspection.'
    }
}
