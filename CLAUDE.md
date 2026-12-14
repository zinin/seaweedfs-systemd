# SeaweedFS Systemd Integration

Systemd integration for managing SeaweedFS via XML configuration with XSD validation.

## Commands

```bash
# Start service
./seaweedfs-service.sh <service_id> [config_path]

# Manage dependencies (systemd drop-in files)
./seaweedfs-deps.sh apply [config.xml]  # Create drop-ins
./seaweedfs-deps.sh check [config.xml]  # Dry-run
./seaweedfs-deps.sh clean               # Remove drop-ins

# Ansible deployment
ansible-playbook -i inventory ansible/tasks/main.yml

# XML validation
xmllint --noout --schema xsd/seaweedfs-systemd.xsd /etc/seaweedfs/services.xml
```

## Architecture

| Path | Purpose |
|------|---------|
| `dist/seaweedfs-service.sh` | Service startup script via XML |
| `dist/seaweedfs-deps.sh` | Manage systemd drop-in dependencies |
| `dist/seaweedfs@.service` | Systemd unit template |
| `xsd/seaweedfs-systemd.xsd` | Configuration XSD schema |
| `ansible/` | Deployment playbook |
| `tests/fixtures/` | XML test fixtures for validation |
| `help.txt` | Weed commands documentation |
| `weed` | SeaweedFS binary (not in git) |

## Key Patterns

**XML namespace**: `http://zinin.ru/xml/ns/seaweedfs-systemd`

**Service types**: server, master, volume, filer, s3, mount, webdav, sftp, mq.broker, etc.

**Args naming**: command `filer.backup` → type `FilerBackupArgs` → element `filer-backup-args`

**Service dependencies**: `<dependencies>` (what this service needs), `<dependents>` (what needs this service)

**Dependency types**: `requires` (default), `binds-to`, `wants` — maps to systemd dependency directives

**Environment through sudo**: `SEAWEEDFS_PASS_ENV` (only `WEED_*` names) becomes `sudo --preserve-env=…` — for secrets such as `WEED_ADMIN_PASSWORD` from a unit drop-in's `EnvironmentFile`

## Dependencies

- `xmlstarlet` — XML parsing
- `xmllint` (libxml2-utils) — XSD validation
- `python3` (3.11+, `tomllib`) — update scripts; at runtime, with `curl`, the readiness of `server` units (master leader and volume registration; over HTTPS with the client certificate from the `security.toml` weed loads)
- `ss` (iproute2) — readiness of `server` units (listening ports)

In CI/cloud environments, install missing deps first:
```bash
apt-get update && apt-get install -y libxml2-utils python3
```

## Skills

| Skill | Purpose |
|-------|---------|
| `/seaweedfs-update` | Check latest version, download, update XSD and ansible vars |

## Workflow: Update SeaweedFS

### Interactive (local)

1. `/seaweedfs-update` — checks GitHub, downloads, updates XSD
2. `git diff ansible/vars/main.yml xsd/seaweedfs-systemd.xsd` — review changes
3. Commit

### Automated (Cloud Scheduled Task)

Runs daily via `claude.ai/code/scheduled`. Non-interactive: skips if version unchanged, proceeds automatically if update available, creates PR with changes. No user questions asked.

## Type Mapping (Go → XSD)

| Go | XSD |
|----|-----|
| `int` | `xs:int` |
| `int64` | `xs:long` |
| `uint` | `xs:unsignedInt` |
| `float` | `xs:float` |
| `string` | `xs:string` |
| `duration` | `tns:GoDuration` — Go syntax (`24h`, `7h30m`), not ISO 8601 |
| (no type) | `xs:boolean` |
