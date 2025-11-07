# Restic Backup Script

A comprehensive bash wrapper for [restic](https://restic.net/) that simplifies backup and restore operations with multi-host support, automatic file organization, and flexible tagging capabilities.

## Features

### Backup Capabilities
- **Multi-path backups** - Backup multiple directories in a single operation or separately
- **Flexible tagging system** - Organize backups with global tags, per-path tags, and automatic hostname tagging
- **Two backup modes**:
  - All-paths-together: Create a single snapshot with all configured paths
  - Per-path mode: Create separate snapshots for each path with custom tags
- **Automatic retention** - Built-in policy: 7 daily, 4 weekly, 12 monthly, 3 yearly
- **Command-line overrides** - Add paths and tags dynamically without modifying config files

### Restore Capabilities
- **File/directory restoration** - Restore specific files or entire directories from any snapshot
- **Snapshot management** - List all available snapshots with metadata
- **Browse functionality** - Interactive browsing of snapshot contents
- **Pattern matching** - Find files by name/path patterns across all backups
- **Cross-host restore** - Restore from other hosts' backups in multi-host environments
- **Flexible snapshot selection** - Restore from latest or specific snapshot IDs

### Security Features
- **Automatic root escalation** - Elevates privileges for full filesystem access
- **Configuration validation** - Secure config file parsing with whitelist validation
- **Input sanitization** - Protection against command injection attacks
- **Permission checks** - Validates script and config file permissions
- **Credential management** - Secure handling of B2 and restic credentials

### Logging & Monitoring
- **Structured logging** - Timestamped logs with color-coded output
- **Persistent logs** - Daily log files in `~/.config/restic/logs/`
- **Detailed output** - Verbose restic command output captured in logs
- **Error tracking** - Detailed exit code and failure reporting

## Requirements

- **restic** v0.16.4 or later ([installation guide](https://restic.readthedocs.io/en/stable/020_installation.html))
- **bash** (GNU Bash)
- **Backblaze B2 account** for cloud storage backend
- Standard Unix utilities: `realpath`, `stat`, `mkdir`, `chmod`, `chown`

## Installation

1. Clone or download the script:
   ```bash
   git clone <repository-url>
   cd restic
   chmod +x restic.sh
   ```

2. Set up configuration (see [Configuration](#configuration) below)

3. Initialize your restic repository (first time only):
   ```bash
   export B2_ACCOUNT_ID="your_account_id"
   export B2_ACCOUNT_KEY="your_account_key"
   export RESTIC_REPOSITORY="b2:bucket-name:backups/$(hostname)"
   export RESTIC_PASSWORD="your_secure_password"

   restic init
   ```

## Configuration

The script can be configured using:
1. **Environment variables** - Set before running the script
2. **Config file** - Default: `~/.config/restic/env` (must have 600 permissions)

### Configuration File Format

Create `~/.config/restic/env` with 600 permissions:

```bash
chmod 600 ~/.config/restic/env
```

**Basic single-host setup:**
```bash
B2_ACCOUNT_ID=your_account_id
B2_ACCOUNT_KEY=your_account_key
RESTIC_REPOSITORY="b2:bucket-name:backups/$(hostname)"
RESTIC_PASSWORD=your_secure_password
BACKUP_PATHS="/home/user /etc /var/www"
BACKUP_TAGS="production server"
```

**Advanced multi-path setup with per-path tags:**
```bash
B2_ACCOUNT_ID=your_account_id
B2_ACCOUNT_KEY=your_account_key
RESTIC_REPOSITORY="b2:bucket-name:backups/$(hostname)"
RESTIC_PASSWORD=your_secure_password

# Backup paths (space-separated)
BACKUP_PATHS="/home/user /etc /var/www"

# Global tags applied to all backups
BACKUP_TAGS="production database-server"

# Per-path tags (path:tag1,tag2 format)
BACKUP_PATH_TAGS=(
    "/home/user:personal,documents"
    "/etc:system,config"
    "/var/www:website,public"
)
```

**Multi-host setup:**
```bash
# Each host should use a unique repository path
RESTIC_REPOSITORY="b2:my-backup-bucket:backups/$(hostname)"

# This allows per-host organization and cross-host restores
```

### Required Environment Variables

| Variable | Description | Example |
|----------|-------------|---------|
| `B2_ACCOUNT_ID` | Backblaze B2 account ID | `001234567890abcdef` |
| `B2_ACCOUNT_KEY` | Backblaze B2 application key | `K001abcdefghijklmnopqrstuvwxyz` |
| `RESTIC_REPOSITORY` | Repository location | `b2:bucket:backups/hostname` |
| `RESTIC_PASSWORD` | Encryption password | `your-secure-password` |

### Optional Variables

| Variable | Description | Default |
|----------|-------------|---------|
| `BACKUP_PATHS` | Space-separated paths to backup | None |
| `BACKUP_TAGS` | Space-separated global tags | None |
| `BACKUP_PATH_TAGS` | Array of path:tag mappings | None |

## Usage

### Backup Operations

**Default backup using config file:**
```bash
./restic.sh
```

**Backup specific paths:**
```bash
./restic.sh backup --path /home/user --path /etc
```

**Add custom tags:**
```bash
./restic.sh backup --tag production --tag database
```

**Combine paths and tags:**
```bash
./restic.sh backup --path /var/www --path /home/user --tag "manual-backup" --tag "pre-upgrade"
```

### Restore Operations

**List all snapshots:**
```bash
./restic.sh restore --list
```

**Browse latest snapshot:**
```bash
./restic.sh restore --browse
```

**Browse specific snapshot:**
```bash
./restic.sh restore --browse --snapshot abc123def
```

**Find files by pattern:**
```bash
./restic.sh restore --find "*.txt"
./restic.sh restore --find "config.json"
```

**Restore specific file or directory:**
```bash
./restic.sh restore --restore /path/to/file --target ./restored/
```

**Restore from specific snapshot:**
```bash
./restic.sh restore --restore /etc/nginx --target ./backup-config/ --snapshot abc123def
```

**Restore from another host:**
```bash
./restic.sh restore --from-host server1 --list
./restic.sh restore --from-host server1 --restore /etc --target ./
```

### Help & Documentation

**View full help:**
```bash
./restic.sh --help
```

## Scheduling Automated Backups

Use cron to schedule regular backups:

```bash
# Edit crontab
crontab -e

# Add daily backup at 2 AM
0 2 * * * /path/to/restic.sh >> /var/log/restic-cron.log 2>&1

# Add hourly backup
0 * * * * /path/to/restic.sh >> /var/log/restic-cron.log 2>&1
```

## Logs

Logs are stored in `~/.config/restic/logs/` with daily rotation:
- Format: `restic-YYYY-MM-DD.log`
- Color-coded output (info, warnings, errors)
- Timestamped entries
- Full restic command output

View today's log:
```bash
cat ~/.config/restic/logs/restic-$(date +%Y-%m-%d).log
```

## Security Considerations

- **Root privileges**: Script automatically escalates to root for full filesystem access
- **Config file permissions**: Must be 600 (owner read/write only)
- **Script permissions**: Validates that script is not world-writable
- **Input sanitization**: All user inputs are validated and sanitized
- **Credential handling**: Credentials are never logged or exposed

## Troubleshooting

**"Permission denied" errors:**
- Ensure the script has execute permissions: `chmod +x restic.sh`
- Script will automatically request sudo when needed

**"Config file permissions too open" errors:**
- Fix with: `chmod 600 ~/.config/restic/env`

**"restic command not found":**
- Install restic: See [restic installation guide](https://restic.readthedocs.io/en/stable/020_installation.html)

**"Repository does not exist":**
- Initialize repository first: `restic init` (with appropriate environment variables)

## Examples

**Full backup with multiple paths and tags:**
```bash
./restic.sh backup \
  --path /home/user \
  --path /var/www \
  --path /etc/nginx \
  --tag "pre-deployment" \
  --tag "weekly"
```

**Restore specific config files:**
```bash
./restic.sh restore \
  --restore /etc/nginx/nginx.conf \
  --target ./backup/ \
  --snapshot latest
```

**Find all database dumps:**
```bash
./restic.sh restore --find "*.sql"
```

## License

This script is provided as-is. Modify and distribute freely.

## Related Resources

- [restic documentation](https://restic.readthedocs.io/)
- [Backblaze B2 documentation](https://www.backblaze.com/b2/docs/)
- [restic forum](https://forum.restic.net/)
