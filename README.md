# PCVR_ADB_Kiosk
Automation & Diagnostics Toolkit for Institutional PCVR Deployments

Automation and diagnostic tools for large-scale PCVR deployments using Meta Quest and Pico headsets, field-tested in the VR lab of the Department of Biomedical Sciences at Colorado State University, supporting ceiling-mounted PCVR stations and multi-headset XR teaching environments.

Author: Chad Eitel
Institution: Colorado State University, Department of Biomedical Sciences, VR Lab
License: GNU General Public License v3.0 (GPL-3.0)

---

# Contents

## Meta Quest kiosk
- `PCVR_Kiosk_Meta.ps1` — current Meta kiosk engine (v3.3.0, three-state engine with debounce, clean-slate wake, streaming recovery reboot). Replaces the retired Oculus .bat script.

## Pico kiosk
- `PCVR-Kiosk-Pico.ps1` — current Pico kiosk engine (v1.0.6), validated on template station pod02-02 Dec 22, 2026. Replaces the retired Pico .bat chain.
- `PCVR-Kiosk-Pico.xml` — Task Scheduler import for the Pico engine at VR user logon.
- `PCVR-SteamVR.xml` — SteamVR keep-alive task at VR user logon, relaunches every 5 minutes if closed.
- `PCVR_Pico_Streaming.xml` — Task Scheduler import for Pico Business Streaming at VR user logon (elevated).

## Headset reboot (Pico and Meta)
- `PCVR-HMD-Reboot.xml` — universal Task Scheduler import. Reboots the single authorized ADB headset once at VR user logon, no repetition. No-op if zero or multiple authorized devices. Works for Pico and Meta. Enabled by default on import; set the principal/trigger to your site VR user. Validated on Quest 3 (Dec 30, 2026).

## Automatic Oculus driver updates
- `Update-OculusDriver.ps1` + `Update-OculusDriver.xml` — detects staged Meta driver version at VR user logon, runs oculus-driver.exe when out of sync, reboots the PC when the reboot modal appears. Note: this reboots the PC, not the headset.

## XR Telemetry & Diagnostics
- `QuestRemoteScan.ps1` + `QuestRemoteScan.xml` — remote telemetry collector using PowerShell Remoting + ADB. Fully supports Meta Quest 3, Quest Pro, Quest 2. Some fields may populate on other Android XR devices.
  Outputs: timestamped CSV, verbose.log, diff.log.

---

# Setup

## 1. Install ADB
Download Android SDK Platform-Tools: https://developer.android.com/tools/releases/platform-tools
Lab path: `C:\Users\Public\Documents\Perspectus\platform-tools\adb.exe`

## 2. Copy files
Copy scripts to a shared tools directory, e.g. `C:\Users\Public\Documents\Perspectus\`. Nothing kiosk-critical should live only in the VR user profile, especially where profiles refresh at logon; the ADB keypair included.

## 3. Import Task Scheduler XML
Open Task Scheduler, Import Task, choose the XML, update user account, triggers, and action paths for your site.

**Encoding warning:** Task Scheduler XML must be UTF-16 LE with CRLF. UTF-8 XML fails import with "unable to switch the encoding". Do not download XML through chat/email attachment pipelines that transcode text; clone this repo or transfer zipped.

## 4. Headless deployments
In large scale headless deployments, set the VR user to auto-login on Windows; sign-in is then not needed. Validate with a full reboot and touch nothing.

## 5. Large deployments
Set up one pilot PC first and validate the full chain. Then batch the deterministic steps across stations, checking only at gates where stations can diverge. Two stations failing the same gate means a template problem: stop and fix the template.

---

# Meta authorization notes
Each Meta headset must be authorized with its dedicated PC.
1. Enable Developer Mode in the Meta mobile app
2. Reboot the headset
3. On the PC: `adb devices`
4. If "unauthorized": `adb kill-server`, then `adb start-server`
5. Put on the headset, choose "Always allow from this computer"
6. Reboot the headset again

---

# Pico notes
- Business Streaming version is pinned per pod; PC and headset versions must match.
- NVIDIA driver version matters: newer drivers broke NVENC encoding for Business Streaming on RTX 5080 in lab testing; the validated pin is 572.83. Block driver auto-update on kiosk stations.
- SteamVR runs as the VR user; Business Streaming runs elevated under its own task.
- Reboot headsets deliberately for updates/maintenance, or at logon via `PCVR-HMD-Reboot.xml`.

---

# License
GPL-3.0. See LICENSE or https://www.gnu.org/licenses/gpl-3.0.html
