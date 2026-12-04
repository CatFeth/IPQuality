# IPQuality

[![Bash](https://img.shields.io/badge/Bash-4.0%2B-4EAA25?logo=gnubash&logoColor=white)](#requirements)
[![Dual-Stack](https://img.shields.io/badge/Network-IPv4%20%2B%20IPv6-00ADD8)](#features)
[![Output](https://img.shields.io/badge/Output-ANSI%20%7C%20JSON-F5A623)](#cli-options)

Fast, parallel **Dual-Stack (IPv4 + IPv6)** IP quality, risk reputation, streaming/AI accessibility, CDN routing, SMTP Port 25, and DNSBL diagnostics script.

---

## Quick Run

### Dual-Stack (IPv4 + IPv6):
```bash
bash <(curl -Ls https://ipquality.catfeth.link)
```

### Privacy / Masked Mode (masks IP & PTR for sharing):
```bash
bash <(curl -Ls https://ipquality.catfeth.link) -m
```

### IPv4 Only:
```bash
bash <(curl -Ls https://ipquality.catfeth.link) -4
```

### IPv6 Only:
```bash
bash <(curl -Ls https://ipquality.catfeth.link) -6
```

### Custom IP (IPv4 or IPv6):
```bash
bash <(curl -Ls https://ipquality.catfeth.link) -i 1.1.1.1
```

### Fast Mode / JSON Output:
```bash
bash <(curl -Ls https://ipquality.catfeth.link) -f
bash <(curl -Ls https://ipquality.catfeth.link) -f -j | jq .
```

---

## CLI Options

| Flag | Description |
| :--- | :--- |
| `-4`, `--ipv4` | Check IPv4 only |
| `-6`, `--ipv6` | Check IPv6 only |
| `-i`, `--ip <IP>` | Check a specific IPv4 or IPv6 address (skips local checks) |
| `-m`, `--mask` | Mask IP (`x.x.*.*` / `xxxx:xxxx::*`) and hide PTR domain |
| `-f`, `--fast` | Fast mode: skip Streaming/AI/CDN and Port 25/MX checks |
| `--no-stream` | Skip Streaming, AI & CDN checks |
| `--no-mail` | Skip Port 25 & MX reachability checks |
| `-j`, `--json` | Output structured JSON report |
| `--no-color` | Disable ANSI colors (also respects `NO_COLOR=1`) |
| `-h`, `--help` | Show help message |

---

## Features

- **Summary Header Card:** Consensus IP type, average risk score, and DNSBL status at a glance.
- **I. Basic Information:** ASN, organization, city/country, registered country (RIPE / MaxMind), timezone, coordinates, and PTR (rDNS).
- **II. IP Type (12 Databases):** `IPinfo`, `ipregistry`, `ipapi.is`, `IP2Location`, `ipdata.co`, `DB-IP`, `MaxMind`, `AbuseIPDB`, `ProxyCheck`, `ip-api.com`, `ipquery.io`, `Scamalytics`.
- **III. Risk Score (10 Engines):** Visual progress bars across `Scamalytics`, `IPQualityScore`, `ipquery.io`, `IP2Location`, `AbuseIPDB`, `ProxyCheck.io`, `ipapi.is`, `ipregistry.co`, `ipdata.co`, `DB-IP`.
- **IV. Security & Risk Factors (9 Sources):** Matrix of `Country`, `Proxy`, `VPN`, `Tor`, `Server`, `Abuser`, and `Robot` flags.
- **V. Streaming, AI & Web Accessibility:**
  - **Streaming:** `TikTok`, `Disney+`, `Netflix`, `YouTube Premium`, `Spotify`, `Twitch`
  - **AI & Web:** `ChatGPT`, `Gemini`, `Claude`, `xAI Grok`, `Cloudflare`, `Google Search`
- **VI. CDN Edge Nodes:** Nearest PoP and country for `Cloudflare`, `YouTube (GGC)`, `Netflix (OCA)`, and `Fastly`.
- **VII. Email Connectivity & DNSBL:**
  - Outbound **Port 25** & SMTP banner check (`220` Open / `421`/`554` Rejected / Blocked) across 8 MX providers (`Gmail`, `Outlook`, `Yahoo`, `Apple`, `Proton`, `Yandex`, `Mail.ru`, `Zoho`).
  - **DNSBL** checks across 10 active IPv4 lists and 5 IPv6-capable lists (pure POSIX `awk` IPv6 reversal, no Python needed), with automatic detection of Spamhaus public-resolver blocks.

---

## Requirements

- **Bash 4.0+**
- `curl`, `jq`, `awk`, `sed`, `timeout`, and `dig` or `host`

Missing dependencies are installed automatically when running as `root` (`apt`, `dnf`, `yum`, `apk`, `pacman`, `zypper`).
