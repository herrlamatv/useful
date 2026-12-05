<# :
@echo off
setlocal
title drive info
rem shows how much life a drive has left: pick a drive letter (C - Z) and it shows
rem   - model, serial, SSD or HDD (finds it out by itself, asks you only if it can not)
rem   - how many hours it has been running, how often it was switched on, temperature
rem   - SSD: life left in %% + how much was written / HDD: bad sectors + a rough age guess
rem   - optional speed test: read (= download from the drive) + write (= upload to the drive)
rem only reads, changes nothing on the drive
rem the speed test (only if you say yes) writes one test file, windows deletes it again by itself
rem asks for admin perms: SATA + USB drives only give out their health data to admins (NVMe works without)
rem
rem   driverinfo.bat              pick the drive in the menu
rem   driverinfo.bat E            show drive E: directly
rem   driverinfo.bat E speed      show drive E: + speed test without asking
rem   driverinfo.bat noadmin      do not ask for admin perms

:: size of the speed test file in MB (gets deleted after the test)
set "testsize_mb=1024"
:: seconds per speed test step (6 steps)
set "testseconds=3"

set "DI_SELF=%~f0"
set "DI_ARGS=%*"
net session >nul 2>&1
if not errorlevel 1 goto run
echo(%DI_ARGS% | findstr /i /c:"noadmin" >nul && goto run
echo asking for admin perms (SATA + USB drives only show their health data to admins)..
powershell -NoProfile -Command "$a = @{ FilePath = $env:DI_SELF; Verb = 'RunAs' }; if ($env:DI_ARGS) { $a.ArgumentList = $env:DI_ARGS }; try { Start-Process @a -ErrorAction Stop } catch { exit 1 }"
if not errorlevel 1 exit /b
echo no admin perms - going on without (NVMe drives still show everything)

:run
powershell -NoProfile -ExecutionPolicy Bypass -Command "iex ([IO.File]::ReadAllText($env:DI_SELF))"
exit /b
#>

# ---------------- PowerShell part ----------------
# only reads drive info + health data (SMART), changes nothing on the drive
# the speed test writes one test file that windows deletes by itself when the test ends (DELETE_ON_CLOSE),
# even if you close the window in the middle of it
$ErrorActionPreference = 'Stop'
$interactive = -not [Console]::IsInputRedirected
$liveOut     = $interactive -and -not [Console]::IsOutputRedirected
$isAdmin     = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
$deg         = [char]176

function Head($t) { Write-Host ''; Write-Host $t -ForegroundColor Cyan }
function Ok($t)   { Write-Host "   [OK] $t" -ForegroundColor Green }
function Bad($t)  { Write-Host "   [!]  $t" -ForegroundColor Yellow }
function Err($t)  { Write-Host "   [X]  $t" -ForegroundColor Red }
function Info($t) { Write-Host "        $t" -ForegroundColor Gray }
function Row($k, $v, $c = 'White') { Write-Host ('   {0,-20}' -f $k) -NoNewline -ForegroundColor Gray; Write-Host $v -ForegroundColor $c }

function Get-Int($v, $def) { $n = 0; if ([int]::TryParse("$v".Trim(), [ref]$n) -and $n -gt 0) { $n } else { $def } }
$testMB  = Get-Int $env:testsize_mb 1024
$testSec = Get-Int $env:testseconds 3

$argDrive = $null; $argSpeed = $null
foreach ($a in ("$env:DI_ARGS" -split '\s+')) {
    $a = $a.Trim('"').Trim()
    if (-not $a) { continue }
    if ($a -match '^([a-zA-Z]):?\\?$') { $argDrive = $Matches[1].ToUpper() }
    elseif ($a -eq 'speed')            { $argSpeed = $true }
    elseif ($a -eq 'nospeed')          { $argSpeed = $false }
}

# ---- native part: SMART / NVMe health + speed test ---------------------------
$cs = @'
using System;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Threading;
using Microsoft.Win32.SafeHandles;

public static class DI
{
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern SafeFileHandle CreateFileW(string name, uint access, uint share, IntPtr sec, uint disp, uint flags, IntPtr tmpl);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool DeviceIoControl(SafeFileHandle h, uint code, byte[] inBuf, int inSize, byte[] outBuf, int outSize, out int returned, IntPtr ov);

    public static string LastError = "";

    static byte[] Ioctl(int disk, uint code, byte[] inBuf, int outSize, bool rw)
    {
        // rw = read/write access, needs admin. without: only "query" requests work
        using (SafeFileHandle h = CreateFileW(@"\\.\PhysicalDrive" + disk, rw ? 0xC0000000u : 0u, 3, IntPtr.Zero, 3, 0, IntPtr.Zero))
        {
            if (h.IsInvalid) { LastError = "open " + Marshal.GetLastWin32Error(); return null; }
            byte[] outBuf = new byte[outSize];
            int ret;
            if (!DeviceIoControl(h, code, inBuf, inBuf.Length, outBuf, outSize, out ret, IntPtr.Zero))
            { LastError = "ioctl " + Marshal.GetLastWin32Error(); return null; }
            return outBuf;
        }
    }

    const uint IOCTL_STORAGE_QUERY_PROPERTY = 0x002D1400;
    const uint IOCTL_ATA_PASS_THROUGH       = 0x0004D02C;
    const uint IOCTL_SCSI_PASS_THROUGH      = 0x0004D004;

    // NVMe SMART / health log page (512 bytes)
    public static byte[] NvmeHealth(int disk)
    {
        byte[] q = new byte[8 + 40 + 512];
        BitConverter.GetBytes(50).CopyTo(q, 0);    // StorageDeviceProtocolSpecificProperty
        BitConverter.GetBytes(3).CopyTo(q, 8);     // ProtocolTypeNvme
        BitConverter.GetBytes(2).CopyTo(q, 12);    // NVMeDataTypeLogPage
        BitConverter.GetBytes(2).CopyTo(q, 16);    // log page 2 = SMART / health
        BitConverter.GetBytes(40).CopyTo(q, 24);   // data offset
        BitConverter.GetBytes(512).CopyTo(q, 28);  // data length
        foreach (bool rw in new[] { false, true })
        {
            byte[] r = Ioctl(disk, IOCTL_STORAGE_QUERY_PROPERTY, q, q.Length, rw);
            if (r == null) continue;
            int off = BitConverter.ToInt32(r, 8 + 16), len = BitConverter.ToInt32(r, 8 + 20);
            if (len < 512 || off < 0 || 8 + off + 512 > r.Length) { LastError = "short answer"; continue; }
            byte[] d = new byte[512];
            Array.Copy(r, 8 + off, d, 0, 512);
            return d;
        }
        return null;
    }

    // true = seek delay (spinning disk), false = none (flash), null = unknown
    public static object SeekPenalty(int disk)
    {
        byte[] q = new byte[12];
        BitConverter.GetBytes(7).CopyTo(q, 0);     // StorageDeviceSeekPenaltyProperty
        byte[] r = Ioctl(disk, IOCTL_STORAGE_QUERY_PROPERTY, q, 12, false);
        if (r == null || BitConverter.ToInt32(r, 4) < 9) return null;
        return r[8] != 0;
    }

    // read-only ATA commands with 512 bytes back: IDENTIFY (EC), SMART READ DATA (B0/D0), SMART READ THRESHOLDS (B0/D1)
    // SATA: ATA pass-through, USB: SCSI "ATA PASS-THROUGH (16)" (SAT) - tries the other way if the first fails
    public static byte[] Ata(int disk, byte feature, byte command, bool usbFirst)
    {
        byte[] d = usbFirst ? Sat(disk, feature, command) : AtaPt(disk, feature, command);
        if (d == null) d = usbFirst ? AtaPt(disk, feature, command) : Sat(disk, feature, command);
        return d;
    }

    static byte[] AtaPt(int disk, byte feature, byte command)
    {
        const int hdr = 48, tf = 40;
        byte[] b = new byte[hdr + 512];
        BitConverter.GetBytes((ushort)hdr).CopyTo(b, 0);
        BitConverter.GetBytes((ushort)3).CopyTo(b, 2);      // DRDY required + data in
        BitConverter.GetBytes(512).CopyTo(b, 8);
        BitConverter.GetBytes(10).CopyTo(b, 12);            // timeout s
        BitConverter.GetBytes((long)hdr).CopyTo(b, 24);     // data buffer offset
        b[tf] = feature; b[tf + 1] = 1; b[tf + 2] = 1;
        if (command == 0xB0) { b[tf + 3] = 0x4F; b[tf + 4] = 0xC2; }
        b[tf + 5] = 0xA0; b[tf + 6] = command;
        byte[] r = Ioctl(disk, IOCTL_ATA_PASS_THROUGH, b, b.Length, true);
        if (r == null) return null;
        if ((r[tf + 6] & 0x01) != 0) { LastError = "ata error"; return null; }
        byte[] d = new byte[512];
        Array.Copy(r, hdr, d, 0, 512);
        return Empty(d) ? null : d;
    }

    static byte[] Sat(int disk, byte feature, byte command)
    {
        const int hdr = 56, sense = 32, data = 96, c = 36;
        byte[] b = new byte[data + 512];
        BitConverter.GetBytes((ushort)hdr).CopyTo(b, 0);
        b[6] = 16;                                          // cdb length
        b[7] = sense;
        b[8] = 1;                                           // data in
        BitConverter.GetBytes(512).CopyTo(b, 12);
        BitConverter.GetBytes(10).CopyTo(b, 16);
        BitConverter.GetBytes((long)data).CopyTo(b, 24);
        BitConverter.GetBytes(hdr).CopyTo(b, 32);           // sense offset
        b[c] = 0x85;                                        // ATA PASS-THROUGH (16)
        b[c + 1] = 4 << 1;                                  // PIO data-in
        b[c + 2] = 0x0E;                                    // from device, length in blocks (sector count)
        b[c + 4] = feature;
        b[c + 6] = 1;
        b[c + 8] = 1;
        if (command == 0xB0) { b[c + 10] = 0x4F; b[c + 12] = 0xC2; }
        b[c + 13] = 0xA0;
        b[c + 14] = command;
        byte[] r = Ioctl(disk, IOCTL_SCSI_PASS_THROUGH, b, b.Length, true);
        if (r == null) return null;
        if (r[2] != 0) { LastError = "scsi status " + r[2]; return null; }
        byte[] d = new byte[512];
        Array.Copy(r, data, d, 0, 512);
        return Empty(d) ? null : d;
    }

    static bool Empty(byte[] d) { foreach (byte x in d) if (x != 0) return false; return true; }

    // 16 byte little endian NVMe counter
    public static double U128(byte[] d, int off)
    {
        double v = 0;
        for (int i = 15; i >= 0; i--) v = v * 256 + d[off + i];
        return v;
    }
}

public static class Bench
{
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern SafeFileHandle CreateFileW(string name, uint access, uint share, IntPtr sec, uint disp, uint flags, IntPtr tmpl);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool ReadFile(SafeFileHandle h, IntPtr buf, int n, out int done, IntPtr ov);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool WriteFile(SafeFileHandle h, IntPtr buf, int n, out int done, IntPtr ov);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool SetFilePointerEx(SafeFileHandle h, long dist, IntPtr newPos, uint method);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool FlushFileBuffers(SafeFileHandle h);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern IntPtr VirtualAlloc(IntPtr addr, UIntPtr size, uint type, uint protect);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool VirtualFree(IntPtr addr, UIntPtr size, uint type);

    const uint RW = 0xC0000000, SHARE_ALL = 7, CREATE_ALWAYS = 2, OPEN_EXISTING = 3;
    const uint NO_BUFFERING = 0x20000000, DELETE_ON_CLOSE = 0x04000000;

    static SafeFileHandle keeper;
    static string path = "";
    static Stopwatch watch = new Stopwatch();
    static long next, bytes, ops;

    public static long Size;                 // bytes of the test file that hold data
    public static volatile bool Cancel;
    public static volatile bool Running;
    public static string Error = "";
    public static double Seconds, MBps, Iops;

    public static long Bytes { get { return Interlocked.Read(ref bytes); } }
    public static double Now { get { return watch.Elapsed.TotalSeconds; } }

    static string Win32Msg() { return new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error()).Message; }

    // NO_BUFFERING = past the windows cache, straight to the drive
    // DELETE_ON_CLOSE = windows deletes the file when the last handle closes, also if the window is closed / killed
    public static bool Open(string p)
    {
        Error = "";
        keeper = CreateFileW(p, RW, SHARE_ALL, IntPtr.Zero, CREATE_ALWAYS, NO_BUFFERING | DELETE_ON_CLOSE, IntPtr.Zero);
        if (keeper.IsInvalid) { Error = Win32Msg(); keeper.Dispose(); keeper = null; return false; }
        path = p; Size = 0;
        return true;
    }

    public static void Close() { if (keeper != null) { keeper.Dispose(); keeper = null; } }

    // runs in the background, the PowerShell part polls Running / Bytes / Now for the live display
    public static void Start(bool write, int block, int threads, bool random, long span, long maxBytes, double maxSec)
    {
        Cancel = false; Running = true; Error = ""; Seconds = 0; MBps = 0; Iops = 0;
        Interlocked.Exchange(ref bytes, 0); Interlocked.Exchange(ref ops, 0);
        watch.Reset();
        Thread t = new Thread(delegate () {
            try { Run(write, block, threads, random, span, maxBytes, maxSec); }
            catch (Exception e) { Error = e.Message; }
            finally { Running = false; }
        });
        t.IsBackground = true;
        t.Start();
    }

    static void Run(bool write, int block, int threads, bool random, long span, long maxBytes, double maxSec)
    {
        long blocks = span / block;
        if (blocks < 1) throw new Exception("test file too small");
        next = -1;
        byte[] pattern = new byte[block];
        new Random().NextBytes(pattern);             // random data, so drives that compress can not cheat
        SafeFileHandle[] hs = new SafeFileHandle[threads];
        IntPtr[] bufs = new IntPtr[threads];
        Thread[] ws = new Thread[threads];
        ManualResetEvent go = new ManualResetEvent(false);
        string err = null;
        try
        {
            for (int i = 0; i < threads; i++)
            {
                hs[i] = CreateFileW(path, RW, SHARE_ALL, IntPtr.Zero, OPEN_EXISTING, NO_BUFFERING, IntPtr.Zero);
                if (hs[i].IsInvalid) throw new Exception(Win32Msg());
                bufs[i] = VirtualAlloc(IntPtr.Zero, (UIntPtr)(uint)block, 0x3000, 4);   // page aligned, needed for NO_BUFFERING
                if (bufs[i] == IntPtr.Zero) throw new Exception("out of memory");
                Marshal.Copy(pattern, 0, bufs[i], block);
            }
            for (int i = 0; i < threads; i++)
            {
                int me = i;
                ws[i] = new Thread(delegate () {
                    SafeFileHandle h = hs[me];
                    IntPtr b = bufs[me];
                    Random rnd = new Random(Environment.TickCount * 31 + me);
                    go.WaitOne();
                    while (!Cancel)
                    {
                        long blk;
                        if (random) blk = (long)(rnd.NextDouble() * blocks);
                        else
                        {
                            blk = Interlocked.Increment(ref next);
                            if (maxBytes > 0 && blk * block >= maxBytes) break;
                            blk %= blocks;
                        }
                        int done = 0;
                        bool ok = SetFilePointerEx(h, blk * block, IntPtr.Zero, 0)
                               && (write ? WriteFile(h, b, block, out done, IntPtr.Zero) : ReadFile(h, b, block, out done, IntPtr.Zero));
                        if (!ok || done != block) { if (err == null) err = ok ? "short read/write" : Win32Msg(); Cancel = true; break; }
                        Interlocked.Add(ref bytes, block);
                        Interlocked.Increment(ref ops);
                        if (watch.Elapsed.TotalSeconds >= maxSec) break;
                    }
                    if (write) FlushFileBuffers(h);   // counts into the time: data must really be on the drive
                });
                ws[i].IsBackground = true;
                ws[i].Start();
            }
            watch.Start();
            go.Set();
            foreach (Thread w in ws) w.Join();
            watch.Stop();
        }
        finally
        {
            foreach (SafeFileHandle h in hs) if (h != null) h.Dispose();
            foreach (IntPtr b in bufs) if (b != IntPtr.Zero) VirtualFree(b, UIntPtr.Zero, 0x8000);
        }
        if (err != null) Error = err;
        Seconds = watch.Elapsed.TotalSeconds;
        if (Seconds > 0) { MBps = Interlocked.Read(ref bytes) / Seconds / 1e6; Iops = Interlocked.Read(ref ops) / Seconds; }
    }
}
'@

# ---- helpers -------------------------------------------------------------------
function Fmt-Size([double]$b) {
    if ($b -ge 1TB) { '{0:N2} TB' -f ($b / 1TB) } elseif ($b -ge 1GB) { '{0:N0} GB' -f ($b / 1GB) } else { '{0:N0} MB' -f ($b / 1MB) }
}
function Fmt-Data([double]$b) {
    if ($b -ge 1e12) { '{0:N1} TB' -f ($b / 1e12) } elseif ($b -ge 1e9) { '{0:N0} GB' -f ($b / 1e9) } else { '{0:N0} MB' -f ($b / 1e6) }
}
function Fmt-Hours([double]$h) {
    '{0:N0} h  = {1:N0} days = {2:N1} years of running' -f $h, ($h / 24), ($h / 8766)
}
function Bar($pct, $txt) {
    $v = [double]$pct
    if ($v -lt 0) { $v = 0 }
    if ($v -gt 100) { $v = 100 }
    $n   = [int][Math]::Round($v / 5)
    $col = if ($v -ge 50) { 'Green' } elseif ($v -ge 20) { 'Yellow' } else { 'Red' }
    Write-Host '   [' -NoNewline -ForegroundColor Gray
    Write-Host ('#' * $n) -NoNewline -ForegroundColor $col
    Write-Host ('-' * (20 - $n)) -NoNewline -ForegroundColor DarkGray
    Write-Host ('] {0:N0} % {1}' -f $v, $txt) -ForegroundColor $col
}

# ATA strings are stored with the 2 bytes of every word swapped
function Ata-Str($id, $w0, $w1) {
    $sb = New-Object Text.StringBuilder
    for ($w = $w0; $w -le $w1; $w++) { [void]$sb.Append([char]$id[2 * $w + 1]).Append([char]$id[2 * $w]) }
    $sb.ToString().Trim([char]0, ' ')
}

$attrNames = @{
    1 = 'Read error rate'; 2 = 'Throughput performance'; 3 = 'Spin-up time'; 4 = 'Start/stop count'; 5 = 'Reallocated sectors'
    7 = 'Seek error rate'; 8 = 'Seek time performance'; 9 = 'Power-on hours'; 10 = 'Spin retry count'; 11 = 'Calibration retries'
    12 = 'Power cycle count'; 13 = 'Soft read error rate'; 160 = 'Uncorrectable sectors'; 161 = 'Valid spare blocks'
    163 = 'Initial bad blocks'; 164 = 'Total erase count'; 165 = 'Max erase count'; 166 = 'Min erase count'; 167 = 'Avg erase count'
    168 = 'SATA PHY errors'; 169 = 'Remaining life'; 170 = 'Available reserved space'; 171 = 'Program fail count'
    172 = 'Erase fail count'; 173 = 'Wear leveling count'; 174 = 'Unexpected power loss'; 175 = 'Program fail (chip)'
    176 = 'Erase fail (chip)'; 177 = 'Wear leveling count'; 178 = 'Used reserved blocks (chip)'; 179 = 'Used reserved blocks'
    180 = 'Unused reserved blocks'; 181 = 'Program fail count'; 182 = 'Erase fail count'; 183 = 'SATA downshifts'
    184 = 'End-to-end errors'; 187 = 'Reported uncorrectable'; 188 = 'Command timeouts'; 189 = 'High fly writes'
    190 = 'Airflow temperature'; 191 = 'Shocks (G-sense)'; 192 = 'Power-off retracts'; 193 = 'Load/unload cycles'
    194 = 'Temperature'; 195 = 'ECC recovered'; 196 = 'Reallocation events'; 197 = 'Pending sectors'; 198 = 'Uncorrectable sectors'
    199 = 'CRC errors (cable)'; 200 = 'Write error rate'; 201 = 'Soft read errors'; 202 = 'Life left / DAM errors'
    206 = 'Flying height'; 210 = 'RAIN success'; 220 = 'Disk shift'; 222 = 'Loaded hours'; 223 = 'Load retries'
    224 = 'Load friction'; 225 = 'Load/unload cycles'; 226 = 'Load-in time'; 230 = 'Head amplitude / life'
    231 = 'Life left'; 232 = 'Available reserved space'; 233 = 'Media wearout'; 234 = 'Avg erase count'
    235 = 'Good block count'; 240 = 'Head flying hours'; 241 = 'Total host writes'; 242 = 'Total host reads'
    243 = 'Total host writes (high)'; 244 = 'Avg erase count'; 245 = 'Max erase count'; 246 = 'Total host sector writes'
    247 = 'Host program pages'; 248 = 'FTL program pages'; 249 = 'NAND writes (GiB)'; 250 = 'Read error retry rate'
    251 = 'Min spares remaining'; 252 = 'New bad flash blocks'; 254 = 'Free fall events'
}

function New-Health($src) {
    @{ Source = $src; Level = 0; Notes = New-Object Collections.ArrayList; Rows = New-Object Collections.ArrayList
       Hours = $null; Cycles = $null; Temp = $null; Life = $null; Written = $null; ReadB = $null; Attrs = $null }
}
# level 0 = info, 1 = caution, 2 = bad
function Add-Note($H, $lvl, $t) { [void]$H.Notes.Add(@($lvl, $t)); if ($lvl -gt $H.Level) { $H.Level = $lvl } }
function Add-Row($H, $k, $v, $c = 'White') { [void]$H.Rows.Add(@($k, $v, $c)) }

# ---- drives --------------------------------------------------------------------
function Get-Drives {
    $pds = @{}
    try { foreach ($p in Get-PhysicalDisk) { $pds["$($p.DeviceId)"] = $p } } catch {}
    $parts = @{}
    try {
        foreach ($p in Get-Partition) {
            $c = [int][char]$p.DriveLetter
            if ($c -ge 65) { $parts[([string][char]$c).ToUpper()] = [int]$p.DiskNumber }
        }
    } catch {}
    foreach ($ld in Get-CimInstance Win32_LogicalDisk) {
        $L  = $ld.DeviceID.Substring(0, 1).ToUpper()
        $dn = $parts[$L]
        [pscustomobject]@{
            Letter = $L; Label = "$($ld.VolumeName)"; FS = "$($ld.FileSystem)"; Size = [double]$ld.Size; Free = [double]$ld.FreeSpace
            DriveType = [int]$ld.DriveType; Net = "$($ld.ProviderName)"; Disk = $dn
            PD = $(if ($null -ne $dn) { $pds["$dn"] } else { $null })
        }
    }
}

function Kind-Short($d) {
    if ($d.DriveType -eq 4) { return 'network drive' }
    if ($d.DriveType -eq 5) { return 'CD / DVD' }
    if (-not $d.PD) { return '' }
    $bus = "$($d.PD.BusType)"; $mt = "$($d.PD.MediaType)"
    if ($bus -eq 'NVMe') { return 'NVMe SSD' }
    if ($mt -eq 'Unspecified') { $mt = '' }
    (@($bus, $mt) | Where-Object { $_ }) -join ' '
}

function Show-List($drives) {
    Head 'drives'
    foreach ($d in $drives) {
        $name  = if ($d.Label) { $d.Label } else { '(no name)' }
        $size  = if ($d.Size) { Fmt-Size $d.Size } else { '-' }
        $free  = if ($d.Size) { (Fmt-Size $d.Free) + ' free' } else { '' }
        $model = if ($d.PD) { "$($d.PD.FriendlyName)" } elseif ($d.Net) { $d.Net } else { '' }
        $kind  = Kind-Short $d
        if ($kind) { $model = "$model  ($kind)" }
        Write-Host ('   {0}:  ' -f $d.Letter) -NoNewline -ForegroundColor White
        Write-Host ('{0,-14} {1,10} {2,15}   ' -f $name, $size, $free) -NoNewline -ForegroundColor Gray
        Write-Host $model -ForegroundColor DarkCyan
    }
}

# ---- how the drive is connected: PCIe generation + lanes (NVMe), UAS / BOT (USB) ----
function Get-Link($n, $bus) {
    try {
        $dd  = Get-CimInstance Win32_DiskDrive -Filter "Index=$n"
        $par = (Get-PnpDeviceProperty -InstanceId $dd.PNPDeviceID -KeyName DEVPKEY_Device_Parent -ErrorAction Stop).Data
        if ($bus -eq 'USB' -and $par -like 'USB\*') {
            $svc = (Get-PnpDevice -InstanceId $par -ErrorAction Stop).Service
            if ($svc -eq 'UASPStor') { return @{ Text = 'UAS mode (fast USB 3 mode)' } }
            if ($svc -eq 'USBSTOR')  { return @{ Text = 'BOT mode (older USB mode, a bit slower)' } }
            return $null
        }
        if ($bus -ne 'NVMe' -or $par -notlike 'PCI\*') { return $null }
        $v = @{}
        foreach ($pp in Get-PnpDeviceProperty -InstanceId $par -ErrorAction Stop -KeyName DEVPKEY_PciDevice_CurrentLinkSpeed, DEVPKEY_PciDevice_MaxLinkSpeed, DEVPKEY_PciDevice_CurrentLinkWidth, DEVPKEY_PciDevice_MaxLinkWidth) {
            $v[$pp.KeyName -replace '^DEVPKEY_PciDevice_', ''] = $pp.Data
        }
        $curS = [int]$v.CurrentLinkSpeed; $maxS = [int]$v.MaxLinkSpeed; $curW = [int]$v.CurrentLinkWidth; $maxW = [int]$v.MaxLinkWidth
        if ($curS -lt 1 -or $curS -gt 6 -or $curW -lt 1) { return $null }
        $gen  = @{ 1 = '1.0'; 2 = '2.0'; 3 = '3.0'; 4 = '4.0'; 5 = '5.0'; 6 = '6.0' }
        $lane = @{ 1 = 0.25; 2 = 0.5; 3 = 0.985; 4 = 1.969; 5 = 3.938; 6 = 7.563 }   # GB/s per lane
        if ($maxS -lt $curS -or $maxS -gt 6) { $maxS = $curS }
        if ($maxW -lt $curW) { $maxW = $curW }
        $r = @{
            CurText = "PCIe $($gen[$curS]) x$curW"; CurGBs = $lane[$curS] * $curW
            MaxText = "PCIe $($gen[$maxS]) x$maxW"; MaxGBs = $lane[$maxS] * $maxW
        }
        $r.Slow = ($r.MaxGBs -gt $r.CurGBs * 1.1)
        $r.Text = '{0} (max ~{1:N1} GB/s)' -f $r.CurText, $r.CurGBs
        $r
    } catch { $null }
}

# ---- SSD or HDD ---------------------------------------------------------------
function Get-Kind($p, $id, $attrs, $n) {
    $bus = "$($p.BusType)"; $mt = "$($p.MediaType)"
    if ($bus -eq 'NVMe') { return @{ Kind = 'SSD'; Why = 'NVMe drives are always flash' } }
    if ($id) {
        $rot = [BitConverter]::ToUInt16($id, 434)              # word 217: 1 = no spinning parts, else rpm
        if ($rot -eq 1) { return @{ Kind = 'SSD'; Why = 'the drive says: no spinning parts' } }
        if ($rot -ge 0x401 -and $rot -lt 0xFFFF) { return @{ Kind = 'HDD'; Why = "the drive says: spins at $rot rpm" } }
    }
    if ($mt -eq 'SSD' -or $mt -eq 'HDD') { return @{ Kind = $mt; Why = 'Windows says so' } }
    $sp = [DI]::SeekPenalty($n)
    if ($sp -eq $true)  { return @{ Kind = 'HDD'; Why = 'Windows sees seek delay (spinning disk)' } }
    if ($sp -eq $false) { return @{ Kind = 'SSD'; Why = 'Windows sees no seek delay (flash)' } }
    if ($attrs) {
        $ids = @($attrs | ForEach-Object { [int]$_.Id })
        if ($ids | Where-Object { $_ -in 3, 10, 191, 192, 193, 240 }) { return @{ Kind = 'HDD'; Why = 'it has HDD-only SMART values (spin-up, head parking)' } }
        if ($ids | Where-Object { $_ -in 169, 173, 177, 202, 231, 233 }) { return @{ Kind = 'SSD'; Why = 'it has SSD-only SMART values (wear leveling)' } }
    }
    @{ Kind = $null; Why = '' }
}

# ---- health: NVMe --------------------------------------------------------------
function Get-NvmeHealth($log) {
    # (not $h: PowerShell variables ignore case, $h would be the same as $H)
    $H = New-Health 'NVMe health log'
    $cw     = $log[0]
    $spare  = $log[3]; $spareT = $log[4]; $used = $log[5]
    $media  = [DI]::U128($log, 160); $errlog = [DI]::U128($log, 176); $unsafe = [DI]::U128($log, 144)
    $warnT  = [BitConverter]::ToUInt32($log, 192); $critT = [BitConverter]::ToUInt32($log, 196)
    $H.Temp    = ($log[1] + 256 * $log[2]) - 273
    $H.Hours   = [DI]::U128($log, 128)
    $H.Cycles  = [DI]::U128($log, 112)
    $H.Written = [DI]::U128($log, 48) * 512000
    $H.ReadB   = [DI]::U128($log, 32) * 512000
    $H.Life    = 100 - $used
    Add-Row $H 'spare blocks' ('{0} %  (warns below {1} %)' -f $spare, $spareT) $(if ($spare -lt $spareT) { 'Red' } else { 'White' })
    Add-Row $H 'unsafe shutdowns' ('{0:N0}  (power cut / reset without shutting down)' -f $unsafe)
    Add-Row $H 'media errors' ('{0:N0}  (data the drive could not read correctly, should be 0)' -f $media) $(if ($media -gt 0) { 'Yellow' } else { 'White' })
    Add-Row $H 'error log entries' ('{0:N0}  (mostly harmless driver/command errors)' -f $errlog)
    if ($warnT -or $critT) { Add-Row $H 'too hot' ('{0:N0} min above warning temp, {1:N0} min above critical temp' -f $warnT, $critT) 'Yellow' }
    if ($cw -band 1)  { Add-Note $H 2 'the drive warns: spare blocks are running out' }
    if ($cw -band 2)  { Add-Note $H 1 'the drive warns: temperature too high' }
    if ($cw -band 4)  { Add-Note $H 2 'the drive warns: reliability is degraded (too many media errors)' }
    if ($cw -band 8)  { Add-Note $H 2 'the drive switched itself to READ ONLY - copy your data off it now' }
    if ($cw -band 16) { Add-Note $H 2 'the drive warns: its power-loss backup failed' }
    if ($spare -lt $spareT) { Add-Note $H 2 "spare blocks ($spare %) are below the limit ($spareT %)" }
    if ($media -gt 0) { Add-Note $H 1 "$media media errors - data could not be read correctly at least once" }
    if ($used -ge 100) { Add-Note $H 2 'the rated write endurance is used up (100 %)' }
    elseif ($used -ge 90) { Add-Note $H 1 "only $(100 - $used) % of the rated write endurance left" }
    if ($H.Temp -ge 75) { Add-Note $H 1 "hot: $($H.Temp) $($deg)C (NVMe drives slow down at ~80 $($deg)C) - add a heatsink / airflow" }
    $H
}

# ---- health: SATA / USB (ATA SMART) ---------------------------------------------
function Get-AtaAttrs($sm, $th) {
    for ($i = 0; $i -lt 30; $i++) {
        $o = 2 + $i * 12; $aid = [int]$sm[$o]
        if ($aid -eq 0) { continue }
        $raw = [long]0
        for ($k = 5; $k -ge 0; $k--) { $raw = $raw * 256 + $sm[$o + 5 + $k] }
        $thr = 0
        if ($th) { for ($j = 0; $j -lt 30; $j++) { if ($th[2 + $j * 12] -eq $aid) { $thr = [int]$th[3 + $j * 12]; break } } }
        $nm = $attrNames[$aid]; if (-not $nm) { $nm = 'Vendor specific' }
        [pscustomobject]@{ Id = $aid; Name = $nm; Cur = [int]$sm[$o + 3]; Worst = [int]$sm[$o + 4]; Thr = $thr; Raw = $raw }
    }
}

function Get-AtaHealth($attrs, $kind, $model) {
    $H = New-Health 'SMART'
    $H.Attrs = $attrs
    $get = @{}
    foreach ($x in $attrs) { if (-not $get.ContainsKey($x.Id)) { $get[$x.Id] = $x } }
    $lo32 = 4294967296
    if ($get[9])   { $H.Hours  = $get[9].Raw % $lo32 }
    if ($get[12])  { $H.Cycles = $get[12].Raw % $lo32 }
    if ($get[194]) { $H.Temp = [int]($get[194].Raw % 256) } elseif ($get[190]) { $H.Temp = [int]($get[190].Raw % 256) }
    # writes: most drives count 512 byte blocks, some vendors count bigger units
    $unit = 512
    if ($model -match 'INTEL') { $unit = 32MB } elseif ($model -match 'KINGSTON|SanDisk|SA400') { $unit = 1GB }
    if ($get[241]) { $H.Written = [double]$get[241].Raw * $unit } elseif ($get[246]) { $H.Written = [double]$get[246].Raw * 512 }
    if ($get[242]) { $H.ReadB = [double]$get[242].Raw * $unit }
    if ($kind -eq 'SSD') {
        foreach ($i in 231, 202, 177, 233, 169) {
            $x = $get[$i]
            if ($x -and $x.Cur -ge 1 -and $x.Cur -le 100) { $H.Life = $x.Cur; break }
        }
    }
    if ($kind -ne 'SSD') {
        if ($get[4])   { Add-Row $H 'start/stop count' ('{0:N0}  (motor spin-ups)' -f ($get[4].Raw % $lo32)) }
        if ($get[193]) { Add-Row $H 'head parkings' ('{0:N0}  (HDDs are usually rated for 300.000 - 600.000)' -f ($get[193].Raw % $lo32)) }
        if ($get[240]) { Add-Row $H 'head flying hours' ('{0:N0} h' -f ($get[240].Raw % $lo32)) }
    }
    if ($get[174]) { Add-Row $H 'unsafe shutdowns' ('{0:N0}  (power cut without shutting down)' -f ($get[174].Raw % $lo32)) }
    if ($get[192] -and $kind -ne 'SSD') { Add-Row $H 'emergency parkings' ('{0:N0}  (power cut / unplugged while running)' -f ($get[192].Raw % $lo32)) }

    foreach ($x in $attrs) {
        if ($x.Thr -gt 0 -and $x.Cur -gt 0 -and $x.Cur -le $x.Thr) {
            Add-Note $H 2 ("'{0}' is at its failure limit ({1} <= {2}) - the drive itself says it is failing" -f $x.Name, $x.Cur, $x.Thr)
        }
    }
    $checks = @(
        @(5,   'reallocated sectors: {0} - bad spots the drive already had to swap out'),
        @(197, 'pending sectors: {0} - spots that could not be read and are waiting to be swapped'),
        @(198, 'uncorrectable sectors: {0} - data that could not be read at all'),
        @(187, 'reported uncorrectable errors: {0} - reads that failed'),
        @(10,  'spin retries: {0} - the motor had trouble spinning up')
    )
    foreach ($c in $checks) {
        $x = $get[$c[0]]
        if ($x -and ($x.Raw % $lo32) -gt 0) { Add-Note $H 1 ($c[1] -f ('{0:N0}' -f ($x.Raw % $lo32))) }
    }
    if ($get[199] -and ($get[199].Raw % $lo32) -gt 0) {
        Add-Note $H 0 ('{0:N0} transfer errors on the cable / USB connection (not the disk itself) - only a problem if it keeps rising' -f ($get[199].Raw % $lo32))
    }
    $hot = if ($kind -eq 'SSD') { 70 } else { 55 }
    if ($H.Temp -ge $hot) { Add-Note $H 1 "hot: $($H.Temp) $($deg)C - more airflow helps it live longer" }
    $H
}

# ---- health: fallback = Windows storage counters (admin) -------------------------
function Get-SrcHealth($r, $kind) {
    $H = New-Health 'Windows storage counters'
    if ($r.PowerOnHours) { $H.Hours = [double]$r.PowerOnHours }
    if ($r.Temperature)  { $H.Temp = [int]$r.Temperature }
    if ($kind -eq 'SSD' -and $null -ne $r.Wear) { $H.Life = 100 - [int]$r.Wear }
    if ($r.StartStopCycleCount)  { Add-Row $H 'start/stop count' ('{0:N0}' -f $r.StartStopCycleCount) }
    if ($r.LoadUnloadCycleCount) { Add-Row $H 'head parkings' ('{0:N0}' -f $r.LoadUnloadCycleCount) }
    if ($r.ManufactureDate)      { Add-Row $H 'made' "$($r.ManufactureDate)" }
    if ($r.ReadErrorsUncorrected -gt 0)  { Add-Note $H 1 "$($r.ReadErrorsUncorrected) read errors that could not be fixed" }
    if ($r.WriteErrorsUncorrected -gt 0) { Add-Note $H 1 "$($r.WriteErrorsUncorrected) write errors that could not be fixed" }
    if ($null -eq $H.Hours -and $null -eq $H.Temp -and $null -eq $H.Life) { return $null }
    $H
}

# ---- show one drive --------------------------------------------------------------
function Show-Drive($d) {
    $title = "$($d.Letter):"; if ($d.Label) { $title += "  $($d.Label)" }
    Head "===== $title ====="
    if ($d.Size) {
        Row 'size' ('{0}  ({1} free = {2:N0} %)' -f (Fmt-Size $d.Size), (Fmt-Size $d.Free), (100 * $d.Free / $d.Size))
    } else { Bad 'no medium inside / locked (BitLocker?)' }
    if ($d.FS) { Row 'file system' $d.FS }
    if ($d.DriveType -eq 4) { Info "network drive ($($d.Net)) - health data only on the pc the disk is built into"; return $null }
    if ($d.DriveType -eq 5) { Info 'CD / DVD drive - no health data'; return $null }
    $p = $d.PD
    if (-not $p) { Bad 'could not find the disk behind this drive letter (dynamic disk / storage space / virtual drive?)'; return $null }
    $n   = [int]$d.Disk
    $bus = "$($p.BusType)"

    Write-Host '        reading the drive..' -ForegroundColor DarkGray
    $nv = $null; $id = $null; $sm = $null; $th = $null; $attrs = $null
    if ($bus -eq 'NVMe') { $nv = [DI]::NvmeHealth($n) }
    elseif ($bus -notin 'Spaces', 'File Backed Virtual', 'Virtual') {
        $usb = ($bus -eq 'USB')
        $id  = [DI]::Ata($n, 0, 0xEC, $usb)
        $sm  = [DI]::Ata($n, 0xD0, 0xB0, $usb)
        if ($sm) { $th = [DI]::Ata($n, 0xD1, 0xB0, $usb); $attrs = @(Get-AtaAttrs $sm $th) }
    }

    Row 'model' "$($p.FriendlyName)"
    if ($id) {
        $im = Ata-Str $id 27 46
        if ($im -and $im -ne "$($p.FriendlyName)".Trim()) { Row 'drive inside' $im }
    }
    $sn = "$($p.SerialNumber)".Trim().TrimEnd('.')
    if ($id -and $bus -eq 'USB') { $s2 = Ata-Str $id 10 19; if ($s2) { $sn = $s2 } }
    if ($sn) { Row 'serial' $sn }
    if ($p.FirmwareVersion) { Row 'firmware' "$($p.FirmwareVersion)" }
    $con = $bus
    $link = Get-Link $n $bus
    if ($link -and $link.Text) { $con += ", $($link.Text)" }
    if ($id) {
        $w76 = [BitConverter]::ToUInt16($id, 152)
        if ($w76 -ne 0 -and $w76 -ne 0xFFFF) {
            if ($w76 -band 8) { $con += ', SATA 6 Gb/s' } elseif ($w76 -band 4) { $con += ', SATA 3 Gb/s' } elseif ($w76 -band 2) { $con += ', SATA 1.5 Gb/s' }
        }
        $ff = $id[336] -band 0x0F
        $ffName = @{ 1 = '5.25 inch'; 2 = '3.5 inch'; 3 = '2.5 inch'; 4 = '1.8 inch'; 5 = 'smaller than 1.8 inch' }[[int]$ff]
        if ($ffName) { $con += ", $ffName" }
    }
    Row 'connection' $con $(if ($link -and $link.Slow) { 'Yellow' } else { 'White' })
    if ($link -and $link.Slow) {
        Bad ('the drive could do {0} (~{1:N1} GB/s), but runs at {2} (~{3:N1} GB/s max)' -f $link.MaxText, $link.MaxGBs, $link.CurText, $link.CurGBs)
        Info 'the slot / board gives it less: chipset M.2 slot, lanes shared with GPU / USB4 / another M.2, or a BIOS setting'
        Info '(check the M.2 slot table in your mainboard manual)'
    }
    Row 'capacity' ('{0:N0} GB' -f ($p.Size / 1e9))

    # SSD or HDD
    $k = Get-Kind $p $id $attrs $n
    if (-not $k.Kind -and $interactive) {
        Bad 'could not find out if this is an SSD or an HDD'
        $ans = Read-Host '        s = SSD / USB stick / SD card,  h = HDD (spinning disk),  Enter = do not know'
        if ($ans -match '^s') { $k = @{ Kind = 'SSD'; Why = 'you said so' } }
        elseif ($ans -match '^h') { $k = @{ Kind = 'HDD'; Why = 'you said so' } }
    }
    $kind = $k.Kind
    switch ($kind) {
        'SSD'   { Row 'type' "SSD / flash  ($($k.Why))" }
        'HDD'   { Row 'type' "HDD / spinning disk  ($($k.Why))" }
        default { Row 'type' 'unknown' 'DarkGray' }
    }
    $hs = "$($p.HealthStatus)"
    if ($hs) { Row 'windows says' $hs $(if ($hs -eq 'Healthy') { 'Green' } elseif ($hs -eq 'Warning') { 'Yellow' } else { 'Red' }) }

    # health data
    $H = $null
    if ($nv) { $H = Get-NvmeHealth $nv }
    elseif ($attrs) { $H = Get-AtaHealth $attrs $kind ("$($p.FriendlyName) " + $(if ($id) { Ata-Str $id 27 46 })) }
    elseif ($isAdmin) { try { $H = Get-SrcHealth (Get-StorageReliabilityCounter -PhysicalDisk $p -ErrorAction Stop) $kind } catch {} }

    Head 'health'
    if (-not $H) {
        if (-not $isAdmin -and $bus -ne 'NVMe') { Bad 'start it as admin to see the health data of SATA / USB drives' }
        elseif ($bus -eq 'USB') { Bad 'this drive does not give out health data over USB (normal for USB sticks, SD cards and some USB cases)' }
        else { Bad "the drive gives out no health data ($([DI]::LastError))" }
        return @{ Kind = $kind; Bus = $bus; Link = $link }
    }
    $verdict = @('GOOD', 'CAUTION', 'BAD')[$H.Level]
    $vcol    = @('Green', 'Yellow', 'Red')[$H.Level]
    Row 'status' $verdict $vcol
    if ($null -ne $H.Hours)  { Row 'powered on' (Fmt-Hours $H.Hours) }
    if ($null -ne $H.Cycles) { Row 'switched on' ('{0:N0} times' -f $H.Cycles) }
    if ($null -ne $H.Temp -and $H.Temp -gt 0 -and $H.Temp -lt 150) { Row 'temperature' "$($H.Temp) $($deg)C" }
    if ($H.Written) { Row 'data written' (Fmt-Data $H.Written) }
    if ($H.ReadB)   { Row 'data read' (Fmt-Data $H.ReadB) }
    foreach ($r in $H.Rows) { Row $r[0] $r[1] $r[2] }
    foreach ($nt in $H.Notes) {
        switch ($nt[0]) { 2 { Err $nt[1] } 1 { Bad $nt[1] } default { Info $nt[1] } }
    }

    # how much life is left
    Head 'how much life is left'
    if ($kind -eq 'SSD') {
        if ($null -ne $H.Life) {
            Bar $H.Life 'life left (wear)'
            Info 'SSDs wear out by writing, not by running hours: 100 % = new, 0 % = rated writes used up'
            Info '(most keep working past 0 %, but then do not trust them with important data)'
            $usedPct = 100 - $H.Life
            if ($usedPct -ge 3 -and $H.Written) {
                $total = $H.Written / ($usedPct / 100)
                Info ('so it is good for roughly {0} of writing in total, ~{1} of that is left' -f (Fmt-Data $total), (Fmt-Data ($total - $H.Written)))
                if ($H.Hours) {
                    Info ('at the same pace that is ~{0:N0} more years of running (power-on time)' -f ($H.Hours * $H.Life / $usedPct / 8766))
                }
            } elseif ($usedPct -lt 3) {
                Info 'barely used - nothing to worry about'
            }
        } else { Info 'the drive does not report its wear' }
    } elseif ($kind -eq 'HDD') {
        if ($null -ne $H.Hours) {
            $usedPct = $H.Hours / 438                       # 43.800 h = 5 years of running
            Bar (100 - $usedPct) 'rough guess from the running hours'
            Info 'HDDs have no fixed life: many run 5+ years non-stop (43.800 h), some die early'
            Info 'bad / pending sectors (checked above) say more than the hours'
            $age = if ($H.Hours -lt 8766) { 'young (less than 1 year of running)' }
                   elseif ($H.Hours -lt 26298) { 'normal (1 - 3 years of running)' }
                   elseif ($H.Hours -lt 43830) { 'older (3 - 5 years of running) - keep backups' }
                   else { 'old (5+ years of running) - back up and plan a replacement' }
            Row 'age' $age $(if ($H.Hours -lt 26298) { 'Green' } elseif ($H.Hours -lt 43830) { 'Yellow' } else { 'Red' })
        } else { Info 'the drive does not report its running hours' }
    } else {
        if ($null -ne $H.Hours) { Info 'type unknown - see running hours above' }
    }
    if ($H.Level -ge 1) { Write-Host ''; Bad 'back up the important data on this drive' }

    # full SMART table
    if ($H.Attrs) {
        Head 'SMART values (now / worst = 100 or 200 is perfect, below the limit = failing)'
        Write-Host ('   {0,-4}{1,-28}{2,5}{3,7}{4,8}  {5,20}' -f 'ID', 'name', 'now', 'worst', 'limit', 'raw') -ForegroundColor DarkGray
        foreach ($x in $H.Attrs) {
            $col = 'Gray'
            if ($x.Id -in 5, 10, 187, 197, 198 -and ($x.Raw % 4294967296) -gt 0) { $col = 'Yellow' }
            if ($x.Thr -gt 0 -and $x.Cur -gt 0 -and $x.Cur -le $x.Thr) { $col = 'Red' }
            # some values pack more than one number into raw (e.g. temperature + min + max) - show only the real one
            $raw = $x.Raw
            if ($x.Id -in 9, 240)      { $raw = $raw % 4294967296 }
            elseif ($x.Id -in 190, 194) { $raw = $raw % 256 }
            elseif ($x.Id -eq 188)      { $raw = $raw % 65536 }
            Write-Host ('   {0:X2}  {1,-28}{2,5}{3,7}{4,8}  {5,20:N0}' -f $x.Id, $x.Name, $x.Cur, $x.Worst, $x.Thr, $raw) -ForegroundColor $col
        }
    }
    @{ Kind = $kind; Bus = $bus; Link = $link }
}

# ---- speed test --------------------------------------------------------------------
function Invoke-Step($label, $write, $block, $threads, $random, $span, $maxBytes, $sec) {
    [Bench]::Start($write, $block, $threads, $random, $span, $maxBytes, $sec)
    while ([Bench]::Running) {
        Start-Sleep -Milliseconds 200
        if ($interactive) {
            while ([Console]::KeyAvailable) {
                $key = [Console]::ReadKey($true)
                if ($key.Key -eq 'Q' -or $key.Key -eq 'Escape') { [Bench]::Cancel = $true }
            }
        }
        if ($liveOut) {
            $t = [Bench]::Now
            $v = if ($t -gt 0) { [Bench]::Bytes / $t / 1e6 } else { 0 }
            [Console]::Write(("`r   {0,-26}{1,10:N0} MB/s   " -f $label, $v))
        }
    }
    if ($liveOut) { [Console]::Write("`r" + (' ' * 60) + "`r") }
    if ([Bench]::Error) { throw [Bench]::Error }
    if ([Bench]::Cancel) { throw 'stopped (Q)' }
    [pscustomobject]@{ MBps = [Bench]::MBps; Iops = [Bench]::Iops }
}

function Invoke-SpeedTest($d, $info) {
    Head 'speed test'
    $root = "$($d.Letter):\"
    $free = [double]$d.Free
    try { $free = [double](Get-CimInstance Win32_LogicalDisk -Filter "DeviceID='$($d.Letter):'").FreeSpace } catch {}
    $want = [long]$testMB * 1MB
    if ($free -lt $want + 1GB) { $want = [long]([Math]::Floor(($free - 1GB) / 1MB)) * 1MB }
    if ($want -lt 64MB) { Bad "not enough free space on $($d.Letter): for the test (needs ~1 GB free)"; return }

    $file = $root + 'driveinfo-speedtest.tmp'
    if (-not [Bench]::Open($file)) {
        $why = [Bench]::Error
        $file = $null
        # C:\ itself needs admin to write - the temp folder is on the same drive
        if ([IO.Path]::GetPathRoot($env:TEMP).ToUpper() -eq $root.ToUpper()) {
            $file = Join-Path $env:TEMP 'driveinfo-speedtest.tmp'
            if (-not [Bench]::Open($file)) { $why = [Bench]::Error; $file = $null }
        }
        if (-not $file) { Err "can not write to $root ($why)"; return }
    }
    Info ('test file: {0}  ({1:N0} MB, windows deletes it by itself when the test ends)' -f $file, ($want / 1MB))
    Info 'read = data coming from the drive (download), write = data going to the drive (upload)'
    if ($interactive) { Info 'Q = stop' }

    $res = @{}
    try {
        # 1) write the test file once (single stream, max 20 s - slow drives just get a smaller file)
        $null = Invoke-Step 'creating test file' $true 1MB 1 $false $want $want 20
        [Bench]::Size = [Bench]::Bytes
        $size = [Bench]::Size
        if ($size -lt 64MB) { Bad 'the drive is too slow for the test (less than 64 MB in 20 s)'; return }
        if ($size -lt $want) { Info ('slow drive - the test file only got {0:N0} MB in 20 s' -f ($size / 1MB)) }

        $steps = @(
            @{ Key = 'seq';   Label = 'SEQ 1 MB  Q8';  Block = 1MB; Threads = 8;  Random = $false },
            @{ Key = 'rnd32'; Label = 'RND 4 KB  Q32'; Block = 4KB; Threads = 32; Random = $true },
            @{ Key = 'rnd1';  Label = 'RND 4 KB  Q1';  Block = 4KB; Threads = 1;  Random = $true }
        )
        # wake the drive up first (power saving), else the first value comes out too low
        $null = Invoke-Step 'warming up' $false 1MB 8 $false $size 0 1
        foreach ($step in $steps) {
            foreach ($wr in $false, $true) {
                $lbl = $step.Label + $(if ($wr) { '  write' } else { '  read' })
                # big writes stop after 5x the file size (fast NVMe would write 40 GB in 3 s for nothing)
                $cap = if ($wr -and -not $step.Random) { 5 * $size } else { 0 }
                Start-Sleep -Milliseconds 300
                $res["$($step.Key)-$wr"] = Invoke-Step $lbl $wr $step.Block $step.Threads $step.Random $size $cap $testSec
            }
        }
    } catch {
        Bad "speed test stopped: $_"
    } finally {
        [Bench]::Close()
        if ($file -and (Test-Path -LiteralPath $file)) { Remove-Item -LiteralPath $file -Force -ErrorAction SilentlyContinue }
    }
    if (-not $res.Count) { return }

    Write-Host ''
    Write-Host ('   {0,-16}{1,-28}{2,15}{3,15}' -f 'test', '', 'read', 'write') -ForegroundColor DarkGray
    $rows = @(
        @('seq',   'SEQ 1 MB  Q8',  'big files (games, videos)'),
        @('rnd32', 'RND 4 KB  Q32', 'many small files at once'),
        @('rnd1',  'RND 4 KB  Q1',  'small files one by one')
    )
    foreach ($r in $rows) {
        $rd = $res["$($r[0])-False"]; $wt = $res["$($r[0])-True"]
        $a = if ($rd) { '{0:N0} MB/s' -f $rd.MBps } else { '-' }
        $b = if ($wt) { '{0:N0} MB/s' -f $wt.MBps } else { '-' }
        Write-Host ('   {0,-16}' -f $r[1]) -NoNewline -ForegroundColor White
        Write-Host ('{0,-28}' -f $r[2]) -NoNewline -ForegroundColor Gray
        Write-Host ('{0,15}{1,15}' -f $a, $b) -ForegroundColor Green
        if ($r[0] -ne 'seq' -and $rd -and $wt) {
            Write-Host ('   {0,-44}{1,15}{2,15}' -f '', ('{0:N0} IOPS' -f $rd.Iops), ('{0:N0} IOPS' -f $wt.Iops)) -ForegroundColor DarkGray
        }
    }
    Write-Host ''
    $kind = if ($info) { $info.Kind } else { $null }
    $bus  = if ($info) { $info.Bus } else { '' }
    if ($info -and $info.Link -and $info.Link.CurGBs) {
        Info ('limit of the connection: ~{0:N0} MB/s ({1})' -f ($info.Link.CurGBs * 1000), $info.Link.CurText)
    }
    $typical = if ($bus -eq 'NVMe') { 'NVMe SEQ read: PCIe 3 ~3.500, PCIe 4 ~7.000, PCIe 5 ~14.000 MB/s' }
               elseif ($bus -eq 'USB') { 'USB: USB 2 ~40, USB 3 HDD 100-200, USB 3 stick 100-400, USB 3.2 / USB4 SSD 1.000-3.800 MB/s' }
               elseif ($kind -eq 'SSD') { 'SATA SSD: ~550 MB/s SEQ, most SATA SSDs hit that' }
               elseif ($kind -eq 'HDD') { 'HDD: 100-280 MB/s SEQ (slower when the disk is full), 4 KB random is always slow (~1 MB/s)' }
               else { '' }
    if ($typical) { Info "normal values - $typical" }
    Info 'SEQ = big files, RND 4 KB = small files (windows / program start feels like the Q1 value)'
}

# ---- main ------------------------------------------------------------------------
$quit = $false
try {
    Write-Host 'loading..' -ForegroundColor DarkGray
    Add-Type -TypeDefinition $cs
    if (-not $isAdmin) { Bad 'not running as admin: SATA + USB drives show less (NVMe shows everything)' }
    while (-not $quit) {
        $drives = @(Get-Drives)
        Show-List $drives
        if ($argDrive) { $pick = $argDrive; $argDrive = $null }
        elseif ($interactive) { Write-Host ''; $pick = "$(Read-Host 'which drive? letter (e.g. C), Q = quit')".Trim().TrimEnd(':', '\').ToUpper() }
        else { break }
        if (-not $pick -or $pick -eq 'Q') { $quit = $true; break }
        $d = $drives | Where-Object { $_.Letter -eq $pick } | Select-Object -First 1
        if (-not $d) {
            Bad "there is no drive $pick`:"
            if (-not $interactive) { break }
            continue
        }
        $info = Show-Drive $d

        $doSpeed = $argSpeed; $argSpeed = $null
        if ($null -eq $doSpeed -and $interactive -and $d.Size) {
            Write-Host ''
            $ans = Read-Host ('speed test? writes a {0:N0} MB test file to {1}: and deletes it again, takes ~{2} s  (y/n)' -f $testMB, $d.Letter, (6 * $testSec + 15))
            $doSpeed = $ans -match '^(y|j)'
        }
        if ($doSpeed) { Invoke-SpeedTest $d $info }

        if (-not $interactive) { break }
        Write-Host ''
        if ("$(Read-Host 'Enter = another drive, Q = quit')" -match '^q') { $quit = $true }
    }
} catch {
    Err "$_"
}
if ($interactive -and -not $quit) { Write-Host ''; Read-Host 'Press Enter to close' | Out-Null }
