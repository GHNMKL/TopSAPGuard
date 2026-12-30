using System;
using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Security;
using System.Security.Cryptography;
using System.Text;

public static class TopSapManualBackup {
    const string Target = "TopSAPGuard/ManualBackup/v1";
    [StructLayout(LayoutKind.Sequential, CharSet=CharSet.Unicode)]
    struct Record {
        public uint Flags, Type;
        public string TargetName, Comment;
        public System.Runtime.InteropServices.ComTypes.FILETIME LastWritten;
        public uint Size;
        public IntPtr Blob;
        public uint Persist, Count;
        public IntPtr Attributes;
        public string Alias, UserName;
    }
    [DllImport("advapi32.dll", CharSet=CharSet.Unicode, SetLastError=true)]
    static extern bool CredWriteW(ref Record record, uint flags);
    [DllImport("advapi32.dll", CharSet=CharSet.Unicode, SetLastError=true)]
    static extern bool CredReadW(string target, uint type, uint flags, out IntPtr result);
    [DllImport("advapi32.dll", CharSet=CharSet.Unicode, SetLastError=true)]
    static extern bool CredDeleteW(string target, uint type, uint flags);
    [DllImport("advapi32.dll")]
    static extern void CredFree(IntPtr record);

    static string Binding(string gateway,string account) {
        if (String.IsNullOrWhiteSpace(gateway) || String.IsNullOrWhiteSpace(account))
            throw new ArgumentException();
        string identity = gateway.Length.ToString(System.Globalization.CultureInfo.InvariantCulture) + ":" + gateway + account;
        using (var sha = SHA256.Create())
            return Convert.ToBase64String(sha.ComputeHash(Encoding.UTF8.GetBytes(identity)));
    }
    public static void Save(string gateway,string account,SecureString password) {
        if (password == null || password.Length == 0 || password.Length > 1280)
            throw new ArgumentException();
        Record r = new Record();
        r.Type = 1;
        r.Persist = 2;
        r.TargetName = Target;
        r.UserName = Binding(gateway,account);
        r.Size = (uint)password.Length * 2;
        r.Blob = Marshal.SecureStringToCoTaskMemUnicode(password);
        try {
            if (!CredWriteW(ref r,0)) throw new Win32Exception(Marshal.GetLastWin32Error());
        } finally { Marshal.ZeroFreeCoTaskMemUnicode(r.Blob); }
    }
    public static void Remove() {
        if (!CredDeleteW(Target,1,0)) {
            int error = Marshal.GetLastWin32Error();
            if (error != 1168) throw new Win32Exception(error);
        }
    }
    public static SecureString ForLogin(string gateway,string account) {
        string expected = Binding(gateway,account);
        IntPtr record;
        if (!CredReadW(Target,1,0,out record)) {
            int error = Marshal.GetLastWin32Error();
            if (error == 1168) return null;
            throw new Win32Exception(error);
        }
        try {
            Record r = (Record)Marshal.PtrToStructure(record,typeof(Record));
            if (r.UserName != expected || r.Size == 0 || r.Size > 2560 || r.Size % 2 != 0) return null;
            var result = new SecureString();
            for (int i=0;i<r.Size;i+=2) result.AppendChar((char)Marshal.ReadInt16(r.Blob,i));
            result.MakeReadOnly();
            return result;
        } finally { CredFree(record); }
    }
}
