# Known Issues and Decisions
# This file is fed to Claude during analysis so decisions stay consistent.
# Entries are tagged with the Appwrite version they were established for.
# When the Appwrite version changes, entries are re-evaluated automatically.

## traefik: Do NOT upgrade to 3.x (Appwrite <=1.8.1)
- Date: 2026-03-10
- Applies to: Appwrite 1.8.1
- Current: 2.11, Latest available: 3.6.10
- Appwrite 1.8.1 ships with and depends on traefik 2.11 config format
- Traefik v3 has breaking changes (middleware syntax, entrypoint config, TLS options)
- Security patches are backported to the 2.11 line (latest 2.11.38)
- Action: Pull latest traefik:2.11 tag periodically to get security patches. Do NOT change version in docker-compose.yml.
- RE-EVALUATE WHEN: Appwrite version changes (new version may ship with traefik 3.x)

## appwrite/console, appwrite/assistant, appwrite/browser, openruntimes/executor: Coupled to server
- Date: 2026-03-10
- Applies to: ALL Appwrite versions
- These satellite image versions are pinned to match the appwrite/appwrite server version
- NEVER upgrade these independently
- Only upgrade when appwrite/appwrite itself is upgraded, using versions from the official install script

## mariadb: Do NOT upgrade major version (Appwrite <=1.8.1)
- Date: 2026-03-10
- Applies to: Appwrite 1.8.1
- Current: 10.11, Latest: 12.x
- Appwrite 1.8.1 is tested against MariaDB 10.11
- Major MariaDB upgrades require data migration and may break Appwrite
- Patch updates within 10.11.x are safe via tag pull
- RE-EVALUATE WHEN: Appwrite version changes (new version may require different MariaDB)

## redis: Do NOT upgrade major version (Appwrite <=1.8.1)
- Date: 2026-03-10
- Applies to: Appwrite 1.8.1
- Current: 7.2-alpine (floating tag), Latest: 8.x
- docker-compose.yml uses redis:7.2-alpine to automatically track patch security updates
- Major Redis upgrades may have breaking changes
- RE-EVALUATE WHEN: Appwrite version changes

## _APP_OPENSSL_KEY_V1: NEVER change on live instance
- Date: 2026-03-10
- Applies to: ALL Appwrite versions
- Changing this breaks all existing encrypted data (sessions, accounts)
- Only set once during initial install

## Auto-learned: 2026-03-10_130007 (Appwrite 1.8.1)
- Appwrite 1.8.1: appwrite/clamav should be treated as coupled to server version like console/assistant/browser/executor. Do not upgrade clamav independently from the Appwrite server version.

## Auto-learned: 2026-03-10_210009 (Appwrite 1.8.1)
- Appwrite 1.8.1: redis 7.2.4-alpine should be updated to 7.2-alpine tag to track security patches (7.2.10+ fixes RCE and Lua sandbox escapes)
- Appwrite 1.8.1: traefik 2.11 tag should be re-pulled periodically - 2.11.38 fixes CVE-2026-29054 (CVSS 7.5) and 2.11.35 fixes CVE-2026-22045
