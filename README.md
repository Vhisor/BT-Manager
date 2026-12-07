# bt: a Bluetooth manager for Windows PowerShell

`bt` is a single PowerShell function that lets you manage Bluetooth from the terminal. Turn the adapter on and off, scan for devices, pair, connect, disconnect and unpair, all with short commands like `bt scan` and `bt connect 2`.

Connected devices are highlighted in green so you can see the state at a glance.

```
PS> bt list

Number  Name         Type     Paired  Connected
------  ----         ----     ------  ---------
1       Headphones   Classic  True    False
2       Speaker      Classic  True    True
3       Mouse        LE       True    False
```

> Unofficial tool, provided as is. It can disconnect and unpair your devices, so use it with care.

## Features

- Turn Bluetooth on or off and check adapter status
- Scan for nearby devices (full scan or a quick Classic-only scan, with a duration you control)
- Pair devices, including ones that need a PIN
- Connect and disconnect paired Classic devices without unpairing them
- Unpair (remove) devices
- Show device details with `bt info`
- Pick devices by number or by name, including partial names
- Green highlighting for connected devices

## Requirements

- Windows 10 (version 2004 or newer) or Windows 11
- **Windows PowerShell 5.1** (the blue "Windows PowerShell" that ships with Windows)
- A Bluetooth adapter with working drivers

**PowerShell 7 is not supported.** The Windows Bluetooth APIs this tool uses only load in Windows PowerShell 5.1. If you use Windows Terminal, open a "Windows PowerShell" tab, not "PowerShell".

## Setup

### 1. Allow scripts to run

Windows blocks scripts by default, and PowerShell loads your profile (a script) every time it starts. Allow locally created scripts for your user account:

1. Open Windows PowerShell.
2. Run:
   ```powershell
   Set-ExecutionPolicy -ExecutionPolicy RemoteSigned -Scope CurrentUser
   ```
3. Type `Y` and press Enter if it asks you to confirm.

No administrator rights are needed. `RemoteSigned` allows scripts you wrote or pasted yourself and blocks unsigned scripts downloaded from the internet.

If you get a "running scripts is disabled" error, run `Get-ExecutionPolicy -List` and check the `CurrentUser` row. If `MachinePolicy` or `UserPolicy` has a value other than `Undefined`, a Group Policy is overriding your setting and you will need to ask whoever manages the PC.

### 2. Install the command

Choose one of the two options.

**Option A: put it in your PowerShell profile (simplest)**

1. In Windows PowerShell, run:
   ```powershell
   if (!(Test-Path $PROFILE)) { New-Item -Type File -Force $PROFILE }
   notepad $PROFILE
   ```
2. Paste the entire contents of `bt.ps1` into the file and save it.
3. Close PowerShell and open a new Windows PowerShell window.
4. Run `bt help` to confirm it works.

**Option B: keep `bt.ps1` as its own file and load it from your profile**

1. Save `bt.ps1` somewhere permanent, for example `C:\Users\<you>\Documents\Scripts\bt.ps1`.
2. Run `notepad $PROFILE` and add this line (adjust the path):
   ```powershell
   . "$HOME\Documents\Scripts\bt.ps1"
   ```
3. Save, then close PowerShell and open a new window.

If you downloaded `bt.ps1` instead of copying its text, Windows may mark it as blocked. Clear that with:

```powershell
Unblock-File "$HOME\Documents\Scripts\bt.ps1"
```

### 3. Open a fresh window after every update

When you change the code, close PowerShell and open a new window. Re-loading the profile in the same window with `. $PROFILE` can keep an old compiled helper in memory, which causes errors such as "Cannot find an overload for SetConnection".

## Commands

| Command              | What it does                                                 |
| -------------------- | ------------------------------------------------------------ |
| `bt on`              | Turn Bluetooth on                                            |
| `bt off`             | Turn Bluetooth off                                           |
| `bt status`          | Show adapter status                                          |
| `bt scan`            | Full scan of Classic and LE devices (waits up to 45 seconds) |
| `bt scan 90`         | Full scan, waits up to 90 seconds (any number from 1 to 600) |
| `bt scan fast`       | Quick Classic-only scan (about 12 seconds)                   |
| `bt scan 20 fast`    | Quick Classic-only scan for 20 seconds (1 to 61)             |
| `bt list`            | List paired devices                                          |
| `bt pair 1`          | Pair a device from the last scan                             |
| `bt pair "name"`     | Pair by name                                                 |
| `bt pair 1 pin 1234` | Pair a device that needs a PIN                               |
| `bt connect 1`       | Connect a paired device from the last list                   |
| `bt disconnect 1`    | Disconnect without unpairing                                 |
| `bt unpair 1`        | Remove the pairing                                           |
| `bt remove 1`        | Same as `bt unpair`                                          |
| `bt info 1`          | Show details for a device (including its address)            |
| `bt help`            | Show the command list                                        |

Numbers refer to the most recent `bt scan` (for `pair`) or `bt list` (for everything else). Names can be typed with or without quotes, and partial names work, so `bt connect head` can find "Headphones".

## Typical workflow

```
bt on
bt scan fast          # put the device in pairing mode first
bt pair 1             # approve the Windows popup if one appears
bt list
bt disconnect 1
bt connect 1
```

## How it works

- Adapter control, device lists, pairing and device details use the Windows Runtime Bluetooth APIs.
- A full scan runs a Windows device discovery and shows a progress bar. A quick scan uses the classic Win32 inquiry, which lets you choose the exact duration.
- Connect and disconnect for Classic devices switch the device's Bluetooth services on and off through `bthprops.cpl`. Windows exposes no public "connect" call, so this is the common workaround.
- Connection state is checked live and the command returns as soon as Windows reports the new state.

## Limitations

- **Bluetooth LE devices** (some mice, bands and sensors) can be listed, paired and inspected, but they cannot be connected or disconnected manually. Windows connects them automatically when needed.
- **Quick scan** finds Classic devices only. Use the full scan for LE devices.
- **Phones** usually refuse connections started from a PC. Connect from the phone's Bluetooth settings instead.
- **Pairing popups:** Windows may show its own confirmation or PIN dialog during pairing. A script cannot click it for you, so approve it yourself.
- **PIN and passkey on LE devices** cannot be entered from the script.
- After `bt disconnect`, a device stays disconnected until you run `bt connect`, because its services are switched off.
- Results can vary between scans, because Windows does not always report every nearby device each time.

## Troubleshooting

| Problem                                                            | What to try                                                                                                                              |
| ------------------------------------------------------------------ | ---------------------------------------------------------------------------------------------------------------------------------------- |
| "Running scripts is disabled on this system" when PowerShell opens | Follow step 1 of Setup                                                                                                                   |
| `bt` is not recognized                                             | Open a new Windows PowerShell window and check your profile contains the code or the dot-source line                                     |
| "Bluetooth is off. Run bt on first."                               | Run `bt on`                                                                                                                              |
| "Run bt list first."                                               | Run `bt list`, then use the number it shows                                                                                              |
| Scan finds nothing                                                 | Put the device in pairing mode, move it closer, make sure it is not connected to another device, then try `bt scan fast` or `bt scan 90` |
| Pairing says "Failed" then "Alternate method result: OK"           | This is normal for some devices. The fallback method succeeded                                                                           |
| Pairing keeps failing                                              | The device may need a PIN. Try `bt pair 1 pin 0000` or the PIN from its manual                                                           |
| Connect times out                                                  | Check the device is on, in range and not connected to another phone or PC                                                                |
| "Cannot find an overload for SetConnection"                        | Close PowerShell and open a new window                                                                                                   |
| Windows still shows the old state for a moment                     | Wait a few seconds and run `bt list` again                                                                                               |

## Privacy

`bt` runs entirely on your PC. It makes no network requests and stores nothing. If you share terminal output, remember that it can include your device names and Bluetooth addresses.

## Contributing

Issues and pull requests are welcome. When reporting a problem, please include your Windows version, your PowerShell version (`$PSVersionTable.PSVersion`) and the command output, with personal device names removed.

## License

Add a license file before publishing. The MIT License is a common choice for small tools like this.
