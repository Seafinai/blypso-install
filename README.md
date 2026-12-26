# Blypso install files

Infrastructure monitoring that ignores the blips. This repository holds only the install
scripts and setup files. The downloads are under
[Releases](https://github.com/Seafinai/blypso-install/releases).

## Server

Windows 10, 11 or Server 2019 and newer, in PowerShell opened as administrator:

```
irm https://raw.githubusercontent.com/Seafinai/blypso-install/main/install.ps1 | iex
```

Linux (x86-64):

```
curl -fsSL --proto '=https' https://raw.githubusercontent.com/Seafinai/blypso-install/main/install.sh | sudo sh
```

The same line updates an existing server. Your data stays.

## Agent

The setup installs an agent on the server itself. For other machines, use **Install agent**
in Blypso, which makes the line with your server's address and a token.

## Checksums

Each script checks its download against a SHA-256 written in it. `SHA256SUMS` in a release
lists every file.

## License

Blypso is free and open source under the [Apache License 2.0](LICENSE). You may use, change and share it, also commercially.

It comes "as is", without warranty. A monitoring tool can miss a problem or report it late, so don't make it your only safeguard where a miss could cause serious harm.

The names Blypso and Seafin and their logos are not covered by the license. Parts made by others keep their own licenses.
