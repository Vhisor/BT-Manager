# ==========================================================================
# Bluetooth Manager for Windows PowerShell 5.1
# Commands: on, off, status, scan, list, pair, connect, disconnect,
#           unpair, remove, info, help
# Paste this whole file into your PowerShell profile, or dot-source it:
#   . "C:\path\to\bt.ps1"
# ==========================================================================

$script:BtReady = $false
$script:BtAsTask = $null
$script:BtProps = [string[]]@(
    'System.Devices.Aep.IsPaired'
    'System.Devices.Aep.IsConnected'
    'System.Devices.Aep.DeviceAddress'
    'System.Devices.Aep.SignalStrength'
)

# --------------------------------------------------------------------------
# Loads the Windows Runtime types once
# --------------------------------------------------------------------------
function Initialize-BtRuntime {
    if ($script:BtReady) { return }

    Add-Type -AssemblyName System.Runtime.WindowsRuntime

    [Windows.Devices.Radios.Radio,Windows.System.Devices,ContentType=WindowsRuntime] | Out-Null
    [Windows.Devices.Enumeration.DeviceInformation,Windows.Devices.Enumeration,ContentType=WindowsRuntime] | Out-Null
    [Windows.Devices.Enumeration.DeviceInformationKind,Windows.Devices.Enumeration,ContentType=WindowsRuntime] | Out-Null
    [Windows.Devices.Bluetooth.BluetoothDevice,Windows.Devices.Bluetooth,ContentType=WindowsRuntime] | Out-Null
    [Windows.Devices.Bluetooth.BluetoothLEDevice,Windows.Devices.Bluetooth,ContentType=WindowsRuntime] | Out-Null

    $script:BtAsTask = [System.WindowsRuntimeSystemExtensions].GetMethods() |
        Where-Object {
            $_.Name -eq 'AsTask' -and
            $_.GetParameters().Count -eq 1 -and
            $_.GetParameters()[0].ParameterType.Name -eq 'IAsyncOperation`1'
        } | Select-Object -First 1

    $script:BtReady = $true
}

# --------------------------------------------------------------------------
# Native helper used by connect, disconnect and connection checks
# (Classic Bluetooth devices only)
# --------------------------------------------------------------------------
function Initialize-BtNative3 {
    if ('BtNative3' -as [type]) { return }

    Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;

public static class BtNative3
{
    [StructLayout(LayoutKind.Sequential)]
    public struct SYSTEMTIME
    {
        public ushort wYear, wMonth, wDayOfWeek, wDay, wHour, wMinute, wSecond, wMilliseconds;
    }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    public struct BLUETOOTH_DEVICE_INFO
    {
        public uint dwSize;
        public ulong Address;
        public uint ulClassofDevice;
        public int fConnected;
        public int fRemembered;
        public int fAuthenticated;
        public SYSTEMTIME stLastSeen;
        public SYSTEMTIME stLastUsed;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 248)]
        public string szName;
    }

    [DllImport("bthprops.cpl", SetLastError = true)]
    static extern uint BluetoothGetDeviceInfo(IntPtr hRadio, ref BLUETOOTH_DEVICE_INFO pbtdi);

    [DllImport("bthprops.cpl", SetLastError = true)]
    static extern uint BluetoothSetServiceState(IntPtr hRadio, ref BLUETOOTH_DEVICE_INFO pbtdi, ref Guid pGuidService, uint dwServiceFlags);

    [DllImport("bthprops.cpl", SetLastError = true)]
    static extern uint BluetoothEnumerateInstalledServices(IntPtr hRadio, ref BLUETOOTH_DEVICE_INFO pbtdi, ref uint pcServiceInout, [Out] Guid[] pGuidServices);

    static BLUETOOTH_DEVICE_INFO NewInfo(ulong address)
    {
        BLUETOOTH_DEVICE_INFO info = new BLUETOOTH_DEVICE_INFO();
        info.dwSize = (uint)Marshal.SizeOf(typeof(BLUETOOTH_DEVICE_INFO));
        info.Address = address;
        return info;
    }

    // Returns 1 connected, 0 not connected, -1 unknown
    public static int IsConnected(ulong address)
    {
        BLUETOOTH_DEVICE_INFO info = NewInfo(address);
        uint err = BluetoothGetDeviceInfo(IntPtr.Zero, ref info);
        if (err != 0) return -1;
        return info.fConnected != 0 ? 1 : 0;
    }

    // Returns "OK" or an error message
    // Common services, tried when Windows does not list any for the device
    static readonly string[] KnownServices = new string[] {
        "0000110b-0000-1000-8000-00805f9b34fb",
        "0000111e-0000-1000-8000-00805f9b34fb",
        "00001108-0000-1000-8000-00805f9b34fb",
        "0000110e-0000-1000-8000-00805f9b34fb",
        "00001124-0000-1000-8000-00805f9b34fb"
    };

    // Sets the state of all services at the same time (each call can be slow on its own)
    static int SetAll(ulong address, List<Guid> services, uint flag)
    {
        int ok = 0;
        List<System.Threading.Thread> threads = new List<System.Threading.Thread>();

        foreach (Guid svc in services)
        {
            Guid g = svc;
            System.Threading.Thread t = new System.Threading.Thread(delegate()
            {
                BLUETOOTH_DEVICE_INFO info = NewInfo(address);
                if (BluetoothGetDeviceInfo(IntPtr.Zero, ref info) != 0) return;
                Guid gg = g;
                uint r = BluetoothSetServiceState(IntPtr.Zero, ref info, ref gg, flag);
                if (r == 0) System.Threading.Interlocked.Increment(ref ok);
            });
            t.IsBackground = true;
            t.Start();
            threads.Add(t);
        }

        foreach (System.Threading.Thread t in threads) t.Join(20000);
        return ok;
    }

    // Returns "OK" or an error message
    static string SetConnectionCore(ulong address, bool connect)
    {
        BLUETOOTH_DEVICE_INFO info = NewInfo(address);
        uint err = BluetoothGetDeviceInfo(IntPtr.Zero, ref info);
        if (err != 0) return "Could not read device info (Windows error " + err + ").";

        List<Guid> enabled = new List<Guid>();
        uint count = 32;
        Guid[] guids = new Guid[32];
        err = BluetoothEnumerateInstalledServices(IntPtr.Zero, ref info, ref count, guids);
        if (err == 0)
        {
            for (int i = 0; i < count && i < 32; i++) enabled.Add(guids[i]);
        }

        List<Guid> known = new List<Guid>();
        foreach (string k in KnownServices) known.Add(new Guid(k));

        int ok;

        if (!connect)
        {
            // Disconnect: switch off the services that are on (or the common ones if none are listed)
            List<Guid> targets = enabled.Count > 0 ? enabled : known;
            ok = SetAll(address, targets, 0);
        }
        else
        {
            // Connect: if some services are already on, cycle them; then switch everything on
            if (enabled.Count > 0)
            {
                SetAll(address, enabled, 0);
                System.Threading.Thread.Sleep(300);
            }

            List<Guid> targets = new List<Guid>(enabled);
            foreach (Guid g in known) if (!targets.Contains(g)) targets.Add(g);
            ok = SetAll(address, targets, 1);
        }

        if (ok == 0) return "Windows refused the request.";
        return "OK";
    }

    // Runs the connect or disconnect on a worker thread so it can never hang the console
    public static string SetConnection(ulong address, bool connect, int timeoutMs)
    {
        string result = "Timed out waiting for Windows. The device may be off, out of range, or connected to another device.";
        System.Threading.Thread t = new System.Threading.Thread(delegate() { result = SetConnectionCore(address, connect); });
        t.IsBackground = true;
        t.Start();
        if (!t.Join(timeoutMs))
            return "Timed out waiting for Windows. The device may be off, out of range, or connected to another device.";
        return result;
    }

    [StructLayout(LayoutKind.Sequential)]
    public struct BLUETOOTH_DEVICE_SEARCH_PARAMS
    {
        public uint dwSize;
        public int fReturnAuthenticated;
        public int fReturnRemembered;
        public int fReturnUnknown;
        public int fReturnConnected;
        public int fIssueInquiry;
        public byte cTimeoutMultiplier;
        public IntPtr hRadio;
    }

    [DllImport("bthprops.cpl", SetLastError = true)]
    static extern IntPtr BluetoothFindFirstDevice(ref BLUETOOTH_DEVICE_SEARCH_PARAMS pbtsp, ref BLUETOOTH_DEVICE_INFO pbtdi);

    [DllImport("bthprops.cpl", SetLastError = true)]
    static extern bool BluetoothFindNextDevice(IntPtr hFind, ref BLUETOOTH_DEVICE_INFO pbtdi);

    [DllImport("bthprops.cpl", SetLastError = true)]
    static extern bool BluetoothFindDeviceClose(IntPtr hFind);

    // Active inquiry for nearby Classic devices. Returns "address|name" strings.
    public static string[] Inquire(int seconds)
    {
        List<string> list = new List<string>();

        BLUETOOTH_DEVICE_SEARCH_PARAMS p = new BLUETOOTH_DEVICE_SEARCH_PARAMS();
        p.dwSize = (uint)Marshal.SizeOf(typeof(BLUETOOTH_DEVICE_SEARCH_PARAMS));
        p.fReturnAuthenticated = 0;
        p.fReturnRemembered = 0;
        p.fReturnUnknown = 1;
        p.fReturnConnected = 0;
        p.fIssueInquiry = 1;
        int mult = (int)Math.Round(seconds / 1.28);
        if (mult < 1) mult = 1;
        if (mult > 48) mult = 48;
        p.cTimeoutMultiplier = (byte)mult;
        p.hRadio = IntPtr.Zero;

        BLUETOOTH_DEVICE_INFO info = NewInfo(0);
        IntPtr h = BluetoothFindFirstDevice(ref p, ref info);
        if (h == IntPtr.Zero) return list.ToArray();

        do
        {
            list.Add(info.Address.ToString() + "|" + info.szName);
            info = NewInfo(0);
        } while (BluetoothFindNextDevice(h, ref info));

        BluetoothFindDeviceClose(h);
        return list.ToArray();
    }

    [DllImport("bthprops.cpl", SetLastError = true)]
    static extern uint BluetoothAuthenticateDeviceEx(IntPtr hwndParent, IntPtr hRadio, ref BLUETOOTH_DEVICE_INFO pbtdi, IntPtr pbtOobData, int authRequirement);

    [DllImport("bthprops.cpl", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern uint BluetoothAuthenticateDevice(IntPtr hwndParent, IntPtr hRadio, ref BLUETOOTH_DEVICE_INFO pbtdi, string pszPasskey, uint ulPasskeyLength);

    // Returns 1 paired, 0 not paired, -1 unknown
    public static int IsPaired(ulong address)
    {
        BLUETOOTH_DEVICE_INFO info = NewInfo(address);
        uint err = BluetoothGetDeviceInfo(IntPtr.Zero, ref info);
        if (err != 0) return -1;
        return info.fAuthenticated != 0 ? 1 : 0;
    }

    static string PairCore(ulong address, string pin)
    {
        BLUETOOTH_DEVICE_INFO info = NewInfo(address);
        uint err = BluetoothGetDeviceInfo(IntPtr.Zero, ref info);

        if (err != 0)
        {
            // Windows does not know this device yet. A short inquiry registers it.
            Inquire(8);
            info = NewInfo(address);
            err = BluetoothGetDeviceInfo(IntPtr.Zero, ref info);
            if (err != 0) info = NewInfo(address); // try anyway with just the address
        }

        if (pin == null)
            err = BluetoothAuthenticateDeviceEx(IntPtr.Zero, IntPtr.Zero, ref info, IntPtr.Zero, 2);
        else
            err = BluetoothAuthenticateDevice(IntPtr.Zero, IntPtr.Zero, ref info, pin, (uint)pin.Length);

        if (err == 0) return "OK";
        return "Windows error " + err;
    }

    // Win32 pairing on a worker thread with a timeout. Pass pin = null for "just works" pairing.
    public static string Pair(ulong address, string pin, int timeoutMs)
    {
        string result = "Timed out.";
        System.Threading.Thread t = new System.Threading.Thread(delegate() { result = PairCore(address, pin); });
        t.IsBackground = true;
        t.Start();
        if (!t.Join(timeoutMs)) return "Timed out.";
        return result;
    }
}
'@
}

# --------------------------------------------------------------------------
# Waits for a WinRT async operation (with timeout)
# --------------------------------------------------------------------------
function Wait-BtOp {
    param($Operation, [Type]$Type, [int]$Timeout = 25)

    $task = $script:BtAsTask.MakeGenericMethod($Type).Invoke($null, @($Operation))

    if (-not $task.Wait($Timeout * 1000)) {
        try { $Operation.Cancel() } catch {}
        throw "Operation timed out after $Timeout seconds."
    }

    $task.GetAwaiter().GetResult()
}

# --------------------------------------------------------------------------
# Small helpers
# --------------------------------------------------------------------------
function Get-BtType {
    param($Device)
    if ($Device.Id -like 'BluetoothLE#*') { 'LE' } else { 'Classic' }
}

function Get-BtAddress {
    param($Device)

    $raw = $Device.Properties['System.Devices.Aep.DeviceAddress']

    if (-not $raw -and $Device.Id -match '([0-9a-fA-F]{2}(:[0-9a-fA-F]{2}){5})$') {
        $raw = $Matches[1]
    }

    if (-not $raw) { return $null }

    $hex = ([string]$raw) -replace '[:\-]', ''
    try { return [Convert]::ToUInt64($hex, 16) } catch { return $null }
}

function Get-BtAddressText {
    param($Device)
    $raw = $Device.Properties['System.Devices.Aep.DeviceAddress']
    if ($raw) { return [string]$raw }
    if ($Device.Id -match '([0-9a-fA-F]{2}(:[0-9a-fA-F]{2}){5})$') { return $Matches[1] }
    return ''
}

function Get-BtConnected {
    param($Device)

    $type = Get-BtType $Device

    if ($type -eq 'Classic') {
        $addr = Get-BtAddress $Device
        if ($addr) {
            Initialize-BtNative3
            $r = [BtNative3]::IsConnected([uint64]$addr)
            if ($r -ge 0) { return [bool]$r }
        }
    }

    try {
        if ($type -eq 'LE') {
            $d = Wait-BtOp (
                [Windows.Devices.Bluetooth.BluetoothLEDevice]::FromIdAsync($Device.Id)
            ) ([Windows.Devices.Bluetooth.BluetoothLEDevice]) 6
        } else {
            $d = Wait-BtOp (
                [Windows.Devices.Bluetooth.BluetoothDevice]::FromIdAsync($Device.Id)
            ) ([Windows.Devices.Bluetooth.BluetoothDevice]) 6
        }

        if ($d) {
            $connected = ([string]$d.ConnectionStatus -eq 'Connected')
            $d.Dispose()
            return $connected
        }
    } catch {}

    return [bool]$Device.Properties['System.Devices.Aep.IsConnected']
}

function Show-BtTable {
    param($Devices, [switch]$Live)

    $rows = @(
        for ($i = 0; $i -lt $Devices.Count; $i++) {
            $connected = if ($Live) {
                Get-BtConnected $Devices[$i]
            } else {
                [bool]$Devices[$i].Properties['System.Devices.Aep.IsConnected']
            }

            [PSCustomObject]@{
                Number    = $i + 1
                Name      = $Devices[$i].Name
                Type      = Get-BtType $Devices[$i]
                Paired    = [bool]$Devices[$i].Pairing.IsPaired
                Connected = $connected
            }
        }
    )

    $cols = @('Number', 'Name', 'Type', 'Paired', 'Connected')
    $widths = @{}

    foreach ($c in $cols) {
        $max = $c.Length
        foreach ($r in $rows) {
            $len = ([string]$r.$c).Length
            if ($len -gt $max) { $max = $len }
        }
        $widths[$c] = $max
    }

    $header = ($cols | ForEach-Object { $_.PadRight($widths[$_]) }) -join '  '
    $line = ($cols | ForEach-Object { ('-' * $_.Length).PadRight($widths[$_]) }) -join '  '

    Write-Host ''
    Write-Host $header
    Write-Host $line

    foreach ($r in $rows) {
        $text = ($cols | ForEach-Object { ([string]$r.$_).PadRight($widths[$_]) }) -join '  '

        if ($r.Connected) {
            Write-Host $text -ForegroundColor Green
        } else {
            Write-Host $text
        }
    }

    Write-Host ''
}

# --------------------------------------------------------------------------
# Waits until Windows reports the wanted connection state (returns early)
# --------------------------------------------------------------------------
function Wait-BtState {
    param([uint64]$Address, [bool]$Target, [int]$Timeout = 20)

    Initialize-BtNative3
    $sw = [System.Diagnostics.Stopwatch]::StartNew()

    while ($sw.Elapsed.TotalSeconds -lt $Timeout) {
        $r = [BtNative3]::IsConnected($Address)
        if ($r -ge 0 -and ([bool]$r) -eq $Target) { return $true }
        Start-Sleep -Milliseconds 500
    }

    return $false
}

function Remove-BtDuplicates {
    param($Devices)

    $Devices |
        Where-Object { $_.Name } |
        Group-Object {
            $a = Get-BtAddressText $_
            if ($a) { "$($_.Name)|$a" } else { $_.Id }
        } |
        ForEach-Object { $_.Group | Select-Object -First 1 } |
        Sort-Object Name
}

# --------------------------------------------------------------------------
# Paired or cached devices (used by "bt list" and as a scan fallback)
# --------------------------------------------------------------------------
function Get-BtKnownDevices {
    param([bool]$Paired)

    $selectors = @(
        [Windows.Devices.Bluetooth.BluetoothDevice]::GetDeviceSelectorFromPairingState($Paired)
        [Windows.Devices.Bluetooth.BluetoothLEDevice]::GetDeviceSelectorFromPairingState($Paired)
    )

    $kind = [Windows.Devices.Enumeration.DeviceInformationKind]::AssociationEndpoint

    $devices = @(
        foreach ($selector in $selectors) {
            try {
                $found = Wait-BtOp (
                    [Windows.Devices.Enumeration.DeviceInformation]::FindAllAsync($selector, $script:BtProps, $kind)
                ) ([Windows.Devices.Enumeration.DeviceInformationCollection])

                foreach ($d in $found) { $d }
            } catch {
                Write-Warning $_.Exception.Message
            }
        }
    )

    @(Remove-BtDuplicates $devices)
}

# --------------------------------------------------------------------------
# Scan for unpaired devices (Classic and LE). No events needed.
# FindAllAsync runs a full discovery, which takes a while, so we poll it
# and show a progress bar.
# --------------------------------------------------------------------------
function Search-BtDevices {
    param([int]$Seconds = 45)

    $aqs = '(System.Devices.Aep.ProtocolId:="{e0cbf06c-cd8b-4647-bb8a-263b43f0f974}" OR ' +
           'System.Devices.Aep.ProtocolId:="{bb7bb05e-5972-42b5-94fc-76eaa7084d49}") AND ' +
           'System.Devices.Aep.IsPaired:=System.StructuredQueryType.Boolean#False'

    $kind = [Windows.Devices.Enumeration.DeviceInformationKind]::AssociationEndpoint
    $op = [Windows.Devices.Enumeration.DeviceInformation]::FindAllAsync($aqs, $script:BtProps, $kind)
    $task = $script:BtAsTask.MakeGenericMethod(
        [Windows.Devices.Enumeration.DeviceInformationCollection]
    ).Invoke($null, @($op))

    $start = Get-Date
    while (-not $task.IsCompleted) {
        $elapsed = [int]((Get-Date) - $start).TotalSeconds

        if ($elapsed -ge $Seconds) {
            try { $op.Cancel() } catch {}
            Write-Warning "Scan did not finish within $Seconds seconds."
            break
        }

        Write-Progress -Activity 'Scanning for Bluetooth devices' `
            -Status "$elapsed of up to $Seconds seconds" `
            -PercentComplete ([Math]::Min(100, [int](100 * $elapsed / $Seconds)))

        Start-Sleep -Milliseconds 300
    }

    Write-Progress -Activity 'Scanning for Bluetooth devices' -Completed

    $found = @()
    if ($task.IsCompleted -and -not $task.IsFaulted -and -not $task.IsCanceled) {
        $found = @($task.Result)
    }

    @(Remove-BtDuplicates $found)
}

# --------------------------------------------------------------------------
# Backup scan using the classic Win32 inquiry (Classic devices only)
# --------------------------------------------------------------------------
function Get-BtInquiryDevices {
    param([int]$Seconds = 12)

    Initialize-BtNative3
    $raw = [BtNative3]::Inquire($Seconds)
    $devices = @()

    foreach ($entry in $raw) {
        $addr = [uint64]($entry.Split('|')[0])
        try {
            $bt = Wait-BtOp (
                [Windows.Devices.Bluetooth.BluetoothDevice]::FromBluetoothAddressAsync($addr)
            ) ([Windows.Devices.Bluetooth.BluetoothDevice]) 15

            if ($bt) { $devices += $bt.DeviceInformation }
        } catch {}
    }

    @($devices | Sort-Object Id -Unique)
}

# --------------------------------------------------------------------------
# Picks a device by number or by name from a saved list
# --------------------------------------------------------------------------
function Resolve-BtDevice {
    param($Devices, [string]$Query)

    if (-not $Query) { $Query = Read-Host 'Enter device number or name' }

    if ($Query -match '^\d+$') {
        $number = [int]$Query
        if ($number -lt 1 -or $number -gt $Devices.Count) {
            Write-Host 'Invalid device number.'
            return $null
        }
        return $Devices[$number - 1]
    }

    $found = @($Devices | Where-Object { $_.Name -eq $Query })
    if ($found.Count -eq 0) {
        $found = @($Devices | Where-Object { $_.Name -like "*$Query*" })
    }

    if ($found.Count -eq 0) {
        Write-Host "No device matching '$Query' in the saved list."
        return $null
    }

    if ($found.Count -eq 1) { return $found[0] }

    for ($i = 0; $i -lt $found.Count; $i++) {
        Write-Host "$($i + 1): $($found[$i].Name) ($(Get-BtAddressText $found[$i]))"
    }

    $choice = Read-Host 'Several devices match. Select number'
    $n = 0
    if (-not [int]::TryParse($choice, [ref]$n) -or $n -lt 1 -or $n -gt $found.Count) {
        Write-Host 'Invalid selection.'
        return $null
    }

    return $found[$n - 1]
}

# ==========================================================================
# Main command
# ==========================================================================
function bt {
    param(
        [Parameter(Position = 0)]
        [ValidateSet('on','off','status','scan','list','pair','connect','disconnect','unpair','remove','info','help')]
        [string]$Action = 'help',

        [Parameter(Position = 1, ValueFromRemainingArguments = $true)]
        [string[]]$Name
    )

    $Query = (($Name -join ' ')).Trim()

    # Optional PIN: bt pair 1 pin 1234
    $Pin = $null
    if ($Query -match '^(.*?)\s+pin\s+(\S+)$') {
        $Query = $Matches[1].Trim()
        $Pin = $Matches[2]
    }

    if ($Action -eq 'help') {
        Write-Host @"
Bluetooth Manager

bt on                 Enable Bluetooth
bt off                Disable Bluetooth
bt status             Check adapter status
bt scan               Full scan, Classic and LE (waits up to 45 seconds)
bt scan 90            Full scan, waits up to 90 seconds (any number from 1 to 600)
bt scan fast          Quick Classic-only scan (about 12 seconds)
bt scan 20 fast       Quick Classic-only scan for 20 seconds (1 to 61)
bt list               List paired devices
bt pair 1             Pair a discovered device (number from bt scan)
bt pair "name"        Pair by name
bt pair 1 pin 1234  Pair a device that needs a PIN (use its PIN)
bt connect 1          Connect a paired device (number from bt list)
bt disconnect 1       Disconnect without unpairing
bt unpair 1           Remove device pairing
bt remove 1           Same as unpair
bt info 1             Show device information
bt help               Show commands

Numbers come from the most recent bt scan (for pair) or bt list (for the rest).
Names can be typed with or without quotes, and partial names work.
"@
        return
    }

    try {
        Initialize-BtRuntime

        $radios = Wait-BtOp (
            [Windows.Devices.Radios.Radio]::GetRadiosAsync()
        ) ([System.Collections.Generic.IReadOnlyList[Windows.Devices.Radios.Radio]])

        $radio = $radios | Where-Object Kind -eq Bluetooth | Select-Object -First 1

        if (-not $radio) {
            Write-Host 'Bluetooth adapter not found.'
            return
        }

        # ------------------------------------------------------------------
        # on, off, status
        # ------------------------------------------------------------------
        if ($Action -in @('on', 'off', 'status')) {

            if ($Action -ne 'status') {
                $access = Wait-BtOp (
                    [Windows.Devices.Radios.Radio]::RequestAccessAsync()
                ) ([Windows.Devices.Radios.RadioAccessStatus])

                if ($access -ne 'Allowed') {
                    Write-Host "Access denied: $access"
                    return
                }

                $state = if ($Action -eq 'on') {
                    [Windows.Devices.Radios.RadioState]::On
                } else {
                    [Windows.Devices.Radios.RadioState]::Off
                }

                $result = Wait-BtOp ($radio.SetStateAsync($state)) ([Windows.Devices.Radios.RadioAccessStatus])
                Write-Host "Result: $result"

                if ($Action -eq 'off' -and $result -eq 'Allowed') {
                    $global:BTScanResults = @()
                    $global:BTPairedResults = @()
                    $global:BTLastList = $null
                }
            }

            $radio | Select-Object Name, State
            return
        }

        # Everything below needs Bluetooth switched on
        if ($radio.State -ne 'On') {
            Write-Host 'Bluetooth is off. Run bt on first.'
            return
        }

        # ------------------------------------------------------------------
        # scan
        # ------------------------------------------------------------------
        if ($Action -eq 'scan') {
            # Options: any number = seconds, the word fast = quick Classic-only scan
            $seconds = 45
            $fast = $false

            foreach ($token in $Name) {
                if ($token -match '^\d+$') { $seconds = [Math]::Max(1, [Math]::Min(600, [int]$token)) }
                elseif ($token -in @('fast', 'classic')) { $fast = $true }
            }

            Write-Host 'Put your device in pairing mode now.'

            $devices = @()

            if ($fast) {
                if ($seconds -eq 45) { $seconds = 12 }
                $seconds = [Math]::Min(61, $seconds)
                Write-Host "Quick scan for Classic devices, about $seconds seconds. LE devices are not included in this mode."
                try {
                    $devices = @(Get-BtInquiryDevices -Seconds $seconds)
                } catch {
                    Write-Warning "Quick scan failed: $($_.Exception.Message)"
                }
            } else {
                Write-Host "Full scan (Classic and LE). Waiting up to $seconds seconds."
                if ($seconds -lt 20) {
                    Write-Host 'Tip: Windows often needs 20 to 40 seconds to finish a full scan. For short scans use: bt scan 10 fast'
                }

                try {
                    $devices = @(Search-BtDevices -Seconds $seconds)
                } catch {
                    Write-Warning "Main scan failed: $($_.Exception.Message)"
                }

                if ($devices.Count -eq 0) {
                    Write-Host 'Nothing found yet. Trying the backup scan for Classic devices (about 12 seconds)...'
                    try {
                        $devices = @(Get-BtInquiryDevices -Seconds 12)
                    } catch {
                        Write-Warning "Backup scan failed: $($_.Exception.Message)"
                    }
                }
            }

            $global:BTScanResults = @($devices)
            $global:BTLastList = 'scan'

            if ($devices.Count -eq 0) {
                Write-Host 'No new devices found. Make sure the device is in pairing mode, close to the PC, and not connected to another device. Then run bt scan again.'
                return
            }

            Show-BtTable $devices
            Write-Host 'Pair one with: bt pair <number>'
            return
        }

        # ------------------------------------------------------------------
        # list
        # ------------------------------------------------------------------
        if ($Action -eq 'list') {
            Write-Host 'Retrieving paired devices...'
            $devices = @(Get-BtKnownDevices -Paired $true)

            $global:BTPairedResults = @($devices)
            $global:BTLastList = 'list'

            if ($devices.Count -eq 0) {
                Write-Host 'No paired devices returned by Windows.'
                return
            }

            Show-BtTable $devices -Live
            return
        }

        # ------------------------------------------------------------------
        # Pick the list that matches the command
        # ------------------------------------------------------------------
        if ($Action -eq 'pair') {
            $devices = @($global:BTScanResults | Where-Object { $_ })
            $requiredCommand = 'bt scan'
        }
        elseif ($Action -eq 'info' -and $global:BTLastList -eq 'scan') {
            $devices = @($global:BTScanResults | Where-Object { $_ })
            $requiredCommand = 'bt scan'
        }
        else {
            $devices = @($global:BTPairedResults | Where-Object { $_ })
            $requiredCommand = 'bt list'

            # Names work without running bt list first
            if ($devices.Count -eq 0 -and $Query -and $Query -notmatch '^\d+$') {
                $devices = @(Get-BtKnownDevices -Paired $true)
                $global:BTPairedResults = @($devices)
            }
        }

        if ($devices.Count -eq 0) {
            Write-Host "Run $requiredCommand first."
            return
        }

        $device = Resolve-BtDevice -Devices $devices -Query $Query
        if (-not $device) { return }

        # ------------------------------------------------------------------
        # pair
        # ------------------------------------------------------------------
        if ($Action -eq 'pair') {

            if ($device.Pairing.IsPaired) {
                Write-Host 'Device is already paired.'
                return
            }

            if (-not $device.Pairing.CanPair) {
                Write-Host 'Device is not currently available for pairing.'
                Write-Host 'Turn on pairing mode on the device and run bt scan again.'
                return
            }

            Write-Host "Pairing with $($device.Name)..."
            $status = $null
            $isClassic = ((Get-BtType $device) -eq 'Classic')
            $addr = Get-BtAddress $device

            # If you typed a PIN (bt pair 1 pin 1234), try it first
            if ($Pin -and $isClassic -and $addr) {
                Initialize-BtNative3
                Write-Host "Pairing with PIN $Pin..."
                $alt = [BtNative3]::Pair([uint64]$addr, $Pin, 30000)
                Write-Host "PIN result: $alt"

                if ([BtNative3]::IsPaired([uint64]$addr) -eq 1) { $status = 'Paired' }
            }

            # Standard Windows pairing (approve the popup, and type the PIN there if it asks)
            if ($status -notin @('Paired', 'AlreadyPaired')) {
                Write-Host 'If a Windows popup appears, approve it.'
                try {
                    $result = Wait-BtOp (
                        $device.Pairing.PairAsync()
                    ) ([Windows.Devices.Enumeration.DevicePairingResult]) 60
                    $status = [string]$result.Status
                } catch {
                    $status = 'Failed'
                }
                Write-Host "Pairing result: $status"
            }

            # Older Win32 pairing for Classic devices
            if ($status -notin @('Paired', 'AlreadyPaired') -and $isClassic -and $addr) {
                Initialize-BtNative3

                Write-Host 'Trying the alternate pairing method...'
                $alt = [BtNative3]::Pair([uint64]$addr, $null, 30000)
                Write-Host "Alternate method result: $alt"

                if ([BtNative3]::IsPaired([uint64]$addr) -ne 1 -and -not $Pin) {
                    Write-Host 'Trying PIN 0000...'
                    $alt = [BtNative3]::Pair([uint64]$addr, '0000', 20000)
                    Write-Host "PIN result: $alt"
                }

                if ([BtNative3]::IsPaired([uint64]$addr) -eq 1) { $status = 'Paired' }
            }

            # Still not paired: the device may need its own PIN or password
            if ($status -notin @('Paired', 'AlreadyPaired') -and $isClassic -and $addr) {
                Write-Host 'This device may need a PIN or password (check its manual or label).'
                $typed = Read-Host 'Type the PIN and press Enter, or just press Enter to skip'

                if ($typed) {
                    Initialize-BtNative3
                    $alt = [BtNative3]::Pair([uint64]$addr, $typed.Trim(), 30000)
                    Write-Host "PIN result: $alt"

                    if ([BtNative3]::IsPaired([uint64]$addr) -eq 1) { $status = 'Paired' }
                }
            }

            switch ([string]$status) {
                { $_ -in @('Paired', 'AlreadyPaired') } {
                    $global:BTScanResults = @()
                    $global:BTPairedResults = @()
                    $global:BTLastList = $null
                    Write-Host "Paired with $($device.Name)."

                    if ((Get-BtType $device) -eq 'Classic') {
                        $pAddr = Get-BtAddress $device
                        if ($pAddr) {
                            Initialize-BtNative3
                            Write-Host 'Connecting...'
                            $cMsg = [BtNative3]::SetConnection([uint64]$pAddr, $true, 30000)
                            if (Wait-BtState -Address ([uint64]$pAddr) -Target $true -Timeout 20) {
                                Write-Host 'Connected.' -ForegroundColor Green
                            } else {
                                Write-Host 'Paired but not connected yet. Run bt list, then bt connect <number>.'
                            }
                        }
                    } else {
                        Write-Host 'Run bt list to see it.'
                    }
                }
                'ConnectionRejected'    { Write-Host 'The device rejected the pairing. Put it back in pairing mode and retry.' }
                'AuthenticationFailure' { Write-Host 'Authentication failed. The device may need a PIN. Pair it once from Windows Settings.' }
                'PairingCanceled'       { Write-Host 'Pairing was canceled.' }
                'RequiredHandlerNotRegistered' { Write-Host 'This device needs a PIN or confirmation step. Pair it once from Windows Settings.' }
                'Failed'                { Write-Host 'Pairing failed. Re-run bt scan, keep the device in pairing mode, and try again.' }
            }
            return
        }

        # ------------------------------------------------------------------
        # connect, disconnect
        # ------------------------------------------------------------------
        if ($Action -in @('connect', 'disconnect')) {

            if (-not $device.Pairing.IsPaired) {
                Write-Host 'Device is not paired. Pair it first with bt pair.'
                return
            }

            if ((Get-BtType $device) -eq 'LE') {
                Write-Host 'This is a Bluetooth LE device. Windows connects LE devices automatically when an app needs them,'
                Write-Host 'so there is no manual connect or disconnect for it.'
                return
            }

            $addr = Get-BtAddress $device
            if (-not $addr) {
                Write-Host 'Could not read the device address.'
                return
            }

            Initialize-BtNative3

            if ($Action -eq 'connect') {
                Write-Host "Connecting to $($device.Name)... Make sure it is powered on and in range."
            } else {
                Write-Host "Disconnecting $($device.Name)..."
            }

            $watch = [System.Diagnostics.Stopwatch]::StartNew()
            $msg = [BtNative3]::SetConnection([uint64]$addr, ($Action -eq 'connect'), 30000)

            if ($msg -ne 'OK') {
                Write-Host $msg
                return
            }

            if ($Action -eq 'connect') {
                Write-Host 'Request sent. Waiting for Windows to confirm...'
                if (Wait-BtState -Address ([uint64]$addr) -Target $true -Timeout 25) {
                    Write-Host "Connected to $($device.Name) ($([int]$watch.Elapsed.TotalSeconds) seconds)." -ForegroundColor Green
                } else {
                    Write-Host 'Request sent but Windows has not reported a connection yet. Check the device is on, nearby, and not connected to another phone or PC. Run bt list in a few seconds to see the latest state.'
                }
            } else {
                Write-Host 'Request sent. Waiting for Windows to confirm...'
                if (Wait-BtState -Address ([uint64]$addr) -Target $false -Timeout 20) {
                    Write-Host "Disconnected $($device.Name) ($([int]$watch.Elapsed.TotalSeconds) seconds). It is still paired."
                } else {
                    Write-Host 'Request sent but Windows still reports connected. Run bt list in a few seconds, or switch the device off.'
                }
            }
            return
        }

        # ------------------------------------------------------------------
        # unpair, remove
        # ------------------------------------------------------------------
        if ($Action -in @('unpair', 'remove')) {

            if (-not $device.Pairing.IsPaired) {
                Write-Host 'Device is not paired.'
                return
            }

            $confirm = Read-Host "Unpair $($device.Name)? (y/n)"
            if ($confirm -ne 'y') {
                Write-Host 'Cancelled.'
                return
            }

            $result = Wait-BtOp (
                $device.Pairing.UnpairAsync()
            ) ([Windows.Devices.Enumeration.DeviceUnpairingResult])

            Write-Host "Removal result: $($result.Status)"

            if ($result.Status -in @('Unpaired', 'AlreadyUnpaired')) {
                $global:BTScanResults = @()
                $global:BTPairedResults = @()
                $global:BTLastList = $null
            }
            return
        }

        # ------------------------------------------------------------------
        # info
        # ------------------------------------------------------------------
        if ($Action -eq 'info') {

            $type = Get-BtType $device
            $details = [ordered]@{
                Name      = $device.Name
                Type      = $type
                Address   = Get-BtAddressText $device
                Paired    = [bool]$device.Pairing.IsPaired
                CanPair   = [bool]$device.Pairing.CanPair
                Connected = Get-BtConnected $device
            }

            $signal = $device.Properties['System.Devices.Aep.SignalStrength']
            if ($null -ne $signal) { $details['SignalStrength'] = "$signal dBm" }

            try {
                if ($type -eq 'Classic') {
                    $bt = Wait-BtOp (
                        [Windows.Devices.Bluetooth.BluetoothDevice]::FromIdAsync($device.Id)
                    ) ([Windows.Devices.Bluetooth.BluetoothDevice])

                    if ($bt) {
                        $details['DeviceClass'] = "$($bt.ClassOfDevice.MajorClass) / $($bt.ClassOfDevice.MinorClass)"
                        $details['ConnectionStatus'] = [string]$bt.ConnectionStatus
                        $bt.Dispose()
                    }
                } else {
                    $le = Wait-BtOp (
                        [Windows.Devices.Bluetooth.BluetoothLEDevice]::FromIdAsync($device.Id)
                    ) ([Windows.Devices.Bluetooth.BluetoothLEDevice])

                    if ($le) {
                        $details['ConnectionStatus'] = [string]$le.ConnectionStatus
                        $le.Dispose()
                    }
                }
            } catch {
                # Extra details are optional
            }

            $details['Id'] = $device.Id

            $pad = ($details.Keys | Measure-Object -Property Length -Maximum).Maximum
            Write-Host ''
            foreach ($key in $details.Keys) {
                $value = $details[$key]
                $text = '{0} : {1}' -f $key.PadRight($pad), $value

                $isGreen = (($key -eq 'Connected') -and ($value -eq $true)) -or
                           (($key -eq 'ConnectionStatus') -and ($value -eq 'Connected'))

                if ($isGreen) { Write-Host $text -ForegroundColor Green }
                else { Write-Host $text }
            }
            Write-Host ''
            return
        }

    } catch {
        Write-Host "Bluetooth error: $($_.Exception.Message)" -ForegroundColor Red
    }
}