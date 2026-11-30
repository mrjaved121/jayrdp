# JayRDP

Use your other Windows laptop from anywhere, like it's right in front of you.

JayRDP is a small Windows app that sets up **Windows' built-in Remote Desktop** over a **private Tailscale network**. No router settings, no open ports, no paid remote-desktop software.

- **Fast and sharp:** uses Microsoft's own Remote Desktop (mstsc)
- **Private:** traffic goes through Tailscale's encrypted network, never an open port on the internet
- **Always reachable:** survives restarts, power cuts and Windows updates
- **One file, nothing to install:** a single PowerShell script with a friendly window

## Quick start

1. Download this repo (**Code → Download ZIP**) and unzip it on **both** laptops.
2. Double-click **`Start-JayRDP.bat`** and click **Yes** on the admin prompt.
3. Pick the laptop you're on:

| On the laptop you want to reach | On the laptop you're using |
|---|---|
| Choose **"This is my OTHER laptop"** | Choose **"I'm using THIS laptop"** |
| Press **Set up everything** | Press the blue button to sign in |
| Sign in to Tailscale in the browser | Sign in with the **same** Tailscale account |
| Click **Disable key expiry** (once) | Pick the laptop → **Connect** |

> Both laptops **must** be signed in to the **same Tailscale account**, or they can't see each other.
> Check with `tailscale status` on each laptop: both laptops should be listed.

## Features

**On the laptop you want to reach**
- Turns on Windows Remote Desktop (with Network Level Authentication) and its firewall rule
- Allows password sign-in (Remote Desktop can't use the Windows PIN)
- Never sleeps when plugged in; closing the lid does nothing
- Keeps your apps running when you disconnect (sessions never time out)
- Installs Tailscale in unattended mode (stays connected when nobody is signed in)
- Watchdog task every 5 minutes that repairs Tailscale, Remote Desktop and sleep settings
- No Windows Update restarts during the hours you choose
- Locks the account for 15 minutes after 10 wrong passwords
- Optional automatic sign-in after a restart (uses Microsoft's Sysinternals Autologon, password stored encrypted), with an option to lock the screen right after
- Apps that open by themselves after a restart
- Optional email alert if the laptop goes offline (free, via healthchecks.io)
- Shows whether backup tools (RustDesk, Chrome Remote Desktop, AnyDesk) are installed
- Sign-in history ("Who connected?")
- **Turn everything off** button

**On the laptop you're using**
- Lists your laptops with Online/Offline status and Direct (fast) / Relayed (slower) connection
- Remembers username and options per laptop; can save the password in Windows Credential Manager
- Options: full screen, all monitors, sound, copy-paste between laptops, share drives
- One-click **desktop shortcut**
- Connects by address, so Windows doesn't show the "Opening Remote Desktop file" warning each time

## Requirements

- Windows 10 or 11 on both laptops
- The laptop you want to reach must be **Windows Pro / Enterprise / Education**.
  Windows **Home** can't accept Remote Desktop connections. JayRDP still sets up everything else there,
  so you can use RustDesk with **Enable direct IP access** and the Tailscale IP instead.
- A free Tailscale account (Google, Microsoft, GitHub or Apple sign-in)

## Good to know

- **Close the Remote Desktop window to disconnect.** Your apps keep running.
  Don't use *Start → Sign out* unless you want to close everything.
- While you're connected, the other laptop shows its lock screen. That's normal.
- Nothing can reach a laptop that is shut down. Keep the charger in, and turn on
  **Restore on AC power loss** in the BIOS if the machine has it.
- Tailscale's free Personal plan is for personal, non-commercial use.
- Settings: `%APPDATA%\JayRDP` · Watchdog and its log: `C:\ProgramData\JayRDP`

## Make it a single .exe (optional)

```powershell
Install-Module ps2exe -Scope CurrentUser
Invoke-ps2exe .\JayRDP.ps1 .\JayRDP.exe -noConsole -requireAdmin -title "JayRDP"
```

Some antivirus tools flag ps2exe-built files; the `.bat` launcher avoids that.
