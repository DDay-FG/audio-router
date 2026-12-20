# Security Policy

## Local audio handling

Audio Router processes audio strictly on-device through macOS Core Audio Process Taps (`AudioHardwareCreateProcessTap`) and private aggregate devices. Audio samples are copied directly from tap input buffers to the selected output device inside a lock-free C11 IOProc callback. Audio Router never records audio to disk, opens network sockets, or transmits telemetry.

The app requests macOS Screen and System Audio Recording permission solely because macOS gates Core Audio Process Taps behind that entitlement.

## Reporting a vulnerability

Report security issues through GitHub Security Advisories on this repository. Include reproduction steps and your macOS version.
